//! What DigUp is doing, in the words the tray, the window and the panel use: the index helper's events and the model's
//! download turned into one line, a progress and a caveat for results (the Mac app's AppModel and EngineStatus).

use serde_json::{json, Value};

#[derive(Clone, Debug, Default, PartialEq)]
pub enum Activity {
    /// The index helper hasn't reported yet.
    #[default]
    Starting,
    /// The helper is walking the chosen folders (the `scanning` events, every 250 ms); a sync ends it.
    Scanning,
    Idle,
    /// A pass over new or changed files: `done` of `total`.
    Indexing { done: u64, total: u64 },
    /// The rest of long PDFs and documents: `done` of the `total` pages and chunks this pass reads, `files` unfinished.
    Finishing { done: u64, total: u64, files: u64 },
    /// The rest of long files waiting for the computer to be idle: `files` unfinished, `left` pages and chunks to read.
    RestIdle { files: u64, left: u64 },
    Failed(String),
}

#[derive(Clone, Debug)]
pub struct Status {
    pub activity: Activity,
    /// Files in the index, in any state.
    pub files: u64,
    /// Done or partly read: what search finds by what's in it.
    pub searchable: u64,
    /// Waiting to be read.
    pub pending: u64,
    /// Long files with pages or chunks still to read.
    pub unfinished: u64,
    /// Chosen folders that aren't there now (an unplugged drive), and ones DigUp can't read: skipped, files kept.
    pub missing: Vec<String>,
    /// What the last sync left out under each chosen folder, by reason (the helper's `left_out`), for Settings.
    pub left_out: Value,
    /// Chosen folders that are there but empty while rows are under them: their files moved out, and Settings asks
    /// “moved?” or “files deleted” instead of silently dropping the rows.
    pub empty_roots: Vec<String>,
    pub unreadable: Vec<String>,
    /// The speed check before the first index is running.
    pub measuring: bool,
    /// Video duplicate-fingerprint backfill in the background (Index Now / automatic), for the bottom status line.
    pub video_fingerprints_total: u64,
    pub video_fingerprints_done: u64,
    pub video_fingerprints_working: bool,
    /// Indexing is paused (Pause Indexing): nothing is read until it's resumed; search goes on.
    pub paused: bool,
    /// Outside the set hours (Settings → Folders): when they begin ("01:00").
    pub held_until: Option<String>,
    /// When the folders were last walked (the last sync's start, seconds since 1970): how old the index is.
    pub last_sync: Option<f64>,
    /// The system watches the chosen folders for changes. When it can't (a network or exFAT disk), changes are looked
    /// for every five minutes and the pages say so.
    pub watching: bool,
}

impl Default for Status {
    fn default() -> Status {
        Status {
            activity: Activity::default(), files: 0, searchable: 0, pending: 0, unfinished: 0, missing: Vec::new(),
            left_out: Value::Null, empty_roots: Vec::new(), unreadable: Vec::new(), measuring: false, paused: false,
            held_until: None, last_sync: None, watching: true, video_fingerprints_total: 0,
            video_fingerprints_done: 0, video_fingerprints_working: false,
        }
    }
}

impl Status {
    /// An index-service event (`Sources/digup/IndexService.swift`); events about the code index don't count here.
    pub fn apply(&mut self, event: &Value) {
        if event["code"] == true {
            return;
        }
        let count = |key: &str| event[key].as_u64().unwrap_or(0);
        if event["files"].is_u64() {
            self.files = count("files");
            self.searchable = count("searchable");
            self.pending = count("pending");
            self.unfinished = count("unfinished");
        }
        match event["event"].as_str().unwrap_or_default() {
            "scanning" if !matches!(self.activity, Activity::Failed(_)) => self.activity = Activity::Scanning,
            // The reasons are recorded on every sync: the one that queues new files is the usual first pass, and it
            // is exactly when Settings first has something to explain (a rule's left-out kinds).
            "sync" => {
                if let Some(started) = event["started"].as_f64() {
                    self.last_sync = Some(started);
                }
                if let Some(roots) = event["empty_roots"].as_array() {
                    self.empty_roots = roots.iter().filter_map(Value::as_str).map(String::from).collect();
                }
                if event["left_out"].is_object() {
                    self.left_out = event["left_out"].clone();
                }
                if count("new") > 0 {
                    self.activity = Activity::Indexing { done: 0, total: count("new") };
                } else if matches!(self.activity, Activity::Scanning | Activity::Failed(_)) {
                    // A sync after a failure, or after a scan: the helper works again, or has found nothing new.
                    self.activity = Activity::Idle;
                }
            }
            "file" => {
                self.activity = Activity::Indexing { done: count("done"), total: count("total") };
                // The counts come with a sync; each file read since leaves "waiting".
                self.pending = self.pending.saturating_sub(1);
                if matches!(event["state"].as_str(), Some("done" | "partial")) {
                    self.searchable += 1;
                }
            }
            "rest" if event["waiting"] == true => {
                self.activity = Activity::RestIdle { files: count("files"), left: count("left") }
            }
            "rest" => {
                self.activity = Activity::Finishing { done: count("done"), total: count("total"), files: count("files") }
            }
            "idle" | "waiting" => self.activity = Activity::Idle,
            "missing" => {
                let paths = |key: &str| -> Vec<String> {
                    event[key].as_array().into_iter().flatten().filter_map(Value::as_str).map(String::from).collect()
                };
                self.missing = paths("folders");
                self.unreadable = paths("unreadable");
            }
            "error" if event["fatal"] == true => self.activity = Activity::Failed("Indexing stopped".into()),
            // The helper is gone: whatever it was doing is over.
            "exit" | "ended" => {
                if matches!(self.activity, Activity::Starting | Activity::Scanning | Activity::Indexing { .. }
                    | Activity::Finishing { .. } | Activity::RestIdle { .. }) {
                    self.activity = Activity::Idle;
                }
            }
            _ => {}
        }
    }

    /// One line for the tray and the window: "Indexing 42% · 120 of 306", "306 files indexed".
    pub fn line(&self, has_folders: bool, model: &Value) -> String {
        let line = self.plain_line(has_folders, model);
        if has_folders && !self.watching {
            format!("{line} · changes aren't watched")
        } else {
            line
        }
    }

    fn plain_line(&self, has_folders: bool, model: &Value) -> String {
        if !has_folders {
            return "No folders chosen yet".into();
        }
        if let Activity::Failed(problem) = &self.activity {
            return format!("⚠︎ {problem}");
        }
        // Nothing is read before the model is in (file names are searchable once indexing starts).
        if let Some(line) = download_line(model) {
            return line;
        }
        if self.measuring {
            return "Checking this computer's speed…".into();
        }
        if self.video_fingerprints_working && self.video_fingerprints_total > 0
            && !matches!(self.activity, Activity::Indexing { .. } | Activity::Finishing { .. } | Activity::Scanning) {
            return format!("Reading video fingerprints · {} of {}",
                           number(self.video_fingerprints_done), number(self.video_fingerprints_total));
        }
        match self.activity {
            // Held or paused, no index helper runs to say it has started: what's indexed stands.
            Activity::Starting if !self.paused && self.held_until.is_none() => "Starting…".into(),
            Activity::Scanning => "Checking folders…".into(),
            Activity::Indexing { done, total } => format!("Indexing {}% · {} of {}", percent(done, total), number(done), number(total)),
            Activity::Finishing { done, total, files } => {
                let which = if files > 0 { format!("{} long {}", number(files), plural(files, "file", "files")) } else { "long files".into() };
                format!("Reading the rest of {which} · {}%", percent(done, total))
            }
            // Nothing runs while the person is at the computer: say so, and what is left (the pages come with the last
            // event before the wait).
            Activity::RestIdle { files, left } => format!(
                "{} long {} read when the computer is idle ({} {} left)",
                number(files),
                plural(files, "file", "files"),
                number(left),
                plural(left, "page/chunk", "pages/chunks")
            ),
            _ if self.pending > 0 => {
                let waiting = format!("{} {} waiting", number(self.pending), plural(self.pending, "file", "files"));
                match &self.held_until {
                    _ if self.paused => format!("Paused · {waiting}"),
                    Some(start) => format!("{waiting} · indexing from {start}"),
                    None => format!("{waiting} to be indexed"),
                }
            }
            _ => {
                let indexed = format!("{} {} indexed", number(self.searchable), plural(self.searchable, "file", "files"));
                match &self.held_until {
                    _ if self.paused => format!("{indexed} · paused"),
                    Some(start) => format!("{indexed} · indexing from {start}"),
                    None => indexed,
                }
            }
        }
    }

    /// A few words beside the panel's field while results may be incomplete: "Indexing 42%", "Downloading model · 42%".
    pub fn badge(&self, model: &Value) -> Option<String> {
        if model["state"] == "downloading" {
            return Some(format!("Downloading model · {}%", (fraction(model) * 100.0) as u64));
        }
        if self.paused && self.pending > 0 {
            return Some("Indexing paused".into());
        }
        match self.activity {
            Activity::Indexing { done, total } if total > 0 => Some(format!("Indexing {}%", percent(done, total))),
            _ => None,
        }
    }

    /// Something is under way or can't start.
    pub fn busy(&self, model: &Value) -> bool {
        model["state"] != "ready" || self.measuring || self.paused || self.held_until.is_some()
            || matches!(self.activity, Activity::Indexing { .. } | Activity::Finishing { .. })
    }

    /// 0…1 while something is under way (the download, then an indexing pass or the rest of long files).
    pub fn progress(&self, model: &Value) -> Option<f64> {
        if model["state"] == "downloading" {
            return Some(fraction(model));
        }
        match self.activity {
            Activity::Indexing { done, total } | Activity::Finishing { done, total, .. } if total > 0 => {
                Some(done as f64 / total as f64)
            }
            _ => None,
        }
    }

    /// Why results may be incomplete right now: the model isn't in yet, or files aren't read yet.
    pub fn caveat(&self, model: &Value) -> Option<String> {
        match model["state"].as_str() {
            Some("downloading") => {
                return Some(format!("Matching words only until the model has downloaded ({}%)", (fraction(model) * 100.0) as u64))
            }
            Some("waiting" | "failed" | "missing" | "unavailable") =>
                return Some("Matching words only: the model isn't available".into()),
            _ => {}
        }
        if let Activity::Indexing { done, total } = self.activity {
            if total > 0 {
                return Some(format!("Still indexing ({}%): some files aren't in yet", percent(done, total)));
            }
        }
        (self.pending > 0).then(|| {
            format!("{} {} indexed yet", number(self.pending), plural(self.pending, "file isn't", "files aren't"))
        })
    }

    /// What the pages show: the line, the progress, the caveat, and the counts.
    pub fn snapshot(&self, has_folders: bool, model: &Value) -> Value {
        let indexing = match self.activity {
            Activity::Indexing { done, total } => json!({"done": done, "total": total}),
            _ => Value::Null,
        };
        json!({
            "line": self.line(has_folders, model),
            "progress": self.progress(model),
            "caveat": self.caveat(model),
            "indexing": indexing,
            "files": self.files,
            "searchable": self.searchable,
            "pending": self.pending,
            "unfinished": self.unfinished,
            "measuring": self.measuring,
            "paused": self.paused,
            "heldUntil": self.held_until,
            "leftOut": self.left_out,
            "emptyRoots": self.empty_roots,
            "asOf": self.last_sync,
            "watching": self.watching,
            "badge": self.badge(model),
            "busy": self.busy(model),
            // Index Now is useful exactly when `busy` says no: paused, outside the hours, or already indexing.
            "canIndexNow": has_folders && model["state"] == "ready" && !self.measuring,
            "activity": match self.activity {
                Activity::Starting => "starting",
                Activity::Scanning => "syncing",
                Activity::Idle => "idle",
                Activity::Indexing { .. } => "indexing",
                Activity::Finishing { .. } => "finishing",
                Activity::RestIdle { .. } => "rest-idle",
                Activity::Failed(_) => "failed",
            },
            "model": model,
        })
    }
}

/// While the model isn't there, how its download goes.
fn download_line(model: &Value) -> Option<String> {
    match model["state"].as_str()? {
        "downloading" => Some(format!("Downloading the model · {}%", (fraction(model) * 100.0) as u64)),
        "checking" => Some("Checking the model download…".into()),
        "waiting" => Some("Model download: waiting for the network".into()),
        "missing" => Some("Model files aren't ready — open Settings → Storage".into()),
        "unavailable" => Some("Model folder unavailable — open Settings → Storage".into()),
        "failed" => Some("⚠︎ The model download stopped".into()),
        _ => None,
    }
}

fn fraction(model: &Value) -> f64 {
    let (bytes, total) = (model["bytes"].as_f64().unwrap_or(0.0), model["total"].as_f64().unwrap_or(0.0));
    if total > 0.0 { (bytes / total).clamp(0.0, 1.0) } else { 0.0 }
}

/// Rounded down, so 100% means done.
fn percent(done: u64, total: u64) -> u64 {
    if total == 0 { 0 } else { done * 100 / total }
}

fn plural(count: u64, one: &'static str, many: &'static str) -> &'static str {
    if count == 1 { one } else { many }
}

/// "1,204"
pub fn number(value: u64) -> String {
    let digits = value.to_string();
    let mut out = String::new();
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index).is_multiple_of(3) {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        assert_eq!(status.line(false, &ready), "No folders chosen yet");
        assert_eq!(status.line(true, &ready), "Starting…");
        assert_eq!(status.line(true, &json!({"state": "missing"})), "Model files aren't ready — open Settings → Storage");
        assert_eq!(status.line(true, &json!({"state": "unavailable"})), "Model folder unavailable — open Settings → Storage");
        assert_eq!(status.caveat(&json!({"state": "missing"})).as_deref(),
                   Some("Matching words only: the model isn't available"));
        let fingerprints = Status { video_fingerprints_total: 3, video_fingerprints_done: 1,
                                   video_fingerprints_working: true, ..Status::default() };
        assert_eq!(fingerprints.line(true, &ready), "Reading video fingerprints · 1 of 3");
        assert_eq!(status.line(true, &json!({"state": "downloading", "bytes": 432.0, "total": 865.0})),
                   "Downloading the model · 49%");
        status.apply(&json!({"event": "sync", "new": 306, "files": 306, "searchable": 0, "pending": 306}));
        assert_eq!(status.line(true, &ready), "Indexing 0% · 0 of 306");
        status.apply(&json!({"event": "file", "done": 129, "total": 306}));
        assert_eq!(status.line(true, &ready), "Indexing 42% · 129 of 306");
        assert_eq!(status.progress(&ready), Some(129.0 / 306.0));
        assert_eq!(status.caveat(&ready).as_deref(), Some("Still indexing (42%): some files aren't in yet"));
        status.apply(&json!({"event": "file", "done": 1, "total": 1, "code": true}));
        assert_eq!(status.line(true, &ready), "Indexing 42% · 129 of 306");
        status.apply(&json!({"event": "rest", "done": 40, "total": 100, "files": 3}));
        assert_eq!(status.line(true, &ready), "Reading the rest of 3 long files · 40%");
        status.apply(&json!({"event": "rest", "waiting": true, "files": 3, "left": 77}));
        assert_eq!(status.line(true, &ready), "3 long files read when the computer is idle (77 pages/chunks left)");
        assert_eq!(status.progress(&ready), None);
        status.apply(&json!({"event": "idle", "files": 1306, "searchable": 1306, "pending": 0, "unfinished": 0}));
        assert_eq!(status.line(true, &ready), "1,306 files indexed");
        assert_eq!(status.progress(&ready), None);
        assert_eq!(status.caveat(&ready), None);
        status.apply(&json!({"event": "error", "message": "worker died", "fatal": true}));
        assert_eq!(status.line(true, &ready), "⚠︎ Indexing stopped");

        let mut held = Status { held_until: Some("01:00".into()), ..Status::default() };
        held.apply(&json!({"event": "counts", "files": 70, "searchable": 66, "pending": 4, "unfinished": 0}));
        assert_eq!(held.line(true, &ready), "4 files waiting · indexing from 01:00");
        assert!(held.busy(&ready));
        held.held_until = None;
        held.paused = true;
        assert_eq!(held.line(true, &ready), "Paused · 4 files waiting");
    }

    /// Without a watch the line says so, and every sync records when it started (the pages say how old the index is).
    #[test]
    fn a_sync_records_when_it_started_and_an_unwatched_folder_says_so() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        assert!(status.watching);
        status.apply(&json!({"event": "sync", "started": 1793822016.5, "files": 2, "searchable": 2, "pending": 0}));
        assert_eq!(status.last_sync, Some(1793822016.5));
        assert_eq!(status.snapshot(true, &ready)["asOf"].as_f64(), Some(1793822016.5));
        status.watching = false;
        assert!(status.line(true, &ready).ends_with("· changes aren't watched"));
        assert_eq!(status.line(false, &ready), "No folders chosen yet");
    }

    /// The first pass queues new files and carries the reasons in the same event: both must land.
    #[test]
    fn a_sync_that_queues_files_still_records_what_it_left_out() {
        let mut status = Status::default();
        status.apply(&json!({"event": "sync", "new": 2,
                             "left_out": {"C:/Photos": {"of a kind this folder doesn't index": 3}}}));
        assert_eq!(status.left_out["C:/Photos"]["of a kind this folder doesn't index"], 3);
        assert!(matches!(status.activity, Activity::Indexing { .. }));
        // A later sync with nothing new replaces them, and one with no reasons at all keeps the last report.
        status.apply(&json!({"event": "sync", "new": 0, "left_out": {"C:/Photos": {}}}));
        assert_eq!(status.left_out["C:/Photos"], json!({}));
        status.apply(&json!({"event": "sync", "new": 4}));
        assert_eq!(status.left_out["C:/Photos"], json!({}));
    }

    #[test]
    fn numbers() {
        assert_eq!(number(0), "0");
        assert_eq!(number(999), "999");
        assert_eq!(number(1000), "1,000");
        assert_eq!(number(1234567), "1,234,567");
    }
}
