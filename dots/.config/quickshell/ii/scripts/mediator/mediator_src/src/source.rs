//! A playable online stream, whichever add-on or torrent it came from.
use serde_json::{json, Value};

/// A user-facing error from looking up or playing a stream.
#[derive(Debug, Clone, PartialEq)]
pub struct ProviderError(pub String);
impl std::fmt::Display for ProviderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for ProviderError {}
impl From<crate::errors::StreamError> for ProviderError {
    fn from(e: crate::errors::StreamError) -> Self {
        ProviderError(e.0)
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Source {
    pub url: String,
    pub referer: String,
    pub user_agent: String,
    /// sent as the `Origin` header; taken from the referer when a source names none
    pub origin: String,
    /// a separate audio track, for streams whose video carries none
    pub audio: String,
    pub subtitles: String,
    pub quality: String,
    /// the address is an HLS playlist, whatever it looks like
    pub hls: bool,
    /// the host it came from, so later episodes can ask for the same one
    pub server: String,
    /// the picture it plays, as in 720 for 720p; 0 when nobody could tell
    pub height: i64,
    /// the variant to take from a playlist that lists several, in bits per second
    pub bandwidth: i64,
    /// `url` is an mpv EDL an add-on saved in the cache, listing the pieces of the video
    pub edl: bool,
    /// `url` is a DASH manifest for a downloader, which is to take `tracks` of it; mpv freezes on one
    pub dash: bool,
    pub tracks: Vec<String>,
    /// a Jellyfin item: fetched only by the player, which holds the token; never cached
    pub private: bool,
}

/// The usual name of a picture size: 1920x800 is 1080p, 854x480 and 720x486 are 480p.
pub fn rung(width: i64, height: i64) -> i64 {
    let value = height.max((width * 9 + 8) / 16);
    [2160, 1440, 1080, 720, 576, 480, 360, 240].into_iter().min_by_key(|r| (r - value).abs())
        .filter(|r| value > 0 && (r - value).abs() * 100 <= r * 8).unwrap_or(value)
}

/// A list of an add-on's own making: inside the cache, and nowhere else on this machine.
fn saved_list(path: &str) -> bool {
    let path = std::path::Path::new(path);
    path.extension().is_some_and(|e| e == "edl") && path.starts_with(crate::config::cache_dir())
        && !path.components().any(|c| c == std::path::Component::ParentDir)
}

impl Source {
    pub fn new(url: impl Into<String>) -> Source {
        Source { url: url.into(), quality: "best".into(), ..Source::default() }
    }

    /// A video file on this machine, such as a finished download.
    pub fn is_file(&self) -> bool {
        !self.edl && self.url.starts_with('/')
    }

    /// A stream as add-ons describe it; `None` without a web address.
    pub fn from_json(v: &Value) -> Option<Source> {
        let text = |k: &str| v[k].as_str().unwrap_or("").to_string();
        let web = |k: &str| Some(text(k)).filter(|u| u.starts_with("http://") || u.starts_with("https://")).unwrap_or_default();
        // header values go onto mpv's command line: a line break would smuggle in another header
        let header = |k: &str| Some(text(k)).filter(|h| !h.chars().any(char::is_control)).unwrap_or_default();
        let edl = v["format"] == "edl";
        let url = if edl { Some(text("url")).filter(|p| saved_list(p)).unwrap_or_default() } else { web("url") };
        if url.is_empty() {
            return None;
        }
        Some(Source {
            private: false,
            url,
            referer: header("referer"),
            user_agent: header("userAgent"),
            origin: header("origin"),
            audio: web("audio"),
            subtitles: web("subtitles"),
            quality: Some(text("quality")).filter(|q| !q.is_empty()).unwrap_or_else(|| "best".into()),
            hls: !edl && v["hls"].as_bool().unwrap_or(false),
            server: text("server"),
            height: v["height"].as_i64().unwrap_or(0).max(0),
            bandwidth: v["bandwidth"].as_i64().unwrap_or(0).max(0),
            edl,
            dash: v["format"] == "dash",
            // they go into the downloader's format selector
            tracks: v["tracks"].as_array().into_iter().flatten().filter_map(Value::as_str)
                .filter(|t| !t.is_empty() && t.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b)))
                .map(String::from).collect(),
        })
    }

    pub fn to_json(&self) -> Value {
        json!({"url": self.url, "referer": self.referer, "userAgent": self.user_agent, "origin": self.origin, "audio": self.audio,
            "subtitles": self.subtitles, "quality": self.quality, "hls": self.hls, "server": self.server,
            "height": self.height, "bandwidth": self.bandwidth, "format": if self.edl { "edl" } else if self.dash { "dash" } else { "" },
            "tracks": self.tracks})
    }

    /// `scheme://host[:port]` of the referer.
    pub fn referer_origin(&self) -> Option<String> {
        let u = url::Url::parse(&self.referer).ok()?;
        let port = u.port().map(|p| format!(":{p}")).unwrap_or_default();
        Some(format!("{}://{}{port}", u.scheme(), u.host_str()?))
    }

    /// What to send as `Origin`, if anything.
    pub fn origin_header(&self) -> Option<String> {
        if self.origin.is_empty() { self.referer_origin() } else { Some(self.origin.clone()) }
    }

    /// Scraped hosts check who is asking: they need the browser's headers.
    pub fn needs_headers(&self) -> bool {
        !self.referer.is_empty() || !self.origin.is_empty() || !self.user_agent.is_empty()
    }

    pub fn user_agent(&self) -> &str {
        if self.user_agent.is_empty() { crate::http::UA } else { &self.user_agent }
    }

    /// Naming the format helps with disguised addresses, but mpv applies it to external files
    /// too, where it stops subtitles from loading.
    pub fn force_hls(&self) -> bool {
        self.hls && self.subtitles.is_empty() && self.audio.is_empty()
    }

    /// Only an address that names no format needs the hint.
    pub fn hls_hint(&self) -> bool {
        self.force_hls() && !self.url.split(['?', '#']).next().unwrap_or("").ends_with(".m3u8")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_what_add_ons_send() {
        let s = Source::from_json(&json!({"url": "https://h/a.m3u8", "referer": "https://p.example:8443/x", "hls": true,
            "audio": "file:///etc/passwd", "subtitles": "https://h/s.vtt"})).unwrap();
        assert_eq!(s.origin_header().as_deref(), Some("https://p.example:8443"));
        assert_eq!(s.audio, "", "only web addresses reach the player");
        assert_eq!(s.quality, "best");
        assert!(!s.force_hls(), "subtitles are present");
        assert!(Source::from_json(&json!({"url": "/etc/passwd"})).is_none());
        assert_eq!(Source::from_json(&json!({"url": "https://h/x", "origin": "https://a\r\nCookie: x"})).unwrap().origin, "");
    }

    #[test]
    fn only_a_list_from_the_cache_may_be_a_file() {
        let inside = crate::config::cache_dir().join("vidy/dash/a-720.edl");
        let inside = inside.to_str().unwrap();
        let s = Source::from_json(&json!({"url": inside, "format": "edl", "height": 720, "hls": true})).unwrap();
        assert!(s.edl && !s.hls && s.height == 720);
        assert_eq!(Source::from_json(&s.to_json()).unwrap(), s);
        let climbs = format!("{}/../../x.edl", crate::config::cache_dir().display());
        for bad in ["/etc/x.edl", climbs.as_str(), "https://h/a.edl"] {
            assert!(Source::from_json(&json!({"url": bad, "format": "edl"})).is_none(), "{bad}");
        }
        assert!(Source::from_json(&json!({"url": inside})).is_none(), "a file must say what it is");
    }

    #[test]
    fn a_manifest_keeps_the_tracks_to_take() {
        let s = Source::from_json(&json!({"url": "https://h/m", "format": "dash", "tracks": ["4", "a-en", "x/best", ""], "hls": true})).unwrap();
        assert!(s.dash && !s.edl);
        assert_eq!(s.tracks, ["4", "a-en"]);
        assert_eq!(Source::from_json(&s.to_json()).unwrap(), s);
    }

    #[test]
    fn picture_sizes_have_their_usual_names() {
        let named: Vec<i64> = [(1920, 800), (1280, 720), (864, 486), (854, 480), (640, 360), (0, 0)].iter().map(|&(w, h)| rung(w, h)).collect();
        assert_eq!(named, [1080, 720, 480, 480, 360, 0]);
    }

    #[test]
    fn hls_hint_only_for_disguised_addresses() {
        let mut s = Source::new("https://h/m/abc");
        s.hls = true;
        assert!(s.hls_hint());
        s.url = "https://h/index.m3u8?s=1".into();
        assert!(!s.hls_hint());
    }
}
