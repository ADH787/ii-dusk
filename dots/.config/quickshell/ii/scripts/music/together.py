"""Listen Together: shared-listening rooms compatible with Metrolist's, run by the music daemon.

The wire format is listentogether.proto (MetrolistGroup/metroproto): protobuf envelopes over a
WebSocket, gzipped when large. Only the messages used here are described and they are coded by
hand, so there is no generated code and no protoc to keep in step.

A host's player is watched and what it does is published. A guest's player follows the room: it
loads the room's song paused, says when it is ready, then keeps to the server's clock.

Everything from a room comes from other people: names are cleaned before they are shown, song
ids are checked before they name a file, and cover art is only fetched from YouTube's own hosts.
"""
import asyncio
import gzip
import io
import json
import math
import re
import struct
import time
import urllib.parse

DEFAULT_SERVER = "wss://metroserverx.meowery.eu/ws"
USER_AGENT = "ii-music/1.0"  # who we are: the server's operator can then decide about us
FEATURES = ["replace_queue", "host_sequence", "track_revision", "suggestion_ack", "server_restarting"]
MAX_QUEUE = 100              # upcoming songs a host publishes
RETRY_DELAYS = (1, 2, 4, 8, 15, 30)
RETRY_LIMIT = 30             # about twelve minutes; the server keeps a session for fifteen
VIDEO_ID = re.compile(r"[A-Za-z0-9_-]{11}")
ART_HOSTS = (".googleusercontent.com", ".ggpht.com", ".ytimg.com")
CANT_PLAY = "This song won't play here"
# What the room page can change. `offset` is in milliseconds: how much earlier this computer
# plays than it otherwise would, to make up for slow speakers here or on the other devices.
PREFS = {"auto_approve": False, "auto_accept": False, "sync_volume": False, "join_on_code": True, "offset": 0}
MAX_OFFSET = 2000

# ── protobuf ─────────────────────────────────────────────────────────────────────────────
# name -> {field number: (name, type)}; a type in a list repeats, a message name nests
S, B, U, I, F, Y = "string", "bool", "uint", "int", "float", "bytes"
_USER_EVENT = {1: ("user_id", S), 2: ("username", S)}
_SUGGESTION = {1: ("suggestion_id", S), 2: ("track_info", "Track")}
SCHEMA = {
    "Envelope": {1: ("type", S), 2: ("payload", Y), 3: ("compressed", B)},
    "Track": {1: ("id", S), 2: ("title", S), 3: ("artist", S), 4: ("album", S), 5: ("duration", I),
              6: ("thumbnail", S), 7: ("suggested_by", S)},
    "User": {1: ("user_id", S), 2: ("username", S), 3: ("is_host", B), 4: ("is_connected", B)},
    "State": {1: ("room_code", S), 2: ("host_id", S), 3: ("users", ["User"]), 4: ("current_track", "Track"),
              5: ("is_playing", B), 6: ("position", I), 7: ("last_update", I), 8: ("volume", F),
              9: ("queue", ["Track"]), 10: ("revision", U), 11: ("queue_title", S)},
    # to the server
    "create_room": {1: ("username", S)},
    "join_room": {1: ("room_code", S), 2: ("username", S)},
    "leave_room": {},
    "approve_join": {1: ("user_id", S)},
    "reject_join": {1: ("user_id", S), 2: ("reason", S)},
    "kick_user": {1: ("user_id", S), 2: ("reason", S)},
    "transfer_host": {1: ("new_host_id", S)},
    "playback_action": {1: ("action", S), 2: ("track_id", S), 3: ("position", I), 4: ("track_info", "Track"),
                        5: ("insert_next", B), 6: ("queue", ["Track"]), 7: ("queue_title", S), 8: ("volume", F),
                        9: ("server_time", I), 10: ("revision", U), 11: ("captured_at_server_time", I),
                        12: ("replace_queue", B), 13: ("origin_user_id", S), 14: ("host_sequence", U)},
    "buffer_ready": {1: ("track_id", S), 2: ("track_revision", U)},
    "ping": {1: ("client_time", I), 2: ("sequence", U)},
    "request_sync": {},
    "reconnect": {1: ("session_token", S)},
    "suggest_track": {1: ("track_info", "Track")},
    "approve_suggestion": {1: ("suggestion_id", S)},
    "reject_suggestion": {1: ("suggestion_id", S), 2: ("reason", S)},
    "client_capabilities": {1: ("supports_protobuf", B), 2: ("supports_compression", B),
                            3: ("client_version", S), 4: ("features", [S])},
    # from the server
    "server_capabilities": {1: ("supports_protobuf", B), 2: ("supports_compression", B),
                            3: ("server_version", S), 4: ("features", [S]), 5: ("can_host", B)},
    "room_created": {1: ("room_code", S), 2: ("user_id", S), 3: ("session_token", S)},
    "join_request": _USER_EVENT,
    "join_approved": {1: ("room_code", S), 2: ("user_id", S), 3: ("session_token", S), 4: ("state", "State")},
    "join_rejected": {1: ("reason", S)},
    "user_joined": _USER_EVENT, "user_left": _USER_EVENT,
    "user_reconnected": _USER_EVENT, "user_disconnected": _USER_EVENT,
    "buffer_complete": {1: ("track_id", S)},
    "error": {1: ("code", S), 2: ("message", S)},
    "host_changed": {1: ("new_host_id", S), 2: ("new_host_name", S)},
    "kicked": {1: ("reason", S)},
    "sync_state": {1: ("current_track", "Track"), 2: ("is_playing", B), 3: ("position", I), 4: ("last_update", I),
                   5: ("queue", ["Track"]), 6: ("volume", F), 7: ("revision", U), 8: ("queue_title", S)},
    "pong": {1: ("client_time", I), 2: ("server_receive_time", I), 3: ("server_send_time", I), 4: ("sequence", U)},
    "reconnected": {1: ("room_code", S), 2: ("user_id", S), 3: ("state", "State"), 4: ("is_host", B)},
    "suggestion_received": {1: ("suggestion_id", S), 2: ("from_user_id", S), 3: ("from_username", S),
                            4: ("track_info", "Track")},
    "suggestion_approved": _SUGGESTION, "suggestion_submitted": _SUGGESTION,
    "suggestion_rejected": {1: ("suggestion_id", S), 2: ("reason", S)},
    "server_restarting": {1: ("eta_ms", I), 2: ("reason", S)},
}
SCHEMA["sync_playback"] = SCHEMA["playback_action"]
EMPTY = {S: "", B: False, U: 0, I: 0, F: 0.0, Y: b""}


def _varint(n):
    out = bytearray()
    while True:
        byte, n = n & 0x7F, n >> 7
        out.append(byte | (0x80 if n else 0))
        if not n:
            return bytes(out)


def _read_varint(data, i):
    n = shift = 0
    while True:
        if i >= len(data) or shift > 63:
            raise ValueError("bad varint")
        byte = data[i]
        i += 1
        n |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return n, i
        shift += 7


def encode(name, values):
    out = bytearray()
    for number, (key, kind) in SCHEMA[name].items():
        value = values.get(key)
        if not value:
            continue
        repeated = isinstance(kind, list)
        one = kind[0] if repeated else kind
        for v in value if repeated else [value]:
            if one in (B, U, I):
                out += _varint(number << 3) + _varint(int(v) & 0xFFFFFFFFFFFFFFFF)
            elif one == F:
                out += _varint(number << 3 | 5) + struct.pack("<f", v)
            else:
                raw = v.encode() if one == S else v if one == Y else encode(one, v)
                out += _varint(number << 3 | 2) + _varint(len(raw)) + raw
    return bytes(out)


def decode(name, data):
    fields = SCHEMA[name]
    out = {key: [] if isinstance(kind, list) else EMPTY.get(kind) for key, kind in fields.values()}
    i = 0
    while i < len(data):
        tag, i = _read_varint(data, i)
        number, wire = tag >> 3, tag & 7
        if wire == 0:
            raw, i = _read_varint(data, i)
        elif wire == 2:
            size, i = _read_varint(data, i)
            raw, i = data[i:i + size], i + size
        elif wire in (1, 5):
            size = 8 if wire == 1 else 4
            raw, i = data[i:i + size], i + size
        else:
            raise ValueError("bad wire type")
        if i > len(data):
            raise ValueError("truncated message")
        if number not in fields:
            continue
        key, kind = fields[number]
        one = kind[0] if isinstance(kind, list) else kind
        if wire != (0 if one in (B, U, I) else 5 if one == F else 2):
            raise ValueError("wrong wire type")
        if one == B:
            value = bool(raw)
        elif one == I:
            value = raw - (1 << 64) if raw >= 1 << 63 else raw
        elif one == U:
            value = raw
        elif one == F:
            value = struct.unpack("<f", raw)[0]
        elif one == S:
            value = bytes(raw).decode("utf-8", "replace")
        elif one == Y:
            value = bytes(raw)
        else:
            value = decode(one, raw)
        if isinstance(kind, list):
            out[key].append(value)
        else:
            out[key] = value
    return out


def pack(kind, values, compress):
    payload = encode(kind, values)
    squeeze = compress and len(payload) > 100
    return encode("Envelope", {"type": kind, "payload": gzip.compress(payload) if squeeze else payload,
                               "compressed": squeeze})


def unpack(data):
    envelope = decode("Envelope", data)
    kind, payload = envelope["type"], envelope["payload"]
    if envelope["compressed"]:
        with gzip.GzipFile(fileobj=io.BytesIO(payload)) as f:
            payload = f.read(2 * 1024 * 1024)
    return kind, decode(kind, payload) if kind in SCHEMA else {}


# ── the server's clock ───────────────────────────────────────────────────────────────────

def local_ms():
    return int(time.monotonic() * 1000)


class Clock:
    """The server's time, estimated from pings; the quickest round trips are trusted most."""

    def __init__(self):
        self.offset, self.best = None, math.inf

    def sample(self, sent, received, replied):
        now = local_ms()
        trip = now - sent - (replied - received)
        if not 0 <= trip <= 10000:
            return
        offset = replied + trip / 2 - now
        if self.offset is None:
            self.offset = offset
        elif trip <= self.best + 500:
            self.offset += (offset - self.offset) * (0.3 if trip <= self.best + 50 else 0.05)
        self.best = min(self.best, trip)

    def now(self):
        return None if self.offset is None else int(local_ms() + self.offset)


# ── what other people send ───────────────────────────────────────────────────────────────

def clean_text(text, limit=200):
    """One line, without the characters a notification would read as markup."""
    return " ".join(re.sub(r"[<>&]", "", str(text or "")).split())[:limit]


def clean_name(name):
    return clean_text(name, 30)


def safe_art(url):
    parts = urllib.parse.urlsplit(str(url or ""))
    return url if parts.scheme == "https" and (parts.hostname or "").endswith(ART_HOSTS) else ""


def room_code(text):
    """The code out of what was typed or pasted: the code itself, or a Metrolist invitation."""
    text = str(text or "").strip()
    link = re.search(r"(?:[?&](?:code|r)=|listen-together/)([A-Za-z0-9]+)", text)
    if link:
        text = link.group(1)
    elif "/" in text:
        return ""
    return "".join(c for c in text.upper() if c.isalnum())[:10]


def to_wire(t):
    try:
        ms = max(0, min(int(float(t.get("duration") or 0) * 1000), 86_400_000))
    except (TypeError, ValueError):
        ms = 0
    return {"id": t.get("id", ""), "title": t.get("title") or t.get("id", ""), "artist": t.get("artist", ""),
            "album": t.get("album", ""), "duration": ms, "thumbnail": t.get("art", "")}


def from_wire(w):
    """Our form of a song from the room, or None if its id is not one YouTube would give."""
    if not w or not VIDEO_ID.fullmatch(w["id"]):
        return None
    return {"id": w["id"], "title": clean_text(w["title"]), "artist": clean_text(w["artist"]),
            "album": clean_text(w["album"]), "duration": max(0, min(round(w["duration"] / 1000), 86400)),
            "art": safe_art(w["thumbnail"])}


def from_wire_all(tracks):
    return [t for t in (from_wire(w) for w in tracks) if t]


def server_allowed(url):
    """Encrypted, or on this machine or the local network."""
    parts = urllib.parse.urlsplit(url)
    host = parts.hostname or ""
    if parts.scheme == "wss":
        return bool(host)
    return parts.scheme == "ws" and bool(re.fullmatch(r"localhost|127(\.\d+){3}|10(\.\d+){3}|192\.168(\.\d+){2}", host))


# ── a room ───────────────────────────────────────────────────────────────────────────────

class Room:
    """One membership of one room. `player` is the music daemon."""

    def __init__(self, player, saved_path, notify):
        self.player, self.saved_path, self.notify = player, saved_path, notify
        try:
            saved = json.loads(saved_path.read_text())
        except (OSError, ValueError):
            saved = {}
        self.name = clean_name(saved.get("name"))
        self.server = str(saved.get("server") or DEFAULT_SERVER)
        self.prefs = dict(PREFS)
        stored = saved.get("prefs")
        for key, value in (stored if isinstance(stored, dict) else {}).items():
            if key in PREFS and type(value) is type(PREFS[key]):
                self.prefs[key] = value
        self.task = None
        self.ws = None
        self.own_volume = None     # ours, from before the host's took over
        self.set_to = None         # the volume the room last gave the player
        self.speed = 1.0
        self.reminded = -math.inf
        self.own = None            # the queue we had before a room chose the music
        self.clear()

    def clear(self, error=""):
        self.status, self.role, self.code, self.me, self.token = "off", "", "", "", ""
        self.users, self.requests, self.suggestions = {}, {}, {}
        self.mine = {}             # a guest's suggestions the host hasn't answered
        self.room_volume = None    # the host's, as a guest last heard it
        self.seen_volume = self.sent_volume = None
        self.error, self.note = error, ""
        self.held = False          # a guest who paused for themselves
        self.target = None         # what a guest is following
        self.acked = True
        self.track_revision = 0
        self.settle = 0.0          # no drift correction until a seek has landed
        self.sent = {}             # what a host has published
        self.sequence = 0
        self.compress = False
        self.clock = Clock()

    @property
    def active(self):
        return self.status != "off"

    @property
    def guest(self):
        return self.role == "guest" and self.status in ("in", "reconnecting")

    def public(self):
        return {"status": self.status, "role": self.role, "code": self.code, "me": self.me, "name": self.name,
                "server": self.server, "custom": self.server != DEFAULT_SERVER, "error": self.error,
                "note": self.note, "held": self.held, **self.prefs,
                "mine": [{"id": i, "title": title} for i, title in self.mine.items()],
                "users": [dict(u, id=i) for i, u in self.users.items()],
                "requests": [{"id": i, "name": n} for i, n in self.requests.items()],
                "suggestions": [{"id": i, "from": s["from"], "title": s["track"]["title"],
                                 "artist": s["track"]["artist"]} for i, s in self.suggestions.items()]}

    async def changed(self):
        await self.player.broadcast(False)

    # ── joining and leaving ──
    def remember(self):
        try:
            self.saved_path.parent.mkdir(parents=True, exist_ok=True)
            self.saved_path.write_text(json.dumps({"name": self.name, "server": self.server, "prefs": self.prefs}))
        except OSError:
            pass

    async def command(self, msg):
        """What the Music window asks of the room."""
        op = msg.get("op")
        if op == "hello":
            pass
        elif op in ("create", "join"):
            name = clean_name(msg.get("name"))
            code = room_code(msg.get("code"))
            if not name:
                return await self.refuse("Choose a name to show the others")
            if op == "join" and not code:
                return await self.refuse("Enter the room code")
            server = str(msg.get("server") or "").strip() or DEFAULT_SERVER
            if not server_allowed(server):
                return await self.refuse("The server address must start with wss://")
            await self.leave()
            self.name, self.server = name, server
            self.remember()
            self.status = "connecting"
            self.task = asyncio.ensure_future(self.run(op, code))
        elif op == "leave":
            await self.leave()
        elif op == "set":
            if not await self.set_pref(str(msg.get("key")), msg.get("value")):
                return {"ok": False, "error": "unknown room setting"}
        elif op in ("approve", "reject"):
            await self.admit(str(msg.get("user")), op == "approve")
        elif op == "kick":
            await self.send("kick_user", user_id=str(msg.get("user")))
        elif op == "host":
            await self.send("transfer_host", new_host_id=str(msg.get("user")))
        elif op in ("accept", "dismiss"):
            await self.answer(str(msg.get("suggestion")), op == "accept")
        elif op == "resync":
            self.held, self.settle = False, 0.0
            await self.send("request_sync")
        else:
            return {"ok": False, "error": "unknown room command"}
        await self.changed()
        return {"ok": True}

    async def set_pref(self, key, value):
        if key not in PREFS or type(value) is not type(PREFS[key]):
            return False
        if key == "offset":
            value = max(-MAX_OFFSET, min(value, MAX_OFFSET))
        changed, self.prefs[key] = value != self.prefs[key], value
        self.remember()
        if key == "auto_approve" and value:
            for user in list(self.requests):
                await self.admit(user, True)
        elif key == "auto_accept" and value:
            for ident in list(self.suggestions):
                await self.answer(ident, True)
        elif key == "sync_volume":
            if value:
                await self.follow_volume()
            else:
                await self.restore_volume()
        elif key == "offset" and changed and self.status == "in":
            self.retime()
        return True

    def retime(self):
        """Move to the new timing at once, rather than drifting there."""
        if self.role == "host":
            if self.sent.get("track"):
                self.sent["moved"] = True  # published as a seek, which guests jump to
        elif self.ready() and not self.held and self.target["playing"]:
            self.player.seek_to(self.wanted())
            self.settle = time.monotonic() + 2.0
            self.set_speed(1.0)

    # ── volume ──
    async def set_volume(self, volume):
        p = self.player
        p.volume = volume
        p.send(["set_property", "volume", volume])
        p.dirty = True
        await p.broadcast(False)

    async def follow_volume(self):
        """A guest takes the host's volume, unless muted here."""
        if not self.prefs["sync_volume"] or self.role != "guest" or self.room_volume is None:
            return
        if self.player.volume <= 1:
            return
        if self.own_volume is None:
            self.own_volume = self.player.volume
        self.set_to = round(self.room_volume * 100)
        await self.set_volume(self.set_to)

    async def restore_volume(self):
        """Back to our own volume, unless it has been changed by hand since."""
        own, self.own_volume = self.own_volume, None
        if own is not None and abs(self.player.volume - self.set_to) <= 1:
            await self.set_volume(own)

    def hear_volume(self, volume):
        if math.isfinite(volume):
            self.room_volume = max(0.0, min(volume, 1.0))

    async def refuse(self, why):
        self.error = why
        await self.changed()
        return {"ok": False, "error": why}

    async def leave(self):
        if self.status in ("in", "waiting"):
            await self.send("leave_room")
        task, self.task = self.task, None
        if task and task is not asyncio.current_task():
            task.cancel()
            try:
                await task
            except BaseException:
                pass
        await self.drop()

    async def drop(self, error=""):
        """Out of the room: the player is ours again, with our queue, at its normal speed."""
        self.set_speed(1.0)
        self.clear(error)
        await self.restore_volume()
        await self.restore_queue()

    def keep_queue(self):
        """Put our queue aside before the room's takes its place."""
        p = self.player
        if self.own is None:
            self.own = (list(p.queue), p.index, p.repeat, p.shuffle)

    async def restore_queue(self):
        """The room's song keeps playing; our own songs come back around it."""
        if self.own is None:
            return
        p, current = self.player, self.player.current()
        (queue, index, p.repeat, p.shuffle), self.own = self.own, None
        if current:
            index = max(index, 0)
            queue = ([t for t in queue[:index] if t["id"] != current["id"]] + [current]
                     + [t for t in queue[index:] if t["id"] != current["id"]])
            index = queue.index(current)
        p.queue, p.index = queue, index
        p.save()
        await p.broadcast(True)

    async def fail(self, why):
        await self.drop(why)
        self.notify("Listening together ended", why)
        if self.ws is not None:
            await self.ws.close()
        await self.changed()

    # ── the connection ──
    async def send(self, kind, **values):
        if self.ws is None or self.ws.closed:
            return False
        try:
            await self.ws.send_bytes(pack(kind, values, self.compress))
            return True
        except (ConnectionError, RuntimeError, OSError):
            return False

    async def run(self, mode, code):
        import aiohttp
        attempt = 0
        timeout = aiohttp.ClientTimeout(total=None, connect=15)
        async with aiohttp.ClientSession(headers={"User-Agent": USER_AGENT}, timeout=timeout) as http:
            while self.active:
                helpers = []
                try:
                    async with http.ws_connect(self.server, max_msg_size=4 * 1024 * 1024) as ws:
                        self.ws, self.compress = ws, False
                        await self.send("client_capabilities", supports_protobuf=True, supports_compression=True,
                                        client_version=USER_AGENT, features=FEATURES)
                        if self.token:
                            await self.send("reconnect", session_token=self.token)
                        elif mode == "create":
                            await self.send("create_room", username=self.name)
                        else:
                            self.status = "waiting"
                            await self.send("join_room", room_code=code, username=self.name)
                            await self.changed()
                        helpers = [asyncio.ensure_future(self.ping()), asyncio.ensure_future(self.follow())]
                        async for message in ws:
                            if message.type != aiohttp.WSMsgType.BINARY:
                                continue
                            await self.receive(message.data)
                            if not self.active:
                                break
                            if self.status == "in":
                                attempt = 0
                except (aiohttp.ClientError, OSError, asyncio.TimeoutError, ValueError):
                    pass
                finally:
                    self.ws = None
                    for task in helpers:
                        task.cancel()
                if not self.active:
                    return
                if not self.token or attempt >= RETRY_LIMIT:
                    await self.fail("Couldn't reach the room server" if not self.token
                                    else "Lost the connection to the room")
                    return
                self.status = "reconnecting"
                self.set_speed(1.0)
                await self.changed()
                await asyncio.sleep(RETRY_DELAYS[min(attempt, len(RETRY_DELAYS) - 1)])
                attempt += 1

    async def receive(self, data):
        try:
            kind, payload = unpack(data)
        except (ValueError, OSError, EOFError, struct.error):
            return
        handler = getattr(self, "on_" + kind, None)
        if handler:
            await handler(payload)

    async def ping(self):
        sequence = 0
        while True:
            sequence += 1
            await self.send("ping", client_time=local_ms(), sequence=sequence)
            await asyncio.sleep(2 if sequence < 5 else 15)

    async def on_pong(self, p):
        if p["server_send_time"]:
            self.clock.sample(p["client_time"], p["server_receive_time"], p["server_send_time"])

    async def on_server_capabilities(self, p):
        self.compress = p["supports_compression"]

    async def on_error(self, p):
        code, message = p["code"], clean_text(p["message"])
        if code in ("stale_track", "stale_action", "sync_rate_limited", "stale_revision"):
            return
        if code == "room_not_found":
            await self.fail("No room has that code")
        elif code == "session_not_found":
            await self.fail("The room has ended")
        elif self.status in ("connecting", "waiting", "reconnecting"):
            await self.fail(message or code)
        else:
            self.note = message or code
            await self.changed()

    # ── membership ──
    def member(self, ident, name="", host=False, connected=True):
        self.users[ident] = {"name": clean_name(name) or self.users.get(ident, {}).get("name", ""), "host": host,
                             "connected": connected}

    def members(self, state):
        self.users = {}
        for u in state["users"]:
            self.member(u["user_id"], u["username"], u["is_host"], u["is_connected"])

    async def on_room_created(self, p):
        self.status, self.role = "in", "host"
        self.code, self.me, self.token = p["room_code"], p["user_id"], p["session_token"]
        self.member(self.me, self.name, host=True)
        self.sent = {}
        await self.changed()

    async def on_join_approved(self, p):
        self.status, self.role = "in", "guest"
        self.code, self.me, self.token = p["room_code"], p["user_id"], p["session_token"]
        state = p["state"] or decode("State", b"")
        self.members(state)
        self.held = False
        self.keep_queue()
        await self.apply_state(state)
        await self.changed()

    async def on_join_rejected(self, p):
        await self.fail(clean_text(p["reason"]) or "The host didn't let you in")

    async def on_kicked(self, p):
        await self.fail(clean_text(p["reason"]) or "The host removed you")

    async def on_reconnected(self, p):
        self.status, self.role = "in", "host" if p["is_host"] else "guest"
        self.code, self.me = p["room_code"], p["user_id"]
        state = p["state"] or decode("State", b"")
        self.members(state)
        if self.role == "host":
            track = state["current_track"]
            self.sent = {"track": track["id"], "playing": None, "queue": None} if track else {}
            self.seen_volume = self.sent_volume = None
        else:
            self.target = None
            self.keep_queue()
            await self.apply_state(state)
        await self.changed()

    async def on_join_request(self, p):
        user, name = p["user_id"], clean_name(p["username"]) or "Someone"
        self.requests[user] = name
        if self.prefs["auto_approve"]:
            await self.admit(user, True)
        else:
            asyncio.ensure_future(self.ask(user, name))
        await self.changed()

    async def admit(self, user, yes):
        if self.requests.pop(user, None) is None:
            return
        await self.send("approve_join" if yes else "reject_join", user_id=user)
        await self.changed()

    async def ask(self, user, name):
        """Ask on the desktop, so the host needn't have the Music window open."""
        try:
            proc = await asyncio.create_subprocess_exec(
                "notify-send", "-a", "Music", "-t", "60000", "-A", "yes=Let in", "-A", "no=Decline",
                "--", "Listen together", f"{name} wants to join your room",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
            out, _ = await asyncio.wait_for(proc.communicate(), 90)
        except (OSError, asyncio.TimeoutError):
            return
        choice = out.decode().strip()
        if choice in ("yes", "no"):
            await self.admit(user, choice == "yes")

    async def on_user_joined(self, p):
        self.requests.pop(p["user_id"], None)
        self.member(p["user_id"], p["username"])
        await self.changed()

    async def on_user_left(self, p):
        self.requests.pop(p["user_id"], None)
        self.users.pop(p["user_id"], None)
        await self.changed()

    async def on_user_disconnected(self, p):
        if p["user_id"] in self.users:
            self.users[p["user_id"]]["connected"] = False
        await self.changed()

    async def on_user_reconnected(self, p):
        if p["user_id"] in self.users:
            self.users[p["user_id"]]["connected"] = True
        await self.changed()

    async def on_host_changed(self, p):
        for ident, user in self.users.items():
            user["host"] = ident == p["new_host_id"]
        role = "host" if p["new_host_id"] == self.me else "guest"
        if role != self.role:
            self.role, self.held = role, False
            self.requests, self.suggestions, self.mine = {}, {}, {}
            self.seen_volume = self.sent_volume = None
            self.set_speed(1.0)
            if role == "host":
                await self.restore_volume()
                # Carry on from the room's song rather than restarting it for everyone.
                followed = self.target and self.target["track"]["id"]
                self.sent = {"track": followed, "playing": None, "queue": None} if followed else {}
                self.target = None
                self.notify("Listening together", "You are now the host")
            else:
                self.sent, self.target = {}, None
                self.keep_queue()
                await self.send("request_sync")
        await self.changed()

    # ── suggestions ──
    async def suggest(self, track):
        await self.send("suggest_track", track_info=to_wire(track))
        self.note = f"Suggested “{clean_text(track.get('title'))}” to the host"
        self.notify("Listening together", self.note)

    async def on_suggestion_received(self, p):
        track = from_wire(p["track_info"])
        if not track:
            return
        name = clean_name(p["from_username"]) or "Someone"
        self.suggestions[p["suggestion_id"]] = {"from": name, "track": track}
        if self.prefs["auto_accept"]:
            await self.answer(p["suggestion_id"], True)
            self.notify("Listening together", f"{name} added “{track['title']}”")
        else:
            self.notify("Listening together", f"{name} suggests “{track['title']}”")
        await self.changed()

    async def answer(self, ident, yes):
        suggestion = self.suggestions.pop(ident, None)
        if suggestion is None:
            return
        if yes:
            # The server puts it first in the room's queue; ours has to agree or we would undo that.
            player, track = self.player, suggestion["track"]
            if all(t["id"] != track["id"] for t in player.queue[max(player.index, 0):]):
                player.queue.insert(player.index + 1, track)
                player.save()
                if self.sent.get("queue") is not None:
                    self.sent["queue"] = [t["id"] for t in player.queue[player.index + 1:][:MAX_QUEUE]]
                await player.broadcast(True)
        await self.send("approve_suggestion" if yes else "reject_suggestion", suggestion_id=ident)

    async def on_suggestion_submitted(self, p):
        track = from_wire(p["track_info"])
        if track:
            self.mine[p["suggestion_id"]] = track["title"]
            await self.changed()

    async def on_suggestion_approved(self, p):
        self.mine.pop(p["suggestion_id"], None)
        self.note = "The host added your suggestion"
        self.notify("Listening together", self.note)
        await self.changed()

    async def on_suggestion_rejected(self, p):
        self.mine.pop(p["suggestion_id"], None)
        self.note = "The host passed on your suggestion"
        await self.changed()

    # ── hosting ──
    def stamp(self, seconds_in):
        self.sequence += 1
        return {"position": max(0, int(seconds_in * 1000)), "captured_at_server_time": self.clock.now() or 0,
                "host_sequence": self.sequence}

    async def action(self, name, **values):
        return await self.send("playback_action", action=name, **values)

    async def publish(self):
        """Tell the room what changed in the host's player since last time."""
        p, sent = self.player, self.sent
        # Sent once it has stood still for a moment, so dragging the slider isn't a flood
        if p.volume == self.seen_volume != self.sent_volume:
            if await self.action("set_volume", volume=max(0, min(p.volume, 100)) / 100):
                self.sent_volume = p.volume
        self.seen_volume = p.volume
        current = p.current()
        track = current["id"] if current and (p.loading or p.loaded_id == current["id"]) else None
        if track is None:
            if sent.get("playing"):
                await self.action("pause", track_id=sent["track"], **self.stamp(sent.get("anchor", 0)))
                sent["playing"] = False
            return
        upcoming = p.queue[p.index + 1:][:MAX_QUEUE]
        ids = [t["id"] for t in upcoming]
        if track != sent.get("track"):
            # Sent while it may still be loading here, so the others can start loading too.
            if await self.action("change_track", track_id=track, track_info=to_wire(current),
                                 queue=[to_wire(t) for t in upcoming], replace_queue=True):
                self.sent = {"track": track, "playing": None, "queue": ids}
            return
        if ids != sent.get("queue"):
            if await self.action("sync_queue", queue=[to_wire(t) for t in upcoming]):
                sent["queue"] = ids
        if p.loading:
            return
        playing, now = not p.paused, time.monotonic()
        position = max(0.0, p.position_now() - self.prefs["offset"] / 1000)
        verb = None
        if playing != sent.get("playing"):
            verb = "play" if playing else "pause"
        elif sent.pop("moved", False):
            verb = "seek"
        else:
            expected = sent["anchor"] + (now - sent["at"] if playing else 0)
            if abs(position - expected) > 1.5:
                verb = "seek"
            elif playing and now - sent["at"] > 5:
                verb = "play"  # where we really are, so small drift never adds up
        if verb and await self.action(verb, track_id=track, **self.stamp(position)):
            sent.update(playing=playing, anchor=position, at=now)

    # ── following ──
    def set_speed(self, speed):
        if abs(speed - self.speed) > 0.0005:
            self.speed = speed
            self.player.send(["set_property", "speed", speed])

    def wanted(self):
        """Where the room is in the song now, in seconds."""
        t = self.target
        position, now = t["position"], self.clock.now()
        if t["playing"] and t["at"] and now:
            position += max(0, now - t["at"]) / 1000
        return max(0.0, position + self.prefs["offset"] / 1000)

    def ready(self):
        """Is the room's song the one loaded in our player?"""
        p, t = self.player, self.target
        return bool(t) and not p.loading and p.loaded_id == t["track"]["id"]

    async def load(self, queue, revision):
        """Get the room's song ready, paused. The answer to buffer_ready then places us in it."""
        p, track = self.player, self.target["track"]
        self.acked, self.track_revision = False, revision
        here = p.loaded_id == track["id"] and not p.loading and not p.error
        p.queue = [track] + from_wire_all(queue)
        p.index = 0
        if here:
            p.save()
            await p.broadcast(True)
        else:
            p.loading, p.error, p.loaded_id = True, "", ""  # at once, so nothing takes the old song for this one
            asyncio.ensure_future(p.play_index(0, paused=True))

    async def apply_state(self, state):
        if state.get("volume", 0) > 0:  # zero is also what a server leaves out
            self.hear_volume(state["volume"])
            await self.follow_volume()
        track = from_wire(state["current_track"])
        if not track:
            self.target = None
            self.player.send(["set_property", "pause", True])
            return
        same = self.target and self.target["track"]["id"] == track["id"]
        self.target = {"track": track, "playing": state["is_playing"], "position": state["position"] / 1000,
                       "at": state["last_update"]}
        if same:
            self.sync()
        else:
            await self.load(state["queue"], 0)

    async def on_sync_state(self, p):
        if self.role == "guest":
            await self.apply_state(p)

    async def on_sync_playback(self, p):
        if self.role != "guest":
            return
        action = p["action"]
        if action == "set_volume":
            self.hear_volume(p["volume"])
            await self.follow_volume()
        elif action == "change_track":
            track = from_wire(p["track_info"])
            if not track:
                return
            self.target = {"track": track, "playing": False, "position": p["position"] / 1000,
                           "at": p["server_time"]}
            await self.load(p["queue"], p["revision"])
        elif action in ("play", "pause", "seek") and self.target:
            if p["track_id"] and p["track_id"] != self.target["track"]["id"]:
                return
            playing = self.target["playing"] if action == "seek" else action == "play"
            self.target.update(playing=playing, position=p["position"] / 1000, at=p["server_time"])
            self.sync(jumped=action == "seek")
        elif action in ("queue_add", "queue_remove", "queue_clear", "sync_queue"):
            player = self.player
            current = player.current()
            if current:
                player.queue = [current] + [t for t in from_wire_all(p["queue"]) if t["id"] != current["id"]]
                player.index = 0
                player.save()
                await player.broadcast(True)

    def sync(self, jumped=False):
        """Bring the player to where the room is."""
        p, t = self.player, self.target
        if not self.ready():
            return  # it is placed once it has loaded
        if self.held:
            p.send(["set_property", "pause", True])
            return
        position = self.wanted()
        off = abs(p.position_now() - position)
        if not t["playing"]:
            self.set_speed(1.0)
            p.send(["set_property", "pause", True])
            if off > (0.1 if jumped else 0.5):
                p.seek_to(position)
            return
        if p.paused or jumped or off > 0.75:
            if off > 0.15:
                p.seek_to(position)
            p.send(["set_property", "pause", False])
            self.settle = time.monotonic() + 2.0
            self.set_speed(1.0)

    def correct(self):
        """Close small gaps by playing a touch faster or slower; jump only for large ones."""
        p, t = self.player, self.target
        if not self.ready() or self.held or not t["playing"] or time.monotonic() < self.settle:
            return
        position = self.wanted()
        if t["track"]["duration"] and position >= t["track"]["duration"] - 1:
            return  # the host moves on; nothing to chase at the very end
        if p.paused:
            self.sync()
            return
        drift = position - p.position_now()
        if abs(drift) > 0.75:
            p.seek_to(position + 0.1)
            self.settle = time.monotonic() + 3.0
            self.set_speed(1.0)
        elif abs(drift) > 0.04:
            self.set_speed(1.0 + max(-0.03, min(0.03, drift / 8)))
        elif abs(drift) < 0.02:
            self.set_speed(1.0)

    async def follow(self):
        while True:
            await asyncio.sleep(0.25)
            if self.status != "in":
                continue
            if self.role == "host":
                await self.publish()
                continue
            if not self.ready():
                await self.recover()
                continue
            if not self.acked:
                self.acked = True
                self.sync(jumped=True)
                await self.send("buffer_ready", track_id=self.target["track"]["id"],
                                track_revision=self.track_revision)
            self.correct()

    async def recover(self):
        """The room's song is not in our player: it ended while the room went back, or it failed."""
        p, t = self.player, self.target
        if not t or p.loading or p.loaded_id == t["track"]["id"]:
            return
        if p.error:
            if self.note != CANT_PLAY:
                self.note = CANT_PLAY
                await self.changed()
        elif not p.loaded_id and t["playing"] and self.wanted() < t["track"]["duration"] - 3:
            self.acked, p.loading = False, True
            asyncio.ensure_future(p.play_index(0, paused=True))

    # ── what a guest may do with their own player ──
    async def intercept(self, msg):
        """A guest's playback command. None lets the player handle it as usual."""
        cmd = msg.get("cmd")
        if cmd in ("toggle", "pause", "resume", "stop"):
            # Play means play, going by what is heard rather than by what was pressed before
            self.held = cmd in ("pause", "stop") or (cmd == "toggle" and not self.player.paused)
            self.set_speed(1.0)
            if self.held:
                self.player.send(["set_property", "pause", True])
            elif self.target and not self.target["playing"]:
                self.note = "The host has paused"
                if time.monotonic() - self.reminded > 10:
                    self.reminded = time.monotonic()
                    self.notify("Listening together", self.note)
            else:
                self.settle = 0.0
                self.sync()
        elif cmd in ("play", "enqueue", "mix"):
            tracks = msg.get("tracks") or ([msg["track"]] if msg.get("track") else [])
            if not tracks:
                return {"ok": False, "error": "The host chooses the music in this room"}
            at = min(max(int(msg.get("index", 0) or 0), 0), len(tracks) - 1)
            await self.suggest(tracks[at])
        elif cmd in ("jump", "next", "prev", "seek", "repeat", "shuffle", "remove", "clear"):
            self.note = "The host controls playback"
            if time.monotonic() - self.reminded > 10:  # a button that does nothing should say why
                self.reminded = time.monotonic()
                self.notify("Listening together", self.note)
        else:
            return None
        await self.changed()
        return {"ok": True}
