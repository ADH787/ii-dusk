//! One show across the library, Jellyfin and online streams. An episode is (season, number):
//! it plays from disk when the library has it, from Jellyfin when the server does, and is
//! streamed otherwise. What was watched counts wherever it was watched.
use crate::catalog::{Entry, Title};
use crate::config::Config;
use crate::jellyfin as jf;
use crate::parse::norm_key;
use crate::resume::MIN_RESUME;
use crate::source::Source;
use crate::state::State;
use crate::{native_progress as np, stremio};
use serde_json::{json, Value};
use std::collections::BTreeMap;

pub type Number = (i32, i64);

/// The server is asked briefly: a film night does not wait on a machine that is off.
const SERVER_TIME: f64 = 5.0;

/// The IMDb id of a show in the library or on the server, from what was looked up about it.
pub fn imdb_of(title: &Title) -> Option<String> {
    if title.lib != "shows" {
        return None;
    }
    let known = |v: &Value| v.as_str().filter(|i| i.len() > 2 && i.starts_with("tt") && i[2..].bytes().all(|b| b.is_ascii_digit())).map(String::from);
    known(&title.remote["ProviderIds"]["Imdb"]).or_else(|| known(&crate::info::find(title)?["ids"]["imdb"]))
}

pub fn show_id(imdb: &str) -> String {
    format!("{}series:{imdb}", stremio::PREFIX)
}

/// (season, number) of a series episode id such as `tt123:2:6`.
pub fn number_of(episode_id: &str) -> Option<Number> {
    let mut parts = episode_id.rsplitn(3, ':');
    let (number, season) = (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?);
    parts.next()?;
    Some((season, number))
}

/// The numbered episode a file or server item is, when it is one.
pub fn number_in(e: &Entry) -> Option<Number> {
    let n = e.episode.filter(|_| e.kind == "episode")?;
    let season = e.season.unwrap_or(1);
    (season > 0 && n >= 1.0 && n.fract() == 0.0).then_some((season, n as i64))
}

fn entry(title: &Title, at: Number) -> Option<&Entry> {
    title.entries.iter().find(|e| number_in(e) == Some(at))
}

/// The title among `titles` that is this show: by IMDb id, else by a name only one of them has.
fn pick(titles: Vec<Title>, imdb: &str, name: &str) -> Option<Title> {
    if let Some(found) = titles.iter().position(|t| imdb_of(t).as_deref() == Some(imdb)) {
        return titles.into_iter().nth(found);
    }
    let wanted = norm_key(name);
    let mut named = titles.into_iter().filter(|t| !wanted.is_empty() && norm_key(&t.name) == wanted && imdb_of(t).is_none());
    // two shows of one name (a remake): there is no telling which is meant
    named.next().filter(|_| named.next().is_none())
}

fn client(cfg: &Config) -> jf::Jellyfin {
    let http = jf::Http::new(&cfg.jellyfin.url, &cfg.jellyfin.token).with_timeout(SERVER_TIME);
    jf::Jellyfin::with_http(&cfg.jellyfin, Box::new(http), jf::cache_dir(), Box::new(crate::state::now))
}

/// `work`'s answer if it comes in time. A click must not hang on a machine that is off; what
/// is still running is left to finish or die with the process.
pub fn within<T: Send + 'static>(seconds: f64, work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (send, receive) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = send.send(work());
    });
    receive.recv_timeout(std::time::Duration::from_secs_f64(seconds)).ok()
}

/// The show's episode list for starting `episode_id` (any, when empty): the saved one however
/// old, when it has that episode, so that a file plays at once with or without a network.
pub fn online_list(show: &str, episode_id: &str) -> Vec<Value> {
    let saved = stremio::split_show(show).ok().and_then(|(_, imdb)| stremio::cached_episodes(&imdb, None));
    if let Some(list) = saved.filter(|l| episode_id.is_empty() || l.iter().any(|e| e["id"] == episode_id)) {
        return list;
    }
    let show = show.to_string();
    within(SERVER_TIME, move || stremio::episodes(&stremio::Endpoints::default(), &show).unwrap_or_default()).unwrap_or_default()
}

/// Brings the saved server listing and watch state up to date when it has gone old.
pub fn refresh(cfg: &Config, state: Option<&State>) {
    if !cfg.jellyfin.configured() || !client(cfg).kinds().contains(&"shows") {
        return;
    }
    if let Ok(listing) = client(cfg).library("shows", false, false) {
        if let Some(state) = state.filter(|_| !listing.stale) {
            jf::merge_into_state(state, &listing);
        }
    }
}

/// One record of an episode having been played.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Seen {
    pub at: f64,
    pub position: f64,
    pub watched: bool,
}

pub struct Series {
    pub show_id: String,
    pub imdb: String,
    pub name: String,
    pub local: Option<Title>,
    cfg: Config,
}

impl Series {
    pub fn find(cfg: &Config, show: &str, name: &str) -> Option<Series> {
        let (kind, imdb) = stremio::split_show(show).ok()?;
        if kind != "series" {
            return None;
        }
        let local = cfg.libraries.get("shows").filter(|r| !r.is_empty()).and_then(|root| pick(crate::catalog::scan("shows", root).0, &imdb, name));
        Some(Series { show_id: show.into(), imdb, name: name.into(), local, cfg: cfg.clone() })
    }

    /// The server's copy, from the saved listing: nothing here goes online.
    pub fn remote(&self) -> Option<Title> {
        if !self.cfg.jellyfin.configured() {
            return None;
        }
        pick(client(&self.cfg).cached_library("shows")?.titles, &self.imdb, &self.name)
    }

    pub fn local_file(&self, at: Number) -> Option<String> {
        let path = entry(self.local.as_ref()?, at)?.path.clone();
        std::fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() > 0).then_some(path)
    }

    /// The server's stream of an episode, only while the server answers for it.
    pub fn server_source(&self, at: Number) -> Option<Source> {
        let remote = self.remote()?;
        let found = entry(&remote, at)?;
        client(&self.cfg).item_user_data(&found.remote_id).ok()?;
        let mut source = Source::new(found.path.clone());
        source.private = true;
        Some(source)
    }

    /// `known` (the online list) plus whatever is owned and missing from it, in order.
    pub fn episodes(&self, known: Vec<Value>) -> Vec<Value> {
        let mut all: BTreeMap<Number, Value> = BTreeMap::new();
        for e in &known {
            match e["id"].as_str().and_then(number_of) {
                Some(at) => all.insert(at, e.clone()),
                None => return known, // numbered some other way: leave the list as it is
            };
        }
        let owned: Vec<Title> = self.local.iter().cloned().chain(self.remote()).collect();
        for e in owned.iter().flat_map(|t| &t.entries) {
            let Some((season, number)) = number_in(e) else { continue };
            all.entry((season, number)).or_insert_with(|| json!({
                "id": format!("{}:{season}:{number}", self.imdb), "number": format!("S{season:02}E{number:02}"), "title": e.name,
            }));
        }
        // a file holding two episodes must not be followed by the second one again
        for e in owned.iter().flat_map(|t| &t.entries) {
            let (Some((season, first)), Some(last)) = (number_in(e), e.episode_end) else { continue };
            for number in first + 1..=i64::from(last) {
                if !owned.iter().any(|t| entry(t, (season, number)).is_some()) {
                    all.remove(&(season, number));
                }
            }
        }
        all.into_values().collect()
    }

    /// The newest record of every episode, from the library, the server and streaming alike.
    pub fn seen(&self, state: &State) -> BTreeMap<Number, Seen> {
        let mut out: BTreeMap<Number, Seen> = BTreeMap::new();
        let mut add = |at: Number, new: Seen| {
            if out.get(&at).is_none_or(|old| new.at > old.at) {
                out.insert(at, new);
            }
        };
        for title in self.local.iter().cloned().chain(self.remote()) {
            for (path, p) in state.for_title(&title.id).unwrap_or_default() {
                if let Some(at) = title.entries.iter().find(|e| e.path == path).and_then(number_in) {
                    add(at, Seen { at: p.updated, position: p.position, watched: p.watched });
                }
            }
        }
        for s in np::recent(usize::MAX).into_iter().filter(|s| s["show_id"] == self.show_id.as_str()) {
            if let Some(at) = s["episode_id"].as_str().and_then(number_of) {
                add(at, Seen { at: s["updated_at"].as_f64().unwrap_or(0.0), position: s["position"].as_f64().unwrap_or(0.0), watched: s["watched"] == true });
            }
        }
        out
    }

    /// Where to start `episode_id`; `None` when nothing is recorded about it.
    pub fn resume_at(&self, state: &State, episode_id: &str) -> Option<f64> {
        let seen = *self.seen(state).get(&number_of(episode_id)?)?;
        Some(if !seen.watched && seen.position >= MIN_RESUME { seen.position } else { 0.0 })
    }

    /// The episode to go on with out of `order`: the one played last, or the one after it when
    /// that was finished. `None` when the last of the list has been watched.
    pub fn next_up(&self, state: &State, order: &[Value]) -> Option<String> {
        let numbered: Vec<(Number, String)> = order.iter().filter_map(|e| {
            let id = e["id"].as_str()?;
            Some((number_of(id)?, id.to_string()))
        }).collect();
        next_in(&self.seen(state), &numbered).or_else(|| {
            if !self.seen(state).is_empty() {
                return None;
            }
            // never watched: begin with what is on hand
            numbered.iter().find(|(at, _)| self.local_file(*at).is_some()).or_else(|| numbered.first()).map(|(_, id)| id.clone())
        })
    }

    /// Writes progress against the library's file and the server's item of this episode, so
    /// both lists agree with what was watched, wherever it played from.
    pub fn record(&self, state: &State, episode_id: &str, position: f64, duration: f64, watched: bool) {
        let Some(at) = number_of(episode_id) else { return };
        if duration <= 0.0 {
            return; // never opened: nothing was watched, and nothing saved must be overwritten
        }
        let position = if watched || position < MIN_RESUME { 0.0 } else { position };
        let remote = self.remote();
        for title in self.local.iter().chain(remote.iter()) {
            if let Some(e) = entry(title, at) {
                let _ = state.put(&e.path, &title.id, position, duration, watched, e.size, &e.label(), None);
            }
        }
    }

    /// Tells the server, when it has this episode. False when it could not be told.
    pub fn report(&self, episode_id: &str, position: f64, watched: bool) -> bool {
        let Some(found) = number_of(episode_id).and_then(|at| entry(&self.remote()?, at).map(|e| e.remote_id.clone())) else { return true };
        let position = if watched || position < MIN_RESUME { 0.0 } else { position };
        client(&self.cfg).report(&found, position, 0.0, watched).is_ok()
    }
}

/// The episode after what was played last, or that one again when it was left unfinished.
fn next_in(seen: &BTreeMap<Number, Seen>, order: &[(Number, String)]) -> Option<String> {
    let (at, last) = seen.iter().filter(|(at, _)| order.iter().any(|(n, _)| n == *at))
        .max_by(|a, b| a.1.at.total_cmp(&b.1.at))?;
    let i = order.iter().position(|(n, _)| n == at)?;
    order.get(i + usize::from(last.watched)).map(|(_, id)| id.clone())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn order() -> Vec<(Number, String)> {
        [(1, 1), (1, 2), (2, 1)].iter().map(|(s, e)| ((*s, *e), format!("tt1:{s}:{e}"))).collect()
    }

    fn seen(rows: &[(Number, f64, bool)]) -> BTreeMap<Number, Seen> {
        rows.iter().map(|(n, at, watched)| (*n, Seen { at: *at, position: 100.0, watched: *watched })).collect()
    }

    #[test]
    fn episode_ids_carry_their_numbers() {
        assert_eq!(number_of("tt33043892:2:6"), Some((2, 6)));
        assert_eq!(number_of("12"), None);
        assert_eq!(number_of("2:6"), None);
    }

    #[test]
    fn what_was_played_last_decides_what_is_next() {
        assert_eq!(next_in(&seen(&[((1, 1), 1.0, true)]), &order()).as_deref(), Some("tt1:1:2"));
        assert_eq!(next_in(&seen(&[((1, 2), 1.0, true)]), &order()).as_deref(), Some("tt1:2:1"), "over the season break");
        assert_eq!(next_in(&seen(&[((1, 1), 2.0, false), ((2, 1), 1.0, true)]), &order()).as_deref(), Some("tt1:1:1"));
        assert_eq!(next_in(&seen(&[((2, 1), 1.0, true)]), &order()), None);
        assert_eq!(next_in(&BTreeMap::new(), &order()), None);
    }
}
