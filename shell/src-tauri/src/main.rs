// DigUp's shell for Windows and Linux (tried out on the Mac first): the tray icon, the hotkey, the search panel, the
// window, and the setup and settings windows. The work is DigUp's helper, `digup`, run as processes speaking JSON lines
// (helper.rs): `search-service` answers the panel and the window, `index-service` keeps the index current,
// `download-model` fetches the model, `estimate` sizes up folders. The Mac app (Sources/DigUpApp) is the reference for
// behavior.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod clipboard;
mod code;
mod echo;
mod editors;
mod file_ops;
mod helper;
mod hotkey;
mod hours;
mod image_edit;
mod index_folder;
mod models;
mod moments;
mod options;
mod settings;
mod status;
mod totalcmd;
mod tray_icon;
mod watcher;
mod wayland;

use helper::{IndexService, Launch, ModelDownload, SearchService};
use hotkey::Method;
use options::{Options, DEFAULT_HOTKEY};
use serde_json::{json, Value};
use settings::Settings;
use status::Status;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, LogicalSize, Manager, PhysicalPosition, State, WebviewUrl, WebviewWindowBuilder, WindowEvent, Wry};
use tauri_plugin_autostart::ManagerExt;
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};
use tauri_plugin_opener::OpenerExt;
use watcher::FolderWatcher;

const PANEL_WIDTH: f64 = 780.0;
/// The panel's window, under one name or the other: made anew when the person turns centering on or off.
const PANEL: &str = "panel";
const CENTERED_PANEL: &str = "panel-centered";
const FIELD_HEIGHT: f64 = 56.0;
/// The window's label.
const WINDOW: &str = "main";

/// What the commands and events share.
struct Shell {
    options: Options,
    settings: Mutex<Settings>,
    settings_path: PathBuf,
    /// How the panel's shortcut reaches DigUp on this desktop (hotkey.rs).
    shortcut: Method,
    /// The desktop places windows itself (GTK on Wayland), so the panel sits where it puts it unless the person has it
    /// centered (Settings): its window then fills the screen and the page places the panel (wayland.rs).
    wayland: bool,
    /// The panel's window now: PANEL, or CENTERED_PANEL when it fills the screen.
    panel_label: Mutex<&'static str>,
    search: SearchService,
    index: IndexService,
    model: ModelDownload,
    /// A download, copy or check into another folder (Settings → Storage), apart from the active model.
    transfer: models::Transfer,
    /// What that transfer is doing now, for Settings: {"state": "idle|working|verifying|done|failed", …}.
    transfer_state: Mutex<Value>,
    /// One model-folder operation at a time (change, import, delete, check).
    models_busy: AtomicBool,
    /// The index folder is being copied or switched: no helper may open it meanwhile.
    index_busy: AtomicBool,
    /// A picture is being written: its watcher event must not start the index helper before the rows and the faces
    /// have been told what happened.
    picture_edit: AtomicBool,
    /// The next index launch must ignore fast start once (a folder or rule changed): a rule change does not change a
    /// folder's date, so the quick check alone would miss it.
    recheck: AtomicBool,
    /// Held while a helper starts and while the index moves, so neither can happen in the middle of the other.
    index_move: Mutex<()>,
    /// The model for the setup window and the tray: {"state": "checking|downloading|waiting|ready|failed", …}.
    model_state: Mutex<Value>,
    /// What indexing is doing, from the index helper's events (status.rs).
    status: Mutex<Status>,
    watcher: Mutex<Option<FolderWatcher>>,
    /// Code search's folders, watched apart: their changes reach the code index a minute after the code goes quiet.
    code_watcher: Mutex<Option<FolderWatcher>>,
    /// The tray menu's first line (what's going on), Index Now, and Pause or Resume Indexing.
    status_item: Mutex<Option<MenuItem<Wry>>>,
    index_item: Mutex<Option<MenuItem<Wry>>>,
    pause_item: Mutex<Option<MenuItem<Wry>>>,
    /// What the tray icon shows now (tray_icon.rs): redrawn only when that changes.
    tray_look: Mutex<Option<tray_icon::Look>>,
    /// Whether something draws the tray icon (Linux: a StatusNotifier host on the bus), and when that was last asked.
    #[allow(dead_code)]
    tray_host: Mutex<Option<(bool, std::time::Instant)>>,
    /// When the search service last reloaded the index (while indexing, at most every few seconds).
    reloaded: Mutex<Instant>,
    /// The file the last watchdog stop named (from `stopped-file.json`): the same path twice in a row means the note
    /// didn't help, and one more restart would only stop on it again.
    last_watchdog_path: Mutex<Option<String>>,
    /// Helpers that ended without a note, one after another: a crash, not a stopped file. Three in a row stop indexing
    /// until the app is started again.
    crashes: AtomicUsize,
    /// The files the index helper said it just started reading (newest last, at most `RECENT_READS`): a crash names
    /// them, since the helper dies before it can say what it was reading.
    recent_reads: Mutex<Vec<String>>,
    /// Index Now asked for indexing at once: it runs while paused or outside the hours, until that helper ends (then the
    /// schedule and Pause apply again).
    manual_indexing: AtomicBool,
    /// The window's size inside its frame, as its page last reported it (GTK's own counts its title bar and shadow).
    window_inner: Mutex<Option<(f64, f64)>>,
    /// The People window's size inside its frame, as its page last reported it: kept with its place when it closes.
    people_inner: Mutex<Option<(f64, f64)>>,
    /// The preview pane's width as the window's page reports it (`preview_resized`): kept with the window's place.
    preview_width: Mutex<Option<f64>>,
    /// A search the panel hands the window (its query, and the kind of results to show): taken when the window opens.
    window_search: Mutex<Option<(String, Option<String>)>>,
    /// Folders picked for the setup window before it exists (Add Folders… opens the picker first): taken by setup_info.
    pending_folders: Mutex<Vec<String>>,
    /// Debug runs with setup: the panel's query waits until the first index is in.
    debug_query_sent: AtomicBool,
    /// Quit was chosen: no helper starts again (an index event arriving meanwhile would start the search service).
    quitting: AtomicBool,
    /// The speed check is running (`measure_then_index`): indexing waits for it, so that the two don't share the
    /// processor.
    measuring: AtomicBool,
    /// Started with a window: let the search encoder load first, then start indexing (bounded by `measure_then_index`).
    warm_first: AtomicBool,
    /// The search encoder finished loading (ready or unavailable): `warm_first`'s wait ends.
    search_warm: AtomicBool,
    /// The model download was run once more after it ended without a final word (model_event).
    model_rerun: AtomicBool,
    /// Folder estimates running (setup's list): the speed check waits for them, for the same reason.
    estimating: AtomicUsize,
    /// A folder was taken out: the next index helper drops its files from the index (`--prune`).
    prune: AtomicBool,
    /// One video-duplicate-fingerprint backfill loop at a time (the bottom status follows it).
    video_scan: AtomicBool,
    logs: PathBuf,
}

/// Keeps the watcher from starting the index helper in the middle of a picture write; cleared even when the command
/// fails, so a later change is seen again.
struct PictureEdit(Arc<Shell>);

impl Drop for PictureEdit {
    fn drop(&mut self) { self.0.picture_edit.store(false, Ordering::SeqCst); }
}

impl Shell {
    /// One model-folder operation at a time. `allow_measuring`: a check reads the files and can run while this computer
    /// is being timed; a change or delete stops the helpers, so it waits for the speed check to end.
    fn begin_models(&self, allow_measuring: bool) -> Result<(), String> {
        if self.models_busy.compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst).is_err() {
            return Err("Another model operation is running.".into());
        }
        if !allow_measuring && self.measuring.load(Ordering::SeqCst) {
            self.models_busy.store(false, Ordering::SeqCst);
            return Err("The speed check is running; try again in a few seconds.".into());
        }
        Ok(())
    }

    fn end_models(&self) {
        self.models_busy.store(false, Ordering::SeqCst);
    }

    /// The folder with the index now: `--index` in dev runs, the person's choice, or the default.
    fn index_folder(&self) -> Option<PathBuf> {
        self.options.index_folder(&self.settings.lock().unwrap())
    }

    /// The folders searched: the launch arguments' in dev runs, else the settings'.
    fn folders(&self) -> Vec<String> {
        if !self.options.roots.is_empty() {
            return self.options.roots.iter().map(|root| root.display().to_string()).collect();
        }
        effective_folders(&self.settings.lock().unwrap())
    }

    /// Code search's folders: the launch arguments' in dev runs, else the settings'.
    fn code_folders(&self) -> Vec<String> {
        if !self.options.code_roots.is_empty() {
            return self.options.code_roots.iter().map(|root| root.display().to_string()).collect();
        }
        self.settings.lock().unwrap().code_folders.clone()
    }

    fn is_set_up(&self) -> bool {
        !self.options.roots.is_empty() || self.settings.lock().unwrap().set_up
    }

    fn hotkey(&self) -> String {
        let chosen = self.settings.lock().unwrap().hotkey.clone();
        self.options.hotkey.clone().unwrap_or(if chosen.is_empty() { DEFAULT_HOTKEY.to_string() } else { chosen })
    }

    /// The shortcut as people read it: the desktop's, once DigUp's is there (it may have been changed there).
    fn hotkey_text(&self) -> String {
        #[cfg(target_os = "linux")]
        match self.shortcut {
            Method::Gnome => {
                if let Some(binding) = hotkey::gnome::binding() {
                    return hotkey::gnome::shown(&binding);
                }
            }
            Method::Kde => {
                if let Some(key) = hotkey::kde::current() {
                    return key;
                }
            }
            _ => {}
        }
        shortcut_text(&self.hotkey())
    }

    /// The folder with the model files: `--models` in dev runs, else the person's choice, else where an older DigUp
    /// kept them, else a folder of DigUp's own (models.rs).
    fn models_folder(&self) -> PathBuf {
        models::resolve_models_folder(&self.options, &self.settings.lock().unwrap())
    }

    /// A background helper (indexing, the download), below the person's own programs for the processor.
    /// `download-model`: fetches what's missing of the model, verifies what's there, says done.
    fn download_launch(&self) -> Launch {
        self.download_launch_to(&self.models_folder(), false, "model.log")
    }

    fn download_launch_to(&self, folder: &Path, check: bool, log: &str) -> Launch {
        let mut download = vec!["download-model".to_string(), "--to".to_string(), folder.display().to_string()];
        if check {
            download.push("--check".to_string());
        }
        self.launch(download, log)
    }

    fn model_verify_launch(&self, folder: &Path) -> Launch {
        self.launch(vec!["model-verify".to_string(), "--to".to_string(), folder.display().to_string()], "model.log")
    }

    fn model_import_launch(&self, folder: &Path, files: &[String]) -> Launch {
        let mut args = vec!["model-import".to_string(), "--to".to_string(), folder.display().to_string()];
        args.extend(files.iter().cloned());
        self.launch(args, "model-transfer.log")
    }

    /// What every helper gets: where the model is, and `DIGUP_DEVICE=cpu` when the person chose the processor.
    fn helper_env(&self) -> Vec<(String, String)> {
        let folder = self.models_folder();
        helper_env_for(&self.settings.lock().unwrap(), &folder)
    }

    /// The search service with the folders and environment as they are now (after a model folder change or the
    /// processor choice: `SearchService::set_launch` makes the next process use it).
    fn search_launch(&self) -> Launch {
        let settings = self.settings.lock().unwrap().clone();
        let mut args = vec!["search-service".to_string()];
        // The query encoder costs 1.3–5 s to reload after an idle spell (measured: 131 reloads in one worker-query log
        // at the engine's 300 s default). Fifteen minutes keeps it warm through a working session; its memory
        // (0.25 GB text-only, plus the vectors) goes back after that.
        args.extend(["--encoder-idle".to_string(), "900".to_string()]);
        args.extend(self.index_arguments_for(&settings));
        args.extend(folder_arguments(&settings, &self.code_folders()));
        args.extend(self.folders());
        let mut launch = self.launch(args, "search.log");
        launch.background = false;   // it answers typing
        launch
    }

    fn launch(&self, args: Vec<String>, log: &str) -> Launch {
        let mut args = args;
        // Every helper spawn pins the protocol (see HELPER_PROTOCOL); the helper refuses a mismatch at once.
        args.insert(1, HELPER_PROTOCOL.to_string());
        args.insert(1, "--protocol".to_string());
        Launch {
            program: self.options.helper.clone(),
            args,
            env: self.helper_env(),
            log: Some(self.logs.join(log)),
            background: true,
        }
    }

    fn index_arguments(&self) -> Vec<String> {
        self.index_arguments_for(&self.settings.lock().unwrap())
    }

    fn index_arguments_for(&self, settings: &crate::settings::Settings) -> Vec<String> {
        self.options.index_folder(settings)
            .map(|index| vec!["--index".to_string(), index.display().to_string()])
            .unwrap_or_default()
    }

    /// `index-service` for the folders as they are now.
    fn index_launch(&self) -> Launch {
        self.index_launch_inner(true)
    }

    /// `full` is false for a helper started with `--skip-initial-sync`: `--recheck` is read only by a full sync, so
    /// consuming it there would drop the next full launch's one forced check.
    fn index_launch_inner(&self, full: bool) -> Launch {
        let settings = self.settings.lock().unwrap().clone();
        let mut args = vec!["index-service".to_string(), "--backfill".to_string()];
        if settings.faces {
            args.push("--faces".into());
        }
        // The rest of long files waits for five minutes without keyboard or mouse input: that pass keeps the workers
        // on the graphics card at full tilt, and reading search results doesn't deserve the fans (a person reading is
        // still "idle" for the system, so the threshold is generous, and the pass runs at a third of its speed after).
        // The same five minutes decide when a video's decoder may take every core again: while someone is at the
        // machine it runs below normal, on one thread.
        args.push("--rest-when-idle".into());
        args.push("300".into());
        if self.prune.swap(false, Ordering::SeqCst) {
            args.push("--prune".into());
        }
        args.extend(self.index_arguments_for(&settings));
        args.extend(folder_arguments(&settings, &self.code_folders()));
        args.extend(rule_arguments(&settings));
        args.extend(tag_arguments(&settings));
        // Read-only collections: the launch sync compares their folder dates. A settings/folder change sets `recheck`
        // for one launch, because it can change what a folder should read without changing the folder's own date.
        if take_recheck(&self.recheck, full) { args.push("--recheck".into()); }
        let stable = stable_roots(&settings, &self.folders());
        if !stable.is_empty() {
            args.push("--stable-roots".into());
            args.push(serde_json::to_string(&stable).unwrap_or_else(|_| "[]".into()));
        }
        args.extend(self.folders());
        let mut launch = self.launch(args, "index.log");
        // One llama.cpp context leaves a fast graphics card mostly idle while indexing: the helper starts as many as
        // the card's free memory allows (1–4; docs/image-embedding-performance.md). Only indexing gets this; a
        // DIGUP_INDEX_WORKERS set by hand still wins.
        if std::env::var_os("DIGUP_INDEX_WORKERS").is_none() {
            launch.env.push(("DIGUP_INDEX_WORKERS".into(), "auto".into()));
        }
        launch
    }

    /// A helper started only to follow paths the shell already handled (a move, a delete, an edit): it must not walk
    /// every chosen folder first, which on a large HDD is minutes of disk load for a handful of changed files.
    fn index_launch_scoped(&self) -> Launch {
        let mut launch = self.index_launch_inner(false);
        launch.args.insert(1, "--skip-initial-sync".into());
        launch
    }

    /// Index Now: every folder is read, fast-start or not, and the folder dates are recorded again.
    fn index_launch_checking_all(&self) -> Launch {
        let mut launch = self.index_launch();
        launch.args.push("--recheck".into());
        launch
    }

    /// Where the code index is (deleted when code search is turned off).
    fn code_index_files(&self) -> Vec<PathBuf> {
        let Some(index) = self.index_folder() else { return Vec::new() };
        ["", "-wal", "-shm"].iter().map(|end| index.join(format!("code.sqlite{end}"))).collect()
    }

    fn model_ready(&self) -> bool {
        self.model_state.lock().unwrap()["state"] == "ready"
    }

    /// The panel sits centered in a window that fills the screen (Settings, on Wayland only).
    fn centers_panel(&self) -> bool {
        self.wayland && self.settings.lock().unwrap().center_panel
    }

    /// A dev run: its own index, folders or settings file. It leaves alone what an installed DigUp keeps outside its
    /// settings (the entry that opens it at login, GNOME's shortcut), which would otherwise point at the dev build.
    fn dev_run(&self) -> bool {
        self.options.index.is_some() || !self.options.roots.is_empty() || self.options.settings.is_some()
    }

    /// DigUp may open at login: not on a Mac (the DigUp app has its own login item) and not in a dev run.
    fn opens_at_login(&self) -> bool {
        !cfg!(target_os = "macos") && !self.dev_run()
    }

    /// What the pages show about indexing and the model (status.rs).
    fn snapshot(&self) -> Value {
        let model = self.model_state.lock().unwrap().clone();
        let mut snapshot = self.status.lock().unwrap().snapshot(!self.folders().is_empty(), &model);
        snapshot["hasCode"] = json!(!self.code_folders().is_empty());
        snapshot
    }
}

/// The model folder, and the processor when the person chose it: every helper gets this (the indexer's workers inherit
/// it), so nothing looks in a second place for half a model.
fn helper_env_for(settings: &Settings, models: &Path) -> Vec<(String, String)> {
    let mut env = vec![("DIGUP_MODELS".to_string(), models.display().to_string())];
    if settings.processor_only {
        env.push(("DIGUP_DEVICE".to_string(), "cpu".to_string()));
    }
    env
}

/// A folder's own rule makes it a search root of its own when an ancestor is skipped or shallow: an explicit rule
/// on a folder beats every choice above it. A folder itself left out (`skipped`) keeps its rule dormant.
fn effective_folders(settings: &Settings) -> Vec<String> {
    let mut out = settings.folders.clone();
    for rule_root in settings.root_rules.keys() {
        if settings.skipped.iter().any(|skip| models::same_path(Path::new(skip), Path::new(rule_root))) {
            continue;
        }
        if out.iter().any(|root| models::same_path(Path::new(root), Path::new(rule_root))) {
            continue;
        }
        if out.iter().any(|root| inside(rule_root, root)) {
            out.push(rule_root.clone());
        }
    }
    out
}

/// What both helpers are told besides the folders: what's skipped in them, and code search's folders.
fn folder_arguments(settings: &Settings, code_folders: &[String]) -> Vec<String> {
    let mut args = Vec::new();
    for folder in &settings.skipped {
        args.extend(["--exclude".to_string(), folder.clone()]);
    }
    for extension in &settings.skip_types {
        args.extend(["--exclude-ext".to_string(), extension.clone()]);
    }
    for folder in code_folders {
        args.extend(["--code-root".to_string(), folder.clone()]);
    }
    for folder in &settings.code_skipped {
        args.extend(["--code-exclude".to_string(), folder.clone()]);
    }
    if settings.include_datasets {
        args.push("--include-datasets".to_string());
    }
    args
}

/// The kinds the engine indexes (its `FileKind`), for the folder rules.
const KINDS: [&str; 7] = ["screenshot", "image", "pdf", "doc", "audio", "video", "code"];

/// A rule as the engine takes it: the kinds it knows, in its order, or none at all when nothing is left of it. Audio is
/// included when either of its bits is on, and left out when neither is — the editor has no "Audio" box of its own.
fn clean_rule(kinds: Vec<String>, shallow: bool, audio_tags: bool, audio_content: bool,
              skip_types: Vec<String>, ocr_pictures: Option<String>, looks_pictures: Option<bool>,
              looks_documents: Option<bool>, ocr_scans: bool, faces_pictures: Option<bool>) -> Option<settings::RootRule> {
    clean_rule_with_fast_start(kinds, shallow, audio_tags, audio_content, skip_types, ocr_pictures, looks_pictures,
                               looks_documents, ocr_scans, faces_pictures, None)
}

fn clean_rule_with_fast_start(kinds: Vec<String>, shallow: bool, audio_tags: bool, audio_content: bool,
                              skip_types: Vec<String>, ocr_pictures: Option<String>, looks_pictures: Option<bool>,
                              looks_documents: Option<bool>, ocr_scans: bool, faces_pictures: Option<bool>,
                              fast_start: Option<bool>) -> Option<settings::RootRule> {
    clean_rule_with_video(kinds, shallow, audio_tags, audio_content, skip_types, ocr_pictures, looks_pictures,
                          looks_documents, ocr_scans, faces_pictures, fast_start, None, None, None)
}

#[allow(clippy::too_many_arguments)]
fn clean_rule_with_video(kinds: Vec<String>, shallow: bool, audio_tags: bool, audio_content: bool,
                         skip_types: Vec<String>, ocr_pictures: Option<String>, looks_pictures: Option<bool>,
                         looks_documents: Option<bool>, ocr_scans: bool, faces_pictures: Option<bool>,
                         fast_start: Option<bool>, video_scan: Option<String>, video_max_frames: Option<i64>,
                         video_sound: Option<bool>) -> Option<settings::RootRule> {
    let sent = kinds;
    // A rule saved before the picture/document bits existed said whether it read them by its kinds; the new editor
    // always sends the bits. An empty kind list in an old rule meant every kind. Audio is two reading bits too.
    let old = looks_pictures.is_none() && ocr_pictures.is_none();
    let sent_all = old && sent.is_empty();
    let sent_pictures = sent_all || sent.iter().any(|kind| kind == "image" || kind == "screenshot");
    let looks = looks_pictures.unwrap_or(if old { sent_pictures } else { true });
    // A new rule with no text choice keeps OCR off; the 0.1.16 betas' screenshots-only value is now every picture.
    let ocr = ocr_pictures.map(|value| if value == "screenshots" { "all".to_string() } else { value });
    let pictures = looks || ocr.as_deref().unwrap_or("off") != "off";
    // Documents: an old rule had them when its kinds included pdf/doc; a new one says it with its bit. A PDF is still
    // read for its scanned pages' text when Documents is off and OCR Documents is on.
    let sent_documents = sent_all || sent.iter().any(|kind| kind == "pdf" || kind == "doc");
    let looks_documents = looks_documents.unwrap_or(sent_documents);
    let documents = looks_documents || ocr_scans;
    let kinds: Vec<String> = KINDS.iter().filter(|kind| match **kind {
        "image" | "screenshot" => pictures,
        "audio" => audio_tags || audio_content,
        "pdf" => documents,
        // A text document has no OCR of its own: only Documents reads it.
        "doc" => looks_documents,
        // The code index has kinds of its own and never gets a folder rule.
        "code" => false,
        _ => sent_all || sent.iter().any(|sent| sent == *kind),
    }).map(|kind| kind.to_string()).collect();
    // Extensions, as "Skip these types" takes them: no dots, no repeats.
    let skip_types = type_list(&skip_types.join(","));
    // Only a choice that differs from the default is stored: screenshots alone, looked at, and no scans are what a
    // rule without these bits says. A rule that keeps the words and not the look keeps its bit.
    let looks_pictures = (!looks).then_some(false);
    let looks_documents = (!looks_documents).then_some(false);
    let ocr_scans = ocr_scans.then_some(true);
    // Faces follow the look unless the folder says otherwise; off is the only value worth storing.
    let faces = faces_pictures.unwrap_or(looks);
    let faces_pictures = (!faces).then_some(false);
    let fast_start = fast_start.filter(|on| *on);
    // Only non-default video choices are stored: full decode, 1200 frames and sound are what an old rule says.
    let has_video = kinds.iter().any(|kind| kind == "video");
    let video_scan = video_scan.filter(|value| value == "keyframes").filter(|_| has_video);
    let video_max_frames = video_max_frames.map(|frames| frames.clamp(1, 20_000))
        .filter(|frames| *frames != 1200).filter(|_| has_video);
    let video_sound = if video_sound == Some(false) && has_video { Some(false) } else { None };
    let plain = looks && ocr.as_deref().unwrap_or("off") == "off" && faces
        && looks_documents.is_none() && ocr_scans.is_none() && fast_start.is_none()
        && video_scan.is_none() && video_max_frames.is_none() && video_sound.is_none();
    let ocr_pictures = ocr.filter(|value| value == "all");
    // Every kind the main index has (the code index has kinds of its own and never gets a folder rule).
    let all_kinds = !kinds.iter().any(|kind| kind == "code") && kinds.len() == KINDS.len() - 1;
    // Everything, all the way down, no type skipped, and a picture read the default way: no rule at all.
    if !shallow && all_kinds && skip_types.is_empty() && plain {
        return None;
    }
    if kinds.is_empty() && !shallow && skip_types.is_empty() && plain {
        None
    } else {
        // No kinds says "everything", as it does everywhere else: a rule that only changes how pictures are read says
        // just that.
        Some(settings::RootRule { kinds: if all_kinds { Vec::new() } else { kinds }, shallow,
                                  audio_tags: Some(audio_tags), audio_content: Some(audio_content), skip_types,
                                  ocr_pictures, looks_pictures, looks_documents, ocr_scans, faces_pictures,
                                  fast_start, video_scan, video_max_frames, video_sound, explicit: false })
    }
}

/// The rules that go with the folders being added: keys as those folders are spelled, rules for chosen folders and for
/// any folder inside one (a subfolder rule), nothing for a folder that isn't searched, and nothing for a rule that would
/// say "everything" (the crawl is the same either way).
fn rules_for(folders: &[String], sent: BTreeMap<String, settings::RootRule>) -> BTreeMap<String, settings::RootRule> {
    let mut out = BTreeMap::new();
    for (path, rule) in sent {
        let Some(owner) = folders.iter()
            .filter(|folder| models::same_path(Path::new(folder), Path::new(&path)) || inside(&path, folder))
            .max_by_key(|folder| folder.len()) else { continue };
        // The chosen folder's stored spelling, or the subfolder's own path.
        let key = if models::same_path(Path::new(owner), Path::new(&path)) { owner.clone() } else { path };
        let (tags, content) = (rule.tags_bit(), rule.content_bit());
        let scans = rule.ocr_scans.unwrap_or(false);
        let video_scan = rule.video_scan.clone();
        let video_max_frames = rule.video_max_frames;
        let kept = if rule.explicit {
            // An explicit rule of its own stays even when every value is the default: it overrides the folders above.
            let mut cleaned = clean_rule_with_video(rule.kinds, rule.shallow, tags, content, rule.skip_types,
                                                    rule.ocr_pictures, rule.looks_pictures, rule.looks_documents, scans,
                                                    rule.faces_pictures, rule.fast_start, video_scan, video_max_frames,
                                                    rule.video_sound).unwrap_or_default();
            cleaned.explicit = true;
            Some(cleaned)
        } else {
            clean_rule_with_video(rule.kinds, rule.shallow, tags, content, rule.skip_types, rule.ocr_pictures,
                                  rule.looks_pictures, rule.looks_documents, scans, rule.faces_pictures,
                                  rule.fast_start, video_scan, video_max_frames, rule.video_sound)
                .map(|mut cleaned| { cleaned.explicit = true; cleaned })
        };
        if let Some(rule) = kept {
            out.insert(key, rule);
        }
    }
    out
}

/// The folders' own rules (`--root-rule`), for indexing and estimating only: a rule says what a crawl reads, and the
/// search service never crawls (a bad rule must not take search down with it). An empty rule is no rule.
fn rule_arguments(settings: &Settings) -> Vec<String> {
    rules_to_arguments(&settings.root_rules)
}

/// The chosen folders whose rule says "fast start": a full launch sync compares their folder dates and reads only the
/// folders that changed. A subfolder rule is not a launch root, so it does not belong here.
fn stable_roots(settings: &Settings, chosen: &[String]) -> Vec<String> {
    settings.root_rules.iter()
        .filter(|(root, rule)| rule.fast_start == Some(true)
            && chosen.iter().any(|folder| models::same_path(Path::new(folder), Path::new(root))))
        .map(|(root, _)| root.clone()).collect()
}

/// A full launch is the only one that can act on `--recheck`: a scoped helper starts with `--skip-initial-sync`, so
/// the flag must stay set for the next full launch. (A scoped launch used to take it and drop it.)
fn take_recheck(recheck: &AtomicBool, full: bool) -> bool {
    full && recheck.swap(false, Ordering::SeqCst)
}

/// The same for a set of rules: each one flag and one JSON object; nothing empty or unknown.
fn rules_to_arguments(rules: &BTreeMap<String, settings::RootRule>) -> Vec<String> {
    let mut args = Vec::new();
    for (root, rule) in rules {
        let kinds: Vec<&str> = rule.kinds.iter().map(String::as_str).filter(|kind| KINDS.contains(kind)).collect();
        let skip_types: Vec<&str> = rule.skip_types.iter().map(String::as_str).collect();
        let pictures = rule.ocr_pictures.as_deref().filter(|value| *value == "off" || *value == "all");
        let looks = rule.looks_pictures.unwrap_or(true);
        let faces = rule.faces_pictures.unwrap_or(looks);
        let looks_documents = rule.looks_documents.unwrap_or(true);
        let scans = rule.ocr_scans.unwrap_or(false);
        let video_scan = rule.video_scan.as_deref().filter(|value| *value == "keyframes");
        let video_max_frames = rule.video_max_frames.filter(|frames| *frames != 1200);
        let video_sound = rule.video_sound == Some(false);
        if !rule.explicit && kinds.is_empty() && !rule.shallow && skip_types.is_empty() && pictures.is_none()
            && looks && faces && looks_documents && !scans && video_scan.is_none()
            && video_max_frames.is_none() && !video_sound {
            continue;
        }
        let mut payload = json!({ "root": root, "shallow": rule.shallow,
                                  "audioTags": rule.tags_bit(), "audioContent": rule.content_bit() });
        if rule.explicit {
            payload["explicit"] = json!(true);
        }
        if !kinds.is_empty() {
            payload["kinds"] = json!(kinds);
        }
        if !skip_types.is_empty() {
            payload["skipTypes"] = json!(skip_types);
        }
        if let Some(pictures) = pictures {
            payload["ocrPictures"] = json!(pictures);
        }
        if !looks {
            payload["looksPictures"] = json!(false);
        }
        if !faces {
            payload["facesPictures"] = json!(false);
        }
        if !looks_documents {
            payload["looksDocuments"] = json!(false);
        }
        if scans {
            payload["ocrScans"] = json!(true);
        }
        if let Some(scan) = video_scan {
            payload["videoScan"] = json!(scan);
        }
        if let Some(frames) = video_max_frames {
            payload["videoMaxFrames"] = json!(frames);
        }
        if video_sound {
            payload["videoSound"] = json!(false);
        }
        args.extend(["--root-rule".to_string(), payload.to_string()]);
    }
    args
}

/// The recording types read by their tags alone (`--tag-type`), for indexing and estimating only: the crawl doesn't
/// change, so the search service has no use for them.
fn tag_arguments(settings: &Settings) -> Vec<String> {
    settings.tag_types.iter().flat_map(|kind| ["--tag-type".to_string(), kind.clone()]).collect()
}

/// `path` is `folder`, or inside it. Windows compares paths without case (`remove_folder` used `Path::starts_with`,
/// which keeps `c:\one\photos\sub` when `C:\One\Photos` goes), and both separators count as the same one: a folder
/// picked with `/` and a root saved with `\` describe the same place.
fn inside(path: &str, folder: &str) -> bool {
    let key = |text: &str| {
        let text = text.replace('\\', "/");
        let text = text.trim_end_matches('/');
        if cfg!(windows) { text.to_lowercase() } else { text.to_string() }
    };
    let (path, folder) = (key(path), key(folder));
    path == folder || path.strip_prefix(&folder).is_some_and(|rest| rest.starts_with('/'))
}

/// The file commands only touch what the window is showing: a path outside the searched folders is refused, as the
/// asset protocol already refuses it.
fn searched_file(shell: &Shell, path: &str) -> Result<(), String> {
    let code = shell.code_folders();
    let searched = shell.folders().iter().chain(code.iter()).any(|root| inside(path, root));
    if searched {
        Ok(())
    } else {
        Err("this file is not in the folders DigUp searches".into())
    }
}

/// Settings shows the app's own folders (the index, the model, the data folder) as well as the searched ones.
fn showable_folder(shell: &Shell, path: &str) -> bool {
    if shell.folders().iter().any(|root| inside(path, root)) { return true; }
    [shell.index_folder().map(|folder| folder.display().to_string()),
     Some(shell.models_folder().display().to_string()),
     shell.options.data_root().map(|folder| folder.display().to_string())]
        .into_iter().flatten().any(|folder| inside(path, &folder))
}

// MARK: Commands

/// What the window may ask the search service: reading and rendering, never a write to the index. File changes go
/// through `file_operation`, which takes `index_move` and tells the watcher its echo; `file_op` here was a second,
/// unguarded way to move or delete rows.
const ASK_OPS: &[&str] = &["search", "embed_ahead", "text", "render", "thumbs", "segment_thumbs", "prewarm", "status", "summaries",
    "visual_groups", "video_fingerprints", "tags", "tag_counts",
    // The People window's questions, named one by one: a new `faces_*` op does not become reachable by its prefix.
    "faces_status", "faces_groups", "faces_group", "faces_people", "faces_group_exclude", "faces_bans",
    "faces_clear_bans", "faces_clear_ban", "faces_assign", "faces_ungrouped", "faces_suggestions", "faces_person",
    "faces_album", "faces_name", "faces_confirm", "faces_tag", "faces_split", "faces_dissolve", "faces_restore",
    "faces_rename", "faces_aliases", "faces_review", "faces_review_forget", "faces_merge", "faces_ignore_group",
    "faces_ignore", "faces_not_person", "faces_undo", "faces_thresholds", "faces_set_thresholds"];

/// The panel's and the window's questions for `search-service`.
#[tauri::command]
async fn ask(shell: State<'_, Arc<Shell>>, request: Value) -> Result<Value, String> {
    let op = request.get("op").and_then(Value::as_str).unwrap_or_default();
    if !ASK_OPS.contains(&op) {
        return Err(format!("not a question the panel asks: {op}"));
    }
    if op == "render" || op == "text" {
        // `text` may name a segment instead of a file; a file it does name must be one of the window's.
        if let Some(path) = request.get("path").and_then(Value::as_str) { searched_file(&shell, path)?; }
    }
    if shell.index_busy.load(Ordering::SeqCst) {
        return Err("The index is being moved; search works again in a moment.".into());
    }
    shell.search.ask(request).await
}

/// Move To…, Copy To…, Delete: the files the window selected, into the folder it picked. The files go first; then the
/// index follows each one (`file_op` in the search helper), so a moved or deleted result leaves the window at once
/// instead of after a rescan of its folders. If the index couldn't follow, indexing is asked to rescan.
#[tauri::command]
async fn file_operation(app: AppHandle, shell: State<'_, Arc<Shell>>, request: Value) -> Result<Value, String> {
    let shell = shell.inner().clone();
    if let Some(items) = request["items"].as_array() {
        for item in items {
            if let Some(path) = item["path"].as_str() { searched_file(&shell, path)?; }
        }
    }
    // Tags are a write to the index's rows, so they take the same guarded path as a move or a delete. Nothing touches
    // the files, so there is no watcher echo to suppress and no reload: the filters read the rows live.
    if request.get("kind").and_then(Value::as_str) == Some("tags") {
        if shell.index_busy.load(Ordering::SeqCst) {
            return Err("The index is being moved; try the tag again in a moment.".into());
        }
        let mut op = request.clone();
        if let Some(object) = op.as_object_mut() {
            object.insert("op".into(), Value::String("file_op".into()));
        }
        return shell.search.ask(op).await;
    }
    // A move or delete also moves or drops the face rows, so the index helper must not be reading those paths while
    // the rows follow the files. The same window as `picture_changed`: no scan can start until it ends. A copy changes
    // no rows: the watcher indexes the copy as any new file, and the helper keeps going.
    let changes_index = request["kind"].as_str() != Some("copy");
    let editing = if changes_index {
        shell.picture_edit.store(true, Ordering::SeqCst);
        let guard = PictureEdit(shell.clone());
        shell.index.stop();
        Some(guard)
    } else {
        None
    };
    let restart_shell = shell.clone();
    let worker = app.clone();
    let outcome = tauri::async_runtime::spawn_blocking(move || {
        file_ops::run(&worker, &shell, request).map(|report| {
            let failed = report["index"].as_bool() == Some(false);
            (report, failed)
        })
    })
    .await
    .map_err(|error| error.to_string());
    drop(editing);
    let outcome = match outcome {
        Ok(outcome) => outcome,
        Err(error) => {
            if changes_index { later(&app, run_index); }
            return Err(error);
        }
    };
    let (report, index_failed) = outcome?;
    if index_failed {
        set_status(&app, "Some files moved, but the index didn't follow; it will be resynced.");
    }
    // The helper was stopped for the operation: let it take up the new rows. A successful operation already told the
    // index and the faces, so only these paths need checking; a failed follow needs the full rescan.
    if changes_index {
        if index_failed {
            later(&app, run_index);
        } else {
            let mut changed = Vec::new();
            for item in report["items"].as_array().into_iter().flatten() {
                if item["ok"].as_bool() != Some(true) { continue; }
                for key in ["from", "to"] {
                    if let Some(path) = item[key].as_str() { changed.push(PathBuf::from(path)); }
                }
            }
            restart_index_scoped(&app, &restart_shell, changed);
        }
    }
    // The files moved or went; the watcher's echo is passed over, so no sync comes to bring the counts down. Ask the
    // search service (which reads the index as it is now) and let the pages follow. A copy changes nothing yet: the
    // copy is indexed when the watcher sees it. This doesn't wait: a stopped search service is started again here, and
    // the report shouldn't wait on that (or on a big index being opened) for counts that are only a line in the tray.
    if report["kind"].as_str() != Some("copy") {
        let app = app.clone();
        tauri::async_runtime::spawn(async move { refresh_counts(&app).await });
    }
    Ok(report)
}

/// What's in the index now, without a sync: after a move or delete changed it directly (`file_operation`).
async fn refresh_counts(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    // Mid-move the helpers are closed: the counts would come back from the old index, or start one on it. The
    // move's own events refresh the line, and so does the next search.
    if shell.index_busy.load(Ordering::SeqCst) {
        return;
    }
    let Ok(reply) = shell.search.ask(json!({"op": "status"})).await else { return };
    let mut event = json!({"event": "counts"});
    for key in ["files", "searchable", "pending", "unfinished"] {
        if let Some(value) = reply.get(key) {
            event[key] = value.clone();
        }
    }
    shell.status.lock().unwrap().apply(&event);
    changed(app);
}

/// Stops a file operation the window started (`file_operation`'s `id`): between files, and a copy where it is.
#[tauri::command]
fn cancel_file_operation(id: u64) {
    file_ops::cancel(id);
}

/// Move To… / Copy To…: the folder the files go to (none when the picker is cancelled).
#[tauri::command]
async fn pick_destination_folder(window: tauri::WebviewWindow, app: AppHandle, title: Option<String>)
    -> Option<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    // Belongs to the window that asked: it opens over it, and the window itself can't be used until it's answered
    // (without a parent, Windows puts the dialog in the screen's top-left corner, behind whatever is there).
    app.dialog().file().set_parent(&window).set_title(title.unwrap_or_else(|| "Choose Folder".into()))
        .pick_folder(move |folder| {
            let _ = sender.send(folder);
        });
    receiver.await.ok().flatten().and_then(|folder| folder.into_path().ok())
        .map(|path| path.display().to_string())
}

/// Move To… / Copy To…: how many of the chosen names are taken where they go (they'd get a number), and the name the
/// first one would take (`photo (2).jpg`). The sheet says so only when there is one.
#[tauri::command]
fn destination_conflicts(destination: String, paths: Vec<String>) -> Value {
    let (count, example) = file_ops::conflicts(std::path::Path::new(&destination), &paths);
    json!({ "count": count, "example": example })
}

/// Move To…, Copy To…, Delete: whether the window asks first (Settings → General), read as it starts one.
#[tauri::command]
fn operation_confirmations(shell: State<'_, Arc<Shell>>) -> Value {
    let settings = shell.settings.lock().unwrap();
    json!({
        "moveCopy": !settings.confirm_move_copy_off,
        "delete": !settings.confirm_delete_off,
    })
}

/// What indexing these folders would take, one answer per folder (`digup estimate --json`): files by kind, the first
/// pass's seconds, the rest of long files, subfolders. For setup, which sends the rules it hasn't saved yet (`rules`),
/// so an excluded kind or a recording read by its tags shows its real cost before indexing starts.
#[tauri::command]
async fn estimate(shell: State<'_, Arc<Shell>>, folders: Vec<String>, code: Option<bool>,
                  rules: Option<BTreeMap<String, settings::RootRule>>) -> Result<Vec<Value>, String> {
    let helper = shell.options.helper.clone();
    let settings = shell.settings.lock().unwrap().clone();
    // Code folders: what the code index would read in them (its time and size, repository by repository).
    let code_estimate = code == Some(true);
    let code = if code_estimate { vec!["--code".to_string()] } else { Vec::new() };
    // The estimate counts what the crawl will: the folders and types left out everywhere, and the folders' own rules
    // (a code estimate has its own excludes and no rules).
    let mut filters = Vec::new();
    if !code_estimate {
        for folder in &settings.skipped {
            filters.extend(["--exclude".to_string(), folder.clone()]);
        }
        for extension in &settings.skip_types {
            filters.extend(["--exclude-ext".to_string(), extension.clone()]);
        }
        if settings.include_datasets {
            filters.push("--include-datasets".to_string());
        }
        filters.extend(rule_arguments(&settings));
        // The rules of the folders being estimated, as the setup window has them now: sent after the saved ones, so
        // they win for the same folder (the engine keeps the last rule for a root).
        filters.extend(rules_to_arguments(&rules_for(&folders, rules.unwrap_or_default())));
        filters.extend(tag_arguments(&settings));
    }
    // The index's costs.json: what indexing costs on this computer, once it has indexed enough.
    let index = shell.index_arguments();
    shell.estimating.fetch_add(1, Ordering::SeqCst);
    let answers = tauri::async_runtime::spawn_blocking(move || {
        let mut command = std::process::Command::new(&helper);
        command.arg("--protocol").arg(HELPER_PROTOCOL.to_string()).arg("estimate").args(&folders).args(&index).args(&code)
            .args(&filters);
        command.arg("--json");
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        let child = command.stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::null()).spawn()
            .map_err(|error| format!("can't run {}: {error}", helper.display()))?;
        helper::adopt(&child);
        let output = child.wait_with_output().map_err(|error| format!("can't run {}: {error}", helper.display()))?;
        Ok(String::from_utf8_lossy(&output.stdout).lines().filter_map(|line| serde_json::from_str(line).ok()).collect())
    })
    .await;
    shell.estimating.fetch_sub(1, Ordering::SeqCst);
    answers.map_err(|error| error.to_string())?
}

/// What the setup window starts from: the folders it offers, the hotkey, the model, the folders already chosen.
#[tauri::command]
fn setup_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Value {
    let offered: Vec<PathBuf> = match &shell.options.offered {
        Some(folders) => folders.clone(),
        None => {
            let paths = app.path();
            [paths.document_dir(), paths.picture_dir(), paths.video_dir(), paths.audio_dir(), paths.desktop_dir(),
             paths.download_dir()]
                .into_iter()
                .filter_map(Result::ok)
                .filter(|folder| folder.is_dir())
                .collect()
        }
    };
    json!({
        "offered": offered.iter().map(|folder| folder.display().to_string()).collect::<Vec<_>>(),
        "chosen": shell.folders(),
        "storedFolders": shell.settings.lock().unwrap().folders.clone(),
        "skipped": shell.settings.lock().unwrap().skipped.clone(),
        // The rules the folders already have, so reopening this window shows them and saving keeps them.
        "rootRules": shell.settings.lock().unwrap().root_rules.clone(),
        // The types a folder rule can read by tags (the "by tags" hint when the list is empty).
        "tagTypes": shell.settings.lock().unwrap().tag_types.clone(),
        // Folders picked before this window existed (Add Folders… opens the picker first), taken once.
        "pending": shell.pending_folders.lock().unwrap().drain(..).collect::<Vec<_>>(),
        // A first launch asks about code search too when there's code (a step after the folders).
        "codeOffered": if shell.is_set_up() { Vec::new() } else { offered_code(&app, &shell) },
        "setUp": shell.is_set_up(),
        "hotkey": shell.hotkey_text(),
        "shortcut": {"method": shell.shortcut.name(), "command": hotkey::toggle_command()},
        "model": shell.model_state.lock().unwrap().clone(),
        // The setup model step shows where the model is (or would go) before anything is downloaded.
        "storage": storage(&shell),
        "state": shell.snapshot(),
        "auto": shell.options.debug_setup,
    })
}

/// Folders chosen in the system's folder picker (none when it's cancelled).
#[tauri::command]
async fn pick_folders(window: tauri::WebviewWindow, app: AppHandle) -> Vec<String> {
    pick_folders_titled(window, app, "Add Folders").await
}

/// The same picker with its own title, for the app's own callers (Re-pick).
async fn pick_folders_titled(window: tauri::WebviewWindow, app: AppHandle, title: &str) -> Vec<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_parent(&window).set_title(title).pick_folders(move |folders| {
        let _ = sender.send(folders);
    });
    let picked = receiver.await.ok().flatten().unwrap_or_default();
    picked.into_iter().filter_map(|folder| folder.into_path().ok()).map(|path| path.display().to_string()).collect()
}

/// Settings → Folders: walks this chosen folder again — new, gone and changed files — without reading anything again.
/// The walk is the same one the watcher asks for when a file changes, scoped to the folder.
#[tauri::command]
fn rescan_folder(shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    let path = chosen_folder(&shell, &folder)?;
    if !may_read_folders(&shell) {
        return Err("Indexing is paused, outside its hours, or the model isn't in yet.".into());
    }
    let shell = shell.inner().clone();
    shell.index.sync_paths(&shell.index_launch(), &[path])
        .map_err(|error| format!("can't look through the folder: {error}"))
}

/// Settings → Folders: every file in this chosen folder is read again (its row queued, its segments dropped), then the
/// folder is walked: a file that's gone drops out instead of staying queued. A confirmation comes before this.
#[tauri::command]
fn reread_folder(shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    let path = chosen_folder(&shell, &folder)?;
    if !may_read_folders(&shell) {
        return Err("Indexing is paused, outside its hours, or the model isn't in yet.".into());
    }
    let shell = shell.inner().clone();
    shell.index.reread_paths(&shell.index_launch(), &[path])
        .map_err(|error| format!("can't read the folder again: {error}"))
}

/// The folder a Settings action names, as it is stored; an error when it isn't searched any more.
fn chosen_folder(shell: &Shell, folder: &str) -> Result<PathBuf, String> {
    shell.settings.lock().unwrap().folders.iter()
        .find(|path| models::same_path(Path::new(path), Path::new(folder)))
        .map(PathBuf::from)
        .ok_or_else(|| "That folder isn't searched any more.".to_string())
}

/// Settings → Folders → Re-pick: the native picker, then what moving the folder would mean for its rows (nothing is
/// changed; a confirmation comes before `repick_apply`).
#[tauri::command]
async fn repick_preview(app: AppHandle, window: tauri::WebviewWindow, shell: State<'_, Arc<Shell>>, folder: String)
    -> Result<Value, String> {
    let from = chosen_folder(&shell, &folder)?;
    let picked = pick_folders_titled(window, app.clone(), "Re-pick: choose where the folder is now").await;
    if picked.len() != 1 {
        return Ok(Value::Null);   // cancelled, or several: a re-point is one folder
    }
    let to = PathBuf::from(&picked[0]);
    if !to.is_dir() {
        return Err("That path isn't a folder.".into());
    }
    let shell = shell.inner().clone();
    if shell.folders().iter().any(|path| models::same_path(Path::new(path), &to)) {
        return Err("That folder is already searched. Stop searching it first, then re-pick this one.".into());
    }
    // Reading the rows to say what the move would mean: off the UI thread, and never beside a move.
    tauri::async_runtime::spawn_blocking(move || {
        if shell.index_busy.load(Ordering::SeqCst) {
            return Err("The index is being moved; try again in a moment.".to_string());
        }
        let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
        shell.index.stop();
        let counts = run_index_command(&shell, "repick", &[
            "--from".to_string(), from.display().to_string(), "--to".to_string(), to.display().to_string()])?;
        Ok(json!({"target": to.display().to_string(), "rows": counts["rows"], "matched": counts["matched"],
                  "changed": counts["changed"], "missing": counts["missing"]}))
    })
    .await
    .map_err(|error| format!("the re-pick check stopped: {error}"))?
}

/// Settings → Folders → Re-pick, after the confirmation: the rows move to the new place (files that didn't change keep
/// their vectors), the settings' paths and rules follow, and the folder is synced there.
#[tauri::command]
async fn repick_apply(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String, target: String)
    -> Result<Value, String> {
    let shell = shell.inner().clone();
    tauri::async_runtime::spawn_blocking(move || repoint_folder(&app, &shell, &folder, &target))
        .await
        .map_err(|error| format!("the re-pick stopped: {error}"))?
}

fn repoint_folder(app: &AppHandle, shell: &Arc<Shell>, folder: &str, target: &str) -> Result<Value, String> {
    let from = chosen_folder(shell, folder)?;
    let to = PathBuf::from(target);
    if !to.is_dir() {
        return Err("That path isn't a folder.".into());
    }
    // The stop, the rows and the settings file are one step under the move lock. The notifications that follow
    // (`apply_folders` stops the watcher and joins its thread) must come after it: a watcher thread waiting for this
    // lock while we wait for it to end is a deadlock.
    let counts = {
        if shell.index_busy.load(Ordering::SeqCst) {
            return Err("The index is being moved; try again in a moment.".into());
        }
        let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
        if shell.index_busy.swap(true, Ordering::SeqCst) {
            return Err("The index is being moved; try again in a moment.".into());
        }
        let _busy = Busy(&shell.index_busy);
        shell.index.stop();
        let (from_text, to_text) = (from.display().to_string(), to.display().to_string());
        let counts = run_index_command(shell, "repick", &[
            "--from".to_string(), from_text.clone(), "--to".to_string(), to_text.clone(),
            "--apply".to_string()])?;
        let previous = shell.settings.lock().unwrap().clone();
        let saved = {
            let mut settings = shell.settings.lock().unwrap();
            repoint_list(&mut settings.folders, &from_text, &to_text);
            repoint_list(&mut settings.skipped, &from_text, &to_text);
            repoint_list(&mut settings.code_folders, &from_text, &to_text);
            repoint_list(&mut settings.code_skipped, &from_text, &to_text);
            let mut rules = std::collections::BTreeMap::new();
            for (root, rule) in std::mem::take(&mut settings.root_rules) {
                rules.insert(repoint_path(&root, &from_text, &to_text).unwrap_or(root), rule);
            }
            settings.root_rules = rules;
            settings.save(&shell.settings_path)
        };
        if let Err(error) = saved {
            // The rows already point at the new place: put the file back the way it was, and say what happened rather
            // than leaving the index and the settings describing different folders.
            *shell.settings.lock().unwrap() = previous;
            let put_back = run_index_command(shell, "repick", &[
                "--from".to_string(), to_text, "--to".to_string(), from_text, "--apply".to_string()]).is_ok();
            return Err(if put_back {
                format!("the settings couldn't be saved ({error}); the index was put back where it was")
            } else {
                format!("the settings couldn't be saved ({error}), and the index already points at the new folder: \
                         choose it again in Settings → Storage")
            });
        }
        counts
    };
    apply_folders(app);
    // The rows are at the new place: an unchanged file keeps its vectors, a changed one is read again, a file that's
    // gone drops out, and new files are indexed.
    let _ = shell.index.sync_paths(&shell.index_launch(), &[to]);
    let counted = app.clone();
    tauri::async_runtime::spawn(async move { refresh_counts(&counted).await });
    Ok(json!({"target": target, "rows": counts["rows"], "matched": counts["matched"], "changed": counts["changed"],
              "missing": counts["missing"]}))
}

/// The folders right inside `folder`, skipped or not: Settings' subfolder list. The estimate omits skipped folders, so
/// a folder left out could never be read again from a list built from it. Directories are read off the UI thread
/// (network disks and huge folders can take a while); links are left out so a lazy tree cannot loop.
#[tauri::command]
async fn list_subfolders(shell: State<'_, Arc<Shell>>, folder: String) -> Result<Vec<String>, String> {
    let shell = shell.inner().clone();
    tauri::async_runtime::spawn_blocking(move || list_subfolders_in(&shell, &folder))
        .await
        .map_err(|error| error.to_string())?
}

fn list_subfolders_in(shell: &Shell, folder: &str) -> Result<Vec<String>, String> {
    let folders = shell.folders();
    let searched = folders.iter()
        .any(|root| models::same_path(Path::new(root), Path::new(folder)) || inside(folder, root));
    if !searched {
        return Err("That folder isn't inside a searched folder any more.".into());
    }
    let mut out = Vec::new();
    for entry in std::fs::read_dir(folder).map_err(|error| format!("can't look inside it: {error}"))?.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        let is_real_folder = entry.file_type().map(|kind| kind.is_dir() && !kind.is_symlink()).unwrap_or(false);
        // Hidden folders and links aren't searched anyway (a link could lead back into the same tree).
        if name.starts_with('.') || !is_real_folder { continue; }
        out.push(path.display().to_string());
    }
    out.sort_by_key(|path| path.to_lowercase());
    Ok(out)
}

/// Settings → Folders, for a folder that is there but empty: its rows are the files that were deleted, and they leave the
/// index while the folder stays searched.
#[tauri::command]
async fn forget_folder(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<Value, String> {
    let shell = shell.inner().clone();
    tauri::async_runtime::spawn_blocking(move || forget_rows(&app, &shell, &folder))
        .await
        .map_err(|error| format!("forgetting the folder stopped: {error}"))?
}

fn forget_rows(app: &AppHandle, shell: &Arc<Shell>, folder: &str) -> Result<Value, String> {
    let path = chosen_folder(shell, folder)?;
    if shell.index_busy.load(Ordering::SeqCst) {
        return Err("The index is being moved; try again in a moment.".into());
    }
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if shell.index_busy.swap(true, Ordering::SeqCst) {
        return Err("The index is being moved; try again in a moment.".into());
    }
    let _busy = Busy(&shell.index_busy);
    shell.index.stop();
    let answer = run_index_command(shell, "forget", &[path.display().to_string()])?;
    // The folder is still chosen: a sync now finds it empty with no rows, so the “moved?” question goes.
    let _ = shell.index.sync_paths(&shell.index_launch(), &[path]);
    // The search helper still holds the rows that just left: reload it, as a file operation does.
    let reloading = shell.clone();
    tauri::async_runtime::spawn(async move {
        let _ = reloading.search.ask(json!({"op": "reload"})).await;
    });
    let counted = app.clone();
    tauri::async_runtime::spawn(async move { refresh_counts(&counted).await });
    Ok(json!({"removed": answer["removed"]}))
}

/// A path at or under `from`, moved to `to` with its own tail; None when it isn't under `from`. Separators are compared
/// as `/` (a settings path can be spelled either way); the target keeps the spelling it was given.
fn repoint_path(path: &str, from: &str, to: &str) -> Option<String> {
    let slashed = |value: &str| value.replace('\\', "/");
    let (path, from) = (slashed(path), slashed(from));
    if !inside(&path, &from) {
        return None;
    }
    let target = to.trim_end_matches(['\\', '/']);
    let base = from.trim_end_matches('/');
    if models::same_path(Path::new(&path), Path::new(base)) {
        return Some(target.to_string());
    }
    if path.len() <= base.len() {
        return None;
    }
    let rest = path[base.len()..].trim_start_matches('/');
    Some(format!("{target}/{rest}"))
}

fn repoint_list(list: &mut [String], from: &str, to: &str) {
    for path in list.iter_mut() {
        if let Some(moved) = repoint_path(path, from, to) {
            *path = moved;
        }
    }
}

/// One short-lived `digup` command that works on the index file (repick, forget): its JSON line. The indexing helper is
/// stopped before it by the caller, so nothing writes the index meanwhile.
fn run_index_command(shell: &Shell, command: &str, args: &[String]) -> Result<Value, String> {
    let mut command_line = vec![command.to_string()];
    command_line.extend(shell.index_arguments());
    command_line.extend(args.iter().cloned());
    run_helper_command(shell, command_line)
}

/// The same for an index folder that is not the active one yet (Use Existing Index binding it to the chosen folders).
fn run_index_command_at(shell: &Shell, index: &Path, command: &str, args: &[String]) -> Result<Value, String> {
    let mut command_line = vec![command.to_string(), "--index".to_string(), index.display().to_string()];
    command_line.extend(args.iter().cloned());
    run_helper_command(shell, command_line)
}

fn run_helper_command(shell: &Shell, command_line: Vec<String>) -> Result<Value, String> {
    let mut command = std::process::Command::new(&shell.options.helper);
    command.arg("--protocol").arg(HELPER_PROTOCOL.to_string()).args(&command_line);
    command.stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    let child = command.spawn()
        .map_err(|error| format!("can't run {}: {error}", shell.options.helper.display()))?;
    helper::adopt(&child);
    let output = child.wait_with_output().map_err(|error| format!("the helper didn't answer: {error}"))?;
    if !output.status.success() {
        let error = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if error.is_empty() { "the index didn't change".into() } else { error });
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let line = text.lines().rev().find(|line| line.trim_start().starts_with('{')).unwrap_or("");
    serde_json::from_str(line).map_err(|_| "the helper's answer wasn't JSON".to_string())
}

/// A person asked for work now: the model has to be in (the helper embeds what it reads), and indexing can't be paused
/// or outside its hours. Unlike `may_index`, an indexing pass already running is fine — the helper queues this after it.
fn may_read_folders(shell: &Shell) -> bool {
    shell.model_ready() && !shell.measuring.load(Ordering::SeqCst) && !shell.quitting.load(Ordering::SeqCst)
        && !shell.index_busy.load(Ordering::SeqCst) && {
        let status = shell.status.lock().unwrap();
        !status.paused && status.held_until.is_none()
    }
}

/// Settings → Storage → Agents: the MCP config for Claude Desktop, Claude Code and Cursor, with this installation's
/// helper, index folder, chosen folders (an agent reads only what DigUp Plus searches) and environment (where the model
/// is, so meaning search works as it does in the app). Read-only: the server has no tool that writes.
#[tauri::command]
fn mcp_config(shell: State<'_, Arc<Shell>>) -> Result<String, String> {
    let settings = shell.settings.lock().unwrap().clone();
    let mut args = vec!["mcp".to_string()];
    if let Some(index) = shell.options.index_folder(&settings) {
        args.push("--index".into());
        args.push(absolute(&index).display().to_string());
    }
    for folder in shell.folders() {
        args.push("--root".into());
        args.push(folder);
    }
    let helper = absolute(&shell.options.helper);
    let mut server = serde_json::json!({"command": helper.display().to_string(), "args": args});
    let env: serde_json::Map<String, serde_json::Value> = shell.helper_env().into_iter().map(|(key, value)| {
        // The model folder too: an agent starts the process wherever it likes.
        let value = if key == "DIGUP_MODELS" { absolute(Path::new(&value)).display().to_string() } else { value };
        (key, serde_json::Value::String(value))
    }).collect();
    if !env.is_empty() {
        server["env"] = serde_json::Value::Object(env);
    }
    let config = serde_json::json!({"mcpServers": {"digup": server}});
    serde_json::to_string_pretty(&config).map_err(|error| error.to_string())
}

/// A path an agent's own process can use: absolute, whatever working folder this shell was started in.
fn absolute(path: &Path) -> PathBuf {
    if path.is_absolute() {
        return path.to_path_buf();
    }
    std::env::current_dir().map(|cwd| cwd.join(path)).unwrap_or_else(|_| path.to_path_buf())
}

/// Setup's folders, kept on leaving its folders step (or on Save, choosing folders later): indexing starts on them at
/// once (once the model is in), while the rest of setup goes on, as on the Mac. `skipped`: folders inside them that
/// aren't searched. `rules`: what each of them holds (`Rules…` on a row), written before indexing starts, so the first
/// pass already leaves out what the person doesn't want (kinds, subfolders); a rule is kept only for a folder that's
/// being added.
#[tauri::command]
fn apply_setup_folders(app: AppHandle, shell: State<'_, Arc<Shell>>, folders: Vec<String>, skipped: Vec<String>,
                       rules: Option<BTreeMap<String, settings::RootRule>>) -> Result<(), String> {
    let rules = rules_for(&folders, rules.unwrap_or_default());
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.folders = folders;
        settings.skipped = skipped;
        settings.root_rules = rules;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    apply_folders(&app);
    Ok(())
}

/// Setup's last step, Done (indexing has started already): the first time, DigUp opens at login from now on, gets its
/// shortcut on GNOME, and its window comes up.
#[tauri::command]
fn finish_setup(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    let first = !shell.is_set_up();
    if first {
        let mut settings = shell.settings.lock().unwrap();
        settings.set_up = true;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    // The first setup has DigUp open at login (it lives in the tray; Settings turns that off), as the Mac app does.
    if first && shell.opens_at_login() {
        if let Err(error) = app.autolaunch().enable() {
            eprintln!("digup-shell: can't open at login: {error}");
        }
        #[cfg(target_os = "linux")]
        repair_login_entry(&app);
    }
    // The first setup adds the shortcut to GNOME's settings; a later one (Choose Folders…) leaves it as the person has
    // it there.
    #[cfg(target_os = "linux")]
    if first && shell.shortcut == Method::Gnome && !shell.dev_run() {
        if let Err(error) = hotkey::gnome::bind(&shell.hotkey(), &hotkey::toggle_command()) {
            set_status(&app, &format!("The shortcut couldn't be added to GNOME's settings: {error}"));
        }
    }
    if let Some(window) = app.get_webview_window("setup") {
        let _ = window.close();
    }
    // The first time, the window comes up: searching starts there while indexing goes on.
    if first && !shell.options.debug_setup {
        later(&app, |app| {
            let _ = show_window(app);
        });
    }
    Ok(())
}

/// Opens a result in its default app: at `page` (a PDF's, from 1) or at `seconds` (a recording's or video's) when that
/// app can be told where.
#[tauri::command]
fn open_path(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String, page: Option<u32>,
             seconds: Option<f64>) -> Result<(), String> {
    searched_file(&shell, &path)?;
    hide_panel(app.clone());
    if (page.is_some() || seconds.is_some()) && moments::open_at(&path, page, seconds) {
        return Ok(());
    }
    app.opener().open_path(path, None::<&str>).map_err(|error| error.to_string())
}

/// Opens a code result at its line in the editor chosen in Settings (or the first one installed), else in its default
/// app.
#[tauri::command]
fn open_code(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String, line: u32) -> Result<(), String> {
    searched_file(&shell, &path)?;
    hide_panel(app.clone());
    let choice = shell.settings.lock().unwrap().code_editor.clone();
    if let Some((editor, program)) = editors::chosen(&choice) {
        match editor.open(&program, &path, line.max(1)) {
            Ok(()) => return Ok(()),
            Err(error) => eprintln!("digup-shell: {} didn't start: {error}", program.display()),
        }
    }
    app.opener().open_path(path, None::<&str>).map_err(|error| error.to_string())
}

/// Ctrl+C on a result: the file on the clipboard, to paste in a file manager, a mail or a chat.
#[tauri::command]
fn copy_file(window: tauri::WebviewWindow, shell: State<'_, Arc<Shell>>, path: String) -> Result<(), String> {
    searched_file(&shell, &path)?;
    clipboard::copy_file(&window, Path::new(&path)).inspect_err(|error| eprintln!("digup-shell: can't copy {path}: {error}"))
}

/// "Copy all" on a picture's recognized text: the text itself on the clipboard (Ctrl+C on a selection is the web
/// view's own copy, no command needed).
#[tauri::command]
fn copy_text(window: tauri::WebviewWindow, text: String) -> Result<(), String> {
    clipboard::copy_text(&window, &text).inspect_err(|error| eprintln!("digup-shell: can't copy the text: {error}"))
}

/// The name a saved frame gets: the video's own, the moment, and `.jpg` — `Name — 00-12-34.jpg`. Characters Windows
/// doesn't allow in a name become '-' (a name is what a person sees, not a path), and trailing dots and spaces go.
fn frame_name(path: &Path, at: f64) -> String {
    let clean = safe_stem(path);
    let total = at.max(0.0).trunc() as i64;
    let (hours, minutes, seconds) = (total / 3600, (total % 3600) / 60, total % 60);
    format!("{clean} — {hours:02}-{minutes:02}-{seconds:02}.jpg")
}

/// The file's own name, safe to put in a path the index will walk: the characters Windows refuses become '-', and
/// trailing dots and spaces (Windows drops them silently) go.
fn safe_stem(path: &Path) -> String {
    let stem = path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("frame");
    let clean: String = stem
        .chars()
        .map(|c| if c.is_control() || "<>:\"/\\|?*".contains(c) { '-' } else { c })
        .collect();
    let clean = clean.trim_matches([' ', '.']);
    if clean.is_empty() { "frame".to_string() } else { clean.to_string() }
}

/// Where a new file or folder can go without taking a name that is already there: `name`, else `name (2)`, `(3)`…
/// Windows' own habit, and the reason a second extraction never overwrites the first.
fn available_path(parent: &Path, name: &str, extension: Option<&str>) -> Option<PathBuf> {
    for number in 1..=100 {
        let stem = if number == 1 { name.to_string() } else { format!("{name} ({number})") };
        let candidate = match extension {
            Some(ext) => parent.join(format!("{stem}.{ext}")),
            None => parent.join(stem),
        };
        if !candidate.exists() { return Some(candidate); }
    }
    None
}

/// Frames… and Contact sheet…: the helper extracts stills into a hidden folder the shell just made (inside the video's
/// own folder, so the rename that follows stays on one volume and copies nothing), and the shell gives them the name
/// it reserved - `<video> — frames/0001.jpg…` or `<video> — sheet.jpg`. Nothing is overwritten: a taken name becomes
/// `(2)`. The helper never chooses a name and never writes outside the folder it was handed.
#[tauri::command]
async fn extract_frames(shell: State<'_, Arc<Shell>>, path: String, mode: String, start: f64, count: i64,
                        step: String, pixels: i64) -> Result<Value, String> {
    let shell = shell.inner().clone();
    searched_file(&shell, &path)?;
    let source = PathBuf::from(&path);
    let parent = source.parent().ok_or("the video has no folder")?.to_path_buf();
    let stem = safe_stem(&source);
    let sheet = mode == "sheet";
    let count = count.clamp(1, if sheet { 24 } else { 120 });
    let answer = json!({
        "op": "frames", "path": path, "mode": mode, "start": start.max(0.0), "count": count,
        "step": if step == "evenly" { "evenly" } else { "second" },
        "pixels": pixels.max(0), "out": null,
    });

    // The temp folder's name is the shell's, unique per call: two extractions never meet.
    static SERIAL: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let serial = SERIAL.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let temp = parent.join(format!(".digup-{}-{serial}", std::process::id()));
    let finish = |error: String| -> Result<Value, String> {
        let _ = std::fs::remove_dir_all(&temp);
        Err(error)
    };
    std::fs::create_dir_all(&temp).map_err(|error| format!("the frames' folder couldn't be made: {error}"))?;
    let mut request = answer;
    request["out"] = json!(temp.display().to_string());

    if sheet {
        let Some(file) = available_path(&parent, &format!("{stem} — sheet"), Some("jpg")) else {
            let _ = std::fs::remove_dir_all(&temp);
            return Err("there are too many sheets beside this video already".into());
        };
        // A placeholder holds the name while the helper works; the sheet is renamed over it (same folder).
        std::fs::OpenOptions::new().write(true).create_new(true).open(&file)
            .map_err(|error| format!("the sheet's name couldn't be reserved: {error}"))?;
        let reply = match shell.search.ask(request.clone()).await {
            Ok(reply) if reply["ok"].as_bool() == Some(true) => reply,
            Ok(reply) => {
                let _ = std::fs::remove_file(&file);
                return finish(reply["error"].as_str().unwrap_or("the sheet couldn't be made").to_string());
            }
            Err(error) => {
                let _ = std::fs::remove_file(&file);
                return finish(error);
            }
        };
        let made = PathBuf::from(reply["files"][0].as_str().unwrap_or_default());
        if let Err(error) = std::fs::rename(&made, &file) {
            let _ = std::fs::remove_file(&file);
            return finish(format!("the sheet couldn't be put in place: {error}"));
        }
        let _ = std::fs::remove_dir_all(&temp);
        return Ok(json!({ "file": file.display().to_string(), "frames": reply["frames"] }));
    }

    let Some(folder) = available_path(&parent, &format!("{stem} — frames"), None) else {
        let _ = std::fs::remove_dir_all(&temp);
        return Err("there are too many frame folders beside this video already".into());
    };
    if let Err(error) = std::fs::create_dir(&folder) {
        return finish(format!("the frames' folder couldn't be made: {error}"));
    }
    let reply = match shell.search.ask(request.clone()).await {
        Ok(reply) if reply["ok"].as_bool() == Some(true) => reply,
        Ok(reply) => {
            let _ = std::fs::remove_dir(&folder);
            return finish(reply["error"].as_str().unwrap_or("the frames couldn't be made").to_string());
        }
        Err(error) => {
            let _ = std::fs::remove_dir(&folder);
            return finish(error);
        }
    };
    let mut saved = Vec::new();
    for file in reply["files"].as_array().cloned().unwrap_or_default() {
        let from = PathBuf::from(file.as_str().unwrap_or_default());
        let Some(name) = from.file_name() else { continue };
        let to = folder.join(name);
        if let Err(error) = std::fs::rename(&from, &to) {
            let _ = std::fs::remove_dir_all(&folder);
            return finish(format!("a frame couldn't be put in place: {error}"));
        }
        saved.push(to.display().to_string());
    }
    if saved.is_empty() {
        let _ = std::fs::remove_dir_all(&folder);
        return finish("the helper made no frames".into());
    }
    let _ = std::fs::remove_dir_all(&temp);
    Ok(json!({ "folder": folder.display().to_string(), "files": saved }))
}

/// Rotate left/right (90/270 clockwise) or flip a picture where it lies. `image_edit` does the pixels: camera
/// orientation baked in and reset, metadata kept, the file replaced through a temp file, the original copied aside for
/// an undo. It is the same picture, so the faces move by that geometry instead of being detected again.
#[tauri::command]
async fn rotate_image(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String, degrees: i64,
                      flip: Option<String>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    searched_file(&shell, &path)?;
    shell.picture_edit.store(true, Ordering::SeqCst);
    let _editing = PictureEdit(shell.clone());
    let flip_name = flip.clone();
    let edited_path = PathBuf::from(&path);
    shell.index.stop();
    let result = tauri::async_runtime::spawn_blocking(move || {
        let flip = match flip.as_deref() {
            Some("horizontal") => Some(image_edit::Flip::Horizontal),
            Some("vertical") => Some(image_edit::Flip::Vertical),
            _ => None,
        };
        image_edit::edit(Path::new(&path), degrees as i32, flip)
    })
    .await
    .map_err(|error| error.to_string());
    let answer = match result {
        Ok(Ok(outcome)) => {
            if let Some((size, mtime)) = file_stat(&outcome.path) {
                let identity = crate::file_ops::identity(&outcome.path);
                let _ = shell.search.ask(json!({
                    "op": "picture_changed", "path": outcome.path.display().to_string(),
                    "size": size, "mtime": mtime,
                    "inode": identity.map(|(inode, _)| inode.to_string()),
                    "device": identity.map(|(_, device)| device.to_string()),
                    "before": {"width": outcome.before_width, "height": outcome.before_height},
                    "after": {"width": outcome.width, "height": outcome.height},
                    "rotate": degrees, "flip": flip_name,
                })).await;
            }
            Ok(json!({ "width": outcome.width, "height": outcome.height, "lossless": outcome.lossless,
                       "before": outcome.bytes_before, "after": outcome.bytes_after }))
        }
        Ok(Err(error)) => Err(error),
        Err(error) => Err(error),
    };
    shell.picture_edit.store(false, Ordering::SeqCst);
    restart_index_scoped(&app, &shell, vec![edited_path]);
    answer
}

/// The Edit sheet: crop, resize and a format change in one pass (rotate and flip are their own menu entries). A turn,
/// flip, resize or format change is the same picture: the index row and the faces keep their words, names and groups,
/// and the boxes move by the known geometry. A **crop** is a new picture: its old row, tags and faces go, and the index
/// adds the new file as any other new file. A format change writes the new file and puts the original in the Recycle Bin.
#[tauri::command]
async fn edit_picture(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String, crop: Option<Value>, resize: Option<Value>,
                      rotate: Option<i64>, flip: Option<String>, format: Option<String>,
                      quality: Option<u8>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    searched_file(&shell, &path)?;
    shell.picture_edit.store(true, Ordering::SeqCst);
    let _editing = PictureEdit(shell.clone());
    let original = path.clone();
    let mut changed_paths = vec![PathBuf::from(&path)];
    let cropping = crop.is_some();
    let rotate_degrees = rotate.unwrap_or(0);
    let flip_name = flip.clone();
    // The index helper must not read the file between the write and the rows that describe it. Faces are not read
    // again for a turn or a resize; a crop is a new file, which the restarted helper indexes from scratch.
    shell.index.stop();
    let outcome = tauri::async_runtime::spawn_blocking(move || -> Result<image_edit::Outcome, String> {
        let crop = crop.and_then(|value| {
            let number = |key: &str| value.get(key).and_then(Value::as_u64).map(|number| number as u32);
            Some(image_edit::Crop { x: number("x")?, y: number("y")?, width: number("width")?, height: number("height")? })
        });
        let resize = resize.and_then(|value| {
            if let (Some(width), Some(height)) = (value.get("width").and_then(Value::as_u64),
                                                 value.get("height").and_then(Value::as_u64)) {
                return Some(image_edit::Resize::Exact { width: width as u32, height: height as u32 });
            }
            if let Some(long) = value.get("longSide").and_then(Value::as_u64) {
                Some(image_edit::Resize::LongSide(long as u32))
            } else {
                value.get("percent").and_then(Value::as_u64).map(|percent| image_edit::Resize::Percent(percent as u32))
            }
        });
        let flip = match flip.as_deref() {
            Some("horizontal") => Some(image_edit::Flip::Horizontal),
            Some("vertical") => Some(image_edit::Flip::Vertical),
            _ => None,
        };
        let target = match format.as_deref() {
            Some("jpeg") => image_edit::Target::Jpeg,
            Some("png") => image_edit::Target::Png,
            _ => image_edit::Target::Keep,
        };
        image_edit::edit_picture(Path::new(&original), image_edit::Edit {
            crop, resize, rotate: rotate.unwrap_or(0) as i32, flip, target,
            quality: quality.unwrap_or(92),
        })
    })
    .await
    .map_err(|error| error.to_string());
    let answer = match outcome {
        Ok(Ok(outcome)) => {
            let target = outcome.path.display().to_string();
            changed_paths.push(PathBuf::from(&target));
            let saved = file_stat(&outcome.path);
            if cropping {
                // The crop is a different picture: the old row, its tags and its faces go, and the new file is added
                // afresh (a face may come back as a suggestion, never as a name it did not earn).
                let _ = shell.search.ask(json!({"op": "file_op", "kind": "delete",
                                                "items": [{"from": path.clone()}]})).await;
            } else {
                if outcome.converted {
                    // The same photo under a new name: the index row and the faces follow it, as a rename's do.
                    if let Ok(item) = crate::file_ops::move_item(&path, &outcome.path) {
                        let _ = shell.search.ask(json!({"op": "file_op", "kind": "move", "items": [item]})).await;
                    }
                }
                if let Some((size, mtime)) = saved {
                    let identity = crate::file_ops::identity(&outcome.path);
                    let _ = shell.search.ask(json!({
                        "op": "picture_changed", "path": target,
                        "size": size, "mtime": mtime,
                        "inode": identity.map(|(inode, _)| inode.to_string()),
                        "device": identity.map(|(_, device)| device.to_string()),
                        "before": {"width": outcome.before_width, "height": outcome.before_height},
                        "after": {"width": outcome.width, "height": outcome.height},
                        "rotate": rotate_degrees, "flip": flip_name,
                    })).await;
                }
            }
            Ok(json!({
                "path": target,
                "width": outcome.width, "height": outcome.height,
                "before": outcome.bytes_before, "after": outcome.bytes_after, "lossless": outcome.lossless,
                "converted": outcome.converted,
                "size": saved.map(|(size, _)| size), "mtime": saved.map(|(_, mtime)| mtime),
            }))
        }
        Ok(Err(error)) => Err(error),
        Err(error) => Err(error),
    };
    shell.picture_edit.store(false, Ordering::SeqCst);
    restart_index_scoped(&app, &shell, changed_paths);
    answer
}

/// How many edits the window can still undo: an empty stack must leave its button dark (it used to look available).
#[tauri::command]
fn undo_state() -> Value {
    json!({ "count": image_edit::undo_count() })
}

/// Puts the last edited picture back (Ctrl+Z in the window); `path` is null when there is nothing to undo. A turn,
/// flip or resize moves the faces back by the inverse geometry; a format conversion moves the row and the labels back
/// to the restored name. A crop is a new picture, so undo restores only its bytes: its tags and names were dropped when
/// it was made.
#[tauri::command]
async fn undo_image_edit(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    shell.picture_edit.store(true, Ordering::SeqCst);
    let _editing = PictureEdit(shell.clone());
    shell.index.stop();
    let result = tauri::async_runtime::spawn_blocking(image_edit::undo)
        .await
        .map_err(|error| error.to_string());
    let mut changed_paths = Vec::new();
    let answer = match result {
        Ok(Ok(Some(undone))) => {
            let path = undone.path.display().to_string();
            changed_paths.push(PathBuf::from(&path));
            let saved = file_stat(&undone.path);
            if undone.crop {
                // The restored file is the old picture again: the cropped row's tags/faces are gone, and the index
                // adds the restored one as a new file. A conversion's new name is the row that remains.
                let stale = undone.added.as_ref().map(|added| added.display().to_string()).unwrap_or_else(|| path.clone());
                changed_paths.push(PathBuf::from(&stale));
                let _ = shell.search.ask(json!({"op": "file_op", "kind": "delete",
                                                "items": [{"from": stale}]})).await;
            } else {
                if let Some(added) = &undone.added {
                    // The edited file is already in the Recycle Bin; the row only needs its size/date, which the undo
                    // entry kept, to follow the restored name without reading anything again.
                    changed_paths.push(added.clone());
                    let item = json!({"from": added.display().to_string(), "to": path,
                                      "size": undone.edited_size, "mtime": undone.edited_mtime});
                    let _ = shell.search.ask(json!({"op": "file_op", "kind": "move", "items": [item]})).await;
                }
                if let Some((size, mtime)) = saved {
                    let identity = crate::file_ops::identity(&undone.path);
                    let flip = match undone.flip {
                        Some(image_edit::Flip::Horizontal) => Some("horizontal"),
                        Some(image_edit::Flip::Vertical) => Some("vertical"),
                        None => None,
                    };
                    let _ = shell.search.ask(json!({
                        "op": "picture_changed", "path": path,
                        "size": size, "mtime": mtime,
                        "inode": identity.map(|(inode, _)| inode.to_string()),
                        "device": identity.map(|(_, device)| device.to_string()),
                        "before": {"width": undone.after_width, "height": undone.after_height},
                        "after": {"width": undone.before_width, "height": undone.before_height},
                        "rotate": (360 - undone.rotate).rem_euclid(360), "flip": flip,
                    })).await;
                }
            }
            let size = image::image_dimensions(&undone.path).ok();
            Ok(json!({
                "path": path,
                "width": size.map(|(width, _)| width), "height": size.map(|(_, height)| height),
                "size": saved.map(|(size, _)| size), "mtime": saved.map(|(_, mtime)| mtime),
            }))
        }
        Ok(Ok(None)) => Ok(json!({ "path": Value::Null, "width": Value::Null, "height": Value::Null })),
        Ok(Err(error)) => Err(error),
        Err(error) => Err(error),
    };
    shell.picture_edit.store(false, Ordering::SeqCst);
    restart_index_scoped(&app, &shell, changed_paths);
    answer
}

/// A file's size and modification time as the index and the face store keep them.
fn file_stat(path: &Path) -> Option<(i64, f64)> {
    let metadata = std::fs::metadata(path).ok()?;
    let mtime = metadata.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_secs_f64();
    Some((metadata.len() as i64, mtime))
}

/// Save Frame…: the helper renders the frame at `loc` at the video's own size (not the preview's 2048 px), and the
/// chosen path gets a copy. The dialog starts in the folder the last frame went to (`default_dir`, remembered by the
/// window), else beside the video.
#[tauri::command]
async fn save_frame(window: tauri::WebviewWindow, app: AppHandle, shell: State<'_, Arc<Shell>>, path: String,
                    loc: f64, kind: String, default_dir: Option<String>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    searched_file(&shell, &path)?;
    let reply = shell.search.ask(json!({"op": "render", "path": path, "kind": kind, "loc": loc, "full": true}))
        .await?;
    let frame = reply["image"].as_str().ok_or("the helper made no frame")?.to_string();
    let nearby = Path::new(&path).parent().map(|parent| parent.display().to_string());
    let start = default_dir.filter(|dir| Path::new(dir).is_dir()).or(nearby);
    let (sender, receiver) = tokio::sync::oneshot::channel();
    let dialog = app.dialog().file().set_parent(&window).set_title("Save Frame")
        .set_file_name(frame_name(Path::new(&path), loc)).add_filter("JPEG image", &["jpg"]);
    let dialog = match start { Some(dir) => dialog.set_directory(dir), None => dialog };
    dialog.save_file(move |chosen| {
        let _ = sender.send(chosen);
    });
    let Some(chosen) = receiver.await.map_err(|error| error.to_string())? else {
        return Ok(json!({ "saved": Value::Null }));
    };
    let mut target = chosen.into_path().map_err(|error| error.to_string())?;
    if target.extension().is_none() {
        target.set_extension("jpg");
    }
    std::fs::copy(&frame, &target).map_err(|error| format!("the frame couldn't be written: {error}"))?;
    Ok(json!({ "saved": target.display().to_string() }))
}

/// A result dragged out of the window (to a file manager, a mail, a chat) on Windows and the Mac: the system's own drag
/// of the file, with its thumbnail (`icon`, a picture already rendered) or DigUp's icon under the pointer, started while
/// the button is down. On Linux the page drags it itself (WebKit's drag starts from the press, as Wayland wants).
#[cfg(target_os = "linux")]
#[tauri::command]
fn drag_out() {}

#[cfg(not(target_os = "linux"))]
#[tauri::command]
fn drag_out(window: tauri::WebviewWindow, path: String, icon: Option<String>) -> Result<(), String> {
    let file = PathBuf::from(if cfg!(windows) { path.replace('/', "\\") } else { path });
    let image = match icon {
        Some(icon) => drag::Image::File(icon.into()),
        None => drag::Image::Raw(include_bytes!("../icons/128x128.png").to_vec()),
    };
    let source = window.clone();
    window
        .run_on_main_thread(move || {
            let started = drag::start_drag(&source, drag::DragItem::Files(vec![file]), image, |_, _| {},
                                           drag::Options::default());
            if let Err(error) = started {
                eprintln!("digup-shell: can't drag the file out: {error}");
            }
        })
        .map_err(|error| error.to_string())
}

/// The licenses of what DigUp ships (THIRD-PARTY-NOTICES.txt, which the packages put beside the app; dev builds
/// have none).
fn licenses_file(app: &AppHandle) -> Option<PathBuf> {
    let file = app.path().resource_dir().ok()?.join("THIRD-PARTY-NOTICES.txt");
    file.is_file().then_some(file)
}

/// Settings → Storage → Licenses: the notices, in the system's text viewer.
#[tauri::command]
fn open_licenses(app: AppHandle) -> Result<(), String> {
    let file = licenses_file(&app).ok_or("this build has no license notices")?;
    app.opener().open_path(file.display().to_string(), None::<&str>).map_err(|error| error.to_string())
}

/// Where a new version is downloaded from (Settings → General, the window's ⋯): DigUp Plus is released by hand, so the
/// page is opened instead of checking for and installing an update.
#[tauri::command]
fn open_releases(app: AppHandle) -> Result<(), String> {
    app.opener().open_url(RELEASES, None::<&str>).map_err(|error| error.to_string())
}

const RELEASES: &str = "https://github.com/Sucotasch/DigUpPlus/releases";

/// Shows a result in the file manager, selected.
#[tauri::command]
fn reveal(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String) -> Result<(), String> {
    if !showable_folder(&shell, &path) {
        return Err("this folder is not one DigUp shows".into());
    }
    hide_panel(app.clone());
    app.opener().reveal_item_in_dir(path).map_err(|error| error.to_string())
}

/// Settings → General → Total Commander, as both pages show it: the program to run (the choice there, or the install
/// the registry names), and whether a list opens in a new tab.
fn totalcmd_json(settings: &Settings) -> Value {    json!({
        "path": totalcmd::program(settings).map(|program| program.display().to_string()),
        "chosen": settings.totalcmd,
        "newTab": settings.totalcmd_new_tab.unwrap_or(true),
    })
}

/// Settings → General → Total Commander: the program picked by hand (a portable copy has no registry entry). The
/// window's buttons follow at once, without a restart.
#[tauri::command]
async fn pick_totalcmd(app: AppHandle, window: tauri::WebviewWindow, shell: State<'_, Arc<Shell>>)
    -> Result<Value, String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_parent(&window).set_title("Choose Total Commander's program")
        .add_filter("Total Commander", &["exe"])
        .pick_file(move |file| {
            let _ = sender.send(file);
        });
    let Some(file) = receiver.await.ok().flatten() else { return Ok(Value::Null) };
    let program = file.into_path().map_err(|error| error.to_string())?;
    let name = program.file_name().and_then(|name| name.to_str()).unwrap_or("").to_lowercase();
    if !name.starts_with("totalcmd") {
        return Err("That isn't Total Commander's program: choose totalcmd.exe or TOTALCMD64.EXE.".into());
    }
    let answer = {
        let mut settings = shell.settings.lock().unwrap();
        settings.totalcmd = program.display().to_string();
        let answer = totalcmd_json(&settings);
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        answer
    };
    let _ = app.emit("totalcmd", answer["path"].clone());
    Ok(answer)
}

/// Settings → General → Total Commander: a new tab for the list, or the panel in use.
#[tauri::command]
fn set_totalcmd_new_tab(shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.totalcmd_new_tab = Some(on);
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// Settings → Search → the look-alike groups the window draws, as the pages show it. An old 30–35% value has already
/// been rewritten to 27% by `Settings::load`, so this is always what is stored.
fn lookalike_json(settings: &Settings) -> Value {
    json!({
        "groups": settings.lookalike_groups.unwrap_or(true),
        "everywhere": settings.lookalike_everywhere.unwrap_or(false),
        "difference": settings.lookalike_difference.unwrap_or(6.0).clamp(0.0, 50.0),
        "videos": settings.lookalike_videos.unwrap_or(true),
        "videoDifference": settings.lookalike_video_difference.unwrap_or(22.0).clamp(0.0, 50.0),
    })
}

/// Settings → Search → look-alike groups: pictures on/off for Find similar, whether every search groups too, the
/// picture and video differences (percentages of the fingerprint bits), and duplicate videos on/off for the Video
/// chip. The window regroups at once (`lookalike`); the index isn't touched and no file is read again.
#[tauri::command]
fn set_lookalike(app: AppHandle, shell: State<'_, Arc<Shell>>, groups: bool, everywhere: bool, difference: f64,
                 videos: Option<bool>, video_difference: Option<f64>) -> Result<Value, String> {
    let difference = (difference.clamp(0.0, 50.0) * 10.0).round() / 10.0;
    let answer = {
        let mut settings = shell.settings.lock().unwrap();
        settings.lookalike_groups = Some(groups);
        settings.lookalike_everywhere = Some(everywhere);
        settings.lookalike_difference = Some(difference);
        if let Some(videos) = videos { settings.lookalike_videos = Some(videos); }
        if let Some(video_difference) = video_difference {
            settings.lookalike_video_difference = Some((video_difference.clamp(0.0, 50.0) * 10.0).round() / 10.0);
        }
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        lookalike_json(&settings)
    };
    let _ = app.emit("lookalike", answer.clone());
    if answer["videos"] == true { start_video_scan(&app); }
    Ok(answer)
}

/// The window's results in Total Commander's panel: one list file (a snapshot), then the program with `LOADLIST:`.
/// Files that are gone are left out, so the sheet can say how many of the results the panel can show.
#[tauri::command]
fn open_in_totalcmd(shell: State<'_, Arc<Shell>>, paths: Vec<String>) -> Result<Value, String> {
    let settings = shell.settings.lock().unwrap().clone();
    let program = totalcmd::program(&settings)
        .ok_or("Total Commander isn't found: choose its program in Settings → General.")?;
    let total = paths.len();
    let files = totalcmd::existing(&paths);
    if files.is_empty() {
        return Err(if total == 0 { "There's nothing to open.".to_string() }
                   else { "None of these files are there any more.".to_string() });
    }
    let folder = totalcmd::lists_folder(&shell.options)?;
    let list = totalcmd::write_list(&folder, &files)
        .map_err(|error| format!("can't write the list: {error}"))?;
    totalcmd::open(&program, &list, settings.totalcmd_new_tab.unwrap_or(true))
        .map_err(|error| format!("Total Commander didn't start: {error}"))?;
    Ok(json!({"opened": files.len(), "total": total, "capped": total > totalcmd::LIMIT}))
}

#[tauri::command]
fn hide_panel(app: AppHandle) {
    if let Some(panel) = panel_window(&app) {
        let _ = panel.hide();
    }
}

/// The panel grows to show results and shrinks back to its field.
#[tauri::command]
fn panel_height(app: AppHandle, height: f64) {
    if let Some(panel) = panel_window(&app) {
        let _ = panel.set_size(LogicalSize::new(PANEL_WIDTH, height.clamp(FIELD_HEIGHT, 640.0)));
    }
}

/// Where the page drew the panel in a window that fills the screen (wayland.rs): only there does it take the pointer.
#[tauri::command]
fn panel_area(app: AppHandle, x: f64, y: f64, width: f64, height: f64) {
    #[cfg(target_os = "linux")]
    if let Some(panel) = panel_window(&app) {
        let area = (x.floor() as i32, y.floor() as i32, width.ceil() as i32, height.ceil() as i32);
        wayland::set_area(&panel, area);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = (app, x, y, width, height);
}

/// Debug runs: the query the panel types in when it loads (with setup, it comes later as a "debug-query" event).
#[tauri::command]
fn debug_query(shell: State<'_, Arc<Shell>>) -> Option<String> {
    if shell.options.debug_setup {
        return None;
    }
    shell.options.debug_query.clone()
}

/// Debug runs: what the page showed for the debug query, printed (and the shell quits, if asked).
#[tauri::command]
fn debug_report(app: AppHandle, shell: State<'_, Arc<Shell>>, report: Value) {
    println!("{report}");
    if shell.options.debug_quit {
        quit(&app);
    }
}

// MARK: The window's commands

/// What the window shows besides results: the folders searched, the shortcut (none where the person has to add one),
/// indexing, and a search the panel handed over (taken once).
#[tauri::command]
fn window_info(shell: State<'_, Arc<Shell>>) -> Value {
    let search = shell.window_search.lock().unwrap().take();
    json!({
        "folders": shell.folders(),
        "hotkey": (shell.shortcut != Method::ByHand).then(|| shell.hotkey_text()),
        "state": shell.snapshot(),
        "search": search.map(|(query, kind)| json!({"query": query, "kind": kind})),
        "hasCode": !shell.code_folders().is_empty(),
        "imageTiers": settings::Settings::tier_profile(
            shell.settings.lock().unwrap().image_tiers.as_deref().unwrap_or("standard")),
        "lookalike": lookalike_json(&shell.settings.lock().unwrap()),
        "totalcmd": totalcmd_json(&shell.settings.lock().unwrap()),
        "debugQuery": shell.options.debug_window,
        "debugSettings": shell.options.debug_settings,
        "debugCopy": shell.options.debug_copy,
        "previewWidth": (*shell.preview_width.lock().unwrap())
            .or_else(|| shell.settings.lock().unwrap().window.as_ref().and_then(|place| place.side)),
    })
}

/// Indexing and the model, as the pages show them (also sent as "state" events when they change).
#[tauri::command]
fn app_state(shell: State<'_, Arc<Shell>>) -> Value {
    shell.snapshot()
}

/// The panel's search in the window, for a bigger look (Ctrl+O, "Show all…"); `kind` limits it to one group.
#[tauri::command]
fn open_window(app: AppHandle, shell: State<'_, Arc<Shell>>, query: String, kind: Option<String>) {
    hide_panel(app.clone());
    *shell.window_search.lock().unwrap() = Some((query, kind));
    later(&app, |app| {
        let _ = show_window(app);
    });
}

#[tauri::command]
fn open_settings(app: AppHandle) {
    later(&app, |app| {
        let _ = show_settings(app);
    });
}

/// The People window: groups of similar faces to name, and the people already named.
#[tauri::command]
fn open_people(app: AppHandle) {
    later(&app, |app| {
        let _ = show_people(app);
    });
}

/// Finding faces on or off. Turning it off keeps what was found and the names; "Delete face data" removes it.
#[tauri::command]
fn set_faces(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.faces = on;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    shell.index.stop();
    later(&app, run_index);
    Ok(())
}

/// Deletes `faces.sqlite` (faces, groups, names, the undo log) and turns finding faces off. Both helpers are ended
/// first: Windows will not delete a file that is open.
#[tauri::command]
fn delete_face_data(shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.faces = false;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    shell.index.stop();
    shell.search.stop();
    // The names also live in index.sqlite as `People/…` tags: clear them first, so "Delete face data" leaves no names.
    run_index_command(&shell, "faces", &["forget-tags".to_string()])
        .map_err(|error| format!("can't remove the face tags: {error}"))?;
    if let Some(index) = shell.index_folder() {
        for end in ["", "-wal", "-shm"] {
            let file = index.join(format!("faces.sqlite{end}"));
            if file.exists() {
                std::fs::remove_file(&file).map_err(|error| format!("can't delete {}: {error}", file.display()))?;
            }
        }
    }
    Ok(())
}

/// Settings → Add Folders…: the system picker comes first (one click, not "open a window and click again there"), and
/// the folders are shown in the setup window as chosen — with their rules and estimate — before indexing starts.
#[tauri::command]
async fn choose_folders(app: AppHandle, window: tauri::WebviewWindow, shell: State<'_, Arc<Shell>>)
    -> Result<(), String> {
    let picked = pick_folders(window, app.clone()).await;
    if picked.is_empty() {
        return Ok(());
    }
    if app.get_webview_window("setup").is_some() {
        // Already open: its page adds them as they come.
        let _ = app.emit_to("setup", "pending-folders", picked);
    } else {
        // A new window reads them as it starts (setup_info takes them once).
        *shell.pending_folders.lock().unwrap() = picked;
    }
    later(&app, |app| {
        let _ = show_setup(app);
    });
    Ok(())
}

#[tauri::command]
async fn index_now(app: AppHandle) -> Result<(), String> {
    // Stopping a running helper takes up to two seconds; off the main thread the window keeps painting meanwhile.
    tauri::async_runtime::spawn_blocking(move || start_index_now(&app))
        .await
        .map_err(|error| error.to_string())?
}

#[tauri::command]
fn quit_app(app: AppHandle) {
    quit(&app);
}

#[tauri::command]
fn pause_indexing(app: AppHandle, paused: bool) {
    set_paused(&app, paused);
}

/// Puts the window away without ending anything: DigUp Plus stays in the tray, indexing goes on.
#[tauri::command]
fn hide_window(window: tauri::WebviewWindow) {
    remember_place(&window);
    let _ = window.hide();
}

/// The window's page, at its size now (its inside, in logical pixels).
#[tauri::command]
fn window_resized(shell: State<'_, Arc<Shell>>, width: f64, height: f64) {
    *shell.window_inner.lock().unwrap() = Some((width, height));
}

/// The People window's page, at its size now (`window_resized`'s sibling: kept with its place when it closes).
#[tauri::command]
fn people_resized(shell: State<'_, Arc<Shell>>, width: f64, height: f64) {
    *shell.people_inner.lock().unwrap() = Some((width, height));
}

/// The preview pane's width after a drag of its divider (`window_resized`'s sibling: kept with the window's place).
#[tauri::command]
fn preview_resized(shell: State<'_, Arc<Shell>>, width: f64) {
    *shell.preview_width.lock().unwrap() = Some(width);
}

/// Ctrl+W in a window.
#[tauri::command]
fn close_window(window: tauri::WebviewWindow) {
    let _ = window.close();
}

/// Runs `work` on the main thread from its event loop, after whatever called this has returned. It's asked from another
/// thread: asked on the main thread, `run_on_main_thread` runs it at once, and a window made inside a page's command or
/// inside the message a second launch sends deadlocks WebView2 on Windows (a blank window and a frozen DigUp).
fn later(app: &AppHandle, work: impl FnOnce(&AppHandle) + Send + 'static) {
    let handle = app.clone();
    tauri::async_runtime::spawn(async move {
        let main = handle.clone();
        let _ = handle.run_on_main_thread(move || work(&main));
    });
}

/// The window, or setup while DigUp isn't set up (the tray's Open DigUp, a click on the tray icon, a second launch).
fn show_window_or_setup(app: &AppHandle) {
    later(app, |app| {
        let _ = if app.state::<Arc<Shell>>().is_set_up() { show_window(app) } else { show_setup(app) };
    });
}

fn main() {
    let options = match Options::from_args() {
        Ok(options) => options,
        Err(error) => {
            eprintln!("digup-shell: {error}");
            std::process::exit(2);
        }
    };
    // A desktop shortcut's `--toggle` while DigUp runs goes to it before this process starts GTK (hotkey.rs).
    #[cfg(target_os = "linux")]
    if options.toggle && hotkey::hand_over() {
        return;
    }
    // A portable copy keeps WebView2's cache and profile in its data folder as well (the runtime reads this before a
    // webview is made), so none of its own files land in %LOCALAPPDATA%.
    if let Some(data) = options.data_root() {
        let _ = std::fs::create_dir_all(&data);
        if std::env::var_os("WEBVIEW2_USER_DATA_FOLDER").is_none() {
            std::env::set_var("WEBVIEW2_USER_DATA_FOLDER", data.join("webview"));
        }
    }
    let app = tauri::Builder::default()
        // A second launch (DigUp opened again from the app grid or the Start menu) shows the window, as on the Mac; a
        // desktop shortcut's `--toggle` shows or hides the panel. The window is made once the second launch's message
        // has been answered: on Windows it comes as a message the other process waits on.
        .plugin(tauri_plugin_single_instance::init(|app, args, _| {
            if args.iter().any(|arg| arg == "--toggle") {
                toggle_panel(app)
            } else {
                show_window_or_setup(app);
            }
        }))
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        // The launch at login says so: DigUp then waits in the tray instead of showing its window.
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent, Some(vec!["--at-login"])))
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, _, event| {
                    if event.state == ShortcutState::Pressed {
                        toggle_panel(app);
                    }
                })
                .build(),
        )
        .setup(move |app| setup(app, options))
        .invoke_handler(tauri::generate_handler![
            ask, estimate, setup_info, pick_folders, apply_setup_folders, finish_setup, open_path, open_code, reveal, hide_panel, panel_height,
            panel_area, settings_info, set_open_at_login, set_center_panel, set_processor_only, set_confirm_move_copy,
            set_confirm_delete, set_include_datasets, hide_window, debug_query, debug_report, window_info, destination_conflicts, operation_confirmations,
            app_state, open_window, open_settings, open_people, set_faces, delete_face_data, choose_folders, index_now, quit_app, close_window, pause_indexing,
            remove_folder, set_skipped, set_skip_types, set_tag_types, set_root_rule, list_subfolders, set_search_settings, rescan_folder, reread_folder, repick_preview, repick_apply, forget_folder, set_index_hours, mcp_config, code_setup_info, set_code_folders, choose_code_folders,
            remove_code_folder, turn_off_code, set_code_editor, window_resized, people_resized, preview_resized, copy_file, copy_text,
            save_frame,
            extract_frames,
            rotate_image, undo_image_edit, undo_state, edit_picture,
            drag_out, set_hotkey, hold_hotkey,
            set_tray_click, open_licenses, open_releases, pick_totalcmd, set_totalcmd_new_tab, open_in_totalcmd,
            set_lookalike,
            file_operation, cancel_file_operation, pick_destination_folder,
            pick_model_folder, pick_model_files, model_folder_plan, model_folder_apply, download_model,
            model_check, model_import, delete_model_files, delete_old_model_files, model_manifest, engine_updates,
            setup_model_download, setup_model_use, setup_model_skip, setup_index_use, pick_index_folder, ask_confirm,
            index_folder_plan, index_folder_use, move_index
        ])
        .build(tauri::generate_context!())
        .expect("DigUp couldn't start");
    app.run(|app, event| match event {
        tauri::RunEvent::Exit => {
            image_edit::cleanup_own();   // the undo backups are copies of originals, and undo dies with the process
            stop_helpers(app);
            #[cfg(target_os = "linux")]
            if app.state::<Arc<Shell>>().shortcut == Method::Kde {
                hotkey::kde::stop();
            }
        }
        // Closing the last window isn't quitting: DigUp lives in the tray.
        tauri::RunEvent::ExitRequested { code: None, api, .. } => api.prevent_exit(),
        _ => {}
    });
}

fn setup(app: &mut tauri::App, options: Options) -> Result<(), Box<dyn std::error::Error>> {
    image_edit::cleanup();   // undo backups of instances that are gone (never a live one)
    #[cfg(target_os = "macos")]
    app.set_activation_policy(tauri::ActivationPolicy::Accessory); // the menu bar only, no Dock icon

    let handle = app.handle().clone();
    // A portable copy keeps its settings, logs, index and model in one folder of its own (options.rs, models.rs), never
    // in %APPDATA% or %LOCALAPPDATA%.
    let data_root = options.data_root();
    models::use_data_folder(data_root.clone());
    let logs = match &data_root {
        Some(root) => root.join("logs"),
        None => app.path().app_log_dir()?,
    };
    std::fs::create_dir_all(&logs)?;
    let settings_path = match (&options.settings, &data_root) {
        (Some(path), _) => path.clone(),
        (None, Some(root)) => root.join("settings.json"),
        (None, None) => app.path().app_config_dir()?.join("settings.json"),
    };
    let settings = Settings::load(&settings_path);
    let model_folder = models::resolve_models_folder(&options, &settings);
    let helper_env = helper_env_for(&settings, &model_folder);
    let roots: Vec<String> = if options.roots.is_empty() {
        settings.folders.clone()
    } else {
        options.roots.iter().map(|root| root.display().to_string()).collect()
    };
    let code_folders: Vec<String> = if options.code_roots.is_empty() {
        settings.code_folders.clone()
    } else {
        options.code_roots.iter().map(|root| root.display().to_string()).collect()
    };
    let mut search_args = vec!["search-service".to_string(), "--protocol".to_string(), HELPER_PROTOCOL.to_string()];
    if let Some(index) = options.index_folder(&settings) {
        search_args.extend(["--index".to_string(), index.display().to_string()]);
    }
    search_args.extend(folder_arguments(&settings, &code_folders));
    search_args.extend(roots);
    let search = SearchService::new(
        Launch {
            program: options.helper.clone(),
            args: search_args,
            env: helper_env,
            log: Some(logs.join("search.log")),
            background: false,   // it answers typing
        },
        {
            let app = handle.clone();
            move |event| search_event(&app, event)
        },
    );
    let index = IndexService::new({
        let app = handle.clone();
        move |event| index_event(&app, event)
    });
    let model = ModelDownload::new({
        let app = handle.clone();
        move |event| model_event(&app, event)
    });
    // Previews show files from the chosen folders (and the helper's renders, once it says where the index is).
    for root in &settings.folders {
        let _ = app.asset_protocol_scope().allow_directory(root, true);
    }
    for root in &options.roots {
        let _ = app.asset_protocol_scope().allow_directory(root, true);
    }
    let shell = Arc::new(Shell {
        options,
        settings: Mutex::new(settings),
        settings_path,
        shortcut: hotkey::method(),
        wayland: wayland::active(),
        panel_label: Mutex::new(PANEL),
        search,
        index,
        model,
        transfer: models::Transfer::default(),
        transfer_state: Mutex::new(json!({"state": "idle"})),
        models_busy: AtomicBool::new(false),
        index_busy: AtomicBool::new(false),
        picture_edit: AtomicBool::new(false),
        recheck: AtomicBool::new(false),
        index_move: Mutex::new(()),
        model_state: Mutex::new(json!({"state": "checking"})),
        watcher: Mutex::new(None),
        code_watcher: Mutex::new(None),
        status: Mutex::new(Status::default()),
        status_item: Mutex::new(None),
        index_item: Mutex::new(None),
        pause_item: Mutex::new(None),
        tray_look: Mutex::new(None),
        tray_host: Mutex::new(None),
        reloaded: Mutex::new(Instant::now()),
        last_watchdog_path: Mutex::default(),
        crashes: AtomicUsize::new(0),
        recent_reads: Mutex::new(Vec::new()),
        manual_indexing: AtomicBool::new(false),
        window_inner: Mutex::new(None),
        people_inner: Mutex::new(None),
        preview_width: Mutex::new(None),
        window_search: Mutex::new(None),
        pending_folders: Mutex::new(Vec::new()),
        debug_query_sent: AtomicBool::new(false),
        quitting: AtomicBool::new(false),
        measuring: AtomicBool::new(false),
        warm_first: AtomicBool::new(false),
        search_warm: AtomicBool::new(false),
        model_rerun: AtomicBool::new(false),
        estimating: AtomicUsize::new(0),
        prune: AtomicBool::new(false),
        video_scan: AtomicBool::new(false),
        logs,
    });
    app.manage(shell.clone());
    if shell.settings.lock().unwrap().delete_code_index {
        delete_code_index(&shell);
    }

    make_panel(&handle, shell.centers_panel())?;
    // No tray (a session without a taskbar, a Linux desktop without one): the hotkey and the panel still work.
    if let Err(error) = make_tray(&handle, &shell) {
        eprintln!("digup-shell: no tray icon: {error}");
    }
    match shell.shortcut {
        Method::Grab => {
            let hotkey = shell.hotkey();
            if let Err(error) = app.global_shortcut().register(hotkey.as_str()) {
                set_status(&handle, &format!("The shortcut {} is taken", shortcut_text(&hotkey)));
                eprintln!("digup-shell: can't use {hotkey} as the shortcut: {error}");
            }
        }
        // GNOME runs DigUp's custom shortcut (added at setup); its command follows DigUp when DigUp moves.
        #[cfg(target_os = "linux")]
        Method::Gnome if shell.is_set_up() && !shell.dev_run() => hotkey::gnome::refresh(&hotkey::toggle_command()),
        // KDE signals DigUp while it runs.
        #[cfg(target_os = "linux")]
        Method::Kde => {
            let pressed = handle.clone();
            if let Err(error) = hotkey::kde::listen(&shell.hotkey(), move || toggle_panel(&pressed)) {
                set_status(&handle, &format!("The shortcut couldn't be added to KDE's settings: {error}"));
                eprintln!("digup-shell: can't add the shortcut to KDE's: {error}");
            }
        }
        _ => {}
    }

    // The search service starts now (the first search is then quick). The model is checked as well, but a first launch
    // waits for setup's model step before fetching anything; indexing waits for both.
    // A window opened at start gets the search model warm before indexing takes the disk and the processor: a search
    // made during a long catch-up sync must answer at once, not wait behind the index helper's workers.
    let first = !shell.is_set_up();
    let opens_window = shell.options.debug_window.is_some()
        || (!first && !shell.options.at_login && shell.options.debug_query.is_none());
    if opens_window {
        shell.warm_first.store(true, Ordering::SeqCst);
    }
    let warm = shell.clone();
    let counted = handle.clone();
    tauri::async_runtime::spawn(async move {
        if let Ok(reply) = warm.search.ask(json!({"op": "status"})).await {
            // What's indexed already, before any index helper says (none runs while indexing is held or paused).
            {
                let mut status = warm.status.lock().unwrap();
                if status.files == 0 && reply["files"].is_u64() {
                    status.apply(&json!({"event": "counts", "files": reply["files"], "searchable": reply["searchable"],
                                         "pending": reply["pending"], "unfinished": reply["unfinished"]}));
                    if status.activity == status::Activity::Starting && (status.paused || status.held_until.is_some()) {
                        status.activity = status::Activity::Idle;
                    }
                }
            }
            changed(&counted);
        }
        if opens_window {
            let _ = warm.search.ask(json!({"op": "prewarm"})).await;
        }
    });
    // A first launch chooses the model (or skips it) in setup before anything is downloaded; an install that already
    // has both files goes on as before, with no download. Later starts always go through `start_model`.
    // Nothing is downloaded by itself, not even on a finished install: the files are 865 MB and the folder may just be
    // empty (a fresh portable copy, a moved disk). `start_model` only tidies up and measures when both files are there;
    // Settings and setup's own Download ask before fetching anything.
    let model_ready = models::complete(&shell.models_folder());
    if model_ready {
        start_model(&handle, &shell);
    } else {
        // Setup or Settings will ask where the model goes: say what's there now, and why the existing files can't be
        // used if there are some. The field starts as "checking", and with no check running the set-up page waits forever.
        let settings = shell.settings.lock().unwrap().clone();
        let state = incomplete_model_state(&shell.models_folder(), &settings);
        set_model_state(&handle, &shell, state);
    }
    if !shell.folders().is_empty() || !shell.code_folders().is_empty() {
        watch_folders(&handle);
    } else {
        changed(&handle);
    }
    // A first launch counts as set up from here on: it opens Settings, where the folders, the index and the model are
    // chosen, each on its own tab. There is no set-up wizard (a debug run still walks one: `--debug-setup`), and
    // nothing has to be chosen before DigUp is usable.
    if first {
        mark_set_up(&shell);
    }
    let options = &shell.options;
    if first && !options.toggle && !options.debug_setup {
        if let Err(error) = show_settings(&handle) {
            eprintln!("digup-shell: can't open the settings: {error}");
        }
    } else if options.toggle || options.debug_show && options.debug_window.is_none() {
        // Started by the shortcut (DigUp wasn't running): the panel comes up as it would have.
        show_panel(&handle);
    } else if options.debug_window.is_some()
        || !first && shell.is_set_up() && !options.at_login && options.debug_query.is_none() {
        // Opened by hand: a missing or incompatible model opens Storage with the explanation and the repair buttons;
        // otherwise the window, so opening DigUp never looks like nothing happened (at login it waits in the tray).
        let settings_first = !model_ready && !first && options.debug_window.is_none();
        let opened = if settings_first { show_settings_at(&handle, Some("storage")) } else { show_window(&handle) };
        if let Err(error) = opened {
            eprintln!("digup-shell: can't open the {}: {error}", if settings_first { "settings" } else { "window" });
        }
    }
    watch_hours(&handle);
    // The entry that opens DigUp at login is written again: it follows DigUp if it moved, and older ones didn't say
    // `--at-login`.
    if shell.opens_at_login() && app.autolaunch().is_enabled().unwrap_or(false) {
        if let Err(error) = app.autolaunch().enable() {
            eprintln!("digup-shell: can't renew opening at login: {error}");
        }
        #[cfg(target_os = "linux")]
        repair_login_entry(app);
    }
    Ok(())
}

/// After setup or a change of folders: the search service, the watcher and indexing follow the new folders.
fn apply_folders(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    shell.manual_indexing.store(false, Ordering::SeqCst);   // a folder change is a new ask
    shell.recheck.store(true, Ordering::SeqCst);            // rules can change without a folder date changing
    let folders = shell.folders();
    for folder in &folders {
        let _ = app.asset_protocol_scope().allow_directory(folder, true);
    }
    // The process running now is told by the request below; the next one — after the idle exit — has to start with
    // these folders, skipped types and rules too, or a folder added now disappears from search after that restart.
    shell.search.set_next_launch(shell.search_launch());
    let request = folders_request(&shell);
    let search = shell.clone();
    tauri::async_runtime::spawn(async move {
        let _ = search.search.ask(request).await;
    });
    watch_folders(app);
}

/// The search service's "folders": what it searches (without code folders, it closes the code index), and how far a
/// meaning match must stand out (`zgate`, per request unless a request overrides it).
fn folders_request(shell: &Shell) -> Value {
    let settings = shell.settings.lock().unwrap().clone();
    json!({"op": "folders", "roots": shell.folders(), "skipped": settings.skipped, "types": settings.skip_types,
           "code_roots": shell.code_folders(), "code_skipped": settings.code_skipped, "zgate": settings.gate()})
}

/// Watches the folders and code search's, and indexes them now when the model is in.
fn watch_folders(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let folders: Vec<PathBuf> = shell.folders().iter().map(PathBuf::from).collect();
    let code_folders: Vec<PathBuf> = shell.code_folders().iter().map(PathBuf::from).collect();
    let (skipped, code_skipped, types, shallow) = {
        let settings = shell.settings.lock().unwrap();
        (settings.skipped.iter().map(PathBuf::from).collect(), settings.code_skipped.iter().map(PathBuf::from).collect(),
         Some(settings.skip_types.clone()),
         settings.root_rules.iter().filter(|(_, rule)| rule.shallow).map(|(root, _)| PathBuf::from(root))
             .collect::<Vec<PathBuf>>())
    };
    let index = shell.index_folder();
    let watcher = (!folders.is_empty()).then(|| {
        let app = app.clone();
        FolderWatcher::start(&folders, &shallow, skipped, index.clone(), types, Duration::from_secs(2), Duration::MAX, move |paths| {
            // A move or delete already told the index; its echo mustn't start a rescan. Anything else reconciles the
            // folders the changes are in, not every chosen folder.
            if !echo::ours(paths) {
                index_changed(&app, paths);
            }
        })
    });
    // A watch the system refused (a network or exFAT disk) still syncs: every five minutes (watcher.rs), and the pages
    // say changes aren't watched.
    let watching = watcher.as_ref().is_none_or(|watcher| watcher.watching());
    *shell.watcher.lock().unwrap() = watcher;
    shell.status.lock().unwrap().watching = watching;
    *shell.code_watcher.lock().unwrap() = (!code_folders.is_empty()).then(|| {
        let app = app.clone();
        FolderWatcher::start(&code_folders, &[], code_skipped, index, None, Duration::from_secs(60), Duration::from_secs(600),
                             move |paths| code_changed(&app, paths))
    });
    changed(app);
    if !folders.is_empty() || !code_folders.is_empty() || shell.prune.load(Ordering::SeqCst) {
        run_index(app);
    }
}

/// Indexing may run: there's a model and a folder (from setup's folders step on), the speed check isn't running, and
/// indexing isn't paused or waiting for its hours.
fn may_index(shell: &Shell) -> bool {
    // Removing the last folder still needs a helper to prune the index, even without a model.
    !shell.index_busy.load(Ordering::SeqCst) && !shell.picture_edit.load(Ordering::SeqCst)
        && (shell.prune.load(Ordering::SeqCst)
            || ((!shell.folders().is_empty() || !shell.code_folders().is_empty()) && shell.model_ready()))
        && !shell.measuring.load(Ordering::SeqCst) && !shell.quitting.load(Ordering::SeqCst) && {
            let status = shell.status.lock().unwrap();
            !status.paused && status.held_until.is_none()
        }
}

/// Index Now: indexing at once, giving way to nothing — every thread for the next media read and no wait for an idle
/// machine (`helper::IndexService::index_now`). It runs while paused or outside the hours too, since the person asked;
/// the schedule and Pause apply again once this helper ends. That is `manual_indexing`, which also keeps the hours
/// watcher from stopping the run.
/// Reads missing video duplicate fingerprints in the background (when the video grouping setting is on), reporting
/// progress to the bottom status line/tray. Index Now and startup/idle call it; the window's Video view also starts
/// it through `visual_groups`, so a person never has to press a "Group the rest" link to enable grouping.
fn start_video_scan(app: &AppHandle) {
    let shell = app.try_state::<Arc<Shell>>().map(|state| state.inner().clone());
    let Some(shell) = shell else { return };
    if !shell.model_ready() || !shell.settings.lock().unwrap().lookalike_videos.unwrap_or(true) { return; }
    if shell.video_scan.swap(true, Ordering::SeqCst) { return; }
    let app = app.clone();
    std::thread::spawn(move || {
        loop {
            if shell.quitting.load(Ordering::SeqCst)
                || !shell.settings.lock().unwrap().lookalike_videos.unwrap_or(true) { break; }
            let reply = match tauri::async_runtime::block_on(
                shell.search.ask(json!({"op": "video_fingerprints", "scan": true}))) {
                Ok(reply) => reply,
                Err(_) => break,
            };
            let total = reply["total"].as_u64().unwrap_or(0);
            let done = reply["fingerprinted"].as_u64().unwrap_or(0);
            let pending = reply["pending"].as_u64().unwrap_or(0);
            let working = reply["working"].as_bool() == Some(true);
            {
                let mut status = shell.status.lock().unwrap();
                status.video_fingerprints_total = total;
                status.video_fingerprints_done = done;
                status.video_fingerprints_working = working;
            }
            changed(&app);
            if !working && pending == 0 { break; }
            std::thread::sleep(Duration::from_millis(700));
        }
        {
            let mut status = shell.status.lock().unwrap();
            status.video_fingerprints_working = false;
        }
        shell.video_scan.store(false, Ordering::SeqCst);
        changed(&app);
    });
}

fn start_index_now(app: &AppHandle) -> Result<(), String> {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.folders().is_empty() && shell.code_folders().is_empty() {
        return Err("Choose a folder first.".into());
    }
    if !shell.model_ready() {
        return Err("The model isn't in yet; indexing starts after it downloads.".into());
    }
    if shell.quitting.load(Ordering::SeqCst) {
        return Ok(());
    }
    if shell.measuring.load(Ordering::SeqCst) {
        return Err("This computer's speed is being checked; indexing starts right after.".into());
    }
    if shell.index_busy.load(Ordering::SeqCst) {
        return Err("The index is being moved; try again in a moment.".into());
    }
    if shell.picture_edit.load(Ordering::SeqCst) {
        return Err("A file operation is running; indexing starts when it ends.".into());
    }
    shell.manual_indexing.store(true, Ordering::SeqCst);
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    shell.index.index_now(&shell.index_launch_checking_all())
        .map_err(|error| format!("Indexing couldn't start: {error}"))?;
    // Index Now also fills the missing duplicate-video fingerprints (when that grouping setting is on).
    start_video_scan(app);
    // A half-minute hours tick can't cancel what was just started: this run is the ask, until it ends.
    shell.manual_indexing.store(true, Ordering::SeqCst);
    {
        let mut status = shell.status.lock().unwrap();
        status.paused = false;
        status.held_until = None;
    }
    changed(app);
    Ok(())
}

/// Has the index helper sync and index.
fn run_index(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if !may_index(&shell) {
        return;
    }
    if let Err(error) = shell.index.run(&shell.index_launch()) {
        set_status(app, &format!("Indexing couldn't start: {error}"));
    }
}

/// Restarts the index helper for just these paths, after the shell already changed their rows (a move, a delete, an
/// edit). A full sync is for a launch or a rescan, not for following one operation on a large library.
fn restart_index_scoped(app: &AppHandle, shell: &Arc<Shell>, paths: Vec<PathBuf>) {
    if paths.is_empty() {
        later(app, run_index);
        return;
    }
    let launch = shell.index_launch_scoped();
    later(app, move |app| {
        let shell = app.state::<Arc<Shell>>().inner().clone();
        if let Err(error) = shell.index.sync_paths(&launch, &paths) {
            set_status(app, &format!("Indexing couldn't start: {error}"));
        }
    });
}

/// Files changed in the folders: the helper reconciles only their folders, which a move or a save makes quick, where
/// walking every chosen folder would take as long as the whole index.
fn index_changed(app: &AppHandle, paths: &[PathBuf]) {
    let shell = app.state::<Arc<Shell>>();
    // A picture being written is not a change to reconcile now: its command tells the rows and the faces, then starts
    // the helper itself. Starting it here would read the half-described file first.
    if shell.picture_edit.load(Ordering::SeqCst) {
        return;
    }
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if !may_index(&shell) {
        return;
    }
    if let Err(error) = shell.index.sync_paths(&shell.index_launch(), paths) {
        set_status(app, &format!("Indexing couldn't start: {error}"));
    }
}

/// Code changed in code search's folders: the code index syncs just those folders.
fn code_changed(app: &AppHandle, paths: &[PathBuf]) {
    let shell = app.state::<Arc<Shell>>();
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if !may_index(&shell) {
        return;
    }
    if let Err(error) = shell.index.sync_code_paths(&shell.index_launch(), paths) {
        set_status(app, &format!("Indexing couldn't start: {error}"));
    }
}

/// Deletes the code index once code search is off (the helpers have let it go: the search service closes it when its
/// code folders go, an index helper without code folders never opens it). Tried for a while (Windows won't delete a
/// file still open), then at the next start.
fn delete_code_index(shell: &Arc<Shell>) {
    let shell = shell.clone();
    std::thread::spawn(move || {
        for _ in 0..30 {
            if !shell.code_folders().is_empty() {
                return;   // turned on again meanwhile
            }
            let files = shell.code_index_files();
            if files.iter().all(|file| std::fs::remove_file(file).is_ok() || !file.exists()) {
                let mut settings = shell.settings.lock().unwrap();
                if settings.delete_code_index {
                    settings.delete_code_index = false;
                    let _ = settings.save(&shell.settings_path);
                }
                return;
            }
            std::thread::sleep(Duration::from_secs(2));
        }
    });
}

fn stop_helpers(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    shell.transfer.stop();
    shell.model.stop();
    shell.index.stop();
    shell.search.stop();
}

/// Stops everything that may hold a model file open: a folder change or a delete needs the files to itself.
fn stop_model_helpers(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    shell.manual_indexing.store(false, Ordering::SeqCst);   // a model change ends an Index Now run
    shell.transfer.stop();
    shell.model.stop();
    shell.index.stop();
    shell.search.stop();
}

fn quit(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(WINDOW) {
        remember_place(&window);
    }
    if let Some(window) = app.get_webview_window("people") {
        remember_people(&window);
    }
    app.state::<Arc<Shell>>().quitting.store(true, Ordering::SeqCst);
    stop_helpers(app);
    app.exit(0);
}

// MARK: Windows

/// The panel's window, hidden: fitted to the panel, or filling the screen with the panel centered in it.
fn make_panel(app: &AppHandle, centered: bool) -> tauri::Result<()> {
    let (label, page) = if centered { (CENTERED_PANEL, "index.html?fills") } else { (PANEL, "index.html") };
    let panel = WebviewWindowBuilder::new(app, label, WebviewUrl::App(page.into()))
        .title("DigUp Plus")
        .inner_size(PANEL_WIDTH, FIELD_HEIGHT)
        .decorations(false)
        .transparent(true)
        // No system shadow: on Windows it draws a rectangular border around the window, which shows as square corners
        // and little triangles outside the panel's own rounded corners.
        .shadow(false)
        // GTK 3 makes a window that can't be resized at least 200 px tall when its content has no height of its own (a
        // web view's), so the field alone wouldn't fit; resizable, it takes the size asked for. It has no edges to drag.
        .resizable(cfg!(target_os = "linux"))
        .maximizable(false)
        .minimizable(false)
        .always_on_top(true)
        .visible_on_all_workspaces(true)
        .skip_taskbar(true)
        .visible(false)
        .build()?;
    #[cfg(target_os = "linux")]
    if centered {
        wayland::track(&panel);
    }
    *app.state::<Arc<Shell>>().panel_label.lock().unwrap() = label;
    let app = app.clone();
    panel.on_window_event(move |event| {
        // Like Spotlight: it steps away when you click elsewhere.
        if let WindowEvent::Focused(false) = event {
            if !app.state::<Arc<Shell>>().options.debug_show {
                hide_panel(app.clone());
            }
        }
    });
    Ok(())
}

fn panel_window(app: &AppHandle) -> Option<tauri::WebviewWindow> {
    let label = *app.state::<Arc<Shell>>().panel_label.lock().unwrap();
    app.get_webview_window(label)
}

/// Settings turned centering on or off: the panel's window is made the other way (a window can't change between the
/// two), then the old one goes.
fn remake_panel(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let old = panel_window(app);
    if old.as_ref().is_some_and(|panel| (panel.label() == CENTERED_PANEL) == shell.centers_panel()) {
        return;
    }
    if let Err(error) = make_panel(app, shell.centers_panel()) {
        eprintln!("digup-shell: can't make the panel: {error}");
        return;
    }
    if let Some(old) = old {
        let _ = old.destroy();
    }
}

fn show_panel(app: &AppHandle) {
    if !app.state::<Arc<Shell>>().is_set_up() {
        later(app, |app| {
            let _ = show_setup(app);
        });
        return;
    }
    let Some(panel) = panel_window(app) else { return };
    // On the screen with the pointer, centered, a fifth of the way down: the page puts it there in a window that fills
    // the screen (GTK keeps the window maximized while it's hidden). Elsewhere on Wayland the desktop places it.
    if panel.label() == CENTERED_PANEL {
        let _ = panel.maximize();
    } else if let Ok(pointer) = app.cursor_position() {
        if let Ok(Some(screen)) = app.monitor_from_point(pointer.x, pointer.y) {
            let width = (PANEL_WIDTH * screen.scale_factor()) as i32;
            let x = screen.position().x + (screen.size().width as i32 - width) / 2;
            let y = screen.position().y + (screen.size().height as f64 * 0.2) as i32;
            let _ = panel.set_position(PhysicalPosition::new(x, y));
        }
    }
    let _ = panel.show();
    let _ = panel.set_focus();
    let _ = panel.emit("panel-shown", ());
    if cfg!(debug_assertions) {
        println!("panel: shown");
    }
}

fn toggle_panel(app: &AppHandle) {
    match panel_window(app) {
        Some(panel) if panel.is_visible().unwrap_or(false) => hide_panel(app.clone()),
        _ => show_panel(app),
    }
}

/// The window: searches bigger than the panel (kind filters, a grid of pictures, the preview beside it), the home
/// DigUp opens to by hand, and its menu (Choose Folders, Index Now, Settings, Quit) where a desktop has no tray. It's
/// made when it opens and gone when it closes, so a closed window costs nothing. A search the panel hands over is in
/// `window_search`: a new window takes it as it loads, an open one is told.
fn show_people(app: &AppHandle) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("people") {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    let shell = app.state::<Arc<Shell>>().inner().clone();
    // Its size from the last time, while that's still usable; else 860 × 680, centered.
    let place = shell.settings.lock().unwrap().people.clone()
        .filter(|place| place.width >= 560.0 && place.height >= 420.0);
    let mut builder = WebviewWindowBuilder::new(app, "people", WebviewUrl::App("people.html".into()))
        .title("DigUp Plus People")
        .min_inner_size(560.0, 420.0);
    builder = match &place {
        Some(place) => builder.inner_size(place.width, place.height).maximized(place.maximized),
        None => builder.inner_size(860.0, 680.0),
    };
    let window = builder.center().build()?;
    let closing = window.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::CloseRequested { .. } = event {
            remember_people(&closing);
        }
    });
    Ok(())
}

/// Keeps the People window's size for the next time it opens; a maximized one keeps the size it comes back to.
fn remember_people(window: &tauri::WebviewWindow) {
    if !window.is_visible().unwrap_or(false) {
        return;
    }
    let shell = window.state::<Arc<Shell>>();
    let maximized = window.is_maximized().unwrap_or(false);
    let mut settings = shell.settings.lock().unwrap();
    let mut place = settings.people.clone().unwrap_or_default();
    place.maximized = maximized;
    if !maximized {
        let reported = *shell.people_inner.lock().unwrap();
        let measured = || window.inner_size().ok().zip(window.scale_factor().ok())
            .map(|(size, scale)| size.to_logical::<f64>(scale)).map(|size| (size.width, size.height));
        if let Some((width, height)) = reported.or_else(measured) {
            (place.width, place.height) = (width, height);
        }
    }
    settings.people = Some(place);
    let _ = settings.save(&shell.settings_path);
}

fn show_window(app: &AppHandle) -> tauri::Result<()> {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if let Some(window) = app.get_webview_window(WINDOW) {
        if let Some((query, kind)) = shell.window_search.lock().unwrap().take() {
            let _ = window.emit("window-search", json!({"query": query, "kind": kind}));
        }
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    // Debug runs look at it hidden: a window on screen takes the keyboard.
    let hidden = shell.options.debug_window.is_some() && !shell.options.debug_show;
    let mut builder = WebviewWindowBuilder::new(app, WINDOW, WebviewUrl::App("window.html".into()))
        .title("DigUp Plus")
        .min_inner_size(820.0, 520.0)
        .visible(false);
    // Where it was left, at the size it had, while that's still on a screen; else sized to this screen, centered.
    let place = shell.settings.lock().unwrap().window.clone().filter(|place| place.width >= 820.0 && place.height >= 520.0);
    let position = place.as_ref().and_then(|place| place.x.zip(place.y)).filter(|&(x, y)| {
        app.monitor_from_point(f64::from(x) + 40.0, f64::from(y) + 20.0).ok().flatten().is_some()
    });
    match &place {
        Some(place) => builder = builder.inner_size(place.width, place.height).maximized(place.maximized),
        None => {
            let (width, height) = window_size(app);
            builder = builder.inner_size(width, height);
        }
    }
    if position.is_none() {
        builder = builder.center();
    }
    let window = builder.build()?;
    if let Some((x, y)) = position {
        let _ = window.set_position(PhysicalPosition::new(x, y));
    }
    if !hidden {
        let _ = window.show();
        let _ = window.set_focus();
    }
    let closing = window.clone();
    let handle = app.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::CloseRequested { .. } = event {
            // The X quits DigUp Plus outright: no forgotten instances, no window that looks closed but isn't.
            // Esc and Ctrl+W are the put-away gestures (hide_window).
            remember_place(&closing);
            quit(&handle);
        }
    });
    Ok(())
}

/// Keeps the window's place as it closes (and as DigUp quits with it open), for the next time; not a hidden debug
/// run's.
fn remember_place(window: &tauri::WebviewWindow) {
    let shell = window.state::<Arc<Shell>>();
    if !window.is_visible().unwrap_or(false) {
        return;
    }
    let maximized = window.is_maximized().unwrap_or(false);
    let mut settings = shell.settings.lock().unwrap();
    let mut place = settings.window.clone().unwrap_or_default();
    place.maximized = maximized;
    // A maximized window keeps the size and place it comes back to.
    if !maximized {
        let reported = *shell.window_inner.lock().unwrap();
        let measured = || window.inner_size().ok().zip(window.scale_factor().ok())
            .map(|(size, scale)| size.to_logical::<f64>(scale)).map(|size| (size.width, size.height));
        if let Some((width, height)) = reported.or_else(measured) {
            (place.width, place.height) = (width, height);
        }
        if !shell.wayland {
            if let Ok(position) = window.outer_position() {
                (place.x, place.y) = (Some(position.x), Some(position.y));
            }
        }
    }
    place.side = *shell.preview_width.lock().unwrap();
    settings.window = Some(place);
    let _ = settings.save(&shell.settings_path);
}

/// The window's size: 1040 × 700, or less on a small screen (a laptop's 1366 × 768 at 125% has 1093 × 614 to show
/// it in), but never under its least, 820 × 520.
fn window_size(app: &AppHandle) -> (f64, f64) {
    let screen = app.cursor_position().ok().and_then(|pointer| app.monitor_from_point(pointer.x, pointer.y).ok().flatten())
        .or_else(|| app.primary_monitor().ok().flatten());
    let Some(screen) = screen else { return (1040.0, 700.0) };
    let area = screen.work_area().size.to_logical::<f64>(screen.scale_factor());
    ((area.width * 0.9).clamp(820.0, 1040.0), (area.height * 0.9).clamp(520.0, 700.0))
}

/// Code search's folders: setup's folder list for code, with Save.
fn show_code_folders(app: &AppHandle) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("code-folders") {
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    WebviewWindowBuilder::new(app, "code-folders", WebviewUrl::App("setup.html?code".into()))
        .title("Code Folders")
        .inner_size(720.0, 600.0)
        .resizable(false)
        .maximizable(false)
        .center()
        .build()?;
    Ok(())
}

/// The settings, written at the first launch: DigUp is usable without choosing anything, so a first run opens
/// Settings rather than a wizard, and every run after it is an ordinary one.
fn mark_set_up(shell: &Arc<Shell>) {
    let mut settings = shell.settings.lock().unwrap();
    if settings.set_up {
        return;
    }
    settings.set_up = true;
    if let Err(error) = settings.save(&shell.settings_path) {
        eprintln!("digup-shell: can't save the settings: {error}");
    }
}

/// The setup window (Choose Folders… and the code folder list in Settings, and a debug run's first launch).
fn show_setup(app: &AppHandle) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("setup") {
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    let hidden = app.state::<Arc<Shell>>().options.debug_setup;
    WebviewWindowBuilder::new(app, "setup", WebviewUrl::App("setup.html".into()))
        .title("Set Up DigUp Plus")
        .inner_size(720.0, 600.0)
        .resizable(false)
        .maximizable(false)
        .center()
        .visible(!hidden)
        .build()?;
    Ok(())
}

/// Settings: opening at login, centering the panel (where the desktop places windows), and where the shortcut is.
fn show_settings(app: &AppHandle) -> tauri::Result<()> {
    show_settings_at(app, None)
}

/// Opens Settings on `tab` (`storage` when the model files need attention); an open Settings window is raised as it is.
fn show_settings_at(app: &AppHandle, tab: Option<&str>) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("settings") {
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    let options = &app.state::<Arc<Shell>>().options;
    let url = tab.map(|tab| format!("settings.html?tab={tab}"))
        .unwrap_or_else(|| "settings.html".into());
    let window = WebviewWindowBuilder::new(app, "settings", WebviewUrl::App(url.into()))
        .title("DigUp Plus Settings")
        .inner_size(660.0, 620.0)
        .resizable(false)
        .maximizable(false)
        .center()
        .visible(!options.debug_settings || options.debug_show)
        .build()?;
    // Closing the settings — Done or the window's X — leaves the person with DigUp Plus itself: its window comes up. A
    // first launch opens the settings, and a tray icon alone would look like nothing had happened. (The window is made
    // after this event has been answered: made inside it, WebView2 deadlocks on Windows.)
    let handle = app.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::CloseRequested { .. } = event {
            later(&handle, |app| {
                let _ = show_window(app);
            });
        }
    });
    Ok(())
}

/// What the Settings window shows.
#[tauri::command]
fn settings_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Value {
    let settings = shell.settings.lock().unwrap().clone();
    json!({
        "openAtLogin": shell.opens_at_login() && app.autolaunch().is_enabled().unwrap_or(false),
        "canOpenAtLogin": shell.opens_at_login(),
        "centered": shell.settings.lock().unwrap().center_panel,
        "processorOnly": settings.processor_only,
        "faces": settings.faces,
        "confirmMoveCopy": !settings.confirm_move_copy_off,
        "confirmDelete": !settings.confirm_delete_off,
        "includeDatasets": settings.include_datasets,
        // Windows' tray reports clicks (Linux's open the menu, a Mac's too).
        "canChooseTrayClick": cfg!(windows),
        "trayClick": if settings.tray_click == "panel" { "panel" } else { "window" },
        "canCenter": shell.wayland,
        "hotkey": shell.hotkey_text(),
        "shortcut": {"method": shell.shortcut.name(), "command": hotkey::toggle_command()},
        "folders": shell.folders(),
        "storedFolders": settings.folders,
        "skipped": settings.skipped,
        "skipTypes": settings.skip_types,
        "tagTypes": settings.tag_types,
        "rootRules": settings.root_rules,
        "zgate": settings.gate(),
        "imageTiers": Settings::tier_profile(settings.image_tiers.as_deref().unwrap_or("standard")),
        "lookalike": lookalike_json(&settings),
        "totalcmd": totalcmd_json(&settings),
        "indexHours": {"on": settings.index_hours_on, "start": settings.index_hours.start, "end": settings.index_hours.end},
        "storage": storage(&shell),
        "transfer": shell.transfer_state.lock().unwrap().clone(),
        "code": {
            "folders": shell.code_folders(),
            "skipped": settings.code_skipped,
            "editor": if settings.code_editor == "default" { "default" } else {
                editors::chosen(&settings.code_editor).map(|(editor, _)| editor.id).unwrap_or("default")
            },
            "editors": editors::installed().iter().map(|(editor, _)| json!({"id": editor.id, "name": editor.name}))
                .collect::<Vec<_>>(),
        },
        "state": shell.snapshot(),
        "version": app.package_info().version.to_string(),
        "licenses": licenses_file(&app).is_some(),
        "debug": shell.options.debug_settings,
    })
}

/// Where the model and the index are, how big the index is on disk (its database and write-ahead log), and the model
/// files as they are now.
fn storage(shell: &Shell) -> Value {
    let index = shell.index_folder();
    let size = |name: &str| -> u64 {
        let Some(index) = &index else { return 0 };
        ["", "-wal", "-shm"].iter().filter_map(|end| std::fs::metadata(index.join(format!("{name}{end}"))).ok()).map(|file| file.len()).sum()
    };
    let mut storage = models::info(shell);
    storage["index"] = json!(index.as_ref().map(|folder| folder.display().to_string()));
    storage["data"] = json!(shell.options.data_root().map(|folder| folder.display().to_string()));
    storage["indexBytes"] = json!(size("index.sqlite"));
    storage["codeBytes"] = json!(size("code.sqlite"));
    storage
}

// MARK: The index folder

/// What moving the index to `target` would mean (fast): its size, free space, and a reason it can't be used.
#[tauri::command]
fn index_folder_plan(shell: State<'_, Arc<Shell>>, target: String) -> Value {
    let current = shell.index_folder().unwrap_or_default();
    let target = PathBuf::from(target);
    if shell.options.index.is_some() {
        return json!({
            "kind": "invalid", "current": current.display().to_string(), "target": target.display().to_string(),
            "bytes": index_folder::bytes(&current), "free": null, "problem": FIXED_INDEX,
        });
    }
    index_folder::plan(&current, &target)
}

/// A dev or checked run named the index folder on its command line; Settings can't change what that run uses.
const FIXED_INDEX: &str = "DigUp was started with a fixed index folder (--index). Start it without that argument to move the index.";

/// The shell and its helpers speak one JSON-line protocol; this number moves whenever a release changes what the
/// helpers accept or reply. Pinned on the helper's side too (`Sources/digup/HelperProtocol.swift`): every spawn
/// carries `--protocol`, so a shell-only update paired with a helper from another generation is refused by the
/// helper itself instead of misparsing its replies.
const HELPER_PROTOCOL: u32 = 2;

/// Clears `index_busy` when the index work that set it ends, however it ends.
struct Busy<'a>(&'a AtomicBool);
impl Drop for Busy<'_> {
    fn drop(&mut self) { self.0.store(false, Ordering::SeqCst); }
}

/// Settings → Storage → Move Index Folder…: stops the helpers that hold the databases, copies the index to `target`,
/// checks that it opens, saves the choice, and only then removes the old files. A failure leaves the old index in use.
#[tauri::command]
async fn move_index(app: AppHandle, shell: State<'_, Arc<Shell>>, target: String)
    -> Result<Value, String> {
    let shell = shell.inner().clone();
    let target = PathBuf::from(target);
    tauri::async_runtime::spawn_blocking(move || move_index_folder(&app, &shell, target))
        .await.map_err(|error| format!("the index move stopped: {error}"))?
}

fn move_index_folder(app: &AppHandle, shell: &Arc<Shell>, target: PathBuf) -> Result<Value, String> {
    // The watchers go back up however this ends, after the lock and the busy flag are clear (watch_folders starts
    // indexing at once, which must see the folder as it is now).
    struct RestoreWatchers(Option<AppHandle>);
    impl Drop for RestoreWatchers {
        fn drop(&mut self) {
            if let Some(app) = self.0.take() {
                watch_folders(&app);
            }
        }
    }
    let mut restore = RestoreWatchers(None);
    // A helper start and this move take turns: neither can put a database in the copy's way.
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if shell.index_busy.swap(true, Ordering::SeqCst) {
        return Err("The index is already being moved.".into());
    }
    let _busy = Busy(&shell.index_busy);
    if shell.measuring.load(Ordering::SeqCst) {
        return Err("The speed check is running; try again in a few seconds.".into());
    }
    if shell.options.index.is_some() {
        return Err(FIXED_INDEX.into());
    }
    let Some(current) = shell.index_folder() else {
        return Err("There is no index folder to move.".into());
    };
    let plan = index_folder::plan(&current, &target);
    match plan["kind"].as_str().unwrap_or_default() {
        "same" => return Ok(json!({"target": target.display().to_string(), "same": true, "cleanup": true})),
        "move" => {}
        _ => return Err(plan["problem"].as_str().unwrap_or("That folder can't take the index.").to_string()),
    }

    // The databases have to be closed before they are copied; the watchers mustn't ask for a sync meanwhile.
    *shell.watcher.lock().unwrap() = None;
    *shell.code_watcher.lock().unwrap() = None;
    restore.0 = Some(app.clone());
    shell.index.stop();
    let _suspended = shell.search.suspend();
    let had_index = !index_folder::data_files(&current).is_empty();
    // The destination stays "empty" while the copy runs (the files land under temporary names): the settings page
    // gets the running total, so the move doesn't look stuck on a big index.
    let total = index_folder::bytes(&current);
    let progress = |done: u64| {
        let _ = app.emit("index-move", json!({"bytes": done, "total": total}));
    };
    let copied = index_folder::copy_to(&current, &target, Some(&progress))?;
    if had_index {
        if let Err(error) = index_opens(shell, &target) {
            let _ = index_folder::cleanup(&target);
            return Err(format!("The copied index couldn't be opened: {error}"));
        }
    }
    let saved = {
        let mut settings = shell.settings.lock().unwrap();
        let previous = settings.index_folder.clone();
        settings.index_folder = Some(target.display().to_string());
        let saved = settings.save(&shell.settings_path);
        if saved.is_err() {
            settings.index_folder = previous;   // still the old folder: don't point this run at an empty one
        }
        saved
    };
    if let Err(error) = saved {
        let _ = index_folder::cleanup(&target);
        return Err(format!("can't save the index folder: {error}"));
    }
    shell.search.set_launch(shell.search_launch());
    let left = index_folder::cleanup(&current);
    Ok(json!({
        "target": target.display().to_string(), "bytes": copied, "cleanup": left.is_empty(),
        "left": left.iter().map(|path| path.display().to_string()).collect::<Vec<_>>(),
    }))
}

/// Opens the copied databases with `digup status` before they become the ones in use (the code index too, when it
/// was copied).
fn index_opens(shell: &Arc<Shell>, folder: &Path) -> Result<(), String> {
    let mut checks = vec![false];
    if folder.join("code.sqlite").is_file() {
        checks.push(true);
    }
    for code in checks {
        let mut command = std::process::Command::new(&shell.options.helper);
        command.args(["--protocol".to_string(), HELPER_PROTOCOL.to_string(), "status".to_string(),
                      "--index".to_string(), folder.display().to_string()]);
        if code {
            command.arg("--code");
        }
        command.envs(shell.helper_env());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        let output = command.output().map_err(|error| format!("can't run the helper: {error}"))?;
        if output.status.success() {
            continue;
        }
        let (stderr, stdout) = (String::from_utf8_lossy(&output.stderr), String::from_utf8_lossy(&output.stdout));
        let message = stderr.lines().chain(stdout.lines())
            .find(|line| !line.trim().is_empty()).unwrap_or("the index didn't open");
        let which = if code { "code index" } else { "index" };
        return Err(format!("{which}: {message}"));
    }
    Ok(())
}

// MARK: The model folder

/// A transfer's JSON lines as Settings sees them, apart from the active model's own state: progress doesn't replace
/// "Downloaded", and a failed copy doesn't make the working model look broken.
fn transfer_event(app: &AppHandle, event: &Value) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let state = match event["event"].as_str().unwrap_or_default() {
        "file" if event["present"].is_boolean() => json!({"state": "verifying", "name": event["name"],
                                                          "ok": event["ok"], "problem": event["problem"]}),
        "file" => json!({"state": "working", "name": event["name"], "from": event["from"]}),
        "progress" => json!({"state": "working", "name": event["name"], "bytes": event["bytes"],
                             "total": event["total"], "allBytes": event["all_bytes"], "allTotal": event["all_total"]}),
        "verifying" => json!({"state": "verifying", "name": event["name"]}),
        "waiting" => json!({"state": "waiting"}),
        "retry" => json!({"state": "working", "problem": event["message"]}),
        // The helper is through with its part; the operation then verifies and switches, and only its end is `done`
        // (a helper's done would let Settings re-enable the buttons while the model is still being put in place).
        "done" => json!({"state": "verifying", "folder": event["folder"], "ok": event["ok"]}),
        "error" => json!({"state": "failed", "message": event["message"]}),
        _ => return,
    };
    *shell.transfer_state.lock().unwrap() = state.clone();
    let _ = app.emit("model-transfer", state);
}

fn set_transfer_state(app: &AppHandle, shell: &Arc<Shell>, state: Value) {
    *shell.transfer_state.lock().unwrap() = state.clone();
    let _ = app.emit("model-transfer", state);
}

/// `model-verify` for a folder: whether every file is right, and what it said about each.
fn verify_folder(app: Option<&AppHandle>, shell: &Arc<Shell>, folder: &Path, announce: bool)
    -> Result<(bool, Vec<Value>), String> {
    let mut files = Vec::new();
    let app = app.cloned();
    let last = shell.transfer.run(shell.model_verify_launch(folder), |event| {
        if event["event"] == "file" {
            files.push(event.clone());
        }
        if announce {
            if let Some(app) = &app {
                transfer_event(app, &event);
            }
        }
    })?;
    Ok((last["ok"] == true, files))
}

/// Why verification failed, naming the file: for a message a person can act on.
fn verify_problem(folder: &Path, files: &[Value]) -> String {
    for file in files {
        if file["ok"] != true {
            let name = file["name"].as_str().unwrap_or("a model file");
            let problem = file["problem"].as_str().unwrap_or("not usable");
            return format!("{}: {problem}", folder.join(name).display());
        }
    }
    format!("The model files in {} aren't usable.", folder.display())
}

/// Makes `target` the model folder: helpers stopped, the choice saved, the search service relaunched with the new
/// environment, and indexing (after the speed check) on the verified files. `cleanup`: the folder a move came from,
/// deleted once the new files are ready.
fn activate_model(app: &AppHandle, shell: &Arc<Shell>, target: &Path, cleanup: Option<String>)
    -> Result<(), String> {
    if !models::complete(target) {
        return Err(format!("The model files in {} aren't all there.", target.display()));
    }
    stop_model_helpers(app);
    let volume = models::volume_id(target);
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.models_folder = Some(target.display().to_string());
        settings.models_volume = volume;
        settings.model_removed = false;
        if let Some(cleanup) = cleanup {
            settings.model_cleanup = (!models::same_path(Path::new(&cleanup), target)).then_some(cleanup);
        }
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    shell.search.set_launch(shell.search_launch());
    set_model_state(app, shell, json!({"state": "checking", "folder": target.display().to_string()}));
    set_model_state(app, shell, json!({"state": "ready", "folder": target.display().to_string()}));
    let _ = app.emit("model-files", json!({"folder": target.display().to_string()}));
    cleanup_old(app);
    measure_then_index(app);
    Ok(())
}

/// The work behind `model_folder_apply`, on its own thread: copy or download while the old model keeps working, verify,
/// then switch.
fn apply_model_folder(app: &AppHandle, shell: &Arc<Shell>, target: &Path, action: &str) -> Result<(), String> {
    let current = shell.models_folder();
    if models::same_path(target, &current) {
        let (ok, files) = verify_folder(Some(app), shell, target, true)?;
        if !ok {
            return Err(verify_problem(target, &files));
        }
        clear_model_removed(shell);
        remember_models_volume(shell);
        set_model_state(app, shell, json!({"state": "ready", "folder": target.display().to_string()}));
        return Ok(());
    }
    match action {
        "use" => {
            let (ok, files) = verify_folder(Some(app), shell, target, true)?;
            if !ok {
                return Err(verify_problem(target, &files));
            }
            activate_model(app, shell, target, None)
        }
        "download" => {
            std::fs::create_dir_all(target)
                .map_err(|error| format!("Can't make {}: {error}", target.display()))?;
            shell.transfer.run(shell.download_launch_to(target, false, "model-transfer.log"), |event| {
                transfer_event(app, &event);
            })?;
            let (ok, files) = verify_folder(Some(app), shell, target, true)?;
            if !ok {
                return Err(verify_problem(target, &files));
            }
            activate_model(app, shell, target, None)
        }
        "move" => {
            if !models::complete(&current) {
                return Err("The model files now aren't all there, so they can't be moved.".into());
            }
            std::fs::create_dir_all(target)
                .map_err(|error| format!("Can't make {}: {error}", target.display()))?;
            let files: Vec<String> = models::MODEL_FILES.iter()
                .map(|name| current.join(name).display().to_string()).collect();
            shell.transfer.run(shell.model_import_launch(target, &files), |event| {
                transfer_event(app, &event);
            })?;
            let (ok, files) = verify_folder(Some(app), shell, target, true)?;
            if !ok {
                return Err(verify_problem(target, &files));
            }
            activate_model(app, shell, target, Some(current.display().to_string()))
        }
        _ => Err(format!("not a model folder action: {action}")),
    }
}

/// Picks the folder a ready index is in (none when the picker is cancelled).
#[tauri::command]
async fn pick_index_folder(window: tauri::WebviewWindow, app: AppHandle) -> Option<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_parent(&window).set_title("Choose the Index Folder").pick_folder(move |folder| {
        let _ = sender.send(folder);
    });
    receiver.await.ok().flatten().and_then(|folder| folder.into_path().ok())
        .map(|path| path.display().to_string())
}

/// Setup: an index that's already there (or an empty folder to start a new one in). The choice is saved and the helpers
/// point at it from their next start; nothing is copied and nothing is indexed.
#[tauri::command]
fn setup_index_use(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<Value, String> {
    use_index_folder(&app, &shell.inner().clone(), &folder)
}

/// Settings → Storage → Use Existing Index…: the index in that folder — the person's own, from an older install or
/// another copy of DigUp Plus — is used where it is. Nothing is copied, and the helpers come back on it at once, so
/// search and indexing work on it from now on (an empty folder keeps a new index instead). The two `stop()` waits run
/// off the window's thread, so the settings stay responsive while they run.
#[tauri::command]
async fn index_folder_use(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<Value, String> {
    let shell = shell.inner().clone();
    let worker = app.clone();
    let result = tauri::async_runtime::spawn_blocking(move || use_index_folder(&worker, &shell, &folder))
        .await
        .map_err(|error| format!("the index switch stopped: {error}"))??;
    apply_folders(&app);   // the helpers start again on the folder that was just chosen
    Ok(result)
}

/// Which manifest roots have a chosen folder that is the same collection moved: a `repick` preview by relative paths
/// and size/date, accepted only when at least 90% of the rows match. One chosen folder binds to one root. Missing or
/// unreadable roots stay missing; they do not block the other roots.
fn bind_candidates(shell: &Shell, target: &Path, roots: &[String], chosen: &[String]) -> Vec<(String, String)> {
    fn enough(rows: u64, matched: u64) -> bool {
        rows > 0 && matched.saturating_mul(10) >= rows.saturating_mul(9)
    }
    let mut used = vec![false; chosen.len()];
    for (index, folder) in chosen.iter().enumerate() {
        if roots.iter().any(|root| models::same_path(Path::new(folder), Path::new(root))) {
            used[index] = true;
        }
    }
    let mut pairs: Vec<(u64, usize, usize)> = Vec::new();
    for (rootIndex, root) in roots.iter().enumerate() {
        if chosen.iter().any(|folder| models::same_path(Path::new(folder), Path::new(root))) { continue; }
        for (folderIndex, folder) in chosen.iter().enumerate() {
            if used[folderIndex] { continue; }
            let args = ["--from".to_string(), root.clone(), "--to".to_string(), folder.clone()];
            let Ok(reply) = run_index_command_at(shell, target, "repick", &args) else { continue };
            let rows = reply["rows"].as_u64().unwrap_or(0);
            let matched = reply["matched"].as_u64().unwrap_or(0);
            if rows > 0 && enough(rows, matched) {
                pairs.push((matched, rootIndex, folderIndex));
            }
        }
    }
    pairs.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
    let mut rootUsed = vec![false; roots.len()];
    let mut bound = Vec::new();
    for (_, rootIndex, folderIndex) in pairs {
        if rootUsed[rootIndex] || used[folderIndex] { continue; }
        rootUsed[rootIndex] = true;
        used[folderIndex] = true;
        bound.push((roots[rootIndex].clone(), chosen[folderIndex].clone()));
    }
    bound
}

/// The index in `folder` becomes the one DigUp Plus uses: one transaction under `index_move`, the same lock a move
/// holds for its whole copy. A move and this switch take turns, so neither stops the helpers or saves while the other
/// is mid-way, and a helper start (which checks the flag) can't come back on the old folder in between. The choice is
/// validated before anything stops, and a failed save leaves the previous folder in place; nothing is copied, and a
/// folder without an index in it starts a new one.
fn use_index_folder(app: &AppHandle, shell: &Arc<Shell>, folder: &str) -> Result<Value, String> {
    if shell.options.index.is_some() {
        return Err("This run was started with --index; restart DigUp Plus without it to choose the index.".into());
    }
    let folder = folder.trim();
    if folder.is_empty() {
        return Err("Choose the folder with the index.".into());
    }
    let target = PathBuf::from(folder);
    if !target.is_dir() {
        return Err("That folder doesn't exist.".into());
    }
    let existing = target.join("index.sqlite").is_file();
    if !existing {
        let empty = std::fs::read_dir(&target).map(|mut entries| entries.next().is_none()).unwrap_or(false);
        if !empty {
            return Err("That folder has no index.sqlite in it. Choose the folder DigUp Plus indexed into, or an empty one."
                .into());
        }
    }
    // The bundle's own roots: read before anything switches. It is a warning, not a refusal: a folder can be on a new
    // drive letter, and Re-pick is the explicit way to bind it.
    let manifest = index_folder::manifest(&target);
    let chosen = shell.folders();
    let (missing, extra): (Vec<String>, Vec<String>) = manifest.as_ref()
        .map(|value| index_folder::manifest_mismatch(value, &chosen))
        .unwrap_or_default();
    let roots: Vec<String> = manifest.as_ref()
        .and_then(|value| value.get("roots"))
        .and_then(|value| value.as_array())
        .map(|values| values.iter().filter_map(|value| value.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    let same_index = shell.index_folder()
        .is_some_and(|current| models::same_path(&current, &target));
    let bindings = if existing && !same_index && !roots.is_empty() {
        bind_candidates(shell, &target, &roots, &chosen)
    } else { Vec::new() };
    // The check runs before anything stops: a foreign, truncated or newer index is refused while the old one is
    // still in use, and the error is the helper's own words rather than a search that fails later.
    if existing {
        if let Err(error) = index_opens(shell, &target) {
            return Err(format!("The index in that folder didn't open: {error}"));
        }
    }
    let _moving = shell.index_move.lock().unwrap_or_else(|error| error.into_inner());
    if shell.index_busy.swap(true, Ordering::SeqCst) {
        return Err("The index is already being moved.".into());
    }
    let _busy = Busy(&shell.index_busy);
    // No waiting for the speed check: this only writes a path, and it may run for minutes (it waits for folder
    // estimates and for the machine to be quiet). The helpers are stopped here; the next ones read the new path.
    shell.index.stop();
    let _suspended = shell.search.suspend();
    let mut applied: Vec<(String, String)> = Vec::new();
    for (from, to) in &bindings {
        let args = ["--from".to_string(), from.clone(), "--to".to_string(), to.clone(), "--apply".to_string()];
        match run_index_command_at(shell, &target, "repick", &args) {
            Ok(_) => applied.push((from.clone(), to.clone())),
            Err(error) => {
                for (old, new) in applied.iter().rev() {
                    let back = ["--from".to_string(), new.clone(), "--to".to_string(), old.clone(),
                                "--apply".to_string()];
                    let _ = run_index_command_at(shell, &target, "repick", &back);
                }
                return Err(format!("can't bind the index to {to}: {error}"));
            }
        }
    }
    let saved = {
        let mut settings = shell.settings.lock().unwrap();
        let previous = settings.index_folder.clone();
        settings.index_folder = Some(target.display().to_string());
        let saved = settings.save(&shell.settings_path);
        if saved.is_err() {
            settings.index_folder = previous;   // the file and the memory must agree: the next helper reads the file
        }
        saved
    };
    if let Err(error) = saved {
        for (old, new) in applied.iter().rev() {
            let back = ["--from".to_string(), new.clone(), "--to".to_string(), old.clone(), "--apply".to_string()];
            let _ = run_index_command_at(shell, &target, "repick", &back);
        }
        return Err(format!("can't save the settings: {error}"));
    }
    if !applied.is_empty() {
        if let Some(id) = manifest.as_ref().and_then(|value| value.get("collectionId")).and_then(|value| value.as_str()) {
            let _ = index_folder::write_manifest(&target, &chosen, id);
        }
    }
    shell.search.set_launch(shell.search_launch());
    let _ = app.asset_protocol_scope().allow_directory(target.join("previews"), false);
    Ok(json!({"index": target.display().to_string(), "existing": existing, "manifest": manifest,
              "missing": missing, "extra": extra,
              "bound": applied.iter().map(|(from, to)| json!({"from": from, "to": to})).collect::<Vec<_>>()}))
}

/// Picks the folder the model should live in (none when the picker is cancelled).
#[tauri::command]
async fn pick_model_folder(window: tauri::WebviewWindow, app: AppHandle) -> Option<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_parent(&window).set_title("Choose the Model Folder").pick_folder(move |folder| {
        let _ = sender.send(folder);
    });
    receiver.await.ok().flatten().and_then(|folder| folder.into_path().ok())
        .map(|path| path.display().to_string())
}

/// Picks the two model files from a folder or two (none when the picker is cancelled).
#[tauri::command]
async fn pick_model_files(window: tauri::WebviewWindow, app: AppHandle) -> Vec<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_parent(&window).set_title("Use Model Files")
        .add_filter("GGUF model files", &["gguf"])
        .pick_files(move |files| {
            let _ = sender.send(files);
        });
    let picked = receiver.await.ok().flatten().unwrap_or_default();
    picked.into_iter().filter_map(|file| file.into_path().ok()).map(|path| path.display().to_string()).collect()
}

/// What choosing a folder would mean (fast: sizes, not hashes), before Settings asks.
#[tauri::command]
fn model_folder_plan(shell: State<'_, Arc<Shell>>, target: String) -> Value {
    let picked = PathBuf::from(target);
    let target = models::chosen_folder(&picked);
    let current = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    let free = models::free_space(&target);
    let plan = models::plan(&target, &current, models::complete(&current), settings.models_volume, free);
    json!({
        "kind": plan.kind.as_str(),
        "picked": picked.display().to_string(),
        "target": target.display().to_string(),
        "current": current.display().to_string(),
        "missing": plan.missing,
        "free": plan.free,
        "problem": plan.problem,
        "canDownload": plan.can_download,
        // What each expected file is like in that folder: a name that's there but a size that isn't says exactly which
        // file isn't the one DigUp Plus downloads (the check is by name and size, never by hash, before download).
        "files": models::files(&target).iter().map(|file| json!({
            "name": file.name, "present": file.present, "bytes": file.size, "expected": file.bytes,
        })).collect::<Vec<_>>(),
    })
}

/// Moves, copies or adopts the model files, then makes the folder active. Returns at once; progress comes as
/// `model-transfer` events.
#[tauri::command]
fn model_folder_apply(app: AppHandle, shell: State<'_, Arc<Shell>>, target: String, action: String)
    -> Result<(), String> {
    // `--models` pins the folder for a development run; saving another one would only look applied, because every
    // helper keeps using the pinned folder (and a move would delete the files it still points at).
    if shell.options.models.is_some() {
        return Err("This run was started with --models; restart DigUp without it to change the model folder.".into());
    }
    if !["use", "download", "move"].contains(&action.as_str()) {
        return Err(format!("not a model folder action: {action}"));
    }
    let target = models::chosen_folder(&PathBuf::from(target));
    shell.begin_models(false)?;
    let current = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    let free = models::free_space(&target);
    let plan = models::plan(&target, &current, models::complete(&current), settings.models_volume, free);
    if plan.kind == models::Kind::Invalid {
        shell.end_models();
        return Err(plan.problem.unwrap_or_else(|| "That folder can't be used.".into()));
    }
    let action = match (action.as_str(), plan.kind) {
        ("use", models::Kind::Use) => "use",
        ("download", models::Kind::Use) | ("move", models::Kind::Use) => "use",
        ("download", models::Kind::Move) | ("download", models::Kind::Download) => "download",
        ("move", models::Kind::Move) => "move",
        ("move", _) => {
            shell.end_models();
            return Err("The model files now aren't all there, so they can't be moved.".into());
        }
        ("use", _) => {
            shell.end_models();
            return Err("That folder doesn't have both model files yet.".into());
        }
        _ => unreachable!("the action was checked"),
    }.to_string();
    let app = app.clone();
    let work = shell.inner().clone();
    let folder = target.clone();
    std::thread::spawn(move || {
        let result = apply_model_folder(&app, &work, &folder, &action);
        match &result {
            Ok(()) => set_transfer_state(&app, &work, json!({"state": "done", "folder": folder.display().to_string()})),
            Err(message) => set_transfer_state(&app, &work, json!({"state": "failed", "message": message})),
        }
        work.end_models();
        let _ = app.emit("model-files", json!({"folder": folder.display().to_string()}));
    });
    Ok(())
}

/// Settings → Storage: the model files are gone on purpose; don't fetch them at the next start. Stops everything that
/// holds them open first.
#[tauri::command]
fn delete_model_files(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    if shell.options.models.is_some() {
        return Err("This run was started with --models; restart DigUp without it to delete the model.".into());
    }
    shell.begin_models(false)?;
    let folder = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    let result = (|| -> Result<(), String> {
        match models::folder_state(&folder, settings.models_volume) {
            models::FolderState::Unavailable | models::FolderState::WrongVolume | models::FolderState::NotFolder => {
                return Err(format!("The model folder is unavailable: {}", folder.display()));
            }
            models::FolderState::Available | models::FolderState::Missing => {}
        }
        stop_model_helpers(&app);
        models::delete_files(&folder)?;
        {
            let mut settings = shell.settings.lock().unwrap();
            settings.model_removed = true;
            settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        }
        shell.model_rerun.store(false, Ordering::SeqCst);
        set_model_state(&app, &shell, json!({"state": "missing", "folder": folder.display().to_string()}));
        let _ = app.emit("model-files", json!({"folder": folder.display().to_string()}));
        Ok(())
    })();
    shell.end_models();
    result
}

/// Settings → Storage: downloads the model again after a delete (the flag that stopped the automatic download goes).
#[tauri::command]
fn download_model(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    if shell.models_busy.load(Ordering::SeqCst) {
        return Err("Another model operation is running.".into());
    }
    let folder = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    match models::folder_state(&folder, settings.models_volume) {
        models::FolderState::Unavailable | models::FolderState::WrongVolume | models::FolderState::NotFolder => {
            return Err(format!("The model folder is unavailable: {}", folder.display()));
        }
        models::FolderState::Available | models::FolderState::Missing => {}
    }
    if shell.options.models.is_none() {
        let mut settings = shell.settings.lock().unwrap();
        settings.model_removed = false;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    set_model_state(&app, &shell, json!({"state": "checking", "folder": folder.display().to_string()}));
    let _ = app.emit("model-files", json!({"folder": folder.display().to_string()}));
    shell.model.run(&shell.download_launch()).map_err(|error| {
        set_model_state(&app, &shell, json!({"state": "failed", "folder": folder.display().to_string(),
                                             "message": error}));
        error
    })
}

/// Settings → Storage → Check Files: size and SHA-256, naming a damaged file.
#[tauri::command]
async fn model_check(shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    shell.begin_models(true)?;
    let worker = shell.clone();
    let checked = tauri::async_runtime::spawn_blocking(move || {
        let folder = worker.models_folder();
        verify_folder(None, &worker, &folder, false).map(|(ok, files)| {
            json!({"ok": ok, "folder": folder.display().to_string(), "files": files})
        })
    }).await;
    shell.end_models();
    checked.map_err(|error| format!("the check stopped: {error}"))?
}

/// Settings → Storage → Use Model Files…: copies files chosen from another folder into the active model folder
/// (verifying each first) and starts using them. Files already in the active folder are verified in place.
#[tauri::command]
fn model_import(app: AppHandle, shell: State<'_, Arc<Shell>>, files: Vec<String>) -> Result<(), String> {
    if files.is_empty() {
        return Err("Choose the model files first.".into());
    }
    shell.begin_models(false)?;
    let folder = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    match models::folder_state(&folder, settings.models_volume) {
        models::FolderState::Unavailable | models::FolderState::WrongVolume | models::FolderState::NotFolder => {
            shell.end_models();
            return Err(format!("The model folder is unavailable: {}", folder.display()));
        }
        models::FolderState::Available | models::FolderState::Missing => {}
    }
    let app = app.clone();
    let work = shell.inner().clone();
    std::thread::spawn(move || {
        stop_model_helpers(&app);
        set_model_state(&app, &work, json!({"state": "checking", "folder": folder.display().to_string()}));
        let result = (|| -> Result<(), String> {
            std::fs::create_dir_all(&folder).map_err(|error| format!("Can't make {}: {error}", folder.display()))?;
            work.transfer.run(work.model_import_launch(&folder, &files), |event| transfer_event(&app, &event))?;
            let (ok, checked) = verify_folder(Some(&app), &work, &folder, true)?;
            if !ok {
                return Err(verify_problem(&folder, &checked));
            }
            clear_model_removed(&work);
            remember_models_volume(&work);
            set_model_state(&app, &work, json!({"state": "ready", "folder": folder.display().to_string()}));
            let _ = app.emit("model-files", json!({"folder": folder.display().to_string()}));
            measure_then_index(&app);
            Ok(())
        })();
        match result {
            Ok(()) => set_transfer_state(&app, &work, json!({"state": "done", "folder": folder.display().to_string()})),
            Err(message) => {
                // The old files are usually still there: a source that didn't check out changes nothing.
                if models::complete(&folder) {
                    set_model_state(&app, &work, json!({"state": "ready", "folder": folder.display().to_string()}));
                    measure_then_index(&app);
                } else {
                    set_model_state(&app, &work, json!({"state": "failed", "folder": folder.display().to_string(),
                                                       "message": message}));
                }
                set_transfer_state(&app, &work, json!({"state": "failed", "message": message}));
            }
        }
        work.end_models();
        let _ = app.emit("model-files", json!({}));
    });
    Ok(())
}

/// Settings → Storage: the files left in the old folder after a move, once the new model is ready.
#[tauri::command]
fn delete_old_model_files(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    shell.begin_models(false)?;
    let cleanup = shell.settings.lock().unwrap().model_cleanup.clone();
    let Some(cleanup) = cleanup else {
        shell.end_models();
        return Ok(());
    };
    if models::same_path(Path::new(&cleanup), &shell.models_folder()) {
        shell.end_models();
        return Err("Those files are the model in use.".into());
    }
    let result = models::delete_files(Path::new(&cleanup));
    if result.is_ok() {
        let mut settings = shell.settings.lock().unwrap();
        if settings.model_cleanup.as_deref() == Some(&cleanup) {
            settings.model_cleanup = None;
            settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        }
        drop(settings);
        let _ = app.emit("model-files", json!({"cleanup": cleanup}));
        changed(&app);
    }
    shell.end_models();
    result
}

/// The model's names, sizes, hashes and download addresses, from the helper (the shell doesn't keep a second copy).
#[tauri::command]
fn model_manifest(shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    models::manifest(shell.launch(vec!["model-manifest".to_string()], "model.log"))
}

/// Settings → Storage → Check for Updates: the embedding engine's pinned ingredients (llama.cpp build and the
/// EmbeddingGemma 2 GGUF files) against their upstream sources. Runs only when asked; it sends nothing about the files.
#[tauri::command]
async fn engine_updates(shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let launch = shell.launch(vec!["engine-updates".to_string()], "model.log");
    tauri::async_runtime::spawn_blocking(move || models::engine_updates(launch))
        .await
        .map_err(|error| format!("the update check stopped: {error}"))?
}

/// A yes/no question in the system's dialog (setup asks before downloading 865 MB). True when the first button was
/// pressed.
#[tauri::command]
async fn ask_confirm(window: tauri::WebviewWindow, app: AppHandle, title: String, message: String, yes: String)
    -> bool {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog()
        .message(message)
        .parent(&window)
        .title(title)
        .kind(MessageDialogKind::Info)
        .buttons(MessageDialogButtons::OkCancelCustom(yes, "Cancel".into()))
        .show(move |answered| { let _ = sender.send(answered); });
    receiver.await.unwrap_or(false)
}

/// Setup's model step, Download: the chosen folder (None: the default or an older install's folder) becomes the model
/// folder, and the download starts there. Nothing is made or fetched before this call.
#[tauri::command]
fn setup_model_download(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: Option<String>)
    -> Result<(), String> {
    let target = folder.filter(|folder| !folder.trim().is_empty())
        .map(|folder| models::chosen_folder(&PathBuf::from(folder)))
        .unwrap_or_else(|| shell.models_folder());
    match models::folder_state(&target, None) {
        models::FolderState::Unavailable | models::FolderState::NotFolder => {
            return Err(format!("That model folder can't be used: {}", target.display()));
        }
        models::FolderState::Available | models::FolderState::Missing | models::FolderState::WrongVolume => {}
    }
    if shell.options.models.is_none() {
        {
            let mut settings = shell.settings.lock().unwrap();
            settings.models_folder = Some(target.display().to_string());
            settings.models_volume = models::volume_id(&target);
            settings.model_removed = false;
            settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        }
        shell.search.set_launch(shell.search_launch());
    }
    set_model_state(&app, &shell, json!({"state": "checking", "folder": target.display().to_string()}));
    let _ = app.emit("model-files", json!({"folder": target.display().to_string()}));
    start_model(&app, &shell);
    Ok(())
}

/// Setup's model step, Use Existing Folder: the two files are checked in place, and that folder becomes the model folder
/// (nothing is copied or downloaded).
#[tauri::command]
async fn setup_model_use(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    let shell = shell.inner().clone();
    if shell.options.models.is_some() {
        return Err("This run was started with --models; restart DigUp without it to choose the model.".into());
    }
    let target = models::chosen_folder(&PathBuf::from(folder));
    if !models::complete(&target) {
        return Err(format!("The two model files aren't both in {}.", target.display()));
    }
    match models::folder_state(&target, None) {
        models::FolderState::Unavailable | models::FolderState::NotFolder => {
            return Err(format!("That model folder can't be used: {}", target.display()));
        }
        models::FolderState::Available | models::FolderState::Missing | models::FolderState::WrongVolume => {}
    }
    shell.begin_models(false)?;
    // Hashing both files takes a while: it runs off the window's thread, so the page stays responsive.
    let worker = shell.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        // A download chosen earlier in setup may still be writing: stop it before the files are hashed.
        stop_model_helpers(&app);
        let (ok, files) = verify_folder(None, &worker, &target, false)?;
        if !ok {
            return Err(verify_problem(&target, &files));
        }
        {
            let mut settings = worker.settings.lock().unwrap();
            settings.models_folder = Some(target.display().to_string());
            settings.models_volume = models::volume_id(&target);
            settings.model_removed = false;
            settings.save(&worker.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        }
        worker.search.set_launch(worker.search_launch());
        set_model_state(&app, &worker, json!({"state": "ready", "folder": target.display().to_string()}));
        let _ = app.emit("model-files", json!({"folder": target.display().to_string()}));
        measure_then_index(&app);
        Ok(())
    }).await.map_err(|error| format!("the check stopped: {error}"))?;
    shell.end_models();
    result
}

/// Setup's model step, Skip: no download now, and none at the next start; Settings can add it later. Search stays
/// keyword-only until then.
#[tauri::command]
fn setup_model_skip(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    if shell.options.models.is_some() {
        return Err("This run was started with --models; restart DigUp without it to skip the model.".into());
    }
    shell.begin_models(false)?;
    let result = (|| -> Result<(), String> {
        stop_model_helpers(&app);
        {
            let mut settings = shell.settings.lock().unwrap();
            settings.model_removed = true;
            settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        }
        set_model_state(&app, &shell, json!({"state": "missing"}));
        let _ = app.emit("model-files", json!({}));
        Ok(())
    })();
    shell.end_models();
    result
}

/// Settings → General, recording a new shortcut: the current one is let go meanwhile (`held`), so that pressing it
/// reaches the page instead of opening the panel, and taken again after.
#[tauri::command]
fn hold_hotkey(app: AppHandle, shell: State<'_, Arc<Shell>>, held: bool) {
    if shell.shortcut != Method::Grab {
        return;
    }
    let hotkey = shell.hotkey();
    let shortcuts = app.global_shortcut();
    if held {
        let _ = shortcuts.unregister(hotkey.as_str());
    } else if !shortcuts.is_registered(hotkey.as_str()) {
        let _ = shortcuts.register(hotkey.as_str());
    }
}

/// Settings → General: a new shortcut for the panel, where DigUp grabs it itself (Windows, X11; GNOME and KDE keep it in
/// their own settings). The new one is registered before the old one goes, so one another app holds is refused and the
/// old one stays. Returns the shortcut as it's shown.
#[tauri::command]
fn set_hotkey(app: AppHandle, shell: State<'_, Arc<Shell>>, hotkey: String) -> Result<String, String> {
    if shell.shortcut != Method::Grab {
        return Err("This desktop keeps the shortcut in its own settings.".into());
    }
    let old = shell.hotkey();
    if hotkey != old {
        let shortcuts = app.global_shortcut();
        shortcuts.register(hotkey.as_str())
            .map_err(|_| format!("{} can't be used: another app may have it.", shortcut_text(&hotkey)))?;
        if shortcuts.is_registered(old.as_str()) {
            let _ = shortcuts.unregister(old.as_str());
        }
        let mut settings = shell.settings.lock().unwrap();
        settings.hotkey = hotkey;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    Ok(shell.hotkey_text())
}

/// Settings → Folders: stops searching a folder (and what's skipped inside it); its files leave the index.
#[tauri::command]
fn remove_folder(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        let inside = |path: &str| inside(path, &folder);
        settings.folders.retain(|path| !inside(path));
        settings.skipped.retain(|path| !inside(path));
        settings.root_rules.retain(|root, _| !inside(root));
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    shell.prune.store(true, Ordering::SeqCst);
    apply_folders(&app);
    Ok(())
}

/// The folders with code offered for code search: the home folder's (`code.rs`), or `--offer-code`'s; none in a dev run
/// without it, which never offers real folders.
fn offered_code(app: &AppHandle, shell: &Shell) -> Vec<String> {
    let folders = match (&shell.options.offered_code, shell.dev_run()) {
        (Some(folders), _) => folders.clone(),
        (None, true) => Vec::new(),
        (None, false) => app.path().home_dir().map(|home| code::candidates(&home)).unwrap_or_default(),
    };
    folders.iter().map(|folder| folder.display().to_string()).collect()
}

/// The code folders window (setup's folder list for code): the folders with code it offers, those chosen, and the
/// folders skipped in them.
#[tauri::command]
async fn code_setup_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    let offered = {
        let (app, shell) = (app.clone(), shell.clone());
        tauri::async_runtime::spawn_blocking(move || offered_code(&app, &shell)).await.map_err(|error| error.to_string())?
    };
    Ok(json!({
        "code": true,
        "setUp": true,
        "offered": offered,
        "chosen": shell.code_folders(),
        "skipped": shell.settings.lock().unwrap().code_skipped.clone(),
    }))
}

/// The code folders window's Save: the folders whose code is searched (code search starts with the first; none turns
/// it off), and the folders skipped in them.
#[tauri::command]
fn set_code_folders(app: AppHandle, shell: State<'_, Arc<Shell>>, folders: Vec<String>, skipped: Vec<String>)
    -> Result<(), String> {
    if folders.is_empty() {
        return turn_off_code(app, shell);
    }
    {
        let mut settings = shell.settings.lock().unwrap();
        if settings.code_folders.iter().any(|folder| !folders.contains(folder)) {
            shell.prune.store(true, Ordering::SeqCst);
        }
        settings.code_folders = folders;
        settings.code_skipped = skipped;
        settings.delete_code_index = false;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    apply_folders(&app);
    Ok(())
}

#[tauri::command]
fn choose_code_folders(app: AppHandle) {
    later(&app, |app| {
        let _ = show_code_folders(app);
    });
}

/// Settings → Code: stops searching the code in a folder (its files leave the code index).
#[tauri::command]
fn remove_code_folder(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    let off = {
        let mut settings = shell.settings.lock().unwrap();
        let inside = |path: &str| Path::new(path).starts_with(&folder);
        settings.code_folders.retain(|path| path != &folder);
        settings.code_skipped.retain(|path| !inside(path));
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
        settings.code_folders.is_empty()
    };
    if off {
        return turn_off_code(app, shell);
    }
    shell.prune.store(true, Ordering::SeqCst);
    apply_folders(&app);
    Ok(())
}

/// Settings → Code → Turn Off Code Search: no code folders, and the code index is deleted once the helpers let it go
/// (the search service closes it on hearing there are none; the index helper starts again without it).
#[tauri::command]
fn turn_off_code(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.code_folders.clear();
        settings.code_skipped.clear();
        settings.delete_code_index = true;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    let shell = shell.inner().clone();
    let request = folders_request(&shell);
    tauri::async_runtime::spawn(async move {
        let _ = shell.search.ask(request).await;
        // Stopped rather than asked to sync: one still reading code holds the code index until it's done.
        shell.index.stop();
        watch_folders(&app);
        delete_code_index(&shell);
    });
    Ok(())
}

/// Settings → General: what a click on the tray icon does ("window" or "panel").
#[tauri::command]
fn set_tray_click(shell: State<'_, Arc<Shell>>, click: String) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.tray_click = if click == "panel" { click } else { String::new() };
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// Settings → Code: the editor code results open in (an editor's id, or "default" for the file's default app).
#[tauri::command]
fn set_code_editor(shell: State<'_, Arc<Shell>>, editor: String) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.code_editor = editor;
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// Settings → Search: how far a meaning match must stand out, and where the Images filter cuts its layers. Both are
/// read by the pages as they run (the service gets the gate with the folders; the window reads the profile from
/// `window_info`), so nothing restarts.
#[tauri::command]
fn set_search_settings(shell: State<'_, Arc<Shell>>, zgate: f64, image_tiers: String)
    -> Result<Value, String> {
    let (zgate, image_tiers) = Settings::search_settings(zgate, &image_tiers);
    {
        let mut settings = shell.settings.lock().unwrap();
        if settings.gate() == zgate && settings.image_tiers.as_deref() == Some(image_tiers.as_str()) {
            return Ok(json!({"zgate": zgate, "imageTiers": image_tiers}));
        }
        settings.zgate = Some(zgate);
        settings.image_tiers = Some(image_tiers.clone());
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    let request = folders_request(&shell);
    let search = shell.inner().clone();
    tauri::async_runtime::spawn(async move {
        let _ = search.search.ask(request).await;
    });
    Ok(json!({"zgate": zgate, "imageTiers": image_tiers}))
}

/// Settings → Folders: the folders skipped inside the ones searched. A subfolder explicitly read under an excluded
/// or top-level-only ancestor is stored among the chosen folders as a nested root; `folders` lets the tree update that
/// list with the same write. Top-level roots cannot be dropped here (Remove does that).
#[tauri::command]
fn set_skipped(app: AppHandle, shell: State<'_, Arc<Shell>>, skipped: Vec<String>,
               folders: Option<Vec<String>>) -> Result<Value, String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        if let Some(folders) = folders {
            let old = effective_folders(&settings);
            let top: Vec<&String> = old.iter().filter(|folder| {
                !old.iter().any(|other| !models::same_path(Path::new(other), Path::new(folder))
                    && inside(folder, other))
            }).collect();
            for root in &top {
                if !folders.iter().any(|folder| models::same_path(Path::new(folder), Path::new(root))) {
                    return Err("A searched folder can only be removed with Remove.".into());
                }
            }
            for folder in &folders {
                if !top.iter().any(|root| inside(folder, root)) {
                    return Err("That folder isn't inside a searched folder any more.".into());
                }
            }
            settings.folders = folders;
        }
        settings.skipped = skipped;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    apply_folders(&app);
    let stored = shell.settings.lock().unwrap().folders.clone();
    Ok(json!({"folders": shell.folders(), "storedFolders": stored}))
}

/// Settings → Folders → Rules: what a searched folder holds (the kinds; none sent: every kind), whether its subfolders
/// are walked, and how its recordings are read (by tags, by their sound, or both). An empty rule is no rule at all: the
/// folder is searched as it always was.
#[tauri::command]
fn set_root_rule(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String, kinds: Vec<String>, shallow: bool,
                 audio_tags: bool, audio_content: bool, skip_types: Vec<String>,
                 ocr_pictures: Option<String>, looks_pictures: Option<bool>, looks_documents: Option<bool>,
                 ocr_scans: bool, faces_pictures: Option<bool>, fast_start: Option<bool>,
                 video_scan: Option<String>, video_max_frames: Option<i64>, video_sound: Option<bool>,
                 remove: Option<bool>) -> Result<(), String> {
    // The folders actually searched: the launch arguments' in a dev run, else the settings'.
    let searched = shell.folders();
    {
        let mut settings = shell.settings.lock().unwrap();
        // A chosen folder, or any folder inside one: a subfolder rule changes how files under it are read without
        // making it a search root of its own.
        let Some(owner) = searched.iter()
            .filter(|path| models::same_path(Path::new(path), Path::new(&folder)) || inside(&folder, path))
            .max_by_key(|path| path.len()).cloned() else {
            return Err("That folder isn't inside a searched folder any more.".into());
        };
        // The chosen folder's stored spelling, or the subfolder's own path.
        let key = if models::same_path(Path::new(&owner), Path::new(&folder)) { owner } else { folder };
        // One key per folder, whatever its case: replace the rule saved under another spelling.
        if let Some(existing) = settings.root_rules.keys()
            .find(|path| models::same_path(Path::new(path), Path::new(&key))).cloned() {
            settings.root_rules.remove(&existing);
        }
        // The engine's order, without repeats, and nothing it doesn't know. A saved rule is always explicit: even all
        // defaults are an own rule that overrides the folders above. Remove drops it instead.
        if remove.unwrap_or(false) {
            // The old entry was already removed above.
        } else {
            let mut rule = clean_rule_with_video(kinds, shallow, audio_tags, audio_content, skip_types,
                                                 ocr_pictures, looks_pictures, looks_documents, ocr_scans,
                                                 faces_pictures, fast_start, video_scan, video_max_frames,
                                                 video_sound).unwrap_or_default();
            rule.explicit = true;
            settings.root_rules.insert(key, rule);
        }
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    apply_folders(&app);
    Ok(())
}

/// Settings → Folders: file types to leave out, as typed ("heic, .txt").
#[tauri::command]
fn set_skip_types(app: AppHandle, shell: State<'_, Arc<Shell>>, types: String) -> Result<Vec<String>, String> {
    let list = type_list(&types);
    {
        let mut settings = shell.settings.lock().unwrap();
        if settings.skip_types == list {
            return Ok(list);
        }
        settings.skip_types = list.clone();
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    apply_folders(&app);
    Ok(list)
}

/// Settings → Folders: the recording types to read by their tags alone ("mp3, m4a"). Everything else about them is
/// unchanged: they stay audio files, found by their tags and their name.
#[tauri::command]
fn set_tag_types(app: AppHandle, shell: State<'_, Arc<Shell>>, types: String) -> Result<Vec<String>, String> {
    let list = type_list(&types);
    {
        let mut settings = shell.settings.lock().unwrap();
        if settings.tag_types == list {
            return Ok(list);
        }
        settings.tag_types = list.clone();
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    // A recording is read according to this rule, so indexing follows it (the indexer queues the rows of a type whose
    // rule changed; the rest of the index is untouched).
    apply_folders(&app);
    Ok(list)
}

/// What a typed list of file types is kept as: "heic, .txt" → ["heic", "txt"], without repeats.
fn type_list(text: &str) -> Vec<String> {
    let mut list: Vec<String> = text
        .split(|c: char| c == ',' || c.is_whitespace())
        .map(|kind| kind.trim().trim_start_matches('.').to_lowercase())
        .filter(|kind| !kind.is_empty())
        .collect();
    list.dedup();
    list
}

/// Settings → Folders: "Index only at set hours".
#[tauri::command]
fn set_index_hours(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool, start: u32, end: u32) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.index_hours_on = on;
        settings.index_hours = hours::Hours { start: start % 1440, end: end % 1440 };
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    shell.manual_indexing.store(false, Ordering::SeqCst);   // the new schedule applies now
    held_now(&app);
    Ok(())
}

#[tauri::command]
fn set_open_at_login(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    if !shell.opens_at_login() {
        return Err("not in a dev run".into());
    }
    let autolaunch = app.autolaunch();
    (if on { autolaunch.enable() } else { autolaunch.disable() }).map_err(|error| error.to_string())?;
    #[cfg(target_os = "linux")]
    if on {
        repair_login_entry(&app);
    }
    Ok(())
}

/// An AppImage unpacked with `--appimage-extract` and started through its AppRun has no $APPIMAGE, so the login entry
/// the autostart plugin writes names the inner binary. Started that way at login, WebKit can't find its helper
/// programs (their path is relative to the folder AppRun changes into) and DigUp dies before showing anything. The
/// entry is made to run AppRun instead.
#[cfg(target_os = "linux")]
fn repair_login_entry<M: Manager<Wry>>(app: &M) {
    if std::env::var_os("APPIMAGE").is_some() {
        return;
    }
    let Some(appdir) = std::env::var_os("APPDIR") else { return };
    let apprun = PathBuf::from(appdir).join("AppRun");
    if !apprun.is_file() {
        return;
    }
    let Ok(config) = app.path().config_dir() else { return };
    let path = config.join("autostart").join(format!("{}.desktop", app.package_info().name));
    let Ok(text) = std::fs::read_to_string(&path) else { return };
    let fixed = with_exec(&text, &format!("\"{}\" --at-login", apprun.display()));
    if fixed != text {
        if let Err(error) = std::fs::write(&path, fixed) {
            eprintln!("digup-shell: can't fix the login entry: {error}");
        }
    }
}

/// A desktop entry with its Exec line replaced.
#[cfg(any(target_os = "linux", test))]
fn with_exec(text: &str, exec: &str) -> String {
    let mut lines: Vec<String> = text
        .lines()
        .map(|line| if line.starts_with("Exec=") { format!("Exec={exec}") } else { line.to_string() })
        .collect();
    lines.push(String::new());
    lines.join("\n")
}

/// Settings → General: ask before moving or copying several files (`operation_confirmations`).
#[tauri::command]
fn set_confirm_move_copy(shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.confirm_move_copy_off = !on;
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// Settings → General: ask before deleting (to the Recycle Bin).
#[tauri::command]
fn set_confirm_delete(shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.confirm_delete_off = !on;
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// Index folders that look like datasets after all (Settings → Folders): the next helper reads the flag.
#[tauri::command]
fn set_include_datasets(shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    let mut settings = shell.settings.lock().unwrap();
    settings.include_datasets = on;
    settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))
}

/// The model on the processor from now on (the running search service and indexing helper are ended; they start
/// again with the new environment when next needed).
#[tauri::command]
fn set_processor_only(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    if shell.models_busy.load(Ordering::SeqCst) {
        return Err("A model operation is running; try again when it finishes.".into());
    }
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.processor_only = on;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    // The next search process gets the new DIGUP_DEVICE; without set_launch it would keep the old environment until
    // DigUp is restarted.
    shell.search.set_launch(shell.search_launch());
    shell.index.stop();
    later(&app, run_index);
    Ok(())
}

#[tauri::command]
fn set_center_panel(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    {
        let mut settings = shell.settings.lock().unwrap();
        settings.center_panel = on;
        settings.save(&shell.settings_path).map_err(|error| format!("can't save the settings: {error}"))?;
    }
    later(&app, remake_panel);
    Ok(())
}

/// "CommandOrControl+Shift+Space" as people read it here: "Ctrl+Shift+Space", or "⇧⌘Space" on a Mac.
fn shortcut_text(accelerator: &str) -> String {
    let parts: Vec<&str> = accelerator.split('+').collect();
    if cfg!(target_os = "macos") {
        let mut text = String::new();
        for (name, sign) in [("Ctrl", "⌃"), ("Control", "⌃"), ("Alt", "⌥"), ("Option", "⌥"), ("Shift", "⇧"),
                             ("CommandOrControl", "⌘"), ("CmdOrCtrl", "⌘"), ("Cmd", "⌘"), ("Command", "⌘"),
                             ("Super", "⌘")] {
            if parts.iter().any(|part| part.eq_ignore_ascii_case(name)) && !text.contains(sign) {
                text.push_str(sign);
            }
        }
        return text + parts.last().copied().unwrap_or_default();
    }
    parts
        .iter()
        .map(|part| match *part {
            "CommandOrControl" | "CmdOrCtrl" | "Control" => "Ctrl",
            "Super" if cfg!(windows) => "Win",
            other => other,
        })
        .collect::<Vec<_>>()
        .join("+")
}

// MARK: The tray

fn make_tray(app: &AppHandle, shell: &Arc<Shell>) -> tauri::Result<()> {
    let status = MenuItem::with_id(app, "status", "Starting…", false, None::<&str>)?;
    // The shortcut beside Search… only where DigUp grabs it: elsewhere the desktop has it, maybe changed there.
    let accelerator = (shell.shortcut == Method::Grab).then(|| shell.hotkey());
    let search = MenuItem::with_id(app, "search", "Search…", true, accelerator.as_deref())?;
    let open = MenuItem::with_id(app, "open", "Open DigUp Plus", true, None::<&str>)?;
    let folders = MenuItem::with_id(app, "folders", "Choose Folders…", true, None::<&str>)?;
    let index = MenuItem::with_id(app, "index", "Index Now", true, None::<&str>)?;
    let pause = MenuItem::with_id(app, "pause", "Pause Indexing", true, None::<&str>)?;
    let settings = MenuItem::with_id(app, "settings", "Settings…", true, None::<&str>)?;
    let quit_item = MenuItem::with_id(app, "quit", "Quit DigUp Plus", true, None::<&str>)?;
    let separator = PredefinedMenuItem::separator(app)?;
    let menu = Menu::with_items(
        app,
        &[&status, &separator, &search, &open, &folders, &index, &pause, &settings,
          &PredefinedMenuItem::separator(app)?, &quit_item],
    )?;
    // DigUp's logo, in its colors (tray_icon.rs).
    let look = tray_icon::Look::new(None, false);
    *shell.tray_look.lock().unwrap() = Some(look);
    TrayIconBuilder::with_id("digup")
        .icon(tray_icon::image(look))
        .tooltip("DigUp Plus")
        .menu(&menu)
        .show_menu_on_left_click(cfg!(target_os = "macos"))
        .on_menu_event(|app, event| match event.id().as_ref() {
            "search" => show_panel(app),
            "open" => show_window_or_setup(app),
            "folders" => later(app, |app| {
                let _ = show_setup(app);
            }),
            "index" => {
                if let Err(problem) = start_index_now(app) {
                    set_status(app, &problem);
                }
            }
            "pause" => {
                let paused = app.state::<Arc<Shell>>().status.lock().unwrap().paused;
                set_paused(app, !paused);
            }
            "settings" => later(app, |app| {
                let _ = show_settings(app);
            }),
            "quit" => quit(app),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            // Windows (and trays on Linux that report clicks): a click opens DigUp's window, as a click on an app's
            // tray icon does there, or shows the search panel if the person chose that (Settings → General); the menu
            // is on the other button.
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = event {
                if !cfg!(target_os = "macos") {
                    let app = tray.app_handle();
                    if app.state::<Arc<Shell>>().settings.lock().unwrap().tray_click == "panel" {
                        toggle_panel(app);
                    } else {
                        show_window_or_setup(app);
                    }
                }
            }
        })
        .build(app)?;
    *shell.status_item.lock().unwrap() = Some(status);
    *shell.index_item.lock().unwrap() = Some(index);
    *shell.pause_item.lock().unwrap() = Some(pause);
    Ok(())
}

/// "Index only at set hours": every half minute, whether indexing may run now. Leaving the hours stops the index helper
/// (what it was reading is read again later); entering them starts one.
fn watch_hours(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || loop {
        held_now(&app);
        std::thread::sleep(Duration::from_secs(30));
    });
}

/// Brings the hold up to date with the clock and the setting.
fn held_now(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    // Index Now's run is not stopped by the hours; once it ends (or nothing is running), the schedule applies again.
    if shell.manual_indexing.load(Ordering::SeqCst) {
        if shell.index.is_running() {
            return;
        }
        shell.manual_indexing.store(false, Ordering::SeqCst);
    }
    let held = {
        let settings = shell.settings.lock().unwrap();
        (settings.index_hours_on && !settings.index_hours.contains(hours::now())).then(|| hours::clock(settings.index_hours.start))
    };
    let before = std::mem::replace(&mut shell.status.lock().unwrap().held_until, held.clone());
    if before == held {
        return;
    }
    if held.is_some() {
        let stopping = shell.clone();
        std::thread::spawn(move || stopping.index.stop());
    }
    changed(app);
    if held.is_none() {
        run_index(app);
    }
}

/// Pause Indexing stops the index helper (what it was reading is read again later) and starts none until Resume; search
/// goes on. As on the Mac, a new launch isn't paused.
fn set_paused(app: &AppHandle, paused: bool) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    shell.status.lock().unwrap().paused = paused;
    if paused {
        // Pause is as explicit as Index Now: the manual run ends with it.
        shell.manual_indexing.store(false, Ordering::SeqCst);
        // It may take a moment to leave (up to two seconds): not on the main thread.
        let stopping = shell.clone();
        std::thread::spawn(move || stopping.index.stop());
    }
    changed(app);
    if !paused {
        run_index(app);
    }
}

/// A problem to see in the tray's first line (the shortcut is taken…), until indexing next has news.
fn set_status(app: &AppHandle, text: &str) {
    // Clone out of the lock: the tray call can wait for the main thread, and the main thread may want this lock.
    let status = app.state::<Arc<Shell>>().status_item.lock().unwrap().clone();
    if let Some(status) = status {
        let _ = status.set_text(text);
    }
}

/// Indexing or the model moved on: the tray's first line and items, and every page, follow (status.rs has the words).
fn changed(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let snapshot = shell.snapshot();
    let folders = !shell.folders().is_empty();
    // The mutexes are released before the tray and menu calls: those can wait for the main thread, and the main thread
    // itself calls `changed` at the end of Index Now — holding a lock across the call deadlocked the window when an
    // index event landed at the same moment.
    let status = shell.status_item.lock().unwrap().clone();
    if let Some(status) = status {
        let _ = status.set_text(snapshot["line"].as_str().unwrap_or_default());
    }
    let index = shell.index_item.lock().unwrap().clone();
    if let Some(index) = index {
        let _ = index.set_enabled(snapshot["canIndexNow"] == true);
    }
    let pause = shell.pause_item.lock().unwrap().clone();
    if let Some(pause) = pause {
        let _ = pause.set_text(if snapshot["paused"] == true { "Resume Indexing" } else { "Pause Indexing" });
        let _ = pause.set_enabled(folders);
    }
    // The ring when it moves a step, the bars when paused.
    let look = tray_icon::Look::new(snapshot["progress"].as_f64(), snapshot["paused"] == true);
    let shown = *shell.tray_look.lock().unwrap();
    if shown.is_some() && shown != Some(look) && tray_host_present(&shell) {
        if let Some(tray) = app.tray_by_id("digup") {
            if tray.set_icon(Some(tray_icon::image(look))).is_ok() {
                *shell.tray_look.lock().unwrap() = Some(look);
            }
        }
    }
    let _ = app.emit("state", snapshot);
}

/// Whether something will draw the tray icon. On Linux libappindicator needs a StatusNotifier host (a bar with a
/// tray); without one (Hyprland without a bar's tray, a bare session) every redraw logs a Gtk-CRITICAL, so the icon is
/// left as it is until a host shows up, asked again every 30 s. Elsewhere there's always one.
fn tray_host_present(shell: &Shell) -> bool {
    #[cfg(target_os = "linux")]
    {
        let mut known = shell.tray_host.lock().unwrap();
        if let Some((present, asked)) = *known {
            if present || asked.elapsed() < std::time::Duration::from_secs(30) {
                return present;
            }
        }
        let present = (|| -> zbus::Result<bool> {
            let connection = zbus::blocking::Connection::session()?;
            let bus = zbus::blocking::fdo::DBusProxy::new(&connection)?;
            Ok(bus.name_has_owner("org.kde.StatusNotifierWatcher".try_into()?)?)
        })()
        .unwrap_or(true);   // can't tell: draw as before
        if known.map_or(true, |(was, _)| was != present) {
            eprintln!("digup-shell: tray host {}", if present { "found" } else { "not found: the icon isn't redrawn" });
        }
        *known = Some((present, std::time::Instant::now()));
        present
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = shell;
        true
    }
}

// MARK: The helpers' events

fn search_event(app: &AppHandle, event: Value) {
    if cfg!(debug_assertions) {
        println!("search: {event}");
    }
    // The encoder's load is what a first search waits on; its end (ready, or unavailable: no model) releases the
    // startup wait in `measure_then_index` that keeps indexing from starving it.
    if event["event"] == "encoder" && matches!(event["state"].as_str(), Some("ready" | "unavailable")) {
        if let Some(shell) = app.try_state::<Arc<Shell>>() {
            shell.search_warm.store(true, Ordering::SeqCst);
        }
    }
    if event["event"] == "ready" {
        if let Some(index) = event["index"].as_str() {
            let _ = app.asset_protocol_scope().allow_directory(Path::new(index).join("previews"), false);
        }
        // A fresh process starts from the launch it was given; what Settings says now is sent again, so a restart
        // (after the idle exit, say) never brings back an older meaning gate or older folders.
        let shell = app.state::<Arc<Shell>>().inner().clone();
        let request = folders_request(&shell);
        tauri::async_runtime::spawn(async move {
            let _ = shell.search.ask(request).await;
        });
    }
    let _ = app.emit("helper", json!({"from": "search", "event": event}));
}

/// How many of the helper's last reads to keep: `prepareAhead` picture batches are read at once (1–4), and four
/// starts cover every thread's current file, with room for a batch's first picture said twice.
const RECENT_READS: usize = 8;

/// A read started: keep it newest last, once (a picture batch restarts its first file).
fn note_reading(reads: &mut Vec<String>, path: &str) {
    reads.retain(|seen| seen != path);
    reads.push(path.to_string());
    if reads.len() > RECENT_READS {
        reads.remove(0);
    }
}

/// What the status says about the files a crashed helper was reading: the newest by name. The full paths go to
/// `index.log` with the crash.
fn crash_file_text(reads: &[String]) -> String {
    let Some(last) = reads.last() else { return String::new() };
    let name = Path::new(last).file_name().and_then(|name| name.to_str()).unwrap_or(last);
    format!(" (last file: {name})")
}

fn index_event(app: &AppHandle, event: Value) {
    if cfg!(debug_assertions) {
        println!("index: {event}");
    }
    if event["event"].as_str() == Some("reading") {
        // No status change and no page event: this line comes once per file, and only a crash reads it.
        if let Some(path) = event["path"].as_str() {
            let shell = app.state::<Arc<Shell>>().inner().clone();
            note_reading(&mut shell.recent_reads.lock().unwrap(), path);
        }
        return;
    }
    app.state::<Arc<Shell>>().status.lock().unwrap().apply(&event);
    match event["event"].as_str().unwrap_or_default() {
        "file" => {
            // Someone read a file since the last stop: the next stop of the same path is no longer "twice in a row".
            app.state::<Arc<Shell>>().last_watchdog_path.lock().unwrap().take();
            reload(app, false);
        }
        "rest" => reload(app, false),
        "idle" => {
            // Index Now's run is over with its work (the helper may linger a minute for more): the hours and Pause
            // apply again from here, not only when the helper finally exits.
            let shell = app.state::<Arc<Shell>>().inner().clone();
            shell.manual_indexing.store(false, Ordering::SeqCst);
            held_now(app);
            reload(app, true);
            start_video_scan(app);
            // A debug run through setup searches once the first index is in.
            if let Some(query) = &shell.options.debug_query {
                if shell.options.debug_setup && !shell.debug_query_sent.swap(true, Ordering::SeqCst) {
                    let label = *shell.panel_label.lock().unwrap();
                    let _ = app.emit_to(label, "debug-query", query.clone());
                }
            }
        }
        "exit" => reload(app, true),
        "ended" => index_ended(app, &event),
        _ => {}
    }
    changed(app);
    let _ = app.emit("helper", json!({"from": "index", "event": event}));
}

/// The index helper ended by itself (helper.rs's "ended"). A sync asked of it as it was leaving (it exits a minute after
/// it's done) still has to happen. Its watchdog's exit (75) names the file it stopped on in `stopped-file.json`: the next
/// helper marks that file deferred and goes on, so a restart is progress — unless the same file stopped it twice in a row,
/// which means the note didn't help and one more restart would only stop on it again. An exit with no note is a crash:
/// 2 s, 10 s and 60 s between tries, then indexing stays stopped until the app is started again.
fn index_ended(app: &AppHandle, event: &Value) {
    const STOPPED_ON_FILE: i64 = 75;
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let status = event["status"].as_i64();
    if status == Some(0) {
        shell.crashes.store(0, Ordering::SeqCst);
        shell.recent_reads.lock().unwrap().clear();
        // The helper Index Now asked is done: the hours and Pause apply again from the next run.
        shell.manual_indexing.store(false, Ordering::SeqCst);
        if event["owed"] == true {
            run_index(app);
        }
        return;
    }
    if status == Some(STOPPED_ON_FILE) {
        shell.recent_reads.lock().unwrap().clear();
        if let Some(path) = stopped_file_path(&shell) {
            shell.crashes.store(0, Ordering::SeqCst);
            let mut last = shell.last_watchdog_path.lock().unwrap();
            if last.as_deref() == Some(path.as_str()) {
                drop(last);
                eprintln!("digup-shell: the same file stopped the helper twice: {path}");
                set_failed(app, "Indexing stopped: a file keeps stopping the helper");
                return;
            }
            *last = Some(path);
            drop(last);
            run_index(app);
            return;
        }
    }
    // No note (or none readable): the helper crashed rather than stopped on a file. The reads it announced are the
    // only lead to the file: the status names the newest, the log keeps them all.
    let crashes = shell.crashes.fetch_add(1, Ordering::SeqCst) + 1;
    let reads = shell.recent_reads.lock().unwrap().clone();
    // The next helper starts its own list: a crash before it reads anything must not name this one's files.
    shell.recent_reads.lock().unwrap().clear();
    if !reads.is_empty() {
        use std::io::Write;
        let code = status.map_or_else(|| "no exit code".to_string(), |code| code.to_string());
        if let Ok(mut log) = std::fs::OpenOptions::new().create(true).append(true)
            .open(shell.logs.join("index.log")) {
            let _ = writeln!(log, "[shell] helper crashed (status {code}) while reading: {}", reads.join("; "));
        }
    }
    let named = crash_file_text(&reads);
    match [2u64, 10, 60].get(crashes - 1) {
        Some(seconds) => {
            set_failed(app, &format!("Indexing stopped; trying again in {seconds} seconds{named}"));
            let app = app.clone();
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_secs(*seconds));
                run_index(&app);
            });
        }
        None => {
            eprintln!("digup-shell: the index helper crashed {crashes} times in a row");
            shell.manual_indexing.store(false, Ordering::SeqCst);
            set_failed(app, &format!("Indexing stopped: the helper keeps failing{named}"));
        }
    }
}

/// The path in the watchdog's note, while it is still there (the next helper takes it at its start).
fn stopped_file_path(shell: &Shell) -> Option<String> {
    let text = std::fs::read_to_string(shell.index_folder()?.join("stopped-file.json")).ok()?;
    let note: Value = serde_json::from_str(&text).ok()?;
    note["path"].as_str().map(String::from)
}

/// The tray and the pages say indexing is stopped, and why.
fn set_failed(app: &AppHandle, text: &str) {
    app.state::<Arc<Shell>>().status.lock().unwrap().activity = status::Activity::Failed(text.into());
    changed(app);
}

/// What the pages show about the model now, and a state event so setup and Settings follow.
fn set_model_state(app: &AppHandle, shell: &Arc<Shell>, state: Value) {
    *shell.model_state.lock().unwrap() = state.clone();
    let _ = app.emit("model", state);
    changed(app);
}

/// Writes the volume the folder is on now (the first successful use, and after a change).
fn remember_models_volume(shell: &Arc<Shell>) {
    // A development run's `--models` isn't the person's chosen folder: its volume mustn't be remembered for one.
    if shell.options.models.is_some() { return; }
    let Some(volume) = models::volume_id(&shell.models_folder()) else { return };
    let mut settings = shell.settings.lock().unwrap();
    if settings.models_volume != Some(volume) {
        settings.models_volume = Some(volume);
        let _ = settings.save(&shell.settings_path);
    }
}

/// The model files are there after all (copied in by hand, or a move that has gone through): the person didn't delete
/// them, so the next start mustn't skip the download.
fn clear_model_removed(shell: &Arc<Shell>) {
    if shell.options.models.is_some() { return; }
    let mut settings = shell.settings.lock().unwrap();
    if settings.model_removed {
        settings.model_removed = false;
        let _ = settings.save(&shell.settings_path);
    }
}

/// The state and a message a person can act on when the model files aren't usable at startup (missing, the
/// metadata-only compatible mmproj, a moved disk, or files that don't match this app version).
fn incomplete_model_state(folder: &Path, settings: &Settings) -> Value {
    let folder_text = folder.display().to_string();
    match models::folder_state(folder, settings.models_volume) {
        models::FolderState::Unavailable => return json!({"state": "unavailable", "folder": folder_text,
            "message": format!("The model folder is unavailable: {}", folder.display())}),
        models::FolderState::WrongVolume => return json!({"state": "unavailable", "folder": folder_text,
            "message": format!("The model folder is on a different disk than when it was chosen: {}", folder.display())}),
        models::FolderState::NotFolder => return json!({"state": "unavailable", "folder": folder_text,
            "message": format!("The model path isn't a folder: {}", folder.display())}),
        models::FolderState::Available | models::FolderState::Missing => {}
    }
    let files = models::files(folder);
    let wrong: Vec<String> = files.iter().filter(|file| file.present && !file.ok())
        .map(|file| format!("{} is {} (expected {})", file.name, models::human_bytes(file.size),
                            models::human_bytes(file.bytes)))
        .collect();
    let missing: Vec<&str> = files.iter().filter(|file| !file.present).map(|file| file.name).collect();
    let message = if !wrong.is_empty() {
        format!("The model files in {} don't match this version: {}. Use Download Model… to replace them, or Use Model Files… to choose the right files.",
                folder.display(), wrong.join("; "))
    } else if settings.model_removed {
        format!("The model files in {} were deleted. Use Download Model… to fetch them again.", folder.display())
    } else {
        format!("Missing {} in {}. Use Download Model… to fetch the model, or Use Model Files… to choose files you already have.",
                missing.join(" and "), folder.display())
    };
    json!({"state": "missing", "folder": folder_text, "message": message})
}

/// The model at startup: use it where it is, fetch what's missing, or say why nothing can run. Never moves or deletes
/// anything.
fn start_model(app: &AppHandle, shell: &Arc<Shell>) {
    let folder = shell.models_folder();
    let settings = shell.settings.lock().unwrap().clone();
    let folder_state = models::folder_state(&folder, settings.models_volume);
    if models::complete(&folder) {
        clear_model_removed(shell);
        remember_models_volume(shell);
        set_model_state(app, shell, json!({"state": "ready", "folder": folder.display().to_string()}));
        cleanup_old(app);
        measure_then_index(app);
        return;
    }
    match folder_state {
        models::FolderState::Unavailable => {
            set_model_state(app, shell, json!({"state": "unavailable", "folder": folder.display().to_string(),
                "message": format!("The model folder is unavailable: {}", folder.display())}));
            return;
        }
        models::FolderState::WrongVolume => {
            set_model_state(app, shell, json!({"state": "unavailable", "folder": folder.display().to_string(),
                "message": format!("The model folder is on a different disk than when it was chosen: {}", folder.display())}));
            return;
        }
        models::FolderState::NotFolder => {
            set_model_state(app, shell, json!({"state": "unavailable", "folder": folder.display().to_string(),
                "message": format!("The model path isn't a folder: {}", folder.display())}));
            return;
        }
        models::FolderState::Available | models::FolderState::Missing => {}
    }
    // `--models` is a development choice: it isn't the folder the person deleted from, so its download isn't skipped.
    if settings.model_removed && shell.options.models.is_none() {
        set_model_state(app, shell, json!({"state": "missing", "folder": folder.display().to_string()}));
        return;
    }
    set_model_state(app, shell, json!({"state": "checking", "folder": folder.display().to_string()}));
    if let Err(error) = shell.model.run(&shell.download_launch()) {
        model_event(app, json!({"event": "error", "message": error}));
    }
}

/// After the new model is ready, the old folder of a move goes: only the two known files and their partials, retried
/// here and at the next start if Windows still holds one.
fn cleanup_old(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let cleanup = shell.settings.lock().unwrap().model_cleanup.clone();
    let Some(cleanup) = cleanup else { return };
    if models::same_path(Path::new(&cleanup), &shell.models_folder()) {
        let mut settings = shell.settings.lock().unwrap();
        if settings.model_cleanup.as_deref() == Some(&cleanup) {
            settings.model_cleanup = None;
            let _ = settings.save(&shell.settings_path);
        }
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        match models::delete_files(Path::new(&cleanup)) {
            Ok(()) => {
                {
                    let mut settings = shell.settings.lock().unwrap();
                    if settings.model_cleanup.as_deref() == Some(&cleanup) {
                        settings.model_cleanup = None;
                        let _ = settings.save(&shell.settings_path);
                    }
                }
                let _ = app.emit("model-files", json!({"cleanup": cleanup}));
                changed(&app);
            }
            Err(error) => {
                eprintln!("digup-shell: the old model files couldn't be deleted ({cleanup}): {error}");
            }
        }
    });
}

fn model_event(app: &AppHandle, event: Value) {
    if cfg!(debug_assertions) && event["event"] != "progress" {
        println!("model: {event}");
    }
    let shell = app.state::<Arc<Shell>>().inner().clone();
    // A folder change or a delete stops the download on purpose, and a deleted model has none: its last words (or a
    // late progress line) mustn't start another download or make the model look downloading again.
    if shell.models_busy.load(Ordering::SeqCst) || shell.settings.lock().unwrap().model_removed {
        return;
    }
    let before = shell.model_state.lock().unwrap().clone();
    let folder = shell.models_folder().display().to_string();
    let state = match event["event"].as_str().unwrap_or_default() {
        "progress" => {
            let (bytes, total) = (event["all_bytes"].as_f64().unwrap_or(0.0), event["all_total"].as_f64().unwrap_or(1.0));
            json!({"state": "downloading", "folder": folder, "bytes": bytes, "total": total})
        }
        "file" => json!({"state": "downloading", "folder": folder, "from": event["from"]}),
        "verifying" => json!({"state": "checking", "folder": folder}),
        "waiting" => json!({"state": "waiting", "folder": folder}),
        // Where it got to stays shown while it waits to try again.
        "retry" => json!({"state": "downloading", "folder": folder, "bytes": before["bytes"], "total": before["total"],
                           "problem": event["message"]}),
        "done" => {
            shell.model_rerun.store(false, Ordering::SeqCst);
            // A delete or a folder change may have overtaken this download: its files are gone (or its folder isn't the
            // one in use any more). Saying "ready" then would hide that, and the next start would download again.
            if !models::complete(&shell.models_folder()) {
                return;
            }
            remember_models_volume(&shell);
            clear_model_removed(&shell);
            json!({"state": "ready", "folder": folder})
        }
        "error" => json!({"state": "failed", "folder": folder, "message": event["message"]}),
        // The helper ended without saying done or why. The files may all be there (it died after the last one on
        // some Linux systems before 0.7.0-beta.2): run it once more, which verifies them and says done, or goes on.
        "stopped" => {
            if !shell.model_rerun.swap(true, Ordering::SeqCst) && shell.model.run(&shell.download_launch()).is_ok() {
                json!({"state": "checking", "folder": folder})
            } else {
                json!({"state": "failed", "folder": folder, "message": "the download stopped"})
            }
        }
        _ => return,
    };
    let ready = state["state"] == "ready";
    set_model_state(app, &shell, state);
    if ready {
        let _ = app.emit("model-files", json!({"folder": folder}));
        cleanup_old(app);
        measure_then_index(app);
    }
}

/// Whether `costs.json` already holds a speed check with nothing left to do: a result, its device chosen, and the
/// retries done (`checks` 3; `digup speed` times a doubtful check again only below that).
fn speed_check_settled(index: &std::path::Path) -> bool {
    let Ok(text) = std::fs::read_to_string(index.join("costs.json")) else { return false };
    let Ok(costs) = serde_json::from_str::<serde_json::Value>(&text) else { return false };
    let speed = &costs["speed"];
    speed["kinds"].as_object().map(|kinds| !kinds.is_empty()).unwrap_or(false)
        && speed["device"].as_str().is_some()
        && speed["checks"].as_u64().unwrap_or(0) >= 3
}

/// Once the model is in: this computer's speed with the model (`digup speed --model --if-needed`: once, kept beside
/// the index; estimates on Linux and Windows go by it until indexing has measured enough itself), then indexing.
fn measure_then_index(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    start_video_scan(app);
    // A Mac times itself without the model (Metal, and Vision for the OCR that indexing runs there).
    if cfg!(target_os = "macos") {
        return run_index(app);
    }
    // The window opened at start: let the search encoder come up first (a few seconds), so a search made during the
    // startup sync answers at once instead of waiting behind the index helper's workers. The wait is short and bounded,
    // so a broken or unavailable model can't hold indexing.
    if shell.warm_first.swap(false, Ordering::SeqCst) {
        let app = app.clone();
        let shell = shell.clone();
        std::thread::spawn(move || {
            let waiting = Instant::now();
            while !shell.search_warm.load(Ordering::SeqCst) && waiting.elapsed() < Duration::from_secs(15) {
                std::thread::sleep(Duration::from_millis(100));
            }
            measure_then_index(&app);
        });
        return;
    }
    // Nothing to ask: starting the helper would only load llama.cpp's backends to be told the check stands (every
    // launch did that). The helper's own `--if-needed` stays the authority for everything this can't judge.
    if let Some(index) = shell.index_folder() {
        if speed_check_settled(&index) {
            return run_index(app);
        }
    }
    if shell.measuring.swap(true, Ordering::SeqCst) {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        // Setup's folder estimates (walking folders, reading PDFs and media) would slow the check, and DigUp would then
        // take this computer for slower than it is: they go first (two minutes at most).
        let waiting = Instant::now();
        while shell.estimating.load(Ordering::SeqCst) > 0 && waiting.elapsed() < Duration::from_secs(120) {
            std::thread::sleep(Duration::from_millis(250));
        }
        // The check itself waits (a minute at most) for other programs to settle: just after the model's download a
        // virus scanner reads the new files, and at a login everything starts at once.
        let mut command = std::process::Command::new(&shell.options.helper);
        command.args(["speed", "--model", "--if-needed", "--when-quiet", "60", "--json"]).args(shell.index_arguments());
        command.envs(shell.helper_env());
        // Its reply goes to speed.log after what it said on the way (the model's own lines go to the index's worker.log).
        let log = std::fs::OpenOptions::new().create(true).append(true).open(shell.logs.join("speed.log")).ok();
        if let Some(log) = log.as_ref().and_then(|log| log.try_clone().ok()) {
            command.stderr(log);
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        let started = hours::clock(hours::now());
        command.stdout(std::process::Stdio::piped());
        // "Checking this computer's speed…" only once the helper says it is timing: a saved check answers at once, and
        // the window must not claim work that isn't happening.
        let mut reply = json!({"event": "speed", "error": "no reply"});
        match command.spawn() {
            Ok(mut child) => {
                helper::adopt(&child);
                if let Some(stdout) = child.stdout.take() {
                    use std::io::BufRead;
                    for line in std::io::BufReader::new(stdout).lines().map_while(Result::ok) {
                        match serde_json::from_str::<serde_json::Value>(&line) {
                            Ok(value) if value["measuring"].as_bool() == Some(true) => {
                                shell.status.lock().unwrap().measuring = true;
                                changed(&app);
                            }
                            Ok(value) => reply = value,
                            Err(_) => {}
                        }
                    }
                }
                if let Err(error) = child.wait() {
                    reply = json!({"event": "speed", "error": error.to_string()});
                }
            }
            Err(error) => reply = json!({"event": "speed", "error": error.to_string()}),
        }
        if let Some(mut log) = log {
            use std::io::Write;
            let _ = writeln!(log, "speed check from {started}: {reply}");
        }
        if cfg!(debug_assertions) {
            println!("speed: {reply}");
        }
        shell.measuring.store(false, Ordering::SeqCst);
        shell.status.lock().unwrap().measuring = false;
        let _ = app.emit("speed", reply);
        changed(&app);
        run_index(&app);
    });
}

/// Has the search service read the index again: at once when indexing settles, else at most every three seconds.
fn reload(app: &AppHandle, now: bool) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    {
        let mut reloaded = shell.reloaded.lock().unwrap();
        if !now && reloaded.elapsed() < Duration::from_secs(3) {
            return;
        }
        *reloaded = Instant::now();
    }
    tauri::async_runtime::spawn(async move {
        let reply = shell.search.ask(json!({"op": "reload"})).await;
        if cfg!(debug_assertions) {
            println!("search: reload {reply:?}");
        }
    });
}

#[cfg(test)]
mod tests {
    use crate::settings::{RootRule, Settings};

    #[test]
    fn the_window_cannot_move_index_rows_itself() {
        // File changes go through `file_operation`: it holds `index_move` and suppresses the watcher's echo.
        assert!(!crate::ASK_OPS.contains(&"file_op"));
        assert!(crate::ASK_OPS.contains(&"search"));
        assert!(crate::ASK_OPS.contains(&"render"));
        assert!(crate::ASK_OPS.contains(&"visual_groups"));
        assert!(crate::ASK_OPS.contains(&"video_fingerprints"));
    }

    #[test]
    fn a_crash_names_the_file_the_helper_was_reading() {
        let mut reads = Vec::new();
        super::note_reading(&mut reads, "D:/Books/A.pdf");
        super::note_reading(&mut reads, "D:/Books/B.pdf");
        super::note_reading(&mut reads, "D:/Books/A.pdf");   // a picture batch restarts its first file
        assert_eq!(reads, vec!["D:/Books/B.pdf", "D:/Books/A.pdf"]);
        assert_eq!(super::crash_file_text(&reads), " (last file: A.pdf)");
        assert_eq!(super::crash_file_text(&[]), "");
        // More reads than kept: the newest stay, the oldest go.
        for number in 0..12 {
            super::note_reading(&mut reads, &format!("D:/Books/{number}.pdf"));
        }
        assert_eq!(reads.len(), super::RECENT_READS);
        assert_eq!(reads.last().map(String::as_str), Some("D:/Books/11.pdf"));
    }

    #[test]
    fn a_settled_speed_check_is_not_asked_again() {
        let folder = std::env::temp_dir().join(format!("digup-speed-test-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("costs.json");
        let write = |speed: &str| std::fs::write(&path, format!("{{\"speed\":{speed}}}")).unwrap();

        write("{\"kinds\":{\"image\":1},\"device\":\"gpu\",\"checks\":3}");
        assert!(crate::speed_check_settled(&folder));
        // Two checks, still in doubt: the third has to run.
        write("{\"kinds\":{\"image\":1},\"device\":\"gpu\",\"checks\":2,\"doubtful\":true}");
        assert!(!crate::speed_check_settled(&folder));
        // Never timed; no device chosen (an index from before the GPU was compared); a first check.
        write("{}");
        assert!(!crate::speed_check_settled(&folder));
        write("{\"kinds\":{\"image\":1},\"checks\":3}");
        assert!(!crate::speed_check_settled(&folder));
        write("{\"kinds\":{\"image\":1},\"device\":\"gpu\",\"checks\":1}");
        assert!(!crate::speed_check_settled(&folder));
        std::fs::remove_dir_all(&folder).ok();
    }

    #[test]
    fn login_entry_exec_is_replaced() {
        let entry = "[Desktop Entry]\nType=Application\nExec=/home/me/.local/opt/digup/usr/bin/digup-shell --at-login\nName=DigUp\n";
        let fixed = super::with_exec(entry, "\"/home/me/.local/opt/digup/AppRun\" --at-login");
        assert_eq!(fixed, "[Desktop Entry]\nType=Application\nExec=\"/home/me/.local/opt/digup/AppRun\" --at-login\nName=DigUp\n");
    }

    #[test]
    fn an_own_rule_folder_inside_skipped_or_shallow_is_a_search_root_but_an_exact_skip_wins() {
        let mut settings = Settings::default();
        settings.folders = vec!["C:\\Ref".into()];
        settings.skipped = vec!["C:\\Ref\\Skip".into()];
        settings.root_rules.insert("C:\\Ref\\Shallow\\Shots".into(), RootRule::default());
        settings.root_rules.insert("C:\\Ref\\Skip\\Keep".into(), RootRule::default());
        settings.root_rules.insert("C:\\Ref\\Skip\\Off".into(), RootRule::default());
        settings.skipped.push("C:\\Ref\\Skip\\Off".into());
        let roots = super::effective_folders(&settings);
        assert!(roots.contains(&"C:\\Ref".to_string()));
        assert!(roots.contains(&"C:\\Ref\\Shallow\\Shots".to_string()));
        assert!(roots.contains(&"C:\\Ref\\Skip\\Keep".to_string()));
        assert!(!roots.contains(&"C:\\Ref\\Skip\\Off".to_string()));
        // A rule path outside the chosen roots is not turned into a root of its own.
        settings.root_rules.insert("D:\\Elsewhere".into(), RootRule::default());
        assert!(!super::effective_folders(&settings).contains(&"D:\\Elsewhere".to_string()));
    }

    #[test]
    fn fast_start_is_for_a_chosen_folder_only() {
        let mut settings = Settings::default();
        settings.folders = vec!["C:\\Ref".into()];
        settings.root_rules.insert("C:\\Ref".into(),
                                   RootRule { fast_start: Some(true), ..RootRule::default() });
        settings.root_rules.insert("C:\\Ref\\Sub".into(),
                                   RootRule { fast_start: Some(true), ..RootRule::default() });
        settings.root_rules.insert("C:\\Work".into(),
                                   RootRule { fast_start: Some(true), ..RootRule::default() });
        assert_eq!(super::stable_roots(&settings, &settings.folders.clone()), vec!["C:\\Ref"]);
    }

    #[test]
    fn a_scoped_launch_leaves_recheck_for_the_next_full_one() {
        let recheck = std::sync::atomic::AtomicBool::new(true);
        // A scoped helper has --skip-initial-sync, where --recheck is never read: the flag must survive.
        assert!(!super::take_recheck(&recheck, false));
        assert!(recheck.load(std::sync::atomic::Ordering::SeqCst));
        // A full launch is the one that reads it, and clears it.
        assert!(super::take_recheck(&recheck, true));
        assert!(!recheck.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[test]
    fn folder_rules_become_root_rule_arguments_and_empty_ones_are_dropped() {
        let mut settings = Settings::default();
        settings.root_rules.insert("D:\\Photos".into(),
                                   RootRule { kinds: vec!["image".into(), "screenshot".into()], shallow: false,
                                              ..RootRule::default() });
        settings.root_rules.insert("D:\\Records".into(),
                                   RootRule { kinds: vec!["audio".into()], shallow: true, ..RootRule::default() });
        settings.root_rules.insert("D:\\None".into(),
                                   RootRule { kinds: vec!["hologram".into()], shallow: false, ..RootRule::default() });
        settings.root_rules.insert("D:\\All".into(),
                                   RootRule { kinds: Vec::new(), shallow: false, ..RootRule::default() });
        let args = super::rule_arguments(&settings);
        // Each rule is one flag and one JSON object; nothing empty or unknown is sent.
        assert_eq!(args.len(), 4);
        let rules: Vec<serde_json::Value> = args.chunks(2).map(|pair| {
            assert_eq!(pair[0], "--root-rule");
            serde_json::from_str(&pair[1]).unwrap()
        }).collect();
        let photos = rules.iter().find(|rule| rule["root"] == "D:\\Photos").unwrap();
        assert_eq!(photos["kinds"], serde_json::json!(["image", "screenshot"]));
        assert_eq!(photos["shallow"], false);
        // A rule from before the audio bits: no recordings in its kinds, so it reads none.
        assert_eq!(photos["audioTags"], false);
        assert_eq!(photos["audioContent"], false);
        let records = rules.iter().find(|rule| rule["root"] == "D:\\Records").unwrap();
        assert_eq!(records["kinds"], serde_json::json!(["audio"]));
        assert_eq!(records["shallow"], true);
        assert_eq!(records["audioTags"], true);
        assert_eq!(records["audioContent"], true);
        assert!(rules.iter().all(|rule| rule["root"] != "D:\\None" && rule["root"] != "D:\\All"));
    }

    #[test]
    fn recording_tag_types_become_arguments_and_typing_is_forgiven() {
        let mut settings = Settings::default();
        settings.tag_types = vec!["mp3".into(), "m4a".into()];
        assert_eq!(super::tag_arguments(&settings), vec!["--tag-type", "mp3", "--tag-type", "m4a"]);
        // What is typed becomes the same list both fields keep: dots, case, commas and spaces forgiven.
        assert_eq!(super::type_list(" .MP3, m4a  ,, "), vec!["mp3", "m4a"]);
    }

    #[test]
    fn a_repoint_moves_paths_under_the_old_folder_only() {
        assert_eq!(super::repoint_path("C:/Photos/a.jpg", "C:\\Photos", "D:/Media"),
                   Some("D:/Media/a.jpg".to_string()));
        assert_eq!(super::repoint_path("C:/Photos/sub/b.jpg", "C:/Photos", "D:/Media/"),
                   Some("D:/Media/sub/b.jpg".to_string()));
        assert_eq!(super::repoint_path("C:/Photos", "C:/Photos", "D:/Media"), Some("D:/Media".to_string()));
        assert_eq!(super::repoint_path("C:/Photosx/a.jpg", "C:/Photos", "D:/Media"), None);
        assert_eq!(super::repoint_path("C:/Other/a.jpg", "C:/Photos", "D:/Media"), None);
    }

    #[test]
    fn rules_at_add_time_keep_only_chosen_folders_under_their_spelling() {
        let folders = vec!["C:\\Photos".to_string(), "D:/Music".to_string()];
        let mut sent = std::collections::BTreeMap::new();
        // Typed with another spelling and case: the rule lands on the folder as it is stored.
        sent.insert("c:/photos".to_string(), RootRule { kinds: vec!["image".into(), "hologram".into()], shallow: false,
                                                       audio_tags: Some(false), audio_content: Some(false),
                                                       skip_types: Vec::new(), ..RootRule::default() });
        // Everything, and nothing below it: only the shallow part is a rule.
        sent.insert("D:/Music".to_string(), RootRule { kinds: Vec::new(), shallow: true,
                                                       audio_tags: Some(true), audio_content: Some(true),
                                                       skip_types: Vec::new(), ..RootRule::default() });
        // A folder that isn't being added, and a rule that says everything: both dropped.
        sent.insert("E:/Elsewhere".to_string(), RootRule { kinds: vec!["video".into()], shallow: true,
                                                           audio_tags: Some(true), audio_content: Some(true),
                                                           skip_types: Vec::new(), ..RootRule::default() });
        sent.insert("D:/Music/Sub".to_string(), RootRule { kinds: Vec::new(), shallow: false,
                                                           audio_tags: Some(true), audio_content: Some(true),
                                                           skip_types: Vec::new(), ..RootRule::default() });
        let rules = super::rules_for(&folders, sent);
        assert_eq!(rules.len(), 2);
        assert_eq!(rules["C:\\Photos"].kinds, vec!["screenshot", "image"]);
        assert!(!rules["C:\\Photos"].shallow);
        assert_eq!(rules["D:/Music"].kinds, Vec::<String>::new());
        assert!(rules["D:/Music"].shallow);
    }

    #[test]
    fn an_explicit_default_rule_is_kept_and_sent_as_a_rule_of_its_own() {
        let mut settings = Settings::default();
        settings.root_rules.insert("C:/Parent/Child".into(),
                                   RootRule { explicit: true, ..RootRule::default() });
        let args = super::rules_to_arguments(&settings.root_rules);
        assert_eq!(args.len(), 2);
        let payload: serde_json::Value = serde_json::from_str(&args[1]).unwrap();
        assert_eq!(payload["root"], "C:/Parent/Child");
        assert_eq!(payload["explicit"], serde_json::json!(true));
        // Setup keeps an explicit default rule too, while an old empty non-explicit one stays no rule.
        let folders = vec!["C:/Parent".to_string()];
        let mut sent = std::collections::BTreeMap::new();
        sent.insert("C:/Parent/Child".to_string(), RootRule { explicit: true, ..RootRule::default() });
        sent.insert("C:/Parent/Old".to_string(), RootRule::default());
        let rules = super::rules_for(&folders, sent);
        assert!(rules.get("C:/Parent/Child").is_some_and(|rule| rule.explicit));
        assert!(!rules.contains_key("C:/Parent/Old"));
    }

    #[test]
    fn a_folder_rule_carries_its_skipped_types() {
        let mut rules = std::collections::BTreeMap::new();
        rules.insert("C:/Photos".to_string(), RootRule {
            kinds: vec!["image".into()], shallow: false, audio_tags: Some(false), audio_content: Some(false),
            skip_types: vec!["html".into(), "log".into()], ..RootRule::default()
        });
        let args = super::rules_to_arguments(&rules);
        assert_eq!(args.len(), 2);
        let payload: serde_json::Value = serde_json::from_str(&args[1]).unwrap();
        assert_eq!(payload["skipTypes"], serde_json::json!(["html", "log"]));
        assert_eq!(payload["kinds"], serde_json::json!(["image"]));
        // A rule that only skips types is still a rule.
        let mut only = std::collections::BTreeMap::new();
        only.insert("C:/All".to_string(), RootRule {
            skip_types: vec!["html".into()], ..RootRule::default()
        });
        assert_eq!(super::rules_to_arguments(&only).len(), 2);
    }

    #[test]
    fn the_audio_bits_put_audio_into_the_folder_kinds() {
        // Both bits: recordings are in the kinds, whatever the page sent for them.
        let rule = super::clean_rule(vec!["image".into()], false, true, true, Vec::new(), None, None, None, false, None).unwrap();
        assert_eq!(rule.kinds, vec!["screenshot", "image", "audio"]);
        assert_eq!(rule.audio_tags, Some(true));
        assert_eq!(rule.audio_content, Some(true));
        // Neither: recordings leave the kinds, and nothing else is left but the depth rule.
        let off = super::clean_rule(vec!["audio".into()], true, false, false, Vec::new(), None, None, None, false, None).unwrap();
        assert_eq!(off.kinds, Vec::<String>::new());
        assert!(off.shallow);
        // Everything, all the way down: no rule at all, so the crawl is the ordinary one.
        let all = vec!["screenshot".into(), "image".into(), "pdf".into(), "doc".into(), "video".into()];
        assert!(super::clean_rule(all, false, true, true, Vec::new(), None, None, None, false, None).is_none());
        // A folder that skips a type keeps a rule even when it takes every kind, all the way down.
        let skipping = super::clean_rule(vec!["screenshot".into(), "image".into(), "pdf".into(), "doc".into(),
                                              "video".into()], false, true, true,
                                         vec![" .HTML, log ".into()], None, None, None, false, None).unwrap();
        assert_eq!(skipping.skip_types, vec!["html", "log"]);
        assert!(skipping.shallow == false);
    }

    #[test]
    fn a_pictures_look_and_text_are_bits_of_their_own() {
        let all = vec!["screenshot".into(), "image".into(), "pdf".into(), "doc".into(), "video".into()];
        // Every kind, but the words of every picture and no look: the rule keeps the bits and no kinds (all kinds).
        let text_only = super::clean_rule(all.clone(), false, true, true, Vec::new(),
                                          Some("all".into()), Some(false), None, false, None).unwrap();
        assert_eq!(text_only.ocr_pictures.as_deref(), Some("all"));
        assert_eq!(text_only.looks_pictures, Some(false));
        assert!(text_only.kinds.is_empty());
        // Images on, OCR off, every kind, all the default way: no rule at all.
        assert!(super::clean_rule(all, false, true, true, Vec::new(),
                                  Some("off".into()), Some(true), None, false, None).is_none());
        // Neither: the picture kinds leave, and the rule still says why.
        let none = super::clean_rule(vec!["pdf".into(), "doc".into(), "video".into()], false, false, false,
                                     Vec::new(), Some("off".into()), Some(false), None, false, None).unwrap();
        assert_eq!(none.kinds, vec!["pdf", "doc", "video"]);
        assert_eq!(none.ocr_pictures, None);
        assert_eq!(none.looks_pictures, Some(false));
        // Scans: a rule of its own, with the pictures read the default way.
        let scans = super::clean_rule(Vec::new(), false, false, false, Vec::new(), None, None, None, true, None).unwrap();
        assert_eq!(scans.ocr_scans, Some(true));
        // The bits reach the engine's argument, and a rule that says nothing about them sends neither key.
        let mut rules = std::collections::BTreeMap::new();
        rules.insert("C:/Pics".to_string(), text_only);
        let payload: serde_json::Value = serde_json::from_str(&super::rules_to_arguments(&rules)[1]).unwrap();
        assert_eq!(payload["ocrPictures"], serde_json::json!("all"));
        assert_eq!(payload["looksPictures"], serde_json::json!(false));
        let mut plain = std::collections::BTreeMap::new();
        plain.insert("C:/Pics".to_string(), RootRule { kinds: vec!["image".into()], ..RootRule::default() });
        let payload: serde_json::Value = serde_json::from_str(&super::rules_to_arguments(&plain)[1]).unwrap();
        assert!(payload.get("ocrPictures").is_none() && payload.get("looksPictures").is_none()
                && payload.get("ocrScans").is_none());
    }

    #[test]
    fn a_folders_faces_bit_is_its_own() {
        // Faces follow the look unless the folder says otherwise; off is the only value worth storing.
        let off = super::clean_rule(vec!["image".into()], false, false, false, Vec::new(), None, None, None, false,
                                     Some(false)).unwrap();
        assert_eq!(off.faces_pictures, Some(false));
        let mut rules = std::collections::BTreeMap::new();
        rules.insert("C:/Pics".to_string(), off);
        let payload: serde_json::Value = serde_json::from_str(&super::rules_to_arguments(&rules)[1]).unwrap();
        assert_eq!(payload["facesPictures"], serde_json::json!(false));
        // The same folder with faces on is no rule at all.
        assert!(super::clean_rule(Vec::new(), false, true, true, Vec::new(), None, None, None, false,
                                  Some(true)).is_none());
        // A fast-start folder keeps a rule even when everything else is the default.
        let fast = super::clean_rule_with_fast_start(Vec::new(), false, true, true, Vec::new(), None, None, None,
                                                     false, None, Some(true)).unwrap();
        assert_eq!(fast.fast_start, Some(true));
    }

    #[test]
    fn a_folders_video_reading_is_its_own() {
        // Only video, the default pictures/documents off: keyframes, 300 frames, no soundtrack.
        let rule = super::clean_rule_with_video(vec!["video".into()], false, false, false, Vec::new(),
                                                Some("off".into()), Some(false), Some(false), false, None, None,
                                                Some("keyframes".into()), Some(300), Some(false)).unwrap();
        assert_eq!(rule.kinds, vec!["video"]);
        assert_eq!(rule.video_scan.as_deref(), Some("keyframes"));
        assert_eq!(rule.video_max_frames, Some(300));
        assert_eq!(rule.video_sound, Some(false));
        let mut rules = std::collections::BTreeMap::new();
        rules.insert("C:/Films".to_string(), rule);
        let payload: serde_json::Value = serde_json::from_str(&super::rules_to_arguments(&rules)[1]).unwrap();
        assert_eq!(payload["videoScan"], serde_json::json!("keyframes"));
        assert_eq!(payload["videoMaxFrames"], serde_json::json!(300));
        assert_eq!(payload["videoSound"], serde_json::json!(false));
        // Default video choices keep no rule and no JSON keys.
        assert!(super::clean_rule_with_video(Vec::new(), false, true, true, Vec::new(), None, None, None, false,
                                             None, None, Some("full".into()), Some(1200), Some(true)).is_none());
        let plain = super::clean_rule_with_video(vec!["video".into()], false, false, false, Vec::new(),
                                                 Some("off".into()), Some(false), Some(false), false, None, None,
                                                 Some("full".into()), Some(1200), Some(true)).unwrap();
        assert!(plain.video_scan.is_none() && plain.video_max_frames.is_none() && plain.video_sound.is_none());
        let mut plain_rules = std::collections::BTreeMap::new();
        plain_rules.insert("C:/Films".to_string(), plain);
        let payload: serde_json::Value = serde_json::from_str(&super::rules_to_arguments(&plain_rules)[1]).unwrap();
        assert!(payload.get("videoScan").is_none() && payload.get("videoMaxFrames").is_none()
                && payload.get("videoSound").is_none());
        // A folder that leaves videos out drops video choices from its rule.
        let pictures = super::clean_rule_with_video(vec!["image".into()], false, false, false, Vec::new(),
                                                    Some("off".into()), Some(true), Some(false), false, None, None,
                                                    Some("keyframes".into()), Some(300), Some(false)).unwrap();
        assert_eq!(pictures.kinds, vec!["screenshot", "image"]);
        assert!(pictures.video_scan.is_none() && pictures.video_max_frames.is_none() && pictures.video_sound.is_none());
        // A rule only changing a video bit is still a rule.
        let keyframes_only = super::clean_rule_with_video(vec!["video".into()], false, false, false, Vec::new(),
                                                          Some("off".into()), Some(false), Some(false), false, None,
                                                          None, Some("keyframes".into()), None, None).unwrap();
        assert_eq!(keyframes_only.video_scan.as_deref(), Some("keyframes"));
        // Setup's Save rebuilds the rule list for the chosen trees: the video bits survive it.
        let folders = vec!["C:\\Films".to_string()];
        let mut sent = std::collections::BTreeMap::new();
        sent.insert("C:\\Films".to_string(), keyframes_only);
        let kept = super::rules_for(&folders, sent);
        assert_eq!(kept["C:\\Films"].video_scan.as_deref(), Some("keyframes"));
    }

    #[test]
    fn a_documents_look_and_text_are_bits_of_their_own() {
        let docs = vec!["pdf".into(), "doc".into(), "video".into()];
        // Documents off, OCR Documents on: only PDFs, for their scans' text; text documents leave.
        let scan = super::clean_rule(docs.clone(), false, false, false, Vec::new(), Some("off".into()),
                                     Some(false), Some(false), true, None).unwrap();
        assert_eq!(scan.kinds, vec!["pdf", "video"]);
        assert_eq!(scan.looks_documents, Some(false));
        assert_eq!(scan.ocr_scans, Some(true));
        // Documents on with scans: documents and their scans; the default documents bit needs no key.
        let both = super::clean_rule(docs, false, false, false, Vec::new(), Some("off".into()),
                                     Some(false), Some(true), true, None).unwrap();
        assert_eq!(both.kinds, vec!["pdf", "doc", "video"]);
        assert_eq!(both.looks_documents, None);
        assert_eq!(both.ocr_scans, Some(true));
    }

    #[test]
    fn rules_at_setup_time_keep_a_subfolder_rule_and_its_ocr() {
        // The setup sends every rule it knows for a chosen folder's tree, so a subfolder's own rule (and its OCR
        // choice) survives saving the window.
        let folders = vec!["C:\\Photos".to_string()];
        let mut sent = std::collections::BTreeMap::new();
        sent.insert("C:\\Photos\\Screenshoot".to_string(), RootRule {
            kinds: vec!["image".into(), "screenshot".into()], shallow: false,
            audio_tags: Some(false), audio_content: Some(false), skip_types: Vec::new(),
            ocr_pictures: Some("all".into()), looks_pictures: None, looks_documents: None, ocr_scans: Some(true),
            faces_pictures: None,
            fast_start: None,
            ..RootRule::default()
        });
        let rules = super::rules_for(&folders, sent);
        let rule = rules.get("C:\\Photos\\Screenshoot").expect("the subfolder's rule is kept");
        assert_eq!(rule.ocr_pictures.as_deref(), Some("all"));
        assert_eq!(rule.ocr_scans, Some(true));
    }

    #[test]
    fn a_frame_name_says_which_moment_and_stays_a_name() {
        assert_eq!(super::frame_name(std::path::Path::new(r"D:\Films\Yellow car.mkv"), 3725.4),
                   "Yellow car — 01-02-05.jpg");
        assert_eq!(super::frame_name(std::path::Path::new("C:/a/b/shot.ts"), 0.0), "shot — 00-00-00.jpg");
        // A colon, a star and a question mark can't be in a Windows name; trailing spaces and dots go.
        assert_eq!(super::frame_name(std::path::Path::new("what: a *film? .mp4"), 59.6), "what- a -film- — 00-00-59.jpg");
    }

    #[test]
    fn a_path_inside_a_folder_is_found_without_case() {
        assert!(super::inside("C:/One/Photos", "C:/One/Photos"));
        assert!(super::inside("C:/One/Photos/a.jpg", "C:/One/Photos/"));
        assert!(!super::inside("C:/One/Photoshop/a.jpg", "C:/One/Photos"));
        assert!(!super::inside("C:/One", "C:/One/Photos"));
        // Windows compares paths without case (`FolderSelection.isInside` does too).
        #[cfg(windows)]
        assert!(super::inside("c:/one/photos/a.jpg", "C:/One/Photos"));
        // A folder picked with / and a root saved with \ are the same place.
        #[cfg(windows)]
        assert!(super::inside("C:\\One\\Photos\\a.jpg", "C:/One/Photos"));
        #[cfg(windows)]
        assert!(super::inside("C:/One/Photos", "C:\\One\\Photos\\"));
    }
}
