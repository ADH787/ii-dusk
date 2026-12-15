#!/usr/bin/env python3
"""Lightweight stand-in for the EasyEffects engine, on PipeWire's filter-chain.

Reads the same preset files and loads the same plugins. PipeWire does the processing,
in a `pipewire -c` process of its own that outlives the shell; this script only writes
its configuration, starts or stops that process, and exits.

  light_engine.py status                 JSON: running, inputPreset, outputPreset
  light_engine.py start | stop | resume  resume starts only if it was left on
  light_engine.py load input|output NAME
  light_engine.py apply input|output JSON  push a preset's values into the running filter
  light_engine.py echo on|off            echo cancellation on the microphone
  light_engine.py unload input|output    drop that preset; stops when none is left

II_FX_TEST_SINK=<sink> sends output effects into that sink, for testing.
"""

import fcntl
import html
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
PRESETS = Path(os.environ.get("XDG_DATA_HOME") or HOME / ".local/share") / "easyeffects"
STATE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local/state") / "ii-fx/state.json"
CONF = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / "ii-fx.conf"
PLUGIN = "/usr/lib/ladspa/librnnoise_ladspa.so"
LOG = CONF.with_suffix(".log")
MIC_CONF = CONF.with_name("ii-fx-microphone.conf")
MIC_LOG = MIC_CONF.with_suffix(".log")
# plugin family -> (package, LV2 bundle)
BUNDLES = {"lsp-plug.in": ("lsp-plugins-lv2", "lsp-plugins.lv2"), "calf.sourceforge.net": ("calf", "calf.lv2"),
           "gareus.org/oss/lv2/fat1": ("x42-plugins-lv2", "fat1.lv2")}


class Refused(Exception):
    pass


def read_state():
    try:
        return json.loads(STATE.read_text())
    except (OSError, ValueError):
        return {}


def write_state(**changes):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps(read_state() | changes))


def tables():
    here = Path(__file__).resolve().parent
    text = (here.parent.parent / "services/easyEffects/EasyEffectsPlugins.js").read_text()
    # the table keeps XML entities from the sources ("&gt;"); preset files do not
    controls = json.loads(html.unescape(text[text.index("var plugins = ") + 14:].rstrip().rstrip(";")))
    return controls, json.loads((here / "engine_map.json").read_text())


def preset_effects(pipeline, name):
    try:
        body = json.loads((PRESETS / pipeline / f"{name}.json").read_text())[pipeline]
        return [(key, body.get(key, {})) for key in body.get("plugins_order", [])]
    except (OSError, ValueError, KeyError, AttributeError):
        raise Refused(f"Can't read the preset “{name}”.")


def convert(value, control, how):
    if control["type"] == "enum":
        value = control["options"].index(value)
    if how == "invert":
        return float(not value)
    if how in ("db", "db_floor"):
        return 0.0 if how == "db_floor" and value <= -100 else 10 ** (value / 20)
    return float(value)


def rnnoise(settings):
    # anything that would change the sound and has no equivalent here is refused, not dropped
    changed = [k for k in ("wet",) if settings.get(k, 0) != 0]
    if not settings.get("use-standard-model", True):
        changed.append("custom model")
    if changed:
        raise Refused(f"Noise reduction settings not supported yet: {', '.join(changed)}.")
    control = {"VAD Threshold (%)": 0.0}
    if settings.get("enable-vad", False):
        control = {"VAD Threshold (%)": float(settings.get("vad-thres", 50)),
                   "VAD Grace Period (ms)": float(settings.get("release", 20))}
    node = {"type": "ladspa", "plugin": PLUGIN, "label": "noise_suppressor_stereo", "control": control}
    return node, ["Input (L)", "Input (R)"], ["Output (L)", "Output (R)"]


NOTES = ["c", "c-sharp", "d", "d-sharp", "e", "f", "f-sharp", "g", "g-sharp", "a", "a-sharp", "b"]


def autotune(settings):
    # x42 fat1, which is mono: one voice in, the corrected voice to both channels
    control = {port: float(settings.get(key, default)) for port, key, default in (
        ("tuning", "tuning", 440), ("bias", "bias", 0.5), ("filter", "filter", 0.1), ("corr", "correction", 1),
        ("offset", "offset", 0), ("bendrange", "bend-range", 2), ("channelf", "channel-filter", 0),
        ("fastmode", "fast-mode", False))}
    control |= {f"m{n:02}": float(settings.get(f"note-{note}", True)) for n, note in enumerate(NOTES)}
    control["mode"] = 2.0 if settings.get("mode", "Auto") == "Manual" else 0.0
    node = {"type": "lv2", "plugin": "http://gareus.org/oss/lv2/fat1", "control": control}
    return node, ["in", None], ["out", "out"]


def lv2(kind, settings):
    table, mapping = tables()
    if kind not in mapping:
        raise Refused(f"The lightweight engine can't run “{table.get(kind, {}).get('name', kind)}” yet.")
    name, entry = table[kind]["name"], mapping[kind]
    controls = {c["prop"]: c for c in table[kind]["controls"]}
    bound = {prop for _, prop, _ in entry["ports"]}

    def value(control):
        holder = settings.get(control["section"], {}) if "section" in control else settings
        return holder.get(control["key"], control["default"])

    for prop, control in controls.items():
        handled = control["key"] in ("bypass", "input-gain", "output-gain", "num-bands") and "section" not in control
        if prop not in bound and not handled and value(control) != control["default"]:
            raise Refused(f"{name}: “{control['key']}” is not supported yet.")
        if control.get("section") == "sidechain" and control["key"] == "type" and value(control) in ("External", "Link"):
            raise Refused(f"{name}: an external sidechain is not supported yet.")
    try:
        ports = {port: convert(value(controls[prop]), controls[prop], how)
                 for port, prop, how in entry["ports"] if prop in controls}
        if "bandPorts" in entry:
            bands = {c["key"]: c for c in table[kind]["bands"]["controls"]}
            used = settings.get("num-bands", 32)
            split = settings.get("split-channels", False)
            for channel, prefix, key, how in entry["bandPorts"]:
                source = settings.get(channel if split else "left", {})
                for n in range(table[kind]["bands"]["count"]):
                    control = dict(bands[key], default=bands[key]["defaults"][n])
                    wanted = source.get(f"band{n}", {}).get(key, control["default"])
                    if key == "type" and n >= used:
                        wanted = "Off"
                    ports[f"{prefix}_{n}"] = convert(wanted, control, how)
    except (ValueError, TypeError):
        raise Refused(f"{name}: the preset holds a value this engine does not know.")
    node = {"type": "lv2", "plugin": entry["uri"], "control": ports}
    return node, ["in_l", "in_r"], ["out_l", "out_r"]


def build_graph(pipeline, name, effects=None):
    """The preset's chain, each effect between its own input and output gain."""
    if effects is None:
        effects = preset_effects(pipeline, name) if name else [("rnnoise#0", {})]
    nodes, links, first, last = [], [], None, None
    for index, (key, settings) in enumerate(effects):
        if settings.get("bypass", False):
            continue
        kind = key.split("#")[0]
        special = {"rnnoise": rnnoise, "autotune": autotune}.get(kind)
        node, inputs, outputs = special(settings) if special else lv2(kind, settings)
        node["name"] = f"fx{index}"
        gains = {}
        for side, db in (("in", settings.get("input-gain", 0)), ("out", settings.get("output-gain", 0))):
            gains[side] = [f"{side}{index}_{c}" for c in "lr"]
            nodes += [{"type": "builtin", "name": g, "label": "linear", "control": {"Mult": 10 ** (db / 20)}}
                      for g in gains[side]]
        nodes.append(node)
        for c in range(2):
            if inputs[c]:
                links.append({"output": f"{gains['in'][c]}:Out", "input": f"fx{index}:{inputs[c]}"})
            links.append({"output": f"fx{index}:{outputs[c]}", "input": f"{gains['out'][c]}:In"})
            if last:
                links.append({"output": f"{last[c]}:Out", "input": f"{gains['in'][c]}:In"})
        first = first or gains["in"]
        last = gains["out"]
    if not nodes:
        return None
    return {"nodes": nodes, "links": links,
            "inputs": [f"{n}:In" for n in first], "outputs": [f"{n}:Out" for n in last]}


def chain(pipeline, graph):
    # a WirePlumber "smart filter" sits in front of whichever device is the default, so no
    # default changes and it can never capture its own output
    shared = {"node.link-group": f"ii-fx-{pipeline}", "filter.smart": True,
              "filter.smart.name": f"ii-fx-{pipeline}", "audio.position": ["FL", "FR"]}
    if pipeline == "input":
        # The actual processing graph is replaceable. A separate loopback owns
        # ii_fx_source and remains connected to applications across rebuilds.
        shared.update({"node.link-group": "ii-fx-stage", "filter.smart.name": "ii-fx-stage",
                       "filter.smart.targetable": True})
        capture = {"node.name": "ii_fx_stage_in", "node.passive": True}
        playback = {"node.name": "ii_fx_stage", "media.class": "Audio/Source",
                    "node.hidden": True, "priority.session": 1}
    else:
        capture = {"node.name": "ii_fx_sink", "media.class": "Audio/Sink"}
        playback = {"node.name": "ii_fx_sink_out", "node.passive": True}
        test = os.environ.get("II_FX_TEST_SINK")
        if test:
            shared = {"node.link-group": f"ii-fx-{pipeline}", "audio.position": ["FL", "FR"]}
            capture["priority.session"] = 1
            playback.update({"target.object": test, "node.dont-fallback": True,
                             "node.dont-reconnect": True, "node.dont-move": True})
    return {"name": "libpipewire-module-filter-chain", "args": {
        "node.description": "Microphone effects" if pipeline == "input" else "Output effects",
        "audio.rate": 48000, "filter.graph": graph,
        "capture.props": shared | capture, "playback.props": shared | playback}}


def microphone_endpoint():
    """A persistent smart-filter endpoint. Silence while the stage is absent,
    rather than silently reconnecting recording applications to the raw mic."""
    shared = {"node.link-group": "ii-fx-input", "filter.smart": True,
              "filter.smart.name": "ii-fx-input", "audio.position": ["FL", "FR"]}
    return {"name": "libpipewire-module-loopback", "args": {
        "node.description": "Microphone effects", "audio.position": ["FL", "FR"],
        "capture.props": shared | {"node.name": "ii_fx_source_in", "target.object": "ii_fx_stage",
                                   "node.dont-fallback": True, "node.linger": True, "node.passive": True},
        "playback.props": shared | {"node.name": "ii_fx_source", "media.class": "Audio/Source",
                                    "filter.smart.before": ["ii-fx-stage"]}}}


def microphone_config():
    modules = [{"name": "libpipewire-module-rt", "args": {"nice.level": -11}, "flags": ["ifexists", "nofail"]},
               {"name": "libpipewire-module-protocol-native"},
               {"name": "libpipewire-module-client-node"},
               {"name": "libpipewire-module-adapter"}, microphone_endpoint()]
    sections = {"context.spa-libs": {"audio.convert.*": "audioconvert/libspa-audioconvert",
                                     "support.*": "support/libspa-support"}, "context.modules": modules}
    return "\n".join(f"{json.dumps(k)}: {json.dumps(v, indent=2)}" for k, v in sections.items())


def echo_module():
    """WebRTC echo cancellation on the microphone. It listens to what the default output
    plays (monitor.mode, so no output is rerouted) and sits ahead of the input preset."""
    shared = {"node.link-group": "ii-fx-echo", "filter.smart": True, "filter.smart.name": "ii-fx-echo",
              "filter.smart.before": ["ii-fx-input"]}
    return {"name": "libpipewire-module-echo-cancel", "args": {
        "library.name": "aec/libspa-aec-webrtc", "monitor.mode": True,
        "audio.rate": 48000, "audio.channels": 2,
        "capture.props": shared | {"node.name": "ii_fx_echo_in", "node.passive": True},
        "source.props": shared | {"node.name": "ii_fx_echo", "node.description": "Echo cancellation",
                                  "media.class": "Audio/Source"},
        "sink.props": {"node.name": "ii_fx_echo_reference", "node.passive": True}}}


def config(graphs, echo=False):
    modules = [{"name": "libpipewire-module-rt", "args": {"nice.level": -11}, "flags": ["ifexists", "nofail"]},
               {"name": "libpipewire-module-protocol-native"},
               {"name": "libpipewire-module-client-node"},
               {"name": "libpipewire-module-adapter"}]
    modules += [chain(pipeline, graph) for pipeline, graph in graphs.items()]
    if echo:
        modules.append(echo_module())
    sections = {"context.spa-libs": {"audio.convert.*": "audioconvert/libspa-audioconvert",
                                     "support.*": "support/libspa-support"},
                "context.modules": modules}
    # indented: PipeWire rejects the module array when it is all on one line
    return "\n".join(f"{json.dumps(k)}: {json.dumps(v, indent=2)}" for k, v in sections.items())


NODES = {"input": "ii_fx_source", "output": "ii_fx_sink"}
DEVICES = NODES | {"echo": "ii_fx_echo"}


def running(*pipelines):
    """Whether these pipelines' devices exist (any of them when none is named).
    The process can be alive with nothing loaded, so ask PipeWire itself."""
    dump = subprocess.run(["pw-dump"], capture_output=True, text=True).stdout
    found = [f'"{DEVICES[p]}"' in dump for p in pipelines or DEVICES]
    return all(found) if pipelines else any(found)


def engines(path=CONF):
    """PIDs of one of our filter processes, matched by its exact command line."""
    wanted = f"pipewire\0-c\0{path}\0".encode()
    found = []
    for entry in Path("/proc").iterdir():
        try:
            if entry.name.isdigit() and (entry / "cmdline").read_bytes().endswith(wanted):
                found.append(int(entry.name))
        except OSError:
            pass
    return found


def endpoint_alive():
    """The microphone endpoint process, but only when it still owns ii_fx_source: after a
    Bluetooth or PipeWire drop it can survive without the device, so it is killed."""
    pids = engines(MIC_CONF)
    if not pids:
        return False
    dump = subprocess.run(["pw-dump"], capture_output=True, text=True).stdout
    if any("ii_fx_source" in nodes_owned_by(dump, pid) for pid in pids):
        return True
    kill_engines(MIC_CONF)
    return False


def pause_playback(value=None):
    """WirePlumber's "pause players whose output goes away" switch: read it, or set it
    until WirePlumber restarts."""
    args = ["wpctl", "settings", "linking.pause-playback"] + ([value] if value else [])
    try:
        return subprocess.run(args, capture_output=True, text=True).stdout
    except OSError:
        return ""


def stop_processing():
    if not engines():
        return
    # our device going away to be rebuilt is not headphones being unplugged: music plays on
    held = "Value: true" in pause_playback()
    if held:
        pause_playback("false")
        time.sleep(0.2)
    try:
        kill_engines()
        if held:
            time.sleep(0.5)
    finally:
        if held:
            pause_playback("true")


def kill_engines(path=CONF):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in engines(path):
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        for _ in range(20):
            if not engines(path):
                return
            time.sleep(0.05)


def stop():
    stop_processing()
    kill_engines(MIC_CONF)


def launch(path, log_path):
    with log_path.open("w") as log:
        return subprocess.Popen(["pipewire", "-c", str(path)], stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                start_new_session=True)


def nodes_owned_by(dump, pid):
    """Names of nodes exported by this particular process, not stale nodes from a prior one."""
    try:
        objects = json.loads(dump)
        clients = {obj["id"] for obj in objects if obj.get("type", "").endswith(":Client")
                   and obj.get("info", {}).get("props", {}).get("application.process.id") == pid}
        return {obj.get("info", {}).get("props", {}).get("node.name") for obj in objects
                if obj.get("type", "").endswith(":Node")
                and obj.get("info", {}).get("props", {}).get("client.id") in clients}
    except (ValueError, TypeError, KeyError):
        return set()


def missing_packages(graphs):
    paths = os.environ.get("LV2_PATH", f"{HOME}/.lv2:/usr/local/lib/lv2:/usr/lib/lv2:/usr/lib64/lv2").split(":")
    missing = set()
    for graph in graphs.values():
        for node in graph["nodes"]:
            if node["type"] == "ladspa" and not Path(node["plugin"]).exists():
                missing.add("noise-suppression-for-voice")
            elif node["type"] == "lv2":
                for family, (package, bundle) in BUNDLES.items():
                    if family in node["plugin"] and not any((Path(p) / bundle).is_dir() for p in paths):
                        missing.add(package)
    return sorted(missing)


def start(presets, echo=None):
    # Validate before touching the running engine.
    graphs = {}
    if presets.get("input") is not None:
        graphs["input"] = build_graph("input", presets["input"])
    if presets.get("output"):
        graphs["output"] = build_graph("output", presets["output"])
    graphs = {pipeline: graph for pipeline, graph in graphs.items() if graph}
    missing = missing_packages(graphs)
    if missing:
        raise Refused(f"Install {' and '.join(missing)} to use this preset.")
    echo = read_state().get("echoCancel", False) if echo is None else echo
    had_engine = bool(engines())
    had_endpoint = endpoint_alive()
    old_config = CONF.read_text() if had_engine and CONF.exists() else None
    stop_processing()
    # A legacy engine owned the old source; it must be stopped before creating
    # the persistent source with the same name. Subsequent switches keep it.
    if "input" in graphs and not had_endpoint:
        MIC_CONF.write_text(microphone_config())
        launch(MIC_CONF, MIC_LOG)
    if not graphs and not echo:
        kill_engines(MIC_CONF)
        return
    try:
        CONF.write_text(config(graphs, echo))
        process = launch(CONF, LOG)
        expected = ({"ii_fx_stage"} if "input" in graphs else set()) | \
                   ({"ii_fx_sink"} if "output" in graphs else set()) | \
                   ({"ii_fx_echo"} if echo else set())
        for _ in range(50):
            if process.poll() is not None:
                break
            dump = subprocess.run(["pw-dump"], capture_output=True, text=True).stdout
            stage_ready = expected.issubset(nodes_owned_by(dump, process.pid))
            endpoint_ready = "input" not in graphs or any(
                "ii_fx_source" in nodes_owned_by(dump, pid) for pid in engines(MIC_CONF))
            if stage_ready and endpoint_ready and process.poll() is None:
                if "input" not in graphs:
                    kill_engines(MIC_CONF)
                return
            time.sleep(0.1)
        raise Refused("The engine started but created no device. A plugin may be missing.")
    except (OSError, Refused):
        kill_engines()
        if old_config is not None:
            if not had_endpoint:
                kill_engines(MIC_CONF)
            CONF.write_text(old_config)
            launch(CONF, LOG)
        elif not had_endpoint:
            kill_engines(MIC_CONF)
        raise


def live_params(graph):
    return [item for node in graph["nodes"] for key, value in node.get("control", {}).items()
            for item in (f"{node['name']}:{key}", value)]


def remember_graph(pipeline, graph):
    """Keep the restart/rollback configuration aligned with in-place edits."""
    try:
        text = CONF.read_text()
        marker = '"context.modules": '
        pos = text.index(marker) + len(marker)
        modules, length = json.JSONDecoder().raw_decode(text[pos:])
        groups = {f"ii-fx-{pipeline}"}
        if pipeline == "input":
            groups.add("ii-fx-stage")
        module = next(m for m in modules if m.get("name") == "libpipewire-module-filter-chain"
                      and m.get("args", {}).get("capture.props", {}).get("node.link-group") in groups)
        module["args"]["filter.graph"] = graph
        temp = CONF.with_suffix(".tmp")
        temp.write_text(text[:pos] + json.dumps(modules, indent=2) + text[pos + length:])
        temp.replace(CONF)
    except (OSError, ValueError, KeyError, TypeError, StopIteration):
        # The running graph has already been updated. Failure to cache it must
        # not report that the audio update itself was refused.
        pass


def apply(pipeline, text):
    """Unsaved values into the running filter, without restarting it. Adding, removing or
    bypassing an effect changes the graph itself and needs a load."""
    try:
        body = json.loads(text)[pipeline]
        effects = [(key, body.get(key, {})) for key in body.get("plugins_order", [])]
    except (ValueError, KeyError, TypeError, AttributeError):
        raise Refused("Can't read those settings.")
    graph = build_graph(pipeline, "", effects)
    if not graph or not running(pipeline):
        return
    node = {"input": "ii_fx_stage_in" if engines(MIC_CONF) else "ii_fx_source_in", "output": "ii_fx_sink"}[pipeline]
    done = subprocess.run(["pw-cli", "set-param", node, "Props", json.dumps({"params": live_params(graph)})],
                          capture_output=True, text=True)
    if done.returncode or "Error" in done.stderr:
        raise Refused("Couldn't change the running effects.")
    remember_graph(pipeline, graph)


def graph_shape(graph):
    """Graph structure without the controls that PipeWire can update in place."""
    return {**graph, "nodes": [{k: v for k, v in node.items() if k != "control"}
                                for node in graph["nodes"]]}


def update_matching_graph(pipeline, name, state):
    """Keep the current device and links when only effect parameters differ.

    The actual running configuration is authoritative: a preset file may have
    been edited since it was loaded. A missing or uncertain graph falls back to
    the normal rebuild without touching the current filter.
    """
    if not state.get("enabled") or not engines() or not running(pipeline):
        return False
    # Migrate a legacy input chain on its next load so later rebuilds keep the endpoint.
    if pipeline == "input" and not engines(MIC_CONF):
        return False
    try:
        text = CONF.read_text()
        marker = '"context.modules": '
        modules, _ = json.JSONDecoder().raw_decode(text[text.index(marker) + len(marker):])
        module = next(m for m in modules if m.get("name") == "libpipewire-module-filter-chain"
                      and m.get("args", {}).get("capture.props", {}).get("node.link-group") == ("ii-fx-stage" if pipeline == "input" and engines(MIC_CONF) else f"ii-fx-{pipeline}"))
        old_graph = module["args"]["filter.graph"]
        graph = build_graph(pipeline, name)
        if not graph or graph_shape(old_graph) != graph_shape(graph):
            return False
        missing = missing_packages({pipeline: graph})
        if missing:
            raise Refused(f"Install {' and '.join(missing)} to use this preset.")
        node = {"input": "ii_fx_stage_in" if engines(MIC_CONF) else "ii_fx_source_in", "output": "ii_fx_sink"}[pipeline]
        done = subprocess.run(["pw-cli", "set-param", node, "Props", json.dumps({"params": live_params(graph)})],
                              capture_output=True, text=True)
        if done.returncode or "Error" in done.stderr or "Error" in done.stdout:
            raise Refused("Couldn't change the running effects; the previous preset is still selected.")
        remember_graph(pipeline, graph)
        return True
    except (OSError, ValueError, KeyError, TypeError, StopIteration):
        return False


def saved_presets(fallback=True):
    """What to run on start: the saved presets that still exist. An input of "" means
    plain noise reduction, used when there is nothing else to run."""
    state = read_state()
    found = {}
    for pipeline in NODES:
        name = state.get(f"{pipeline}Preset", "")
        if name and (PRESETS / pipeline / f"{name}.json").exists():
            found[pipeline] = name
    if not found and fallback:
        paths = sorted((PRESETS / "input").glob("*.json"))
        found["input"] = ""
        for path in paths:
            try:
                build_graph("input", path.stem)
                found["input"] = path.stem
                break
            except Refused:
                pass
    return found


def main(argv):
    command = argv[0] if argv else ""
    # one change at a time, so two quick requests can't leave two filters running
    lock = CONF.with_suffix(".lock").open("w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    state = read_state()
    if command == "status":
        print(json.dumps({"running": running(), "inputPreset": state.get("inputPreset", ""),
                          "outputPreset": state.get("outputPreset", ""),
                          "echoCancel": state.get("echoCancel", False)}))
    elif command == "start" or (command == "resume" and state.get("enabled")):
        presets = saved_presets(fallback=not state.get("echoCancel"))
        start(presets)
        write_state(enabled=True, **{f"{p}Preset": n for p, n in presets.items()})
    elif command == "stop":
        stop()
        write_state(enabled=False)
    elif command == "load" and len(argv) == 3 and argv[1] in NODES:
        presets = saved_presets(fallback=False) | {argv[1]: argv[2]}
        if not update_matching_graph(argv[1], argv[2], state):
            start(presets)
        write_state(enabled=True, **{f"{p}Preset": n for p, n in presets.items()})
    elif command == "apply" and len(argv) == 3 and argv[1] in NODES:
        apply(argv[1], argv[2])
    elif command == "unload" and len(argv) == 2 and argv[1] in NODES:
        presets = saved_presets(fallback=False)
        presets.pop(argv[1], None)
        start(presets)  # with nothing left this only stops the filter
        write_state(enabled=bool(presets) or state.get("echoCancel", False), **{f"{argv[1]}Preset": ""})
    elif command == "echo" and len(argv) == 2 and argv[1] in ("on", "off"):
        on = argv[1] == "on"
        presets = saved_presets(fallback=False)
        # switching it off leaves a stopped engine stopped
        if on or state.get("enabled"):
            start(presets, echo=on)
        write_state(echoCancel=on, enabled=on or (bool(presets) and state.get("enabled", False)))
    elif command != "resume":
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as why:
        print(why)  # the shell shows stdout
        sys.exit(1)
