//! One show across the disk, a Jellyfin server and an online source: a real headless mpv, a
//! server on this machine, nothing on the internet.
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};

const TOKEN: &str = "test-jellyfin-token";

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn video(path: &Path) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let made = Command::new("ffmpeg").args(["-loglevel", "error", "-f", "lavfi", "-i", "testsrc=size=64x64:rate=10:duration=3"])
        .arg(path).status().unwrap();
    assert!(made.success());
}

/// (request line, carried the token, body)
type Seen = Arc<Mutex<Vec<(String, bool, String)>>>;

/// Jellyfin's item and user-data calls, and a video behind any other address.
fn serve(file: Vec<u8>) -> (String, Seen) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let seen: Seen = Default::default();
    let (file, log) = (Arc::new(file), seen.clone());
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let (file, log) = (file.clone(), log.clone());
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut first = String::new();
                if reader.read_line(&mut first).unwrap_or(0) == 0 {
                    return;
                }
                let (mut token, mut from, mut length) = (false, 0usize, 0usize);
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                        break;
                    }
                    let lower = line.to_lowercase();
                    token |= lower.starts_with("x-emby-token:") && line.contains(TOKEN);
                    if let Some(r) = lower.strip_prefix("range: bytes=") {
                        from = r.split('-').next().unwrap_or("").trim().parse().unwrap_or(0);
                    }
                    if let Some(n) = lower.strip_prefix("content-length:") {
                        length = n.trim().parse().unwrap_or(0);
                    }
                }
                let mut body = vec![0; length];
                let _ = reader.read_exact(&mut body);
                let request = first.trim().to_string();
                log.lock().unwrap().push((request.clone(), token, String::from_utf8_lossy(&body).into_owned()));
                let mut out = stream;
                let (status, kind, content): (&str, &str, Vec<u8>) = if request.starts_with("POST") {
                    ("204 No Content", "text/plain", vec![])
                } else if request.contains("/Items/") {
                    ("200 OK", "application/json", br#"{"UserData":{}}"#.to_vec())
                } else {
                    let from = from.min(file.len());
                    (if from > 0 { "206 Partial Content" } else { "200 OK" }, "video/x-matroska", file[from..].to_vec())
                };
                let range = if status.starts_with("206") { format!("Content-Range: bytes {from}-{}/{}\r\n", file.len() - 1, file.len()) } else { String::new() };
                let _ = write!(out, "HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\n{range}Connection: close\r\n\r\n", content.len());
                let _ = out.write_all(&content);
            });
        }
    });
    (base, seen)
}

#[test]
#[ignore = "needs mpv and ffmpeg"]
fn a_show_goes_on_from_disk_to_jellyfin_to_a_direct_stream() {
    // socket paths are limited to 108 bytes, so stay directly under /tmp
    let dir = tempfile::Builder::new().prefix("ms-").tempdir_in("/tmp").unwrap();
    let d = dir.path();
    std::fs::create_dir_all(d.join("run")).unwrap();
    let first = d.join("shows/Some Show (2018)/Season 1/Some Show S01E01.mkv");
    video(&first);
    let (base, seen) = serve(std::fs::read(&first).unwrap());

    write(&d.join("config/mediator/config.toml"), &format!(
        "[libraries]\nshows = \"{}\"\n[jellyfin]\nurl = \"{base}\"\ntoken = \"{TOKEN}\"\nuser_id = \"u\"\nlibraries = {{ shows = \"Shows\" }}\n[streaming]\nhls = true\nstremio = false\n",
        d.join("shows").display()));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    write(&d.join("cache/mediator/jellyfin/shows.json"), &json!({"v": 2, "fetched": now, "url": base, "user": "u",
        "series": [{"Id": "s1", "Name": "Some Show", "ProviderIds": {"Imdb": "tt0000001"}}],
        "items": [{"Id": "j2", "SeriesId": "s1", "ParentIndexNumber": 1, "IndexNumber": 2, "Name": "Second"}]}).to_string());
    let show = "stremio:series:tt0000001";
    let episodes: Vec<Value> = (1..=3).map(|n| json!({"id": format!("tt0000001:1:{n}"), "number": format!("S01E0{n}"), "title": ""})).collect();
    write(&d.join("cache/mediator/cinemeta/tt0000001.json"), &json!(episodes).to_string());
    let addon = d.join("addons/fake");
    write(&addon, &format!("#!/bin/sh\ncat >/dev/null\nif [ \"$1\" = info ]; then echo '{{\"api\":1,\"provides\":[\"series\"]}}'; else echo '{{\"streams\":[{{\"url\":\"{base}/online/e3.mkv\"}}]}}'; fi\n"));
    std::fs::set_permissions(&addon, std::fs::Permissions::from_mode(0o755)).unwrap();
    // records how mpv was started
    let mpv = d.join("mpv.sh");
    write(&mpv, &format!("#!/bin/sh\necho \"$@\" >> {}\nexec mpv --no-config --vo=null --ao=null \"$@\"\n", d.join("argv").display()));
    std::fs::set_permissions(&mpv, std::fs::Permissions::from_mode(0o755)).unwrap();

    let out = Command::new(env!("CARGO_BIN_EXE_mediator")).args(["stream-play", show, "tt0000001:1:1", "--title", "Some Show", "--json"])
        .env("HOME", d).env("XDG_RUNTIME_DIR", d.join("run")).env("XDG_STATE_HOME", d.join("state"))
        .env("XDG_CACHE_HOME", d.join("cache")).env("XDG_CONFIG_HOME", d.join("config")).env("XDG_DATA_HOME", d.join("data"))
        .env("MEDIATOR_YTDL", "echo {}").env("MEDIATOR_ADDON_DIR", d.join("addons")).env("MEDIATOR_MPV", &mpv)
        .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent")
        // nothing here may leave this machine
        .env("http_proxy", "http://127.0.0.1:1").env("https_proxy", "http://127.0.0.1:1").env("no_proxy", "127.0.0.1")
        .stdin(Stdio::null()).output().unwrap();
    let said = String::from_utf8_lossy(&out.stdout).into_owned() + &String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "{said}");

    let requests = seen.lock().unwrap().clone();
    let video_of = |path: &str| requests.iter().filter(|r| r.0.starts_with("GET") && r.0.contains(path)).collect::<Vec<_>>();
    let server = video_of("/Videos/j2/stream");
    assert!(!server.is_empty() && server.iter().all(|r| r.1), "episode 2 came from Jellyfin, signed in: {requests:?}\n{said}");
    let online = video_of("/online/e3.mkv");
    assert!(!online.is_empty() && online.iter().all(|r| !r.1), "episode 3 was streamed, without the token: {requests:?}\n{said}");
    assert!(requests.iter().any(|r| r.0.starts_with("POST /UserItems/j2/") && r.2.contains("\"Played\":true")), "{requests:?}");
    let argv = std::fs::read_to_string(d.join("argv")).unwrap();
    assert!(!argv.contains(TOKEN), "the token is on the command line: {argv}");

    let state: Value = serde_json::from_str(&std::fs::read_to_string(d.join("state/mediator/native-stream.json")).unwrap()).unwrap();
    assert_eq!((state["episode_id"].as_str(), state["watched"].as_bool()), (Some("tt0000001:1:3"), Some(true)), "{state}");
    assert_eq!(state["episodes"].as_array().map(Vec::len), Some(3));
    // the library heard of the episode played from its file
    let db = mediator::state::State::open(&d.join("state/mediator/progress.db")).unwrap();
    assert!(db.get(&first.to_string_lossy(), 0).unwrap().is_some_and(|p| p.watched), "{said}");
    let left: Vec<_> = std::fs::read_dir(d.join("run")).unwrap().flatten().map(|e| e.file_name()).filter(|n| n.to_string_lossy().starts_with("mediator-jf-")).collect();
    assert!(left.is_empty(), "the auth file was left behind: {left:?}");
}
