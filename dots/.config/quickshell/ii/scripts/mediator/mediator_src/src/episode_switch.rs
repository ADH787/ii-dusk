//! The running player's playlist: feeding it the episodes that follow, and changing episode
//! inside it. A front end sends `script-message mediator-goto <episode-id> [torrent]` to mpv's
//! socket; the episode is resolved while the current one keeps playing and then loaded into the
//! same window. A switch that fails leaves, or puts back, what was playing.
use crate::source::{ProviderError, Source};
use crate::native_player::{label, titled_entry, ResolveNext};
use crate::player;
use crate::stream_cache::StreamCache;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::thread::Scope;
use std::time::{Duration, Instant};

pub const MESSAGE: &str = "mediator-goto";
/// `script-message mediator-quality <best|1080|720|480|lowest>`: the same episode, another quality.
pub const QUALITY_MESSAGE: &str = "mediator-quality";

/// Resolves an episode a front end asked for; the flag says a torrent was explicitly accepted.
pub type ResolveGoto<'a> = &'a (dyn Fn(&str, bool) -> Result<(Value, Source), ProviderError> + Sync);
/// Resolves an episode again in the quality named.
pub type Requality<'a> = &'a (dyn Fn(&str, &str) -> Result<(Value, Source), ProviderError> + Sync);
/// Told how a requested switch went: `switching`, then `switched` or `switch_failed`.
pub type Report<'a> = &'a (dyn Fn(Value) + Sync);
/// Stream URL -> (episode id, episode, player title)
pub type ByUrl = HashMap<String, (String, Value, String)>;

struct Feed {
    pending: VecDeque<String>,
    /// Bumped whenever the playlist is replaced, so a slower lookup for the old one is dropped
    generation: u64,
}

/// Set while a switch is loading
struct Held {
    /// the player's own `idle` and `force-window`
    idle: Value,
    window: Value,
    /// what was playing before, to go back to, and how far into it
    back: Option<String>,
    at: Option<f64>,
}

#[derive(PartialEq)]
enum Opened {
    Yes,
    No,
    /// a newer request took over, or the player is closing
    Superseded,
}

pub struct Playlist<'a> {
    sock: &'a str,
    name: &'a str,
    episodes: &'a [Value],
    order: &'a [String],
    by_url: &'a Mutex<ByUrl>,
    done: &'a AtomicBool,
    window: i64,
    /// the stream the player was started with: its user agent and origin hold for the whole run
    first: Source,
    resolve_next: ResolveNext<'a>,
    resolve_goto: Option<ResolveGoto<'a>>,
    requality: Option<Requality<'a>>,
    report: Option<Report<'a>>,
    open_timeout: Duration,
    sources: Mutex<HashMap<String, Source>>,
    feed: Mutex<Feed>,
    latest: AtomicU64,
    held: Mutex<Option<Held>>,
    lookups: AtomicUsize,
    cache: Option<&'a StreamCache>,
    /// stream URL -> the settings handed to the player's script
    handed: Mutex<serde_json::Map<String, Value>>,
}

pub struct Setup<'a> {
    pub sock: &'a str,
    pub name: &'a str,
    pub episodes: &'a [Value],
    pub order: &'a [String],
    pub queue: Vec<String>,
    pub first: Source,
    pub by_url: &'a Mutex<ByUrl>,
    pub done: &'a AtomicBool,
    pub window: i64,
    pub resolve_next: ResolveNext<'a>,
    pub resolve_goto: Option<ResolveGoto<'a>>,
    pub requality: Option<Requality<'a>>,
    pub report: Option<Report<'a>>,
    pub(crate) cache: Option<&'a StreamCache>,
}

/// What an entry needs beyond its address, as mpv option names and values.
fn entry_settings(label: &str, source: &Source) -> Vec<(&'static str, String)> {
    let mut set = vec![("force-media-title", label.to_string())];
    if !source.subtitles.is_empty() {
        set.push(("sub-file", source.subtitles.clone()));
    }
    if !source.audio.is_empty() {
        set.push(("audio-file", source.audio.clone()));
    }
    if source.hls_hint() {
        set.push(("demuxer-lavf-format", "hls".to_string()));
    }
    if source.bandwidth > 0 {
        set.push(("hls-bitrate", source.bandwidth.to_string()));
    }
    if !source.referer.is_empty() {
        set.push(("referrer", source.referer.clone()));
    }
    if source.needs_headers() {
        set.push(("user-agent", source.user_agent().to_string()));
        if let Some(origin) = source.origin_header() {
            set.push(("http-header-fields", format!("Origin: {origin}")));
        }
    }
    set
}

/// The settings as the option string `loadfile` takes.
fn entry_options(label: &str, source: &Source) -> String {
    entry_settings(label, source).iter().map(|(name, value)| format!("{name}={}", player::kv_value(value))).collect::<Vec<_>>().join(",")
}

/// The settings as the properties [`ENTRY_SCRIPT`] sets, where files and headers are lists.
fn entry_properties(label: &str, source: &Source) -> Value {
    Value::Object(entry_settings(label, source).into_iter().map(|(name, value)| match name {
        "sub-file" => ("sub-files".to_string(), json!([value])),
        "audio-file" => ("audio-files".to_string(), json!([value])),
        "http-header-fields" => (name.to_string(), json!([value])),
        _ => (name.to_string(), json!(value)),
    }).collect())
}

/// An mpv entry only has a name before it plays if it came from a playlist file, and such a
/// file cannot carry settings. This script hands them over as the entry opens.
pub(crate) const ENTRY_SCRIPT: &str = r#"mp.set_property_native("user-data/mediator-entry-script", true)
-- the Jellyfin server, and the private file holding the header that signs in to it
local jellyfin = { server = "", auth = "" }
require("mp.options").read_options(jellyfin, "mediator_entries")
mp.add_hook("on_load", 60, function()
    local url = mp.get_property("stream-open-filename")
    local prefix = jellyfin.server .. "/Videos/"
    if jellyfin.server == "" or url:sub(1, #prefix) ~= prefix then
        return
    end
    local file = io.open(jellyfin.auth)
    if not file then
        return
    end
    local token = file:read("*a"):match('X%-Emby%-Token: ([^"\n]+)')
    file:close()
    if token then
        -- for this entry only: the header must never reach another host
        mp.set_property_native("file-local-options/http-header-fields", { "X-Emby-Token: " .. token })
        mp.set_property_native("file-local-options/referrer", "")
    end
end)
mp.add_hook("on_load", 50, function()
    local entries = mp.get_property_native("user-data/mediator-entries")
    local settings = entries and entries[mp.get_property("stream-open-filename")]
    for name, value in pairs(settings or {}) do
        mp.set_property_native("file-local-options/" .. name, value)
    end
end)
"#;

impl<'a> Playlist<'a> {
    pub fn new(s: Setup<'a>) -> Self {
        Playlist {
            sock: s.sock, name: s.name, episodes: s.episodes, order: s.order, by_url: s.by_url, done: s.done, window: s.window,
            first: s.first.clone(),
            resolve_next: s.resolve_next, resolve_goto: s.resolve_goto, requality: s.requality, report: s.report,
            open_timeout: Duration::from_secs(45),
            sources: Mutex::new(HashMap::from([(s.first.url.clone(), s.first)])),
            feed: Mutex::new(Feed { pending: s.queue.into(), generation: 0 }),
            latest: AtomicU64::new(0),
            held: Mutex::new(None),
            lookups: AtomicUsize::new(0),
            cache: s.cache,
            handed: Mutex::new(serde_json::Map::new()),
        }
    }

    /// A source is being looked up, which cannot be interrupted and may take minutes.
    pub fn looking_up(&self) -> bool {
        self.lookups.load(Ordering::SeqCst) > 0
    }

    fn lookup<T>(&self, find: impl FnOnce() -> T) -> T {
        self.lookups.fetch_add(1, Ordering::SeqCst);
        let found = find();
        self.lookups.fetch_sub(1, Ordering::SeqCst);
        found
    }

    fn command(&self, command: &[Value]) -> bool {
        player::ipc_command(self.sock, command, 5.0).map(|r| r["error"] == "success").unwrap_or(false)
    }

    fn get(&self, property: &str) -> Option<Value> {
        let r = player::ipc_command(self.sock, &[json!("get_property"), json!(property)], 5.0)?;
        (r["error"] == "success").then(|| r["data"].clone())
    }

    fn nap(&self, time: Duration) {
        let end = Instant::now() + time;
        while Instant::now() < end && !self.done.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn wait_for_player(&self) {
        for _ in 0..200 {
            if std::path::Path::new(self.sock).exists() || self.done.load(Ordering::SeqCst) {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    /// The episodes that follow `episode_id`.
    fn after(&self, episode_id: &str) -> VecDeque<String> {
        let from = self.order.iter().position(|x| x == episode_id).map(|p| p + 1).unwrap_or(self.order.len());
        self.order[from..].iter().cloned().collect()
    }

    // ── feeding ─────────────────────────────────────────────────────────────

    /// Keeps `window` episodes ahead of the one playing.
    pub fn feed(&self) {
        self.wait_for_player();
        while !self.done.load(Ordering::SeqCst) {
            let job = {
                let mut feed = self.feed.lock().unwrap();
                let ahead = || {
                    let at = self.get("playlist-pos")?.as_i64().filter(|p| *p >= 0)?;
                    Some(self.get("playlist-count")?.as_i64()? - at - 1)
                };
                if !feed.pending.is_empty() && ahead().map(|n| n < self.window).unwrap_or(false) {
                    let generation = feed.generation;
                    feed.pending.pop_front().map(|e| (e, generation))
                } else {
                    None
                }
            };
            let Some((episode_id, generation)) = job else {
                self.nap(Duration::from_secs(2));
                continue;
            };
            let found = self.lookup(|| (self.resolve_next)(&episode_id));
            let mut feed = self.feed.lock().unwrap();
            if feed.generation != generation || self.done.load(Ordering::SeqCst) {
                continue;
            }
            let added = match found {
                Ok((episode, source)) => self.append(&episode_id, episode, source),
                Err(_) => false,
            };
            if !added {
                feed.pending.clear(); // stop here rather than skip around it
            }
        }
    }

    fn remember(&self, episode_id: &str, episode: Value, source: &Source) -> String {
        let title = label(self.name, &episode);
        self.sources.lock().unwrap().insert(source.url.clone(), source.clone());
        self.by_url.lock().unwrap().insert(source.url.clone(), (episode_id.to_string(), episode, title.clone()));
        title
    }

    fn append(&self, episode_id: &str, episode: Value, source: Source) -> bool {
        let source = self.cache_source(episode_id, source);
        let title = self.remember(episode_id, episode, &source);
        // its own files, and headers the player was not started with, need settings of its own
        let other_headers = source.needs_headers()
            && (source.origin_header() != self.first.origin_header() || source.referer_origin() != self.first.referer_origin() || source.user_agent() != self.first.user_agent());
        let own = !source.subtitles.is_empty() || !source.audio.is_empty() || source.hls_hint() || source.edl || source.bandwidth > 0 || other_headers;
        if !self.hand_over(&source.url, own.then(|| entry_properties(&title, &source))) && own {
            // without them it would not play: a nameless entry is the lesser fault
            return self.command(&[json!("loadfile"), json!(source.url), json!("append"), json!(-1), json!(entry_options(&title, &source))]);
        }
        // a one-entry m3u gives the playlist menu the episode's name, not its URL
        titled_entry(&title, &source.url).map(|f| self.command(&[json!("loadlist"), json!(f), json!("append")])).unwrap_or(false)
    }

    /// Leaves an entry's settings where [`ENTRY_SCRIPT`] looks for them, or takes an older load's
    /// away: the script has the last word over `loadfile`'s options. False without the script.
    fn hand_over(&self, url: &str, properties: Option<Value>) -> bool {
        let mut handed = self.handed.lock().unwrap();
        match properties {
            Some(properties) => { handed.insert(url.to_string(), properties); }
            None => { handed.remove(url); }
        }
        self.get("user-data/mediator-entry-script").is_some()
            && self.command(&[json!("set_property"), json!("user-data/mediator-entries"), Value::Object(handed.clone())])
    }

    fn cache_source(&self, episode_id: &str, source: Source) -> Source {
        match self.cache {
            Some(cache) => cache.wrap(episode_id, source),
            None => source,
        }
    }

    // ── switching ───────────────────────────────────────────────────────────

    /// Listens for requests until the player closes; each one runs beside the listener, so a
    /// newer request can overtake a slow one.
    pub fn listen<'scope, 'env>(&'scope self, scope: &'scope Scope<'scope, 'env>) {
        self.wait_for_player();
        while !self.done.load(Ordering::SeqCst) {
            let Ok(stream) = std::os::unix::net::UnixStream::connect(self.sock) else {
                self.nap(Duration::from_millis(500));
                continue;
            };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(1)));
            let mut reader = BufReader::new(stream);
            let mut line = Vec::new();
            while !self.done.load(Ordering::SeqCst) {
                match reader.read_until(b'\n', &mut line) {
                    Ok(0) => break, // mpv went away; the outer loop reconnects if it comes back
                    Ok(_) => {
                        let msg = serde_json::from_slice::<Value>(&line).unwrap_or(Value::Null);
                        line.clear();
                        if msg["event"] != "client-message" {
                            continue;
                        }
                        if msg["args"][0] == QUALITY_MESSAGE && self.requality.is_some() {
                            let Some(quality) = msg["args"][1].as_str().map(String::from) else { continue };
                            let ticket = self.latest.fetch_add(1, Ordering::SeqCst) + 1;
                            self.tell(json!({"ok": true, "quality_switching": quality}));
                            scope.spawn(move || self.change_quality(&quality, ticket));
                            continue;
                        }
                        if msg["args"][0] != MESSAGE {
                            continue;
                        }
                        let Some(episode_id) = msg["args"][1].as_str().filter(|e| !e.is_empty()).map(String::from) else { continue };
                        let torrent = msg["args"][2] == "torrent";
                        let ticket = self.latest.fetch_add(1, Ordering::SeqCst) + 1;
                        self.tell(json!({"ok": true, "switching": episode_id}));
                        scope.spawn(move || self.switch(&episode_id, torrent, ticket));
                    }
                    // a partial line stays in `line` and is finished by the next read
                    Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => continue,
                    Err(_) => break,
                }
            }
            self.nap(Duration::from_millis(200));
        }
    }

    fn tell(&self, message: Value) {
        if let Some(report) = self.report {
            report(message);
        }
    }

    fn osd(&self, text: &str, millis: u64) {
        self.command(&[json!("show-text"), json!(text), json!(millis)]);
    }

    fn stale(&self, ticket: u64) -> bool {
        self.latest.load(Ordering::SeqCst) != ticket || self.done.load(Ordering::SeqCst)
    }

    fn playing(&self) -> (Option<String>, Option<String>) {
        let path = self.get("path").and_then(|p| p.as_str().map(String::from));
        let episode = path.as_ref().and_then(|p| self.by_url.lock().unwrap().get(p).map(|v| v.0.clone()));
        (path, episode)
    }

    /// The playlist position and URL of this episode, when it is already queued further on.
    fn queued_ahead(&self, episode_id: &str) -> Option<(usize, String)> {
        let list = self.get("playlist")?;
        let list = list.as_array()?;
        let at = list.iter().position(|e| e["current"] == true)?;
        let known = self.by_url.lock().unwrap();
        list.iter().enumerate().skip(at + 1).find_map(|(i, e)| {
            let url = e["filename"].as_str()?;
            (known.get(url)?.0 == episode_id).then(|| (i, url.to_string()))
        })
    }

    /// Without this, a stream that will not open would end the playlist and close the window.
    /// A request overtaken while loading keeps the first one's way back.
    fn hold_open(&self, back: Option<String>) {
        let mut held = self.held.lock().unwrap();
        if held.is_none() {
            let idle = self.get("idle").unwrap_or(json!(false));
            let window = self.get("force-window").unwrap_or(json!(false));
            let at = self.get("time-pos").and_then(|t| t.as_f64());
            *held = Some(Held { idle, window, back, at });
        }
        self.command(&[json!("set_property"), json!("idle"), json!("yes")]);
        self.command(&[json!("set_property"), json!("force-window"), json!("yes")]);
    }

    fn let_go(&self) {
        if let Some(held) = self.held.lock().unwrap().take() {
            self.command(&[json!("set_property"), json!("idle"), held.idle]);
            self.command(&[json!("set_property"), json!("force-window"), held.window]);
        }
    }

    /// Puts back what was playing before a switch that did not work out.
    fn go_back(&self, feed: &mut Feed, failed: Option<&str>, ticket: u64) {
        let Some((back, at)) = self.held.lock().unwrap().as_ref().map(|h| (h.back.clone(), h.at)) else { return };
        let Some(back) = back else { return };
        let episode = self.by_url.lock().unwrap().get(&back).map(|v| v.0.clone());
        feed.generation += 1;
        feed.pending = episode.map(|e| self.after(&e)).unwrap_or_default();
        if self.replace(&back, at) && self.wait_open(&back, failed, ticket) == Opened::Yes {
            self.let_go();
        }
    }

    fn wait_open(&self, url: &str, previous: Option<&str>, ticket: u64) -> Opened {
        let end = Instant::now() + self.open_timeout;
        let mut idle = 0;
        while Instant::now() < end {
            if self.stale(ticket) {
                return Opened::Superseded;
            }
            idle = if self.get("idle-active") == Some(json!(true)) { idle + 1 } else { 0 };
            if idle >= 2 {
                return Opened::No;
            }
            match self.get("path").as_ref().and_then(Value::as_str) {
                Some(path) if path == url => {
                    if self.get("duration").is_some() || self.get("time-pos").is_some() {
                        return Opened::Yes;
                    }
                }
                // mpv gave up on it and moved to another entry
                Some(path) if Some(path) != previous => return Opened::No,
                _ => {}
            }
            std::thread::sleep(Duration::from_millis(150));
        }
        Opened::No
    }

    fn replace(&self, url: &str, at: Option<f64>) -> bool {
        let Some(source) = self.sources.lock().unwrap().get(url).cloned() else { return false };
        let title = self.by_url.lock().unwrap().get(url).map(|v| v.2.clone()).unwrap_or_else(|| self.name.to_string());
        self.hand_over(url, None);
        let mut options = entry_options(&title, &source);
        if let Some(at) = at.filter(|at| *at > 0.0) {
            options.push_str(&format!(",start={at:.2}"));
        }
        self.command(&[json!("loadfile"), json!(url), json!("replace"), json!(-1), json!(options)])
    }

    // ── quality ─────────────────────────────────────────────────────────────

    /// Says which picture is playing, whenever that changes.
    pub fn watch_video(&self) {
        self.wait_for_player();
        let mut said = None;
        while !self.done.load(Ordering::SeqCst) {
            let path = self.get("path").and_then(|p| p.as_str().map(String::from));
            let picture = self.get("video-params").map(|v| crate::source::rung(v["w"].as_i64().unwrap_or(0), v["h"].as_i64().unwrap_or(0)));
            if let (Some(path), Some(height)) = (path, picture.filter(|h| *h > 0)) {
                let now = Some((path.clone(), height));
                if said != now {
                    said = now;
                    self.tell(json!({"ok": true, "video": height, "url": path}));
                }
            }
            self.nap(Duration::from_secs(1));
        }
    }

    /// Looks up the episodes that follow again: what is queued has the old quality.
    fn requeue(&self, feed: &mut Feed, episode_id: &str) {
        self.command(&[json!("playlist-clear")]); // all but the one playing
        feed.generation += 1;
        feed.pending = self.after(episode_id);
    }

    /// Plays this episode in another quality, from where it is. It keeps playing while a link is
    /// looked for, and stays when nothing different turns up.
    fn change_quality(&self, quality: &str, ticket: u64) {
        let Some(requality) = self.requality else { return };
        let failed = |reason: &str| self.tell(json!({"ok": true, "quality_failed": quality, "reason": reason}));
        let Some(episode_id) = self.playing().1 else { return failed("nothing is playing") };
        let name = match quality {
            "best" | "lowest" => format!("the {quality} quality"),
            _ => format!("{quality}p"),
        };
        self.osd(&format!("Looking for {name}\u{2026}"), 600_000);
        let found = self.lookup(|| requality(&episode_id, quality));
        if self.stale(ticket) {
            return;
        }
        let mut feed = self.feed.lock().unwrap();
        if self.stale(ticket) {
            return;
        }
        let (previous, playing) = self.playing();
        if playing.as_deref() != Some(episode_id.as_str()) {
            // the player moved on during the lookup: the new quality starts with what follows
            if let Some(now) = playing {
                self.requeue(&mut feed, &now);
            }
            self.osd("", 1);
            return failed("the episode changed meanwhile; it applies from the next one");
        }
        let (episode, source) = match found {
            Ok(found) => found,
            Err(e) => {
                self.osd("Couldn't change the quality", 5000);
                return failed(&e.0);
            }
        };
        let now = previous.as_ref().and_then(|p| self.sources.lock().unwrap().get(p).map(|s| s.height)).unwrap_or(0);
        if source.height != 0 && source.height == now {
            self.requeue(&mut feed, &episode_id);
            self.osd(&format!("Playing {now}p"), 3000);
            return self.tell(json!({"ok": true, "quality_kept": quality, "height": now}));
        }
        let source = self.cache_source(&episode_id, source);
        let (url, height) = (source.url.clone(), source.height);
        self.hold_open(previous.clone());
        self.remember(&episode_id, episode, &source);
        feed.generation += 1;
        feed.pending = self.after(&episode_id);
        let at = self.get("time-pos").and_then(|t| t.as_f64());
        let accepted = self.replace(&url, at);
        match if accepted { self.wait_open(&url, previous.as_deref(), ticket) } else { Opened::No } {
            Opened::Yes => {
                self.let_go();
                self.osd(&if height > 0 { format!("Playing {height}p") } else { String::new() }, 3000);
                self.tell(json!({"ok": true, "quality_switched": quality, "height": height}));
            }
            Opened::Superseded => {}
            Opened::No => {
                failed("that stream would not open");
                self.go_back(&mut feed, Some(&url), ticket);
                self.osd("Couldn't change the quality", 5000);
            }
        }
    }

    fn switch(&self, episode_id: &str, torrent: bool, ticket: u64) {
        let title = self.episodes.iter().find(|e| e["id"] == episode_id).map(|e| label(self.name, e)).unwrap_or_else(|| self.name.to_string());
        if self.playing().1.as_deref() == Some(episode_id) {
            self.osd("", 1);
            self.tell(json!({"ok": true, "switched": episode_id}));
            return;
        }
        self.osd(&format!("Loading {title}\u{2026}"), 600_000);
        // Already queued: move there. Otherwise look it up while the current one keeps playing.
        let queued = self.queued_ahead(episode_id);
        let found = match &queued {
            Some(_) => None,
            None => Some(self.lookup(|| match self.resolve_goto {
                Some(resolve) => resolve(episode_id, torrent),
                None => (self.resolve_next)(episode_id),
            })),
        };
        if self.stale(ticket) {
            return;
        }
        let mut feed = self.feed.lock().unwrap();
        if self.stale(ticket) {
            return;
        }
        let previous = self.playing().0;
        let (url, accepted) = match (queued, found) {
            (Some((index, url)), _) => {
                self.hold_open(previous.clone());
                let accepted = self.command(&[json!("playlist-play-index"), json!(index)]);
                (url, accepted)
            }
            (None, Some(Ok((episode, source)))) => {
                let source = self.cache_source(episode_id, source);
                self.remember(episode_id, episode, &source);
                self.hold_open(previous.clone());
                feed.generation += 1;
                feed.pending = self.after(episode_id);
                let accepted = self.replace(&source.url, None);
                (source.url, accepted)
            }
            (None, Some(Err(e))) => {
                self.tell(json!({"ok": true, "switch_failed": episode_id, "reason": e.0}));
                // an overtaken request may have left its own half-loaded
                self.go_back(&mut feed, previous.as_deref(), ticket);
                self.osd(&format!("Couldn't load {title}"), 5000);
                return;
            }
            (None, None) => return,
        };
        let opened = if accepted { self.wait_open(&url, previous.as_deref(), ticket) } else { Opened::No };
        match opened {
            Opened::Yes => {
                self.let_go();
                self.osd(&title, 2000);
                self.tell(json!({"ok": true, "switched": episode_id}));
            }
            Opened::Superseded => {}
            Opened::No => {
                self.tell(json!({"ok": true, "switch_failed": episode_id, "reason": "the stream would not open", "url": url}));
                self.go_back(&mut feed, Some(&url), ticket);
                self.osd(&format!("Couldn't load {title}"), 5000);
            }
        }
    }
}
