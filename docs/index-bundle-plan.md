# Index bundle, thumbnails and frozen results

Status: agreed 2026-12-06. Phase 1 (bundle integrity), the manifest and high-confidence bind of Phase 2, Phase 3
(stored 512 px copies: the real 4,208-image index has 4,203; `digup thumbs` fills an old one; five corrupt JPEGs
remain), Phase 4 (frozen list, global groups, the 27% series preset and the stale badge) and connected-only ranking
(the search service sets `IndexStore.scope`) are done, as are skipped subfolders in that scope. Phase 5's dead-preview
retry, decode caps and inline large previews are in; segment thumbnails stay on demand (decided 2026-12-06).
Remaining: relative-path/root-table storage, the 300k question (measured on the real index and a Youtube import
instead) and cleanup. This file is the source of truth.

## Goal

A collection is a set of roots (photos, videos, documents, each with its rules) and **one portable
index bundle** that can live anywhere and travel with the collection. The person chooses the roots and
the bundle by hand; the app compares the bundle with the roots and binds them without re-reading files.
A search result is a snapshot: it does not regroup or redraw itself while the person works.

Target scale: hundreds of thousands of images, external HDDs, a collection whose index is disconnected
and reconnected with a different drive letter.

## Decisions

- Collection identity: `collectionId` in a bundle manifest, plus relative paths. A volume serial is
  never identity and never triggers a remap.
- A missing root is "not connected", not an unknown collection. The other roots stay searchable.
- Bundle location is free: beside the portable app by default, on the collection's drive, or a chosen
  folder. Manual folder and bundle selection; no automatic discovery.
- Moving a collection and its bundle to another disk does not rescan. Moving only the collection asks
  to bind/Re-pick and reuses the vectors, tags, faces and thumbnails.
- Tags, faces and thumbnails live in the bundle. `Move Index` and `Re-pick` must keep all three.
- Grid thumbnails are precomputed: 512 px on the long side, stored in `index.sqlite`, never worse than
  the current 240 x devicePixelRatio request. A larger grid/DPR may need 640. The indexer writes them for
  pictures it reads; `digup thumbs` fills an index made before schema 19 (or never viewed), and a picture
  still without one is rendered once on view and stored.
- The window asks for one cell at a time and paints it as it arrives (two renders at a time). A whole-page
  batch reply cannot paint anything until its slowest picture, so there is no batch in the display; the
  stored copy, not the original, is what `render` returns for any request at or below 512 px.
- Images and screenshots get a file thumbnail. Video frames and PDF pages are query-dependent, but the
  index already extracts them for vectors; store 512 px thumbnails for those extracted `frame` and
  `page_image` segments, keyed by `(file_id, loc)`. If the pipeline cannot hand the pixels at that
  point, fall back to one poster/first page plus an on-demand matched frame/page.
- Large previews (hover, full screen) are rendered on demand and never cached between sessions. The grid
  itself asks the index for its stored 512 px copy. Large renders still use the session `previews` folder
  (deleted at helper start) with its 512-file LRU; moving them to a small RAM-only budget, with no temp
  cache, is Phase 5.
- Results are frozen after a search. Background indexing, face scanning, tag changes and new files do
  not regroup, reorder or redraw the list. A new query, repeated Enter, a filter/sort/group change or
  Refresh starts a new snapshot; an edit/delete/move updates only the affected rows. A stale badge is
  enough for background changes.
- Look-alike groups: **6%** is exact duplicates; **27%** is a series — the same subject and scene with small
  differences, a restyle/edit of one picture, or the same picture with crops, resizes or added text; around
  **30%** unrelated pictures with a similar silhouette start joining. On the real 11k index **33%** made a
  168-picture group and **34.5%** a 562-picture one (drawings and portraits mixed with full-length photos),
  so the preset is **27%** (largest group 5 there); a stored 30–35 is rewritten to 27 by `Settings::load` and saved
  once, so the field shows what is stored rather than a substituted value. The helper groups the whole
  connected collection; if one member is in the result, the whole group is part of it, the group is one result
  collapsed to its best-ranked member, and expanding is an explicit, local action. No `matches`/`copies` split
  in the UI. No group-size limit is needed at 27%.
- Only one bundle is active. Cross-bundle search/merge is a later, optional layer; `collectionId` and
  `rootId` must be carried in the data so it does not require reindexing or new thumbnails.
- Search uses only the connected/active bundle. Disconnected rows are not ranked, not filtered after
  ranking as today.

## Current code and gaps (checked 2026-12-06)

- `shell/src-tauri/src/index_folder.rs`: `DATA_FILES` copies `index.sqlite`, `code.sqlite`, `costs.json`,
  `stopped-file.json`, `faces.sqlite` (+ WAL/SHM) and `manifest.json`; `previews` is deleted and remade.
- `Sources/digup/Repoint.swift`: `digup repick` rewrites both `IndexStore` and `FaceStore` (faces, labels,
  rejections, scan rows and the content map follow the folder).
- `Sources/DigUpKit/IndexStore.swift`: rows use absolute `files.path`; `repoint` validates the target
  and preserves vectors. There is no root table or relative path yet; auto-bind covers the moved case.
- `Sources/digup/SearchService.swift`: the store's `scope` is the chosen folders that are there and readable now, so a
  disconnected root is neither ranked nor counted (`Searcher` reads the scope when it loads the files); the hits are
  still filtered by `FolderSelection.isSearched`/`fileExists` for the per-folder `skipped` list and a file that left.
  An index containing disconnected volumes no longer ranks them.
- `docs/per-folder-rules-plan.md` records the earlier decisions: no volume-serial remap, Re-pick is
  manual, portable/per-folder indexes (#195) were deferred.
- Current real index (read-only inspection): 6,087 files, 4,208 images, 148 videos, 105 PDFs; 4,203 stored
  image thumbnails (5 corrupt JPEGs remain), 93 stored video-frame/PDF-page thumbnails; `previews` at its
  512-file cap. Video+PDF are 4.2% of files but 50.7% of bytes; their segment thumbnails would be
  ~340-680 MB at 20-40 KB each.

## Phases

### Phase 1 - bundle integrity and manual binding (started)

- `Move Index Folder` copies `faces.sqlite` (+ WAL/SHM) too, and cleans the old copy.
- `digup repick` applies the same path rewrite to `IndexStore` and `FaceStore`; faces, labels,
  rejections, scan rows and the content map follow the folder. A changed file's scan row is marked for
  rescan; a matched file keeps its vectors/faces.
- No manifest/relative paths yet: this phase closes the data-loss hole before the bundle work.
- Exit tests: Move Index keeps People data; Re-pick keeps faces/labels/rejections/scan rows; a wrong
  target still refuses; Rust `index_folder` tests cover the faces file.

### Phase 2 - manifest, roots and relative paths (manifest and bind done)

- Bundle manifest: `collectionId`, roots (`rootId`, relative path, rules), feature flags, model
  fingerprint, schema. The helper writes `manifest.json` with the bundle's own roots and a stable
  `collectionId`; `Move Index` carries it; `Use Index` compares it with the chosen folders.
  When a root's chosen folder has ≥90% of its rows at the same relative paths with the same size/date,
  the shell binds it through `repick` (index and faces) before switching; the threshold is deliberately
  conservative. Missing roots do not block the others. Relative paths and a root table remain.
- Index schema: roots table and root-relative file paths (or root id + relative), migration from
  absolute paths.
- Bind on manual index/folder choice: compare by `collectionId`, else relative paths + size/mtime;
  update the root prefix in index, faces and thumbnails without reading files.
- Move/Use/Re-pick include the whole bundle.
- Exit tests: move collection+bundle to another disk/letter with no rescan; move only the folder and
  bind; missing video root leaves the collection recognized; read-only media has a defined path.

### Phase 3 - thumbnails (done for images; video/PDF segments now stored too)

- `thumbnails` in `index.sqlite` (schema 19) for images/screenshots: the indexer writes a 512 px
  JPEG from the prepared picture; an older index fills it on the first `thumbs` request and keeps it.
- `segment_thumbnails` (schema 20) for the extracted video frames and PDF page images, keyed by
  `(file, loc)`; the indexer writes them from the already extracted frame/page, an older index fills
  them on the first `segment_thumbs` request. Video/PDF hits at a page/frame now use this grid
  thumbnail, not a fresh render.
- **Display is per cell and progressive (2026-12-06, final):** a batched reply cannot paint anything until
  its slowest picture, so the window never waited for a page. Each cell asks `render`; `render` reads the
  stored 512 px copy from the index for any request at or below 512 px (grid, panel, side pane), writes it
  as a small `previews` file and returns that. Only a picture the index has no copy of reads the original,
  renders once at 512 px, and stores it. `previews` stays a 512-file session folder; the page's URL cache
  retries a URL whose file was deleted, so a repeated search can never leave a broken icon for a picture
  that exists. The side pane uses the same call and falls back to the kind's icon, never a blank frame. The
  visible cells are asked for at once after a render, not only in `requestAnimationFrame`: a background or
  not-yet-painted web view can defer that frame, which left a repeated query's previews blank until a scroll.
- Measured on the real 4,207-image index: a stored picture renders in **33 ms** (4 ms on the second ask)
  against 81 ms for a picture that had to be read and stored once; the stored row count grew by one. The
  stored pictures no longer touch the collection disk. The `thumbs` batch/lane stays in the helper for a
  future streaming API but the window does not call it.
- Backfill: a picture still without a copy is read once on view, rendered at 512 px and stored. The real
  index had only 598 copies (the earlier batch test); `digup thumbs --index <folder> [--limit N]
  [--threads N]` filled the remaining 3,605 in **103 s** (4 threads), leaving **4,203 of 4,208**; five
  corrupt JPEGs cannot be decoded by either code path and show their kind's icon. `digup thumbs` is the
  tool for an index made before schema 19 or imported without its copies; the app still fills a missing
  one on view.
- The 512 px copies live in `index.sqlite`, so `Move Index`/Re-pick carry them.
- Exit tests: scrolling reads only thumbnails; HDD bytes/page measured; quality not worse; video/PDF
  grid has no original reads after its segment is stored. Measured on the real index: 4,208 images,
  4,512 extracted frames, 12,506 page images.

### Phase 4 - frozen results and groups (freeze done)

- The displayed list is a snapshot: a later page (`Show more`, scroll, the hidden tail) is appended, never
  regrouped and never redrawn from the top. Confirmed live on the 4,107-image index: loading a page kept
  the first cell's DOM node, the first 120 paths, the groups and `groupToken` exactly as they were.
- Grouping belongs to the search that started it. A reply which finds the same folds only updates the line,
  so `refreshGroups` no longer rebuilds the cells on every answer. There is no background retry loop: an
  old index's missing fingerprints show as "N without a fingerprint" and a "Group the rest" button
  finishes them when the person asks, instead of folding rows under them every 350 ms (up to 40 times).
- Group ids are the ranking-order head path; the group is one result, collapsed by default, expanded only
  by G/the badge/Expand all. A filter/sort/group change, a new or repeated search, and Refresh start a new
  snapshot; an edit/delete/move touches only its rows.
- **Global groups (2026-12-06):** the helper groups the whole connected collection (`visual_groups` with
  `all`, cached by difference and index generation, so every search reuses it) and returns each group's
  members as hit rows from the index. The window puts the best-ranked member in the result as the head
  and keeps every other member in the same entry, including pictures the query did not rank; they are one
  result, folded by default, and their reason is "Looks like another result". The line counts only the
  groups with a member on screen. Select All and a batch operation on the group include those extras.
  A later page that contains a member adds no duplicate: the group already has it.
- The difference measured on the real 11,005-picture index (Youtube included; 0.86–1.39 s a pass): **6%** — 223
  groups / 460 pictures / largest 3; **27%** — 307 / 654 / **5**; **30%** — 367 / 813 / 8; **33%** — 432 / 1244 /
  **168**; **34.5%** — 569 / 1983 / **562**. The earlier 136 / 334 at 34.5% on 4.2k was a smaller but equally loose
  sample. The cache makes the whole-collection grouping a one-off per difference/index generation; at 27% its
  largest group is 5, so no size limit is wanted.
- **Connected-only ranking (2026-12-06):** the search service sets `IndexStore.scope` to the chosen folders that
  are there and readable, before the `Searcher` loads its files, and again from the `folders` op (with a reload).
  A disconnected root is not ranked and its rows are not in `total`/`kind_totals`; the hit filter remains only for
  the per-folder `skipped` subfolders and a file that left. The global groups use the connected roots only: an
  existence check over 11k pictures took 5.4 s on the HDD, so a file deleted since indexing shows its kind's icon
  if its group is opened, and the result page's own filter still drops it. Measured on the real index: with all five
  roots a `goth` query is `total 12 / audio 10`; without the Music root `total 2 / audio 0` (the old post-filter
  would still show the Music counts and only drop its hits).
- **Skipped subfolders (2026-12-06):** `IndexStore.scopeSkipped` holds the folders left out inside a chosen one. The
  SQL scope cuts their ranges out of the `scope` ranges (a row a crawl before the skip left there is in neither the
  counts nor the waiting list) and the `Searcher`'s hit filter reads the same list. The code index follows the same
  rule: `openCode` scopes it to the code folders that are there and to `codeSkipped`. Tested by
  `aSkippedSubfolderIsNotRankedOrCounted` and `aSkippedSubfolderIsCutOutOfTheScope`.
- **Stale badge (2026-12-06):** `summaries` and `status` carry the search index generation; `loadIndexed` compares
  it with the list's and shows "Index changed — Refresh" in the footer instead of redrawing; a page that spans
  generations sets it too. Refresh (or Enter) starts a new snapshot and clears it. Live on the real index: two
  pictures added during a "shoes" search put the badge up within 2 s; Refresh went 3,525 → 3,527 results and hid it.
- Still open: the 300k group cost (index-time groups or a banded/LSH pass).
- Exit tests: scrolling does not expand/regroup/jump; group expansion is local; counts and pagination
  do not duplicate; the 6/27/30/33/34.5 group distribution measured on the real 11k (27% is the preset).

### Phase 5 - large previews, video/PDF, scale

- Large previews stay on demand. A render above the grid's stored size is **inline only**: the helper renders it to a
  scratch file, reads the bytes and deletes it, and the page holds the last 8 as data URLs (`largeRenders`), so a
  browse through a book leaves nothing in the index folder. The `previews` folder keeps only the ≤512 px copies the
  grid and side pane read. `full` (Save frame) still writes a file for the shell to copy. The big view also retries a
  dead preview URL through `loadRenderedImage`, as the grid and side pane do.
- A picture is decoded whole only up to **80 MP** (`ImageExtractor.maxDecodedPixels`, ~240 MB of RGB); past it the
  file is `failed` with its size in the note instead of taking the helper's memory. The web view decodes a picture
  itself only up to **40 MP** (`showsAsIs`, ~120 MB in the page); a bigger one, and any 300 MP PNG already
  indexed, comes from the helper as a 1024–2048 px preview. Pinned by `ImageTests`.
- Video/PDF segment thumbnails: 93 stored of the extracted frames/pages, made when a result is first shown and kept
  (keyed by `(file, loc)`), so a repeated view reads the index. **Decided 2026-12-06: no backfill** — the other
  ~17k would add ~340–680 MB for a first paint each, and the on-demand copy already makes every later view cheap.
- Scale: a synthetic 300k is not available; the real index plus an imported `D:\Arx\Software Downloads\Youtube`
  (≈6.8k more pictures) is the largest real collection here. Measured after the import: 12,884 files / 11,005
  pictures; `visual_groups all` over 11k took 5.4 s while it also checked `fileExists` for every picture (removed:
  the roots say what is connected; a deleted one shows an icon), with the O(n²) comparison itself ~0.1 s at 4.6k
  hashed pictures. A still-indexing import leaves thousands without a fingerprint, so the "Group the rest" line is
  expected until the index writes them. Measure the search/page/scroll and HDD there; if the growth needs it, use
  index-time groups or a banded/LSH pass; virtualize the grid only if the measured page/scroll cost says so.
- Exit tests: RAM budget, decode limits, HDD counters, page latency; video/PDF grid has no original reads
  after its segment is stored.

### Phase 6 - cleanup and docs

- Remove the unused `thumbs` batch/lane (the window uses per-cell `render`) or keep it only for a future
  streaming API; update `development-guide.md` with `digup thumbs`, the install/update step and the
  backfill; verify release packaging and helper hashes. **2026-12-06:** the batch lane is kept for a future
  streaming API (no caller today; `ASK_OPS` still lists it), `development-guide.md` §4 has `digup thumbs` and a
  0.1.27 entry is written, and the helper hash is recorded there (`d4574ce3…`).

## Rejected for now

- Volume serial/letter as identity or automatic remap.
- Persistent or temp cache of large previews.
- Background regrouping/reordering after a result is shown.
- Whole-page batch replies for the grid (a slow picture held every cell); the stored copies are read per
  cell instead.
- `matches`/`copies` user-facing split.
- Group-size limits or new presets without a real visual test (the 27% preset came from one on 11k).

## Open decisions

1. 512 vs 640 px grid thumbnails (DPR 3 wants 720).
2. ~~Video/PDF segment backfill~~ — decided 2026-12-06: on demand, no backfill (see Phase 5).
3. Global groups: the whole connected collection's groups, cached by difference and index generation, with the
   head per snapshot. At 300k the O(n²) comparison needs index-time groups or a banded/LSH pass.
4. Relative paths/root table vs proving the ≥90% auto-bind is enough.
5. ~~Large previews: RAM-only budget vs the session `previews` folder~~ — decided 2026-12-06: above 512 px the
   pixels go back inline and the page keeps the last 8; no big file on the disk.
