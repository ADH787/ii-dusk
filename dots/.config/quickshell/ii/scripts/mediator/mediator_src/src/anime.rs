//! Anime from the streaming add-ons. A show id is `<add-on>:<the add-on's own id>`.
use crate::addon::{self, Addon};
use crate::source::{ProviderError, Source};
use crate::{fileio, native_progress as np};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

pub const SEARCH_TTL: f64 = 600.0;
pub const EPISODE_TTL: f64 = 1800.0;
/// The add-on that took over from the built-in hianime.at client.
pub const SUCCESSOR: &str = "ani-cli";

fn fail(s: impl Into<String>) -> ProviderError {
    ProviderError(s.into())
}

pub struct Found {
    pub episode: Value,
    pub source: Source,
    /// what the add-on says this show is on AniList; 0 when it does not say
    pub anilist_id: i64,
}

pub fn split_id(show_id: &str) -> Result<(&str, &str), ProviderError> {
    match show_id.split_once(':') {
        Some((name, id)) if !name.is_empty() && !id.is_empty() => Ok((name, id)),
        _ => Err(fail(format!("'{show_id}' was saved from the old anime source: search for the show and pick it again"))),
    }
}

fn owner(show_id: &str) -> Result<(Addon, String), ProviderError> {
    let (name, id) = split_id(show_id)?;
    let addon = addon::named(name).ok_or_else(|| fail(format!("the add-on '{name}' that listed this show is disabled or missing")))?;
    Ok((addon, id.to_string()))
}

fn cache_path(kind: &str, key: &str) -> PathBuf {
    let digest: String = Sha256::digest(key.as_bytes()).iter().take(16).map(|b| format!("{b:02x}")).collect();
    crate::config::cache_dir().join(kind).join(format!("{digest}.json"))
}

fn cached(path: &Path, ttl: Option<f64>) -> Option<Vec<Value>> {
    if let Some(ttl) = ttl {
        let age = SystemTime::now().duration_since(std::fs::metadata(path).ok()?.modified().ok()?).ok()?;
        if age.as_secs_f64() > ttl {
            return None;
        }
    }
    serde_json::from_str::<Value>(&std::fs::read_to_string(path).ok()?).ok()?.as_array().filter(|a| !a.is_empty()).cloned()
}

fn store(path: &Path, items: &[Value]) {
    let _ = fileio::atomic_write_text(path, &Value::Array(items.to_vec()).to_string(), 0o644);
}

pub fn search(query: &str) -> Result<Vec<Value>, ProviderError> {
    let query = query.trim();
    if query.is_empty() {
        return Err(fail("enter an anime title to search"));
    }
    let path = cache_path("anime-search", &query.to_lowercase());
    if let Some(hit) = cached(&path, Some(SEARCH_TTL)) {
        return Ok(hit);
    }
    let (addons, mut problems) = addon::providing("anime");
    if addons.is_empty() {
        let why = if problems.is_empty() { String::new() } else { format!(" ({})", problems.join("; ")) };
        return Err(fail(format!("no anime add-on is installed in {} or {}{why}", addon::bundled_dir().display(), addon::user_dir().display())));
    }
    // asked alongside, so covers cost no extra wait
    let cards = {
        let query = query.to_string();
        std::thread::spawn(move || crate::browse::anime("search", &query).unwrap_or_default())
    };
    let mut cards = Some(cards);
    let mut answered = false;
    for (a, info) in addons {
        match addon::call(&a, "search", json!({"query": query}), addon::SEARCH_TIME) {
            Ok(reply) => {
                answered = true;
                let mut results: Vec<Value> = reply["results"].as_array().cloned().unwrap_or_default().iter().filter_map(|r| {
                    let id = r["id"].as_str().filter(|i| !i.is_empty())?;
                    let text = |k: &str| r[k].as_str().unwrap_or("");
                    let title = if text("title").is_empty() { id } else { text("title") };
                    Some(json!({"id": format!("{}:{id}", a.name), "title": title, "poster": text("poster"), "description": text("description")}))
                }).collect();
                if !results.is_empty() {
                    if let Some(Ok(cards)) = cards.take().map(|c| c.join()) {
                        dress(&mut results, &cards);
                    }
                    store(&path, &results);
                    return Ok(results);
                }
            }
            Err(e) => problems.push(format!("{}: {e}", info.label)),
        }
    }
    if answered { Ok(vec![]) } else { Err(fail(problems.join(" | "))) }
}

fn title_key(title: &str) -> String {
    title.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect()
}

/// The add-ons know titles; covers and synopses come from the AniList cards, matched by name.
fn dress(results: &mut [Value], cards: &Value) {
    for result in results {
        let key = title_key(result["title"].as_str().unwrap_or(""));
        let card = cards.as_array().into_iter().flatten().find(|c| {
            !key.is_empty() && ["title", "search"].iter().any(|k| title_key(c[*k].as_str().unwrap_or("")) == key)
        });
        let Some(card) = card else { continue };
        for field in ["poster", "description"] {
            if result[field].as_str().unwrap_or("").is_empty() {
                result[field] = json!(card[field].as_str().unwrap_or(""));
            }
        }
    }
}

pub fn episodes(show_id: &str) -> Result<Vec<Value>, ProviderError> {
    let path = cache_path("anime-episodes", show_id);
    // Refresh lists written before thumbnails were supported. The older list can still
    // be used offline, and an empty thumbnail in a new list is a valid provider response.
    if let Some(hit) = cached(&path, Some(EPISODE_TTL))
        .filter(|episodes| episodes.iter().all(|ep| ep.get("thumbnail").is_some()))
    {
        return Ok(hit);
    }
    let (a, id) = owner(show_id)?;
    let asked = addon::call(&a, "episodes", json!({"id": id}), addon::SEARCH_TIME).and_then(|reply| {
        let list: Vec<Value> = reply["episodes"].as_array().cloned().unwrap_or_default().iter().filter_map(|e| {
            let id = e["id"].as_str().filter(|i| !i.is_empty())?;
            let text = |k: &str| e[k].as_str().unwrap_or("");
            let thumbnail = text("thumbnail");
            let thumbnail = if thumbnail.starts_with("https://") || thumbnail.starts_with("http://") {
                thumbnail
            } else {
                ""
            };
            Some(json!({"id": id, "number": text("number"), "title": text("title"), "thumbnail": thumbnail}))
        }).collect();
        if list.is_empty() { Err("listed no episodes".into()) } else { Ok(list) }
    });
    match asked {
        Ok(list) => {
            store(&path, &list);
            Ok(list)
        }
        // an older list is better than none while the source is down
        Err(e) => cached(&path, None).ok_or_else(|| fail(format!("{}: {e}", a.name))),
    }
}

fn servers_path() -> PathBuf {
    np::state_dir().join("anime-servers.json")
}

/// One episode's stream. `skip` names hosts that already failed in this attempt; with
/// `self_contained`, streams needing a second audio file are left out.
pub fn resolve(show_id: &str, episode_id: &str, dub: bool, quality: &str, skip: &[String], self_contained: bool) -> Result<Found, ProviderError> {
    let (a, id) = owner(show_id)?;
    let last_server = fileio::read_json(&servers_path())[show_id].as_str().unwrap_or("").to_string();
    let request = json!({"id": id, "episode": episode_id, "dub": dub, "quality": if quality.is_empty() { "best" } else { quality },
        "server": last_server, "anilist_id": np::show_anilist_id(show_id)});
    let reply = addon::call(&a, "resolve", request, addon::RESOLVE_TIME).map_err(|e| fail(format!("{}: {e}", a.name)))?;
    let offered = addon::streams(&reply);
    if offered.is_empty() {
        return Err(fail(format!("{}: listed no playable stream", a.name)));
    }
    let wanted: Vec<Source> = offered.into_iter()
        .filter(|s| !(self_contained && !s.audio.is_empty()) && !(!s.server.is_empty() && skip.contains(&s.server)))
        .collect();
    if wanted.is_empty() {
        return Err(fail(format!("{}: no other server has this episode", a.name)));
    }
    let source = addon::first_live(wanted)
        .map_err(|e| fail(format!("{}: every link failed its playlist check ({e})", a.name)))?;
    if !source.server.is_empty() {
        let _ = fileio::update_json(&servers_path(), |d| {
            d.insert(show_id.to_string(), json!(source.server));
        });
    }
    // the number is the add-on's id for an episode, so no second lookup is needed to describe it
    let episode = cached(&cache_path("anime-episodes", show_id), None)
        .and_then(|list| list.into_iter().find(|e| e["id"] == episode_id))
        .unwrap_or_else(|| json!({"id": episode_id, "number": episode_id, "title": ""}));
    Ok(Found { episode, source, anilist_id: reply["anilist_id"].as_i64().unwrap_or(0).max(0) })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn covers_are_matched_by_either_title() {
        let mut results = vec![json!({"title": "Sousou no Frieren", "poster": "", "description": ""}), json!({"title": "Frieren: Beyond Journey’s End Season 2", "poster": ""}), json!({"title": "Other", "poster": "mine"})];
        let cards = json!([{"title": "Frieren: Beyond Journey’s End", "search": "Sousou no Frieren", "poster": "p1", "description": "d1"},
            {"title": "Other", "search": "Other", "poster": "p3"}]);
        dress(&mut results, &cards);
        assert_eq!((results[0]["poster"].as_str(), results[0]["description"].as_str()), (Some("p1"), Some("d1")));
        assert_eq!(results[1]["poster"], "", "a sequel is not its first season");
        assert_eq!(results[2]["poster"], "mine");
    }
}
