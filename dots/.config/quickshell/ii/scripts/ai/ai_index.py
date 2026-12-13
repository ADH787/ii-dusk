#!/usr/bin/env python3
"""Consolidated boot-time index for the Ai service.

Returns a single JSON document combining:

  - signed-in Codex and Claude model choices (cached CLI discovery)
  - models of a running local OpenCode server (never started here)
  - models installed in a running local Ollama (never started here)
  - models loaded on a running local llama.cpp server (never started here)
  - default prompt file names (.md/.txt) under the repo's defaults/ai/prompts
  - user prompt file names (.md/.txt) under the user's ai/prompts

Chats are not listed here any more: they live in the session store, which
`ai_sessions.py` owns.

Usage:
    ai_index.py DEFAULT_PROMPTS_DIR USER_PROMPTS_DIR

Output (one JSON object on stdout):
    {
        "agent_models": {"codex": [...], "claude": [...]},
        "opencode_models": [{"providerID": "opencode-go", "modelID": "...", ...}, ...],
        "llamacpp_models": [{"value": "qwen4", ...}, ...],
        "default_prompts": ["/abs/path/p1.md", ...],
        "user_prompts":    ["/abs/path/u1.md", ...]
    }
"""

import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def list_files(directory: str, suffixes: tuple[str, ...]) -> list[str]:
    if not directory or not os.path.isdir(directory):
        return []
    out: list[str] = []
    try:
        for name in sorted(os.listdir(directory)):
            if any(name.endswith(suf) for suf in suffixes):
                out.append(os.path.join(directory, name))
    except OSError:
        pass
    return out


def list_opencode_models() -> list[dict]:
    # Asks only a server that is already running; starting one is the bridge's job, on a chat turn.
    try:
        import opencode_bridge

        return opencode_bridge.list_models()
    except Exception:
        return []


def list_ollama_models() -> list[dict]:
    """Installed Ollama models with their capabilities. Only asks a server that is already running."""
    import urllib.request

    try:
        with urllib.request.urlopen("http://127.0.0.1:11434/api/tags", timeout=1.5) as reply:
            names = [m.get("name") for m in json.load(reply).get("models", []) if m.get("name")]
    except Exception:
        return []
    models = []
    for name in names:
        capabilities: list = []
        try:
            request = urllib.request.Request(
                "http://127.0.0.1:11434/api/show",
                json.dumps({"model": name}).encode(),
                {"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(request, timeout=3) as reply:
                capabilities = json.load(reply).get("capabilities", []) or []
        except Exception:
            pass
        models.append({"name": name, "capabilities": capabilities})
    return models


def list_llamacpp_models() -> list[dict]:
    # llama-server exposes /props on its loopback port; the model_alias is
    # what the user sees in the UI, model_path/n_ctx describe the load.
    try:
        with urllib.request.urlopen("http://127.0.0.1:8080/props", timeout=2) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (urllib.error.URLError, ValueError, OSError):
        return []
    if not isinstance(payload, dict):
        return []

    def as_list(value):
        if isinstance(value, list):
            return value
        if value in (None, ""):
            return []
        return [value]

    paths = as_list(payload.get("model_path"))
    aliases = as_list(payload.get("model_alias"))
    # n_ctx lives under default_generation_settings in current llama-server.
    generation = payload.get("default_generation_settings")
    contexts = as_list(generation.get("n_ctx")) if isinstance(generation, dict) else as_list(payload.get("n_ctx"))
    models: list[dict] = []
    for index, path in enumerate(paths):
        alias = aliases[index] if index < len(aliases) else ""
        name = str(alias or path).strip()
        if not name:
            continue
        try:
            ctx = int(contexts[index]) if index < len(contexts) else 0
        except (TypeError, ValueError):
            ctx = 0
        models.append({
            "value": name,
            "description": "Local llama.cpp model | %s" % name,
            "contextWindow": ctx if ctx > 0 else 0,
            "capabilitySource": "detected",
        })
    return models


def main() -> int:
    argv = sys.argv[1:]

    if len(argv) < 2:
        print(
            json.dumps(
                {
                    "agent_models": {},
                    "opencode_models": [],
                    "ollama_models": [],
                    "llamacpp_models": [],
                    "default_prompts": [],
                    "user_prompts": [],
                }
            )
        )
        return 0

    default_dir, user_dir = argv[0], argv[1]
    payload = {
        "agents": __import__("agent_bridge").status(),
        "agent_models": __import__("agent_models").list_models(),
        "opencode_models": list_opencode_models(),
        "ollama_models": list_ollama_models(),
        "llamacpp_models": list_llamacpp_models(),
        "default_prompts": list_files(default_dir, (".md", ".txt")),
        "user_prompts": list_files(user_dir, (".md", ".txt")),
    }
    print(json.dumps(payload))
    return 0


if __name__ == "__main__":
    sys.exit(main())
