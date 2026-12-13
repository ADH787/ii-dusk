//! Playing a native (online) episode: Stremio movies and series, and provider anime
//! (port of `mediator/native_play.py`). Resolves the stream, starts mpv through `Provider::play`,
//! queues the episodes after it, and pushes finished episodes to AniList.
use crate::{anilist, anime};
use crate::source::{ProviderError, Source};
use crate::config::{Config, Streaming};
use crate::errors::StreamError;
use crate::native_player::{self, Play};
use crate::stremio::{self, Endpoints};
use serde_json::{json, Value};
use std::sync::Mutex;
use std::time::Duration;

/// Prefix of the error `run` returns when a direct stream failed and the user should decide.
const DIRECT_FAILED: &str = "\u{1}direct-failed:";

pub const QUEUE_WINDOW: i64 = 2; // episodes kept queued behind the one playing

/// How long the detached stopper waits before stopping an idle Stremio server.
pub const STOP_DELAY: f64 = 90.0;

/// How long a direct stream may take to show a picture.
const START_LIMIT: f64 = 45.0;
/// Other servers tried when an anime stream will not open.
const SERVER_RETRIES: usize = 2;

fn start_limit() -> Duration {
    let secs = std::env::var("MEDIATOR_START_TIMEOUT").ok().and_then(|v| v.parse::<f64>().ok()).filter(|s| *s > 0.0 && s.is_finite());
    Duration::from_secs_f64(secs.unwrap_or(START_LIMIT))
}

pub fn provider_json(value: &Value) {
    println!("{}", value);
}

/// (AniList id, season, total) for a provider title, when an exact match exists.
pub fn native_media_mapping(cfg: &Config, title: &str) -> (i64, i64, i64) {
    if cfg.anilist.token.is_empty() || title.is_empty() {
        return (0, 0, 0);
    }
    let client = anilist::Client::new(&cfg.anilist.token, cfg.anilist.user_id);
    match client.search_media(title, None, false) {
        Ok(Some(m)) => (
            m["id"].as_i64().unwrap_or(0),
            if m["format"] == "MOVIE" { 0 } else { 1 },
            m["episodes"].as_i64().unwrap_or(0),
        ),
        _ => (0, 0, 0),
    }
}

pub struct Mapping {
    pub anilist_id: i64,
    pub season: i64,
    pub total: i64,
}

/// The callback run when an episode counts as watched.
pub fn native_sync_callback<'a>(cfg: &'a Config, mut m: Mapping, disabled: bool, lazy_title: String) -> Box<dyn FnMut(&Value) + 'a> {
    Box::new(move |state: &Value| {
        if disabled || cfg.anilist.token.is_empty() {
            return;
        }
        if !lazy_title.is_empty() && m.anilist_id == 0 {
            // looked up now, when the episode is finished, so starting playback never waits for AniList
            let (id, s, t) = native_media_mapping(cfg, &lazy_title);
            if id != 0 {
                m.anilist_id = id;
                m.season = s;
                if m.total == 0 {
                    m.total = t;
                }
            }
        }
        let n = |v: &Value| v.as_i64().unwrap_or(0);
        let or = |a: i64, b: i64| if a != 0 { a } else { b };
        let text = |k: &str| state[k].as_str().unwrap_or("").to_string();
        let outcome = anilist::push_online(
            &text("show_id"), &text("title"), &state["episode_number"], cfg,
            or(m.anilist_id, n(&state["anilist_id"])), or(m.season, n(&state["season"])), or(m.total, n(&state["total"])), None);
        if !outcome.errors.is_empty() {
            eprintln!("AniList: {}", outcome.errors.join("; "));
        } else if let Some(save) = outcome.saves.last() {
            eprintln!("AniList: episode {} -> {}", save.progress, save.status.as_deref().unwrap_or("None"));
        } else if let Some(s) = outcome.skipped.first() {
            eprintln!("AniList: {}", s.reason);
        }
    })
}

#[derive(Clone)]
pub struct Options {
    pub title: String,
    pub poster: String,
    pub dub: bool,
    pub quality: String,
    pub start: Option<f64>,
    pub anilist_id: i64,
    pub season: i64,
    pub total: i64,
    pub no_sync: bool,
    pub dry_run: bool,
    pub json_output: bool,
    pub lazy_title: String,
    pub queue_next: bool,
    /// the user agreed to a torrent after the direct stream failed
    pub allow_torrent: bool,
}
impl Default for Options {
    fn default() -> Self {
        Options { title: String::new(), poster: String::new(), dub: false, quality: String::new(), start: None, anilist_id: 0, season: 0, total: 0,
            no_sync: false, dry_run: false, json_output: false, lazy_title: String::new(), queue_next: true, allow_torrent: false }
    }
}

fn to_source(ep: &Endpoints, stream: &Value) -> Result<Source, StreamError> {
    // a direct stream carries its headers and files; a torrent only an address on the server
    let mut s = Source::from_json(stream).unwrap_or_default();
    s.url = stremio::stream_url(ep, stream)?;
    s.quality = stream["quality"].as_str().filter(|q| !q.is_empty()).unwrap_or("best").into();
    Ok(s)
}

/// Play one native episode; returns the process exit code. Errors are printed like the Python CLI.
pub fn native_play(cfg: &Config, provider_id: &str, episode_id: &str, o: Options) -> i32 {
    let (provider_id, episode_id) = &crate::native_progress::current_ids(provider_id, episode_id);
    let ep = Endpoints::default();
    let is_stremio = stremio::is_show(provider_id);
    let session = if is_stremio && !o.dry_run { stremio::register_session() } else { None };
    // what this process still owes once playing is over
    let end_session = || {
        stremio::unregister_session(session.as_ref());
        if is_stremio && !o.dry_run {
            stremio::schedule_stop(STOP_DELAY);
        }
    };
    let leave = || {
        end_session();
        std::process::exit(0);
    };
    let mut result = run(cfg, &ep, provider_id, episode_id, &o, is_stremio, &leave, true);
    if let Err(ProviderError(m)) = &result {
        if let Some(reason) = m.strip_prefix(DIRECT_FAILED) {
            if !o.json_output && confirm_torrent(reason) {
                result = run(cfg, &ep, provider_id, episode_id, &Options { allow_torrent: true, ..o.clone() }, is_stremio, &leave, false);
            }
        }
    }
    let code = match result {
        Ok(c) => c,
        Err(e) if e.0.starts_with(DIRECT_FAILED) => {
            let reason = e.0.trim_start_matches(DIRECT_FAILED).to_string();
            if o.json_output {
                // the GUI offers "play a torrent instead" and calls again with --allow-torrent
                provider_json(&json!({"ok": false, "direct_failed": true, "reason": reason, "error": format!("The direct stream failed: {reason}")}));
            } else {
                eprintln!("mediator: the direct stream failed: {reason} (rerun with --allow-torrent to use a torrent)");
            }
            3
        }
        Err(e) => {
            if o.json_output {
                provider_json(&json!({"ok": false, "error": e.0}));
                1
            } else {
                eprintln!("mediator: {}", e.0);
                1
            }
        }
    };
    end_session();
    code
}

/// Ask on the terminal whether a torrent should stand in for the failed direct stream.
fn confirm_torrent(reason: &str) -> bool {
    use std::io::{BufRead, IsTerminal, Write};
    if !(std::io::stdin().is_terminal() && std::io::stderr().is_terminal()) {
        return false;
    }
    eprint!("mediator: the direct stream failed: {reason}\nPlay a torrent instead? [Y/n] ");
    let _ = std::io::stderr().flush();
    let mut line = String::new();
    std::io::stdin().lock().read_line(&mut line).is_ok() && !matches!(line.trim().to_lowercase().as_str(), "n" | "no")
}

/// What a GUI client is told about a switch: the failing URL is replaced by `direct`.
fn switch_report(mut message: Value, ask: bool, server: &str) -> Value {
    // the picture being played: the front end only needs to know whether it is a direct stream
    if message.get("video").is_some() {
        let url = message.as_object_mut().and_then(|m| m.remove("url")).and_then(|u| u.as_str().map(String::from)).unwrap_or_default();
        message["direct"] = json!(!url.starts_with(server));
        return message;
    }
    if message.get("quality_failed").is_some() {
        let reason = message["reason"].as_str().unwrap_or("").trim_start_matches(DIRECT_FAILED).to_string();
        message["reason"] = json!(reason);
        return message;
    }
    if message.get("switch_failed").is_none() {
        return message;
    }
    let url = message.as_object_mut().and_then(|m| m.remove("url")).and_then(|u| u.as_str().map(String::from));
    let reason = message["reason"].as_str().unwrap_or("").to_string();
    let direct = match (reason.strip_prefix(DIRECT_FAILED), url) {
        (Some(rest), _) => {
            message["reason"] = json!(rest);
            true
        }
        (None, Some(url)) => ask && !url.starts_with(server),
        (None, None) => false,
    };
    message["direct"] = json!(direct);
    message
}

/// A status line for GUI clients (`stream-play --json`): what the resolver is doing right now.
fn progress(o: &Options, text: &str) {
    if o.json_output && !o.dry_run {
        provider_json(&json!({"ok": true, "progress": text}));
    } else if !o.dry_run && std::io::IsTerminal::is_terminal(&std::io::stderr()) {
        eprintln!("{text}");
    }
}

/// Direct streams and nothing else, without asking anyone.
fn direct_only(cfg: &Config) -> Streaming {
    Streaming { hls: true, prefer_stremio: false, stremio: false, ask_before_torrent: false, ..cfg.streaming.clone() }
}

fn run(cfg: &Config, ep: &Endpoints, provider_id: &str, episode_id: &str, o: &Options, is_stremio: bool, leave: &dyn Fn(), try_cache: bool) -> Result<i32, ProviderError> {
    let kind = if is_stremio && provider_id.matches(':').count() >= 2 { provider_id.split(':').nth(1).unwrap_or("") } else { "" };
    let speed = cfg.speed_for(match kind { "series" => "shows", "movie" => "movies", _ => "anime" });
    let mut direct: Option<(Vec<Value>, Value, Source)> = None;
    // the quality of direct streams: asked for on the command line, else the setting; the player
    // may change it while it runs
    let wanted = Mutex::new(crate::config::quality_name(&o.quality).unwrap_or_else(|| cfg.streaming.quality.clone()));
    let with_quality = |base: &Streaming| Streaming { quality: wanted.lock().unwrap().clone(), remote_only: cfg.player == "syncplay", ..base.clone() };
    // direct stream first with torrents behind it: tell the user instead of switching silently
    let ask = is_stremio && !o.dry_run && !o.allow_torrent && cfg.player != "syncplay" && cfg.streaming.hls && cfg.streaming.stremio
        && !cfg.streaming.prefer_stremio && cfg.streaming.ask_before_torrent;
    let cache_quality = if is_stremio { wanted.lock().unwrap().clone() }
        else if o.quality.is_empty() { "best".into() } else { o.quality.clone() };
    // what of this series is on disk or on the Jellyfin server
    let series = Some(provider_id).filter(|_| kind == "series").and_then(|show| {
        let title = Some(o.title.clone()).filter(|t| !t.is_empty())
            .or_else(|| crate::native_progress::load_episode(show, episode_id)["title"].as_str().map(String::from)).unwrap_or_default();
        crate::series::Series::find(cfg, show, &title)
    });
    if series.is_some() && !o.dry_run {
        let cfg = cfg.clone();
        std::thread::spawn(move || crate::series::refresh(&cfg, crate::state::State::open(&crate::state::default_path()).ok().as_ref()));
    }

    // the player only signs in to Jellyfin when the server has this show
    let signed_in = cfg.player != "syncplay" && series.as_ref().is_some_and(|s| s.remote().is_some());

    // A downloaded episode is played from disk: at the start, queued behind another, or switched
    // to. In a Syncplay room only when playback.syncplay_downloads is on (members match files by
    // name, so a friend without the file cannot join), and not over a stream picked by hand.
    let downloaded = |eid: &str| -> Option<(Vec<Value>, Value, Source)> {
        let picked = is_stremio && stremio::recall(provider_id, eid).is_some_and(|s| s["chosen"] == true);
        if (cfg.player == "syncplay" && !cfg.syncplay_downloads) || picked {
            return None;
        }
        let has = |state: &Value| state["show_id"] == *provider_id && state["episodes"].as_array().is_some_and(|l| l.iter().any(|e| e["id"] == eid));
        let saved = Some(crate::native_progress::load_episode(provider_id, eid)).filter(has)
            .or_else(|| crate::native_progress::recent(usize::MAX).into_iter().find(has));
        let mut list = saved.as_ref().and_then(|s| s["episodes"].as_array().cloned()).unwrap_or_default();
        let title = if o.title.is_empty() { saved.as_ref().and_then(|s| s["title"].as_str()).unwrap_or("").to_string() } else { o.title.clone() };
        let find = |list: &[Value]| list.iter().find(|e| e["id"] == eid).cloned();
        // by job first: it needs no episode list, so nothing is fetched for what was not downloaded
        let number = find(&list).and_then(|e| e["number"].as_str().map(String::from)).unwrap_or_default();
        // disk first, then the server; a Syncplay room cannot sign in to someone else's server
        let source = match crate::download::local_file(cfg, provider_id, eid, &title, &number, o.dub) {
            Some(file) => Source::new(file.to_string_lossy()),
            None => series.as_ref().filter(|_| signed_in).and_then(|s| s.server_source(crate::series::number_of(eid)?))?,
        };
        if find(&list).is_none() {
            list = match &series {
                // what is owned is enough to play it, when the online list cannot be had
                Some(series) => series.episodes(crate::series::online_list(provider_id, eid)),
                None if is_stremio => stremio::episodes(ep, provider_id).ok()?,
                None => anime::episodes(provider_id).ok()?,
            };
        }
        let episode = find(&list)?;
        Some((list, episode, source))
    };
    if try_cache && !o.allow_torrent {
        direct = downloaded(episode_id);
        if direct.is_some() {
            progress(o, if direct.as_ref().is_some_and(|d| d.2.private) { "Opening from Jellyfin…" } else { "Opening the download…" });
        }
    }
    let mut cached = None;
    if direct.is_none() && try_cache && cfg.keep_streams && cfg.player != "syncplay" && !o.dry_run && !o.allow_torrent && kind != "movie"
        && (!is_stremio || (cfg.streaming.hls && !cfg.streaming.prefer_stremio
            && !stremio::recall(provider_id, episode_id).is_some_and(|s| s["chosen"] == true))) {
        let saved = crate::native_progress::load_episode(provider_id, episode_id);
        let start = o.start.unwrap_or_else(|| native_player::resume_point(&saved, provider_id, episode_id));
        if saved["show_id"] == provider_id && saved["episode_id"] == episode_id {
            if let Some((cache, source)) = crate::stream_cache::StreamCache::resume(provider_id, episode_id, &cache_quality, o.dub, start) {
                let episodes = saved["episodes"].as_array().cloned().unwrap_or_default();
                if let Some(episode) = episodes.iter().find(|entry| entry["id"] == episode_id).cloned() {
                    progress(o, "Opening from cache…");
                    direct = Some((episodes, episode, source));
                    cached = Some(cache);
                }
            }
        }
    }
    if is_stremio && direct.is_none() {
        progress(o, if o.allow_torrent || !cfg.streaming.hls || cfg.streaming.prefer_stremio { "Finding a torrent…" } else { "Finding a direct stream…" });
        let hand_picked = stremio::recall(provider_id, episode_id).map(|s| s["chosen"].as_bool().unwrap_or(false)).unwrap_or(false);
        let direct_first = ask && !hand_picked;
        let st = if direct_first { direct_only(cfg) } else { cfg.streaming.clone() };
        let r = stremio::resolve(ep, provider_id, episode_id, Some(&with_quality(&st))).map_err(|e| {
            if direct_first { ProviderError(format!("{DIRECT_FAILED}{}", e.0)) } else { ProviderError(e.to_string()) }
        })?;
        let src = to_source(ep, &r.stream).map_err(|e| ProviderError(e.to_string()))?;
        progress(o, "Opening the player…");
        direct = Some((r.episodes, r.episode, src));
    }
    // anime: the add-on lists the episodes and finds the stream
    let mut options = o.clone();
    if !is_stremio && direct.is_none() {
        progress(o, "Finding a stream…");
        let episodes = anime::episodes(provider_id)?;
        if !episodes.iter().any(|e| e["id"] == episode_id) {
            return Err(ProviderError("that episode does not belong to the selected anime".into()));
        }
        let found = anime::resolve(provider_id, episode_id, o.dub, &o.quality, &[], false)?;
        // the add-on knows which show this is: better than whatever the title search guessed
        if found.anilist_id != 0 {
            if found.anilist_id != o.anilist_id {
                options.anilist_id = found.anilist_id;
                options.total = 0;
                options.season = o.season.max(1);
            }
            options.lazy_title.clear();
        }
        progress(o, "Opening the player…");
        direct = Some((episodes, found.episode, found.source));
    }
    let o = &options;
    // the list the player walks holds every episode, wherever it will come from
    if let (Some(series), Some(found)) = (&series, direct.as_mut()) {
        found.0 = series.episodes(std::mem::take(&mut found.0));
    }
    let open_state = || crate::state::State::open(&crate::state::default_path()).ok();
    let resume = |eid: &str| series.as_ref()?.resume_at(&open_state()?, eid);

    let announced = std::cell::Cell::new(false);
    let started = std::cell::Cell::new(false); // any stream of this run showed something
    let syncplay_args = if cfg.player == "syncplay" { Some(cfg.syncplay_args.clone()) } else { None };

    // a series plays as one mpv playlist: later episodes are appended while it plays
    let mut queue_ids: Vec<String> = vec![];
    let mut order_ids: Vec<String> = vec![];
    if o.queue_next && (syncplay_args.is_none() || crate::native_player::syncplay_control().is_some()) && !o.dry_run {
        let ids: Vec<String> = match &direct {
            Some(d) if kind != "movie" => d.0.iter().filter_map(|e| e["id"].as_str().map(String::from)).collect(),
            _ => vec![],
        };
        if let Some(i) = ids.iter().position(|x| x == episode_id) {
            queue_ids = ids[i + 1..].to_vec();
            order_ids = ids.clone();
        }
    }

    let resolve_online = |eid: &str| -> Result<(Value, Source), ProviderError> {
        if !is_stremio {
            let found = anime::resolve(provider_id, eid, o.dub, &o.quality, &[], false)?;
            return Ok((found.episode, found.source));
        }
        let r = stremio::resolve(ep, provider_id, eid, Some(&with_quality(&cfg.streaming))).map_err(|e| ProviderError(e.to_string()))?;
        let src = to_source(ep, &r.stream).map_err(|e| ProviderError(e.to_string()))?;
        Ok((r.episode, src))
    };

    let resolve_next = |eid: &str| -> Result<(Value, Source), ProviderError> {
        match downloaded(eid) {
            Some((_, episode, source)) => Ok((episode, source)),
            None => resolve_online(eid),
        }
    };

    // A switch inside the player asks about torrents exactly like a fresh start does
    let ask_on_switch = is_stremio && cfg.player != "syncplay" && cfg.streaming.hls && cfg.streaming.stremio
        && !cfg.streaming.prefer_stremio && cfg.streaming.ask_before_torrent;
    let resolve_goto = |eid: &str, allow_torrent: bool| -> Result<(Value, Source), ProviderError> {
        if let Some((_, episode, source)) = Some(()).filter(|_| !allow_torrent).and_then(|_| downloaded(eid)) {
            return Ok((episode, source));
        }
        let hand_picked = || stremio::recall(provider_id, eid).map(|s| s["chosen"].as_bool().unwrap_or(false)).unwrap_or(false);
        if !ask_on_switch || allow_torrent || hand_picked() {
            return resolve_next(eid);
        }
        let r = stremio::resolve(ep, provider_id, eid, Some(&with_quality(&direct_only(cfg)))).map_err(|e| ProviderError(format!("{DIRECT_FAILED}{}", e.0)))?;
        let src = to_source(ep, &r.stream).map_err(|e| ProviderError(e.to_string()))?;
        Ok((r.episode, src))
    };
    // another quality for the episode playing: a direct stream or nothing, never a torrent
    let requality = |eid: &str, quality: &str| -> Result<(Value, Source), ProviderError> {
        let quality = crate::config::quality_name(quality).ok_or_else(|| ProviderError(format!("unknown quality: {quality}")))?;
        *wanted.lock().unwrap() = quality;
        let r = stremio::resolve(ep, provider_id, eid, Some(&with_quality(&direct_only(cfg)))).map_err(|e| ProviderError(e.0))?;
        let src = to_source(ep, &r.stream).map_err(|e| ProviderError(e.to_string()))?;
        Ok((r.episode, src))
    };
    let can_requality = is_stremio && cfg.streaming.hls;
    let report = |message: Value| {
        if o.json_output {
            // `direct`: the direct stream is what failed, so the GUI can offer a torrent
            println!("{}", switch_report(message, ask_on_switch, &ep.server));
        }
    };

    let play = |direct: (Vec<Value>, Value, Source), prepared_cache: Option<crate::stream_cache::StreamCache>| -> Result<i32, ProviderError> {
        let cached_resume = prepared_cache.is_some();
        let announce: Option<Box<dyn FnMut() + '_>> = if o.dry_run {
            None
        } else {
            Some(Box::new(|| {
                started.set(true);
                // the GUI consumes this line before the long-running mpv process exits
                if o.json_output && !announced.get() {
                    announced.set(true);
                    // `goto`: this player takes `mediator-goto` requests
                    println!("{}", json!({"ok": true, "started": true, "pid": std::process::id(), "goto": syncplay_args.is_none(), "cached_resume": cached_resume}));
                }
            }))
        };
        let watched = (!is_stremio).then(|| {
            native_sync_callback(cfg, Mapping { anilist_id: o.anilist_id, season: o.season, total: o.total }, o.no_sync, o.lazy_title.clone())
        });
        // torrents may rightly take minutes to find peers; Syncplay starts the player on its own
        let limit = (syncplay_args.is_none() && !direct.2.url.starts_with(&ep.server)).then(start_limit);
        native_player::play_with_cache(provider_id, episode_id, Play {
            start_timeout: limit,
            title: o.title.clone(), poster: o.poster.clone(), dub: o.dub,
            quality: if o.quality.is_empty() { "best".into() } else { o.quality.clone() },
            start: o.start, dry_run: o.dry_run, on_resolved: announce,
            finish_ratio: cfg.finish_ratio, finish_tail: cfg.finish_tail,
            anilist_id: o.anilist_id, season: o.season, total: o.total,
            direct: Some(direct), speed, on_watched: watched, syncplay: syncplay_args.clone(),
            queue: queue_ids.clone(), order: order_ids.clone(), queue_window: QUEUE_WINDOW,
            resolve_next: Some(&resolve_next), resolve_goto: Some(&resolve_goto), report: Some(&report),
            requality: can_requality.then_some(&requality as _),
            leave: Some(&leave),
            resume: series.is_some().then_some(&resume as _),
            on_progress: series.as_ref().map(|series| {
                let state = open_state();
                let mut told = std::collections::HashMap::new();
                let mut failures = 0;
                Box::new(move |eid: &str, now: &Value| {
                    let (position, duration) = (now["position"].as_f64().unwrap_or(0.0), now["duration"].as_f64().unwrap_or(0.0));
                    let watched = now["watched"] == true;
                    if let Some(state) = &state {
                        series.record(state, eid, position, duration, watched);
                    }
                    // the server hears of a change only, never the same place twice
                    let seen = (position.round() as i64, watched);
                    // (a server that stopped answering is only tried again when something is finished)
                    if duration > 0.0 && (failures < 2 || watched) && told.insert(eid.to_string(), seen) != Some(seen) {
                        failures = if series.report(eid, position, watched) { 0 } else { failures + 1 };
                    }
                }) as Box<dyn FnMut(&str, &Value) + '_>
            }),
            server: signed_in.then(|| cfg.jellyfin.clone()),
            ..Play::default()
        }, prepared_cache, &cache_quality)
    };

    let Some(mut first) = direct else { return Err(ProviderError("there is no stream to play".into())) };
    let opened_download = first.2.is_file() || first.2.private;
    let hls_played = !first.2.url.starts_with(&ep.server);
    let mut failed_servers: Vec<String> = vec![];
    loop {
        let server = first.2.server.clone();
        let (list, item) = (first.0.clone(), first.1.clone());
        let opened_from_cache = cached.is_some();
        let error = match play(first, cached.take()) {
            Err(e) => e,
            ok => return ok,
        };
        // a stream that played is never retried
        if started.get() || o.dry_run || syncplay_args.is_some() {
            return Err(error);
        }
        // a download or cached copy that will not open: go online for it
        if opened_from_cache || opened_download {
            return run(cfg, ep, provider_id, episode_id, o, is_stremio, leave, false);
        }
        if !is_stremio {
            // the same episode from another server
            if server.is_empty() || failed_servers.len() >= SERVER_RETRIES {
                return Err(error);
            }
            failed_servers.push(server);
            progress(o, "Trying another server…");
            eprintln!("mediator: the stream would not play ({}); trying another server", error.0);
            let next = anime::resolve(provider_id, episode_id, o.dub, &o.quality, &failed_servers, false).map_err(|_| error.clone())?;
            first = (anime::episodes(provider_id)?, next.episode, next.source);
            continue;
        }
        // another direct link: one that passed its check can still refuse to play
        if hls_played && !server.is_empty() && failed_servers.len() < SERVER_RETRIES {
            failed_servers.push(server);
            progress(o, "Trying another link…");
            eprintln!("mediator: the stream would not play ({}); trying another link", error.0);
            let quality = wanted.lock().unwrap().clone();
            let again = stremio::Direct { quality: &quality, check: true, skip: &failed_servers, ..stremio::Direct::default() };
            let other = stremio::hls_stream(provider_id, episode_id, again).and_then(|s| to_source(ep, &s));
            match other {
                Ok(source) => {
                    first = (list, item, source);
                    continue;
                }
                Err(e) => eprintln!("mediator: no other direct link: {e}"),
            }
        }
        // a direct stream that resolved but would not open falls back to a torrent while Stremio
        // is enabled
        if !(hls_played && cfg.streaming.stremio) {
            return Err(error);
        }
        if ask {
            return Err(ProviderError(format!("{DIRECT_FAILED}{}", error.0)));
        }
        eprintln!("mediator: the direct stream would not play ({}); trying torrents instead", error.0);
        let fallback = Streaming { hls: false, stremio: true, ..direct_only(cfg) };
        let r = stremio::resolve(ep, provider_id, episode_id, Some(&fallback)).map_err(|e| ProviderError(e.to_string()))?;
        let src = to_source(ep, &r.stream).map_err(|e| ProviderError(e.to_string()))?;
        return play((r.episodes, r.episode, src), None);
    }
}
