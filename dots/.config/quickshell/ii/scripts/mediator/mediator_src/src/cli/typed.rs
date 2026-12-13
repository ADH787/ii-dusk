//! The commands meant for typing: play, search, next, mark and sources. Each one looks through
//! the local library (and Jellyfin), then what was streamed before, then online.
use super::{die, library, online, CliError, Ctx, Res, Span};
use crate::catalog::Title;
use crate::picker::make_picker;
use crate::resume::{fmt_time, plan_for};
use crate::{addon, anime, browse, native_progress as np, stremio};
use serde_json::{json, Value};
use std::io::IsTerminal;
use std::time::Instant;

#[derive(Default)]
pub struct PlayArgs {
    pub words: Vec<String>,
    pub episode: Option<String>,
    pub span: Span,
    pub one: bool,
    pub path: Option<String>,
    pub resume: bool,
    pub rewatch: bool,
    pub anime: bool,
    pub online: bool,
    pub dub: bool,
    pub quality: String,
    pub dry_run: bool,
    pub detach: bool,
}

/// Lower case letters and digits only, words kept apart: how titles are compared.
fn words_of(text: &str) -> Vec<String> {
    text.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(String::from).collect()
}

fn text(v: &Value, k: &str) -> String {
    match &v[k] {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

/// One of `labels`; the only one needs no question. Without a terminal the choices are listed.
fn choose(ctx: &Ctx, labels: &[String], prompt: &str, ids: &[String]) -> Result<usize, CliError> {
    if labels.len() == 1 {
        return Ok(0);
    }
    if !(std::io::stdin().is_terminal() && std::io::stdout().is_terminal()) {
        let rows: Vec<String> = labels.iter().zip(ids).take(20).map(|(l, id)| format!("  {id}\t{l}")).collect();
        return die(format!("several things match, name one by its id:\n{}", rows.join("\n")));
    }
    let picker = make_picker(&ctx.cfg.picker)?;
    picker.choose(labels, prompt).ok_or_else(|| CliError("nothing chosen".into()))
}

/// The typed commands look at Jellyfin whenever it is set up, from its saved listing so nothing
/// waits on the server; the listing is refreshed behind them.
pub(super) fn include_jellyfin(ctx: &mut Ctx) {
    if ctx.cfg.jellyfin.configured() {
        ctx.jellyfin = true;
        ctx.jellyfin_any_age = true;
        library::refresh_jellyfin_behind(ctx);
    }
}

/// A saved listing picks the title; what was watched elsewhere is read again before playing it.
fn up_to_date(ctx: &Ctx, t: Title) -> Title {
    if t.source != "jellyfin" {
        return t;
    }
    let (titles, problems) = super::load_jellyfin(&ctx.cfg, std::slice::from_ref(&t.lib), Some(ctx.state()), false);
    for p in problems {
        crate::notify::warn(&format!("mediator: {p}"));
    }
    titles.into_iter().find(|x| x.id == t.id).unwrap_or(t)
}

fn title_label(t: &Title) -> String {
    if t.source == "jellyfin" { format!("{}  · Jellyfin", t.display()) } else { t.display() }
}

// ---- what is in progress ----

pub enum Pending {
    Local(Title),
    Stream(Value),
}

pub struct Candidate {
    pub updated: f64,
    pub name: String,
    pub next: String,
    pub what: Pending,
}

/// The episode a streamed show goes on with, and where in it. `None` when it is finished.
fn stream_next(state: &Value) -> Option<(String, bool)> {
    if state["watched"].as_bool().unwrap_or(false) {
        np::next_episode(Some(state)).map(|e| (text(&e, "id"), true))
    } else {
        Some((text(state, "episode_id"), false))
    }
}

fn describe_stream(state: &Value) -> Option<String> {
    let (id, moved_on) = stream_next(state)?;
    let number = state["episodes"].as_array().and_then(|a| a.iter().find(|e| e["id"] == id.as_str())).map(|e| text(e, "number")).filter(|n| !n.is_empty())
        .unwrap_or_else(|| text(state, "episode_number"));
    let label = match number.as_str() {
        "" => String::new(),
        n if n.starts_with('S') => n.to_string(),
        n => format!("episode {n}"),
    };
    let position = state["position"].as_f64().unwrap_or(0.0);
    let tail = if moved_on { "next".to_string() } else if position >= 5.0 { format!("resume at {}", fmt_time(position)) } else { "start".to_string() };
    Some(if label.is_empty() { tail } else { format!("{label}, {tail}") })
}

/// Everything with something left to watch, most recent first.
pub fn in_progress(ctx: &Ctx, limit: usize) -> Vec<Candidate> {
    let mut found = vec![];
    // loading the titles brings in what the server says was watched, so it comes first
    let titles = ctx.titles();
    for recent in ctx.state().recent_titles(limit as i64 * 3).unwrap_or_default() {
        let Some(t) = titles.iter().find(|t| t.id == recent.title_id) else { continue };
        let plan = plan_for(t, &ctx.state().for_title(&t.id).unwrap_or_default());
        if plan.entry.is_none() || plan.reason == "finished" {
            continue;
        }
        found.push(Candidate { updated: recent.updated, name: t.display(), next: plan.describe(), what: Pending::Local(t.clone()) });
    }
    for state in np::recent_shows(limit * 3) {
        let Some(next) = describe_stream(&state) else { continue };
        found.push(Candidate { updated: state["updated_at"].as_f64().unwrap_or(0.0), name: text(&state, "title"), next, what: Pending::Stream(state) });
    }
    // a show both in the library and streamed is one entry. Playing it records both, a moment
    // apart, and the streamed one names the episode that comes next
    let streamed: std::collections::HashMap<String, f64> = found.iter().filter_map(|c| match &c.what {
        Pending::Stream(s) => Some((text(s, "show_id"), c.updated)),
        _ => None,
    }).collect();
    found.retain(|c| match &c.what {
        Pending::Local(t) => !crate::series::imdb_of(t).and_then(|i| streamed.get(&crate::series::show_id(&i))).is_some_and(|at| *at >= c.updated - 60.0),
        _ => true,
    });
    found.sort_by(|a, b| b.updated.partial_cmp(&a.updated).unwrap_or(std::cmp::Ordering::Equal));
    found.truncate(limit);
    found
}

fn saved_streams(query: &str) -> Vec<Value> {
    let wanted = words_of(query);
    let all: Vec<Value> = np::recent_shows(500).into_iter().filter(|s| {
        let have = words_of(&text(s, "title"));
        !wanted.is_empty() && wanted.iter().all(|w| have.contains(w))
    }).collect();
    let exact: Vec<Value> = all.iter().filter(|s| words_of(&text(s, "title")) == wanted).cloned().collect();
    if exact.is_empty() { all } else { exact }
}

// ---- episodes ----

/// The episode `asked` for: a number, S01E05 or 1x05.
pub fn find_episode(episodes: &[Value], asked: &str, season: Option<i32>) -> Option<String> {
    let asked = asked.trim();
    if let Some(e) = episodes.iter().find(|e| text(e, "id") == asked && asked.contains(':')) {
        return Some(text(e, "id"));
    }
    let pair = crate::parse::rx(r"(?i)\A(?:s(\d+)e(\d+)|(\d+)x(\d+))\z").captures(asked).ok().flatten().and_then(|c| {
        let n = |a: usize, b: usize| c.get(a).or_else(|| c.get(b)).and_then(|m| m.as_str().parse::<i64>().ok());
        Some((n(1, 3)?, n(2, 4)?))
    });
    let seasons = episodes.iter().any(|e| text(e, "number").starts_with('S'));
    let wanted = match (pair, asked.parse::<i64>()) {
        (Some((s, e)), _) if seasons => format!("S{s:02}E{e:02}"),
        (Some((_, e)), _) => e.to_string(),
        (None, Ok(n)) if seasons => format!("S{:02}E{n:02}", season.unwrap_or(1)),
        _ => asked.to_string(),
    };
    episodes.iter().find(|e| text(e, "number") == wanted).map(|e| text(e, "id"))
}

fn episode_label(e: &Value) -> String {
    format!("{}  {}", text(e, "number"), text(e, "title")).trim().to_string()
}

fn list_episodes(show_id: &str) -> Result<Vec<Value>, CliError> {
    if stremio::is_show(show_id) {
        stremio::episodes(&stremio::Endpoints::default(), show_id).map_err(|e| CliError(e.0))
    } else {
        anime::episodes(show_id).map_err(|e| CliError(e.0))
    }
}

struct Stream {
    show: String,
    episode: String,
    title: String,
    poster: String,
    dub: bool,
    quality: String,
    anilist_id: Option<i64>,
    season: Option<i64>,
    total: Option<i64>,
}

fn start(ctx: &mut Ctx, s: Stream, dry_run: bool) -> Res {
    let label = s.label();
    let line = format!("{}{}{label}", s.title, if label.is_empty() { "" } else { ": " });
    if dry_run {
        println!("{line}  [{}]", s.show);
        return Ok(0);
    }
    eprintln!("{line}");
    online::stream_play(ctx, s.show, s.episode, s.title, s.poster, s.dub, s.quality, None, s.anilist_id, s.season, s.total, false, false, false, false, false)
}

impl Stream {
    /// A readable name for the episode; ids of series carry their numbers.
    fn label(&self) -> String {
        match self.episode.split(':').collect::<Vec<_>>().as_slice() {
            [_, season, episode] => format!("S{:0>2}E{:0>2}", season, episode),
            [movie] if movie.starts_with("tt") => String::new(),
            _ => format!("episode {}", self.episode),
        }
    }
}

/// Go on with a show that was streamed before.
fn resume_stream(ctx: &mut Ctx, state: &Value, a: &PlayArgs) -> Res {
    let show = text(state, "show_id");
    let saved = state["episodes"].as_array().cloned().unwrap_or_default();
    let title = text(state, "title");
    let episode = match &a.episode {
        Some(asked) => {
            let found = find_episode(&saved, asked, a.span.season);
            match found {
                Some(id) => id,
                // the remembered list may be older than the episode asked for
                None => find_episode(&list_episodes(&show)?, asked, a.span.season).ok_or_else(|| CliError(format!("{title} has no episode {asked}")))?,
            }
        }
        None if a.rewatch => saved.first().map(|e| text(e, "id")).unwrap_or_else(|| text(state, "episode_id")),
        None => match stream_next(state) {
            Some((id, _)) => id,
            None => return die(format!("{title}: everything listed is watched (--rewatch starts over)")),
        },
    };
    let number = |k: &str| state[k].as_i64().filter(|n| *n > 0);
    // movies and series follow the setting unless told otherwise
    let quality = if a.quality.is_empty() && !stremio::is_show(&show) { text(state, "quality") } else { a.quality.clone() };
    start(ctx, Stream { show, episode, title, poster: text(state, "poster"), dub: a.dub || state["dub"].as_bool().unwrap_or(false), quality,
        anilist_id: number("anilist_id"), season: number("season"), total: number("total") }, a.dry_run)
}

/// Start a show found online, asking which episode when there is a choice and a terminal.
fn play_found(ctx: &mut Ctx, show: String, title: String, poster: String, a: &PlayArgs) -> Res {
    if let Some(state) = np::recent_shows(500).into_iter().find(|s| s["show_id"] == show.as_str()) {
        return resume_stream(ctx, &state, a);
    }
    let episodes = list_episodes(&show)?;
    let episode = match &a.episode {
        Some(asked) => find_episode(&episodes, asked, a.span.season).ok_or_else(|| CliError(format!("{title} has no episode {asked}")))?,
        None if episodes.len() > 1 && std::io::stdin().is_terminal() && std::io::stdout().is_terminal() => {
            let labels: Vec<String> = episodes.iter().map(episode_label).collect();
            let ids: Vec<String> = episodes.iter().map(|e| text(e, "id")).collect();
            ids[choose(ctx, &labels, "Episode", &ids)?].clone()
        }
        None => episodes.first().map(|e| text(e, "id")).ok_or_else(|| CliError(format!("{title} has no episodes")))?,
    };
    start(ctx, Stream { show, episode, title, poster, dub: a.dub, quality: a.quality.clone(), anilist_id: None, season: None, total: None }, a.dry_run)
}

// ---- search ----

pub struct Hit {
    pub id: String,
    pub title: String,
    pub year: String,
    pub kind: String,
    pub poster: String,
    /// where the source listed it among its own results of this kind (0 is its best match)
    pub place: usize,
}

impl Hit {
    fn label(&self) -> String {
        let year = if self.year.is_empty() { String::new() } else { format!(" ({})", self.year) };
        format!("{}{year}  · {}", self.title, self.kind)
    }
}

/// Movies and series, then anime; the second value says what could not be asked.
fn online_hits(query: &str, anime_only: bool) -> (Vec<Hit>, Vec<String>) {
    let (mut hits, mut problems) = (vec![], vec![]);
    std::thread::scope(|scope| {
        let cartoons = scope.spawn(|| anime::search(query));
        if !anime_only {
            match browse::search(query) {
                Ok(found) => {
                    let mut places: std::collections::HashMap<String, usize> = Default::default();
                    for card in found.as_array().into_iter().flatten() {
                        let (kind, id) = (text(card, "type"), text(card, "id"));
                        let place = places.entry(kind.clone()).and_modify(|n| *n += 1).or_insert(0);
                        hits.push(Hit { id: format!("{}{kind}:{id}", stremio::PREFIX), title: text(card, "name"), year: text(card, "year"), kind, poster: text(card, "poster"), place: *place });
                    }
                }
                Err(e) => problems.push(format!("movies and series: {e}")),
            }
        }
        match cartoons.join() {
            Ok(Ok(found)) => hits.extend(found.iter().enumerate().map(|(place, r)| Hit { id: text(r, "id"), title: text(r, "title"), year: String::new(), kind: "anime".into(), poster: text(r, "poster"), place })),
            Ok(Err(e)) => problems.push(format!("anime: {e}")),
            Err(_) => problems.push("anime: the search crashed".into()),
        }
    });
    // The title that was asked for comes first, the one the source ranks highest before the
    // obscure namesakes (a stub film with the same name as a famous series); the sort is stable
    let wanted = words_of(query);
    hits.sort_by_key(|h| (words_of(&h.title) != wanted, h.place));
    (hits, problems)
}

pub fn search(ctx: &mut Ctx, words: &[String], anime_only: bool, json_out: bool) -> Res {
    let query = words.join(" ");
    include_jellyfin(ctx);
    let local: Vec<&Title> = if anime_only { vec![] } else { crate::selection::resolve(ctx.titles(), &query) };
    let (hits, problems) = online_hits(&query, anime_only);
    if json_out {
        let local: Vec<Value> = local.iter().map(|t| json!({"id": t.id, "title": t.display(), "kind": t.lib})).collect();
        let online: Vec<Value> = hits.iter().map(|h| json!({"id": h.id, "title": h.title, "year": h.year, "kind": h.kind})).collect();
        println!("{}", json!({"query": query, "library": local, "online": online, "problems": problems}));
        return Ok(0);
    }
    if !local.is_empty() {
        println!("In your library");
        for t in &local {
            println!("  {}\n      {}", title_label(t), t.id);
        }
    }
    for (head, anime) in [("Movies and series", false), ("Anime", true)] {
        let group: Vec<&Hit> = hits.iter().filter(|h| (h.kind == "anime") == anime).collect();
        if group.is_empty() {
            continue;
        }
        println!("{head}");
        for h in group.iter().take(12) {
            println!("  {}\n      {}", h.label(), h.id);
        }
    }
    for p in &problems {
        eprintln!("mediator: {p}");
    }
    if local.is_empty() && hits.is_empty() {
        println!("nothing found for {query}");
        return Ok(1);
    }
    println!("\nPlay one with: mediator play '<id>'");
    Ok(0)
}

// ---- play ----

fn play_local(ctx: &mut Ctx, t: Title, a: PlayArgs) -> Res {
    let t = if a.dry_run { t } else { up_to_date(ctx, t) };
    let progress = ctx.state().for_title(&t.id).unwrap_or_default();
    let plan = plan_for(&t, &progress);
    let (queue, position, what) = if let Some(asked) = &a.episode {
        let queue = crate::selection::slice_order(&t, Some(asked), None, a.span.season)?;
        let position = queue.first().and_then(|e| progress.get(&e.path)).filter(|p| !p.watched && p.position >= 5.0).map(|p| p.position).unwrap_or(0.0);
        let what = queue.first().map(|e| e.label()).unwrap_or_default();
        (queue, position, what)
    } else if plan.reason == "finished" || a.rewatch {
        let queue = crate::selection::slice_order(&t, None, None, None)?;
        (queue, 0.0, "from the start".to_string())
    } else {
        (plan.queue.clone(), plan.position, plan.describe())
    };
    if a.dry_run {
        println!("{}: {what}", t.display());
        return Ok(0);
    }
    eprintln!("{}: {what}", t.display());
    // only an episode that was named decides; otherwise the series knows what comes next,
    // also beyond the last file on disk
    let named = (a.episode.is_some() || a.rewatch).then(|| queue.first().map(|e| e.path.clone())).flatten();
    if let Some(r) = library::route(ctx, &t, named.as_deref()) {
        return library::launch_routed(ctx, r, a.detach);
    }
    library::launch(ctx, &t, &queue, position, a.detach)
}

pub fn play(ctx: &mut Ctx, mut a: PlayArgs) -> Res {
    let query = a.words.join(" ");
    include_jellyfin(ctx);
    // naming files or a span of them is about the library
    let whole_season = a.span.season.is_some() && a.episode.is_none();
    if a.path.is_some() || a.resume || a.one || a.span.start.is_some() || a.span.end.is_some()
        || (whole_season && !a.online && !a.anime && !crate::selection::resolve(ctx.titles(), &query).is_empty()) {
        return library::play(ctx, &query, a.span, a.one, a.path, a.resume, a.detach);
    }
    if let Some(season) = a.span.season.filter(|_| whole_season) {
        a.episode = Some(format!("S{season:02}E01"));
    }
    np::migrate_anime(anime::SUCCESSOR);
    // an id from `mediator search`
    let by_id = stremio::is_show(&query) || query.split_once(':').is_some_and(|(name, rest)| !rest.is_empty() && addon::named(name).is_some());
    if by_id {
        let title = if stremio::is_show(&query) {
            let (kind, imdb) = stremio::split_show(&query).map_err(|e| CliError(e.0))?;
            browse::meta(&kind, &imdb).ok().map(|m| text(&m, "name")).filter(|n| !n.is_empty()).unwrap_or(imdb)
        } else {
            query.split_once(':').map(|(_, t)| t.to_string()).unwrap_or_default()
        };
        return play_found(ctx, query.clone(), title, String::new(), &a);
    }
    if !a.online && !a.anime {
        let local: Vec<Title> = crate::selection::resolve(ctx.titles(), &query).into_iter().cloned().collect();
        if !local.is_empty() {
            let labels: Vec<String> = local.iter().map(title_label).collect();
            let ids: Vec<String> = local.iter().map(|t| t.id.clone()).collect();
            let i = choose(ctx, &labels, "Play", &ids)?;
            return play_local(ctx, local[i].clone(), a);
        }
        let saved = saved_streams(&query);
        if !saved.is_empty() {
            let labels: Vec<String> = saved.iter().map(|s| text(s, "title")).collect();
            let ids: Vec<String> = saved.iter().map(|s| text(s, "show_id")).collect();
            let i = choose(ctx, &labels, "Continue", &ids)?;
            return resume_stream(ctx, &saved[i], &a);
        }
    }
    eprintln!("Searching online for {query}…");
    let (mut hits, problems) = online_hits(&query, a.anime);
    if hits.is_empty() {
        let why = if problems.is_empty() { String::new() } else { format!(" ({})", problems.join("; ")) };
        return die(format!("nothing found for {query}{why}"));
    }
    // without a terminal to ask on, an exact title settles it; among several, the one the source
    // lists first of its kind wins when no other exact title ties it
    if !std::io::stdin().is_terminal() {
        let wanted = words_of(&query);
        let exact: Vec<&Hit> = hits.iter().filter(|h| words_of(&h.title) == wanted).collect();
        let best = exact.first().filter(|first| first.place == 0 && exact.iter().skip(1).all(|h| h.place > 0)).map(|h| h.id.clone());
        if let Some(id) = best {
            hits.retain(|h| h.id == id);
        } else if exact.len() == 1 {
            hits.retain(|h| words_of(&h.title) == wanted);
        }
    }
    let labels: Vec<String> = hits.iter().map(Hit::label).collect();
    let ids: Vec<String> = hits.iter().map(|h| h.id.clone()).collect();
    let hit = hits.swap_remove(choose(ctx, &labels, "Play", &ids)?);
    play_found(ctx, hit.id, hit.title, hit.poster, &a)
}

pub fn next(ctx: &mut Ctx, dry_run: bool) -> Res {
    np::migrate_anime(anime::SUCCESSOR);
    include_jellyfin(ctx);
    let Some(c) = in_progress(ctx, 1).into_iter().next() else { return die("nothing to continue") };
    if dry_run {
        println!("{}: {}", c.name, c.next);
        return Ok(0);
    }
    let args = PlayArgs { words: vec![], ..PlayArgs::default() };
    match c.what {
        Pending::Local(t) => play_local(ctx, t, args),
        Pending::Stream(state) => resume_stream(ctx, &state, &args),
    }
}

// ---- sources ----

/// A film every source should have, and an anime every anime source should have.
const PROBE_MOVIE: &str = "tt0816692";
const PROBE_ANIME: &str = "frieren";

fn probe(a: &addon::Addon, kind: &str) -> Result<String, String> {
    let reply = if kind == "anime" {
        let found = addon::call(a, "search", json!({"query": PROBE_ANIME}), addon::SEARCH_TIME)?;
        let id = found["results"][0]["id"].as_str().ok_or("the search found nothing")?.to_string();
        addon::call(a, "resolve", json!({"id": id, "episode": "1", "quality": "best"}), addon::RESOLVE_TIME)?
    } else {
        addon::call(a, "resolve", json!({"kind": "movie", "imdb": PROBE_MOVIE, "season": 0, "episode": 0}), addon::DIRECT_TIME)?
    };
    let source = addon::first_live(addon::streams(&reply))
        .map_err(|e| format!("no link passed its playlist check ({e})"))?;
    Ok(source.quality)
}

pub fn sources(ctx: &mut Ctx, no_test: bool, json_out: bool) -> Res {
    let cfg = &ctx.cfg;
    let mut rows: Vec<Value> = vec![];
    let mut failed = false;
    for a in addon::installed() {
        let from = if a.user { "yours" } else { "bundled" };
        if cfg.disabled_addons.contains(&a.name) {
            rows.push(json!({"name": a.name, "from": from, "path": a.path, "addon": true,
                "enabled": false, "state": "disabled"}));
            continue;
        }
        let info = match addon::info(&a) {
            Ok(i) => i,
            Err(e) => {
                failed = true;
                rows.push(json!({"name": a.name, "from": from, "path": a.path, "addon": true, "state": "broken", "detail": e}));
                continue;
            }
        };
        let anime = info.provides.iter().any(|p| p == "anime");
        let enabled = anime || cfg.streaming.hls;
        let missing: Vec<&String> = info.needs.iter().filter(|n| crate::notify::which(n).is_none()).collect();
        let mut row = json!({"name": a.name, "label": info.label, "from": from, "path": a.path, "addon": true,
            "provides": info.provides, "enabled": enabled});
        let (state, detail) = if !missing.is_empty() {
            failed |= enabled;
            ("missing", format!("install {}", missing.iter().map(|m| m.as_str()).collect::<Vec<_>>().join(", ")))
        } else if !enabled {
            ("off", "turn on with: mediator config set streaming.hls true".to_string())
        } else if no_test {
            ("installed", String::new())
        } else {
            if !json_out {
                eprintln!("testing {}…", a.name);
            }
            let began = Instant::now();
            match probe(&a, if anime { "anime" } else { "movie" }) {
                Ok(quality) => ("works", format!("{quality} in {:.1} s", began.elapsed().as_secs_f64())),
                Err(e) => {
                    failed = true;
                    ("failing", e)
                }
            }
        };
        row["state"] = json!(state);
        row["detail"] = json!(detail);
        rows.push(row);
    }
    // torrents come from Stremio addons and need the local streaming server
    let ep = stremio::Endpoints::default();
    let installed = stremio::server_up() || stremio::server_bundle().is_some();
    let (state, detail) = if !cfg.streaming.stremio {
        ("off", "turn on with: mediator config set streaming.stremio true".to_string())
    } else if !installed {
        failed = true;
        ("missing", "the Stremio streaming server: install stremio-service-bin or stremio".to_string())
    } else if no_test {
        ("installed", String::new())
    } else {
        let began = Instant::now();
        match stremio::list_streams(&ep, &format!("{}movie:{PROBE_MOVIE}", stremio::PREFIX), PROBE_MOVIE) {
            Ok(list) if !list.is_empty() => ("works", format!("{} torrents listed in {:.1} s", list.len(), began.elapsed().as_secs_f64())),
            Ok(_) => {
                failed = true;
                ("failing", "the stream addons listed nothing".to_string())
            }
            Err(e) => {
                failed = true;
                ("failing", e.0)
            }
        }
    };
    rows.push(json!({"name": "torrents", "label": "Torrents (Stremio addons)", "provides": ["movie", "series"], "enabled": cfg.streaming.stremio,
        "state": state, "detail": detail, "addons": stremio::addons(&ep)}));
    if json_out {
        println!("{}", json!({"sources": rows, "addon_dirs": [addon::user_dir(), addon::bundled_dir()]}));
    } else {
        for r in &rows {
            let provides = r["provides"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", ")).unwrap_or_default();
            println!("{:<10} {:<10} {:<16} {}", text(r, "name"), text(r, "state"), provides, text(r, "detail"));
        }
        println!("\nAdd-ons: {} (bundled), {} (yours, wins by name)", addon::bundled_dir().display(), addon::user_dir().display());
    }
    Ok(if failed { 1 } else { 0 })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn episodes_are_found_however_they_are_named() {
        let series = vec![json!({"id": "tt1:1:5", "number": "S01E05"}), json!({"id": "tt1:2:5", "number": "S02E05"})];
        for (asked, season, want) in [("5", None, "tt1:1:5"), ("5", Some(2), "tt1:2:5"), ("S02E05", None, "tt1:2:5"), ("2x5", None, "tt1:2:5"), ("tt1:2:5", None, "tt1:2:5")] {
            assert_eq!(find_episode(&series, asked, season).as_deref(), Some(want), "{asked}");
        }
        assert_eq!(find_episode(&series, "9", None), None);
        let anime = vec![json!({"id": "1", "number": "1"}), json!({"id": "12", "number": "12"})];
        assert_eq!(find_episode(&anime, "12", None).as_deref(), Some("12"));
        assert_eq!(find_episode(&anime, "S01E12", None).as_deref(), Some("12"));
    }

    #[test]
    fn titles_compare_without_punctuation() {
        assert_eq!(words_of("Frieren: Beyond Journey’s End"), words_of("frieren beyond journey s end"));
    }
}
