//! Command line interface (port of `mediator/cli.py`). Every listing can be plain text for
//! humans, `--tsv` for menus and pipelines, or `--json` for anything else.
mod library;
mod online;
mod services;
mod typed;

use crate::catalog::{scan, Title, KINDS};
use crate::config::{self, Config};
use crate::jellyfin as jf;
use crate::notify::{notify, warn};
use crate::state::State;
use clap::{Args, Parser, Subcommand};
use serde_json::Value;
use std::cell::{OnceCell, RefCell};
use std::collections::BTreeMap;

/// A failure to report as `mediator: <message>` (exit 1).
#[derive(Debug)]
pub struct CliError(pub String);
impl<T: Into<String>> From<T> for CliError {
    fn from(s: T) -> Self {
        CliError(s.into())
    }
}
pub type Res = Result<i32, CliError>;
pub fn die<T>(msg: impl Into<String>) -> Result<T, CliError> {
    Err(CliError(msg.into()))
}

// ---- arguments ----

const KIND_ARGS: [&str; 4] = ["anime", "shows", "movies", "jellyfin"];

#[derive(Args, Clone, Default)]
pub struct Fmt {
    /// machine-readable output
    #[arg(long, conflicts_with = "tsv")]
    pub json: bool,
    /// tab separated, for menus and pipes
    #[arg(long)]
    pub tsv: bool,
}

#[derive(Args, Clone, Default)]
pub struct Span {
    /// first episode (S01E05, 1x05, 5)
    #[arg(long = "from", value_name = "EP")]
    pub start: Option<String>,
    /// last episode
    #[arg(long = "to", value_name = "EP")]
    pub end: Option<String>,
    /// only this season
    #[arg(long)]
    pub season: Option<i32>,
}

#[derive(Parser)]
#[command(name = "mediator", about = "Watch your library, Jellyfin and online streams in mpv.", infer_long_args = true, after_help = AFTER_HELP)]
pub struct Cli {
    /// include your Jellyfin libraries (ids start with jellyfin/)
    #[arg(short = 'j', long, global = true, hide = true)]
    pub jellyfin: bool,
    /// watch together: play through syncplay (speed forced to 1.0)
    #[arg(short = 's', long, global = true, hide = true)]
    pub syncplay: bool,
    #[command(subcommand)]
    pub cmd: Cmd,
}

const AFTER_HELP: &str = "Examples:
  mediator play frieren              play, or go on where you stopped
  mediator play breaking bad -e S02E03
  mediator search dune

`mediator` alone browses with menus. -s watches together, -j includes Jellyfin.
Also: show, history, jellyfin, anilist, doctor (mediator help <name>)";

#[derive(Args)]
pub struct KindArg {
    #[arg(value_parser = KIND_ARGS)]
    pub kind: Option<String>,
}

#[derive(Subcommand)]
pub enum Cmd {
    /// Play a show or movie, local or online, from where you stopped
    Play {
        /// a title, or an id from `search`
        #[arg(required = true, value_name = "TITLE")] words: Vec<String>,
        /// start at this episode (5, S01E05, 1x05)
        #[arg(short, long, value_name = "EP")] episode: Option<String>,
        #[command(flatten)] span: Span,
        /// only the first selected episode (library)
        #[arg(long)] one: bool,
        /// play exactly this file, as listed by `show --tsv`
        #[arg(long, hide = true)] path: Option<String>,
        /// start the first file at its saved position
        #[arg(long, hide = true)] resume: bool,
        /// start over from the first episode
        #[arg(long)] rewatch: bool,
        /// look for anime only, online
        #[arg(long)] anime: bool,
        /// skip your library and history, search online
        #[arg(long)] online: bool,
        /// dubbed audio (anime)
        #[arg(long)] dub: bool,
        /// quality of an online stream: best, 1080p, 720p, 480p, lowest (else the streaming.quality setting)
        #[arg(short, long, default_value = "", hide_default_value = true)] quality: String,
        /// say what would play without playing it
        #[arg(short = 'n', long)] dry_run: bool,
        /// return at once and play in the background (library)
        #[arg(long)] detach: bool,
    },
    /// Find something in your library or online
    Search {
        #[arg(required = true, value_name = "WORDS")] words: Vec<String>,
        /// anime only
        #[arg(long)] anime: bool,
        #[arg(long)] json: bool,
    },
    /// Go on with the last thing you watched
    Next {
        /// say what would play without playing it
        #[arg(short = 'n', long)] dry_run: bool,
    },
    /// What you are in the middle of, and your library
    List { #[command(flatten)] k: KindArg, #[command(flatten)] f: Fmt },
    /// Mark episodes of a library title watched
    Mark {
        #[arg(required = true, value_name = "TITLE")] words: Vec<String>,
        #[command(flatten)] span: Span,
        /// forget the progress instead
        #[arg(short, long)] unwatched: bool,
    },
    /// Check that the streaming sources work
    Sources {
        /// list them without asking the sites
        #[arg(long)] no_test: bool,
        #[arg(long)] json: bool,
    },
    /// Show or change settings: config, config set KEY VALUE, config edit
    Config {
        #[arg(value_parser = ["show", "set", "edit"], default_value = "show")] action: String,
        /// for `set`: a setting such as streaming.hls
        #[arg(requires = "value")] key: Option<String>,
        value: Option<String>,
        #[arg(long)] json: bool,
    },
    /// seasons and episodes of a title, with watch status
    #[command(hide = true)]
    Show { query: String, #[arg(short, long)] all: bool, #[command(flatten)] f: Fmt },
    /// resume where you left off, or play the next episode
    #[command(hide = true)]
    Continue {
        query: String,
        #[arg(short = 'n', long)] dry_run: bool,
        #[arg(long)] rewatch: bool,
        #[arg(long)] detach: bool,
        #[arg(long)] json: bool,
    },
    /// the episode of a library show to play next, as a series that spans files, Jellyfin and streams
    #[command(hide = true)]
    Series {
        query: String,
        #[arg(long)] path: Option<String>,
        #[arg(long)] json: bool,
    },
    /// stream an episode through ani-cli and sync it to AniList
    #[command(hide = true)]
    Stream {
        query: String,
        #[arg(long)] search: bool,
        #[arg(short, long)] episode: Option<i64>,
        #[arg(long)] season: Option<i64>,
        #[arg(long)] dub: bool,
        #[arg(short, long)] quality: Option<String>,
        #[arg(long)] skip: bool,
        #[arg(short = 'S', long)] select: Option<i64>,
        #[arg(long)] no_sync: bool,
        #[arg(long)] dry_run: bool,
    },
    /// search the native anime provider (JSON for GUI clients)
    #[command(hide = true)]
    StreamSearch { query: String, #[command(flatten)] f: Fmt },
    /// download instead of streaming: add|auto|hls|batch JSON, status, finalize HASH IDX; anime-episode|anime-season JSON, anime-status JSON|SHOW, anime-cancel SHOW
    #[command(hide = true)]
    Download { #[arg(value_parser = ["add", "auto", "hls", "batch", "status", "finalize", "anime-episode", "anime-season", "anime-feed", "anime-status", "anime-cancel"])] action: String, #[arg(num_args = 0..)] args: Vec<String> },
    /// anime catalogs from AniList (JSON): trending | season | next | last | airing | popular | top |
    /// favourites | gems | new | upcoming | movies | donghua | search QUERY | media ID
    #[command(hide = true)]
    AnimeBrowse {
        #[arg(default_value = "trending")] mode: String,
        #[arg(num_args = 0..)] arg: Vec<String>,
        /// a JSON object: genres, tags, format, status, season, year, source, country, minScore, length, sort
        #[arg(long, default_value = "")] filters: String,
        #[arg(long, default_value_t = 1)] page: i64,
    },
    /// list native provider episodes for an exact title id
    #[command(hide = true)]
    StreamEpisodes { provider_id: String, #[command(flatten)] f: Fmt },
    /// cache sizes; --prune trims what is cheap to fetch again
    #[command(hide = true)]
    Cache { #[arg(long)] prune: bool, #[arg(long)] json: bool },
    /// resolve a native provider episode to its stream URL (JSON)
    #[command(hide = true)]
    StreamResolve {
        provider_id: String,
        episode_id: String,
        #[arg(long)] dub: bool,
        #[arg(short, long, default_value = "")] quality: String,
    },
    /// control an exact native player socket
    #[command(hide = true)]
    StreamControl {
        pid: i64,
        #[arg(value_parser = ["stop", "toggle", "pause", "play", "seek_to"])] action: String,
        #[arg(long, allow_negative_numbers = true)] value: Option<f64>,
        #[arg(long)] json: bool,
    },
    /// read cached native provider playback state
    #[command(hide = true)]
    StreamState { #[arg(long)] all: bool, #[arg(long, requires = "all")] shows: bool, #[command(flatten)] f: Fmt },
    /// remove streamed shows from Continue watching
    #[command(hide = true)]
    StreamForget { #[arg(required = true)] show_id: Vec<String>, #[command(flatten)] f: Fmt },
    /// play one exact native provider episode
    #[command(hide = true)]
    StreamPlay {
        provider_id: String,
        episode_id: String,
        #[arg(long, default_value = "")] title: String,
        #[arg(long, default_value = "")] poster: String,
        #[arg(long)] dub: bool,
        #[arg(short, long, default_value = "")] quality: String,
        #[arg(long)] start: Option<f64>,
        #[arg(long)] anilist_id: Option<i64>,
        #[arg(long)] season: Option<i64>,
        #[arg(long)] total: Option<i64>,
        #[arg(long)] single: bool,
        #[arg(long)] no_sync: bool,
        #[arg(long)] dry_run: bool,
        #[arg(long)] json: bool,
        /// play a torrent when the direct stream fails, without asking
        #[arg(long)] allow_torrent: bool,
    },
    /// continue the last native stream or its next episode
    #[command(hide = true)]
    StreamResume { #[arg(long)] no_sync: bool, #[arg(long)] dry_run: bool, #[arg(long)] json: bool, #[arg(long)] single: bool },
    /// retry AniList for watched native episodes
    #[command(hide = true)]
    StreamSync { #[arg(long)] all: bool, #[arg(long)] json: bool },
    /// save native progress from an adopted player (internal)
    #[command(hide = true)]
    StreamCheckpoint {
        show_id: String,
        episode_id: String,
        #[arg(long, required = true, allow_negative_numbers = true)] position: f64,
        #[arg(long, required = true, allow_negative_numbers = true)] duration: f64,
        #[arg(long)] eof: bool,
        #[arg(long)] json: bool,
    },
    /// manage the Stremio streaming server
    #[command(hide = true)]
    Stremio { #[command(subcommand)] cmd: StremioCmd },
    /// write an .m3u8 playlist (stdout or -o FILE)
    #[command(hide = true)]
    Playlist {
        query: String,
        #[command(flatten)] span: Span,
        /// interleave specials / OVAs
        #[arg(long)] specials: bool,
        #[arg(short, long)] output: Option<String>,
    },
    /// mark episodes watched
    #[command(hide = true)]
    Watched { query: String, #[command(flatten)] span: Span },
    /// forget progress for episodes
    #[command(hide = true)]
    Unwatched { query: String, #[command(flatten)] span: Span },
    /// recently watched titles
    #[command(hide = true)]
    History {
        #[arg(short = 'n', default_value_t = 15)] n: i64,
        /// delete ALL saved progress
        #[arg(long)] clear: bool,
        /// with --clear: do not ask
        #[arg(long)] yes: bool,
        /// forget the saved progress of one title (its id, as `history --json` shows it)
        #[arg(long, value_name = "TITLE_ID", conflicts_with = "clear")] forget: Option<String>,
        #[command(flatten)] f: Fmt,
    },
    /// interactive menus (fzf or numbered)
    #[command(hide = true)]
    Browse {
        #[command(flatten)] k: KindArg,
        /// auto | fzf | terminal
        #[arg(long)] picker: Option<String>,
        /// exit after one playback (handy for launchers)
        #[arg(long)] once: bool,
    },
    /// import resume points from the old bash mediator
    #[command(hide = true)]
    ImportLegacy { file: Option<String>, #[arg(short = 'n', long)] dry_run: bool },
    /// show where posters come from, fetch missing ones, or set one
    #[command(hide = true)]
    Posters {
        #[arg(value_parser = ["list", "fetch", "set"], default_value = "list")] action: String,
        query: Option<String>,
        image: Option<String>,
        #[arg(short, long, value_parser = KIND_ARGS)] kind: Option<String>,
        #[arg(long)] refresh: bool,
        #[arg(short, long)] verbose: bool,
        #[arg(long)] json: bool,
    },
    /// cache remote cover images for frontends
    #[command(hide = true)]
    CacheImages { #[arg(required = true)] urls: Vec<String>, #[arg(long)] json: bool },
    /// open the config file
    #[command(hide = true)]
    Edit,
    /// log in to, check, or refresh your Jellyfin server
    #[command(hide = true)]
    Jellyfin {
        #[arg(value_parser = ["status", "login", "refresh"], default_value = "status")] action: String,
        #[arg(long)] url: Option<String>,
        #[arg(long)] user: Option<String>,
        #[arg(long)] json: bool,
    },
    /// sync watch progress with AniList (local anime only)
    #[command(hide = true)]
    Anilist {
        #[arg(value_parser = ["status", "login", "logout", "sync", "watching", "score", "set"], default_value = "status")] action: String,
        /// for `sync`/`score`/`set`: one title
        query: Option<String>,
        /// for `score`: the score; for `set`: the status
        value: Option<String>,
        #[arg(long, default_value_t = 30)] limit: i64,
        #[arg(long)] all: bool,
        #[arg(long)] pending: bool,
        #[arg(long)] fetch: bool,
        #[arg(long)] dry_run: bool,
        #[arg(long)] season: Option<i64>,
        #[arg(long)] client_id: Option<String>,
        #[arg(long)] token_stdin: bool,
        #[arg(long)] json: bool,
        #[arg(short, long)] verbose: bool,
    },
    /// synopsis, rating and genres for a title (fetched once, then cached)
    #[command(hide = true)]
    Meta {
        query: Option<String>,
        #[arg(value_parser = KIND_ARGS)] kind: Option<String>,
        #[arg(long)] cached: bool,
        #[arg(long)] refresh: bool,
        #[arg(short, long)] verbose: bool,
    },
    /// banner, description, cast, trailer, next airing and episode names
    #[command(hide = true)]
    Info {
        query: Option<String>,
        #[arg(value_parser = KIND_ARGS)] kind: Option<String>,
        #[arg(long)] cached: bool,
        #[arg(long)] refresh: bool,
        #[arg(short, long)] verbose: bool,
    },
    /// read tracks and resolution from a title's files (ffprobe, cached)
    #[command(hide = true)]
    Probe { query: String, #[arg(long)] refresh: bool, #[arg(short, long)] verbose: bool },
    /// background companion for shells: now playing, change events, enrichment
    #[command(hide = true)]
    Daemon { #[arg(value_parser = ["start", "run", "status"], default_value = "start")] action: String },
    /// report files that were guessed, duplicated or are missing
    #[command(hide = true)]
    Doctor { #[command(flatten)] k: KindArg, #[arg(short, long)] verbose: bool },
    /// show how a filename or folder name is understood
    #[command(hide = true)]
    Parse { #[arg(required = true)] names: Vec<String>, #[arg(long)] movie: bool, #[arg(long)] json: bool },
}

#[derive(Subcommand)]
pub enum StremioCmd {
    /// stop the Stremio streaming server
    Stop {
        #[arg(long)] json: bool,
        #[arg(long, default_value_t = 0.0, hide = true)] delay: f64,
        #[arg(long, hide = true)] if_idle: bool,
    },
    /// show whether the Stremio server is running
    Status { #[arg(long)] json: bool },
    /// search movies and series (JSON for GUI clients)
    Search { #[arg(required = true)] query: Vec<String> },
    /// the top titles of a kind: movie or series (JSON)
    Top { kind: String },
    /// one page of a catalog: KIND SORT [FILTER] [SKIP] (JSON)
    Browse { kind: String, sort: String, #[arg(default_value = "")] filter: String, #[arg(default_value_t = 0)] skip: i64 },
    /// A Korean or Arabic catalog, with optional title search
    Regional { region: String, kind: String, #[arg(default_value = "")] query: String, #[arg(default_value_t = 0)] skip: i64, #[arg(default_value = "")] filter: String },
    /// one title with its episodes (JSON)
    Meta { kind: String, id: String },
    /// the streams addons offer for a title or episode (JSON)
    Streams { kind: String, id: String, #[arg(default_value = "")] title_id: String },
    /// remember (or with "clear": true, forget) the stream picked for an episode: JSON argument
    Choose { json: String },
}

// ---- catalog access ----

pub fn load_jellyfin(cfg: &Config, kinds: &[String], state: Option<&State>, any_age: bool) -> (Vec<Title>, Vec<String>) {
    if !cfg.jellyfin.configured() {
        return (vec![], vec!["Jellyfin is not configured (run `mediator jellyfin login`)".into()]);
    }
    let client = jf::Jellyfin::new(&cfg.jellyfin);
    let (mut titles, mut problems) = (vec![], vec![]);
    for kind in kinds {
        if !client.kinds().contains(&kind.as_str()) {
            continue;
        }
        match client.library(kind, false, any_age) {
            Err(e) => {
                problems.push(format!("{kind}: {e}"));
                continue;
            }
            Ok(lib) => {
                if lib.stale {
                    problems.push(format!("{kind}: server unreachable, showing the last known listing"));
                }
                if let Some(s) = state {
                    jf::merge_into_state(s, &lib);
                }
                titles.extend(lib.titles);
            }
        }
    }
    (titles, problems)
}

/// Local libraries always; the Jellyfin ones only when asked (they cost a network round trip).
pub fn load_catalog(cfg: &Config, kinds: Option<&[String]>, jellyfin: bool, state: Option<&State>, any_age: bool) -> (Vec<Title>, BTreeMap<String, Vec<String>>) {
    let mut titles = vec![];
    let mut skipped: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let local: Vec<String> = kinds.map(|k| k.iter().filter(|x| KINDS.contains(&x.as_str())).cloned().collect()).unwrap_or_else(|| KINDS.iter().map(|s| s.to_string()).collect());
    for kind in &local {
        let Some(root) = cfg.libraries.get(kind).filter(|r| !r.is_empty()) else { continue };
        let (t, s) = scan(kind, root);
        titles.extend(t);
        skipped.insert(kind.clone(), s);
    }
    let wants_remote = kinds.map(|k| k.iter().any(|x| x == "jellyfin")).unwrap_or(false);
    if jellyfin || wants_remote {
        let which: Vec<String> = if kinds.is_some() && !local.is_empty() { local.clone() } else { KINDS.iter().map(|s| s.to_string()).collect() };
        let (t, problems) = load_jellyfin(cfg, &which, state, any_age);
        titles.extend(t);
        if !problems.is_empty() {
            skipped.insert("jellyfin".into(), problems);
        }
    }
    (titles, skipped)
}

/// Config + catalog + state, loaded lazily so cheap commands stay cheap.
pub struct Ctx {
    pub cfg: Config,
    pub kinds: Option<Vec<String>>,
    pub jellyfin: bool,
    pub jellyfin_any_age: bool,
    titles: OnceCell<Vec<Title>>,
    skipped: RefCell<BTreeMap<String, Vec<String>>>,
    state: OnceCell<State>,
}

impl Ctx {
    pub fn new() -> Ctx {
        Ctx { cfg: config::load(), kinds: None, jellyfin: false, jellyfin_any_age: false, titles: OnceCell::new(), skipped: RefCell::new(BTreeMap::new()), state: OnceCell::new() }
    }

    pub fn state(&self) -> &State {
        self.state.get_or_init(|| State::open(&crate::state::default_path()).unwrap_or_else(|e| {
            eprintln!("mediator: cannot open the progress database: {e}");
            std::process::exit(1)
        }))
    }

    pub fn titles(&self) -> &[Title] {
        self.titles.get_or_init(|| {
            let remote = self.jellyfin || self.kinds.as_ref().map(|k| k.iter().any(|x| x == "jellyfin")).unwrap_or(false);
            let (t, skipped) = load_catalog(&self.cfg, self.kinds.as_deref(), self.jellyfin, if remote { Some(self.state()) } else { None }, self.jellyfin_any_age);
            for msg in skipped.get("jellyfin").into_iter().flatten() {
                warn(&format!("mediator: {msg}"));
            }
            *self.skipped.borrow_mut() = skipped;
            t
        })
    }

    pub fn skipped(&self) -> BTreeMap<String, Vec<String>> {
        self.titles();
        self.skipped.borrow().clone()
    }

    /// A SQLite connection must not cross fork().
    pub fn close_state(&mut self) {
        self.state.take();
    }
}

pub fn kinds_of(kind: &Option<String>) -> Option<Vec<String>> {
    kind.as_ref().map(|k| vec![k.clone()])
}

/// Python's `json.dumps(indent=2, ensure_ascii=False)`.
pub fn pretty(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap_or_default()
}

// ---- entry point ----

/// No arguments, or an old-style `--anime`, means `browse`.
pub fn normalize_argv(mut argv: Vec<String>) -> Vec<String> {
    let mut lead = vec![];
    while argv.first().map(|a| ["-s", "--syncplay", "-j", "--jellyfin"].contains(&a.as_str())).unwrap_or(false) {
        lead.push(argv.remove(0));
    }
    if argv.is_empty() {
        lead.push("browse".into());
        return lead;
    }
    // `mediator api …` is the spelling for programs; the names work without it too
    if argv[0] == "api" && argv.len() > 1 {
        argv.remove(0);
    }
    // the old script's way of opening the settings
    if argv.len() == 1 && ["--edit", "-e"].contains(&argv[0].as_str()) {
        argv[0] = "edit".into();
    }
    if let Some(kind) = match argv[0].as_str() { "--anime" => Some("anime"), "--shows" => Some("shows"), "--movies" => Some("movies"), _ => None } {
        argv.remove(0);
        lead.push("browse".into());
        lead.push(kind.into());
    }
    lead.extend(argv);
    lead
}

fn edit_config() -> i32 {
    let path = config::config_path();
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    std::process::Command::new("xdg-open").arg(&path).status().map(|s| s.code().unwrap_or(1)).unwrap_or(1)
}

pub fn main(argv: Vec<String>) -> i32 {
    let argv = normalize_argv(argv);
    let cli = match Cli::try_parse_from(std::iter::once("mediator".to_string()).chain(argv)) {
        Ok(c) => c,
        Err(e) => {
            let code = e.exit_code();
            let _ = e.print();
            return code;
        }
    };
    let mut ctx = Ctx::new();
    let query_is_remote = match &cli.cmd {
        Cmd::Show { query, .. } | Cmd::Continue { query, .. } | Cmd::Playlist { query, .. } | Cmd::Watched { query, .. } | Cmd::Unwatched { query, .. }
        | Cmd::Probe { query, .. } | Cmd::Stream { query, .. } | Cmd::Series { query, .. } => query.starts_with("jellyfin/"),
        Cmd::Play { words, .. } | Cmd::Mark { words, .. } => words.first().is_some_and(|w| w.starts_with("jellyfin/")),
        Cmd::Meta { query: Some(q), .. } | Cmd::Info { query: Some(q), .. } | Cmd::Posters { query: Some(q), .. } | Cmd::Anilist { query: Some(q), .. } => q.starts_with("jellyfin/"),
        _ => false,
    };
    ctx.jellyfin = cli.jellyfin || ctx.cfg.jellyfin.include || query_is_remote;
    if cli.syncplay {
        ctx.cfg.player = "syncplay".into();
    }
    if ctx.cfg.player == "syncplay" && crate::notify::which(&crate::player::syncplay_command()[0]).is_none() {
        eprintln!("mediator: syncplay is not installed");
        notify("syncplay is not installed", false);
        return 1;
    }
    let result = dispatch(cli.cmd, &mut ctx);
    match result {
        Ok(code) => code,
        Err(CliError(msg)) => {
            eprintln!("mediator: {msg}");
            notify(&msg, false);
            1
        }
    }
}

fn dispatch(cmd: Cmd, ctx: &mut Ctx) -> Res {
    match cmd {
        Cmd::Edit => Ok(edit_config()),
        Cmd::Config { action, .. } if action == "edit" => Ok(edit_config()),
        Cmd::Play { words, episode, span, one, path, resume, rewatch, anime, online, dub, quality, dry_run, detach } =>
            typed::play(ctx, typed::PlayArgs { words, episode, span, one, path, resume, rewatch, anime, online, dub, quality, dry_run, detach }),
        Cmd::Search { words, anime, json } => typed::search(ctx, &words, anime, json),
        Cmd::Next { dry_run } => typed::next(ctx, dry_run),
        Cmd::Sources { no_test, json } => typed::sources(ctx, no_test, json),
        c @ (Cmd::List { .. } | Cmd::Mark { .. } | Cmd::Show { .. } | Cmd::Continue { .. } | Cmd::Playlist { .. } | Cmd::Watched { .. } | Cmd::Unwatched { .. }
            | Cmd::History { .. } | Cmd::Series { .. } | Cmd::Browse { .. } | Cmd::ImportLegacy { .. } | Cmd::Cache { .. } | Cmd::Doctor { .. } | Cmd::Parse { .. }) => library::run(c, ctx),
        c @ (Cmd::Stream { .. } | Cmd::StreamSearch { .. } | Cmd::StreamEpisodes { .. } | Cmd::StreamResolve { .. } | Cmd::StreamControl { .. } | Cmd::StreamState { .. }
            | Cmd::StreamForget { .. } | Cmd::StreamPlay { .. } | Cmd::StreamResume { .. } | Cmd::StreamSync { .. } | Cmd::StreamCheckpoint { .. } | Cmd::Stremio { .. } | Cmd::AnimeBrowse { .. } | Cmd::Download { .. }) => online::run(c, ctx),
        c => services::run(c, ctx),
    }
}

/// Python's `format(x, "g")`: six significant digits, no trailing zeros.
pub fn fmt_g(x: f64) -> String {
    if x == 0.0 {
        return "0".into();
    }
    if !x.is_finite() {
        return if x.is_nan() { "nan".into() } else if x > 0.0 { "inf".into() } else { "-inf".into() };
    }
    let exp = x.abs().log10().floor() as i32;
    let s = format!("{:.5e}", x); // d.dddddeN, already rounded to 6 significant digits
    let (mant, e) = s.split_once('e').unwrap();
    let e: i32 = e.parse().unwrap_or(exp);
    if e < -4 || e >= 6 {
        let m = mant.trim_end_matches('0').trim_end_matches('.');
        return format!("{m}e{}{:02}", if e < 0 { '-' } else { '+' }, e.abs());
    }
    let decimals = (5 - e).max(0) as usize;
    let t = format!("{:.*}", decimals, x);
    if t.contains('.') { t.trim_end_matches('0').trim_end_matches('.').to_string() } else { t }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn g_formatting_matches_python() {
        for (x, want) in [(0.0, "0"), (5.0, "5"), (1234.5, "1234.5"), (0.1, "0.1"), (1420.045, "1420.05"), (1e6, "1e+06"), (123456.0, "123456"), (1234567.0, "1.23457e+06"), (0.0001, "0.0001"), (0.00001, "1e-05"), (-2.5, "-2.5"), (3600.0, "3600")] {
            assert_eq!(fmt_g(x), want, "{x}");
        }
    }

    fn parses(line: &str) -> Result<Cli, String> {
        let argv = normalize_argv(line.split_whitespace().map(String::from).collect());
        Cli::try_parse_from(std::iter::once("mediator".to_string()).chain(argv)).map_err(|e| e.to_string())
    }

    /// Every command line the shell, its helpers and an older shell on another device run.
    /// Renaming or removing one of these breaks the app, so each is spelled out.
    #[test]
    fn the_shells_command_lines_still_parse() {
        for line in [
            "anilist status --json", "anilist login --token-stdin --json", "anilist logout --json",
            "anilist sync --all --fetch --json", "anilist sync --pending --fetch --json", "anilist sync anime/x --fetch --json",
            "anilist score anime/x 8.5 --season 1 --json", "anilist watching --json --limit 30",
            "posters set anime/x /tmp/p.jpg --json", "show anime/x --all --json", "probe anime/x",
            "stream-state --json", "stream-state --all --json", "stream-state --all --shows --json",
            "cache-images --json https://a/1.jpg https://a/2.jpg",
            "stream-play ani-cli:Show 3 --title Show --json",
            "-s stream-play stremio:series:tt1 tt1:1:2 --title Show --json --poster https://a/p.jpg --dub --allow-torrent --quality 1080p --anilist-id 1 --season 2 --total 12 --single --start 30",
            "stream-search frieren --json", "stream-episodes ani-cli:Show --json", "stream-resolve ani-cli:Show 3", "stream-resolve ani-cli:Show 3 -q 720p --dub",
            "stream-control 12 stop --json", "stream-control 12 seek_to --value 33.5 --json", "stream-control 12 toggle --json",
            "stream-forget --json ani-cli:Show stremio:movie:tt1", "stream-checkpoint ani-cli:Show 3 --position 10 --duration 20 --eof --json",
            "continue anime/x --rewatch", "-s continue anime/x --rewatch",
            "play anime/x --path /m/e1.mkv --resume", "-s play jellyfin/shows/x --path https://j/stream --resume",
            "watched anime/x --from S01E01 --to S01E01", "unwatched anime/x", "watched movies/x",
            "daemon start", "list --json", "history -n 14 --json", "meta anime/x", "config show --json", "config set --json", "jellyfin status --json",
            "download status", "download auto {}", "download batch {}", "download hls {}", "download add {}",
            "download anime-status {}", "download anime-episode {}", "download anime-season {}", "download anime-cancel ani-cli:Show",
            "anime-browse trending", "anime-browse popular", "anime-browse search frieren", "anime-browse media 154587",
            "stremio search dune", "stremio browse movie popular Drama 0", "stremio meta movie tt1", "stremio streams series tt1:1:1",
            "stremio choose {}", "stremio status --json", "stremio stop --json", "stremio top movie",
            "jellyfin refresh", "browse anime --once", "--anime", "--edit",
        ] {
            let plain = parses(line).map(|_| ());
            assert_eq!(plain, Ok(()), "{line}");
            let (flags, rest) = match line.strip_prefix("-s ") { Some(rest) => ("-s ", rest), None => ("", line) };
            if !rest.starts_with("--") {
                assert_eq!(parses(&format!("{flags}api {rest}")).map(|_| ()), Ok(()), "api {line}");
            }
        }
    }

    #[test]
    fn typed_command_lines_parse() {
        for line in [
            "play breaking bad", "play breaking bad -e S02E03 -q 720p -n", "play frieren --anime --dub", "play x --from 2 --to 4", "play x --season 2",
            "play x --one --detach", "search dune part two", "search frieren --anime --json", "next", "next -n", "list", "list anime",
            "mark breaking bad", "mark breaking bad --season 2 -u", "sources", "sources --no-test --json",
            "config", "config show", "config set streaming.hls true", "config edit", "help", "help play", "-j list", "doctor -v",
        ] {
            if line.starts_with("help") {
                continue; // clap reports help as an early exit
            }
            assert_eq!(parses(line).map(|_| ()), Ok(()), "{line}");
        }
        assert!(parses("config set streaming.hls").is_err(), "a key needs a value");
        assert!(parses("play").is_err());
        let Ok(Cli { cmd: Cmd::Play { words, episode, .. }, .. }) = parses("play breaking bad -e 3") else { panic!("not play") };
        assert_eq!((words, episode.as_deref()), (vec!["breaking".to_string(), "bad".to_string()], Some("3")));
        assert!(parses("help play").is_err_and(|e| e.contains("--episode")));
        let help = parses("--help").map(|_| ()).unwrap_err();
        assert!(help.contains("sources") && !help.contains("stream-play"), "{help}");
    }

    #[test]
    fn legacy_flags_become_browse() {
        let a = |v: &[&str]| normalize_argv(v.iter().map(|s| s.to_string()).collect());
        assert_eq!(a(&[]), ["browse"]);
        assert_eq!(a(&["--anime", "--once"]), ["browse", "anime", "--once"]);
        assert_eq!(a(&["-j", "list"]), ["-j", "list"]);
        assert_eq!(a(&["-s"]), ["-s", "browse"]);
    }
}

impl From<crate::selection::SelectionError> for CliError {
    fn from(e: crate::selection::SelectionError) -> Self {
        CliError(e.0)
    }
}

/// Run `f` over `items` on up to `workers` threads; results come back in input order.
pub fn par_map<T: Sync, R: Send>(items: &[T], workers: usize, f: impl Fn(&T) -> R + Sync) -> Vec<R> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let next = AtomicUsize::new(0);
    let out: std::sync::Mutex<Vec<Option<R>>> = std::sync::Mutex::new((0..items.len()).map(|_| None).collect());
    std::thread::scope(|s| {
        for _ in 0..workers.max(1).min(items.len().max(1)) {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::SeqCst);
                if i >= items.len() {
                    break;
                }
                let r = f(&items[i]);
                out.lock().unwrap()[i] = Some(r);
            });
        }
    });
    out.into_inner().unwrap().into_iter().map(|r| r.unwrap()).collect()
}
