# Index bundle, thumbnails and frozen results

Status: preliminary plan agreed 2026-12-06. Phase 1, the manifest and high-confidence bind of Phase 2, Phase 3
thumbnails (images and video/PDF segments), and Phase 4's frozen list and explicit grouping are implemented;
relative-path/root-table storage, whole-collection grouping tests and the later phases follow after their tests. This
file is the source of truth for the change and for what is deliberately left out.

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
- Grid thumbnails are precomputed while indexing: 512 px on the long side (WebP, quality ~80),
  never worse than the current 240 x devicePixelRatio request. A larger grid/DPR may need 640.
- Grid thumbnails are delivered per page in one batch, as WebP data URLs first; a binary pack is the
  next step only if measurements show the JSON/base64 cost matters.
- Images and screenshots get a file thumbnail. Video frames and PDF pages are query-dependent, but the
  index already extracts them for vectors; store 512 px thumbnails for those extracted `frame` and
  `page_image` segments, keyed by `(file_id, loc)`. If the pipeline cannot hand the pixels at that
  point, fall back to one poster/first page plus an on-demand matched frame/page.
- Large previews (hover, full screen) are rendered on demand, never cached between sessions and never
  written to a persistent cache. A small RAM-only session cache is allowed; hover starts from the
  grid thumbnail and asks for a full render only when the pointer stays or Space is pressed.
- Results are frozen after a search. Background indexing, face scanning, tag changes and new files do
  not regroup, reorder or redraw the list. A new query, repeated Enter, a filter/sort/group change or
  Refresh starts a new snapshot; an edit/delete/move updates only the affected rows. A stale badge is
  enough for background changes.
- Look-alike groups: 6% are duplicates, 34.5% are sequences of the same subject/scene. If one member
  is in the result, the whole available group is part of the result; the group is collapsed to its
  representative by default and expanding is an explicit, local action. No `matches`/`copies` split
  in the UI; the group is one result. No preset or group-size limits until real tests say otherwise.
- Only one bundle is active. Cross-bundle search/merge is a later, optional layer; `collectionId` and
  `rootId` must be carried in the data so it does not require reindexing or new thumbnails.
- Search uses only the connected/active bundle. Disconnected rows are not ranked, not filtered after
  ranking as today.

## Current code and gaps (checked 2026-12-06)

- `shell/src-tauri/src/index_folder.rs`: `DATA_FILES` copies `index.sqlite`, `code.sqlite`, `costs.json`
  and `stopped-file.json`; **`faces.sqlite` is not copied**, and `previews` are deleted and remade.
- `Sources/digup/Repoint.swift`: `digup repick` opens only `IndexStore`; the face store's paths are not
  rewritten.
- `Sources/DigUpKit/IndexStore.swift`: rows use absolute `files.path`; `repoint` validates the target
  and preserves vectors. There is no root table or relative path yet.
- `shell/src-tauri/src/main.rs` `SearchService`: hits are filtered by `FolderSelection.isSearched` and
  `FileManager.fileExists` after ranking. An index containing disconnected volumes still ranks them.
- `docs/per-folder-rules-plan.md` records the earlier decisions: no volume-serial remap, Re-pick is
  manual, portable/per-folder indexes (#195) were deferred.
- Current real index (read-only inspection): 6,086 files, 4,208 images (1.03 GB), 148 videos
  (4.61 GB), 105 PDFs (5.64 GB), 4,512 extracted video frames, 12,506 extracted PDF page images.
  Video+PDF are 4.2% of files but 50.7% of bytes; their segment thumbnails would be ~340-680 MB at
  20-40 KB each.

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
  that exists. The side pane uses the same call and falls back to the kind's icon, never a blank frame.
- Measured on the real 4,207-image index after importing its 598 stored copies: a stored picture renders in
  **33 ms** (4 ms on the second ask) against 81 ms for a picture that had to be read and stored once; the
  stored row count grew by one. The 598 stored pictures no longer touch the collection disk at all. The
  `thumbs` batch/lane stays in the helper for a future streaming API but the window does not call it.
- Backfill is on first view (one original read, then the index serves it); an existing index whose pictures were
  never viewed can be filled in one pass with `digup thumbs --index <folder> [--limit N] [--threads N]`, which
  renders the missing 512 px copies and stores them (it reads the originals once and prints a JSON line per
  chunk). The real 4,207-image index had only 598 stored copies after the earlier batch test; the command
  fills the remaining ~3,610 so no browsing pass reads the collection disk. The app still fills a missing one
  on view, so a not-yet-backfilled index works, only its first view of each picture reads the original.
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
- Still open: global grouping over the whole collection (today the helper groups the loaded page, so a group's
  later-page members stay single until a new search), the 34.5% distribution measurement, and a stale badge
  for "the index changed since this search" (the list already appends instead of rerunning).
- Exit tests: scrolling does not expand/regroup/jump; group expansion is local; counts and pagination
  do not duplicate; 34.5% group distribution measured.

### Phase 5 - large previews, video/PDF, scale

- Hover/full screen on demand; RAM-only session budget; no temp/persistent cache.
- 50+ MB PNG: max decode size/pixel cap; document the limit.
- 300k metadata benchmark, virtualized grid/append if needed.
- Exit tests: RAM budget, decode limits, HDD counters, page latency.

### Phase 6 - cleanup and docs

- Remove `previews`-on-start and per-cell image renders; update `development-guide.md` and the plans;
  verify release packaging and helper hashes.

## Rejected for now

- Volume serial/letter as identity or automatic remap.
- Persistent or temp cache of large previews.
- Background regrouping/reordering after a result is shown.
- Per-cell helper `render` for images.
- `matches`/`copies` user-facing split.
- Group-size limits or new presets before the 34.5% tests.

## Open decisions

1. Bundle inside the collection vs beside it vs either (read-only media).
2. 512 vs 640 px grid thumbnails.
3. Data URLs vs binary pack for the first batch implementation.
4. Video/PDF segment thumbnails now or after the first image-only measurement.
5. Global groups at indexing time vs stable per-snapshot groups.
