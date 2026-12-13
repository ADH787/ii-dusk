//! Streaming add-ons: external programs that find streams, so a broken site is fixed by editing
//! a script instead of rebuilding Mediator.
//!
//! An add-on is an executable file in `~/.config/mediator/addons/` or in the shell's
//! `scripts/mediator-addons/`; a user's file replaces the bundled one of the same name. It is run
//! as `<addon> <verb>` with one JSON request on stdin and answers with one JSON object on stdout,
//! `{"error": "…"}` when it cannot help. Verbs: `info`, `search`, `episodes`, `resolve`.
//!
//! Mediator owns the limits: a deadline per call (the whole process group is killed after it), a
//! cap on the answer's size, and the playlist check on what comes back.
use crate::source::Source;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

pub const API: i64 = 1;
const MAX_ANSWER: usize = 4 * 1024 * 1024;
const MAX_NOISE: usize = 16 * 1024;
pub const INFO_TIME: Duration = Duration::from_secs(5);
pub const SEARCH_TIME: Duration = Duration::from_secs(30);
pub const RESOLVE_TIME: Duration = Duration::from_secs(45);
/// Movies and series: long enough for an add-on to walk every mirror it has.
pub const DIRECT_TIME: Duration = Duration::from_secs(90);
const PLAYLIST_TIME: f64 = 8.0;
/// Dead links tried before an add-on's answer is given up on.
const CHECKED: usize = 4;

/// The streams in a `resolve` reply, best first as the add-on ordered them.
pub fn streams(reply: &Value) -> Vec<Source> {
    reply["streams"].as_array().map(|a| a.iter().filter_map(Source::from_json).collect()).unwrap_or_default()
}

/// Does the address still serve a playlist? Asked once: the next link is the retry.
pub fn playlist_ok(source: &Source) -> Result<(), String> {
    let mut request = crate::http::Request::get(&source.url).agent(source.user_agent()).timeout(PLAYLIST_TIME).once();
    if !source.referer.is_empty() {
        request = request.header("Referer", &source.referer);
    }
    let origin = source.origin_header();
    if let Some(o) = &origin {
        request = request.header("Origin", o);
    }
    match request.text() {
        Ok(t) if t.trim_start_matches('\u{feff}').starts_with("#EXTM3U") => Ok(()),
        Ok(_) => Err("answered with something other than a playlist".into()),
        Err(e) => Err(e.describe()),
    }
}

/// The first stream that passes the check. Only playlists can be checked cheaply.
/// The error names each link that was looked at, and why it did not play.
pub fn first_live(streams: Vec<Source>) -> Result<Source, String> {
    let mut problems = Vec::new();
    for s in streams.into_iter().take(CHECKED) {
        if s.edl {
            if Path::new(&s.url).is_file() {
                return Ok(s);
            }
            problems.push("the saved list is gone".to_string());
        } else if !s.hls {
            return Ok(s);
        } else {
            match playlist_ok(&s) {
                Ok(()) => return Ok(s),
                Err(e) => problems.push(format!("{}: {e}", crate::http::host_key(&s.url))),
            }
        }
    }
    if problems.is_empty() {
        Err("it listed no playable link".into())
    } else {
        Err(problems.join("; "))
    }
}

#[derive(Debug, Clone)]
pub struct Addon {
    pub name: String,
    pub path: PathBuf,
    /// the user's own copy rather than the bundled one
    pub user: bool,
}

#[derive(Debug, Clone)]
pub struct Info {
    pub label: String,
    pub provides: Vec<String>,
    pub needs: Vec<String>,
}

pub fn user_dir() -> PathBuf {
    crate::config::config_path().parent().map(|p| p.join("addons")).unwrap_or_default()
}

/// The add-ons that ship with the shell.
pub fn bundled_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("MEDIATOR_ADDON_DIR").filter(|v| !v.is_empty()) {
        return d.into();
    }
    // the binary sits in scripts/mediator/, the add-ons in scripts/mediator-addons/
    std::env::current_exe().ok().and_then(|e| Some(e.parent()?.parent()?.join("mediator-addons"))).unwrap_or_default()
}

pub fn valid_name(name: &str) -> bool {
    !name.is_empty() && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn scan(dir: &Path, user: bool, into: &mut BTreeMap<String, Addon>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for path in entries.flatten().map(|e| e.path()) {
        let Some(name) = path.file_name().and_then(|n| n.to_str()).map(String::from) else { continue };
        // a name is part of show ids, so it stays plain; editor leftovers are not add-ons
        if !valid_name(&name) {
            continue;
        }
        let runnable = std::fs::metadata(&path).map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0).unwrap_or(false);
        if runnable {
            into.insert(name.clone(), Addon { name, path, user });
        }
    }
}

pub fn list_in(bundled: &Path, user: &Path) -> Vec<Addon> {
    let mut found = BTreeMap::new();
    scan(bundled, false, &mut found);
    scan(user, true, &mut found);
    found.into_values().collect()
}

/// Every installed add-on, by name.
pub fn installed() -> Vec<Addon> {
    list_in(&bundled_dir(), &user_dir())
}

pub fn list() -> Vec<Addon> {
    let disabled = crate::config::load().disabled_addons;
    installed().into_iter().filter(|a| !disabled.contains(&a.name)).collect()
}

pub fn named(name: &str) -> Option<Addon> {
    list().into_iter().find(|a| a.name == name)
}

pub fn info(addon: &Addon) -> Result<Info, String> {
    let v = call(addon, "info", json!({}), INFO_TIME)?;
    if v["api"].as_i64() != Some(API) {
        return Err(format!("speaks add-on version {}, this Mediator speaks {API}", v["api"]));
    }
    let words = |k: &str| v[k].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default();
    Ok(Info {
        label: v["label"].as_str().filter(|l| !l.is_empty()).unwrap_or(&addon.name).to_string(),
        provides: words("provides"),
        needs: words("needs"),
    })
}

/// The add-ons that offer `kind` ("movie", "series" or "anime"), and what went wrong with any
/// that could not say.
pub fn providing(kind: &str) -> (Vec<(Addon, Info)>, Vec<String>) {
    let (mut found, mut broken) = (vec![], vec![]);
    for addon in list() {
        match info(&addon) {
            Ok(i) if i.provides.iter().any(|p| p == kind) => found.push((addon, i)),
            Ok(_) => {}
            Err(e) => broken.push(format!("{}: {e}", addon.name)),
        }
    }
    (found, broken)
}

/// Read at most `cap` bytes, keeping the end when `tail`; the rest is read and dropped so the
/// writer never blocks.
fn collect(mut from: impl Read + Send + 'static, cap: usize, tail: bool) -> mpsc::Receiver<(Vec<u8>, bool)> {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let (mut kept, mut over, mut chunk) = (Vec::new(), false, [0u8; 8192]);
        while let Ok(n) = from.read(&mut chunk) {
            if n == 0 {
                break;
            }
            kept.extend_from_slice(&chunk[..n]);
            if kept.len() > cap {
                over = true;
                if tail {
                    kept.drain(..kept.len() - cap);
                } else {
                    kept.truncate(cap);
                    break; // closing the pipe stops a writer that never ends
                }
            }
        }
        let _ = tx.send((kept, over));
    });
    rx
}

fn kill_group(pid: u32) {
    unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
}

fn last_line(noise: &[u8]) -> String {
    String::from_utf8_lossy(noise).lines().map(str::trim).rfind(|l| !l.is_empty()).unwrap_or("").chars().take(200).collect()
}

/// Ask an add-on one thing. `Err` is a sentence for the user, without the add-on's name.
pub fn call(addon: &Addon, verb: &str, mut request: Value, limit: Duration) -> Result<Value, String> {
    if let Some(o) = request.as_object_mut() {
        o.insert("api".into(), json!(API));
        o.insert("deadline".into(), json!(limit.as_secs_f64()));
        o.insert("cache_dir".into(), json!(crate::config::cache_dir()));
    }
    let mut command = Command::new(&addon.path);
    command.arg(verb).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    let mut child = command.spawn().map_err(|e| format!("could not be started ({e})"))?;
    let pid = child.id();
    let body = request.to_string();
    if let Some(mut stdin) = child.stdin.take() {
        std::thread::spawn(move || {
            let _ = stdin.write_all(body.as_bytes());
        });
    }
    let out = collect(child.stdout.take().expect("piped"), MAX_ANSWER, false);
    let err = collect(child.stderr.take().expect("piped"), MAX_NOISE, true);
    let end = Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if Instant::now() < end => std::thread::sleep(Duration::from_millis(20)),
            _ => break None,
        }
    };
    // whatever it started goes with it, and lets go of the pipes
    kill_group(pid);
    let Some(status) = status else {
        let _ = child.wait();
        return Err(format!("took longer than {} s and was stopped", limit.as_secs().max(1)));
    };
    let settle = Duration::from_secs(1); // something that left the group may still hold a pipe
    let (answer, too_big) = out.recv_timeout(settle).map_err(|_| "left its output open".to_string())?;
    let noise = err.recv_timeout(settle).map(|(n, _)| n).unwrap_or_default();
    if too_big {
        return Err("answered with far too much data".into());
    }
    match serde_json::from_slice::<Value>(&answer) {
        Ok(v) if v.is_object() => match v["error"].as_str() {
            Some(e) => Err(e.chars().take(500).collect()),
            None if status.success() => Ok(v),
            None => Err(format!("failed ({status})")),
        },
        _ => {
            let why = last_line(&noise);
            if status.success() {
                Err("gave an answer that could not be read".into())
            } else if why.is_empty() {
                Err(format!("crashed ({status})"))
            } else {
                Err(format!("crashed: {why}"))
            }
        }
    }
}
