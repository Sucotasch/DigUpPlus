// DigUp Plus's window on Windows and Linux (tried out on the Mac first), for the searches the panel is too small for: kind
// filters with what the query found of each kind, the results as a grid of pictures (code as a list), the selected
// one in a preview pane with why it matched, and a status bar with indexing. Before a search it shows the home:
// examples to try, what's indexed, the shortcut. The Mac app's search window (Sources/DigUpApp/SearchWindow.swift) is
// the reference; the helper (`digup search-service`) does the work, and results.js has what a result says.
"use strict";

const TYPING_PAUSE = 120;   // ms after the last keystroke until the search runs (the query was embedded meanwhile)
const LIMIT = 120;          // the first page, as before: the window opens on the best results at once
// The Images filter's cosine layers, by profile (Settings → Search → Images): shown at once, the middle folded as
// weaker matches, and the tail behind its own fold. The standard cutoffs come from live results (2026-10-27, 3 772
// images): 0.648 is where "not quite" begins for Asian and Anime, 0.600 where their single irrelevant images end. A
// query whose whole scale sits lower has both moved down under its own top picture — the engine decides that
// (`Searcher.tierMinVisible`) and returns the pair it used, so the list and the chips can't disagree.
const IMAGE_TIER_PROFILES = {
  standard: { visible: 0.648, weak: 0.600 },
  loose: { visible: 0.600, weak: 0.550 },     // more weaker matches: a small or uneven collection
  strict: { visible: 0.680, weak: 0.640 },    // fewer: only what's clearly close
};
const PAGE_SIZE = 300;      // later pages: measured at ~13–18 ms of DOM each
const MORE_MARGIN = 400;    // px from the end of the list that asks for the next page
const FILTERS = [
  { key: "images", title: "Images", kinds: ["image", "screenshot"], section: "images", icon: "image" },
  { key: "ocr", title: "OCR", section: "ocr", icon: "screenshot" },
  { key: "documents", title: "Documents", kinds: ["pdf", "doc"], section: "documents", icon: "doc" },
  { key: "video", title: "Video", kinds: ["video"], icon: "video" },
  { key: "audio", title: "Audio", kinds: ["audio"], icon: "audio" },
];
const FILTER_OF_KIND = { screenshot: "images", image: "images", pdf: "documents", doc: "documents", video: "video",
                         audio: "audio" };
/// What the tick boxes, Select All and Move To/Copy To/Delete work on: every result that is a file handled by hand —
/// pictures, recordings, videos, PDFs and documents. Code search has its own index and stays out.
const MEDIA = new Set(["screenshot", "image", "video", "audio", "pdf", "doc"]);
/// The table's columns, in order; Properties is what the other columns don't say (a picture's size, a PDF's pages…).
const COLUMNS = [
  { key: "name", title: "Name" },
  { key: "size", title: "Size" },
  { key: "type", title: "Type" },
  { key: "date", title: "Date" },
  { key: "properties", title: "Properties" },
];
const EXAMPLES = [
  ["a screenshot of an error message", "ocr"], ["receipt", "documents"], ["whiteboard notes", "images"],
  ["someone laughing", "audio"], ["a dog on the beach", "video"], ["slides about the budget", "documents"],
];
/// What the home counts, in this order: "104 pictures, 25 PDFs…"
const KIND_ORDER = ["pictures", "pdf", "doc", "audio", "video", "code"];
const COUNTED = { pictures: ["picture", "pictures"], pdf: ["PDF", "PDFs"],
                  doc: ["document", "documents"], audio: ["audio file", "audio files"], video: ["video", "videos"],
                  code: ["code file", "code files"] };
const SEARCH_ICON = '<svg viewBox="0 0 24 24"><circle cx="10" cy="10" r="6.5"/><path d="M15 15 L20.5 20.5"/></svg>';

const $ = (id) => document.getElementById(id);
const $query = $("query"), $content = $("content"), $side = $("side"), $splitter = $("splitter"), $kinds = $("kinds"), $expr = $("expr"), $menu = $("menu");
const $batch = $("batch"), $batchSummary = $("batch-summary"), $batchToggle = $("batch-toggle");
const $modal = $("modal"), $report = $("report");
const $announce = $("announce"), $more = $("more-results"), $moreCount = $("more-count");

/// The paths `paintSelection` last drew as chosen; null when the next paint must go over every cell (the grid was
/// rebuilt, or more cells were added).
let painted = null;
/// The latest grouping request: a reply from an older one must not redraw the list after a newer page or a newer
/// search has already asked (two replies in flight made the window jump twice).
let groupToken = 0;
/// The look-alike line's poll while video fingerprints are read in the background.
let groupPoll = null;

const state = {
  query: "",
  tagTerms: [],         // the tag expression chips: [{ name, op: "and" | "or" | "not" }], left to right
  exprExpanded: false,  // whether an expression longer than EXPR_VISIBLE chips is shown in full
  exprTotal: 0,         // section_totals["all"] of the expression: files across every kind filter
  searchKey: null,      // text, tag terms, filter and Find similar of the results on screen: a rerun keeps the ticks
  sideToken: 0,         // the side pane's tag request, so a late answer for another file is dropped
  tagCounts: null,      // the autocomplete list, fetched once and after a tag change
  favoriteTags: new Set(loadTagPreference("favoriteTags")),
  recentTags: loadTagPreference("recentTags"),
  filter: "images",     // the window opens on Images (this fork's home ground); null is All files
  text: "",             // what was searched (without "code:")
  ranked: [],           // the strong results, best first
  weaker: [],           // below half the best one's score: folded
  counts: {},           // results of each filter for the query, whatever the filter (the chips' numbers)
  meaning: true,        // the results matched by meaning too (false: words only)
  warming: false,       // words only because the vectors are still loading (they arrive with a "vectors" event)
  ready: 0,             // the helper's ready events (model and vectors), so a reply can tell one arrived meanwhile
  hasResults: false,    // the results of the query in the field are in
  total: 0,             // files in the whole ranking (the engine's total; the helper may filter a few)
  strongTotal: 0,       // of those, the strong ones, over the whole ranking
  nextOffset: 0,        // where the next page starts in the ranking; moves by the helper's `consumed`
  matchesGeneration: null,   // the helper's index generation this list came from
  like: null,                // "Find similar": the file whose own vector is the query
  loadingMore: false,
  pageError: null,      // the last page's error, beside the button; the loaded results stay
  codePhase: null,      // "hint": "code:" alone; "off": no code folders
  selection: null,      // a result's path
  selected: new Set(),  // the files chosen for Move To, Copy To or Delete (their paths; every file kind but code)
  anchor: null,         // where a Shift-click or Shift-arrow range starts
  busy: null,           // the file operation under way: {id, kind, done, total, bytes, size, path}
  sheet: false,         // a sheet is up: a confirmation, or an operation's progress
  note: null,           // what the status bar says for a moment after an operation
  showWeaker: false,
  tc: null,             // Total Commander's program (Settings → General): the batch bar's two buttons, when found
  // Find similar's look-alike groups (Settings → Search): the lists the helper found, each starting with the picture
  // to show; which of them are open; and how many pictures are still getting a fingerprint.
  groups: null,
  groupsByPath: null,
  groupHits: null,       // the whole group's rows outside the query result (path -> a hit built from the index)
  rank: new Map(),       // where each shown result sits now: a group's head is its first member here
  groupOpen: new Map(),
  expandAll: false,
  grouping: true,
  groupingEverywhere: false,   // Settings: group look-alikes in every search, not only Find similar
  onlyGroups: false,     // Find similar: leave the pictures that look like nothing else out of the list
  groupDifference: 6,
  videoGrouping: true,   // Settings: group duplicate videos in the Video chip's searches
  groupVideoDifference: 22,   // percent of the sampled-frame fingerprint: the measured default
  groupingPending: 0,    // pictures without a fingerprint
  groupVideoPending: 0,  // videos without a fingerprint
  groupVideoWorking: false,
  groupVideoFailed: 0,
  tiered: false,        // the list is the Images filter's cosine layers (visible / weaker / hidden)
  tierCutoffs: null,    // {visible, weak} the layers are cut on (the defaults, or lowered for a low-scale query)
  hidden: [],           // images under the weak cutoff: shown only when their fold is opened
  hiddenTotal: 0,       // of those, how many the whole image ranking has (the helper's count)
  hiddenOffset: 0,      // where the next hidden page starts
  showHidden: false,
  loadingHidden: false,
  hiddenError: null,
  showsPreview: true,
  sideMode: "preview",  // the right column: the selected file's preview, or the browser of every tag
  browserToken: 0,      // the tag browser's counts request, so a late answer for a closed pane is dropped
  view: "grid",         // how the results are shown: a grid of pictures, or a table (code stays a list)
  sort: null,           // the table's column and direction: { key, desc }; null keeps the best match first
  navigated: false,     // the selection was moved by the arrow keys or a click since the last edit: ← → move it then
  generation: 0,
  stale: false,         // the index changed since this search: a dot on Refresh, not a redraw
  timer: null,
  startupSince: 0,     // when the spinner for the first results went up (the note shows the seconds)
  error: null,
  info: { folders: [], hotkey: null, hasCode: false },
  app: {},              // indexing and the model, from the shell (status.rs): line, progress, caveat, counts
  indexed: null,        // files indexed of each kind (the home)
};
let debugPending = false;
let resultSeq = 0;   // ids for the results a screen reader follows through the field
let refreshTagBrowser = null;   // the open tag browser's repaint, when a change comes from outside its rows
let tagCountsPending = false;   // one tag_counts request at a time
let exprDragMovedAt = 0;        // when a drag reordered a chip: the click that follows it is the drag, not a menu

// MARK: Searching

function isCode() {
  return state.filter === "code" || /^code:/i.test(state.query.trim());
}

/// The same tag-word parser as `SearchText.tagTerms`: one leading `+`/`-` sets the operator, then `tag:` and a
/// non-empty name make a term; anything else stays a word of the text query.
function parseTagText(text) {
  const terms = [], words = [];
  for (const word of String(text || "").split(/\s+/).filter(Boolean)) {
    let body = word, op = "and";
    if (body.startsWith("+")) { op = "or"; body = body.slice(1); }
    else if (body.startsWith("-")) { op = "not"; body = body.slice(1); }
    if (body.length > 4 && body.slice(0, 4).toLowerCase() === "tag:") {
      const name = body.slice(4);
      if (name && name !== "-" && name !== "+") { terms.push({ name, op }); continue; }
    }
    words.push(word);
  }
  return { terms, text: words.join(" ") };
}

function hasTagFilter() {
  return state.tagTerms.length > 0;
}

function tagNamesOf(terms) {
  return terms.map((term) => term.name);
}

function tagInExpression(name) {
  return state.tagTerms.some((term) => sameTagName(term.name, name));
}

/// The first term's `+` has nothing to add to: it is the same as `and` (the server normalizes it too).
function normalizeTagTerms() {
  if (state.tagTerms.length && state.tagTerms[0].op === "or") state.tagTerms[0].op = "and";
}

/// The key that decides whether a rerun is the same query (keeps ticks and cursor) or a new one (clears them).
/// Text `tag:` words are normalized to the same key as their converted chips, so Enter after typing one keeps the list.
function currentSearchKey() {
  const typed = state.query.trim();
  const code = isCode();
  const text = /^code:/i.test(typed) ? typed.slice(5).trim() : typed;
  const parsed = parseTagText(text);
  const terms = [...state.tagTerms, ...parsed.terms].map((term) => ({ ...term }));
  if (terms.length && terms[0].op === "or") terms[0].op = "and";
  return [code ? "code" : "", state.filter ?? "", state.like ?? "", parsed.text,
          ...terms.map((term) => `${term.op}:${term.name}`)].join("\u0000");
}

/// The query or the filter changed: after a short pause in typing, the search. A filter click isn't typing, so it
/// searches at once (`immediate`) — the pause exists for the encoder's per-keystroke embed, which a click doesn't make.
function run(immediate = false) {
  const generation = ++state.generation;
  clearTimeout(state.timer);
  state.navigated = false;
  state.error = null;
  state.note = null;       // a search's count is what matters now, not the last operation's line; its report stays
  state.startupSince = 0;  // the spinner, when it goes up, starts the seconds
  state.loadingMore = false;
  state.pageError = null;
  state.stale = false;   // a new/repeated search is a new snapshot
  // A committed search (Enter, Refresh, a click) turns typed `tag:` words into expression chips and leaves only the
  // words in the field; before the key is computed, so the normalized key keeps ticks and scroll.
  if (immediate && convertTagWords()) normalizeTagTerms();
  const typed = state.query.trim();
  const code = isCode();
  const text = /^code:/i.test(typed) ? typed.slice(5).trim() : typed;
  const textTagTerms = parseTagText(text).terms;
  const queryWords = parseTagText(text).text.trim();
  // A tag-only list (no query words) is flat: newest first, no meaning vector, no layers. With words in the field the
  // ordinary meaning ranking stays, including the Images cosine layers and their hidden tail; code search ignores tags.
  const flat = !code && !queryWords && (state.tagTerms.length > 0 || textTagTerms.length > 0);
  // A rerun of what is already on screen (the index moved, the model became ready, a page found a newer generation)
  // must not throw away the person's ticks: only a different search or filter starts with nothing chosen.
  const searchKey = currentSearchKey();
  const sameQuery = searchKey === state.searchKey;
  // A rerun keeps the list the person has, not just its first page: asking for the rows already loaded puts the
  // cursor and the ticks back where they were instead of hiding them below page one.
  const restore = sameQuery ? state.nextOffset : 0;
  const previous = state.selection;
  const wasChosen = state.selected.size;
  if (!sameQuery) clearSelection(false);
  // Ticks belong to what is visible: a new search may hide them in weak or hidden results, so they go - said out loud.
  if (wasChosen && !sameQuery) setNote(`Selection cleared: ${countOf(wasChosen, "file")} chosen, and the search changed`);
  // Find similar's look-alike groups belong to the query that is going; a new one starts them fresh. A rerun keeps
  // the groups the person opened, so nothing folds under them on its own.
  if (!sameQuery) {
    clearGroups();
    state.groupOpen.clear();
    state.expandAll = false;
  }
  state.codePhase = null;
  if ((!typed && !hasTagFilter()) || (code && (!state.info.hasCode || !text))) {
    Object.assign(state, { ranked: [], weaker: [], counts: {}, hasResults: false, selection: null, like: null,
                           total: 0, strongTotal: 0, exprTotal: 0, nextOffset: 0, matchesGeneration: null,
                           searchKey, tiered: false, tierCutoffs: null, hidden: [], hiddenTotal: 0,
                           hiddenOffset: 0, showHidden: false, loadingHidden: false, hiddenError: null,
                           loadingMore: false, pageError: null });
    if (typed) state.codePhase = state.info.hasCode ? "hint" : "off";
    clearGroups();
    render();
    return;
  }
  // A stale page from an earlier query must never be asked for: reset the paging while the old results stay on screen.
  Object.assign(state, { total: 0, strongTotal: 0, nextOffset: 0, matchesGeneration: null });
  if (text) ask({ op: "embed_ahead", q: text, code }).catch(() => {});
  // Results of an earlier query stay until these are in; with none to show, a spinner.
  renderBar();
  renderPagination();
  renderStatus();
  if (!state.hasResults) renderContent();
  const filter = FILTERS.find((item) => item.key === state.filter);
  state.timer = setTimeout(async () => {
    // An encoder that idled out reloads on the first meaning search (1–5 s, measured): say so instead of showing
    // nothing. Every filter now embeds the query: the chips' numbers come from the ordinary ranking, OCR's page alone
    // stays a words search (the engine keeps its section words-only).
    const usesMeaning = Boolean(text) && !state.like;
    const preparing = usesMeaning ? setTimeout(() => setNote("Preparing the model…"), 600) : null;
    try {
      const filtered = Boolean(filter) && !code;
      // The Images filter is shown in cosine layers. Its cutoffs are asked for in every search: the helper lowers them
      // under the query's own top picture when it must, and returns the pair it cut on, so the list, its folds and the
      // chips read one decision.
      const layered = filtered && filter.key === "images" && !flat;
      const base = imageTiers();
      // One request: the filter's page and, from the whole ranking, the numbers on every chip. The OCR filter's page
      // is words-only (the engine's rule for that section), but the query is still embedded, because the other chips'
      // numbers come from the ordinary ranking.
      const readyAt = state.ready;
      const all = await ask({ op: "search", q: text, code, meaning: Boolean(text) && !state.like,
                              ...(state.tagTerms.length ? { tag_expression: state.tagTerms } : {}),
                              limit: sameQuery ? Math.max(LIMIT, restore) : LIMIT,
                              tier_cutoffs: [base.visible, base.weak],
                              ...(filter?.kinds ? { kinds: filter.kinds } : {}),
                              ...(filter?.section ? { section: filter.section } : {}),
                              ...(state.like && !code ? { like: state.like } : {}),
                              ...(layered ? { by_cosine: true } : {}) });
      const shown = all;
      const tiers = shown.tier_counts ?? null;
      const cutoffs = layered
        ? (shown.tier_cutoffs ? { visible: shown.tier_cutoffs[0], weak: shown.tier_cutoffs[1] } : base)
        : null;
      if (generation !== state.generation) return;
      // The chips count the whole query, the same on every request: a click can't rewrite them. A helper too old to
      // send its totals falls back to this page's kind counts.
      const counts = countsOfReply(all, all.hits.slice(0, all.strong));
      const visible = [], weak = [];
      for (const hit of shown.hits) (tierOf(hit, layered ? cutoffs : null) === "visible" ? visible : weak).push(hit);
      const layers = layered && tiers != null;
      Object.assign(state, { counts, text, searchKey, meaning: shown.meaning, warming: shown.warming === true,
                             hasResults: true,
                             // A kind filter asks for every result of that kind, so its weaker tail starts open. The
                             // All view keeps the fold: there the weak results are noise around unrelated kinds.
                             // A rerun keeps whatever fold the person had open.
                             showWeaker: flat || (sameQuery ? state.showWeaker : Boolean(filter) && !code),
                             ranked: flat ? shown.hits : layers ? visible : shown.hits.slice(0, shown.strong),
                             weaker: flat ? [] : layers ? weak : shown.hits.slice(shown.strong),
                             tiered: layers, tierCutoffs: cutoffs,
                             hidden: sameQuery ? state.hidden : [],
                             hiddenTotal: layers ? tiers.hidden : 0,
                             hiddenOffset: sameQuery ? state.hiddenOffset : 0,
                             showHidden: sameQuery ? state.showHidden : false,
                             hiddenError: sameQuery ? state.hiddenError : null,
                             loadingHidden: sameQuery ? state.loadingHidden : false,
                             total: shown.total ?? shown.hits.length,
                             exprTotal: Number(shown.section_totals?.all ?? shown.total ?? shown.hits.length) || 0,
                             strongTotal: flat ? shown.total ?? shown.hits.length
                               : layers ? tiers.visible : shown.strong_total ?? shown.strong,
                             nextOffset: shown.next_offset ?? shown.hits.length,
                             matchesGeneration: shown.generation ?? null, loadingMore: false, pageError: null });
      // The model or the vectors became ready while this request was in flight (the helper's event can reach the page
      // first): this answer is words only, so ask again rather than leave that on screen.
      if (state.warming && state.ready !== readyAt) {
        // The first answer was words only because the model was still loading: ask again now that it is ready. The
        // rerun keeps the loaded rows, the scroll, the folds and the person's cursor and ticks.
        run();
        return;
      }
      // A new query starts at its best result; the same query keeps the cursor exactly where the person left it.
      if (!sameQuery || !state.selection) state.selection = rows()[0]?.path ?? null;
      const scroll = sameQuery ? $content.scrollTop : null;
      render();
      if (scroll != null) $content.scrollTop = scroll;
      // Find similar: what looks alike among these results, folded into groups (the helper answers from its
      // fingerprints; pictures without one get theirs as it goes).
      refreshGroups();
      if (sameQuery && previous && state.selection === previous) {
        $content.querySelector(`[data-path="${CSS.escape(previous)}"]`)?.scrollIntoView({ block: "center" });
      }
      if (debugPending) report();
    } catch (error) {
      if (generation !== state.generation) return;
      state.error = String(error);
      renderStatus();
    } finally {
      clearTimeout(preparing);
      if (state.note === "Preparing the model…") {
        state.note = null;
        renderStatus();
      }
    }
  }, immediate ? 0 : TYPING_PAUSE);
}

/// The filter whose `kinds` the list is showing (the same one `run` sends), or nil for all files/code.
function pageFilter() {
  if (isCode()) return null;
  return FILTERS.find((item) => item.key === state.filter) ?? null;
}

/// The Images layers' cutoffs in use: the chosen profile (Settings → Search), or Standard.
function imageTiers() {
  return IMAGE_TIER_PROFILES[state.info?.imageTiers] || IMAGE_TIER_PROFILES.standard;
}

/// The helper's request for the Images pages after the first: ranked by cosine, cut on the pair the helper returned
/// (the same numbers the first page and the chips used).
function tierRequest(cutoffs) {
  return { by_cosine: true, tier_cutoffs: [cutoffs.visible, cutoffs.weak] };
}

/// Which image layer a hit belongs to. A file that matched by its words is shown at once, whatever its cosine.
function tierOf(hit, cutoffs) {
  if (!cutoffs || hit.keyword_rank != null) return "visible";
  const cosine = hit.cosine ?? -1;
  return cosine >= cutoffs.visible ? "visible" : cosine >= cutoffs.weak ? "weak" : "hidden";
}

function remainingResults() {
  return Math.max(0, state.total - state.nextOffset);
}

function remainingStrong() {
  return Math.max(0, state.strongTotal - state.nextOffset);
}

/// The footer's page control: shown only while there is something to fetch, and never says "300 more" when fewer
/// than 300 remain. `weaker` results are fetched only after the strong ones, by the button or by unfolding them.
function renderPagination() {
  const active = state.hasResults && (state.query.trim() || hasTagFilter()) && !state.error;
  const remaining = active ? remainingResults() : 0;
  const strongRemaining = active ? remainingStrong() : 0;
  const total = state.total;
  if (!active || (!remaining && !(total > LIMIT && state.nextOffset >= total))) {
    $more.hidden = true;
    $moreCount.hidden = true;
    $more.textContent = "";
    $moreCount.textContent = "";
    return;
  }
  if (!remaining) {
    $more.hidden = true;
    $more.textContent = "";
    $moreCount.hidden = false;
    $moreCount.textContent = `All ${total.toLocaleString()} results shown`;
    return;
  }
  const inStrong = strongRemaining > 0;
  const size = Math.min(PAGE_SIZE, inStrong ? strongRemaining : remaining);
  $more.hidden = false;
  $more.disabled = state.loadingMore;
  $more.textContent = state.loadingMore ? "Loading…"
    : state.pageError ? "Retry"
    : inStrong ? `Show ${size.toLocaleString()} more`
    : `Show ${size.toLocaleString()} weaker ${size === 1 ? "result" : "results"}`;
  $moreCount.hidden = false;
  $moreCount.textContent = state.pageError ? "Couldn't load more results"
    : `There ${remaining === 1 ? "is" : "are"} ${remaining.toLocaleString()} more ${remaining === 1 ? "result" : "results"}`;
}

/// Asks for the next page. A scroll near the end asks only while strong results remain; the button also opens the
/// weaker tail, so a click never loads rows the user cannot see.
function loadMore(auto = false) {
  if (state.loadingMore || !state.hasResults || (!state.query.trim() && !hasTagFilter())) return;
  const strongRemaining = remainingStrong();
  const remaining = remainingResults();
  if (remaining <= 0) return;
  if (auto && strongRemaining <= 0) return;
  const inStrong = strongRemaining > 0;
  const limit = Math.min(PAGE_SIZE, inStrong ? strongRemaining : remaining);
  if (limit <= 0) return;
  const generation = state.generation;
  const text = state.text;
  const code = isCode();
  // Only a tag-only list is flat; a query with tags keeps the ordinary strong/weaker (and Images layer) split.
  const parsedText = parseTagText(text || "");
  const flat = !code && !parsedText.text.trim()
    && (state.tagTerms.length > 0 || parsedText.terms.length > 0);
  const filter = pageFilter();
  const offset = state.nextOffset;
  state.loadingMore = true;
  state.pageError = null;
  renderPagination();
  // The same mode the first page was ranked in: if the encoder wasn't ready then, later pages must not suddenly
  // switch to meaning and mix two different rankings.
  ask({ op: "search", q: text, code, meaning: state.meaning, limit, offset,
        ...(state.tagTerms.length ? { tag_expression: state.tagTerms } : {}),
        ...(state.like && !code ? { like: state.like } : {}),
        ...(filter?.kinds ? { kinds: filter.kinds } : {}),
        ...(filter?.section ? { section: filter.section } : {}),
        ...(state.tiered ? tierRequest(state.tierCutoffs) : {}) })
    .then((reply) => {
      if (generation !== state.generation) return;
      if (state.matchesGeneration != null && reply.generation != null
          && reply.generation !== state.matchesGeneration) {
        // The index moved between pages. Add this page to the list the person is working with: running the search
        // again would replace that list and move the cursor. Duplicates are filtered below; shifted offsets may repeat
        // or skip a file, which the next search settles. The badge says the list spans two index versions.
        state.stale = true;
        state.matchesGeneration = reply.generation;
      }
      if (reply.meaning != null && reply.meaning !== state.meaning) {
        // A keyword page and a meaning page are different rankings. Keep the list the person has, and stop promising
        // a next page this mode can't append; a new search reads the mode in use now.
        state.nextOffset = state.total;
        setNote("The search mode changed; search again to load the rest");
        return;
      }
      const seen = new Set([...state.ranked, ...state.weaker].map((hit) => hit.path));
      const hits = reply.hits || [];
      const pageStrong = flat
        ? hits.filter((hit) => !seen.has(hit.path))
        : state.tiered
          ? hits.filter((hit) => tierOf(hit, state.tierCutoffs) === "visible" && !seen.has(hit.path))
          : hits.slice(0, reply.strong ?? 0).filter((hit) => !seen.has(hit.path));
      const pageWeak = flat ? []
        : state.tiered
          ? hits.filter((hit) => tierOf(hit, state.tierCutoffs) === "weak" && !seen.has(hit.path))
          : hits.slice(reply.strong ?? 0).filter((hit) => !seen.has(hit.path));
      state.ranked.push(...pageStrong);
      state.weaker.push(...pageWeak);
      state.total = reply.total ?? state.total;
      if (!state.tiered) state.strongTotal = flat ? state.total : reply.strong_total ?? state.strongTotal;
      state.nextOffset = reply.next_offset ?? (offset + (reply.consumed ?? hits.length));
      state.matchesGeneration = reply.generation ?? state.matchesGeneration;
      if (!flat && !inStrong && !state.showWeaker) state.showWeaker = true;
      // Every page is inserted into the list it belongs to, sorted or not, so a page never redraws everything loaded
      // before it. The first weaker page adds the fold itself if the list doesn't have one yet.
      const needsRebuild = !appendHits(pageStrong, pageWeak);
      if (needsRebuild) {
        const scroll = $content.scrollTop;
        renderContent();
        $content.scrollTop = scroll;
      } else if (pageWeak.length) {
        updateWeakerToggle();
      }
      renderBar();
      renderSide();
      renderStatus();
      renderBatch();
      renderGroups();
      renderPagination();
      syncActiveDescendant();
      queueVisibleGridThumbs();
      requestAnimationFrame(queueVisibleGridThumbs);
      if (debugPending) report();
      // A page can be short after the helper filters moved files: keep filling the viewport while it is still near the
      // end. `nextOffset` moving is the guard against asking for the same page forever.
      if (auto && state.nextOffset > offset) setTimeout(maybeLoadMore, 0);
    })
    .catch((error) => {
      if (generation !== state.generation) return;
      state.pageError = String(error);
    })
    .finally(() => {
      if (generation === state.generation) {
        state.loadingMore = false;
        renderPagination();
        renderStatus();
      }
    });
}

/// Appends a page without rebuilding the list: `renderContent()` on every page would be quadratic (10k hits took
/// 479 ms to draw at once, while 300 appended cells take ~13–18 ms). Returns false when the current DOM has no place
/// for this page, in which case the caller rebuilds.
function appendHits(strongHits, weakHits) {
  rebuildRank();
  painted = null;   // the new cells haven't been painted
  if (isCode()) {
    const box = $content.querySelector(".code-list");
    if (!box) return false;
    let toggle = box.querySelector(".weaker-main");
    for (const hit of strongHits) box.insertBefore(codeRow(hit), toggle ?? null);
    if (weakHits.length) {
      if (!toggle) { toggle = weakerToggle(); box.append(toggle); }
      if (state.showWeaker) {
        // A fold opened for the first time shows the weaker rows the first page had put there as well, not only
        // the ones this page brought.
        const weak = box.querySelector(".weaker-results") ? weakHits : state.weaker;
        for (const hit of weak) box.append(codeRow(hit, true));
      }
    }
    return true;
  }
  if (state.view === "table") {
    const body = $content.querySelector("tbody");
    if (!body) return false;
    let weakerRow = body.querySelector(".weaker-row:not(.hidden-row)");
    const freshWeak = !weakerRow || !weakerRow.nextElementSibling;
    if (weakHits.length && !weakerRow) {
      weakerRow = weakerTableRow();
      body.append(weakerRow);
    }
    if (!state.sort) {
      for (const hit of shownHits(strongHits)) {
        const row = tableRow(hit);
        if (weakerRow) body.insertBefore(row, weakerRow); else body.append(row);
      }
      // A fold opened for the first time shows the weaker rows the first page had put there as well.
      const weak = freshWeak ? state.weaker : weakHits;
      if (weak.length && state.showWeaker) for (const hit of shownHits(weak)) body.append(tableRow(hit));
      return true;
    }
    // Sorted: insert each row where it belongs between the rows already there, instead of redrawing the whole table
    // (a page at 10k rows would otherwise cost the sort and the DOM of all of them).
    const byPath = new Map([...state.ranked, ...state.weaker].map((hit) => [hit.path, hit]));
    const strongRows = [];
    for (let node = body.firstElementChild; node && node !== weakerRow; node = node.nextElementSibling) {
      if (node.classList.contains("result-row")) strongRows.push(node);
    }
    const weakRows = [];
    if (weakerRow) {
      for (let node = weakerRow.nextElementSibling; node; node = node.nextElementSibling) {
        if (node.classList.contains("result-row")) weakRows.push(node);
      }
    }
    const insert = (rows, hit, row, before) => {
      let low = 0, high = rows.length;
      while (low < high) {
        const mid = (low + high) >> 1;
        const other = byPath.get(rows[mid].dataset.path);
        if (!other || compareHits(other, hit) <= 0) low = mid + 1; else high = mid;
      }
      body.insertBefore(row, rows[low] ?? before ?? null);
      rows.splice(low, 0, row);
    };
    for (const hit of shownHits(sortedHits(strongHits))) insert(strongRows, hit, tableRow(hit), weakerRow);
    if (weakHits.length && state.showWeaker) {
      if (!weakerRow) return false;
      // On a first fold, render the weak rows already received as well; later pages only add their own.
      const weak = weakRows.length === 0 ? state.weaker : weakHits;
      for (const hit of shownHits(sortedHits(weak))) insert(weakRows, hit, tableRow(hit), null);
    }
    return true;
  }
  const grid = $content.querySelector(".grid");
  if (!grid) return false;
  if (strongHits.length) {
    const cellsBox = cells(strongHits, "grid");
    grid.append(...cellsBox.childNodes);
  }
  if (weakHits.length) {
    let toggle = $content.querySelector(".weaker-main");
    if (!toggle) { toggle = weakerToggle(); grid.after(toggle); }
    if (state.showWeaker) {
      let weakGrid = $content.querySelector(".grid.weaker-results");
      if (!weakGrid) {
        weakGrid = element("div", "grid weaker-results");
        toggle.after(weakGrid);
      }
      // A fold opened for the first time shows the weak rows the first page had put there as well; on later pages
      // the DOM already has them, so only the new page is added.
      const weak = weakGrid.childElementCount ? weakHits : state.weaker;
      const cellsBox = cells(weak, "grid weaker-results");
      weakGrid.append(...cellsBox.childNodes);
    }
  }
  return true;
}

/// Keeps the fold's own count current after pages of weaker results arrive (the toggle holds an icon and a text node).
function updateWeakerToggle() {
  const toggle = $content.querySelector(".weaker-main");
  if (!toggle) return;
  const count = state.weaker.length;
  const text = state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`;
  if (toggle.lastChild?.nodeType === Node.TEXT_NODE) toggle.lastChild.textContent = text;
  else toggle.append(text);
}

/// The scroll listener: only strong pages load by themselves; the weaker tail waits for its fold or the button.
function maybeLoadMore() {
  if (!state.hasResults || state.loadingMore || (!state.query.trim() && !hasTagFilter())) return;
  if ($content.scrollTop + $content.clientHeight < $content.scrollHeight - MORE_MARGIN) return;
  if (remainingStrong() > 0) loadMore(true);
}

function setQuery(text) {
  $query.value = text;
  queryChanged();
}

function queryChanged() {
  closeBig();
  state.query = $query.value;
  $("clear").hidden = !state.query;
  run();
}

/// A filter key this window knows, or All files: a saved or handed-over "screenshots" (from before Images and OCR were
/// the same pictures) must not leave the window on a filter that no longer exists.
function knownFilter(key) {
  return key === "code" || FILTERS.some((filter) => filter.key === key) ? key : null;
}

function setFilter(key) {
  if (key === state.filter) return;
  state.filter = key;
  state.like = null;   // a filter change searches by words again
  if (key !== "code" && /^code:/i.test(state.query.trim())) {
    // Leaving code for files: "code:" goes from the field.
    $query.value = state.query.trim().slice(5).trim();
    state.query = $query.value;
  }
  run(true);
}

/// A tag added from the browser, the card or `#` in the file search leaves code mode: tags don't filter code, and
/// the Code chip would hide their results.
function leaveCodeSearch() {
  if (!isCode()) return;
  if (state.filter === "code") state.filter = null;
  if (/^code:/i.test(state.query.trim())) {
    $query.value = state.query.trim().slice(5).trim();
    state.query = $query.value;
    $("clear").hidden = !state.query;
  }
}

/// Typed `tag:Name` / `-tag:Name` / `+tag:Name` words become expression terms on a committed search and leave the
/// field, with the same grammar as the server's parser. Returns whether anything was converted.
function convertTagWords() {
  const parsed = parseTagText(state.query);
  if (!parsed.terms.length || !/(^|\s)[+-]?tag:/i.test(state.query)) return false;
  for (const term of parsed.terms) {
    if (state.tagTerms.some((existing) => sameTagName(existing.name, term.name) && existing.op === term.op)) continue;
    state.tagTerms.push({ name: term.name, op: term.op });
    rememberTag(term.name);
  }
  $query.value = parsed.text;
  state.query = parsed.text;
  $("clear").hidden = !state.query;
  hideTagSuggestions();
  return true;
}

/// Adds a tag term without toggling it off; a second term with the same name and operator is not added twice.
function addTagTerm(name, op = "and") {
  const termOp = op === "not" ? "not" : op === "or" ? "or" : "and";
  if (!state.tagTerms.some((term) => sameTagName(term.name, name) && term.op === termOp)) {
    if (isCode()) leaveCodeSearch();
    state.tagTerms.push({ name, op: termOp });
    rememberTag(name);
  }
  normalizeTagTerms();
  run(true);
}

/// A tag chip (the file's own, a favourite, a prompt suggestion), a `#` suggestion or a row in the tag browser: add
/// the term with its operator, or take it out when the same name and operator is already there. The field keeps its
/// words — a tag narrows the search, it does not replace it — and the kind filter stays.
function toggleTagTerm(name, op = "and") {
  const termOp = op === "not" ? "not" : op === "or" ? "or" : "and";
  const index = state.tagTerms.findIndex((term) => sameTagName(term.name, name) && term.op === termOp);
  if (index >= 0) {
    state.tagTerms.splice(index, 1);
  } else {
    if (isCode()) leaveCodeSearch();
    state.tagTerms.push({ name, op: termOp });
    rememberTag(name);
  }
  normalizeTagTerms();
  run(true);
}

/// The operator button on a chip: the first term switches include ↔ exclude; the later ones cycle include → add → exclude.
function cycleTagOp(index) {
  const term = state.tagTerms[index];
  if (!term) return;
  if (index === 0) term.op = term.op === "not" ? "and" : "not";
  else term.op = term.op === "and" ? "or" : term.op === "or" ? "not" : "and";
  normalizeTagTerms();
  run(true);
  refreshTagBrowser?.();
}

/// The expression row's chip order is the expression: moving a term changes the algebra (the first `+` still becomes
/// `∩`). Drag/drop drops the term at the target's position; Alt+←/→ moves it one chip at a time.
function moveTagTerm(from, to, role = "expr-name") {
  if (!Number.isInteger(from) || !Number.isInteger(to) || from === to || from < 0 || to < 0
      || from >= state.tagTerms.length || to >= state.tagTerms.length) return;
  const [term] = state.tagTerms.splice(from, 1);
  state.tagTerms.splice(to, 0, term);
  normalizeTagTerms();
  if (state.tagTerms.length > EXPR_VISIBLE) state.exprExpanded = true;
  run(true);
  refreshTagBrowser?.();
  focusExprChip(to, role);
}

function focusExprChip(index, role = "expr-name") {
  const chip = $expr.querySelectorAll(".expr-chip")[index];
  const target = chip?.querySelector(`.${role}`) || chip?.querySelector(".expr-name");
  target?.focus();
}

/// Removes one term by position; from a chip's × or Backspace the focus moves to the next chip or the field.
function removeTagTermAt(index, moveFocus = false) {
  if (index < 0 || index >= state.tagTerms.length) return;
  state.tagTerms.splice(index, 1);
  normalizeTagTerms();
  run(true);
  refreshTagBrowser?.();
  if (!moveFocus) return;
  const names = $expr.querySelectorAll(".expr-chip .expr-name");
  if (index < names.length) names[index].focus();
  else $query.focus();
}

/// "Only this tag": the expression becomes this one include term and the field is cleared, as the old tag filter did.
function onlyTag(name) {
  state.tagTerms = [{ name, op: "and" }];
  state.exprExpanded = false;
  state.like = null;
  state.query = "";
  $query.value = "";
  $("clear").hidden = true;
  if (state.filter === "code") state.filter = null;
  hideTagSuggestions();
  rememberTag(name);
  $query.blur();
  run(true);
  refreshTagBrowser?.();
}

function clearTag() {
  if (!state.tagTerms.length) return;
  state.tagTerms = [];
  state.exprExpanded = false;
  run(true);
  refreshTagBrowser?.();
}

const TAG_OP_GLYPH = { and: "\u2229", or: "+", not: "\u2212" };
const TAG_OP_WORD = { and: "Include", or: "Add", not: "Exclude" };
const EXPR_VISIBLE = 5;   // chips shown before the row folds into "+N more"

/// A file's own tag chip, a favourite, a recent or a prompt suggestion: click toggles include, Alt excludes, Shift
/// adds (OR); double-click or the context menu's "Only this tag" shows every file with just that tag.
function bindFilterTagChip(chip, name) {
  chip.onclick = (event) => {
    event.stopPropagation();
    const op = event.altKey ? "not" : event.shiftKey ? "or" : "and";
    toggleTagTerm(name, op);
  };
  chip.ondblclick = (event) => { event.stopPropagation(); onlyTag(name); };
  chip.oncontextmenu = (event) => {
    event.preventDefault();
    event.stopPropagation();
    showMenu(event.clientX, event.clientY, [["Only this tag", () => onlyTag(name)]]);
  };
}

// MARK: `#` tag suggestions

let tagSuggestItems = [], tagSuggestIndex = -1;

/// Case- and accent-insensitive: `#Chl` finds `Chloë`.
const tagKey = (text) => text.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();

/// The `[+-]?#…` token under the caret, when there is one: `#` at the start or after a space, no space after it; a
/// sign before `#` is the operator of the term it will become.
function tagToken() {
  const value = $query.value;
  const caret = $query.selectionStart ?? value.length;
  const before = value.slice(0, caret);
  const match = before.match(/(^|\s)([+-]?)#([^\s#]*)$/);
  if (!match) return null;
  const sign = match[2], query = match[3];
  return { start: caret - query.length - 1 - sign.length, caret, query,
           op: sign === "-" ? "not" : sign === "+" ? "or" : "and" };
}

function hideTagSuggestions() {
  $("tag-suggest").hidden = true;
  tagSuggestItems = [];
  tagSuggestIndex = -1;
}

function paintTagSuggestions() {
  tagSuggestItems.forEach((item, at) => item.classList.toggle("active", at === tagSuggestIndex));
}

function showTagSuggestions(token) {
  const box = $("tag-suggest");
  if (!token) { hideTagSuggestions(); return; }
  if (!state.tagCounts) loadTagCounts();
  const needle = tagKey(token.query);
  const counts = new Map((state.tagCounts || []).map((tag) => [tag.name, tag.count]));
  const seen = new Set(), candidates = [];
  const consider = (name) => {
    // Only an include term hides the tag from the suggestions: a tag already excluded or added can still get another operator.
    if (state.tagTerms.some((term) => sameTagName(term.name, name) && term.op === "and")) return;
    if (needle && !tagKey(name).includes(needle)) return;
    const key = tagKey(name);
    if (seen.has(key)) return;
    seen.add(key);
    candidates.push({ name, count: counts.get(name) });
  };
  // What the person used lately first, then the tags by how many files carry them.
  for (const name of state.favoriteTags) consider(name);
  for (const name of state.recentTags) consider(name);
  for (const tag of state.tagCounts || []) consider(tag.name);
  const list = candidates.slice(0, 8);
  box.replaceChildren();
  // A fully typed name is the one Enter means, even when other tags merely contain it.
  const exact = list.findIndex(({ name }) => tagKey(name) === needle);
  tagSuggestIndex = exact >= 0 ? exact : list.length ? 0 : -1;
  tagSuggestItems = list.map(({ name, count }) => {
    const item = element("button", "tag-suggest-item");
    item.type = "button";
    item.append(element("span", "tag-suggest-name", name));
    if (count != null) item.append(element("span", "tag-suggest-count", String(count)));
    item.onmousedown = (event) => event.preventDefault();
    item.onclick = () => chooseTag(name);
    box.append(item);
    return item;
  });
  if (!list.length) box.append(element("div", "tag-suggest-empty", "No tags match"));
  paintTagSuggestions();
  box.hidden = false;
}

/// A suggestion chosen: the `[+-]?#…` token leaves the field and the tag joins the expression with that sign's operator.
function chooseTag(name) {
  const token = tagToken();
  const op = token?.op || "and";
  if (token) {
    const value = $query.value;
    const before = value.slice(0, token.start).replace(/\s+$/, "");
    const after = value.slice(token.caret).replace(/^\s+/, "");
    $query.value = [before, after].filter(Boolean).join(" ");
    state.query = $query.value;
    $("clear").hidden = !state.query;
    $query.setSelectionRange(state.query.length, state.query.length);
  }
  hideTagSuggestions();
  addTagTerm(name, op);
}

/// Every result shown, in the order it's shown: the strong ones, then the weaker ones once they're unfolded; in the
/// table, each group by the column chosen.
/// Whether the window groups its results now. Find similar has its own switch (on unless turned off); a normal search
/// groups only when Settings → Search asks for it, so the main list stays as it was. The view doesn't matter: the table
/// folds the same way (a swipe through the views must not lose the groups).
/// Whether this search can hold pictures at all: their look-alike groups are fingerprints of pictures, and
/// documents and recordings have none, so the line and the work behind it stay out of those categories.
function picturesPossible() {
  return state.filter === null || state.filter === "images";
}

/// The Video chip's own search: videos have no Find similar, so the line lives there (and folds duplicate or similar
/// videos by their sampled-frame fingerprints and duration).
function videoGroupView() {
  return !state.like && state.filter === "video";
}

/// Whether the look-alike line shows: Find similar and the Video chip always show it (that is where their switches
/// live); an ordinary search shows it only while Settings → Search asks to group everywhere.
function groupLineActive() {
  if (isCode() || !state.hasResults) return false;
  if (state.like) return picturesPossible();
  if (state.filter === "video") return true;
  return picturesPossible() && state.groupingEverywhere;
}

/// The line's switch for the mode it is showing.
function groupOnState() {
  if (state.like) return state.grouping;
  if (videoGroupView()) return state.videoGrouping;
  return state.groupingEverywhere;
}

/// Whether the window groups its results now: Find similar has its own switch, the Video chip its own, and the other
/// searches group pictures and videos only when "group in every search" is on.
function groupingActive() {
  if (isCode()) return false;
  if (state.like) return picturesPossible() && state.grouping;
  if (state.filter === "video") return state.videoGrouping;
  if (!picturesPossible()) return false;
  return state.groupingEverywhere;
}

/// Which kinds the helper should group for the current search: Find similar ranks pictures, the Video chip videos,
/// and All files follows the switches (videos only alongside pictures when the everywhere setting is on).
function groupRequestKinds() {
  if (state.like) return { pictures: true, videos: false };
  if (state.filter === "video") return { pictures: false, videos: true };
  if (state.filter === null) return { pictures: true, videos: state.videoGrouping };
  return { pictures: true, videos: false };
}

/// The badge a group's representative carries: "+N" while folded, "−N" while open. The grid puts it on the picture, the
/// table beside the name; either way a click toggles the group, as G does for the result under the cursor.
function groupBadge(hit) {
  const group = groupOf(hit.path);
  const head = group ? groupHead(group) : null;
  if (!group || hit.path !== head) return null;
  const badge = element("button", "group-badge", `${groupOpen(group) ? "−" : "+"}${group.length - 1}`);
  badge.type = "button";
  badge.dataset.group = head;
  badge.setAttribute("aria-expanded", String(groupOpen(group)));
  badge.onmousedown = (event) => { event.stopPropagation(); event.preventDefault(); };
  badge.onclick = (event) => {
    event.stopPropagation();
    toggleGroup(group);
    // Keep the keyboard on the group's result (not in the search field), so G works right after clicking the badge.
    const head = groupHead(group) ?? group[0];
    if (head) $content.querySelector(`[data-path="${CSS.escape(head)}"]`)?.focus({ preventScroll: true });
  };
  decorateGroupBadge(badge, group);
  return badge;
}

/// Says how many of the group's files are chosen, so a folded group with hidden copies shows it at a glance.
function decorateGroupBadge(badge, group) {
  const chosen = group.filter((path) => state.selected.has(path)).length;
  const video = state.groupHits?.get(badge.dataset.group)?.kind === "video";
  badge.classList.toggle("chosen", chosen > 0);
  badge.title = (groupOpen(group) ? `Fold these ${video ? "duplicate videos" : "look-alikes"} (G)`
                                  : `${group.length - 1} more like this (G)`)
    + (chosen ? ` · ${chosen} of ${group.length} chosen` : "");
}

function groupOf(path) {
  return state.groupsByPath?.get(path) ?? null;
}

/// The member a group shows at: the first of its pictures in the displayed order. A group with no picture on screen
/// is not drawn.
function groupHead(group) {
  let best = null, at = Infinity;
  for (const path of group) {
    const where = state.rank.get(path);
    if (where != null && where < at) { at = where; best = path; }
  }
  return best;
}

function groupOpen(group) {
  return state.groupOpen.get(groupHead(group) ?? group[0]) ?? state.expandAll;
}

/// Where each shown result sits: ranked, then the weaker tail when open, then the hidden one. A group's head is the
/// first of its members here, so a later page cannot make a different member the head.
function rebuildRank() {
  const rank = new Map();
  let at = 0;
  for (const list of [state.ranked, state.showWeaker ? state.weaker : [], state.showHidden ? state.hidden : []]) {
    for (const hit of list) if (!rank.has(hit.path)) rank.set(hit.path, at++);
  }
  state.rank = rank;
}

/// One list as entries: a plain picture, or an open group with all of its pictures together (the grid draws those in
/// one frame). A group is one entry, at its head, even when its other members did not match the query.
function groupEntries(list) {
  if (!groupingActive()) return list.map((hit) => ({ hit }));
  const entries = [];
  for (const hit of list) {
    const group = groupOf(hit.path);
    // "Groups only": a picture that looks like nothing else is left out; a group member that is not the head is
    // already inside the group's entry.
    if (!group) {
      if (!state.onlyGroups) entries.push({ hit });
      continue;
    }
    if (hit.path !== groupHead(group)) continue;
    if (!groupOpen(group)) { entries.push({ hit }); continue; }
    entries.push({ group: orderedGroup(group, hit) });
  }
  return entries;
}

/// An open group's rows: the head first, then the other members in display order, then the pictures the query did
/// not rank (the group's extras, from the whole collection).
function orderedGroup(group, headHit) {
  const head = groupHead(group) ?? headHit.path;
  const others = group.filter((path) => path !== head)
    .map((path) => (state.rank.has(path) ? hitForPath(path) : state.groupHits?.get(path)))
    .filter(Boolean)
    .sort((one, two) => (state.rank.get(one.path) ?? Number.MAX_SAFE_INTEGER)
      - (state.rank.get(two.path) ?? Number.MAX_SAFE_INTEGER));
  return [headHit, ...others];
}

function shownHits(list) {
  return groupEntries(list).flatMap((entry) => entry.group ?? [entry.hit]);
}

function rows() {
  const sorted = (hits) => (state.view === "table" && state.sort ? sortedHits(hits) : hits);
  const shown = (hits) => shownHits(sorted(hits));
  return [...shown(state.ranked), ...(state.showWeaker ? shown(state.weaker) : []),
          ...(state.showHidden ? shown(state.hidden) : [])];
}

/// The groups that have at least one picture on screen (the line's count and Expand all speak of those).
function resultGroups() {
  return (state.groups ?? []).filter((group) => groupHead(group) != null);
}

// MARK: Look-alike groups (Find similar)

/// Forgets the groups of the query that was going: a new search starts them fresh, and a list without groups shows
/// as it always did.
function clearGroups() {
  groupToken += 1;
  clearTimeout(groupPoll);
  groupPoll = null;
  state.groups = null;
  state.groupsByPath = null;
  state.groupHits = null;
  state.rank = new Map();
  state.groupingPending = 0;
  state.groupVideoPending = 0;
  state.groupVideoWorking = false;
  state.groupVideoFailed = 0;
  state.groupOpen.clear();
  state.expandAll = false;
}

/// The helper's look-alike groups for what the list shows, then a redraw only if the folds changed. Grouping belongs to
/// the search that started it: a later page, or fingerprints still being read in the background, never regroupes the
/// list under the person (that is what made it jump while they were scrolling). The line's button finishes an old
/// index's fingerprints when asked; video fingerprints run in the background and the line polls while they do.
async function refreshGroups(scan = false) {
  const token = ++groupToken;
  clearTimeout(groupPoll);
  groupPoll = null;
  if (!groupingActive() || !state.hasResults) {
    if (state.groups || state.groupingPending || state.groupVideoPending || state.groupVideoWorking) {
      clearGroups();
      renderContent();
      renderGroups();
      renderBatch();
    }
    return;
  }
  const generation = state.generation;
  const before = state.groups;
  const kinds = groupRequestKinds();
  // Video grouping is on by default: computing missing duplicate fingerprints starts in the background by itself,
  // never behind a "Group the rest" link. Pictures keep the old manual backfill for indexes from schema 7.
  const scanning = Boolean(scan) || kinds.videos;
  try {
    // The whole connected collection, not just the loaded page: a group whose other members the query did not rank
    // is still one result, and its extras travel with it.
    const reply = await ask({ op: "visual_groups", all: true, difference: state.groupDifference,
                              video_difference: state.groupVideoDifference, duration_tolerance: 0.05,
                              pictures: kinds.pictures, videos: kinds.videos, scan_videos: scanning,
                              ...(state.tagTerms.length ? { tag_expression: state.tagTerms } : {}) });
    if (generation !== state.generation || token !== groupToken) return;
    rebuildRank();
    const groups = [], groupHits = new Map();
    for (const raw of reply.groups || []) {
      const members = [];
      for (const hit of raw) {
        if (!hit || !hit.path) continue;
        members.push(hit.path);
        if (!groupHits.has(hit.path)) groupHits.set(hit.path, hit);
      }
      if (members.length > 1) groups.push(members);
    }
    state.groups = groups;
    state.groupHits = groupHits;
    state.groupsByPath = new Map();
    for (const group of groups) for (const path of group) state.groupsByPath.set(path, group);
    for (const hit of groupHits.values()) if (!state.rank.has(hit.path)) hit.group_extra = true;
    // A fold must not hide the cursor: it steps to the group's head, the same rule as folding by hand.
    for (const group of groups) {
      const head = groupHead(group);
      if (!head || groupOpen(group)) continue;
      if (state.selection && group.includes(state.selection) && state.selection !== head) state.selection = head;
    }
    state.groupingPending = reply.pending ?? 0;
    state.groupVideoPending = reply.video_pending ?? 0;
    state.groupVideoWorking = reply.video_working === true;
    state.groupVideoFailed = reply.video_failed ?? 0;
    if (state.groupVideoWorking || (scanning && state.groupVideoPending > 0)) {
      groupPoll = setTimeout(() => { groupPoll = null; refreshGroups(true); }, 700);
    }
  } catch {
    if (generation !== state.generation || token !== groupToken) return;
    clearGroups();
  }
  // Same folds: only the line's count moved, so the cells are not rebuilt.
  if (sameGroups(before, state.groups)) { renderGroups(); return; }
  const scroll = $content.scrollTop;
  const anchor = scrollAnchor();
  renderContent();
  $content.scrollTop = scroll;
  restoreScrollAnchor(anchor);
  renderSide();
  renderBatch();
  renderGroups();
  renderStatus();
}

/// Whether two group lists show the same folds: the same groups, in the same order, with the same members.
function sameGroups(a, b) {
  if (!a?.length && !b?.length) return true;
  if (!a || !b || a.length !== b.length) return false;
  return a.every((group, at) => group.length === b[at].length
    && group.every((path, index) => path === b[at][index]));
}

/// The first result in the viewport and its offset from its top: a regroup that folds a row must put its group's
/// representative back in the same place, instead of scrolling the list to a different part.
function scrollAnchor() {
  const box = $content.getBoundingClientRect();
  const item = [...$content.querySelectorAll("[data-path]")]
    .find((el) => el.getBoundingClientRect().bottom > box.top + 1);
  return item ? { path: item.dataset.path, top: item.getBoundingClientRect().top - box.top } : null;
}

function restoreScrollAnchor(anchor) {
  if (!anchor) return;
  let el = $content.querySelector(`[data-path="${CSS.escape(anchor.path)}"]`);
  if (!el) {
    const group = state.groupsByPath?.get(anchor.path);
    if (group) el = $content.querySelector(`[data-path="${CSS.escape(group[0])}"]`);
  }
  if (!el) return;
  const box = $content.getBoundingClientRect();
  $content.scrollTop += el.getBoundingClientRect().top - box.top - anchor.top;
}

/// Redraws what a change to the grouping touches, keeping the scroll place (opening a group must not jump the list).
function redrawGroups() {
  painted = null;
  const scroll = $content.scrollTop;
  renderContent();
  $content.scrollTop = scroll;
  renderSide();
  renderBatch();
  renderGroups();
  renderStatus();
}

/// Opens or folds one group; a single choice steps out of "Expand all" without folding the others.
function toggleGroup(group) {
  const opening = !groupOpen(group);
  // Leaving "Expand all": every group keeps what it was showing, and only this one changes.
  if (state.expandAll) {
    for (const other of state.groups ?? []) state.groupOpen.set(groupHead(other) ?? other[0], state.expandAll);
    state.expandAll = false;
  }
  const head = groupHead(group) ?? group[0];
  state.groupOpen.set(head, opening);
  // A folded group is still visible through its representative and its chosen count; the cursor goes to that picture,
  // so operations on it act on the whole group the person just folded.
  if (!opening && state.selection && group.includes(state.selection)) state.selection = head;
  redrawGroups();
}

/// Expand all, or fold every group back (the line's button, and Shift+G). It follows what is on screen: any open
/// group means the next press folds them all, so a group opened by hand cannot make Shift+G expand instead.
function toggleAllGroups() {
  const folding = anyGroupOpen();
  state.expandAll = !folding;
  state.groupOpen.clear();
  if (folding && state.selection) {
    const group = groupOf(state.selection);
    if (group && group.includes(state.selection)) state.selection = groupHead(group) ?? state.selection;
  }
  redrawGroups();
}

function anyGroupOpen() {
  return resultGroups().some((group) => groupOpen(group));
}

/// The Group look-alikes switch: off shows the list flat, on asks the helper for the groups again.
function applyGrouping() {
  if (!groupingActive()) {
    if (state.groups) clearGroups();
  } else {
    refreshGroups();
  }
  painted = null;
  const scroll = $content.scrollTop;
  renderContent();
  $content.scrollTop = scroll;
  renderSide();
  renderBatch();
  renderGroups();
  renderStatus();
}

/// Settings → Search, from the window's own controls: the value is kept for the next start. Writes go one after
/// another (`lookalikeSave`): two quick clicks must not finish in the other order and leave the old value in the file.
let lookalikeSave = Promise.resolve();
function saveLookalike() {
  const value = { groups: state.grouping, everywhere: state.groupingEverywhere,
                  difference: state.groupDifference, videos: state.videoGrouping,
                  videoDifference: state.groupVideoDifference };
  lookalikeSave = lookalikeSave
    .then(() => invoke("set_lookalike", value))
    .then((saved) => {
      state.groupDifference = Number(saved.difference ?? state.groupDifference);
      state.groupVideoDifference = Number(saved.videoDifference ?? state.groupVideoDifference);
      renderGroups();
    })
    .catch(failed);
}

/// The line under the kind chips: how many groups and folded files, all/none, the switch for this mode, Groups only
/// and the difference with its presets. Find similar and the Video chip always show it (their switch lives there);
/// an ordinary search shows it only while Settings → Search groups everything.
function renderGroups() {
  const line = $("groups");
  const active = groupLineActive();
  line.hidden = !active;
  if (!active) return;
  const video = videoGroupView();
  const on = groupOnState();
  const groups = resultGroups();
  const folded = groups.reduce((sum, group) => sum + (groupOpen(group) ? 0 : group.length - 1), 0);
  const chosen = groups.reduce((sum, group) => sum + group.filter((path) => state.selected.has(path)).length, 0);
  // Video fingerprints are prepared automatically in the background and their progress lives in the bottom status
  // line/tray; the group line shows only result counts (or that it is checking). Pictures keep the old manual
  // "Group the rest" backfill for indexes made before schema 7.
  const pending = video ? 0 : state.groupingPending;
  const working = video && state.groupVideoWorking;
  const [one, many] = video ? ["video", "videos"]
    : state.filter === null ? ["file", "files"] : ["picture", "pictures"];
  const noFingerprint = `${pending.toLocaleString()} ${pending === 1 ? `${one} has` : `${many} have`} no fingerprint yet`;
  $("groups-count").textContent = !on ? (video ? "Duplicate video grouping is off" : "Look-alike groups are off")
    : groups.length
      ? `${groups.length.toLocaleString()} ${groups.length === 1 ? "group" : "groups"}`
        + (folded ? ` · ${folded.toLocaleString()} folded` : " · all shown")
        + (state.onlyGroups ? " · groups only" : "")
        + (chosen ? ` · ${chosen.toLocaleString()} chosen` : "")
        + (pending ? ` · ${pending.toLocaleString()} without a fingerprint` : "")
      : working ? "Checking duplicate videos…"
      : pending ? noFingerprint
      : video ? "No duplicate videos grouped" : "No look-alikes grouped";
  $("groups-count").title = chosen ? (video
    ? "Alt+click a video to clear its duplicate group's selection"
    : "Alt+click a picture to clear its look-alike group's selection")
    : state.groupVideoFailed ? `${state.groupVideoFailed.toLocaleString()} ${state.groupVideoFailed === 1 ? "video" : "videos"} couldn't be read` : "";
  $("groups-more").hidden = video || !on || !pending;
  $("groups-more").disabled = false;
  $("groups-more").textContent = "Group the rest";
  $("groups-more").title = `${pending.toLocaleString()} ${pending === 1 ? `${one} has` : `${many} have`} no fingerprint yet`;
  $("groups-expand").hidden = !groups.length || !on;
  $("groups-expand").textContent = anyGroupOpen() ? "Collapse all" : "Expand all";
  // The controls say what the window is doing; the context names the kind, its difference and its presets.
  $("group-on").checked = on;
  $("group-only").checked = state.onlyGroups;
  $("group-on-text").textContent = video ? "Duplicate videos" : "Look-alikes";
  $("group-on-label").title = video ? "Fold duplicate and similar videos together"
    : "Group the pictures that look alike";
  $("group-only-label").title = video ? "Leave the videos that have no duplicate out of the list"
    : "Leave the pictures that look like nothing else out of the list";
  $("group-difference-label").title = video
    ? "How close two videos' sixteen sampled frames must be, in percent of the fingerprint"
    : "How close two pictures must be, in percent of the fingerprint";
  for (const id of ["group-only", "group-difference", "group-preset-6", "group-preset-27"]) {
    $(id).disabled = !on;
  }
  const difference = video ? state.groupVideoDifference : state.groupDifference;
  if (document.activeElement !== $("group-difference")) $("group-difference").value = difference;
  const presets = video
    ? [["22%", "Copies: the same film in another size or quality", 22],
       ["14%", "Close copies: a re-encode or a small watermark", 14]]
    : [["6%", "Copies: a resize, a re-compression, a monochrome save", 6],
       ["27%", "A series: the same picture with small changes, an edit, a crop or added text", 27]];
  for (const [index, id] of ["group-preset-6", "group-preset-27"].entries()) {
    const [label, title, value] = presets[index];
    $(id).textContent = label;
    $(id).title = title;
    $(id).dataset.difference = String(value);
  }
}

/// Every loaded result, folded or not: the person's cursor and ticks may point into a fold, and hiding rows must not
/// make them disappear from the side pane or from a batch operation.
function allHits() {
  const seen = new Set(), out = [];
  for (const list of [state.ranked, state.weaker, state.hidden]) {
    for (const hit of list) if (!seen.has(hit.path)) { seen.add(hit.path); out.push(hit); }
  }
  // A group's pictures the query did not rank are rows too once the group is open; their ticks and the side pane
  // must find them.
  for (const hit of state.groupHits?.values() ?? []) {
    if (!seen.has(hit.path)) { seen.add(hit.path); out.push(hit); }
  }
  return out;
}

function selectedHit() {
  const known = allHits();
  return known.find((hit) => hit.path === state.selection) ?? rows()[0] ?? known[0] ?? null;
}

// MARK: Drawing

function render() {
  hidePeek();
  renderBar();
  renderContent();
  renderSide();
  renderStatus();
  renderBatch();
  renderPagination();
  renderGroups();
}

function renderBar() {
  const code = isCode();
  $("glass").innerHTML = code ? ICONS.code : SEARCH_ICON;
  $query.placeholder = state.filter === "code" ? "Describe the code: “retry a request with backoff”, a name in it…"
    : state.info.hasCode ? "Describe it: “zebra in a video”, “code: retry with backoff”…"
    : "Describe it: “receipt from the hardware store”, “zebra in a video”…";
  $kinds.replaceChildren();
  // Images first: this fork's home ground (the cosine layers open with the weaker tail), All files last as the
  // mixed view. Code sits past the divider: another index, not another kind of this one.
  FILTERS.forEach((filter, index) => {
    const selected = state.filter === filter.key && !code;
    $kinds.append(chip(filter.title, filter.icon, code ? null : state.counts[filter.key], selected,
                       () => setFilter(selected ? null : filter.key), index + 1));
  });
  $kinds.append(chip("All files", null, null, state.filter === null && !code, () => setFilter(null),
                     FILTERS.length + 1));
  if (state.info.hasCode) {
    $kinds.append(element("span", "divider"));
    $kinds.append(chip("Code", "code", code ? state.counts.code : null, code,
                       () => setFilter(state.filter === "code" ? null : "code"), FILTERS.length + 2));
  }
  renderExpr();
  $("toggle-view").hidden = code;
  updateViewButton();
}

/// The tag expression row above the kind chips: terms in application order with their operators, the expression's
/// overall count, a first-excluded hint, and the ways to add or clear tags. Hidden when there is no expression.
function renderExpr() {
  const active = document.activeElement;
  let restore = null;
  if (active instanceof Element && $expr.contains(active)) {
    const chips = [...$expr.querySelectorAll(".expr-chip")];
    const chip = active.closest(".expr-chip");
    if (chip) {
      restore = { index: chips.indexOf(chip),
                  role: active.classList.contains("expr-op") ? "expr-op"
                    : active.classList.contains("expr-remove") ? "expr-remove"
                    : active.classList.contains("expr-more") ? "expr-more" : "expr-name" };
    }
  }
  $expr.replaceChildren();
  $expr.hidden = !state.tagTerms.length;
  if (!state.tagTerms.length) return;
  if (!state.tagCounts) loadTagCounts();
  if (state.tagTerms.length <= EXPR_VISIBLE) state.exprExpanded = false;
  $expr.classList.toggle("code-ignored", isCode());
  const openMenu = (term, anchor) => {
    const index = state.tagTerms.indexOf(term);
    const rect = anchor.getBoundingClientRect();
    showMenu(Math.min(innerWidth - 170, Math.max(4, rect.left)), rect.bottom + 2, [
      ["Only this tag", () => onlyTag(term.name)],
      ["Remove", () => removeTagTermAt(index, true)],
    ]);
  };
  const shownIndices = state.tagTerms.map((_, index) => index)
    .slice(0, state.exprExpanded ? state.tagTerms.length : EXPR_VISIBLE);
  for (const index of shownIndices) {
    const term = state.tagTerms[index];
    const chip = element("span", "expr-chip");
    chip.dataset.op = term.op;
    chip.dataset.index = String(index);
    const grip = element("span", "expr-grip", "\u22ee\u22ee");
    grip.setAttribute("aria-hidden", "true");
    grip.title = "Drag to change the order (or Alt+Left/Right)";
    const op = element("button", "expr-op");
    op.type = "button";
    op.innerHTML = `<span class="glyph">${TAG_OP_GLYPH[term.op]}</span>`;
    op.title = index === 0 ? "Switch between include and exclude"
      : "Switch operator: include \u2192 add \u2192 exclude";
    op.setAttribute("aria-label", `${TAG_OP_WORD[term.op]} tag ${term.name}: change operator`);
    op.onclick = (event) => { event.stopPropagation(); cycleTagOp(index); };
    const name = element("button", "expr-name");
    name.type = "button";
    const cut = term.name.lastIndexOf("/");
    if (cut > 0) {
      name.append(element("span", "expr-branch", term.name.slice(0, cut + 1)),
                  document.createTextNode(term.name.slice(cut + 1)));
    } else {
      name.textContent = term.name;
    }
    name.title = term.name;
    name.setAttribute("aria-label", `${TAG_OP_WORD[term.op]} tag ${term.name}`);
    name.onclick = (event) => { event.stopPropagation(); openMenu(term, name); };
    chip.onkeydown = (event) => {
      if (event.altKey && (event.key === "ArrowLeft" || event.key === "ArrowRight")) {
        event.preventDefault();
        event.stopPropagation();
        const to = index + (event.key === "ArrowLeft" ? -1 : 1);
        const role = event.target instanceof Element && event.target.closest(".expr-op") ? "expr-op"
          : event.target instanceof Element && event.target.closest(".expr-remove") ? "expr-remove"
          : event.target instanceof Element && event.target.closest(".expr-more") ? "expr-more" : "expr-name";
        moveTagTerm(index, to, role);
        return;
      }
      if (event.key !== "Backspace" && event.key !== "Delete") return;
      event.preventDefault();
      event.stopPropagation();
      removeTagTermAt(index, true);
    };
    const fileCount = tagFileCount(term.name);
    let count = null;
    if (fileCount != null) {
      if (fileCount === 0) chip.classList.add("missing");
      count = element("span", "expr-count", fileCount.toLocaleString());
      count.title = fileCount === 0 ? "Tag no longer in the collection"
        : `${fileCount.toLocaleString()} ${fileCount === 1 ? "file" : "files"} in the collection`;
    }
    const more = element("button", "expr-more", "\u22EF");
    more.type = "button";
    more.title = "Only this tag or remove";
    more.setAttribute("aria-label", `Tag options for ${term.name}`);
    more.onclick = (event) => { event.stopPropagation(); openMenu(term, more); };
    const remove = element("button", "expr-remove", "\u00d7");
    remove.type = "button";
    remove.title = "Remove";
    remove.setAttribute("aria-label", `Remove tag ${term.name}`);
    remove.onclick = (event) => { event.stopPropagation(); removeTagTermAt(index, true); };
    chip.append(grip, op, name);
    if (count) chip.append(count);
    chip.append(more, remove);
    if (state.tagTerms.length > 1) {
      chip.classList.add("draggable");
      // Pointer drag rather than native HTML5 drag: the chip is made of buttons, and a native drag starting on one
      // never moved the row. A short movement stays a click (operator/name/× keep working); past it the chip drags.
      chip.addEventListener("mousedown", (event) => {
        if (event.button !== 0) return;
        // The operator, options and remove buttons are controls, not grips: clicking them must never turn into a drag.
        if (event.target instanceof Element && event.target.closest(".expr-op, .expr-more, .expr-remove")) return;
        const startX = event.clientX, startY = event.clientY;
        let dragging = false;
        const clear = () => {
          for (const el of $expr.querySelectorAll(".drop-target, .dragging")) {
            el.classList.remove("drop-target", "dragging");
          }
        };
        const onMove = (move) => {
          if (!dragging) {
            if (Math.hypot(move.clientX - startX, move.clientY - startY) < 5) return;
            dragging = true;
            clear();
            chip.classList.add("dragging");
          }
          move.preventDefault();
          const target = document.elementFromPoint(move.clientX, move.clientY)?.closest?.(".expr-chip");
          for (const el of $expr.querySelectorAll(".drop-target")) {
            if (el !== target) el.classList.remove("drop-target");
          }
          if (target && target !== chip) target.classList.add("drop-target");
        };
        const onUp = (up) => {
          window.removeEventListener("mousemove", onMove);
          window.removeEventListener("mouseup", onUp);
          clear();
          if (!dragging) return;
          const stamp = performance.now();
          exprDragMovedAt = stamp;
          setTimeout(() => { if (exprDragMovedAt === stamp) exprDragMovedAt = 0; }, 250);
          const target = document.elementFromPoint(up.clientX, up.clientY)?.closest?.(".expr-chip");
          const from = Number(chip.dataset.index);
          const to = Number(target?.dataset.index);
          if (Number.isInteger(from) && Number.isInteger(to) && from !== to) moveTagTerm(from, to);
        };
        window.addEventListener("mousemove", onMove);
        window.addEventListener("mouseup", onUp);
      });
    }
    $expr.append(chip);
  }
  const hiddenCount = Math.max(0, state.tagTerms.length - shownIndices.length);
  if (hiddenCount > 0) {
    const more = element("button", "expr-expand", `+${hiddenCount} more`);
    more.type = "button";
    more.title = "Show the rest of the tag expression";
    more.onclick = () => { state.exprExpanded = true; renderExpr(); $expr.querySelector(".expr-collapse")?.focus(); };
    $expr.append(more);
  } else if (state.tagTerms.length > EXPR_VISIBLE && state.exprExpanded) {
    const less = element("button", "expr-collapse", "Show less");
    less.type = "button";
    less.onclick = () => {
      state.exprExpanded = false;
      renderExpr();
      $expr.querySelector(".expr-expand")?.focus();
    };
    $expr.append(less);
  }
  const total = Number(state.exprTotal || 0);
  const countText = `${total.toLocaleString()} ${total === 1 ? "file" : "files"}`;
  if (state.tagTerms[0].op === "not") {
    $expr.append(element("span", "expr-hint", `Everything except ${state.tagTerms[0].name} \u2014 ${countText}`));
  } else {
    $expr.append(element("span", "expr-total", countText));
  }
  if (isCode()) $expr.append(element("span", "expr-hint", "Tags don't filter code search"));
  const add = element("button", "expr-add", "+ Tags\u2026");
  add.type = "button";
  add.title = "Add a tag to the filter";
  add.onclick = () => tagBrowser();
  const clear = element("button", "expr-clear", "Clear tags");
  clear.type = "button";
  clear.onclick = () => clearTag();
  $expr.append(add, clear);
  if (restore) {
    const chip = $expr.querySelectorAll(".expr-chip")[restore.index];
    const target = chip?.querySelector(`.${restore.role}`) || chip?.querySelector(".expr-op");
    target?.focus();
  }
}

/// All · Screenshots 4 · Images 9 · …: what the query found of each kind; a click shows only that kind.
function chip(title, icon, count, selected, action, number) {
  const button = element("button", "chip" + (selected ? " selected" : ""));
  if (icon) button.insertAdjacentHTML("beforeend", ICONS[icon]);
  button.append(title);
  if (count != null && (state.query.trim() || hasTagFilter())) button.append(element("span", "number", count.toLocaleString()));
  button.title = `${title} (${MOD}${number})`;
  button.setAttribute("aria-pressed", String(selected));
  button.onclick = action;
  return button;
}

/// The spinner for the first results, with what the search is doing and how many seconds it has been: a bare spinner
/// for half a minute looks like a hang. The phase comes from what the page knows (the shell's index activity — checking
/// folders, indexing — the vectors/model warming, the note `run()` sets); the seconds prove it is alive.
function startupText() {
  const app = state.app || {};
  // While the shell is checking folders or indexing, say so: a first search waiting on that work read as a hang when
  // the spinner only said "Searching" (the footer's line is easy to miss).
  const busy = ["starting", "syncing", "indexing", "finishing", "failed"].includes(app.activity) && app.line;
  const parts = [];
  if (busy) parts.push(String(app.line).replace(/[….]+$/, ""));
  if (state.warming) parts.push("loading the meaning model");
  else if (state.note) parts.push(state.note.replace(/[\s:…]+$/, ""));
  else if (!busy) parts.push("Searching");
  const phase = parts.join(" · ") || "Searching";
  const seconds = state.startupSince ? Math.max(0, Math.floor((Date.now() - state.startupSince) / 1000)) : 0;
  return `${phase}…${seconds >= 2 ? ` ${seconds} s` : ""}`;
}

let startupTicker = null;
function ensureStartupTicker() {
  if (startupTicker) return;
  startupTicker = setInterval(() => {
    const notes = document.querySelectorAll(".startup-note");
    if (!notes.length) {
      clearInterval(startupTicker);
      startupTicker = null;
      return;
    }
    const text = startupText();
    for (const note of notes) note.textContent = text;
  }, 1000);
}

/// A spinner with its note; the note is updated in place, so the spinner's animation doesn't restart every second.
function spinnerWithNote() {
  if (!state.startupSince) state.startupSince = Date.now();
  const box = centered(element("div", "spinner"), element("div", "startup-note", startupText()));
  ensureStartupTicker();
  return box;
}

function renderContent() {
  rebuildRank();
  hidePeek();   // the cells are rebuilt: a peek attached to an old one would be stale (and its album with it)
  closeHover();   // same for a player anchored to one of them; a pinned one has no anchor to lose
  painted = null;
  thumbnails.disconnect();
  $content.replaceChildren();
  $content.scrollTop = 0;
  if (!state.info.folders.length) $content.append(chooseFolders());
  else if (!state.query.trim() && !hasTagFilter()) $content.append(home());
  else if (state.codePhase) $content.append(codeHintOrOff());
  else if (!state.hasResults) $content.append(spinnerWithNote());
  // Words found nothing while the model loads: "Nothing found" would be a lie, and the answer is on its way.
  else if (state.warming) $content.append(spinnerWithNote());
  else if (!state.ranked.length && !state.weaker.length && !state.hiddenTotal) $content.append(nothingFound());
  else if (groupingActive() && state.onlyGroups && !state.groups?.length) {
    $content.append(centered(element("div", "tier-note",
      videoGroupView() ? "No duplicate videos at this difference." : "No look-alikes at this difference.")));
  }
  else if (isCode()) $content.append(codeList());
  else if (state.view === "table") $content.append(resultsTable());
  else $content.append(grid());
  syncActiveDescendant();
  // The cells are in place now: ask for the visible pictures at once, not only in `requestAnimationFrame` -- a
  // background or not-yet-painted web view can defer that frame, and the list would stay blank until a scroll.
  queueVisibleGridThumbs();
  requestAnimationFrame(queueVisibleGridThumbs);
}

function grid() {
  const box = element("div");
  box.append(cells(state.ranked, "grid"));
  if (state.weaker.length) {
    box.append(weakerToggle());
    if (state.showWeaker) box.append(cells(state.weaker, "grid weaker-results"));
  }
  if (state.tiered && (state.hiddenTotal > 0 || state.hidden.length)) {
    box.append(hiddenToggle());
    if (state.showHidden) {
      box.append(cells(state.hidden, "grid hidden-results"));
      if (state.loadingHidden) box.append(element("div", "tier-note", "Loading hidden images…"));
      else if (state.hiddenError) box.append(element("div", "tier-note", "Couldn't load the hidden images"));
      else if (state.hiddenOffset < state.hiddenTotal) {
        const count = Math.min(PAGE_SIZE, state.hiddenTotal - state.hiddenOffset);
        const more = element("button", "weaker-toggle hidden-more", `Show ${count.toLocaleString()} more hidden`);
        more.onclick = () => loadHidden();
        box.append(more);
      }
    }
  }
  return box;
}

/// The results as a table: Name, Size, Type, Date and Properties, sorted by a click on a heading. The chosen files are
/// ticked here too, and Move To, Copy To and Delete work on them as in the grid.
function resultsTable() {
  const wrap = element("div", "table-wrap");
  const table = element("table", "results-table");
  table.setAttribute("role", "grid");
  table.setAttribute("aria-label", "Results");
  if (isWindows) table.setAttribute("aria-multiselectable", "true");
  const head = element("thead");
  const headRow = element("tr");
  if (isWindows) {
    const cell = element("th", "check");
    cell.setAttribute("role", "columnheader");
    cell.setAttribute("aria-label", "Select");
    headRow.append(cell);
  }
  for (const column of COLUMNS) {
    const cell = element("th", column.key);
    cell.setAttribute("role", "columnheader");
    cell.setAttribute("aria-sort", state.sort?.key === column.key ? (state.sort.desc ? "descending" : "ascending") : "none");
    const button = element("button", "sort" + (state.sort?.key === column.key ? " sorted" : ""));
    button.append(column.title);
    if (state.sort?.key === column.key) button.append(element("span", "arrow", state.sort.desc ? "↓" : "↑"));
    button.title = `Sort by ${column.title}`;
    button.onmousedown = (event) => event.preventDefault();
    button.onclick = () => sortBy(column.key);
    cell.append(button);
    headRow.append(cell);
  }
  head.append(headRow);
  const body = element("tbody");
  for (const hit of shownHits(sortedHits(state.ranked))) body.append(tableRow(hit));
  if (state.weaker.length) {
    body.append(weakerTableRow());
    if (state.showWeaker) for (const hit of shownHits(sortedHits(state.weaker))) body.append(tableRow(hit));
  }
  if (state.tiered && (state.hiddenTotal > 0 || state.hidden.length)) {
    body.append(hiddenTableRow());
    if (state.showHidden) {
      for (const hit of shownHits(sortedHits(state.hidden))) body.append(tableRow(hit));
      if (state.hiddenOffset < state.hiddenTotal) body.append(hiddenMoreRow());
    }
  }
  table.append(head, body);
  wrap.append(table);
  return wrap;
}

/// The row that folds the weaker results away, between the table's strong rows and its weak ones.
function weakerTableRow() {
  const row = element("tr", "weaker-row");
  const cell = element("td");
  cell.colSpan = COLUMNS.length + (isWindows ? 1 : 0);
  cell.append(weakerToggle());
  row.append(cell);
  return row;
}

/// The row that folds the images below the weak cutoff away, under the weaker rows.
function hiddenTableRow() {
  const row = element("tr", "weaker-row hidden-row");
  const cell = element("td");
  cell.colSpan = COLUMNS.length + (isWindows ? 1 : 0);
  cell.append(hiddenToggle());
  row.append(cell);
  return row;
}

/// The row that fetches more of the hidden tail, under the hidden rows.
function hiddenMoreRow() {
  const row = element("tr", "weaker-row hidden-row");
  const cell = element("td");
  cell.colSpan = COLUMNS.length + (isWindows ? 1 : 0);
  const count = Math.min(PAGE_SIZE, state.hiddenTotal - state.hiddenOffset);
  const more = element("button", "weaker-toggle hidden-more", `Show ${count.toLocaleString()} more hidden`);
  more.onclick = () => loadHidden();
  cell.append(more);
  row.append(cell);
  return row;
}

/// One result in the table: its kind's icon, its name and the place that matched, size, type, date, and what the other
/// columns leave out.
function tableRow(hit) {
  const chosen = state.selected.has(hit.path);
  const row = element("tr", "result-row" + (hit.path === state.selection ? " selected" : "") + (chosen ? " checked" : ""));
  row.dataset.path = hit.path;
  row.setAttribute("role", "row");
  row.setAttribute("aria-selected", String(chosen));
  if (isWindows) {
    const cell = tableCell("check");
    if (MEDIA.has(hit.kind)) cell.append(checkboxFor(hit));
    row.append(cell);
  }
  const nameCell = tableCell("name-column");
  const name = element("div", "table-name");
  const icon = element("span", "type-icon");
  icon.innerHTML = ICONS[hit.kind] || ICONS.doc;
  const text = element("span", "name", "‎" + nameOf(hit.path));
  text.title = nameOf(hit.path);
  if (hit.info?.tags === "1") text.append(element("span", "tags-badge", "by tags"));
  name.append(icon, text);
  const place = placeOf(hit);
  if (place) name.append(element("span", "place", place));
  const group = groupingActive() ? groupOf(hit.path) : null;
  if (group && hit.path === groupHead(group)) name.append(groupBadge(hit));
  else if (group) row.classList.add("group-member");
  nameCell.append(name);
  const type = typeOf(hit), date = dateOf(hit.modified), properties = propertiesOf(hit);
  const typeCell = tableCell("type", type);
  typeCell.title = type;
  const dateCell = tableCell("date", date);
  dateCell.title = date;
  const propertiesCell = tableCell("properties", properties);
  propertiesCell.title = properties;
  row.append(nameCell, tableCell("size", hit.size > 0 ? bytes(hit.size) : ""), typeCell, dateCell, propertiesCell);
  wire(row, hit);
  peekOnHover(row, hit);   // the list needs it more than the grid: there is no picture in a row to look at
  return row;
}

function tableCell(className, text) {
  const cell = element("td", className, text);
  cell.setAttribute("role", "gridcell");
  return cell;
}

/// A click on a heading sorts by it; a second click turns the order around.
function sortBy(key) {
  state.sort = state.sort?.key === key ? { key, desc: !state.sort.desc } : { key, desc: false };
  renderContent();
}

/// The order the table's column puts two results in; `sortedHits` and a page inserted into a sorted table both use
/// exactly this one, so they can't disagree about where a row goes.
function compareHits(a, b) {
  const { key, desc } = state.sort;
  const value = (hit) => {
    switch (key) {
      case "name": return nameOf(hit.path).toLocaleLowerCase();
      case "size": return Number(hit.size) || 0;
      case "type": return typeOf(hit).toLocaleLowerCase();
      case "date": return Number(hit.modified) || 0;
      default: return propertiesOf(hit).toLocaleLowerCase();
    }
  };
  const left = value(a), right = value(b);
  const order = typeof left === "number" ? left - right : left.localeCompare(right, undefined, { numeric: true });
  return order ? order * (desc ? -1 : 1) : nameOf(a.path).localeCompare(nameOf(b.path), undefined, { numeric: true });
}

/// The results by the table's column, in the direction chosen; without a column, the best match first.
function sortedHits(hits) {
  return state.sort ? [...hits].sort(compareHits) : hits;
}

/// The table's Type: the extension as file managers show it, or what kind it is when it has none.
function typeOf(hit) {
  const extension = extensionOf(hit.path);
  return extension ? extension.toUpperCase() : KIND_TITLE[hit.kind] || "File";
}

/// What the other columns don't say: a picture's size, a document's pages, a recording's length, code's lines.
function propertiesOf(hit) {
  const info = hit.info || {};
  const parts = [];
  if (info.width && info.height) parts.push(`${info.width} × ${info.height}`);
  if (info.pages) parts.push(Number(info.pages) === 1 ? "1 page" : `${Number(info.pages).toLocaleString()} pages`);
  else if (info.read_to != null) parts.push("partly read");
  if (info.lines) parts.push(Number(info.lines) === 1 ? "1 line" : `${Number(info.lines).toLocaleString()} lines`);
  if (info.duration) parts.push(clock(Number(info.duration)));
  // A recording read by its tags has no length (nothing was decoded): its artist and album say more.
  if (info.tags === "1") {
    const tags = [info.artist, info.album].filter(Boolean).join(" — ");
    if (tags) parts.push(tags);
  }
  return parts.join(" · ");
}

function cells(hits, className) {
  const box = element("div", className);
  if (className === "grid" && isWindows) {
    box.setAttribute("role", "listbox");
    box.setAttribute("aria-multiselectable", "true");
  }
  for (const entry of groupEntries(hits)) {
    if (!entry.group) {
      box.append(cell(entry.hit));
      continue;
    }
    // An open group is one green frame across the row, its pictures in a grid of their own.
    const block = element("div", "group-block");
    for (const hit of entry.group) block.append(cell(hit));
    box.append(block);
  }
  return box;
}

/// A result in the grid: its picture in a fixed box (a picture's own shape never sizes the cell), what kind it is,
/// the page or moment that matched, its name and folder.
function cell(hit) {
  const chosen = state.selected.has(hit.path);
  const item = element("div", "cell" + (hit.path === state.selection ? " selected" : "") + (chosen ? " checked" : ""));
  item.dataset.path = hit.path;
  item.setAttribute("role", "option");
  item.setAttribute("aria-selected", String(chosen));
  item.setAttribute("aria-label", `${KIND_TITLE[hit.kind] || "File"}, ${nameOf(hit.path)}, ${reasonOf(hit)}`);
  const picture = element("div", "picture");
  picture.append(cellPicture(hit));
  if (isWindows && MEDIA.has(hit.kind)) picture.append(checkboxFor(hit));
  if (hit.kind !== "image" && hit.kind !== "screenshot") {
    const badge = element("span", "kind-badge");
    badge.innerHTML = ICONS[hit.kind] || ICONS.doc;
    picture.append(badge);
  }
  const group = groupingActive() ? groupOf(hit.path) : null;
  if (group && hit.path === groupHead(group)) {
    picture.append(groupBadge(hit));
  } else if (group) {
    item.classList.add("group-member");
  }
  const place = placeOf(hit);
  if (place) picture.append(element("span", "place on-image", place));
  const name = element("div", "name", "‎" + nameOf(hit.path));
  if (hit.info?.tags === "1") name.append(element("span", "tags-badge", "by tags"));
  item.append(picture, name, folderLine(folderOf(hit)));
  wire(item, hit);
  peekOnHover(item, hit);
  return item;
}

/// A click on the checkbox is the same choice as a click on the picture: plain takes it (a group's best match takes
/// the group), Shift+click takes the range from the last one, Alt+click lets go of its group, Ctrl/⌘ toggles one.
function checkboxFor(hit) {
  const box = element("button", "checkbox");
  box.type = "button";
  box.setAttribute("role", "checkbox");
  box.setAttribute("aria-label", `Select ${nameOf(hit.path)}`);
  box.innerHTML = ICONS.check;
  const mixed = mixedChoice(hit.path);
  box.classList.toggle("mixed", mixed);
  box.setAttribute("aria-checked", mixed ? "mixed" : String(state.selected.has(hit.path)));
  box.onmousedown = (event) => { event.stopPropagation(); event.preventDefault(); };
  box.onclick = (event) => {
    event.stopPropagation();
    if (event.shiftKey || event.altKey) { pick(hit, event); return; }
    toggleSelected(hit.path);
    // Ticking is a click on the result, not a way to keep typing: move the cursor and the keyboard to that row, so
    // G and Delete act on what was just chosen instead of the search field.
    select(hit.path);
    box.closest("[data-path]")?.focus({ preventScroll: true });
  };
  return box;
}

/// A group's representative whose own file is not chosen while some of its copies are: the tick goes grey (aria "mixed")
/// and the next click clears the copies — the second step after "drop the head, keep the copies".
function mixedChoice(path) {
  if (!groupingActive()) return false;
  const group = groupOf(path);
  return Boolean(group && group[0] === path && !state.selected.has(path)
    && group.some((member) => state.selected.has(member)));
}

/// The picture of a cell: the photo or screenshot, the frame or page that matched (from the helper, once the cell
/// scrolls into view), a document's passage in small print, or the kind's icon.
function cellPicture(hit) {
  if (hit.kind === "audio") return bigIcon("audio");
  const what = renderOf(hit);
  if (what) {
    const image = element("img", hit.kind === "pdf" ? "page" : "");
    image.alt = "";
    image.dataset.render = JSON.stringify([...what, Math.min(512, Math.round(240 * (window.devicePixelRatio || 1)))]);
    image.dataset.thumbKey = what[0] === "image"
      ? `img:${hit.path}|${pictureVersion(hit)}`
      : `seg:${hit.path}|${what[1]}|${pictureVersion(hit)}`;
    thumbnails.observe(image);
    return image;
  }
  if (hit.kind === "doc" && hit.excerpt) {
    const card = element("div", "text-card");
    card.dir = "auto";
    card.innerHTML = marked(hit.excerpt.slice(0, 600));
    return card;
  }
  return bigIcon(hit.kind, true);
}

function bigIcon(kind, quiet) {
  const icon = element("div", "big-icon" + (quiet ? " quiet" : ""));
  icon.innerHTML = ICONS[kind] || ICONS.doc;
  return icon;
}

/// Pictures are asked of the helper as their cells come into view: a search can show a hundred of them. Each answer
/// carries one picture, so the visible ones appear as they are ready instead of waiting for a whole page; the helper
/// caches every render for the session and the page keeps the URLs it has seen.
const thumbnails = new IntersectionObserver((entries) => {
  for (const entry of entries) {
    if (!entry.isIntersecting) continue;
    const image = entry.target;
    thumbnails.unobserve(image);
    loadCellPicture(image);
  }
}, { root: $content, rootMargin: "300px" });

function loadCellPicture(image) {
  if (image.src) return;
  const [kind, loc, pixels] = JSON.parse(image.dataset.render);
  const path = image.closest("[data-path]")?.dataset.path;
  if (!path) return;
  loadRenderedImage(image, path, kind, loc, pixels,
    (file) => { if (image.isConnected) image.closest("[data-path]").dataset.thumb = file; },
    (shown) => shown.replaceWith(bigIcon(kind === "image" ? "image" : kind, true)),
    image.dataset.thumbKey);
}

/// The observer can miss cells while a full render is replacing the grid (and the old pending images are gone);
/// ask for whatever is actually near the viewport after a render. `rendered()` makes a second request harmless.
function queueVisibleGridThumbs() {
  const box = $content.getBoundingClientRect();
  for (const image of $content.querySelectorAll("img[data-render]")) {
    if (image.src) continue;
    const rect = image.getBoundingClientRect();
    if (rect.bottom < box.top - 300 || rect.top > box.bottom + 300) continue;
    loadCellPicture(image);
  }
}

function folderLine(text, tag = "div") {
  const line = element(tag, "folder");
  const inner = document.createElement("bdi");
  inner.textContent = text;
  line.append(inner);
  line.title = text;
  return line;
}

/// Closing weaker or hidden takes only that layer's now-invisible files out of the selection. A look-alike copy
/// folded in the main list is not in this layer and stays chosen.
/// A layer the person folded: its files leave the choice, and a cursor inside it goes to the last visible file before
/// the fold (the first one after it when nothing precedes it), never to the top of the list.
function foldLayer(layer) {
  const order = rows();   // still with the layer: this is called before its flag is flipped
  const folded = new Set(layer.map((hit) => hit.path));
  const inside = order.filter((hit) => folded.has(hit.path));
  const firstAt = inside.length ? order.indexOf(inside[0]) : -1;
  const before = firstAt > 0 ? order.slice(0, firstAt).filter((hit) => !folded.has(hit.path)).at(-1) : null;
  const after = order.find((hit) => !folded.has(hit.path)) ?? null;
  for (const path of [...state.selected]) if (folded.has(path)) state.selected.delete(path);
  if (state.anchor && folded.has(state.anchor)) state.anchor = null;
  if (state.selection && folded.has(state.selection)) state.selection = (before ?? after)?.path ?? null;
}

function weakerToggle() {
  const count = state.weaker.length;
  const toggle = element("button", "weaker-toggle weaker-main" + (state.showWeaker ? " open" : ""));
  toggle.innerHTML = ICONS.chevron;
  toggle.append(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`);
  toggle.onmousedown = (event) => event.preventDefault();
  toggle.onclick = () => {
    const closing = state.showWeaker;
    // Folding is the person's click; exactly the files it hides leave the choice, so a batch operation cannot reach
    // one that is no longer on screen. Opening only adds rows.
    if (closing) foldLayer(state.weaker);
    state.showWeaker = !state.showWeaker;
    const scroll = $content.scrollTop;
    renderContent();
    $content.scrollTop = scroll;
    renderSide();
    renderBatch();
    renderStatus();
  };
  return toggle;
}

/// The fold for the images below the weak cutoff: opened, it fetches and shows them a page at a time.
function hiddenToggle() {
  const toggle = element("button", "weaker-toggle hidden-toggle" + (state.showHidden ? " open" : ""));
  toggle.innerHTML = ICONS.chevron;
  toggle.append(state.showHidden ? "Hidden images"
    : `${state.hiddenTotal.toLocaleString()} hidden ${state.hiddenTotal === 1 ? "image" : "images"}`);
  toggle.onmousedown = (event) => event.preventDefault();
  toggle.onclick = () => {
    const closing = state.showHidden;
    // Folding is the person's click; exactly the files it hides leave the choice, so a batch operation cannot reach
    // one that is no longer on screen. Opening only adds rows.
    if (closing) foldLayer(state.hidden);
    state.showHidden = !state.showHidden;
    const scroll = $content.scrollTop;
    renderContent();
    $content.scrollTop = scroll;
    renderSide();
    renderBatch();
    renderStatus();
    if (state.showHidden && !state.hidden.length) loadHidden();
  };
  return toggle;
}

/// Fetches the next page of the hidden tail (below the weak cutoff): a search of its own, since the main ranking
/// leaves those images out. They are ranked by cosine as well, so the fold opens from its best image down.
function loadHidden() {
  if (state.loadingHidden || !state.tiered || !state.hasResults || !state.query.trim()) return;
  if (state.hiddenOffset >= state.hiddenTotal) return;
  const generation = state.generation;
  const filter = pageFilter();
  const limit = Math.min(PAGE_SIZE, state.hiddenTotal - state.hiddenOffset);
  const offset = state.hiddenOffset;
  state.loadingHidden = true;
  state.hiddenError = null;
  // Opening the fold and then filling it must not jump the list: the spinner and the appended page redraw the content
  // twice, so both keep the first visible cell where it was.
  const anchor = scrollAnchor();
  const scroll = $content.scrollTop;
  renderContent();
  $content.scrollTop = scroll;
  restoreScrollAnchor(anchor);
  ask({ op: "search", q: state.text, code: false, meaning: state.meaning,
        limit, offset,
        ...(state.tagTerms.length ? { tag_expression: state.tagTerms } : {}),
        ...(filter?.kinds ? { kinds: filter.kinds } : {}),
        ...(filter?.section ? { section: filter.section } : {}),
        by_cosine: true, cosine_ceiling: state.tierCutoffs.weak })
    .then((reply) => {
      if (generation !== state.generation) return;
      const seen = new Set(state.hidden.map((hit) => hit.path));
      const page = (reply.hits || []).filter((hit) => !seen.has(hit.path));
      state.hidden.push(...page);
      state.hiddenOffset = reply.next_offset ?? (offset + (reply.consumed ?? (reply.hits || []).length));
      state.loadingHidden = false;
      const at = scrollAnchor();
      const top = $content.scrollTop;
      renderContent();
      $content.scrollTop = top;
      restoreScrollAnchor(at);
      renderSide();
      renderStatus();
      renderBatch();
    })
    .catch((error) => {
      if (generation !== state.generation) return;
      state.loadingHidden = false;
      state.hiddenError = String(error);
      const at = scrollAnchor();
      const top = $content.scrollTop;
      renderContent();
      $content.scrollTop = top;
      restoreScrollAnchor(at);
    });
}

/// Code results, one under another: the file, where in its repo, the lines that matched.
function codeList() {
  const box = element("div", "code-list");
  box.setAttribute("role", "listbox");
  box.setAttribute("aria-label", "Code results");
  for (const hit of state.ranked) box.append(codeRow(hit));
  if (state.weaker.length) {
    box.append(weakerToggle());
    if (state.showWeaker) for (const hit of state.weaker) box.append(codeRow(hit, true));
  }
  return box;
}

function codeRow(hit, weaker) {
  const item = element("div", "row" + (hit.path === state.selection ? " selected" : "") + (weaker ? " weaker-results" : ""));
  item.dataset.path = hit.path;
  item.setAttribute("role", "option");
  const icon = element("div", "icon");
  icon.innerHTML = ICONS.code;
  const text = element("div", "text");
  const head = element("div", "head");
  head.append(element("span", "title", "‎" + nameOf(hit.path)));
  const place = placeOf(hit);
  if (place) head.append(element("span", "place", place));
  head.append(folderLine(folderOf(hit), "span"));
  text.append(head);
  if (hit.excerpt) {
    const lines = element("div", "lines");
    lines.innerHTML = marked(hit.excerpt);
    text.append(lines);
  }
  item.append(icon, text);
  wire(item, hit);
  return item;
}

/// A result's clicks: one selects it, two open it, the other button offers what to do with the file. The field keeps
/// the keyboard (as on the Mac: ← → move the selection once you've picked a result).
function wire(item, hit) {
  // The keyboard stays with the results after a click, as in a file manager: Del and the F-keys work right away, and
  // the arrows, Space and Enter are answered at the document level, which never looks at the focus. Out of the Tab
  // order (the field is reached by Tab, Ctrl+F or a click).
  item.tabIndex = -1;
  // Dragged out of the window, the file goes along (to a file manager, a mail, a chat). On Linux, WebKit's own drag with
  // the file's address: GTK starts it from the press, as Wayland wants (a drag started later is refused).
  if (isLinux) {
    item.draggable = true;
    item.ondragstart = (event) => {
      const address = "file://" + hit.path.split("/").map(encodeURIComponent).join("/");
      event.dataTransfer.setData("text/uri-list", address);
      event.dataTransfer.setData("text/plain", hit.path);
      event.dataTransfer.effectAllowed = "copy";
    };
  }
  // Elsewhere: pressed and moved a little, the system's drag (which needs the button down).
  item.onmousedown = (event) => {
    if (event.button !== 0 || isLinux) return;
    event.preventDefault();
    const [x, y] = [event.clientX, event.clientY];
    const moved = (move) => {
      if (Math.hypot(move.clientX - x, move.clientY - y) < 6) return;
      done();
      invoke("drag_out", { path: hit.path, icon: item.dataset.thumb || null }).catch(() => {});
    };
    const done = () => {
      window.removeEventListener("mousemove", moved);
      window.removeEventListener("mouseup", done);
    };
    window.addEventListener("mousemove", moved);
    window.addEventListener("mouseup", done);
  };
  item.onclick = (event) => { item.focus({ preventScroll: true }); pick(hit, event); };
  item.ondblclick = () => open(hit);
  item.oncontextmenu = (event) => {
    event.preventDefault();
    // The menu acts on what was clicked — every ticked file when it is one of them, just this file otherwise — and
    // never changes the selection: a right click is how one opens a menu, not how one chooses files.
    select(hit.path);
    const ticked = state.selected.has(hit.path) ? selectedHits() : [];
    const media = isWindows && MEDIA.has(hit.kind);
    const fileTargets = ticked.length ? ticked : media ? [hit] : [];
    const pathTargets = ticked.length ? ticked : [hit];
    const items = [
      ["Open", () => open(hit)],
      [`Show in ${FILE_MANAGER}`, () => reveal(hit)],
      null,
      ["Copy", () => invoke("copy_file", { path: hit.path }).catch(failed)],
      [pathTargets.length > 1 ? "Copy Paths" : "Copy Path", () => copyPaths(pathTargets)],
    ];
    if (hit.kind === "video" && hit.loc != null) {
      // The moment the result matched: the helper renders it at the video's own size, the shell saves or copies it.
      items.push(null,
        [`Save Frame at ${clock(hit.loc)}…`, () => saveFrame(hit.path, "video", hit.loc)],
        ["Copy Frame", () => copyFrame(hit.path, "video", hit.loc)]);
    }
    if (hit.kind === "video") {
      // Two separate things (a sequence of stills, or one contact sheet), both beside the video and neither overwriting.
      items.push(["Extract frames…", () => framesDialog(hit, "sequence")],
                 ["Contact sheet…", () => framesDialog(hit, "sheet")]);
    }
    if (hit.kind === "image" || hit.kind === "screenshot") {
      // The picture itself changes - no edited copy - and Ctrl+Z in the window puts it back.
      items.push(null,
        ["Rotate left", () => rotatePicture(hit, 270)],
        ["Rotate right", () => rotatePicture(hit, 90)],
        ["Flip horizontally", () => rotatePicture(hit, 0, "horizontal")],
        ["Flip vertically", () => rotatePicture(hit, 0, "vertical")],
        ["Crop, resize, format…", () => { state.selection = hit.path; render(); toggleBig(); }]);
    }
    if (MEDIA.has(hit.kind)) items.push(null, ["Find similar", () => findSimilar(hit)]);
    if (fileTargets.length) {
      items.push(null, ["Move To…", () => moveOrCopy("move", fileTargets)],
                 ["Copy To…", () => moveOrCopy("copy", fileTargets)],
                 ["Delete (Recycle Bin)", () => confirmDelete(fileTargets)]);
    }
    showMenu(event.clientX, event.clientY, items);
  };
}

/// "Find similar": the clicked file's own vector becomes the query, ranked by cosine. The field names what the
/// results are; typing anything in it goes back to ordinary searches.
function findSimilar(hit) {
  state.like = hit.path;
  setQuery(`similar: ${nameOf(hit.path)}`);
}

function select(path) {
  state.selection = path;
  state.navigated = true;
  // The results grow without a cap, so a key press must not walk every cell: drop the old mark, set the new one.
  for (const item of $content.querySelectorAll("[data-path].selected")) {
    if (item.dataset.path !== path) item.classList.remove("selected");
  }
  $content.querySelector(`[data-path="${CSS.escape(path)}"]`)?.classList.add("selected");
  syncActiveDescendant();
  // With the keyboard already on the results (Tab, a click, an arrow), the focus follows the cursor, so Del and the
  // F-keys always name the highlighted file.
  const active = document.activeElement;
  if (active instanceof Element && active.closest("[data-path]")) {
    $content.querySelector(`[data-path="${CSS.escape(path)}"]`)?.focus({ preventScroll: true });
  }
  $content.querySelector(".selected")?.scrollIntoView({ block: "nearest" });
  renderSide();
  if (!$big.hidden) renderBig();
}

/// The result the field's arrows are on, for a screen reader. The field keeps the keyboard (as on the Mac), so it names
/// the chosen option rather than the option taking focus itself.
function syncActiveDescendant() {
  const list = $content.querySelector('[role="listbox"], [role="grid"]');
  if (!list) {
    $query.removeAttribute("aria-activedescendant");
    $query.removeAttribute("aria-controls");
    return;
  }
  if (!list.id) list.id = "results";
  $query.setAttribute("aria-controls", list.id);
  const option = list.querySelector('[role="option"].selected, [role="row"].selected');
  if (!option) {
    $query.removeAttribute("aria-activedescendant");
    return;
  }
  if (!option.id) option.id = `result-${++resultSeq}`;
  $query.setAttribute("aria-activedescendant", option.id);
}

/// Arrows move through the grid: ↑ ↓ by a row, ← → by one.
function move(step) {
  const shown = rows();
  if (!shown.length) return;
  const index = shown.findIndex((hit) => hit.path === state.selection);
  select(shown[Math.max(0, Math.min(shown.length - 1, (index < 0 ? -1 : index) + step))].path);
}

// MARK: Choosing files

/// The file results on show, once each: what Select All and the ranges go through (the whole list, not the part on
/// screen). Code results aren't among them.
function operable() {
  const seen = new Set();
  return rows().filter((hit) => {
    if (!isWindows || !MEDIA.has(hit.kind) || seen.has(hit.path)) return false;
    seen.add(hit.path);
    return true;
  });
}

/// Every file result in the lists on show, folded group copies included: what Select All takes, so a group's hidden
/// copies count instead of silently leaving five files out of the 102 the person sees. "Groups only" is the same list
/// the person sees: a single file it leaves out is not taken either.
function everyOperable() {
  const lists = [state.ranked, ...(state.showWeaker ? [state.weaker] : []), ...(state.showHidden ? [state.hidden] : [])];
  const byPath = new Map(allHits().map((hit) => [hit.path, hit]));
  const seen = new Set();
  const out = [];
  const take = (path) => {
    const group = groupingActive() ? groupOf(path) : null;
    for (const member of group ?? [path]) {
      const hit = byPath.get(member);
      if (!hit || seen.has(member) || !isWindows || !MEDIA.has(hit.kind)) continue;
      seen.add(member);
      out.push(hit);
    }
  };
  for (const list of lists) {
    for (const entry of groupEntries(list)) {
      if (entry.group) for (const hit of entry.group) take(hit.path);
      else take(entry.hit.path);
    }
  }
  return out;
}

/// The chosen results, in the order they're shown (a path chosen and since gone is left out). Folded copies count:
/// an operation on a group acts on all of it, not only on the representative left in sight.
function selectedHits() {
  const byPath = new Map(allHits().map((hit) => [hit.path, hit]));
  return [...state.selected].map((path) => byPath.get(path)).filter(Boolean);
}

/// What Delete works on: the ticked files, or — when nothing is ticked — the one under the cursor, as file managers do.
function deletableHits() {
  const hits = selectedHits();
  if (hits.length) return hits;
  const hit = selectedHit();
  return hit && isWindows && MEDIA.has(hit.kind) ? [hit] : [];
}

/// Puts the keyboard on the results, at the active file (the first one when there is none yet). False when there are
/// no results to point at.
function focusActiveRow() {
  if (!rows().length) return false;
  if (!state.selection) select(rows()[0].path);
  const row = $content.querySelector(`[data-path="${CSS.escape(state.selection)}"]`);
  if (!row) return false;
  row.focus({ preventScroll: true });
  return true;
}

/// The keyboard sits on a result rather than in the search field: Tab puts it there, and the arrows and Space act on it
/// before the first move (the flag `navigated` only rises once something has moved).
function onResult() {
  return document.activeElement instanceof Element && document.activeElement.closest("[data-path]") !== null;
}

function selectedSize(hits) {
  return hits.reduce((sum, hit) => sum + (Number(hit.size) || 0), 0);
}

function clearSelection(paint = true) {
  if (!state.selected.size && state.anchor == null) return;
  state.selected.clear();
  state.anchor = null;
  if (paint) paintSelection();
}

function selectAll() {
  state.selected = new Set(everyOperable().map((hit) => hit.path));
  state.anchor = state.selection;
  paintSelection();
}

function toggleSelected(path) {
  const group = groupingActive() ? groupOf(path) : null;
  if (group && group[0] === path) {
    // The representative is a three-step switch: all → the copies alone (grey tick) → none → all.
    if (state.selected.has(path)) {
      state.selected.delete(path);
    } else if (group.some((member) => state.selected.has(member))) {
      for (const member of group) state.selected.delete(member);
    } else {
      for (const member of group) state.selected.add(member);
      state.anchor = path;
    }
  } else if (state.selected.has(path)) {
    // Off one file only, even for a copy: "keep this one and drop the rest" stays one click.
    state.selected.delete(path);
  } else {
    state.selected.add(path);
    state.anchor = path;
  }
  state.navigated = true;
  paintSelection();
}

/// A representative taken as a whole: its copies come with it. Ticking a copy takes only that copy.
function selectWholeGroup(path) {
  const group = groupingActive() ? groupOf(path) : null;
  if (group && group[0] === path) for (const member of group) state.selected.add(member);
}

/// A click on a result: one picks it (and only it), Ctrl adds or takes it away, Shift takes the range from the last
/// one picked. A document or a piece of code can't be moved, copied or deleted: clicking one clears what was chosen.
/// A click on a result moves the cursor (the blue frame and the side preview) and nothing else: ticking is deliberate —
/// the checkbox, Ctrl/Shift+click, Insert or Ctrl+A — so browsing can't choose a file, or a whole look-alike group, by
/// accident. A document can't be ticked at all.
function pick(hit, event) {
  // Alt+click: let go of this picture's look-alike group, and only it — the fast way out of a whole group being
  // ticked. The badge keeps its one job (folding); an empty group or no grouping leaves the gesture unused.
  if (event.altKey && isWindows && MEDIA.has(hit.kind)) {
    const group = groupingActive() ? groupOf(hit.path) : null;
    if (!group) return;
    let cleared = false;
    for (const path of group) if (state.selected.delete(path)) cleared = true;
    if (cleared) {
      state.anchor = hit.path;
      select(hit.path);
      paintSelection();
    }
    return;
  }
  if (!isWindows || !MEDIA.has(hit.kind)) {
    select(hit.path);
    return;
  }
  const list = operable().map((item) => item.path);
  if (event.shiftKey) {
    if (state.anchor && list.includes(state.anchor) && list.includes(hit.path)) {
      const from = list.indexOf(state.anchor), to = list.indexOf(hit.path);
      if (!event.ctrlKey && !event.metaKey) state.selected.clear();
      for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) state.selected.add(list[index]);
    } else {
      state.selected.add(hit.path);
      selectWholeGroup(hit.path);
      state.anchor = hit.path;
    }
  } else if (event.ctrlKey || event.metaKey) {
    if (state.selected.has(hit.path)) state.selected.delete(hit.path);
    else {
      state.selected.add(hit.path);
      selectWholeGroup(hit.path);
    }
    state.anchor = hit.path;
  } else {
    state.anchor = hit.path;   // where a Shift+click would start from; no file is chosen by it
  }
  select(hit.path);
  paintSelection();
}

/// Shift+arrows: the range from where choosing started to the focus now. `step` counts results, so the caller passes
/// a row's worth of columns in the grid and one in the table.
function extendSelection(step) {
  const list = operable().map((hit) => hit.path);
  if (!list.length) return;
  const at = list.indexOf(state.selection);
  if (at < 0) return;   // the focus is on something that can't be moved: no range to take yet
  const to = Math.max(0, Math.min(list.length - 1, at + step));
  state.anchor = state.anchor && list.includes(state.anchor) ? state.anchor : list[to];
  const from = Math.max(0, list.indexOf(state.anchor));
  state.selected.clear();
  for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) state.selected.add(list[index]);
  select(list[to]);
  paintSelection();
}

/// The chosen files' checkboxes and the panel, without rebuilding the grid (which would lose the scroll place).
function paintSelection() {
  const paint = (item) => {
    const path = item.dataset.path;
    const chosen = state.selected.has(path);
    item.classList.toggle("checked", chosen);
    item.setAttribute("aria-selected", String(chosen));
    const box = item.querySelector(".checkbox");
    if (box) {
      const mixed = mixedChoice(path);
      box.classList.toggle("mixed", mixed);
      box.setAttribute("aria-checked", mixed ? "mixed" : String(chosen));
    }
  };
  // Only the cells whose state can have changed (what was chosen before, and what is now); a big change, or a first
  // paint, goes over all of them. A copy's change can flip its group head's grey tick, so the heads come along.
  const touched = new Set([...(painted ?? []), ...state.selected]);
  if (groupingActive()) {
    for (const path of [...touched]) {
      const group = groupOf(path);
      if (group && group[0] !== path) touched.add(group[0]);
    }
  }
  if (painted && touched.size <= 64) {
    for (const path of touched) {
      const item = $content.querySelector(`[data-path="${CSS.escape(path)}"]`);
      if (item) paint(item);
    }
  } else {
    for (const item of $content.querySelectorAll("[data-path]")) paint(item);
  }
  painted = new Set(state.selected);
  paintGroupBadges();
  renderGroups();
  renderBatch();
  renderSide();
  renderStatus();
}

/// A group's badge says when some of its files are chosen — folded copies included, so a hidden selection is visible.
function paintGroupBadges() {
  for (const badge of $content.querySelectorAll(".group-badge")) {
    const group = groupOf(badge.dataset.group);
    if (group) decorateGroupBadge(badge, group);
  }
}

function copyPaths(chosen = null) {
  const hits = chosen ?? selectedHits();
  const paths = hits.length ? hits.map((hit) => hit.path) : [state.selection].filter(Boolean);
  if (!paths.length) return;
  navigator.clipboard.writeText(paths.join("\n"))
    .then(() => setNote(paths.length === 1 ? "Copied the path" : `Copied ${paths.length.toLocaleString()} paths`))
    .catch((error) => failed(`The paths couldn't be copied: ${error}`));
}

/// One file alone isn't worth a panel (DigUp handles it faster): two is the smallest list.
const TC_MIN = 2;

/// The results in Total Commander's panel: the chosen ones, or the ones shown when nothing is chosen; `every` asks the
/// helper for the whole ranking of this search instead (loaded or not, the Images filter's hidden layer included), in
/// the order the window shows them. The panel holds the real files, so operations there are the usual ones and the
/// watcher takes the changes.
async function toTotalCommander(every) {
  if (!state.tc || (!state.query.trim() && !hasTagFilter())) return;
  let paths;
  if (!every) {
    const chosen = selectedHits();
    paths = (chosen.length ? chosen : rows()).map((hit) => hit.path);
  } else {
    setNote("Collecting the results…");
    const filter = pageFilter();
    try {
      const reply = await ask({ op: "search", q: state.text, code: isCode(),
                                meaning: state.meaning,
                                ...(state.tagTerms.length ? { tag_expression: state.tagTerms } : {}),
                                limit: 20000,
                                ...(state.like && !isCode() ? { like: state.like } : {}),
                                ...(filter?.kinds ? { kinds: filter.kinds } : {}),
                                ...(filter?.section ? { section: filter.section } : {}),
                                // The panel shows the Images layers by cosine: the whole ranking, hidden tail too.
                                ...(state.tiered && !isCode() ? { by_cosine: true } : {}) });
      paths = sortedHits(reply.hits || []).map((hit) => hit.path);
    } catch (error) {
      failed(`The results couldn't be collected: ${error}`);
      return;
    }
  }
  if (paths.length < TC_MIN) {
    setNote("One file is quicker to handle here.");
    return;
  }
  try {
    const answer = await invoke("open_in_totalcmd", { paths });
    setNote(answer.opened === answer.total
      ? `Opened ${answer.opened.toLocaleString()} in Total Commander`
      : answer.capped ? `Opened the first ${answer.opened.toLocaleString()} of ${answer.total.toLocaleString()}`
      : `Opened ${answer.opened.toLocaleString()} of ${answer.total.toLocaleString()}: the rest are gone`);
  } catch (error) {
    failed(error);
  }
}

/// All · Media 14 · Screenshots 4 · …: the media count is the four kinds together.
/// The chips' numbers from a list of strong results: the fallback for a helper that doesn't send kind counts.
function countsOf(hits) {
  if (isCode()) return { code: hits.length };
  const counts = {};
  for (const hit of hits) {
    const key = FILTER_OF_KIND[hit.kind];
    if (key) counts[key] = (counts[key] || 0) + 1;
  }
  return counts;
}

/// The chips' numbers for the whole query: the helper's `section_totals` — how many files each filter's list holds,
/// one definition per filter, the same on every request, so switching filters can't rewrite them. A helper too old for
/// them gets its kind totals; the first versions' fallback is this page's strong hits.
function countsOfReply(reply, strongHits) {
  const sections = reply?.section_totals;
  if (sections && typeof sections === "object" && Object.keys(sections).length) {
    const counts = { code: Number(sections.all) || 0 };
    for (const key of ["images", "documents", "ocr", "video", "audio"]) {
      counts[key] = Number(sections[key]) || 0;
    }
    return counts;
  }
  const totals = reply?.kind_totals;
  const kinds = totals && Object.keys(totals).length ? totals : reply?.kind_counts;
  if (!kinds || typeof kinds !== "object" || !Object.keys(kinds).length) return countsOf(strongHits);
  if (isCode()) return { code: Number(kinds.code) || 0 };
  const counts = {};
  for (const [kind, count] of Object.entries(kinds)) {
    const key = FILTER_OF_KIND[kind];
    if (key) counts[key] = (counts[key] || 0) + (Number(count) || 0);
  }
  return counts;
}

// MARK: Moving, copying and deleting

let operationNumber = 0;   // the window's number for its operations, which cancel and the events go by
let operationView = null;  // the sheet's bar, line and Cancel while an operation runs
let sheetReturn = null;    // the control a sheet gives the keyboard back to, if it came from one
let operationSheet = null; // the timer that shows the sheet only if the work takes a moment
let noteTimer = null;

/// The bar between the results and the status bar: how much is chosen and what can be done with it.
function renderBatch() {
  const items = operable();
  // The bar is also Total Commander's when the results hold no files at all (a code search): its actions are the only
  // ones there.
  const tc = Boolean(state.tc) && rows().length > 0;
  $batch.hidden = !items.length && !tc;
  if ($batch.hidden) return;
  const chosen = selectedHits();
  $batchSummary.textContent = chosen.length
    ? `${chosen.length.toLocaleString()} selected · ${bytes(selectedSize(chosen))}`
    : items.length ? "Select files to copy, move, or delete · F5 copy · F6 move · F8 delete"
    : "Open these results in Total Commander";
  const any = chosen.length > 0;
  $batchToggle.hidden = !items.length;
  $batchToggle.textContent = any ? "Deselect All" : "Select All";
  $batchToggle.title = any ? "Deselect All (Ctrl+Shift+A)" : "Select All (Ctrl+A)";
  $batchToggle.setAttribute("aria-keyshortcuts", any ? "Control+Shift+A" : "Control+A");
  for (const id of ["batch-paths", "batch-tag", "batch-untag", "batch-copy", "batch-move", "batch-delete"]) {
    $(id).hidden = !items.length;
    $(id).disabled = !chosen.length;
  }
  $("batch-file-divider").hidden = !items.length;
  $("batch-tc-divider").hidden = !tc;
  for (const id of ["batch-tc", "batch-tc-all"]) {
    $(id).hidden = !tc;
    $(id).disabled = !tc;
  }
}

/// What `file_operation` takes: the size and date the search knew, so a file that changed since then is left alone.
function chosenItems(files) {
  return files.map((hit) => ({ path: hit.path, size: hit.size ?? null, mtime: hit.modified ?? null }));
}

/// Whether Settings asks first for this operation (`operation_confirmations`); asking is the safe way when it can't
/// be read.
async function asksFirst(kind) {
  try {
    const answer = await invoke("operation_confirmations");
    return kind === "delete" ? answer.delete !== false : answer.moveCopy !== false;
  } catch {
    return true;
  }
}

/// The names in `destination` that are taken (they'd get a number): the sheet says so only when there are any.
async function destinationConflicts(destination, files) {
  try {
    const answer = await invoke("destination_conflicts", {
      destination,
      paths: files.map((file) => file.path),
    });
    return { count: Number(answer.count) || 0, example: answer.example || null };
  } catch {
    return { count: 0, example: null };
  }
}

/// One picker or sheet at a time: the picker and the confirmations are awaited.
let choosing = false;

/// Move To… / Copy To…: the folder (the system's picker), then, for several files, a sheet saying what will happen.
async function moveOrCopy(kind, chosen = null) {
  const files = chosen ?? selectedHits();
  if (!isWindows || !files.length || state.busy || !$modal.hidden || choosing) return;
  choosing = true;
  try {
    let destination = null;
    try {
      destination = await invoke("pick_destination_folder", {
        title: kind === "move" ? "Move to Folder" : "Copy to Folder",
      });
    } catch (error) {
      failed(error);
      return;
    }
    if (!destination) return;
    // One file (the folder was the choice), or Settings turned the question off: the work starts now.
    if (files.length === 1 || !(await asksFirst(kind))) {
      operate(kind, destination, files);
      return;
    }
    const conflicts = await destinationConflicts(destination, files);
    const box = element("div", "modal-box");
    box.append(element("h2", "", `${kind === "move" ? "Move" : "Copy"} ${countOf(files.length, "file")}?`));
    box.append(element("div", "modal-path", destination));
    const taken = conflicts.count
      ? ` · ${countOf(conflicts.count, "name")} ${conflicts.count === 1 ? "is" : "are"} already there: `
        + `${conflicts.count === 1 ? "it gets" : "they get"} a number`
        + (conflicts.example ? ` (${conflicts.example})` : "") + "."
      : " · nothing is overwritten.";
    box.append(element("p", "", bytes(selectedSize(files)) + taken));
    const actions = element("div", "modal-actions");
    const cancel = element("button", "", "Cancel");
    cancel.onclick = closeModal;
    const go = element("button", "primary", kind === "move" ? "Move" : "Copy");
    go.onclick = () => operate(kind, destination, files);
    actions.append(cancel, go);
    box.append(actions);
    showModal(box);
  } finally {
    choosing = false;
  }
}

/// Delete: to the Recycle Bin, with this sheet in between unless Settings turned the question off.
async function confirmDelete(chosen = null) {
  const files = chosen ?? deletableHits();
  if (!isWindows || !files.length || state.busy || !$modal.hidden || choosing) return;
  choosing = true;
  try {
    if (!(await asksFirst("delete"))) {
      operate("delete", null, files);
      return;
    }
    const box = element("div", "modal-box");
    box.append(element("h2", "", `Move ${files.length === 1 ? "this file" : `${files.length} files`} to the Recycle Bin?`));
    box.append(element("p", "", `${bytes(selectedSize(files))}. You can put ${files.length === 1 ? "it" : "them"} back `
      + `from the Recycle Bin. A file too large for it may be deleted for good instead; Windows asks before that.`));
    // A group taken whole goes as a whole, folded copies included: say so, so a series is not deleted unaware.
    const byGroup = new Map();
    for (const hit of files) {
      const group = groupOf(hit.path);
      if (group) byGroup.set(group[0], (byGroup.get(group[0]) ?? 0) + 1);
    }
    const whole = [...byGroup.values()].filter((count) => count > 1).length;
    if (whole) {
      box.append(element("p", "", `${whole === 1 ? "One of them is a group" : `${whole} of them are groups`} of `
        + `look-alikes taken whole: every copy in ${whole === 1 ? "it" : "them"} goes as well.`));
    }
    const actions = element("div", "modal-actions");
    const cancel = element("button", "", "Cancel");
    cancel.onclick = closeModal;
    const go = element("button", "danger", "Move to Recycle Bin");
    go.setAttribute("data-default", "");   // Enter confirms: the Recycle Bin is reversible
    go.onclick = () => operate("delete", null, files);
    actions.append(cancel, go);
    box.append(actions);
    showModal(box);
  } finally {
    choosing = false;
  }
}

/// The second, explicit action after the Recycle Bin refused paths that are too long. It shows the scope by folder,
/// not thousands of names; the report behind it keeps the full list. The first button is Keep, so Enter is the safe way
/// out and Escape closes the sheet.
function confirmPermanent(files) {
  if (!isWindows || !files.length || state.busy || !$modal.hidden) return;
  const box = element("div", "modal-box");
  box.append(element("h2", "", `Delete ${countOf(files.length, "file")} permanently?`));
  const lengths = files.map((item) => item.from.length);
  const shortest = lengths.reduce((least, length) => Math.min(least, length), Infinity);
  const longest = lengths.reduce((most, length) => Math.max(most, length), 0);
  box.append(element("p", "", `${bytes(selectedSize(files))}. ${files.length === 1 ? "Its path is" : "Their paths are"} `
    + `${shortest === longest ? `${longest} characters` : `${shortest}–${longest} characters`}; the Recycle Bin limit is 260.`));
  const groups = new Map();
  for (const item of files) {
    const folder = folderOf({ path: item.from });
    groups.set(folder, (groups.get(folder) || 0) + 1);
  }
  const sorted = [...groups].sort((left, right) => right[1] - left[1]);
  for (const [folder, count] of sorted.slice(0, 5)) {
    box.append(element("div", "modal-path", `${folder} — ${countOf(count, "file")}`));
  }
  if (sorted.length > 5) box.append(element("p", "", `and ${sorted.length - 5} more folders.`));
  box.append(element("p", "", "Permanent deletion cannot be undone. The full list stays in the report below."));
  const actions = element("div", "modal-actions");
  const keep = element("button", "", "Keep Files");
  keep.setAttribute("data-default", "");   // the safe way out stays Enter's: this deletion cannot be undone
  keep.onclick = closeModal;
  const go = element("button", "danger", `Delete ${countOf(files.length, "file")} Permanently`);
  go.onclick = () => operate("delete_permanent", null,
    files.map((item) => ({ path: item.from, size: item.size ?? null, modified: item.mtime ?? null })));
  actions.append(keep, go);
  box.append(actions);
  showModal(box);
}

function countOf(count, one) {
  return `${count.toLocaleString()} ${count === 1 ? one : `${one}s`}`;
}

async function operate(kind, destination, files) {
  if (state.busy || !files.length) return;
  closeHover(true);   // the player holds the file open: a move, copy or delete of it must not meet that handle
  hideReport();   // this operation's report replaces the last one's
  const id = ++operationNumber;
  state.busy = { id, kind, done: 0, total: files.length, path: null, destination, bytes: null, size: null };
  // A single quick file shouldn't flash a sheet; a copy that takes a while gets its bar and Cancel.
  operationSheet = setTimeout(() => {
    operationSheet = null;
    if (state.busy?.id !== id) return;
    showModal(operationBox());
    renderOperation();
  }, 300);
  try {
    const report = await invoke("file_operation", {
      request: { kind, id, destination, items: chosenItems(files) },
    });
    finishOperation(report);
  } catch (error) {
    clearTimeout(operationSheet);
    operationSheet = null;
    state.busy = null;
    operationView = null;
    hideModal();
    failed(error);
  }
}

function operationBox() {
  const { kind, total, destination } = state.busy;
  const box = element("div", "modal-box");
  box.append(element("h2", "", `${verbOf(kind)} ${countOf(total, "file")}…`));
  if (destination) box.append(element("div", "modal-path", destination));
  const bar = element("div", "modal-progress");
  bar.setAttribute("role", "progressbar");
  bar.setAttribute("aria-label", "Progress");
  bar.setAttribute("aria-valuemin", "0");
  bar.setAttribute("aria-valuemax", "100");
  bar.setAttribute("aria-valuenow", "0");
  const fill = element("span");
  bar.append(fill);
  const line = element("div", "modal-line", `0 of ${total.toLocaleString()}`);
  const cancel = element("button", "", "Cancel");
  cancel.onclick = cancelOperation;
  const actions = element("div", "modal-actions");
  actions.append(cancel);
  box.append(bar, line, actions);
  operationView = { bar, fill, line, cancel };
  return box;
}

function renderOperation() {
  if (!state.busy || !operationView) return;
  const { done, total, path, bytes, size } = state.busy;
  const shown = Math.min(done, total);
  // A copy reports the file it's in by the byte, so the bar moves through a big one too.
  const partial = bytes != null && size ? Math.min(bytes / size, 1) : 0;
  const fraction = total ? Math.min((shown + partial) / total, 1) : 0;
  const percent = Math.round(fraction * 100);
  const text = `${shown.toLocaleString()} of ${total.toLocaleString()}`
    + (path ? ` — ${nameOf(path)}` : "") + (partial > 0 && partial < 1 ? ` (${Math.round(partial * 100)}%)` : "");
  operationView.fill.style.width = `${percent}%`;
  operationView.line.textContent = text;
  operationView.bar.setAttribute("aria-valuenow", String(percent));
  operationView.bar.setAttribute("aria-valuetext", text);
}

function cancelOperation() {
  if (!state.busy || !operationView || operationView.cancel.disabled) return;
  invoke("cancel_file_operation", { id: state.busy.id }).catch(() => {});
  operationView.cancel.disabled = true;
  operationView.cancel.textContent = "Cancelling…";
}

function verbOf(kind) {
  return kind === "move" ? "Moving" : kind === "copy" ? "Copying"
    : kind === "delete_permanent" ? "Deleting permanently" : "Moving to the Recycle Bin";
}

function finishOperation(report) {
  clearTimeout(operationSheet);
  operationSheet = null;
  const files = report.items.filter((item) => item.ok);
  state.busy = null;
  operationView = null;
  if (report.kind === "copy") {
    clearSelection();
    renderBatch();
  } else {
    // The rows of the files that left are gone; the ones that failed or were skipped stay, and stay chosen, so they can
    // be tried again.
    forget(files.map((item) => item.from), report.items.filter((item) => !item.ok).map((item) => item.from));
  }
  hideModal();
  renderReport(report);
  setNote(operationNote(report));
}

/// Moved 10 files · 2 renamed · 1 failed (or Stopped: moved 4 of 12).
function operationNote(report) {
  const verb = report.kind === "move" ? "Moved" : report.kind === "copy" ? "Copied"
    : report.kind === "delete_permanent" ? "Permanently deleted" : "Moved";
  let text = report.cancelled ? `Stopped: ${verb.toLowerCase()} ${report.done} of ${report.total}`
    : `${verb} ${countOf(report.done, "file")}`;
  if (report.kind === "delete") text += " to the Recycle Bin (or for good, if one was too large for it)";
  if (report.renamed) text += ` · ${report.renamed} renamed`;
  if (report.failed) text += ` · ${report.failed} failed`;
  if (report.skipped) text += ` · ${report.skipped} skipped`;
  if (report.index === false) text += " · index update failed; resyncing";
  return text;
}

/// How many lines of a list show before "Show all": a batch of thousands opens on its summary, not on a screen of
/// names, and the full list is one click away.
const REPORT_SHOWN = 8;

/// What happened, under the results rather than in a sheet: renamed names and files that didn't go stay here until the
/// next operation, without a click to put them away. A clean operation has only the status bar's line.
function renderReport(report) {
  const renamed = report.items.filter((item) => item.ok && item.renamed);
  const problems = report.items.filter((item) => !item.ok);
  const failedIndex = report.index === false;
  if (!renamed.length && !problems.length && !failedIndex) {
    hideReport();
    return;
  }
  $report.replaceChildren();
  $report.append(element("div", "report-head", operationNote(report)));
  if (failedIndex) {
    $report.append(element("div", "report-why",
      "The index couldn't follow the files that changed; DigUp Plus is rescanning your folders."));
  }
  if (renamed.length) {
    $report.append(element("div", "report-label", "Renamed"),
      element("div", "report-why", "The names were taken, so DigUp Plus added a number."));
    $report.append(reportList(renamed, (item) =>
      element("li", "name", `${nameOf(item.from)} → ${nameOf(item.to)}`)));
  }
  if (problems.length) {
    $report.append(element("div", "report-label", "Not done"));
    $report.append(reportList(problems, (item) => {
      const line = element("li");
      line.append(element("div", "name", nameOf(item.from)), element("div", "why", item.error || "it wasn't done"));
      return line;
    }));
  }
  const permanent = problems.filter((item) => item.reason === "path_too_long");
  if (permanent.length) {
    const retry = element("button", "report-more",
      `Delete ${countOf(permanent.length, "file")} Permanently…`);
    retry.onclick = () => confirmPermanent(permanent);
    $report.append(retry);
  }
  $report.hidden = false;
}

/// A report's list: the first few lines, and "Show all" for a batch too big to read at a glance. The full list is made
/// once, on the click, so a move of thousands doesn't put thousands of rows on the page for nothing.
function reportList(items, line) {
  const list = element("ul", "report-list");
  const fill = (count) => {
    for (const item of items.slice(list.childElementCount, count)) list.append(line(item));
  };
  fill(REPORT_SHOWN);
  if (items.length <= REPORT_SHOWN) return list;
  const wrap = element("div");
  const more = element("button", "report-more", `Show all ${items.length.toLocaleString()}`);
  let shown = REPORT_SHOWN;
  const CHUNK = 500;
  more.onclick = () => {
    // A batch of thousands is appended a few hundred at a time, so the click doesn't build the whole list in one task.
    shown = Math.min(items.length, shown + CHUNK);
    fill(shown);
    $report.classList.add("expanded");
    if (shown === items.length) more.remove();
    else more.textContent = `Show ${Math.min(CHUNK, items.length - shown).toLocaleString()} more`;
  };
  wrap.append(list, more);
  return wrap;
}

/// Puts the last operation's details away: a new search or operation starts clean.
function hideReport() {
  $report.hidden = true;
  $report.classList.remove("expanded");
  $report.replaceChildren();
}

/// A conversion changes only a file's name: the row, its group, the ticks and the cursor move to the new name in place.
/// No search rerun: the ranking is the same, and the loaded pages, the scroll and the person's place must stay.
function replaceResultPath(oldPath, newPath, info = {}) {
  if (!oldPath || !newPath || oldPath === newPath) return;
  const hit = [...state.ranked, ...state.weaker, ...state.hidden].find((item) => item.path === oldPath);
  if (hit) {
    hit.path = newPath;
    if (info.width && info.height) hit.info = { ...hit.info, width: info.width, height: info.height };
    if (info.size) hit.size = info.size;
  }
  if (state.groups) {
    state.groups = state.groups.map((group) => group.map((path) => path === oldPath ? newPath : path));
    state.groupsByPath = new Map();
    for (const group of state.groups) for (const path of group) state.groupsByPath.set(path, group);
    if (state.groupHits?.has(oldPath)) {
      const extra = state.groupHits.get(oldPath);
      state.groupHits.delete(oldPath);
      extra.path = newPath;
      if (info.size) extra.size = info.size;
      if (info.width && info.height) extra.info = { ...extra.info, width: info.width, height: info.height };
      state.groupHits.set(newPath, extra);
    }
    if (state.groupOpen.has(oldPath)) {
      state.groupOpen.set(newPath, state.groupOpen.get(oldPath));
      state.groupOpen.delete(oldPath);
    }
  }
  if (state.selected.delete(oldPath)) state.selected.add(newPath);
  if (state.selection === oldPath) state.selection = newPath;
  if (state.anchor === oldPath) state.anchor = newPath;
  const scroll = $content.scrollTop;
  render();
  $content.scrollTop = scroll;
}

/// Takes the files that moved or were deleted out of the results: their rows, the chips' numbers, the selection. The
/// place on screen stays where it was.
function forget(paths, stay = []) {
  if (!paths.length) return;
  const gone = new Set(paths);
  const before = rows();
  const at = before.findIndex((hit) => hit.path === state.selection);
  const scroll = $content.scrollTop;
  const goneStrong = state.ranked.filter((hit) => gone.has(hit.path)).length;
  const goneHidden = state.hidden.filter((hit) => gone.has(hit.path)).length;
  // Only rows this list actually has are in its ranking: a path that was already missing from the index (or outside
  // the filter) must not make the totals and the next offset count a file that was never there.
  const goneHits = new Map();
  for (const hit of [...state.ranked, ...state.weaker, ...state.hidden]) {
    if (gone.has(hit.path)) goneHits.set(hit.path, hit);
  }
  const removed = goneHits.size;
  // The engine's ranking shrinks by the rows the operation removed; the next page starts that much earlier. The
  // hidden fold's own count shrinks too.
  state.total = Math.max(0, state.total - removed);
  state.exprTotal = Math.max(0, (Number(state.exprTotal) || 0) - removed);
  state.strongTotal = Math.max(0, state.strongTotal - goneStrong);
  state.hiddenTotal = Math.max(0, state.hiddenTotal - goneHidden);
  state.nextOffset = Math.max(0, state.nextOffset - removed);
  // The chips count the whole query: take the files that left out of their kind's number. Files still below the
  // loaded pages stay counted until a later page or a new search brings them.
  for (const hit of goneHits.values()) {
    const key = hit.kind === "code" ? "code" : FILTER_OF_KIND[hit.kind];
    if (key) state.counts[key] = Math.max(0, (state.counts[key] || 0) - 1);
  }
  const keep = (hit) => !gone.has(hit.path);
  state.ranked = state.ranked.filter(keep);
  state.weaker = state.weaker.filter(keep);
  state.hidden = state.hidden.filter(keep);
  // A group loses what the operation took; one left with a single picture isn't a group any more. The whole group's
  // rows outside the query result stay: only the files the operation actually removed leave it.
  if (state.groups) {
    state.groups = state.groups.map((group) => group.filter((path) => !gone.has(path)))
      .filter((group) => group.length > 1);
    state.groupsByPath = new Map();
    for (const group of state.groups) for (const path of group) state.groupsByPath.set(path, group);
    for (const path of gone) state.groupHits?.delete(path);
    for (const path of gone) state.groupOpen.delete(path);
  }
  const after = rows();
  state.selected = new Set(stay.filter((path) => after.some((hit) => hit.path === path)));
  state.anchor = stay[stay.length - 1] ?? null;
  state.selection = state.selection && !gone.has(state.selection) ? state.selection
    : after[Math.min(Math.max(at, 0), after.length - 1)]?.path ?? null;
  renderBar();
  renderContent();
  $content.scrollTop = scroll;
  renderSide();
  renderStatus();
  renderBatch();
  renderPagination();
  if (!$big.hidden) renderBig();
  // The operation's own reload bumped the engine's generation. The totals and the offset above are already corrected
  // by exactly this operation's rows, and the next page's `seen` keeps it from repeating any: so the next page
  // accepts the new generation instead of restarting the whole query and throwing the person back to the first page.
  state.matchesGeneration = null;
}

/// For a moment after an operation, the status bar's right side says what happened.
function setNote(text) {
  announce(text);
  state.note = text;
  clearTimeout(noteTimer);
  noteTimer = setTimeout(() => {
    state.note = null;
    renderStatus();
  }, 10000);
  renderStatus();
}

/// Says a line once, for a screen reader: the status bar's note, an error. Empty first, so the same line twice is a
/// change again.
function announce(text) {
  $announce.textContent = "";
  requestAnimationFrame(() => { $announce.textContent = text; });
}

// MARK: Sheets

function showModal(box) {
  state.sheet = true;
  // Where the keyboard goes back to: a button in the report or the bar the sheet was opened from. The field is its home
  // anyway, and the option it points at keeps its place.
  if ($modal.hidden) {
    const at = document.activeElement;
    sheetReturn = at instanceof HTMLElement && at !== document.body && at !== $query ? at : null;
  }
  const title = box.querySelector("h2");
  if (title) title.id = "modal-title";
  $modal.replaceChildren(box);
  $modal.hidden = false;
  // The keyboard lands on the sheet's intended button (marked `data-default`, or the primary one), not on the first
  // in the row: Enter then confirms the action the sheet is about, Escape always puts it away.
  (box.querySelector("button.primary") ?? box.querySelector("[data-default]") ?? box.querySelector("button"))
    ?.focus({ preventScroll: true });
}

function hideModal() {
  const back = sheetReturn;
  sheetReturn = null;
  $modal.hidden = true;
  $modal.replaceChildren();
  state.sheet = false;
  // Once the caller has put the report back: its button may have been replaced under the sheet. A gone control
  // means the operation rebuilt the list — the keyboard stays with the results (Del works again), at the selected
  // row, its group's representative when that row is now folded, or the first visible result. It never goes back to
  // the search field on its own: only a click or Tab may put the keyboard there.
  requestAnimationFrame(() => {
    const visible = (el) => el instanceof HTMLElement && el.isConnected && el.getClientRects().length > 0;
    if (visible(back)) { back.focus({ preventScroll: true }); return; }
    let row = state.selection && $content.querySelector(`[data-path="${CSS.escape(state.selection)}"]`);
    if (!visible(row)) {
      const group = state.selection ? groupOf(state.selection) : null;
      row = group ? $content.querySelector(`[data-path="${CSS.escape(group[0])}"]`) : null;
    }
    if (visible(row)) row.focus({ preventScroll: true });
    else $content.querySelector("[data-path]")?.focus({ preventScroll: true });
  });
}

function closeModal() {
  if (state.busy) return;   // an operation under way closes its own sheet, with what happened
  hideModal();
}

/// The grid's columns right now (↑ ↓ move by a row); a list has one.
function columns() {
  const grid = $content.querySelector(".grid");
  return grid ? getComputedStyle(grid).gridTemplateColumns.split(" ").length : 1;
}

function open(hit) {
  openResult(hit).catch(failed);
}

function reveal(hit) {
  invoke("reveal", { path: hit.path }).catch(failed);
}

function failed(error) {
  announce(String(error));
  state.error = String(error);
  renderStatus();
}

// MARK: What shows instead of results

/// Nothing typed yet: the app's mark, a pointer to the field above, examples to click (each with the kind it finds),
/// what's indexed, and the shortcut. A click anywhere else puts the cursor in the field.
function home() {
  const box = element("div", "center home");
  const examples = element("div", "examples");
  const shown = [...EXAMPLES, ...(state.info.hasCode ? [["code: where the settings are saved", "code"]] : [])];
  for (const [text, kind] of shown) {
    const example = element("button", "example");
    example.innerHTML = ICONS[FILTERS.find((filter) => filter.key === kind)?.icon ?? kind];
    example.append(text);
    example.title = `Search for “${text}”`;
    example.onmousedown = (event) => event.preventDefault();
    example.onclick = () => setQuery(text);
    examples.append(example);
  }
  box.append(brandMark(), element("h1", "", "Describe it. Dig it up."),
             element("p", "", "Type what you remember in the search field above: what's in it, what it looks or sounds "
                     + "like, or words from it."),
             element("div", "try", "TRY"), examples, about());
  box.onmousedown = (event) => { if (!event.target.closest("button")) event.preventDefault(); };
  box.onclick = (event) => { if (!event.target.closest("button")) $query.focus(); };
  return box;
}

/// What's in the index ("104 pictures, 25 PDFs… in Pictures and Documents") and the shortcut.
function about() {
  const box = element("div", "about");
  // Pictures are one count for the home: the index still has image/screenshot kinds, but the user sees Images and OCR
  // as the two results, not kinds.
  const indexed = state.indexed && { ...state.indexed,
    pictures: (state.indexed.image || 0) + (state.indexed.screenshot || 0) };
  const kinds = indexed && KIND_ORDER.filter((kind) => indexed[kind] > 0);
  if (kinds?.length) {
    const line = element("div", "line");
    const counts = element("div", "kind-counts");
    for (const kind of kinds) {
      const item = element("span");
      item.innerHTML = ICONS[kind === "pictures" ? "image" : kind];
      item.append(indexed[kind].toLocaleString());
      counts.append(item);
    }
    counts.title = kinds.map((kind) => counted(kind, indexed[kind])).join(", ");
    line.append(counts, element("span", "", `in ${folderNames()}`));
    box.append(line);
  } else if (state.app.searchable > 0) {
    box.append(element("div", "line", `${state.app.searchable.toLocaleString()} files to search in ${folderNames()}`));
  }
  if (state.info.hotkey) {
    const line = element("div", "line");
    const caps = element("span", "keycaps");
    for (const key of keysOf(state.info.hotkey)) caps.append(element("span", "keycap", key));
    line.append(caps, element("span", "", "opens DigUp Plus from any app"));
    box.append(line);
  }
  return box;
}

/// "1 screenshot", "25 PDFs", "6 audio files"
function counted(kind, count) {
  const [one, many] = COUNTED[kind] || ["file", "files"];
  return `${count.toLocaleString()} ${count === 1 ? one : many}`;
}

/// "Pictures, Documents and Videos", or "5 folders".
function folderNames() {
  const names = state.info.folders.map((folder) => folder.split(/[\\/]/).filter(Boolean).pop() || folder);
  return names.length <= 3 ? new Intl.ListFormat("en", { type: "conjunction" }).format(names) : `${names.length} folders`;
}

/// "Ctrl+Shift+Space" as keys; a Mac's "⇧⌘Space" too.
function keysOf(hotkey) {
  if (hotkey.includes("+")) return hotkey.split("+").filter(Boolean);
  const signs = [...hotkey.replace(/[^⌃⌥⇧⌘]/g, "")];
  return [...signs, hotkey.replace(/[⌃⌥⇧⌘]/g, "")].filter(Boolean);
}

function brandMark() {
  const mark = element("div", "mark");
  const icon = element("img");
  icon.src = "icon.png";
  icon.alt = "";
  mark.append(icon);
  return mark;
}

function chooseFolders() {
  const button = element("button", "button primary", "Choose Folders…");
  button.onclick = () => invoke("choose_folders").catch(failed);
  return centered(brandMark(), element("h2", "", "Choose folders to search"),
                  element("p", "", "DigUp Plus only looks where you tell it to."), button);
}

function nothingFound() {
  const icon = element("div", "quiet-icon");
  icon.innerHTML = isCode() ? ICONS.code : SEARCH_ICON;
  // The window opens on Images: when that filter has nothing but other views do, say where the results went.
  const elsewhere = FILTERS.filter((f) => f.key !== state.filter && (state.counts[f.key] || 0) > 0);
  const terms = state.tagTerms;
  const singleInclude = terms.length === 1 && terms[0].op === "and";
  const heading = singleInclude ? `No files with the tag "${terms[0].name}"`
    : terms.length ? "No files match this filter"
    : `No good matches for “${state.query.trim()}”`;
  const parts = [icon, element("h3", "", heading),
                 element("p", "", isCode() ? "Try saying what the code does, or a name that's in it."
                   : "Try describing what's in it: what you'd see or hear, or words you remember.")];
  if (terms.length && !singleInclude) {
    const clear = element("button", "button", "Clear tags");
    clear.onclick = () => clearTag();
    parts.push(clear);
  }
  if (!isCode() && elsewhere.length) {
    const line = element("p", "", "Nothing in this filter — the other views have:");
    for (const filter of elsewhere) {
      const button = element("button", "chip", `${filter.title} · ${(state.counts[filter.key] || 0).toLocaleString()}`);
      button.onclick = () => setFilter(filter.key);
      line.append(button);
    }
    parts.push(line);
  }
  return centered(...parts);
}

/// "code:" with nothing after it (what to type), or without code folders (what code search is).
function codeHintOrOff() {
  const icon = element("div", "brand-icon");
  icon.innerHTML = ICONS.code;
  if (state.codePhase === "off") {
    const actions = element("div", "actions");
    const choose = element("button", "primary", "Choose Code Folders…");
    choose.onclick = () => invoke("choose_code_folders").catch(failed);
    actions.append(choose);
    return centered(icon, element("h3", "", "Code search is off"),
                    element("p", "", "DigUp Plus can find code by what it does, in folders you choose for it. Code gets an "
                            + "index of its own and never shows up in other searches."), actions);
  }
  return centered(icon, element("h3", "", "Search your code"),
                  element("p", "", "Say what the code does, or type a name that's in it."));
}

function centered(...children) {
  const box = element("div", "center");
  box.append(...children);
  return box;
}

// MARK: The preview pane

let playing = null;   // the audio of the selected result, while it plays

function previewAvailable() {
  return state.hasResults && !state.codePhase && Boolean(state.query.trim() || hasTagFilter()) && Boolean(selectedHit());
}

function syncTagBrowserCloseLabels() {
  const label = previewAvailable() ? "Back to preview" : "Hide tags";
  for (const button of $side.querySelectorAll(".tag-close")) button.textContent = label;
}

function pinAutoSide() {
  if (state.sideMode !== "auto") return;
  state.sideMode = "tags";
  updatePreviewButton();
  syncTagBrowserCloseLabels();
}

function renderSide() {
  // The tag browser owns the right column until it is closed (Esc or Back): a selection change or a page append must
  // not replace it with the preview under the person's hands.
  if (state.sideMode === "tags") {
    $side.hidden = !state.showsPreview;
    $splitter.hidden = $side.hidden;
    syncTagBrowserCloseLabels();
    return;
  }
  const shown = state.hasResults && !state.codePhase && (state.query.trim() || hasTagFilter());
  const hit = shown ? selectedHit() : null;
  // With no preview to show (home, reset or an empty search), the side column shows the tag browser by default. As
  // soon as a preview is available it returns; interacting with the auto-shown browser pins it as explicit ("tags").
  if (state.sideMode === "auto") {
    $side.hidden = !state.showsPreview;
    $splitter.hidden = $side.hidden;
    if (!state.showsPreview || !hit) return;
    state.sideMode = "preview";
    updatePreviewButton();
  }
  stopPlaying();
  // The tag field is rebuilt with the pane; a half-typed tag and its caret stay where they were.
  const active = document.activeElement;
  const typing = active?.classList?.contains("tag-input")
    ? { value: active.value, start: active.selectionStart, end: active.selectionEnd } : null;
  $side.hidden = !state.showsPreview || !hit;
  $splitter.hidden = $side.hidden;
  $side.replaceChildren();
  if (!hit) {
    if (state.showsPreview) openTagBrowser("auto");
    return;
  }
  $side.append(previewPicture(hit), facts(hit), tagsBlock(hit));
  // The words OCR read on the picture (or the scanned page), under the facts: open in the OCR filter, behind a
  // one-line "show" everywhere else. Nothing for a file whose folder didn't ask for them.
  const words = ocrBlock(hit, state.filter === "ocr");
  if (words) $side.append(words);
  const chosen = shown && isWindows ? selectedHits() : [];
  if (chosen.length > 1) $side.append(selectionSummary(chosen));
  $side.append(why(hit), actions(hit));
  if (typing) {
    const input = $side.querySelector(".tag-input");
    if (input) {
      input.value = typing.value;
      input.focus();
      input.setSelectionRange(typing.start, typing.end);
    }
  }
  fitPreview();
}

/// The picture takes the room the facts and actions leave. Its max-height is set in pixels: a percentage of the frame's
/// own, content-sized height wouldn't limit it (the picture would be clipped by the frame).
function fitPreview() {
  const box = $side.querySelector(".preview-picture");
  if (!box || !$side.clientHeight) return;
  box.style.setProperty("--preview-height", `${box.clientHeight}px`);
}

// A taller or shorter window, or the pane hidden and shown again, gives the picture a different room.
new ResizeObserver(fitPreview).observe($side);

/// Several files chosen: under the active one's facts, how many, how much, and of what kinds. The files themselves
/// are ticked in the results, so the pane keeps showing the one being looked at.
function selectionSummary(hits) {
  const box = element("div", "selection-summary");
  const head = element("div", "selection-head");
  head.append(element("strong", "", `${hits.length} files`), element("span", "", bytes(selectedSize(hits))));
  const counts = new Map();
  for (const hit of hits) counts.set(hit.kind, (counts.get(hit.kind) || 0) + 1);
  const kinds = [...counts].sort((a, b) => KIND_ORDER.indexOf(a[0]) - KIND_ORDER.indexOf(b[0]))
    .map(([kind, count]) => countOf(count, COUNTED[kind]?.[0] || "file"));
  box.append(head, element("div", "selection-kinds", kinds.join(" · ")));
  return box;
}

/// The big picture: the photo or screenshot, the frame at the moment (it plays from there), the page, the moment in a
/// recording, the passage that matched, or the lines of code.
function previewPicture(hit) {
  const box = element("div", "preview-picture");
  if (hit.kind === "audio") {
    // Read by its tags: nothing was listened to, so there is no moment to play from — the tags are the preview.
    if (hit.info?.tags === "1") {
      box.append(audioTagsCard(hit));
      return box;
    }
    box.append(audioMoment(hit));
    box.style.height = "150px";
    box.style.flex = "none";
    return box;
  }
  if (hit.kind === "code") {
    box.append(codeLines(hit));
    addPlace(box, span(hit));
    return box;
  }
  if (hit.segment === "chunk") {
    box.append(passage(hit));
    const parts = Number(hit.info?.chunks || 0);
    if (hit.loc != null && parts > 1) addPlace(box, `Part ${Math.trunc(hit.loc)} of ${parts}`);
    return box;
  }
  const what = renderOf(hit);
  if (!what) {
    const placeholder = element("div", "placeholder");
    placeholder.innerHTML = ICONS[hit.kind] || ICONS.doc;
    placeholder.ondblclick = () => open(hit);
    box.append(placeholder);
    return box;
  }
  const frame = element("div", "frame");
  const image = element("img");
  image.alt = "";
  frame.append(image);
  // One picture, from the stored 512 px copy when the index has it: the grid's small render was one more file the
  // previews cap could delete, which left this pane blank. A failed render shows the kind's icon, never an empty box.
  loadRenderedImage(image, hit.path, what[0], what[1],
    Math.min(512, Math.round(460 * (window.devicePixelRatio || 1))),
    (file) => { image.dataset.thumb = file; },
    (shown) => shown.replaceWith(bigIcon(hit.kind === "image" ? "image" : hit.kind, true)));
  image.ondblclick = () => open(hit);
  const place = placeOf(hit);
  if (place) {
    const marks = element("div", "marks" + (hit.kind === "video" ? " dim" : ""));
    marks.append(element("span", "place on-image", place));
    const duration = Number(hit.info?.duration || 0);
    if (hit.kind === "video" && hit.loc != null && duration > 0) {
      marks.append(momentBar(hit.loc, hit.loc_end ?? hit.loc + 3, duration));
    }
    frame.append(marks);
  }
  if (hit.kind === "video") {
    // The matched frame is worth keeping before playing too: the button saves the moment, and ▶ plays from it.
    const wrap = element("div", "video-preview");
    const actions = element("div", "media-actions");
    const save = element("button", "", "Save frame");
    save.title = `Save the frame at ${clock(hit.loc ?? 0)}`;
    save.onclick = () => saveFrame(hit.path, "video", hit.loc ?? 0);
    const frames = element("button", "", "Frames…");
    frames.title = "Stills from this video, as JPEGs in a folder beside it";
    frames.onclick = () => framesDialog(hit, "sequence");
    const sheet = element("button", "", "Sheet…");
    sheet.title = "One contact sheet of this video's stills";
    sheet.onclick = () => framesDialog(hit, "sheet");
    actions.append(save, frames, sheet);
    const play = element("button", "play");
    play.innerHTML = ICONS.play;
    play.title = `Play from ${clock(hit.loc ?? 0)}`;
    play.onclick = () => {
      const video = element("video");
      video.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
      video.controls = true;
      video.autoplay = true;
      // The frame on screen, not only the moment that matched: the person can stop anywhere and take this one.
      const playing = element("div", "media-actions");
      const take = element("button", "", "Save frame");
      take.onclick = () => saveFrame(hit.path, "video", video.currentTime);
      playing.append(take);
      const player = element("div", "video-preview");
      player.append(video, playing);
      box.replaceChildren(player);
    };
    frame.append(play);
    wrap.append(frame, actions);
    box.append(wrap);
    return box;
  }
  if (hit.kind === "image" || hit.kind === "screenshot") {
    // The picture's tools (turn, flip, resize, crop) live in the big preview, where the result is seen before it is
    // written: Space on the result. The side pane stays a preview.
    box.append(frame);
    return box;
  }
  box.append(frame);
  return box;
}

/// Puts text on the clipboard: the shell's own command (the web view's copy needs a user gesture the preview's button
/// may not carry), with the web view's own copy as the fallback where the shell has no command.
function copyPlainText(text) {
  invoke("copy_text", { text }).catch(() => {
    const area = document.createElement("textarea");
    area.value = text;
    area.style.position = "fixed";
    area.style.top = "-1000px";
    document.body.append(area);
    area.select();
    try {
      document.execCommand("copy");
    } finally {
      area.remove();
    }
  });
}

/// A video's frame at `at` saved at its own size: the helper renders it without the preview's 2048 px cap, the shell
/// asks where it goes and copies it. The folder chosen last is remembered (the web view's storage, beside the app's
/// data), and the next Save Frame starts there.
async function saveFrame(path, kind, at) {
  try {
    const reply = await invoke("save_frame", {
      path, kind, loc: at, defaultDir: localStorage.getItem("frameFolder") || null,
    });
    if (!reply?.saved) return;
    const folder = reply.saved.replace(/[\\/][^\\/]*$/, "");
    if (folder) localStorage.setItem("frameFolder", folder);
    setNote(`Saved ${reply.saved.split(/[\\/]/).pop()}`);
  } catch (error) {
    failed(`The frame couldn't be saved: ${error}`);
  }
}

/// The frame as a picture on the clipboard, so it pastes into a chat. The helper sends the JPEG's bytes inline (the
/// asset URL can't be fetched — another origin — and a canvas drawn from it can't be exported), the web view decodes
/// them into a clean bitmap and puts a PNG on the clipboard; the click that asked is the gesture it wants.
async function copyFrame(path, kind, at) {
  try {
    const reply = await ask({ op: "render", path, kind, loc: at, full: true, data: true });
    if (!reply.data) throw new Error("the helper sent no frame");
    const bytes = Uint8Array.from(atob(reply.data), (c) => c.charCodeAt(0));
    const bitmap = await createImageBitmap(new Blob([bytes], { type: "image/jpeg" }));
    const canvas = document.createElement("canvas");
    canvas.width = bitmap.width;
    canvas.height = bitmap.height;
    canvas.getContext("2d").drawImage(bitmap, 0, 0);
    const png = await new Promise((resolve) => canvas.toBlob(resolve, "image/png"));
    await navigator.clipboard.write([new ClipboardItem({ "image/png": png })]);
    setNote("Frame copied");
  } catch (error) {
    failed(`The frame couldn't be copied: ${error}`);
  }
}

/// Frames… and Contact sheet…: the helper reads the stills (ffmpeg does, so a format the web view can't play is fine)
/// and the shell puts them beside the video under a name it reserved - nothing is overwritten. The sheet asks only what
/// a person would change: how many, from where, how often, how big.
function framesDialog(hit, mode) {
  if (!hit || hit.kind !== "video" || !$modal.hidden) return;
  const sheet = mode === "sheet";
  const duration = Number(hit.info?.duration || 0);
  const box = element("div", "modal-box frames-sheet");
  box.append(element("h2", "", sheet ? "Contact sheet" : "Extract frames"));
  box.append(element("div", "sheet-about",
    `${nameOf(hit.path)}${duration > 0 ? ` · ${clock(duration)}` : ""}`));

  const fields = element("div", "fields");
  const countField = element("label", "field");
  countField.append(element("span", "", sheet ? "Frames (up to 24)" : "How many (up to 120)"));
  const count = element("input");
  count.type = "number";
  count.min = "1";
  count.max = sheet ? "24" : "120";
  count.value = "12";
  countField.append(count);
  fields.append(countField);

  let from = null, stepSelect = null, sizeSelect = null;
  if (!sheet) {
    const fromField = element("label", "field");
    fromField.append(element("span", "", "From (seconds)"));
    from = element("input");
    from.type = "number";
    from.min = "0";
    from.step = "1";
    from.value = String(Math.floor(hit.loc ?? 0));
    fromField.append(from);
    fields.append(fromField);

    const stepField = element("label", "field");
    stepField.append(element("span", "", "Every"));
    stepSelect = element("select");
    for (const [value, label] of [["second", "1 second"], ["evenly", "Evenly across the clip"]]) {
      const option = element("option", "", label);
      option.value = value;
      stepSelect.append(option);
    }
    stepField.append(stepSelect);
    fields.append(stepField);

    const sizeField = element("label", "field");
    sizeField.append(element("span", "", "Size"));
    sizeSelect = element("select");
    for (const [value, label] of [["0", "Original size"], ["1280", "1280 px (long side)"]]) {
      const option = element("option", "", label);
      option.value = value;
      sizeSelect.append(option);
    }
    sizeField.append(sizeSelect);
    fields.append(sizeField);
  }

  const note = element("div", "sheet-note");
  const updateNote = () => {
    if (sheet) note.textContent = "One JPEG, four tiles across, beside the video. Nothing is overwritten.";
    else if (stepSelect.value === "evenly" && duration > 600) {
      note.textContent = "Evenly reads the whole clip: minutes on a video this long.";
    } else {
      note.textContent = "JPEGs in a folder beside the video. Nothing is overwritten.";
    }
  };
  updateNote();
  stepSelect?.addEventListener("change", updateNote);
  const error = element("div", "sheet-error");
  error.hidden = true;

  // Escape must not hide the sheet while the extraction runs: the work goes on, and a closed sheet would read as a
  // cancel. The note reports the result when it lands.
  let running = false;
  box.addEventListener("keydown", (event) => {
    if (running && event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
    }
  }, true);

  const actions = element("div", "modal-actions");
  const cancel = element("button", "", "Cancel");
  cancel.onclick = closeModal;
  const go = element("button", "primary", sheet ? "Make sheet" : "Extract");
  go.onclick = async () => {
    const asked = Math.round(Number(count.value));
    if (!Number.isFinite(asked) || asked < 1) { count.focus(); return; }
    const controls = [count, from, stepSelect, sizeSelect, go, cancel].filter(Boolean);
    for (const control of controls) control.disabled = true;
    running = true;
    error.hidden = true;
    go.textContent = sheet ? "Making…" : "Extracting…";
    try {
      const reply = await invoke("extract_frames", {
        path: hit.path, mode, start: from ? Math.max(0, Number(from.value)) : 0, count: asked,
        step: stepSelect ? stepSelect.value : "second", pixels: sizeSelect ? Number(sizeSelect.value) : 0,
      });
      closeModal();
      if (reply?.folder) setNote(`Saved ${countOf(reply.files?.length ?? 0, "frame")} in ${reply.folder}`);
      else if (reply?.file) setNote(`Saved ${reply.file.split(/[\\/]/).pop()}`);
    } catch (failure) {
      running = false;
      for (const control of controls) control.disabled = false;
      go.textContent = sheet ? "Make sheet" : "Extract";
      error.textContent = String(failure);
      error.hidden = false;
    }
  };
  actions.append(cancel, go);
  box.append(fields, note, error, actions);
  showModal(box);
}

/// Rotate or flip the picture itself (the menu's entries), then show it again as it now is. The index follows on its
/// own: the watcher sees the new size and time.
async function rotatePicture(hit, degrees, flip = null) {
  try {
    const reply = await invoke("rotate_image", { path: hit.path, degrees, flip });
    const what = flip ? "Flipped" : degrees === 180 ? "Turned" : "Rotated";
    // A JPEG whose blocks align is turned by moving its DCT coefficients: said out loud, since it costs no generation.
    const how = reply.lossless ? " (lossless)" : "";
    setNote(`${what} ${nameOf(hit.path)} — Ctrl+Z to undo (${reply.width}×${reply.height})${how}`);
    rememberSize(hit.path, reply.width, reply.height);
    refreshPicture(hit.path);
  } catch (error) {
    failed(`The picture couldn't be edited: ${error}`);
  }
}

/// Puts the last edited picture back.
async function undoPicture() {
  try {
    const reply = await invoke("undo_image_edit");
    if (!reply?.path) { setNote("Nothing to undo"); return; }
    setNote(`Edit undone: ${nameOf(reply.path)}`);
    rememberSize(reply.path, reply.width, reply.height);
    if (bigOverride) {
      const converted = bigOverride.path;
      closeBig();           // the sheet was on the converted name, which this undo takes away
      replaceResultPath(converted, reply.path, reply);
      return;
    }
    refreshPicture(reply.path);   // and the big preview re-reads the file it is showing
  } catch (error) {
    failed(`The edit couldn't be undone: ${error}`);
  }
}

/// The edited file's previews are stale (the page caches renders by path): forget them, ask again, and set what is on
/// screen - the side pane and any visible card of that file.
function refreshPicture(path) {  forgetRendersOf(path);
  for (const cell of $content.querySelectorAll("[data-path]")) {
    if (cell.dataset.path !== path) continue;
    const image = cell.querySelector("img[data-render]");
    if (!image) continue;
    loadCellPicture(image);
  }
  if (state.selection === path) renderSide();
  // The big preview, if it is showing this picture, shows it as it now is.
  if (!$big.hidden && (bigHit?.path === path || bigOverride?.path === path)) renderBig();
}

/// The result a group's path names, from everything loaded (the group's extras included; folded copies aren't in
/// `rows()`).
function hitForPath(path) {
  for (const list of [state.ranked, state.weaker, state.hidden]) {
    const found = list.find((hit) => hit.path === path);
    if (found) return found;
  }
  return state.groupHits?.get(path) ?? null;
}

/// The size this window just wrote: the row's `info` is the index's, and the index sees the write a little later, so
/// the editor and the side pane would otherwise measure the picture as it was.
function rememberSize(path, width, height) {
  const hit = hitForPath(path);
  if (!hit || !width || !height) return;
  hit.info = { ...hit.info, width, height };
}

let ocrToken = 0;   // the preview whose words are being fetched: a late reply for an older one is dropped

/// The recognized text of a result, under its facts in the side pane. Open in the OCR filter (that mode is about the
/// words); elsewhere one line — "Recognized text · 1 497 characters · show" — opens the same block. Fetched once, when
/// the preview opens; a file without an OCR reading gets nothing.
function ocrBlock(hit, open) {
  if (!["image", "screenshot", "pdf"].includes(hit.kind)) return null;
  const slot = element("div", "ocr-slot");
  const token = ++ocrToken;
  const page = hit.kind === "pdf" && hit.loc != null ? Math.trunc(hit.loc) : null;
  ask({ op: "text", path: hit.path, ocr: true, ...(page != null ? { loc: page } : {}) })
    .then((reply) => {
      if (token !== ocrToken || !reply?.text) return;
      const text = String(reply.text);
      const box = element("div", "ocr-text" + (open ? " open" : ""));
      const head = element("div", "ocr-head");
      head.append(element("span", "ocr-label",
        `Recognized text · ${text.length.toLocaleString()} characters`));
      const copy = element("button", "link", "Copy all");
      copy.title = "Put all of it on the clipboard";
      copy.onclick = () => {
        copyPlainText(text);
        setNote("Copied the recognized text");
      };
      head.append(copy);
      const body = element("pre", "ocr-body", text);
      box.append(head);
      if (!open) {
        // Closed: the line names what there is, and "show" opens it in place (one block, not a second copy).
        const show = element("button", "link", "show");
        show.onclick = () => {
          body.hidden = !body.hidden;
          show.textContent = body.hidden ? "show" : "hide";
          fitPreview();
        };
        head.append(show);
        body.hidden = true;
      }
      box.append(body);
      slot.replaceChildren(box);
      fitPreview();
    })
    .catch(() => {});
  return slot;
}

// MARK: The big preview (Space, as Quick Look on the Mac)


/// How many pages a PDF has, or passages a document, as the index counted them; 0 when it isn't that kind of file.
/// A document still being read offers only the passages that are in the index (`read_to`), not the whole plan:
/// the wheel must not turn to a passage nobody has read yet.
function partsOf(hit) {
  const count = (value) => {
    const number = Number(value);
    return Number.isFinite(number) && number > 0 ? Math.trunc(number) : 0;
  };
  if (hit.kind === "pdf") return count(hit.info?.pages);
  if (hit.kind !== "doc") return 0;
  const chunks = count(hit.info?.chunks);
  const read = count(hit.info?.read_to);
  return read > 0 ? Math.min(chunks || read, read) : chunks;
}

/// The page or passage a result points at, from 1.
function partOf(hit) {
  return Math.max(1, Math.trunc(hit.loc ?? 1));
}

function clampPart(part, total) {
  return total > 0 ? Math.min(total, Math.max(1, part)) : Math.max(1, part);
}

/// "Page 3 of 321", "Part 35 of 576": the one place the preview says where it is.
function partLabel(hit, part, total) {
  if (total < 1) return "";
  const what = hit.kind === "pdf" ? "Page" : "Part";
  return total > 1 ? `${what} ${part} of ${total}` : `${what} ${part}`;
}

const $big = element("div", "preview");
$big.hidden = true;
$big.onclick = (event) => { if (event.target === $big) closeBig(); };
document.body.append($big);

let bigHit = null;    // the result the sheet shows
let bigAt = 0;        // its page or passage on screen
let bigTotal = 0;     // how many it has
let bigWheel = 0;     // wheel travel kept, so a touchpad's trickle is one turn

/// Space shows the selected result over the window, big; Space, Esc or a click beside it puts it away. The arrows move
/// through the results under it, and ↩ opens the one shown.
function toggleBig() {
  if (!$big.hidden) return closeBig();
  stopPlaying();
  closeHover(true);   // the big preview is the one player while it is up
  bigOverride = null;
  $big.hidden = false;
  renderBig();
}

let bigOverride = null;      // a converted file's own result, before the index has seen the new name

/// A conversion's row is updated in place (`replaceResultPath`); there is no search to rerun and nothing to wait for.
function afterConversion() {}

function closeBig() {
  $big.hidden = true;
  PicturePreview.closeCropper();
  $big.replaceChildren();   // its video or sound stops with it
  bigHit = null;
  bigAt = 0;
  bigTotal = 0;
  bigWheel = 0;
  bigOverride = null;
  PicturePreview.reset();
}

function renderBig() {
  const hit = bigOverride ?? (state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHit() : null);
  if (!hit) return closeBig();
  // The index catching up, a watcher redraw or a click on the same result must not rebuild the sheet under the hands
  // of someone with unsaved changes or a crop box open.
  const editor = PicturePreview.state();
  if (editor && bigHit?.path === hit.path && (editor.cropping || editor.isDirty())) {
    return;
  }
  bigHit = hit;
  // The picture's sheet, with its own tools, is the shared one People uses too; a page, a passage, a video or a
  // recording is the results window's own.
  if (hit.kind === "image" || hit.kind === "screenshot") {
    const built = PicturePreview.sheet(hit, previewHost);
    $big.replaceChildren(built.sheet);
    $big.onclick = (event) => {
      if (event.target !== $big) return;
      if (built.editor) built.editor.headActions[0].click(); else closeBig();
    };
    return;
  }
  // A page or passage is what the wheel turns through; other kinds have nothing to turn.
  bigTotal = hit.kind === "pdf" || hit.segment === "chunk" ? partsOf(hit) : 0;
  bigAt = clampPart(partOf(hit), bigTotal);
  bigWheel = 0;
  const sheet = element("div", "sheet");
  const head = element("div", "head");
  const title = element("div", "title");
  const dims = element("span", "dims");
  title.append(element("span", "name", nameOf(hit.path)), dims);
  const place = bigLabel();
  if (place) title.append(element("span", "place", place));
  const opening = element("button", "primary", "Open");
  opening.onclick = () => { closeBig(); open(hit); };
  const close = element("button", "close", "×");
  close.title = "Close (Space)";
  close.onclick = closeBig;
  head.append(title, opening, close);
  sheet.append(head, bigView(hit));
  $big.replaceChildren(sheet);
  $big.onclick = (event) => { if (event.target === $big) closeBig(); };
}

function bigLabel() {
  if (!bigHit) return null;
  if (bigTotal > 0 && (bigHit.kind === "pdf" || bigHit.segment === "chunk")) {
    return partLabel(bigHit, bigAt, bigTotal);
  }
  return placeOf(bigHit);
}

/// One wheel notch over the big preview: the next page of a PDF or passage of a document. The arrows still move
/// through the results: they are the window's, not the sheet's.
function bigFlip(step) {
  if ($big.hidden || !bigHit || bigTotal < 2) return;
  const next = Math.min(bigTotal, Math.max(1, bigAt + step));
  if (next === bigAt) return;
  bigAt = next;
  const view = $big.querySelector(".view");
  const place = $big.querySelector(".head .place");
  if (place) place.textContent = bigLabel();
  if (bigHit.kind === "pdf") {
    const image = view?.querySelector("img");
    if (!image) return;
    const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
    rendered(bigHit.path, "pdf", bigAt, pixels).then((url) => { image.src = url; }).catch(() => {});
    // The next notch should be a cache hit: 90 ms of raster otherwise.
    for (const page of [bigAt + 1, bigAt - 1]) {
      if (page >= 1 && page <= bigTotal) rendered(bigHit.path, "pdf", page, pixels).catch(() => {});
    }
  } else if (bigHit.segment === "chunk") {
    const box = view?.querySelector(".passage");
    if (!box) return;
    ask({ op: "text", path: bigHit.path, loc: bigAt, code: false })
      .then((reply) => { if (reply.text) fillPassage(box, reply.text); })
      .catch(() => {});
  }
}

$big.addEventListener("wheel", (event) => {
  if (!event.deltaY || !bigHit || bigTotal < 2) return;
  if (bigHit.kind !== "pdf" && bigHit.segment !== "chunk") return;   // a recording keeps its own wheel
  event.preventDefault();
  event.stopPropagation();
  if (Math.sign(bigWheel) !== Math.sign(event.deltaY)) bigWheel = 0;
  bigWheel += event.deltaY;
  if (Math.abs(bigWheel) < 60) return;
  bigWheel = 0;
  bigFlip(event.deltaY > 0 ? 1 : -1);
}, { passive: false });

/// The result as big as the window allows: the picture or the page, the video or the recording from the moment, the
/// passage or the lines of code.
function bigView(hit) {
  const view = element("div", "view");
  if (hit.kind === "code" || hit.segment === "chunk") {
    view.classList.add("text");
    view.append(hit.kind === "code" ? codeLines(hit) : passage(hit));
    return view;
  }
  if (hit.kind === "video" || hit.kind === "audio") {
    const media = element(hit.kind === "video" ? "video" : "audio");
    media.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
    media.controls = true;
    media.autoplay = true;
    view.append(media);
    if (hit.kind === "video") {
      // The frame the player is on: seek to the number plate, then save exactly that.
      const actions = element("div", "media-actions");
      const save = element("button", "", "Save frame");
      save.onclick = () => saveFrame(hit.path, "video", media.currentTime);
      actions.append(save);
      view.append(actions);
    }
    return view;
  }
  const what = renderOf(hit);
  if (!what) {
    const placeholder = element("div", "placeholder");
    placeholder.innerHTML = ICONS[hit.kind] || ICONS.doc;
    view.append(placeholder);
    return view;
  }
  const image = element("img");
  image.alt = "";
  if (what[0] === "image" && showsAsIs(hit)) {
    image.src = fileURL(hit.path);
  } else {
    const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
    // The session's preview folder is capped (512 files): the URL behind an open view can die with an LRU eviction,
    // and `loadRenderedImage` asks once more instead of leaving the browser's broken icon.
    loadRenderedImage(image, hit.path, what[0], what[0] === "pdf" ? bigAt : what[1], pixels, null,
      (shown) => shown.replaceWith(bigIcon("image", true)));
  }
  image.ondblclick = () => { closeBig(); open(hit); };
  view.append(image);
  return view;
}

function addPlace(box, text) {
  if (!text) return;
  box.style.position = "relative";
  box.append(element("span", "place on-image", text));
}

// MARK: The hover player (hover a video to watch it, without opening anything)

/// Taken from Imagus (`Imagus-Mass-Download-Mod/src-mv3-overlay`, `content/content.js`): 300 ms of stillness, the
/// pop-up's corner at the cursor growing into the free side (`placement: 0`, `fullspace`), never bigger than the
/// source, and hidden by a `pointerover` outside it or its card - not by leave timers. The video keeps the window's own
/// controls (the side pane's player); only Pin, Save frame and the close button float above them, always visible so
/// they never race the controls' own hiding.
const HOVER_DELAY = 300;       // idle, not travel: the timer restarts on every move, so a sweep opens nothing
const HOVER_GAP = 12;          // from the results area's edges
const HOVER_LOOP_UNDER = 60;   // seconds

const $hover = element("div", "hover-play");
$hover.hidden = true;
$hover.setAttribute("role", "dialog");
$hover.setAttribute("aria-label", "Video preview");
const $hoverVideo = element("video", "hp-video");
$hoverVideo.muted = true;
$hoverVideo.playsInline = true;
$hoverVideo.preload = "metadata";
$hoverVideo.controls = true;   // the side pane's player: auto-hiding controls, standard icons, the volume wheel
const $hoverChip = element("div", "hp-chip");
const $hoverPin = element("button", "hp-button", "Pin");
$hoverPin.type = "button";
const $hoverSave = element("button", "hp-button", "Save frame");
$hoverSave.type = "button";
const $hoverFrames = element("button", "hp-button", "Frames…");
$hoverFrames.type = "button";
$hoverFrames.title = "Stills from this video, as JPEGs in a folder beside it";
const $hoverClose = element("button", "hp-button hp-close", "×");
$hoverClose.type = "button";
$hoverClose.setAttribute("aria-label", "Close the player");
const $hoverAlbum = element("span", "hp-album");
$hoverAlbum.hidden = true;
$hoverChip.append($hoverAlbum, $hoverPin, $hoverSave, $hoverFrames, $hoverClose);
const $hoverFallback = element("div", "hp-fallback");
$hoverFallback.hidden = true;
const $hoverFrame = element("img");
$hoverFrame.alt = "";
const $hoverWhy = element("div", "hp-why", "Windows can't play this format.");
const $hoverOpen = element("button", "hp-button", "Open");
$hoverOpen.type = "button";
$hoverFallback.append($hoverFrame, $hoverWhy, $hoverOpen);
$hover.append($hoverVideo, $hoverChip, $hoverFallback);
document.body.append($hover);

let hoverHit = null;              // the result on screen
let hoverCell = null;             // its card: a pointerover on it keeps the player
let hoverPoint = { x: 0, y: 0 };  // where the pointer rested: the pop-up's corner
let hoverTimer = 0;               // the 300 ms of stillness before it opens
let hoverPinned = false;          // the Pin button's state
let hoverAlbum = [];              // the folded group's videos, in display order
let hoverAlbumIndex = 0;          // which of them is playing
let hoverWheel = 0;               // wheel travel kept, so a touchpad's trickle is one video per notch
let hoverNatural = null;          // the source's own size, so the pop-up is never stretched past it
const hoverSaved = localStorage.getItem("hoverVolume");
let hoverVolume = hoverSaved === null ? 0.25 : Math.min(1, Math.max(0, Number(hoverSaved) || 0));
const hoverFailed = new Set();    // a format Windows can't play: the frame stands in, without a second try

/// A card's pointer rests on it: 300 ms of stillness open the player; every move restarts the timer.
function hoverVideoOn(cell, hit) {
  cell.addEventListener("pointermove", (event) => {
    if (event.buttons) return;                      // a drag, a selection: not a hover
    if (hoverHit && hoverCell === cell) return;     // already open for this card (also while cycling its group)
    hoverPoint = { x: event.clientX, y: event.clientY };
    clearTimeout(hoverTimer);
    hoverTimer = setTimeout(() => openHover(hit, cell), HOVER_DELAY);
  });
  // The pointer left before the 300 ms ran out: nothing opens (the open player's own rule is the pointerover below).
  cell.addEventListener("pointerleave", () => clearTimeout(hoverTimer));
}

function openHover(hit, cell) {
  if (!hit || hit.kind !== "video" || !cell.isConnected) return;
  hoverCell = cell;
  const group = groupingActive() ? groupOf(hit.path) : null;
  // Only a folded group turns as an album, as with picture peek; an open group has a card per video.
  hoverAlbum = group && !groupOpen(group)
    ? group.map(hitForPath).filter((member) => member?.kind === "video") : [];
  if (hoverAlbum.length < 2) hoverAlbum = [hit];
  hoverAlbumIndex = Math.max(0, hoverAlbum.findIndex((one) => one.path === hit.path));
  hoverWheel = 0;
  startHover(hoverAlbum[hoverAlbumIndex] ?? hit);
}

/// Shows one member in the hover player (also after a wheel notch cycles a folded group).
function startHover(hit) {
  if (!hit || hit.kind !== "video" || !hoverCell || !hoverCell.isConnected) return;
  hoverHit = hit;
  updateHoverAlbum();
  clearTimeout(hoverTimer);
  stopPlaying();   // one decoder in the window
  for (const video of document.querySelectorAll("video")) if (video !== $hoverVideo) video.pause();
  const failed = hoverFailed.has(hit.path);
  hoverNatural = sourceSize(hit);
  $hover.classList.toggle("failed", failed);
  $hoverFallback.hidden = !failed;
  $hoverVideo.hidden = failed;
  // Whatever was playing goes now: a switched-to file that can't play must not leave the last one running behind a
  // hidden element (its sound included).
  $hoverVideo.pause();
  if (failed) {
    $hoverVideo.removeAttribute("src");
    $hoverVideo.load();
  }
  $hover.hidden = false;
  sizeHover();
  placeHover();
  $hoverVideo.muted = true;                // a hover never makes noise; the native button turns it on
  $hoverVideo.volume = hoverVolume;
  if (failed) showHoverFrame(hit);
  else startHoverVideo(hit);
}

/// The "2 of 3" chip on a folded video group's hover player; hidden for a single video.
function updateHoverAlbum() {
  const multiple = hoverAlbum.length > 1;
  $hoverAlbum.hidden = !multiple;
  $hoverAlbum.textContent = multiple ? `${hoverAlbumIndex + 1} of ${hoverAlbum.length}` : "";
}

/// The source's own pixels: what the index knows (else the video's metadata once it arrives).
function sourceSize(hit) {
  const width = Number(hit?.info?.width) || 0;
  const height = Number(hit?.info?.height) || 0;
  return width > 0 && height > 0 ? { width, height } : null;
}

function startHoverVideo(hit) {
  $hoverVideo.loop = false;
  const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  $hoverVideo.onloadedmetadata = () => {
    if (hoverHit !== hit) return;
    if ($hoverVideo.videoWidth > 0 && $hoverVideo.videoHeight > 0) {
      hoverNatural = { width: $hoverVideo.videoWidth, height: $hoverVideo.videoHeight };
      sizeHover();
      placeHover();
    }
    // The matched moment with two seconds of lead-in; a name hit has none, so it starts at the start.
    const start = Math.max(0, (hit.loc ?? 0) - 2);
    if (Number.isFinite($hoverVideo.duration) && start < $hoverVideo.duration) $hoverVideo.currentTime = start;
    $hoverVideo.loop = $hoverVideo.duration > 0 && $hoverVideo.duration < HOVER_LOOP_UNDER;
    // A person who asked the system for less motion gets the frame; Play is in the controls.
    if (!still) $hoverVideo.play().catch(() => {});
  };
  $hoverVideo.onerror = () => {
    if (hoverHit !== hit) return;
    hoverFailed.add(hit.path);
    $hover.classList.add("failed");
    $hoverFallback.hidden = false;
    $hoverVideo.hidden = true;
    $hoverVideo.pause();
    $hoverVideo.removeAttribute("src");
    showHoverFrame(hit);
  };
  $hoverVideo.src = fileURL(hit.path);
  $hoverVideo.load();
}

/// The frame at the matched moment through the helper, for a format Windows can't play.
function showHoverFrame(hit) {
  const pixels = Math.round(1024 * (window.devicePixelRatio || 1));
  rendered(hit.path, "video", hit.loc ?? 0.5, pixels).then((url) => {
    if (hoverHit !== hit) return;
    $hoverFrame.src = url;
    $hoverFrame.onload = () => {
      if (!hoverNatural && $hoverFrame.naturalWidth && $hoverFrame.naturalHeight) {
        hoverNatural = { width: $hoverFrame.naturalWidth, height: $hoverFrame.naturalHeight };
        sizeHover();
        placeHover();
      }
    };
  }).catch(() => {});   // no frame either: the line under it still says what this is
}

/// The box: the source's own size, shrunk to the results area if it doesn't fit - never stretched past the source.
function sizeHover() {
  const area = $content.getBoundingClientRect();
  const maxWidth = Math.max(16, area.width - HOVER_GAP * 2);
  const maxHeight = Math.max(9, area.height - HOVER_GAP * 2);
  const natural = hoverNatural ?? { width: maxWidth, height: Math.round(maxWidth * 9 / 16) };
  const scale = Math.min(1, maxWidth / natural.width, maxHeight / natural.height);
  const width = Math.max(1, Math.round(natural.width * scale));
  const height = Math.max(1, Math.round(natural.height * scale));
  $hover.style.width = `${width}px`;
  $hover.style.height = `${height}px`;
}

/// Imagus's placement 0: the corner at the cursor, growing into the free side; clamped inside the results area.
function placeHover() {
  if (!hoverCell || !hoverCell.isConnected || $hover.hidden) return;
  const area = $content.getBoundingClientRect();
  const width = $hover.offsetWidth, height = $hover.offsetHeight;
  const minLeft = area.left + HOVER_GAP, minTop = area.top + HOVER_GAP;
  const maxLeft = Math.max(minLeft, area.right - HOVER_GAP - width);
  const maxTop = Math.max(minTop, area.bottom - HOVER_GAP - height);
  let left = hoverPoint.x, top = hoverPoint.y;
  if (left + width > area.right - HOVER_GAP) left = hoverPoint.x - width;
  if (top + height > area.bottom - HOVER_GAP) top = hoverPoint.y - height;
  left = Math.max(minLeft, Math.min(maxLeft, left));
  top = Math.max(minTop, Math.min(maxTop, top));
  $hover.style.left = `${Math.round(left)}px`;
  $hover.style.top = `${Math.round(top)}px`;
}

function closeHover(force = false) {
  if (!force && hoverPinned) return;
  clearTimeout(hoverTimer);
  hoverHit = null;
  hoverCell = null;
  hoverAlbum = [];
  hoverAlbumIndex = 0;
  hoverWheel = 0;
  $hoverAlbum.hidden = true;
  $hoverAlbum.textContent = "";
  setHoverPinned(false);
  $hoverVideo.onloadedmetadata = null;
  $hoverVideo.onerror = null;
  $hoverVideo.pause();
  $hoverVideo.removeAttribute("src");
  $hoverVideo.load();
  $hoverFrame.removeAttribute("src");
  $hoverFallback.hidden = true;
  $hover.classList.remove("failed");
  $hover.hidden = true;
}

function setHoverPinned(on) {
  hoverPinned = on;
  $hoverPin.setAttribute("aria-pressed", String(on));
  $hoverPin.title = on ? "Pinned: stays when the pointer leaves (click to unpin)"
                       : "Keep the player while the pointer moves away";
}
setHoverPinned(false);

/// Where the window's own controls last left the volume; muted is per show, so it isn't stored.
$hoverVideo.addEventListener("volumechange", () => {
  if ($hoverVideo.muted) return;
  hoverVolume = Math.min(1, Math.max(0, $hoverVideo.volume));
  localStorage.setItem("hoverVolume", String(hoverVolume));
});

/// The moment on screen, for Save frame: where playback is, or the moment matched when nothing plays.
function hoverMoment() {
  const time = $hoverVideo.currentTime;
  return Number.isFinite(time) && time > 0 ? time : (hoverHit?.loc ?? 0);
}

$hoverSave.onclick = () => { if (hoverHit) saveFrame(hoverHit.path, "video", hoverMoment()); };
$hoverFrames.onclick = () => { if (hoverHit) framesDialog(hoverHit, "sequence"); };$hoverOpen.onclick = () => { if (hoverHit) open(hoverHit); };
$hoverClose.onclick = () => closeHover(true);
$hoverPin.onclick = () => setHoverPinned(!hoverPinned);

// Imagus's hide rule: any pointerover outside the player and its card hides it at once - no leave timers, so a grid
// full of videos cannot keep an old player playing while the pointer travels across it.
document.addEventListener("pointerover", (event) => {
  if ($hover.hidden || hoverPinned) return;
  const target = event.target;
  if (target instanceof Element
      && (target.closest(".hover-play") || (hoverCell && target.closest("[data-path]") === hoverCell))) return;
  closeHover(true);
}, true);

// The pointer left the page, or the window went to the background: an unpinned player goes; a pinned one only stops.
document.documentElement.addEventListener("mouseleave", () => { if (!hoverPinned) closeHover(true); });
window.addEventListener("blur", () => { if (hoverPinned) $hoverVideo.pause(); else closeHover(true); });

// Keys: the native controls answer Space and the arrows while the player has the focus; ours is Esc.
$hover.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  event.preventDefault();
  event.stopPropagation();
  closeHover(true);
});

// The wheel over a folded video group turns through its videos like picture peek; over a single player it only takes
// the page scroll away (the native controls keep their own wheel). A touchpad trickle is one turn per notch.
document.addEventListener("wheel", (event) => {
  if ($hover.hidden || !event.deltaY) return;
  const target = event.target;
  const overPopup = target instanceof Element && !!target.closest(".hover-play");
  const overCard = target instanceof Element && hoverCell && hoverCell.contains(target);
  if (!overPopup && !overCard) return;
  if (hoverAlbum.length >= 2) {
    event.preventDefault();
    event.stopPropagation();
    if (Math.sign(hoverWheel) !== Math.sign(event.deltaY)) hoverWheel = 0;
    hoverWheel += event.deltaY;
    if (Math.abs(hoverWheel) < 60) return;
    hoverWheel = 0;
    hoverAlbumIndex = (hoverAlbumIndex + (event.deltaY > 0 ? 1 : -1) + hoverAlbum.length) % hoverAlbum.length;
    startHover(hoverAlbum[hoverAlbumIndex]);
  } else if (overPopup) {
    event.preventDefault();
  }
}, { passive: false, capture: true });
$content.addEventListener("scroll", () => { if (!hoverPinned) closeHover(true); }, { passive: true });
window.addEventListener("resize", () => { if (!hoverPinned) closeHover(true); });

/// Where a moment sits in a recording: a track with the matched stretch lit (and where playback is).
function momentBar(start, end, duration, playhead) {
  const bar = element("div", "moment-bar");
  const from = Math.max(0, Math.min(1, start / duration)), to = Math.max(from, Math.min(1, end / duration));
  const lit = element("div", "lit");
  lit.style.left = `${from * 100}%`;
  lit.style.width = `${(to - from) * 100}%`;
  bar.append(lit);
  if (playhead != null) {
    const head = element("div", "head");
    head.style.left = `${Math.max(0, Math.min(1, playhead / duration)) * 100}%`;
    bar.append(head);
  }
  bar.title = `At ${clock(start)} of ${clock(duration)}`;
  return bar;
}

/// A recording read by its tags alone: it plays like any other recording, and the fields read from it are what the
/// index knows about it. Rows written before 0.1.7 carried only the marker, no fields: the tag line the search matched
/// stands in until they are read again.
function audioTagsCard(hit) {
  const card = element("div", "tags-card");
  const player = document.createElement("audio");
  player.controls = true;
  player.preload = "metadata";
  player.src = fileURL(hit.path);
  card.append(player);
  const lines = element("div", "tags-lines");
  const fields = [["title", "Title"], ["artist", "Artist"], ["album", "Album"], ["genre", "Genre"],
                  ["date", "Year"], ["track", "Track"]];
  for (const [key, label] of fields) {
    if (hit.info?.[key]) lines.append(element("div", "tag-line", `${label}: ${hit.info[key]}`));
  }
  if (!lines.childElementCount) {
    const matched = (hit.excerpt || "").replace(/[<>]/g, "").trim();
    lines.append(element("div", "tag-line", matched || "No tags in the file: found by its name."));
  }
  card.append(lines, element("div", "tags-note", "Read by its tags"));
  return card;
}

/// An audio result: the stretch that matched on the file's timeline, and ▶ to hear it from there.
function audioMoment(hit) {
  const box = element("div", "audio-moment");
  const start = hit.loc ?? 0, end = hit.loc_end ?? start + 30;
  const duration = Number(hit.info?.duration || 0);
  const controls = element("div", "controls");
  const wave = element("div", "wave");
  wave.innerHTML = ICONS.audio;
  const toggle = element("button", "toggle play-icon");
  toggle.innerHTML = ICONS.play;
  toggle.title = `Play from ${clock(start)}`;
  controls.append(wave, toggle);
  const line = element("div", "span", `${clock(start)} – ${clock(end)}` + (duration ? ` of ${clock(duration)}` : ""));
  let bar = duration > 0 ? momentBar(start, end, duration) : null;
  box.append(controls, ...(bar ? [bar] : []), line);
  const showPlaying = () => {
    const on = playing != null && !playing.paused;
    toggle.innerHTML = on ? ICONS.pause : ICONS.play;
    toggle.classList.toggle("play-icon", !on);
  };
  toggle.onclick = () => {
    if (!playing) {
      const audio = new Audio(`${fileURL(hit.path)}#t=${start}`);
      audio.ontimeupdate = () => {
        line.textContent = `${clock(audio.currentTime)} – playing from ${clock(start)}`;
        if (bar) {
          const moved = momentBar(start, end, duration, audio.currentTime);
          bar.replaceWith(moved);
          bar = moved;
        }
      };
      audio.onplay = audio.onpause = showPlaying;
      audio.onended = () => {
        stopPlaying();
        showPlaying();
      };
      playing = audio;
    }
    if (playing.paused) playing.play().catch(() => {});
    else playing.pause();
  };
  return box;
}

function stopPlaying() {
  if (!playing) return;
  playing.pause();
  playing.removeAttribute("src");
  playing = null;
}

/// A passage's text, centred just before the query's first word and with its words marked.
function fillPassage(box, text, found = []) {
  box.dir = isRightToLeft(text) ? "rtl" : "ltr";
  box.innerHTML = highlighted(passageAround(text, [...found, ...queryWords(state.text)]), state.text, found);
}

/// The part of a document that matched, on a page, the words marked.
function passage(hit) {
  const page = element("div", "passage");
  const found = foundWords(hit.excerpt);
  const show = (text) => fillPassage(page, text, found);
  show((hit.excerpt ?? "").replace(/[«»]/g, ""));
  ask({ op: "text", segment: hit.segment_id, code: false })
    .then((reply) => { if (reply.text) show(reply.text); })
    .catch(() => {});
  page.ondblclick = () => open(hit);
  return page;
}

/// The lines of code that matched, numbered as in the file: the query's words marked, the line it opens at lit, and
/// scrolled to it. A notebook's cells have no line numbers of their own, so theirs count from 1.
function codeLines(hit) {
  const box = element("div", "code-lines");
  const first = hit.segment === "lines" ? Math.max(1, Math.trunc(hit.loc ?? 1)) : 1;
  const focus = hit.segment === "lines" && hit.focus != null ? Math.trunc(hit.focus) - first : null;
  const found = foundWords(hit.excerpt);
  const show = (text) => {
    const lines = text.split(/\r?\n/).map((line) => line.replaceAll("\t", "    "));
    const width = String(first + Math.max(lines.length, 1)).length;
    box.replaceChildren();
    let firstMarked = null;
    lines.forEach((line, offset) => {
      const row = element("div", "line" + (offset === focus ? " focus" : ""));
      const number = element("span", "number", String(first + offset));
      number.style.width = `${width}ch`;
      const code = element("span");
      code.innerHTML = highlighted(line || " ", state.text, found);
      if (firstMarked == null && code.querySelector("mark")) firstMarked = offset;
      row.append(number, code);
      box.append(row);
    });
    const target = focus ?? firstMarked;
    if (target != null && target > 3) box.children[target - 2]?.scrollIntoView({ block: "start" });
  };
  ask({ op: "text", segment: hit.segment_id, code: true })
    .then((reply) => show(reply.text || (hit.excerpt ?? "").replace(/[«»]/g, "")))
    .catch(() => show((hit.excerpt ?? "").replace(/[«»]/g, "")));
  box.ondblclick = () => open(hit);
  return box;
}

function facts(hit) {
  const box = element("div", "facts");
  const title = element("div", "title", "‎" + nameOf(hit.path));
  title.title = nameOf(hit.path);
  const folder = folderLine(folderOf(hit), "button");
  folder.title = `Show in ${FILE_MANAGER}`;
  folder.onclick = () => reveal(hit);
  box.append(title, folder, element("div", "details", details(hit)));
  return box;
}

/// "Matches the frame at 0:06", and the words it has, if any.
function why(hit) {
  const box = element("div", "why");
  const reason = element("div", "reason" + (matchedMeaning(hit) ? "" : " words"));
  reason.innerHTML = matchedMeaning(hit) ? ICONS.found : ICONS.words;
  reason.append(element("span", "", reasonOf(hit)));
  box.append(reason);
  // Code shows its lines above, the words marked there.
  if (hit.excerpt && hit.kind !== "code") {
    const excerpt = element("div", "excerpt");
    excerpt.dir = "auto";
    excerpt.innerHTML = marked(hit.excerpt);
    box.append(excerpt);
  }
  return box;
}

function actions(hit) {
  const box = element("div", "actions");
  const openButton = element("button", "primary", "Open");
  openButton.onclick = () => open(hit);
  const revealButton = element("button", "", `Show in ${FILE_MANAGER}`);
  revealButton.onclick = () => reveal(hit);
  box.append(openButton, revealButton);
  return box;
}

// MARK: The status bar

function renderStatus() {
  const app = state.app;
  // Refresh is a permanent button and a click is the only way to rerun (no shortcut, so it cannot fire by accident).
  // The dot says the index moved under this list; the footer keeps the plain status line.
  const rerunnable = Boolean(state.query.trim() || hasTagFilter());
  const stale = state.stale && state.hasResults && rerunnable;
  const refresh = $("refresh");
  refresh.disabled = !rerunnable;
  $("refresh-dot").hidden = !stale;
  const label = stale ? "Index changed — refresh results" : "Refresh results";
  refresh.title = label;
  refresh.setAttribute("aria-label", label);
  // How old the index is, beside what it holds: "306 files indexed · synced 2 min ago". While indexing it's saying that
  // already. Redrawn every half minute, since the age grows without an event.
  const age = app.activity === "idle" ? indexAge(app.asOf) : "";
  $("status-line").textContent = (app.line || "") + (age ? ` · synced ${age}` : "");
  const ring = $("ring");
  ring.hidden = app.progress == null;
  if (app.progress != null) {
    const length = 2 * Math.PI * 4.6;
    ring.innerHTML = `<svg viewBox="0 0 12 12"><circle class="track" cx="6" cy="6" r="4.6"/><circle class="done" cx="6" `
      + `cy="6" r="4.6" stroke-dasharray="${(length * Math.max(0.02, app.progress)).toFixed(2)} ${length.toFixed(2)}"/></svg>`;
  }
  let count = "";
  const chosen = isWindows && state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHits() : [];
  if (state.error) count = `DigUp Plus's helper: ${state.error}`;
  else if (state.note) count = state.note;
  else if (chosen.length) count = `${chosen.length.toLocaleString()} selected · ${bytes(selectedSize(chosen))}`;
  else if (state.hasResults && (state.query.trim() || hasTagFilter())) {
    const strong = state.ranked.length, weaker = state.weaker.length;
    const remaining = remainingResults();
    if (state.total > strong + weaker && remaining > 0) {
      count = `${(strong + weaker).toLocaleString()} of ${state.total.toLocaleString()}`
        + (weaker ? ` · ${weaker.toLocaleString()} weaker` : "");
    } else if (state.total > strong + weaker) {
      count = `All ${state.total.toLocaleString()} results shown` + (weaker ? ` · ${weaker.toLocaleString()} weaker` : "");
    } else {
      count = state.warming ? "The model is loading: meaning follows in a moment"
        : app.caveat || (!state.meaning ? "Words only: meaning search isn't available"
        : `${strong} ${strong === 1 ? "result" : "results"}` + (weaker ? ` · ${weaker} weaker` : ""));
    }
  }
  $("count").textContent = count;
}

// MARK: Menus

/// A small menu at (x, y): [title, action, shortcut?, enabled?] items, null for a line between them.
function showMenu(x, y, items) {
  $menu.replaceChildren();
  for (const item of items) {
    if (!item) {
      $menu.append(element("hr"));
      continue;
    }
    const [title, action, shortcut, enabled = true] = item;
    const button = element("button", "", title);
    button.setAttribute("role", "menuitem");
    button.disabled = !enabled;
    if (shortcut) button.append(element("span", "shortcut", shortcut));
    button.onmousedown = (event) => event.preventDefault();
    button.onclick = () => {
      hideMenu();
      action();
    };
    $menu.append(button);
  }
  $menu.hidden = false;
  const { width, height } = $menu.getBoundingClientRect();
  $menu.style.left = `${Math.max(4, Math.min(x, innerWidth - width - 4))}px`;
  $menu.style.top = `${Math.max(4, Math.min(y, innerHeight - height - 4))}px`;
}

function hideMenu() {
  $menu.hidden = true;
}

/// ⋯: what the tray's menu has, for desktops without a tray.
function showMainMenu() {
  const button = $("more").getBoundingClientRect();
  const folders = state.info.folders.length > 0, paused = state.app.paused === true;
  showMenu(button.right - 200, button.bottom + 4, [
    ["Choose Folders…", () => invoke("choose_folders").catch(failed)],
    ["Index Now", () => invoke("index_now").catch(failed), null, state.app.canIndexNow === true],
    [paused ? "Resume Indexing" : "Pause Indexing", () => invoke("pause_indexing", { paused: !paused }).catch(failed),
     null, folders],
    ["Tags…", () => tagBrowser()],
    null,
    ["Settings…", () => invoke("open_settings").catch(failed), `${MOD},`],
    ["Download New Version…", () => invoke("open_releases").catch(failed)],
    null,
    ["Quit DigUp Plus", () => invoke("quit_app").catch(failed)],
  ]);
}

document.addEventListener("click", (event) => {
  if (!exprDragMovedAt || performance.now() - exprDragMovedAt >= 250) return;
  exprDragMovedAt = 0;
  event.preventDefault();
  event.stopPropagation();
}, true);
document.addEventListener("mousedown", (event) => {
  if (!$menu.hidden && !$menu.contains(event.target)) hideMenu();
});
window.addEventListener("blur", hideMenu);

// MARK: Keys and events

$query.addEventListener("input", () => {
  state.like = null;
  const token = tagToken();
  showTagSuggestions(token);
  if (token) {
    // Typing a `#tag` must not search for the marker: wait for the tag to be chosen from the list.
    state.query = $query.value;
    $("clear").hidden = !state.query;
    return;
  }
  queryChanged();
});
$query.addEventListener("keydown", (event) => {
  if (event.isComposing) return;   // Enter while an input method is composing belongs to the IME
  const suggestions = !$("tag-suggest").hidden;
  if (suggestions && (event.key === "ArrowDown" || event.key === "ArrowUp")) {
    event.preventDefault();
    event.stopPropagation();
    if (tagSuggestItems.length) {
      tagSuggestIndex = (tagSuggestIndex + (event.key === "ArrowDown" ? 1 : -1) + tagSuggestItems.length) % tagSuggestItems.length;
      paintTagSuggestions();
    }
    return;
  }
  if (suggestions && (event.key === "Enter" || event.key === "Tab")) {
    if (tagSuggestItems.length) {
      event.preventDefault();
      event.stopPropagation();
      tagSuggestItems[tagSuggestIndex].click();
      return;
    }
    hideTagSuggestions();
    if (event.key === "Tab") return;
  } else if (suggestions && event.key === "Escape") {
    event.preventDefault();
    event.stopPropagation();
    hideTagSuggestions();
    return;
  }
  // Enter in the field is the search's: it must never fall through to the result under the cursor (which would open
  // the file in another program). A `#tag` typed by hand is the tag it names, exactly as choosing the suggestion is.
  if (event.key === "Enter") {
    event.preventDefault();
    event.stopPropagation();
    const token = tagToken();
    if (token && token.query.trim()) chooseTag(token.query);
    else run(true);
  }
});
$query.addEventListener("blur", () => {
  setTimeout(() => { if (document.activeElement !== $query) hideTagSuggestions(); }, 150);
});
$query.addEventListener("focus", () => {
  const token = tagToken();
  if (token) showTagSuggestions(token);
});
// A click back in the field: ← → move the cursor again (after picking a result, they moved the selection).
$query.addEventListener("mousedown", () => { state.navigated = false; });
$("clear").onmousedown = (event) => event.preventDefault();
$("clear").onclick = () => setQuery("");
$("refresh").onmousedown = (event) => event.preventDefault();
$("refresh").onclick = () => run(true);
$("toggle-view").onmousedown = (event) => event.preventDefault();
$("toggle-view").onclick = () => {
  state.view = state.view === "grid" ? "table" : "grid";
  updateViewButton();
  renderContent();
  renderGroups();
};
$("toggle-preview").onmousedown = (event) => event.preventDefault();
$("toggle-preview").onclick = () => {
  state.showsPreview = !state.showsPreview;
  if (!state.showsPreview && state.sideMode === "tags") state.sideMode = "preview";
  updatePreviewButton();
  renderSide();
};
$("people").onmousedown = (event) => event.preventDefault();
$("people").onclick = () => invoke("open_people").catch(failed);
$("settings").onmousedown = (event) => event.preventDefault();
$("settings").onclick = () => invoke("open_settings").catch(failed);
$("settings").title = `Settings (${MOD},)`;
$("query").placeholder = "Search your files, or #tag (e.g. #People/Helena)";
$("more").onmousedown = (event) => event.preventDefault();
$("more").onclick = () => ($menu.hidden ? showMainMenu() : hideMenu());
$more.onmousedown = (event) => event.preventDefault();
$more.onclick = () => loadMore(false);
$content.addEventListener("scroll", maybeLoadMore, { passive: true });
// A click in the results takes the keyboard out of the search field. A badge, a checkbox or a fold must not leave it
// typing the query: only a click back in the field or Tab puts the keyboard there.
for (const area of [$content, $batch]) {
  area.addEventListener("mousedown", () => { if (document.activeElement === $query) $query.blur(); }, true);
}
$kinds.onmousedown = (event) => event.preventDefault();
// The chosen files' bar: its buttons take the clicks but not the keyboard (typing stays in the field).
$batch.onmousedown = (event) => { if (event.target.closest("button")) event.preventDefault(); };
$batchToggle.onclick = () => {
  if (selectedHits().length) clearSelection();
  else selectAll();
};
$("batch-paths").onclick = () => copyPaths();
$("batch-copy").onclick = () => moveOrCopy("copy");
$("batch-move").onclick = () => moveOrCopy("move");
$("batch-delete").onclick = () => confirmDelete();
$("batch-tag").onclick = () => tagSelected("add");
$("batch-untag").onclick = () => tagSelected("remove");
$("batch-tc").onclick = () => toTotalCommander(false);
$("batch-tc-all").onclick = () => toTotalCommander(true);

// The look-alike line: everything it does sits on it, in plain sight.
$("groups-more").onclick = () => refreshGroups(true);
$("groups-expand").onclick = toggleAllGroups;
$("group-on").onchange = () => {
  // The line's switch belongs to the mode: Find similar's own, the Video chip's, or the "every search" one from Settings.
  if (state.like) state.grouping = $("group-on").checked;
  else if (videoGroupView()) state.videoGrouping = $("group-on").checked;
  else state.groupingEverywhere = $("group-on").checked;
  saveLookalike();
  applyGrouping();
};
// "Groups only" is a view of the list, not a setting: it leaves the files that look like nothing else out, so a
// series or duplicate collection can be worked through without the singles in between.
$("group-only").onchange = () => {
  state.onlyGroups = $("group-only").checked;
  redrawGroups();
};
let groupTyping = null;   // ms after the last keystroke until the difference is applied
$("group-difference").oninput = () => {
  const field = $("group-difference");
  const entered = Number(field.value);
  if (field.value.trim() === "" || !Number.isFinite(entered)) return;
  // Above 50% pHash bits are effectively random (unrelated videos ~51%): clamp visibly instead of silently ignoring.
  const value = Math.min(50, Math.max(0, entered));
  if (value !== entered) field.value = value;
  clearTimeout(groupTyping);
  groupTyping = setTimeout(() => setDifference(value), 250);
};
/// The line's presets, as measured on real collections: pictures 6% folds copies and 27% a whole series or edit;
/// videos 22% folds another size/quality and 14% only close copies (re-encodes, small watermarks).
function setDifference(value) {
  if (videoGroupView()) state.groupVideoDifference = value;
  else state.groupDifference = value;
  $("group-difference").value = value;
  saveLookalike();
  refreshGroups();
}
for (const id of ["group-preset-6", "group-preset-27"]) {
  $(id).onclick = () => setDifference(Number($(id).dataset.difference));
}
// A click beside a confirmation puts it away; an operation under way has its own Cancel.
$modal.onmousedown = (event) => { if (event.target === $modal && !state.busy) closeModal(); };

function updatePreviewButton() {
  const button = $("toggle-preview");
  const tagsPanel = state.sideMode === "tags" || state.sideMode === "auto" || !previewAvailable();
  const what = tagsPanel ? "Tags" : "Preview";
  button.setAttribute("aria-pressed", String(state.showsPreview));
  button.title = state.showsPreview ? `Hide ${what}` : `Show ${what}`;
  button.setAttribute("aria-label", button.title);
}

function updateViewButton() {
  const button = $("toggle-view");
  const table = state.view === "table";
  button.setAttribute("aria-pressed", String(table));
  button.title = table ? "Show as Grid" : "Show as Table";
  button.setAttribute("aria-label", button.title);
}

document.addEventListener("keydown", (event) => {
  if (event.isComposing) return;   // an input method is composing: its keys
  const modifier = isMac ? event.metaKey : event.ctrlKey;
  const plain = !event.altKey && !event.shiftKey && !event.ctrlKey && !event.metaKey;
  // Letter shortcuts follow the physical key (KeyG, KeyC...), so they work in a Cyrillic or any other layout; event.key
  // is the fallback for synthetic events with no code.
  const letter = (name) => event.code === `Key${name.toUpperCase()}` || event.key.toLowerCase() === name.toLowerCase();
  // Escape is layered: the `#` suggestions, then an open menu, the tag browser, a sheet or the big preview, and the
  // window goes last. Each layer has its own handler for keys typed into it; this order is for the rest.
  if (event.key === "Escape") {
    if (!$("tag-suggest").hidden) {
      event.preventDefault();
      hideTagSuggestions();
      return;
    }
    if (!$menu.hidden) {
      event.preventDefault();
      hideMenu();
      return;
    }
    if ((state.sideMode === "tags" || state.sideMode === "auto") && !$side.hidden) {
      event.preventDefault();
      closeTagBrowser();
      return;
    }
    if (!$modal.hidden) {
      event.preventDefault();
      if (state.busy) cancelOperation();
      else closeModal();
      return;
    }
    if (!$big.hidden) {
      if (PicturePreview.state()) {
        PicturePreview.key(event, $big, previewHost);
        return;
      }
      event.preventDefault();
      closeBig();
      return;
    }
  }
  if (!$modal.hidden) {
    // A sheet has the keyboard: its buttons answer Enter and Space; Tab goes round them; Escape puts it away (or asks
    // an operation to stop).
    if (event.key === "Tab") {
      const buttons = [...$modal.querySelectorAll("button:not(:disabled)")];
      event.preventDefault();
      if (!buttons.length) return;
      const at = buttons.indexOf(document.activeElement);
      const next = event.shiftKey ? (at <= 0 ? buttons.length - 1 : at - 1) : (at + 1) % buttons.length;
      buttons[next].focus();
    } else if (event.key === "Escape") {
      event.preventDefault();
      if (state.busy) cancelOperation();
      else closeModal();
    }
    return;
  }
  if (!$menu.hidden && event.key === "Escape") {
    event.preventDefault();
    hideMenu();
    return;
  }
  // The picture editor owns the keyboard while it is up: its own Escape/Space/Enter/Tab, and no window shortcut
  // underneath. The other big previews (a page, a video, a passage) keep the window's keys, as before.
  if (!$big.hidden) {
    if (PicturePreview.state()) {
      PicturePreview.key(event, $big, previewHost);
      return;
    }
    if (event.key === "Escape" || event.key === " ") {
      event.preventDefault();
      closeBig();
      return;
    }
  }
  // A text field other than the search keeps its typing keys: g, Enter, Space or Delete there must not fold a group,
  // open the result, or start a file operation. The search field has its own handlers for Enter and Tab. Finding the
  // field (Ctrl+F/L) and hiding the window (Ctrl+W) stay global.
  if (event.target instanceof Element && event.target !== $query
      && (event.target.matches("input, textarea, select") || event.target.isContentEditable)
      && !((event.ctrlKey || event.metaKey) && ["f", "l", "w"].some(letter))) return;
  // A button with the keyboard answers Enter and Space itself (a checkbox's tick, a sheet's, the bar's).
  if (event.target instanceof Element && event.target.closest("button") && (event.key === "Enter" || event.key === " ")) {
    return;
  }
  // Select All: outside the field, where Ctrl+A is the text's (inside it, the field keeps its own).
  if (modifier && !event.altKey && letter("a")) {
    if (!isWindows) return;
    // In the field Ctrl+A is the text's; Ctrl+Shift+A still clears what's chosen.
    if (document.activeElement === $query && !event.shiftKey) return;
    event.preventDefault();
    if (event.shiftKey) clearSelection();
    else selectAll();
    return;
  }
  if (modifier && !event.altKey && !event.shiftKey) {
    const number = Number(event.key);
    if (number >= 1 && number <= 6) {
      event.preventDefault();
      setFilter(number === 1 ? null : FILTERS[number - 2].key);
      return;
    }
    if (number === 7 && state.info.hasCode) {
      event.preventDefault();
      setFilter("code");
      return;
    }
    if (letter("w")) {
      event.preventDefault();
      invoke("hide_window").catch(() => {});
      return;
    }
    if (letter("c")) {
      // A selection in the pane (the recognized text of a picture) is what Ctrl+C copies; the file copies only when
      // nothing is selected.
      if (window.getSelection()?.toString()) return;
      copyResult(event, state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHit() : null, state.navigated);
      return;
    }
    if (letter("f") || letter("l")) {
      event.preventDefault();
      $query.focus();
      $query.select();
      state.navigated = false;
      return;
    }
    if (letter("z")) {
      // The last picture edited (the menu's Rotate/Flip): undone only outside the field, where Ctrl+Z is the text's.
      if (document.activeElement instanceof HTMLElement
          && (document.activeElement.matches("input, textarea, select") || document.activeElement.isContentEditable)) return;
      event.preventDefault();
      undoPicture();
      return;
    }
    if (event.code === "Comma" || event.key === ",") {
      event.preventDefault();
      invoke("open_settings").catch(failed);
      return;
    }
  }
  // Find similar's look-alikes under the cursor: g opens or folds that group, Shift+G does it to every group. The
  // physical KeyG works in every layout; inside a text field G stays typed text (the guard above and below).
  if (letter("g")) {
    if (event.ctrlKey || event.altKey || event.metaKey) return;
    if (!$big.hidden || !$modal.hidden || !$menu.hidden) return;
    if (!groupingActive() || !state.hasResults || document.activeElement === $query) return;
    if (event.shiftKey) {
      if (!state.groups?.length) return;
      event.preventDefault();
      toggleAllGroups();
      return;
    }
    const hit = state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHit() : null;
    const group = hit ? groupOf(hit.path) : null;
    if (!group) return;
    event.preventDefault();
    toggleGroup(group);
    return;
  }
  switch (event.key) {
    case "Tab": {
      // The two domains the keyboard lives in — the field and the results — and Tab (either direction) is the switch
      // between them. Nothing moves the focus on its own; every other control keeps its natural Tab order.
      if (event.ctrlKey || event.altKey || event.metaKey) return;
      if (!$menu.hidden) hideMenu();
      const at = document.activeElement;
      const onRow = at instanceof Element && at.closest("[data-path]");
      if (at === $query) {
        if (!focusActiveRow()) return;   // no results to point at: the natural order
        event.preventDefault();
      } else if (onRow) {
        event.preventDefault();
        $query.focus();
      }
      return;
    }
    case " ":
      // After the arrows, a click, or Tab into the results: the big preview. In the field: a space.
      if (!plain || document.activeElement === $query || !(state.navigated || !$big.hidden || onResult())
          || !state.hasResults || (!state.query.trim() && !hasTagFilter()) || !selectedHit()) return;
      event.preventDefault();
      toggleBig();
      return;
    case "ArrowDown":
    case "ArrowUp": {
      // Shift takes the range from where choosing started to here (in the media list, a row at a time).
      const wasTyping = document.activeElement === $query;
      if (event.shiftKey) {
        if (event.altKey || event.ctrlKey || event.metaKey || !isWindows || !rows().length) return;
        event.preventDefault();
        // A row at a time in the grid, one result in the table (columns() is 1 there).
        extendSelection(event.key === "ArrowDown" ? columns() : -columns());
        if (wasTyping) focusActiveRow();   // the keyboard leaves the field with the selection
        return;
      }
      if (!plain || !rows().length) return;
      event.preventDefault();
      move(event.key === "ArrowDown" ? columns() : -columns());
      // Down or Up is how one leaves the field for the results: a letter typed next must not rewrite the query and
      // throw the ranking away. Tab (from a result) or a click on the field brings the caret back.
      if (wasTyping) focusActiveRow();
      return;
    }
    case "Insert": {
      // Add the one under the cursor to what's chosen (or take it away) and move on.
      const wasTyping = document.activeElement === $query;
      const hit = state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHit() : null;
      if (!hit || !isWindows || !MEDIA.has(hit.kind)) return;
      event.preventDefault();
      toggleSelected(hit.path);
      move(1);
      if (wasTyping) focusActiveRow();
      return;
    }
    case "Delete":
      // Only outside the field: there it deletes text. Nothing ticked: the file under the cursor, as file managers do.
      if (!isWindows || document.activeElement === $query) return;
      event.preventDefault();
      if (!deletableHits().length) return;
      confirmDelete();
      return;
    case "F5":
    case "F6":
    case "F8":
      // Taken even with nothing chosen: the web view must not reload the window on them.
      if (!isWindows) return;
      event.preventDefault();
      if (event.key === "F8") {
        if (!deletableHits().length) return;
        confirmDelete();
      } else {
        if (!selectedHits().length) return;
        if (event.key === "F5") moveOrCopy("copy");
        else moveOrCopy("move");
      }
      return;
    case "ArrowLeft":
    case "ArrowRight": {
      const delta = event.key === "ArrowRight" ? 1 : -1;
      // Shift takes the range one picture at a time, whatever the arrow; in the field it is the text's.
      if (event.shiftKey) {
        if (event.altKey || event.ctrlKey || event.metaKey || !isWindows) return;
        if (document.activeElement === $query || !rows().length) return;
        event.preventDefault();
        extendSelection(delta);
        return;
      }
      // Tab into the results puts the keyboard on a picture; there the arrows are the grid's, not a text caret's.
      if (!plain || document.activeElement === $query || !rows().length) return;
      event.preventDefault();
      move(delta);
      return;
    }
    case "Enter": {
      // The field's Enter runs its search; it never opens the highlighted result as well.
      if (document.activeElement === $query) return;
      const hit = state.hasResults && (state.query.trim() || hasTagFilter()) ? selectedHit() : null;
      if (!hit) return;
      if (modifier && !event.altKey && !event.shiftKey) reveal(hit);
      else if (plain) open(hit);
      else return;
      closeBig();
      event.preventDefault();
      return;
    }
    case "Escape":
      // Escape puts the window away and touches nothing else: clearing the selection or the query is an explicit
      // action (Deselect All, the field's cross), never a side effect of putting the window down.
      event.preventDefault();
      invoke("hide_window").catch(() => {});
      return;
  }
});

tauri.event.listen("state", ({ payload }) => {
  state.app = payload;
  // Code search turned on or off (Settings): the Code chip, the examples, a code: search.
  if (payload.hasCode != null && payload.hasCode !== state.info.hasCode) {
    state.info.hasCode = payload.hasCode;
    if (isCode() && state.query.trim()) run(); else render();
  }
  renderStatus();
  // The index can change without the file count changing (Index Now, an edit): the search generation is what the
  // Refresh's dot watches that state, so ask every time (loadIndexed throttles itself to two seconds).
  loadIndexed();
});

// Settings → General → Total Commander: the batch bar's buttons show or hide the moment a program is chosen there.
tauri.event.listen("totalcmd", ({ payload }) => {
  state.tc = payload || null;
  renderBatch();
});

// Settings → Search, look-alike groups: the window follows that change at once, without a new search.
tauri.event.listen("lookalike", ({ payload }) => {
  const groups = payload?.groups !== false;
  const everywhere = payload?.everywhere === true;
  const difference = Number(payload?.difference ?? 6);
  const videos = payload?.videos !== false;
  const videoDifference = Number(payload?.videoDifference ?? 22);
  if (groups === state.grouping && everywhere === state.groupingEverywhere
      && difference === state.groupDifference && videos === state.videoGrouping
      && videoDifference === state.groupVideoDifference) return;
  state.grouping = groups;
  state.groupingEverywhere = everywhere;
  state.groupDifference = difference;
  state.videoGrouping = videos;
  state.groupVideoDifference = videoDifference;
  if (document.activeElement !== $("group-difference")) {
    $("group-difference").value = videoGroupView() ? videoDifference : difference;
  }
  applyGrouping();
});

// The panel handed its search over (Ctrl+O, "Show all…"): this window was already open.
tauri.event.listen("window-search", ({ payload }) => {
  state.like = null;
  state.filter = knownFilter(payload.kind);
  setQuery(payload.query || "");
  $query.focus();
});

// The files being moved, copied or deleted: the sheet's line moves along. The report comes back from the command
// itself, so `done` here only closes the gap before it.
tauri.event.listen("file-op", ({ payload }) => {
  if (!state.busy || payload.id !== state.busy.id) return;
  if (payload.phase === "progress") {
    state.busy.done = payload.done;
    state.busy.path = payload.path;
    // A copy's byte-by-byte events carry bytes/size; the one after each file doesn't.
    state.busy.bytes = payload.bytes ?? null;
    state.busy.size = payload.size ?? null;
    renderOperation();
  }
});

// The helper loaded the vectors beside its requests (`prewarm`): a search answered meanwhile was words only, so it
// runs again now, with meaning this time.
tauri.event.listen("helper", ({ payload }) => {
  if (payload?.from !== "search") return;
  const event = payload.event || {};
  const arrived = (event.event === "vectors" && event.state === "ready")
    || (event.event === "encoder" && event.state === "ready");
  if (!arrived) return;
  state.ready += 1;
  if (state.warming && state.query.trim()) run();
});

window.addEventListener("focus", () => ask({ op: "prewarm" }).catch(() => {}));

// Its size, for the next time it opens (the shell keeps it when the window closes).
let sizeTimer = null;
function reportSize() {
  invoke("window_resized", { width: window.innerWidth, height: window.innerHeight }).catch(() => {});
}
window.addEventListener("resize", () => {
  clearTimeout(sizeTimer);
  sizeTimer = setTimeout(reportSize, 300);
});

// The preview pane's width: drag its divider, or focus it and use the arrows. The width is remembered the way the
// window's size is (`preview_resized`; the shell keeps it with the window's place and hands it back on the next
// start), and the picture's proportions are the stylesheet's business (`object-fit: contain`).
const SIDE_MIN = 200, SIDE_MAX = 600;
function setSideWidth(width) {
  $side.style.width = `${Math.round(Math.min(SIDE_MAX, Math.max(SIDE_MIN, width)))}px`;
  fitPreview();
}
let sideTimer = null;
function reportSide() {
  clearTimeout(sideTimer);
  sideTimer = setTimeout(() => {
    invoke("preview_resized", { width: $side.getBoundingClientRect().width }).catch(() => {});
  }, 300);
}
$splitter.addEventListener("mousedown", (event) => {
  if (event.button !== 0) return;
  event.preventDefault();   // no text selection while dragging
  const right = $side.getBoundingClientRect().right;
  const move = (move) => setSideWidth(right - move.clientX);
  const done = () => {
    window.removeEventListener("mousemove", move);
    window.removeEventListener("mouseup", done);
    reportSide();
  };
  window.addEventListener("mousemove", move);
  window.addEventListener("mouseup", done);
});
$splitter.addEventListener("keydown", (event) => {
  if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
  event.stopPropagation();   // the results' arrow navigation must not move the selection meanwhile
  event.preventDefault();
  setSideWidth($side.getBoundingClientRect().width + (event.key === "ArrowRight" ? 16 : -16));
  reportSide();
});
reportSize();

/// What's indexed of each kind under the chosen folders (the home's counts), at most every two seconds while indexing.
let indexedTimer = null;
function loadIndexed() {
  if (indexedTimer) return;
  indexedTimer = setTimeout(async () => {
    indexedTimer = null;
    try {
      const reply = await ask({ op: "summaries" });
      const kinds = {};
      for (const root of reply.roots || []) {
        for (const [kind, count] of Object.entries(root.kinds || {})) kinds[kind] = (kinds[kind] || 0) + count;
      }
      state.indexed = kinds;
      // The index moved since this result list was ranked (a sync, an edit, a new folder): say so instead of redrawing
      // the list under the person's hands. A repeated search or the badge's Refresh starts a new snapshot.
      if (!state.stale && reply.generation != null && state.hasResults && state.matchesGeneration != null
          && reply.generation !== state.matchesGeneration) {
        state.stale = true;
        renderStatus();
      }
      if (!state.query.trim() && !hasTagFilter() && state.info.folders.length) {
        $content.querySelector(".about")?.replaceWith(about());
      }
    } catch {
      // The home goes without the counts.
    }
  }, state.indexed ? 2000 : 0);
}

async function start() {
  const info = await invoke("window_info");
  state.info = { ...state.info, ...info };
  state.app = info.state || {};
  state.tc = info.totalcmd?.path || null;
  state.grouping = info.lookalike?.groups !== false;
  state.groupingEverywhere = info.lookalike?.everywhere === true;
  state.groupDifference = Number(info.lookalike?.difference ?? 6);
  state.videoGrouping = info.lookalike?.videos !== false;
  state.groupVideoDifference = Number(info.lookalike?.videoDifference ?? 22);
  // The index's age grows between events: the status bar's "synced 2 min ago" is redrawn without one.
  setInterval(renderStatus, 30000);
  if (info.search) {
    state.filter = knownFilter(info.search.kind);
    $query.value = info.search.query || "";
    state.query = $query.value;
    $("clear").hidden = !state.query;
  }
  updatePreviewButton();
  if (info.previewWidth) setSideWidth(info.previewWidth);
  render();
  loadIndexed();
  if (state.query) run();
  ask({ op: "prewarm" }).catch(() => {});
  if (info.debugQuery != null) debugSearch(info.debugQuery);
}

// Debug runs (--debug-window): type the query in, and once the results and their pictures are in, report what the
// window shows ("" reports the home).
function debugSearch(query) {
  if (!query) {
    setTimeout(report, 1500);
    return;
  }
  debugPending = true;
  setQuery(query);
}

function report() {
  debugPending = false;
  // With --debug-settings, Settings opens as its button opens it, and Settings reports once its page is up.
  if (state.info.debugSettings) {
    setTimeout(() => $("settings").click(), 500);
    return;
  }
  // --debug-copy: the selected result on the clipboard, as Ctrl+C puts it.
  if (state.info.debugCopy && selectedHit()) {
    invoke("copy_file", { path: selectedHit().path })
      .then(() => "copied", (error) => `not copied: ${error}`)
      .then((copied) => invoke("debug_report", { report: { copied, path: selectedHit()?.path } }));
  }
  // Dev snapshots (window.html?big): the selected result's big preview, as Space shows it.
  if (new URLSearchParams(location.search).has("big")) toggleBig();
  setTimeout(() => {
    const thumbs = [...$content.querySelectorAll(".cell img")];
    const big = $side.querySelector(".frame img, .passage, .code-lines, .audio-moment, .placeholder");
    invoke("debug_report", {
      report: {
        window: true,
        query: $query.value,
        filter: state.filter,
        kinds: [...$kinds.querySelectorAll(".chip")].map((chip) => chip.textContent + (chip.classList.contains("selected") ? " (selected)" : "")),
        results: state.ranked.map((hit) => nameOf(hit.path)),
        weaker: state.weaker.length,
        hidden: state.hidden.length,
        columns: columns(),
        selected: state.selection && nameOf(state.selection),
        thumbnails: `${thumbs.filter((image) => image.complete && image.naturalWidth > 0).length} of ${thumbs.length} drawn`,
        preview: big && {
          what: big.className || big.tagName.toLowerCase(),
          loaded: big.tagName === "IMG" ? big.complete && big.naturalWidth > 0 : null,
          size: big.tagName === "IMG" ? `${big.naturalWidth}x${big.naturalHeight}` : null,
          text: big.tagName === "IMG" ? null : big.textContent.slice(0, 80),
        },
        facts: [...$side.querySelectorAll(".facts .title, .facts .folder, .facts .details, .why .reason span")].map((node) => node.textContent),
        home: $content.querySelector(".home") && [...$content.querySelectorAll(".about .line")].map((line) => line.textContent),
        status: [$("status-line").textContent, $("count").textContent],
      },
    }).catch(() => {});
  }, 1500);
}

const previewHost = {
  note: setNote,
  fail: failed,
  refresh: refreshPicture,
  afterConversion,
  converted: (newHit) => {
    const old = bigOverride?.path ?? bigHit?.path;
    replaceResultPath(old, newHit.path, newHit);
    bigOverride = newHit;
    renderBig();
  },
  undo: undoPicture,
  close: closeBig,
  nameOf,
  sized: rememberSize,
  open: (hit) => { closeBig(); open(hit); },
  renderOf,
  rendered,
  shownAsIs: (hit) => showsAsIs(hit),
};

Peek.init({
  albumFor: (hit) => {
    const group = groupingActive() ? groupOf(hit.path) : null;
    // Only a folded group is an album: its one card stands for the series, so the wheel turns through it. An open
    // group's copies are cards of their own, and the wheel on one of them belongs to the list.
    const album = group && !groupOpen(group) ? group : null;
    return album ? album.map(hitForPath).filter(Boolean) : null;
  },
  video: hoverVideoOn,
  partsOf, partOf, clampPart, partLabel,
  renderOf, rendered, forgetRender,
  caption: (hit, context) => ({
    name: nameOf(hit.path),
    facts: (context.place || context.album ? `${context.place || context.album} · ` : "") + details(hit),
    place: folderOf(hit),
  }),
  fillText: (element, hit, at, text) => fillPassage(element, text, at === partOf(hit) ? foundWords(hit.excerpt) : []),
  scrollRoot: $content,
});

// A right-click inside the player is the long press that pins it, never the file's menu: its own handler stops the
// menu, and the player stays. The peek's own right-click hide is the shared peek's listener.
document.addEventListener("contextmenu", (event) => {
  if (!(event.target instanceof Element) || !event.target.closest(".hover-play")) closeHover(true);
}, true);

start();

// MARK: Tags

/// The tags on the selected file: the exact filters (a click), the person's own (removable), the file's own metadata
/// (read-only), the prompt's suggestions, and the prompt itself. One request per rendered side pane; a late answer for
/// another file is dropped by the token.
function tagsBlock(hit) {
  const box = element("div", "tags");
  const head = element("div", "tags-head");
  head.append(element("span", "tags-title", "Tags"));
  const manage = element("button", "link", "Manage");
  manage.title = "Every tag: filter by it, rename or delete";
  manage.onclick = () => tagBrowser();
  head.append(manage);
  const list = element("div", "tag-list", "Loading…");
  const row = element("div", "tag-add-row");
  const input = element("input", "tag-input");
  input.placeholder = "Add a tag";
  input.setAttribute("list", "tag-suggestions");
  input.setAttribute("aria-label", "Add a tag");
  const add = element("button", "tag-add", "Add");
  const addTargets = () => {
    const count = selectedHits().length;
    return count > 1 ? `${count.toLocaleString()} chosen files` : "this file";
  };
  add.title = `Add the tag to ${addTargets()}`;
  add.setAttribute("aria-label", add.title);
  const apply = async () => {
    const name = input.value.trim();
    if (!name) return;
    await addTagTo(hit.path, name);
    input.value = "";
  };
  add.onclick = apply;
  input.onkeydown = (event) => {
    if (event.key === "Enter") { event.preventDefault(); apply(); }
  };
  row.append(input, add);
  box.append(head, list, row);
  ensureTagDatalist();
  loadTagCounts();

  const token = ++state.sideToken;
  ask({ op: "tags", path: hit.path }).then((reply) => {
    if (token !== state.sideToken || state.selection !== hit.path) return;
    list.replaceChildren();
    for (const tag of reply.tags || []) {
      const wrap = element("span", "tag");
      const fromPerson = tag.source.startsWith("face:");
      const chip = element("button", "tag-chip" + (tag.source === "embedded" ? " embedded" : "")
        + (fromPerson ? " face" : ""), tag.name);
      chip.title = tag.source === "embedded" ? "From the file's metadata"
        : fromPerson ? "From a person" : "Your tag";
      bindFilterTagChip(chip, tag.name);
      const favorite = isFavoriteTag(tag.name);
      const star = element("button", "tag-star" + (favorite ? " on" : ""), favorite ? "\u2605" : "\u2606");
      star.title = favorite ? "Remove from favorites" : "Add to favorites";
      star.onclick = (event) => { event.stopPropagation(); toggleFavoriteTag(tag.name); };
      wrap.append(chip, star);
      // Removing any tag does what it says: a user tag goes, an imported one is muted, and a person's tag is the
      // face correction "not this person". Nothing is blocked and no one has to find another window.
      const remove = element("button", "tag-remove", "Remove");
      const removeCount = selectedHits().length;
      remove.title = (fromPerson ? "This photo is not this person"
        : tag.source === "embedded" ? "Remove it from DigUp Plus; the file's metadata is unchanged"
        : "Remove this tag from the file") + (removeCount > 1 ? ` (${removeCount.toLocaleString()} chosen files)` : "");
      remove.onclick = () => removeTagFrom(hit.path, tag.name);
      wrap.append(remove);
      list.append(wrap);
    }
    if (!(reply.tags || []).length) list.append(element("span", "tag-empty", "No tags yet"));
    const onFile = new Set((reply.tags || []).map((tag) => tag.name.toLowerCase()));
    const favorites = [...state.favoriteTags].filter((name) => !onFile.has(name.toLowerCase()));
    const recent = state.recentTags.filter((name) => !onFile.has(name.toLowerCase())
      && !favorites.some((favorite) => sameTagName(favorite, name)));
    const shortcut = (title, names) => {
      if (!names.length) return;
      const line = element("div", "tag-shortcut-row");
      line.append(element("span", "tag-shortcut-title", title));
      for (const name of names) {
        const chip = element("button", "tag-chip shortcut", name);
        chip.title = "Include this tag; Alt excludes, Shift adds (OR); double-click shows only it";
        bindFilterTagChip(chip, name);
        const plus = element("button", "tag-add-one", "+");
        plus.title = `Add ${name} to ${addTargets()}`;
        plus.setAttribute("aria-label", plus.title);
        plus.onclick = (event) => { event.stopPropagation(); addTagTo(hit.path, name); };
        line.append(chip, plus);
      }
      box.append(line);
    };
    shortcut("Favorites", favorites);
    shortcut("Recent", recent);
    const suggested = (reply.suggested || []).filter((name) => !(reply.tags || []).some((tag) => tag.name === name));
    if (suggested.length) {
      const line = element("div", "tag-suggested");
      line.append(element("span", "tag-suggested-title", "From the prompt"));
      for (const name of suggested) {
        const chip = element("button", "tag-chip suggested", name);
        chip.title = "Include this tag; Alt excludes, Shift adds (OR); double-click shows only it";
        bindFilterTagChip(chip, name);
        const add = element("button", "tag-add-one", "+");
        add.title = `Add ${name} to ${addTargets()}`;
        add.setAttribute("aria-label", add.title);
        add.onclick = (event) => { event.stopPropagation(); addTagTo(hit.path, name); };
        const dismiss = element("button", "tag-remove", "\u00d7");
        dismiss.title = "Not this suggestion";
        dismiss.onclick = async (event) => {
          event.stopPropagation();
          try {
            await invoke("file_operation", { request: { kind: "tags", action: "mute_suggestion",
              items: [{ path: hit.path, term: name }] } });
            renderSide();
          } catch (error) { failed(error); }
        };
        line.append(chip, add, dismiss);
      }
      box.append(line);
    }
    if (reply.ai && reply.ai.positive) {
      const details = element("details", "ai-prompt");
      details.append(element("summary", "", "AI prompt (" + (reply.ai.source || "generated") + ")"));
      details.append(element("div", "ai-prompt-text", reply.ai.positive));
      if (reply.ai.negative) details.append(element("div", "ai-prompt-text negative", "Negative: " + reply.ai.negative));
      if (reply.ai.params) details.append(element("div", "ai-prompt-text params", reply.ai.params));
      box.append(details);
    }
  }).catch(() => { list.replaceChildren(element("span", "tag-empty", "Tags are unavailable")); });
  return box;
}

function ensureTagDatalist() {
  if (document.getElementById("tag-suggestions")) return;
  const list = element("datalist");
  list.id = "tag-suggestions";
  document.body.append(list);
}

function loadTagCounts(force = false) {
  if (state.tagCounts && !force) { fillTagDatalist(); return; }
  if (tagCountsPending && !force) return;
  tagCountsPending = true;
  ask({ op: "tag_counts" }).then((reply) => {
    state.tagCounts = reply.tags || [];
    fillTagDatalist();
    if (state.tagTerms.length) renderExpr();
    if (tagToken() && document.activeElement === $query) showTagSuggestions(tagToken());
  }).catch(() => {}).finally(() => { tagCountsPending = false; });
}

/// The collection count of a tag term, resolving a unique `/Name` suffix the way the backend does; null until the
/// tag list has loaded, 0 for a tag that is no longer in the collection.
function tagFileCount(name) {
  if (!state.tagCounts) return null;
  const lower = name.toLowerCase();
  const exact = state.tagCounts.find((tag) => tag.name.toLowerCase() === lower);
  if (exact) return exact.count;
  const suffix = "/" + lower;
  const matches = state.tagCounts.filter((tag) => tag.name.toLowerCase().endsWith(suffix));
  return matches.length === 1 ? matches[0].count : 0;
}

function fillTagDatalist() {
  const list = document.getElementById("tag-suggestions");
  if (!list) return;
  list.replaceChildren();
  const seen = new Set();
  const add = (name, label) => {
    const key = name.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    const option = element("option");
    option.value = name;
    option.label = label;
    list.append(option);
  };
  for (const name of state.favoriteTags) add(name, "favorite");
  for (const name of state.recentTags) add(name, "recent");
  for (const tag of state.tagCounts || []) add(tag.name, String(tag.count));
}

/// Tag actions in the side pane follow the selection, as Delete does: the ticked files when there are any, otherwise
/// the file the pane shows. A "+" beside Recent used to add to the cursor alone while 98 files were ticked.
function tagTargets(path) {
  const chosen = selectedHits();
  return chosen.length ? chosen.map((hit) => hit.path) : [path];
}

async function addTagTo(path, name) {
  const paths = tagTargets(path);
  try {
    await invoke("file_operation", { request: { kind: "tags",
      items: paths.map((target) => ({ path: target, add: [name] })) } });
    rememberTag(name);
    state.tagCounts = null;
    loadTagCounts(true);
    const many = paths.length > 1 ? ` to ${paths.length.toLocaleString()} files` : "";
    if (/^people\//i.test(name.trim())) {
      setNote(`Tag added${many}. This is a tag only: the person's Photos come from faces, so it adds no face.`);
    } else if (many) setNote(`Tag added${many}`);
    // A tag edit only changes the list when that name is in the tag expression (any operator changes its membership):
    // then rerun the same query, which keeps the cursor and scroll. Any other tag leaves the ranking as it was.
    if (tagInExpression(name)) run(true); else renderSide();
  } catch (error) {
    failed(error);
  }
}

async function removeTagFrom(path, name) {
  const paths = tagTargets(path);
  try {
    await invoke("file_operation", { request: { kind: "tags",
      items: paths.map((target) => ({ path: target, remove: [name] })) } });
    state.tagCounts = null;
    loadTagCounts(true);
    if (paths.length > 1) setNote(`Tag removed from ${paths.length.toLocaleString()} files`);
    if (tagInExpression(name)) run(true); else renderSide();
  } catch (error) {
    failed(error);
  }
}

async function tagSelected(mode = "add") {
  const chosen = selectedHits();
  if (!chosen.length) return;
  const box = element("div", "modal-box");
  box.append(element("h2", "", (mode === "remove" ? "Untag " : "Tag ") + countOf(chosen.length, "file")));
  const input = element("input", "tag-input");
  input.placeholder = "Tag name";
  input.setAttribute("list", "tag-suggestions");
  input.setAttribute("aria-label", "Tag name");
  ensureTagDatalist();
  loadTagCounts();
  box.append(input);
  const actions = element("div", "modal-actions");
  const cancel = element("button", "", "Cancel");
  cancel.onclick = hideModal;
  const go = element("button", "primary", mode === "remove" ? "Remove Tag" : "Add Tag");
  go.onclick = async () => {
    const name = input.value.trim();
    if (!name) { input.focus(); return; }
    try {
      await invoke("file_operation", {
        request: { kind: "tags", items: chosen.map((hit) => mode === "remove"
          ? { path: hit.path, remove: [name] } : { path: hit.path, add: [name] }) },
      });
      if (mode !== "remove") rememberTag(name);
      hideModal();
      state.tagCounts = null;
      loadTagCounts(true);
      if (mode !== "remove" && /^people\//i.test(name)) {
        setNote("Tag added. This is a tag only: the person's Photos come from faces, so it adds no faces.");
      }
      if (tagInExpression(name)) run(true); else renderSide();
    } catch (error) {
      failed(error);
    }
  };
  input.onkeydown = (event) => { if (event.key === "Enter") { event.preventDefault(); go.onclick(); } };
  actions.append(cancel, go);
  box.append(actions);
  showModal(box);
  input.focus();
}

/// Every tag in the connected collection, in the right column instead of a sheet over the results: search, tree,
/// counts and sources, and a row that both filters and holds the edit actions. A click adds the tag to the filter (a
/// second click takes it out); Rename and Delete live in the row's ⋯ menu.
function tagBrowser() {
  return openTagBrowser("tags");
}

/// The tag browser in the right column. "tags" is the explicit browser (Manage, More → Tags…, + Tags…): it stays
/// until Back/Esc. "auto" is the default column when no preview exists; opening a preview returns to it, while a
/// mousedown in the panel pins it as explicit so clicking several tags keeps it open.
async function openTagBrowser(mode = "tags") {
  const sideMode = mode === "auto" ? "auto" : "tags";
  if (sideMode === "tags" && state.sideMode === "tags" && $side.querySelector(".tag-browser")) {
    if (!state.showsPreview) state.showsPreview = true;
    updatePreviewButton();
    $side.hidden = false;
    $splitter.hidden = false;
    $side.querySelector(".tag-input")?.focus();
    return;
  }
  if (sideMode === "auto" && state.sideMode === "auto" && $side.querySelector(".tag-browser")) {
    $side.hidden = !state.showsPreview;
    $splitter.hidden = $side.hidden;
    return;
  }
  state.sideMode = sideMode;
  if (sideMode === "tags" && !state.showsPreview) state.showsPreview = true;
  updatePreviewButton();
  stopPlaying();
  const token = ++state.browserToken;
  let tags = [];
  try {
    tags = (await ask({ op: "tag_counts" })).tags || [];
  } catch (error) {
    state.sideMode = "preview";   // the preview keeps its pane if the counts can't come in
    updatePreviewButton();
    failed(error);
    return;
  }
  if (token !== state.browserToken || state.sideMode !== sideMode) return;
  const box = element("div", "tag-browser");
  box.setAttribute("role", "region");
  box.setAttribute("aria-label", "All tags");
  box.addEventListener("mousedown", pinAutoSide);
  box.addEventListener("focusin", pinAutoSide);
  const head = element("div", "tag-browser-head");
  head.append(element("h2", "", "Tags"));
  const backText = previewAvailable() ? "Back to preview" : "Hide tags";
  const back = element("button", "link tag-close", backText);
  back.title = "Close the tag browser (Esc)";
  back.onclick = () => closeTagBrowser();
  head.append(back);
  box.append(head);
  const hint = element("div", "tag-browser-hint", "Click = include \u00b7 Alt = exclude \u00b7 Shift = OR");
  hint.title = "Counts are for the whole collection; the expression row shows what the filter finds";
  box.append(hint);
  const search = element("input", "tag-input");
  search.placeholder = "Filter tags";
  search.setAttribute("aria-label", "Filter tags");
  let fillTimer = null;
  search.oninput = () => { clearTimeout(fillTimer); fillTimer = setTimeout(fill, 120); };
  box.append(search);
  const list = element("div", "tag-manager-list");
  const collapsed = new Set();
  let lastDelete = null;
  const fill = () => {
    if (!list.isConnected) return;
    list.replaceChildren();
    if (!tags.length) list.append(element("div", "tag-empty", "No tags yet"));
    const query = search.value.trim().toLowerCase();
    const visible = query ? tags.filter((tag) => tag.name.toLowerCase().includes(query)) : tags;
    if (!visible.length && tags.length) list.append(element("div", "tag-empty", "No tags match"));
    const ordered = [...visible].sort((left, right) => left.name.localeCompare(right.name));
    // Opening and short filters draw a bounded list; a narrower query shows every match.
    const limit = query.length >= 2 ? ordered.length : Math.min(ordered.length, 300);
    const shown = ordered.slice(0, limit);
    const tagNames = new Set(visible.map((tag) => tag.name.toLowerCase()));
    const seen = new Set();
    // A path is a tree: `People/Helena` sits under a People heading, and a heading collapses its branch.
    const hidden = (name) => {
      const parts = name.split("/").filter(Boolean);
      let prefix = "";
      for (let i = 0; i < parts.length - 1; i++) {
        prefix = prefix ? prefix + "/" + parts[i] : parts[i];
        if (collapsed.has(prefix)) return true;
      }
      return false;
    };
    for (const tag of shown) {
      const parts = tag.name.split("/").filter(Boolean);
      for (let i = 0; i < parts.length - 1; i++) {
        const prefix = parts.slice(0, i + 1).join("/");
        if (tagNames.has(prefix.toLowerCase()) || seen.has(prefix) || hidden(prefix)) continue;
        seen.add(prefix);
        const heading = element("div", "tag-manager-row tag-manager-heading");
        heading.style.paddingLeft = `${i * 16}px`;
        const toggle = element("button", "tag-toggle", collapsed.has(prefix) ? "\u25B8" : "\u25BE");
        toggle.onclick = () => {
          if (collapsed.has(prefix)) collapsed.delete(prefix); else collapsed.add(prefix);
          fill();
        };
        heading.append(toggle, element("span", "tag-manager-name", parts[i]));
        list.append(heading);
      }
      if (hidden(tag.name)) continue;
      const row = element("div", "tag-manager-row");
      row.style.paddingLeft = `${Math.max(0, parts.length - 1) * 16}px`;
      const favorite = isFavoriteTag(tag.name);
      const star = element("button", "tag-star" + (favorite ? " on" : ""), favorite ? "\u2605" : "\u2606");
      star.title = favorite ? "Remove from favorites" : "Add to favorites";
      star.onclick = () => { toggleFavoriteTag(tag.name); fill(); };
      // A face source is one person: two people called Sam share the tag, and the line says so by counting sources,
      // not files (D2: the tag is a label, the People window tells the persons apart).
      const faceSources = Object.entries(tag.sources || {}).filter(([source]) => source.startsWith("face:"));
      const faceFiles = faceSources.reduce((sum, [, count]) => sum + count, 0);
      const sourceParts = [];
      if (faceSources.length) {
        sourceParts.push(`${faceSources.length} ${faceSources.length === 1 ? "person" : "people"}, ${faceFiles} photos`);
      }
      for (const [source, count] of Object.entries(tag.sources || {})) {
        if (source === "embedded") sourceParts.push(`${count} from files`);
        else if (!source.startsWith("face:")) sourceParts.push(`${count} yours`);
      }
      const sourceText = sourceParts.join(" · ");
      const name = element("button", "tag-manager-name", tag.name);
      name.type = "button";
      const text = element("div", "tag-manager-text");
      text.append(name, element("div", "tag-manager-sources", sourceText));
      const count = element("span", "tag-manager-count", String(tag.count));
      count.title = `${tag.count.toLocaleString()} ${tag.count === 1 ? "file" : "files"} in the collection`;
      const badge = element("span", "tag-op-badge");
      badge.hidden = true;
      const exclude = element("button", "tag-row-op", "\u2212");
      exclude.type = "button";
      exclude.title = "Exclude this tag (\u2212)";
      exclude.setAttribute("aria-label", `Exclude tag ${tag.name}`);
      const union = element("button", "tag-row-op", "+");
      union.type = "button";
      union.title = "Add with OR (+)";
      union.setAttribute("aria-label", `Union with tag ${tag.name}`);
      const rename = element("button", "link", "Rename");
      const remove = element("button", "link danger", "Delete");
      rename.onclick = () => {
        const input = element("input", "tag-input");
        input.value = tag.name;
        const save = element("button", "tag-add", "Save");
        const cancel = element("button", "link", "Cancel");
        const commit = async () => {
          const to = input.value.trim();
          if (!to || to === tag.name) { fill(); return; }
          const target = tags.find((other) => sameTagName(other.name, to) && !sameTagName(other.name, tag.name));
          if (target && !window.confirm(`Merge "${tag.name}" into "${target.name}" (${target.count} files)?`)) return;
          try {
            await invoke("file_operation", { request: { kind: "tags", action: "rename", from: tag.name, to } });
            lastDelete = null;
            state.tagTerms = state.tagTerms.map((term) =>
              sameTagName(term.name, tag.name) ? { ...term, name: to } : term);
            normalizeTagTerms();
            state.favoriteTags = new Set([...state.favoriteTags].map((name) =>
              sameTagName(name, tag.name) ? to : name));
            state.recentTags = state.recentTags.map((name) => sameTagName(name, tag.name) ? to : name);
            saveTagPreferences();
            // A rename changes no file's membership: the list stays exactly as it is, and the expression term keeps
            // its operator under the new name. Only the key has to follow, so a later rerun still keeps the cursor.
            state.searchKey = currentSearchKey();
            state.tagCounts = null;
            loadTagCounts(true);
            tags = (await ask({ op: "tag_counts" })).tags || [];
            fill();
            renderBar();
            renderSide();
          } catch (error) { failed(error); }
        };
        save.onclick = commit;
        input.onkeydown = (event) => { if (event.key === "Enter") { event.preventDefault(); commit(); } };
        cancel.onclick = fill;
        row.replaceChildren(input, save, cancel);
        input.focus();
      };
      remove.onclick = async () => {
        const sources = Object.keys(tag.sources || {});
        const note = sources.some((source) => source.startsWith("face:"))
          ? " The people it names stay; their tag goes off."
          : sources.includes("embedded") ? " The files' metadata is unchanged; the tag stays hidden." : "";
        if (!window.confirm(`Delete the tag "${tag.name}" from every file?${note}`)) return;
        try {
          await invoke("file_operation", { request: { kind: "tags", action: "delete", name: tag.name } });
          // Deleting from the browser is explicit: the tag's terms leave the expression too (Undo puts them back at
          // their old places). A tag that disappears from outside keeps its term with a count of 0 instead.
          const removedTerms = [];
          state.tagTerms.forEach((term, index) => {
            if (sameTagName(term.name, tag.name)) removedTerms.push({ index, term: { ...term } });
          });
          const wasActive = removedTerms.length > 0;
          lastDelete = wasActive ? { name: tag.name, terms: removedTerms } : null;
          if (wasActive) {
            state.tagTerms = state.tagTerms.filter((term) => !sameTagName(term.name, tag.name));
            normalizeTagTerms();
          }
          state.favoriteTags = new Set([...state.favoriteTags].filter((name) => !sameTagName(name, tag.name)));
          state.recentTags = state.recentTags.filter((name) => !sameTagName(name, tag.name));
          saveTagPreferences();
          state.tagCounts = null;
          loadTagCounts(true);
          tags = (await ask({ op: "tag_counts" })).tags || [];
          fill();
          renderBar();
          // Deleting the tag the list is filtered by is a new filter, so it needs a search (its first page, not the
          // whole loaded list). Any other tag's deletion changes nothing in the ranking.
          if (wasActive) run(true); else renderSide();
        } catch (error) { failed(error); }
      };
      const more = element("button", "tag-more", "\u22EF");
      more.title = "Rename or delete";
      more.setAttribute("aria-label", `Rename or delete ${tag.name}`);
      more.onmousedown = (event) => event.preventDefault();
      more.onclick = (event) => {
        event.stopPropagation();
        const rect = more.getBoundingClientRect();
        showMenu(Math.min(innerWidth - 190, rect.right - 190), rect.bottom + 2,
                 [["Only this tag", () => { onlyTag(tag.name); fill(); }],
                  ["Exclude", () => { toggleTagTerm(tag.name, "not"); paint(); }],
                  ["Add (OR)", () => { toggleTagTerm(tag.name, "or"); paint(); }],
                  null,
                  ["Rename\u2026", () => rename.click()], ["Delete\u2026", () => remove.click()]]);
      };
      // The row (and its name button) toggles the include term; Alt excludes and Shift adds (OR), and the visible
      // buttons do the same for a pointer without modifiers. The star and ⋯ keep their own actions.
      const termsHere = () => state.tagTerms.filter((term) => sameTagName(term.name, tag.name));
      const paint = () => {
        const mine = termsHere();
        const on = mine.length > 0;
        row.classList.toggle("active", on);
        name.setAttribute("aria-pressed", String(on));
        badge.textContent = mine.map((term) => TAG_OP_GLYPH[term.op]).join("");
        badge.hidden = !on;
        badge.title = mine.map((term) => `${TAG_OP_WORD[term.op].toLowerCase()} ${term.name}`).join(", ");
      };
      paint();
      name.title = "Include this tag (\u2229); a second click takes it out";
      const toggleFromEvent = (event) => {
        const op = event.altKey ? "not" : event.shiftKey ? "or" : "and";
        toggleTagTerm(tag.name, op);
        paint();
      };
      name.onclick = (event) => { event.stopPropagation(); toggleFromEvent(event); };
      row.onclick = (event) => {
        if (event.target.closest("button, input")) return;
        toggleFromEvent(event);
      };
      exclude.onclick = (event) => { event.stopPropagation(); toggleTagTerm(tag.name, "not"); paint(); };
      union.onclick = (event) => { event.stopPropagation(); toggleTagTerm(tag.name, "or"); paint(); };
      row.append(star, text, exclude, union, badge, count, more);
      list.append(row);
    }
    if (ordered.length > limit) {
      list.append(element("div", "tag-empty", `${(ordered.length - limit).toLocaleString()} more \u2014 type to narrow`));
    }
  };
  const actions = element("div", "modal-actions");
  const undo = element("button", "link", "Undo");
  undo.title = "Undo the last rename or delete";
  undo.onclick = async () => {
    try {
      const reply = await invoke("file_operation", { request: { kind: "tags", action: "undo" } });
      if (!reply.undone) return;
      // A rename is undone as the same membership under the old name: move an active filter with it instead of
      // searching again (which would ask for every loaded row). A deleted tag was already taken out of the filter.
      const parts = String(reply.undone).split("→").map((part) => part.trim());
      let restoredTerms = false;
      if (parts.length === 2 && parts[0] && parts[1]) {
        const [from, to] = parts;
        lastDelete = null;
        state.tagTerms = state.tagTerms.map((term) => sameTagName(term.name, to) ? { ...term, name: from } : term);
        normalizeTagTerms();
        state.favoriteTags = new Set([...state.favoriteTags].map((name) => sameTagName(name, to) ? from : name));
        state.recentTags = state.recentTags.map((name) => sameTagName(name, to) ? from : name);
        saveTagPreferences();
        state.searchKey = currentSearchKey();
      } else if (lastDelete && String(reply.undone).trim() === lastDelete.name) {
        for (const { index, term } of lastDelete.terms) {
          state.tagTerms.splice(Math.min(index, state.tagTerms.length), 0, term);
        }
        normalizeTagTerms();
        restoredTerms = lastDelete.terms.length > 0;
        lastDelete = null;
      }
      state.tagCounts = null;
      loadTagCounts(true);
      tags = (await ask({ op: "tag_counts" })).tags || [];
      fill();
      renderBar();
      if (restoredTerms) run(true); else renderSide();
    } catch (error) { failed(error); }
  };
  const close = element("button", "primary tag-close", backText);
  close.onclick = () => closeTagBrowser();
  actions.append(undo, close);
  box.append(list, actions);
  $side.replaceChildren(box);
  $side.hidden = !state.showsPreview;
  $splitter.hidden = $side.hidden;
  refreshTagBrowser = fill;
  fill();
  // The automatic panel on the start screen must not take the keyboard: typing belongs in the search field only
  // after a click/Tab. Explicit openings (Manage, More → Tags…, + Tags…) focus the tag filter.
  if (sideMode === "tags" && state.showsPreview) search.focus();
}

/// Back from the tag browser to the selected file's preview; Esc does the same. With no preview to go back to the
/// side column is hidden instead (the eye/toggle button shows it again).
function closeTagBrowser() {
  if (state.sideMode !== "tags" && state.sideMode !== "auto") return;
  state.sideMode = "preview";
  refreshTagBrowser = null;
  if (!previewAvailable()) state.showsPreview = false;
  updatePreviewButton();
  renderSide();
  // The panel that had the keyboard is gone: give it back to the preview's Manage link, or the search field.
  const manage = $side.querySelector(".tags-head .link");
  if (manage) manage.focus();
  else $query.focus();
}

/// The tags a person uses most: favorites are chosen explicitly, recent ones move to the front when used. They are a
/// window preference, like the frame folder, not index data.
function loadTagPreference(key) {
  try {
    const value = JSON.parse(localStorage.getItem(key) || "[]");
    return Array.isArray(value) ? value.filter((name) => typeof name === "string" && name.trim()) : [];
  } catch {
    return [];
  }
}

function saveTagPreferences() {
  localStorage.setItem("favoriteTags", JSON.stringify([...state.favoriteTags]));
  localStorage.setItem("recentTags", JSON.stringify(state.recentTags));
}

function sameTagName(left, right) {
  return left.toLowerCase() === right.toLowerCase();
}

function isFavoriteTag(name) {
  return [...state.favoriteTags].some((tag) => sameTagName(tag, name));
}

function toggleFavoriteTag(name) {
  if (isFavoriteTag(name)) state.favoriteTags = new Set([...state.favoriteTags].filter((tag) => !sameTagName(tag, name)));
  else state.favoriteTags.add(name);
  saveTagPreferences();
  fillTagDatalist();
  renderSide();
}

function rememberTag(name) {
  const clean = name.trim();
  if (!clean) return;
  state.recentTags = [clean, ...state.recentTags.filter((tag) => !sameTagName(tag, clean))].slice(0, 16);
  saveTagPreferences();
  fillTagDatalist();
}
