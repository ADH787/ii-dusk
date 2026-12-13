//! A per-player loopback server that keeps stream data mpv actually requests.
use crate::{config, fileio, http, source::Source};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime};
use ureq::ResponseExt;
use url::Url;

const MAX_MANIFEST: u64 = 2 * 1024 * 1024;
const MAX_SEGMENT: u64 = 32 * 1024 * 1024;
const MAX_ROUTES: usize = 60_000;
const PARTIAL_RESUME_AGE: Duration = Duration::from_secs(300);

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Playlist,
    Segment,
    Transient,
}

#[derive(Clone)]
struct Stream {
    episode: String,
    referer: String,
    user_agent: String,
    origin: Option<String>,
}

struct ResumeRecord {
    episode: String,
    quality: String,
    dub: bool,
    source: Source,
}

struct Route {
    stream: Stream,
    url: Url,
    kind: Kind,
    digest: String,
    fetch: Mutex<()>,
}

struct Server {
    address: String,
    token: String,
    root: PathBuf,
    settings: PathBuf,
    title: String,
    routes: Mutex<HashMap<String, Arc<Route>>>,
    kept: Mutex<HashSet<String>>,
    record: Mutex<Option<ResumeRecord>>,
    resume_manifest: Mutex<Option<(String, String)>>,
    stopping: AtomicBool,
    clients: AtomicUsize,
    http: ureq::Agent,
}

pub(crate) struct StreamCache {
    server: Arc<Server>,
    runtime: PathBuf,
}

fn cache_root() -> PathBuf {
    config::cache_dir().join("stream-pieces-v1")
}

pub(crate) fn enforce_limit() -> io::Result<()> {
    let root = cache_root();
    if root.is_dir() {
        let _lock = fileio::locked(&root.join("entries"))?;
        trim_to_limit(&root, config::load().stream_cache_limit());
    }
    Ok(())
}

impl StreamCache {
    pub(crate) fn start(title: &str) -> io::Result<Self> {
        Self::start_in(title, cache_root(), config::config_path())
    }

    fn start_in(title: &str, root: PathBuf, settings: PathBuf) -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        listener.set_nonblocking(true)?;
        let mut bytes = [0; 16];
        File::open("/dev/urandom")?.read_exact(&mut bytes)?;
        let token = fileio::hex(&bytes);
        private_dirs(&root)?;
        let runtime = std::env::temp_dir().join(format!("mediator-stream-{token}"));
        DirBuilder::new().mode(0o700).create(&runtime)?;
        let server = Arc::new(Server {
            address: listener.local_addr()?.to_string(),
            token,
            root,
            settings,
            title: hash(&[title]),
            routes: Mutex::new(HashMap::new()),
            kept: Mutex::new(HashSet::new()),
            record: Mutex::new(None),
            resume_manifest: Mutex::new(None),
            stopping: AtomicBool::new(false),
            clients: AtomicUsize::new(0),
            http: ureq::Agent::config_builder()
                .timeout_global(Some(Duration::from_secs(25)))
                .user_agent(http::UA)
                .build()
                .into(),
        });
        let worker = Arc::clone(&server);
        if let Err(error) = thread::Builder::new()
            .name("mediator-stream-cache".into())
            .spawn(move || worker.listen(listener))
        {
            let _ = fs::remove_dir(&runtime);
            return Err(error);
        }
        Ok(Self { server, runtime })
    }

    pub(crate) fn keep_near(&self, episode: &str, order: &[String]) {
        let mut keep = HashSet::from([hash(&[episode])]);
        if let Some(index) = order.iter().position(|candidate| candidate == episode) {
            for neighbour in order
                .iter()
                .skip(index.saturating_sub(1))
                .take(if index == 0 { 2 } else { 3 })
            {
                keep.insert(hash(&[neighbour]));
            }
        }
        *self.server.kept.lock().unwrap() = keep;
    }

    pub(crate) fn close(&self) {
        if !self.server.stopping.swap(true, Ordering::Relaxed) {
            let _ = fs::remove_dir_all(&self.runtime);
        }
    }

    pub(crate) fn remember_resume(&self, episode: &str, quality: &str, dub: bool, source: &Source) {
        if !source.edl && source.audio.is_empty() && source.subtitles.is_empty() {
            *self.server.record.lock().unwrap() = Some(ResumeRecord {
                episode: hash(&[episode]),
                quality: quality.to_owned(),
                dub,
                source: source.clone(),
            });
        }
    }

    /// Reopen a plain VOD playlist when the player can start and seek using pieces on disk.
    /// The retained origin URLs remain available for misses on a recently resolved playlist.
    pub(crate) fn resume(
        title: &str,
        episode: &str,
        quality: &str,
        dub: bool,
        start: f64,
    ) -> Option<(Self, Source)> {
        Self::resume_in(
            title,
            episode,
            quality,
            dub,
            start,
            cache_root(),
            config::config_path(),
        )
    }

    fn resume_in(
        title: &str,
        episode: &str,
        quality: &str,
        dub: bool,
        start: f64,
        root: PathBuf,
        settings: PathBuf,
    ) -> Option<(Self, Source)> {
        let episode_key = hash(&[episode]);
        let dir = root.join(hash(&[title])).join(&episode_key);
        let path = dir.join("resume.json");
        let raw = fileio::read_json(&path);
        if raw["quality"] != quality || raw["dub"] != dub {
            return None;
        }
        let mut source = Source::from_json(&raw["source"])?;
        let base = web_url(raw["base"].as_str()?)?;
        let text = raw["playlist"].as_str()?;
        let fresh = path.metadata().ok()?.modified().ok()?.elapsed().ok()? <= PARTIAL_RESUME_AGE;
        let has_piece = |url: &Url| {
            dir.join(piece_key(
                url,
                &source.referer,
                source.origin_header().as_deref(),
                &source.user_agent,
            ))
            .is_file()
        };
        if !resume_covered(text, &base, start, fresh, has_piece) {
            return None;
        }
        let cache = Self::start_in(title, root, settings).ok()?;
        let stream = Stream {
            episode: episode_key,
            referer: source.referer.clone(),
            user_agent: source.user_agent.clone(),
            origin: source.origin_header(),
        };
        let local = cache
            .server
            .route(&stream, web_url(&source.url)?, Kind::Playlist)?;
        let rewritten = rewrite_manifest(text, |value, kind| {
            cache
                .server
                .route(&stream, web_url(base.join(value).ok()?.as_str())?, kind)
        })?;
        let path = Url::parse(&local).ok()?.path().to_owned();
        *cache.server.resume_manifest.lock().unwrap() = Some((path, rewritten));
        source.url = local;
        source.hls = true;
        Some((cache, source))
    }

    pub(crate) fn wrap(&self, episode: &str, mut source: Source) -> Source {
        if source.private {
            return source;
        }
        let stream = Stream {
            episode: hash(&[episode]),
            referer: source.referer.clone(),
            user_agent: source.user_agent.clone(),
            origin: source.origin_header(),
        };
        let replacement = if source.edl {
            self.wrap_edl(&stream, &source.url)
        } else if source.hls
            || Url::parse(&source.url).is_ok_and(|url| url.path().ends_with(".m3u8"))
        {
            web_url(&source.url).and_then(|url| self.server.route(&stream, url, Kind::Playlist))
        } else {
            None
        };
        if let Some(url) = replacement {
            source.url = url;
        }
        source
    }

    fn wrap_edl(&self, stream: &Stream, filename: &str) -> Option<String> {
        let mut text = String::new();
        File::open(filename)
            .ok()?
            .take(MAX_MANIFEST + 1)
            .read_to_string(&mut text)
            .ok()?;
        if text.len() as u64 > MAX_MANIFEST || !text.starts_with("# mpv EDL v0\n") {
            return None;
        }
        let mut rewritten = String::new();
        for line in text.lines() {
            if matches!(line, "# mpv EDL v0" | "!no_clip" | "!new_stream") || line.is_empty() {
                writeln!(rewritten, "{line}").ok()?;
                continue;
            }
            let (prefix, encoded) = match line.strip_prefix("!mp4_dash,init=") {
                Some(init) => ("!mp4_dash,init=", init),
                None => ("", line),
            };
            let (size, rest) = encoded.strip_prefix('%')?.split_once('%')?;
            let (url, suffix) = rest.split_at_checked(size.parse().ok()?)?;
            if (prefix.is_empty()
                && !suffix
                    .strip_prefix(",length=")
                    .is_some_and(|s| s.parse::<f64>().is_ok()))
                || (!prefix.is_empty() && !suffix.is_empty())
            {
                return None;
            }
            let local = self.server.route(stream, web_url(url)?, Kind::Segment)?;
            writeln!(rewritten, "{prefix}%{}%{local}{suffix}", local.len()).ok()?;
        }
        let path = self
            .runtime
            .join(format!("{}.edl", hash(&[&stream.episode, filename])));
        fileio::atomic_write_text(&path, &rewritten, 0o600).ok()?;
        Some(path.to_string_lossy().into_owned())
    }
}

impl Drop for StreamCache {
    fn drop(&mut self) {
        self.close();
    }
}

use std::fmt::Write as _;

fn private_dirs(path: &Path) -> io::Result<()> {
    DirBuilder::new().recursive(true).mode(0o700).create(path)
}

fn hash(parts: &[&str]) -> String {
    let mut digest = Sha256::new();
    for part in parts {
        digest.update(part.len().to_le_bytes());
        digest.update(part.as_bytes());
    }
    fileio::hex(&digest.finalize())
}

fn web_url(value: &str) -> Option<Url> {
    let mut url = Url::parse(value).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    url.set_fragment(None);
    Some(url)
}

fn piece_key(url: &Url, referer: &str, origin: Option<&str>, user_agent: &str) -> String {
    if user_agent.is_empty() {
        // Keep segments downloaded before per-source user agents were supported.
        hash(&[url.as_str(), referer, origin.unwrap_or("")])
    } else {
        hash(&[url.as_str(), referer, origin.unwrap_or(""), user_agent])
    }
}

/// Returns false for alternate tracks, live streams and keys. Starting mpv and seeking
/// both need data, so verify the opening pieces as well as the window around the seek.
fn resume_covered(
    text: &str,
    base: &Url,
    start: f64,
    fresh: bool,
    has_piece: impl Fn(&Url) -> bool,
) -> bool {
    if !start.is_finite()
        || start < 0.0
        || text.lines().any(|line| {
            line.starts_with("#EXT-X-STREAM-INF:")
                || line.starts_with("#EXT-X-MEDIA:")
                || line.starts_with("#EXT-X-KEY:")
                || line.starts_with("#EXT-X-SESSION-KEY:")
        })
    {
        return false;
    }
    let mut duration = 0.0;
    let mut pending = 0.0;
    if rewrite_manifest(text, |value, kind| {
        (kind == Kind::Segment).then(|| value.to_owned())
    })
    .is_none()
    {
        return false;
    }
    for line in text.lines().map(str::trim) {
        if let Some(len) = line.strip_prefix("#EXTINF:") {
            pending = len
                .split(',')
                .next()
                .and_then(|x| x.parse::<f64>().ok())
                .unwrap_or(0.0);
        } else if !line.is_empty() && !line.starts_with('#') {
            if !pending.is_finite() || pending <= 0.0 {
                return false;
            }
            let end = duration + pending;
            let required = !fresh
                || duration < 12.0
                || (end > (start - 8.0).max(0.0) && duration < start + 25.0);
            if required
                && !base
                    .join(line)
                    .ok()
                    .and_then(|url| web_url(url.as_str()))
                    .is_some_and(|url| has_piece(&url))
            {
                return false;
            }
            duration = end;
            pending = 0.0;
        } else if let Some(value) = line.strip_prefix("#EXT-X-MAP:") {
            let Some(uri) = value
                .split_once("URI=\"")
                .and_then(|(_, tail)| tail.split_once('"'))
            else {
                return false;
            };
            if !base
                .join(uri.0)
                .ok()
                .and_then(|url| web_url(url.as_str()))
                .is_some_and(|url| has_piece(&url))
            {
                return false;
            }
        }
    }
    start < duration
}

impl Server {
    fn route(&self, stream: &Stream, url: Url, kind: Kind) -> Option<String> {
        let digest = piece_key(&url, &stream.referer, stream.origin.as_deref(), &stream.user_agent);
        let name = match url.path().rsplit('.').next() {
            Some(
                ext @ ("ts" | "m4s" | "mp4" | "aac" | "vtt" | "webvtt" | "mp3" | "m4a" | "cmfv"
                | "cmfa"),
            ) => ext,
            _ => "ts",
        };
        let ext = match kind {
            Kind::Playlist => "m3u8",
            Kind::Segment => name,
            Kind::Transient => "key",
        };
        let path = format!("/{}/{}-{digest}.{ext}", self.token, stream.episode);
        let mut routes = self.routes.lock().unwrap();
        if routes.len() >= MAX_ROUTES && !routes.contains_key(&path) {
            return None;
        }
        routes.entry(path.clone()).or_insert_with(|| {
            Arc::new(Route {
                stream: stream.clone(),
                url,
                kind,
                digest,
                fetch: Mutex::new(()),
            })
        });
        Some(format!("http://{}{path}", self.address))
    }

    fn listen(self: Arc<Self>, listener: TcpListener) {
        while !self.stopping.load(Ordering::Relaxed) {
            match listener.accept() {
                Ok((mut socket, _)) => {
                    if self.clients.fetch_add(1, Ordering::Relaxed) >= 16 {
                        self.clients.fetch_sub(1, Ordering::Relaxed);
                        continue;
                    }
                    let server = Arc::clone(&self);
                    thread::spawn(move || {
                        let _ = server.serve(&mut socket);
                        server.clients.fetch_sub(1, Ordering::Relaxed);
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10))
                }
                Err(_) => break,
            }
        }
    }

    fn serve(&self, socket: &mut TcpStream) -> io::Result<()> {
        socket.set_read_timeout(Some(Duration::from_secs(3)))?;
        socket.set_write_timeout(Some(Duration::from_secs(12)))?;
        let mut head = BufReader::new((&mut *socket).take(8192));
        let mut line = String::new();
        head.read_line(&mut line)?;
        let mut words = line.split_ascii_whitespace();
        let method = words.next().unwrap_or("");
        let path = words.next().unwrap_or("");
        let route = self.routes.lock().unwrap().get(path).cloned();
        let Some(route) = route else {
            return response(socket, "404 Not Found", "text/plain", &[]);
        };
        let mut special_range = false;
        let mut field = String::new();
        loop {
            field.clear();
            if head.read_line(&mut field)? == 0 {
                return Ok(());
            }
            if field.trim().is_empty() {
                break;
            }
            if let Some((key, value)) = field.split_once(':') {
                special_range |= key.eq_ignore_ascii_case("range") && value.trim() != "bytes=0-";
            }
        }
        if method != "GET" || special_range || route.kind == Kind::Transient {
            return redirect(socket, &route.url);
        }
        if route.kind == Kind::Playlist {
            let retained = self
                .resume_manifest
                .lock()
                .unwrap()
                .as_ref()
                .filter(|(route, _)| route == path)
                .map(|(_, text)| text.clone());
            if let Some(text) = retained.or_else(|| self.manifest(&route)) {
                return response(
                    socket,
                    "200 OK",
                    "application/vnd.apple.mpegurl",
                    text.as_bytes(),
                );
            }
            return redirect(socket, &route.url);
        }
        let _single_fetch = route.fetch.lock().unwrap();
        let file = self
            .root
            .join(&self.title)
            .join(&route.stream.episode)
            .join(&route.digest);
        if let Ok(mut saved) = File::open(&file) {
            let _ = saved.set_modified(SystemTime::now());
            touch_dir(file.parent().unwrap());
            let length = saved.metadata()?.len();
            write_headers(socket, "200 OK", "application/octet-stream", length)?;
            io::copy(&mut saved, socket)?;
            return Ok(());
        }
        if !self.kept.lock().unwrap().contains(&route.stream.episode) {
            return redirect(socket, &route.url);
        }
        let Some((_, bytes)) = self.fetch(&route, MAX_SEGMENT) else {
            return redirect(socket, &route.url);
        };
        if self.kept.lock().unwrap().contains(&route.stream.episode) {
            let _ = self.save(&file, &bytes);
        }
        response(socket, "200 OK", "application/octet-stream", &bytes)
    }

    fn fetch(&self, route: &Route, limit: u64) -> Option<(Url, Vec<u8>)> {
        let mut request = self.http.get(route.url.as_str());
        if !route.stream.referer.is_empty() {
            request = request.header("Referer", &route.stream.referer);
        }
        if !route.stream.user_agent.is_empty() {
            request = request.header("User-Agent", &route.stream.user_agent);
        }
        if let Some(origin) = &route.stream.origin {
            request = request.header("Origin", origin);
        }
        let reply = request.call().ok()?;
        if reply.status().as_u16() != 200 {
            return None;
        }
        let length = reply
            .headers()
            .get("content-length")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse::<u64>().ok());
        if length.is_some_and(|n| n > limit) {
            return None;
        }
        let url = web_url(&reply.get_uri().to_string())?;
        let mut bytes = Vec::new();
        reply
            .into_body()
            .into_reader()
            .take(limit + 1)
            .read_to_end(&mut bytes)
            .ok()?;
        let n = bytes.len() as u64;
        (n != 0 && n <= limit && length.is_none_or(|size| size == n)).then_some((url, bytes))
    }

    fn manifest(&self, route: &Route) -> Option<String> {
        let (base, bytes) = self.fetch(route, MAX_MANIFEST)?;
        let text = std::str::from_utf8(&bytes)
            .ok()?
            .trim_start_matches('\u{feff}');
        let rewritten = rewrite_manifest(text, |value, kind| {
            let url = web_url(base.join(value).ok()?.as_str())?;
            self.route(&route.stream, url, kind)
        })?;
        if text.lines().any(|line| line.starts_with("#EXTINF:"))
            && !text.lines().any(|line| {
                line.starts_with("#EXT-X-KEY:") || line.starts_with("#EXT-X-STREAM-INF:")
            })
        {
            if let Some(record) = self.record.lock().unwrap().as_ref().filter(|record| {
                record.episode == route.stream.episode
                    && web_url(&record.source.url).as_ref() == Some(&route.url)
            }) {
                let path = self
                    .root
                    .join(&self.title)
                    .join(&record.episode)
                    .join("resume.json");
                let snapshot = json!({"quality": record.quality, "dub": record.dub, "source": record.source.to_json(),
                    "base": base.as_str(), "playlist": text});
                let _ = self.save(&path, snapshot.to_string().as_bytes());
            }
        }
        Some(rewritten)
    }

    fn save(&self, path: &Path, bytes: &[u8]) -> io::Result<()> {
        let _lock = fileio::locked(&self.root.join("entries"))?;
        if path.exists() && path.file_name().is_none_or(|name| name != "resume.json") {
            return Ok(());
        }
        let limit = config::load_from(&self.settings).stream_cache_limit();
        if bytes.len() as u64 > limit {
            return Ok(());
        }
        let dir = path.parent().unwrap();
        private_dirs(dir)?;
        let pending = path.with_extension("part");
        let result = (|| {
            let mut file = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&pending)?;
            file.write_all(bytes)?;
            fs::rename(&pending, path)?;
            touch_dir(dir);
            trim_episodes(&self.root.join(&self.title));
            trim_to_limit(&self.root, limit);
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(pending);
        }
        result
    }
}

fn rewrite_manifest(
    text: &str,
    mut local: impl FnMut(&str, Kind) -> Option<String>,
) -> Option<String> {
    if !text.starts_with("#EXTM3U")
        || text.contains("BYTERANGE")
        || text.contains("{$")
        || text.contains("#EXT-X-PART:")
        || text.contains("#EXT-X-PRELOAD-HINT:")
    {
        return None;
    }
    let master = text
        .lines()
        .any(|line| line.starts_with("#EXT-X-STREAM-INF:"));
    if !master && !text.lines().any(|line| line.trim_end() == "#EXT-X-ENDLIST") {
        return None;
    }
    let mut rewritten = String::new();
    for line in text.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            if let Some((prefix, value)) = line.split_once("URI=\"") {
                let kind =
                    if line.starts_with("#EXT-X-KEY:") || line.starts_with("#EXT-X-SESSION-KEY:") {
                        Kind::Transient
                    } else if line.starts_with("#EXT-X-MAP:") {
                        Kind::Segment
                    } else if line.starts_with("#EXT-X-MEDIA:")
                        || line.starts_with("#EXT-X-I-FRAME-STREAM-INF:")
                    {
                        Kind::Playlist
                    } else {
                        return None;
                    };
                let (uri, suffix) = value.split_once('"')?;
                writeln!(rewritten, "{prefix}URI=\"{}\"{suffix}", local(uri, kind)?).ok()?;
            } else {
                writeln!(rewritten, "{line}").ok()?;
            }
        } else {
            writeln!(
                rewritten,
                "{}",
                local(
                    line,
                    if master {
                        Kind::Playlist
                    } else {
                        Kind::Segment
                    }
                )?
            )
            .ok()?;
        }
    }
    Some(rewritten)
}

fn touch_dir(dir: &Path) {
    if let Ok(file) = File::open(dir) {
        let _ = file.set_modified(SystemTime::now());
    }
}

fn children(path: &Path) -> impl Iterator<Item = (PathBuf, fs::Metadata)> {
    fs::read_dir(path)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let ty = entry.file_type().ok()?;
            (!ty.is_symlink()).then_some((entry.path(), entry.metadata().ok()?))
        })
}

fn trim_episodes(show: &Path) {
    let mut episodes: Vec<_> = children(show).filter(|(_, meta)| meta.is_dir()).collect();
    episodes.sort_by_key(|(_, meta)| {
        std::cmp::Reverse(meta.modified().unwrap_or(SystemTime::UNIX_EPOCH))
    });
    for (dir, _) in episodes.into_iter().skip(3) {
        let _ = fs::remove_dir_all(dir);
    }
}

fn trim_to_limit(root: &Path, limit: u64) {
    let mut files = Vec::new();
    for (show, _) in children(root).filter(|(_, meta)| meta.is_dir()) {
        for (dir, _) in children(&show).filter(|(_, meta)| meta.is_dir()) {
            files.extend(children(&dir).filter(|(_, meta)| meta.is_file()));
        }
    }
    let mut size: u64 = files.iter().map(|(_, meta)| meta.len()).sum();
    if size > limit {
        files.sort_by_key(|(_, meta)| meta.modified().unwrap_or(SystemTime::UNIX_EPOCH));
        for (path, meta) in files {
            if size <= limit {
                break;
            }
            if fs::remove_file(path).is_ok() {
                size -= meta.len();
            }
        }
    }
}

fn write_headers(
    socket: &mut TcpStream,
    status: &str,
    content_type: &str,
    length: u64,
) -> io::Result<()> {
    write!(socket, "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n")
}

fn response(
    socket: &mut TcpStream,
    status: &str,
    content_type: &str,
    bytes: &[u8],
) -> io::Result<()> {
    write_headers(socket, status, content_type, bytes.len() as u64)?;
    socket.write_all(bytes)
}

fn redirect(socket: &mut TcpStream, url: &Url) -> io::Result<()> {
    write!(socket, "HTTP/1.1 307 Temporary Redirect\r\nLocation: {url}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trimming_a_smaller_budget_evicts_the_oldest_piece_across_shows() {
        let temp = tempfile::tempdir().unwrap();
        let older = temp.path().join("show-a/episode/older");
        let newer = temp.path().join("show-b/episode/newer");
        for (path, seconds) in [(&older, 1), (&newer, 2)] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, b"piece").unwrap();
            File::open(path)
                .unwrap()
                .set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(seconds))
                .unwrap();
        }
        trim_to_limit(temp.path(), 5);
        assert!(!older.exists());
        assert!(newer.exists());
    }

    #[test]
    fn playlist_only_routes_supported_on_demand_media() {
        let media = "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:3,\na.m4s\n#EXT-X-ENDLIST\n";
        let output = rewrite_manifest(media, |path, kind| {
            assert!(kind == Kind::Segment);
            Some(format!("local/{path}"))
        })
        .unwrap();
        assert!(output.contains("#EXT-X-MAP:URI=\"local/init.mp4\""));
        assert!(output.contains("\nlocal/a.m4s\n"));
        let master = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI=\"audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nvideo.m3u8\n";
        assert!(rewrite_manifest(master, |path, kind| {
            assert!(kind == Kind::Playlist);
            Some(path.into())
        })
        .is_some());
        for unsupported in [
            "#EXTM3U\n#EXTINF:3,\na.ts\n",
            "#EXTM3U\n#EXT-X-BYTERANGE:412@0\na.ts\n#EXT-X-ENDLIST\n",
            "#EXTM3U\n#EXTINF:3,\n{$file}\n#EXT-X-ENDLIST\n",
        ] {
            assert!(
                rewrite_manifest(unsupported, |_, _| panic!("routed an unsupported stream"))
                    .is_none()
            );
        }
    }

    #[test]
    fn resume_coverage_requires_opening_pieces_and_the_seek_window() {
        let base = Url::parse("https://example.com/episode.m3u8").unwrap();
        let mut manifest = "#EXTM3U\n".to_string();
        for index in 0..12 {
            manifest.push_str(&format!("#EXTINF:10,\n{index}.ts\n"));
        }
        manifest.push_str("#EXT-X-ENDLIST\n");
        let available = |url: &Url| url.path() != "/3.ts";
        assert!(resume_covered(&manifest, &base, 80.0, true, available));
        assert!(!resume_covered(&manifest, &base, 80.0, false, available));
        assert!(!resume_covered(&manifest, &base, 35.0, true, available));
        assert!(!resume_covered(&manifest, &base, 80.0, true, |url| url
            .path()
            != "/0.ts"));
        assert!(!resume_covered(&manifest, &base, 120.0, true, |_| true));
    }

    #[test]
    fn prefetched_segments_are_reused_after_reopen() {
        let temp = tempfile::tempdir().unwrap();
        let upstream = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let address = upstream.local_addr().unwrap();
        upstream.set_nonblocking(true).unwrap();
        let stopped = AtomicBool::new(false);
        let fetched = AtomicUsize::new(0);
        let manifests = AtomicUsize::new(0);
        let client: ureq::Agent = ureq::Agent::config_builder()
            .timeout_global(Some(Duration::from_secs(3)))
            .build()
            .into();
        thread::scope(|scope| {
            let worker = scope.spawn(|| {
                while !stopped.load(Ordering::Relaxed) {
                    let Ok((mut socket, _)) = upstream.accept() else {
                        thread::sleep(Duration::from_millis(5));
                        continue;
                    };
                    let mut lines = BufReader::new(&mut socket);
                    let mut request = String::new();
                    lines.read_line(&mut request).unwrap();
                    loop {
                        let mut line = String::new();
                        if lines.read_line(&mut line).unwrap() == 0 || line.trim().is_empty() {
                            break;
                        }
                    }
                    if request.starts_with("GET /episode.m3u8 ") {
                        manifests.fetch_add(1, Ordering::Relaxed);
                        response(
                            &mut socket,
                            "200 OK",
                            "application/vnd.apple.mpegurl",
                            b"#EXTM3U\n#EXTINF:3,\nchunk.ts\n#EXT-X-ENDLIST\n",
                        )
                        .unwrap();
                    } else if request.starts_with("GET /chunk.ts ") {
                        fetched.fetch_add(1, Ordering::Relaxed);
                        response(&mut socket, "200 OK", "video/mp2t", b"test segment").unwrap();
                    }
                }
            });
            let get = |url: &str| {
                client
                    .get(url)
                    .call()
                    .unwrap()
                    .body_mut()
                    .read_to_string()
                    .unwrap()
            };
            let read_from_player = |episode: &str| {
                let root = temp.path().join("pieces");
                let cache =
                    StreamCache::start_in("show", root, temp.path().join("config.toml")).unwrap();
                cache.keep_near(
                    "current",
                    &[
                        "previous".into(),
                        "current".into(),
                        "next".into(),
                        "later".into(),
                    ],
                );
                let source = Source::new(format!("http://{address}/episode.m3u8"));
                cache.remember_resume(episode, "720", false, &source);
                let source = cache.wrap(episode, source);
                let manifest = get(&source.url);
                let segment = manifest
                    .lines()
                    .find(|line| line.starts_with("http:"))
                    .unwrap();
                get(segment)
            };
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                assert_eq!(read_from_player("next"), "test segment");
                assert_eq!(read_from_player("next"), "test segment");
                assert_eq!(fetched.load(Ordering::Relaxed), 1);
                let resume = |quality| {
                    StreamCache::resume_in(
                        "show",
                        "next",
                        quality,
                        false,
                        1.0,
                        temp.path().join("pieces"),
                        temp.path().join("config.toml"),
                    )
                };
                assert!(resume("1080").is_none());
                let (_cache, source) = resume("720").unwrap();
                let manifest = get(&source.url);
                let segment = manifest
                    .lines()
                    .find(|line| line.starts_with("http:"))
                    .unwrap();
                assert_eq!(get(segment), "test segment");
                assert_eq!(manifests.load(Ordering::Relaxed), 2);
                assert_eq!(fetched.load(Ordering::Relaxed), 1);
                assert_eq!(read_from_player("later"), "test segment");
                assert_eq!(read_from_player("later"), "test segment");
                assert_eq!(fetched.load(Ordering::Relaxed), 3);
            }));
            stopped.store(true, Ordering::Relaxed);
            worker.join().unwrap();
            result.unwrap();
        });
    }
}
