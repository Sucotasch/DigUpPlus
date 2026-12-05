# People and tags: one remaining plan

Status: 2026-12-03. v1 tags and the face layer are in the tree (commits through `ffd8335`). This plan ties
what is left of both, because they now share one object: a tag that names a person. The detailed scenario
reviews are `docs/tags-scenarios.md` and `docs/faces-scenarios.md`; the original designs are
`docs/tags-plan.md` and `docs/faces-plan.md`.

## 1. The shared model

- **One hierarchy separator: `/`.** A tag is a path (`People/Helena`, `Places/Kyoto/Temples`). The
  files' `lr:hierarchicalSubject` uses `|`; it becomes `/` on read and in the one-time migration. `tag:`
  accepts both spellings in a query for compatibility.
- **One tag per name.** Two people called Sam share `People/Sam`; the People window keeps them apart by
  person id and the tag manager shows `2 from people`. A qualifier (`Sam (2)`) or a person-id suffix is a
  later decision, not a hidden auto-rename.
- **Provenance is shown, never used as a veto.** A tag comes from the person (`user`), the file
  (`embedded`), or a face (`face:<id>`). Renaming or deleting any of them persists: imported tags use
  `tag_aliases`/`tag_mutes`, a face tag is the person's `tag_name` (rename / turn off).
- **No media writes.** Tags and names live in `index.sqlite` and `faces.sqlite`; nothing is written beside
  the files either (the XMP sidecar was removed: a second source of truth and thousands of `.xmp` files).

## 2. What is left

| Workstream | Items | Why together |
| --- | --- | --- |
| A. Hierarchy | `People|Helena` → `People/Helena`, schema migration, tree in the tag manager, `tag:` both separators, same-name rendering | The face bridge already writes `People/…`; imported tags still write `People|…`, so one person is two tags |
| B. Tag editing | Manager search/paging, tag undo/history, batch remove/rename, merge count, prompt-suggestion dismissal, `tag:` help | 1,000 tags and a destructive rename need the same manager surface |
| C. Faces at scale | Groups/album paging, a Suggested queue, split before naming, orphan-label review after a model change, per-folder faces (done), video key frames | The engine has the verbs; the window shows 60/80/120 and no review of stale labels |
| D. Interop | XMP export of tags (`dc:subject`, `lr:hierarchicalSubject`) and face regions (`mwg-rs`), sidecars for formats that cannot be written | The one thing Diffractor does that we do not; it must not shift media dates without consent |
| E. Proof | Migration 13→14 on a copy of the 6k index, a live People/tag run, the #185 corpus, O(n²) regroup | The three gates still open from the face pass |

## 3. Decisions and their consequences

**D1 — Normalize `|` to `/` everywhere.** `IndexStore.tagName` replaces `|`; new reads are normalized
immediately. Schema 14 migrates existing `tags`, `tag_aliases` and `tag_mutes`: a tag with `|` is renamed,
or merged into the existing `/` tag (file rows union, the old id goes). A user tag that intentionally
contains `|` becomes a hierarchy; `|` is not a safe literal in a path vocabulary. **Checked:** the EXIF
reader already passes every tag through `tagName`, so only stored rows and aliases need the migration.

**D2 — Same-name people share one tag.** The tag is a label, not an identity; `tag:Sam` returning both
people's photos is honest. The People window counts two persons; the manager says `2 people, N photos`. A
qualifier is only needed if a user asks; it must not be invented. A person's **aliases** are tag synonyms
for their own tag (`tag:Mary` reaches `People/Mary Ann`) through `tag_aliases` rows with source `face:<id>`,
so removing an alias can't delete a hand rename; an exact tag of the alias's name wins. **Checked:**
`setFaceTags` is keyed by tag, so two persons with the same tag already share it; a synonym row is
replaced by the next sync, never accumulated.

**D3 — Tag undo is its own log.** Faces have `faces.sqlite` `op_log`; tags are in `index.sqlite` and must
not depend on the face database. A `tag_log` (schema 15) records only the tags a rename/delete touched,
before and after (their files, aliases, mutes and the people whose tag changed), so an Undo never deletes a
tag added since. If one of those tags changed after the edit, the Undo refuses and says so instead of
merging the two states. **Consequence:** the two Undo buttons are separate by design; a single global
history would need a third store and is rejected.

**D4 — Search and paging are manager-local.** The manager filters the whole tag list on the client: a
paged `tag_counts` would break the tree, whose parents must see their children. Counts stay over the whole
scope, so the chips and the `2 from people` line can't lie. **Consequence:** a 1,000-tag library sends one
list on open; that is a few tens of KB, while a filtered page would need a second query per keystroke.

**D5 — Prompt suggestions are dismissible per file.** A `prompt_mutes(file, term_key)` table (schema 15)
is consulted by `suggestedTags`; adding the term as a tag clears its mute. The prompt text stays in
`info.ai_*`; nothing is generated. **Consequence:** a re-import of the same prompt does not resurrect a
dismissed term.

**D6 — XMP export was removed.** The writer, `digup export-tags` and the sidecar reader are gone: tags are
the index's alone, so there is no second source of truth and no extra `.xmp` files beside the media.
Imported tags still come from the file's own embedded XMP/IPTC/EXIF keywords, which is a read, not a write.

**D7 — A folder can say "no faces".** The folder rule has a `facesPictures` bit next to `looksPictures` and
`ocrPictures`; without the bit faces follow the look bit, so an older rule keeps them on. The crawler
carries it on the row (`files.faces_pictures`, schema 16), the inline scan and `FaceStep.backfill` skip
those pictures, and a changed bit only rewrites the column — no re-read, no reindex. **Consequence (v1):**
turning the bit off stops future scans but does not delete faces already found in that folder; deleting
them is the person's own action (Delete face data, or per-person Forget). A per-folder erase would need a
helper op over a root and a confirmation, and is left for the next pass.

**D8 — Clustering is centroid-with-margin (changed 2026-12-04).** The first version kept Chinese Whispers for v1 andguarded at >60 s / >20k faces. The first real run (6,418 faces, 3,854 photos) made groups of 1,762, 838 and 453
faces of strangers: single linkage chained lookalikes. Faces are assigned to the nearest group's centroid
when it scores ≥ 0.55 and beats the runner-up by 0.05 (else a new group); a group never takes two faces from
one photo. `cluster_recipe` in `faces.sqlite` drops groups made by the old recipe once. **Measured on the
same vectors:** 148 groups, the largest 28 faces, 15.4 s in a debug build. **Consequence:** groups start
small and honest; the person merges them, never splits a thousand strangers. Matching named people moved
with it: 0.45 and two agreeing core looks (785 → 46 suggestions for the one person named; see the review
below). **The threshold is the People window's toolbar control:** a percentage field with Loose 45 / Balanced
55 / Strict 65 presets, or a custom 35–75; the search helper stores it in `faces.sqlite`, and the index helper is
bounced so it regroups at once. Tested on the real copy: Strict 65 regrouped (top group 28 → 24 faces) and the count
stayed 182; names and group bans are untouched.

**D9 — Faces paging and Suggested.** `faces_groups` and `faces_album` gain `offset`; the album's
Confirmed/Suggested is the v1 review, and the Suggested tab lists every unconfirmed match a person has, with
the same tile and corrections the album uses (Confirm / Not this person / Ignore / Someone else). A
confirmed suggestion becomes a `user` label; a suggestion never writes a tag. **Consequence:** the queue is
one request for all people (`faces_suggestions`), and its badge is `counts.suggested`, a label count that
ignores copies — the list itself folds copies as the album does.

**D10 — Orphan labels get a review list.** After a model change, a label whose face cannot be reattached
waits in `reviewList`; the People window shows it with the old crop, the person's name and one action,
**Remove label** (`faces_review_forget`, undoable). The photo still carries the name until it is removed,
so the card says so. **Consequence:** no file is read again — the label kept its box and embedding copy; a
re-scan that now matches takes it back on its own.

**D11 — One-way schemas.** Index 17 (faces bit, alias source), faces 3 (`group_skip`), tag log/prompt mutes
15. Each is a backup point; the Windows shell and helper must ship together. **Consequence:**
0.1.26/0.1.27 cannot open the index after the migration; the release notes say so.

**D12 — A group's × means "not this group", and it sticks (changed 2026-12-04).** The first version sent the face to
`faces_ignore`, which hides a face from every group and from matching for good — wrong for a face that simply
belongs to someone else. Now × deletes it from that group's cache **and** writes `group_skip(group_id, face_id)`
(faces schema 3). The group's id is carried across regroupings by overlap, so `recluster` puts the face out of
that group every time; a group that falls under 3 faces/2 photos without it is not offered. Nothing is written
to the face: it is unlabelled, appears under **Single faces** at once, can be named there, and may join a
different group. `ignore` stays for "this is not a person" (**Not a person**). **The marks are cleared per face,
through the selection the main window already uses:** faces in a group or under Single faces have the same
checkbox, Ctrl/Shift+click range and Ctrl+A, Space; the batch bar then offers **Clear bans** for the ticked
faces (`faces_clear_bans`), and one ticked face lists each ban with that group's face and an `×`
(`faces_clear_ban`) — exactly the one marker a mistake put there. No group-wide restore: it would put a thousand
faces back for one mistake. A group that dissolves takes its exclusions with it, and its faces are ordinary
singles again.
**Consequence:** the person says "not my mother" once. If the group later becomes a person, matching may
still *suggest* the face for that person — a suggestion is a separate, confirmable question; "Not this
person" on the photo is the durable no.

## 4. First slice: one hierarchy

1. `IndexStore.schemaVersion = 14`; `tagName` normalizes `|` to `/`; `migrateTagHierarchy` merges/renames
   stored tags, aliases and mutes. The EXIF reader needs no edit (it already calls `tagName`).
2. `tag:` and `resolvedTagKey` accept both separators; a suffix search (`tag:Jane`) works for
   `People/Jane` and any legacy `People|Jane` before the migration.
3. The tag manager renders the path as an indented, collapsible tree; `People` is a heading, `People/Helena`
   a tag with the same star/rename/delete; the source line stays.
4. Tests: `tagName("A|B")`, a stored `People|Jane` migrates and merges with an existing `People/Jane`,
   `replaceEmbeddedTags(["People|Jane"])`, `taggedIDs("Jane")`, aliases/mutes survive the rename.

## 5. Order

1. **A / hierarchy** (this pass): schema 14, tree, tests; no media writes, no face schema change.
2. **B / manager**: search + paging, tag log + Undo, batch remove/rename, prompt dismissal.
3. **A / identity**: same-name rendering and aliases/synonyms; a person's alias can become a tag synonym.
4. **C / faces**: paging, Suggested tab, split before naming, orphan review.
5. **D / XMP export** removed (no sidecars); **per-folder faces** done in the same pass.
6. **Proof**: migration on a copy, live People/tag run, #185, O(n²) measurement.

The three open face gates (G13 live window, G14 6k backfill/regroup, G15 #185) stay in `GATES-faces.md`;
this plan adds gates for the hierarchy (migration, tree, no tag loss) and the tag manager.

## Progress, 2026-12-03

- **A hierarchy** (commit `69e1373`): schema 14, `tagName` `|`→`/`, migration of tags/aliases/mutes, tree in
  the manager, `tag:` both spellings. A SQLite copy of the real 6,044-file index went 11 → 14 with the same
  files and 164,681 vectors.
- **B manager** (commit `be14cab`): filter box, Undo that restores the tag tables **and** the people's tag names
  (`tag_log`, schema 15), batch **Untag:**, per-file prompt-suggestion dismissal (`prompt_mutes`, schema 15),
  and the `tag:` hint in the query box. Faces groups/albums page with `offset` and Show more.
- **D interop removed, per-folder faces** (this pass): the XMP writer, the `digup export-tags` command and
  the sidecar reader are gone. A folder's `Faces` checkbox (`facesPictures`, schema 16) keeps its pictures
  indexed but out of the face scan; a changed bit rewrites only `files.faces_pictures`. The 6,044-file copy
  went 15 → 17 with the same files and 164,681 vectors.
- **A identity** (this pass): a person's aliases are tag synonyms (`tag:Mary` → `People/Mary Ann`), the
  People card edits them, the manager says `2 people, N photos` rather than counting files as people. An
  exact tag of the same name still wins, and a synonym row is owned by its person (`tag_aliases.source`,
  schema 17), so a hand rename survives an alias being removed.
- **C review** (this pass): the People window's **Needs review** card lists labels whose face could not be
  found again, with the old crop and one **Remove label** action (`faces_review_forget`, undoable). The
  photo keeps the name until it is removed, and a re-scan that matches takes the label back by itself.
- **Suggested tab** (this pass): every unconfirmed match of every named person in one queue
  (`faces_suggestions`), with the album's own tile and corrections; the badge is `counts.suggested`. A
  suggestion still writes no tag until it is confirmed. The window was opened live over CDP and the tab
  renders its empty state without a page error.
- **Found live (G13, fixed)**: the tag manager's tag name rendered as `[object HTMLSpanElement]` — `element()`
  takes text, not a child — so no name and no source line showed. Fixed; `element()` now warns when handed a
  node. The live run also migrated `faces.sqlite` 1 → 2 (the blocked check) and confirmed filter, rename,
  delete and Undo on the real window.
- **The 2026-12-04 review of the first real run** (their 5,981-file index):
  - **Clustering** replaced as D8 says; the 1,762-face group is gone (148 groups, largest 28).
  - **Ignored faces leave their group at once**: `groups()` filters `ignored` labels, and `unnamedGroups`
    applies the 3-faces/2-photos minimum, so a redraw can no longer bring a face back.
  - **The window is event-driven, not polled.** The index helper already says `{"event":"faces","state":"scanning"|
    "grouped"}`; the shell forwards the helper's events to every window, and People listens: counts on
    `scanning`, a redraw on `grouped` (deferred while a name is being typed). The 15-second `setInterval` and
    its 90-second quiet window are gone — no timer decides when the list changes.
  - **Matching to a named person was too eager**: 0.363 with one best look suggested 785 strangers for the one
    person named (628 after copies). Now 0.45 and, with a two-face core, two independent looks must agree — 46
    suggestions on the same vectors, 87% of the person's own pairs still above the bar. The recipe marker
    `centroid-margin/2` also resets stored thresholds once (there is no UI that sets them).
  - **No redraws under the person's hands**: a focus, a helper `faces/grouped` event or a correction never rebuilds
    the page. Counts update in place; a regroup only shows **Groups updated — Refresh**, which redraws when
    clicked. Show all pages, expanded cards and the scroll place stay.
  - **Corrections act on their tile**: Confirm turns the badge in an album and removes the tile in Suggested;
    Not this person / Ignore / Someone else remove it. No page re-render, no jump to the top.
  - **A new person from a selection**: `This is…` in the bar ends with **New person…**, which asks for a name and
    makes the ticked faces that person (`faces_name` with faces, one operation). The rest of their group stays to
    name; the card's count drops and the page stays where it was.
  - **Tagging in the search field** (this pass): `#` opens the tag autocomplete (diacritic-insensitive, names with
    spaces included), the chosen tags become structured chips and are ANDed; `tag:` stays for one-word tags.
    Choosing a tag keeps the current kind filter (Images stays Images). In Recent/Favorites/prompt terms the name
    filters and a separate `+` adds; a manual `People/…` add says it is a tag only, not a face. The autocomplete
    hangs from the header's bottom edge, below the kind chips (it used to paint its first row over Images, OCR and
    Documents).
  - **Grouping strictness lives in the People window's toolbar** (D8, moved out of Settings in the 2026-12-04
    rework): a percentage field with Loose 45 / Balanced 55 / Strict 65 presets, next to the tabs and styled like the
    window's look-alike Difference. The value is stored by the search helper in `faces.sqlite`, and the index helper
    is bounced so the groups rebuild at once. Matching stays at its own 0.45. Live: 65 applied, regrouped (top group
    28 → 24), names and bans kept; the 2026-12-04 packaged check applied 65 and read the note "Groups are being
    rebuilt with the new strictness." Since 2026-12-05 the window redraws itself on the next `grouped` event, so a
    preset or a typed number needs no second click; a background regroup still only offers the Refresh link.
  - **Show more groups** is a full-row button after the cards, and the next page is inserted before it; it goes away
    once the last group is shown (182 → 183 cards counted the Singles card; the button was gone).
  - **Single faces say how many there are** and page 24 at a time (`faces_ungrouped` gained `offset` and a total):
    the real copy showed "5,439 faces no group holds", 24 first, 48 after one Show more. That is where the faces
    outside the 182 groups are — most detections never reach 3 faces / 2 photos, and named people and ignored faces
    are not in groups at all.
  - **Low-quality faces are a second card** (2026-12-05): faces below the usability thresholds (`usableConfidence`,
    `usablePixels`, `usableSharpness`) are shown apart as "Low quality faces" with their own count and 24-page, so
    they can still be named or ignored. Single faces now counts only the grouper's pool (real copy: 4,032 + 1,407 =
    5,439). `faces_ungrouped` takes `quality: usable|low`; omitted keeps both, which the CLI does.
  - **Suggested card names are bold** (`.card > .name`), like the review card's heading.
  - **Batch actions update one card, not the page**: the acted tiles leave, the card's count comes from the face
    store (`faces_group` totals), and the card disappears when fewer than 3 faces / 2 photos remain.
  - **A group's × is remembered** (D12): `group_skip` (faces schema 3) keeps the face out of that group on
    every regrouping; it stays a single and can be named. **Marks are cleared per face through the main
    window's selection**: checkbox / Ctrl+Shift+click / Ctrl+A / Space, then `Clear bans` for the ticked faces
    or `×` on one ban (that one group only). No group-wide restore. Verified on the real copy: group 238 went
    28 → 27, stayed 27 after a full regroup (12.2 s); ticking one face cleared only its own mark, and ticking
    two faces of a group banned exactly those two.
  - **Naming one face does not hide the rest of its group**: `unnamedGroups` now leaves confirmed faces out of the
    count, the samples and Show all, instead of dropping the whole group when any face was named — otherwise
    assigning one face from a selection made its group vanish.
  - **Show all** appends the faces the six samples don't already show (no reload, no flash) and pages with
    Show more; a face leaves the group through the selection, not a per-tile ×.
  - **The 15-second refresh** no longer exists: the window listens to the helper's `faces` events (see
    above), so naming or leaving a face out cannot be interrupted by a timer.
  - **The People window** opened with face recognition off now says so on one card with **Turn on face
    recognition** (the tabs showed "Can't read faces" three times).
  - **The whole photo is the results window's own preview, not a second viewer**: Space opens the shared sheet
    (`shell/ui/preview.js` + `preview.css`): the name and pixel size, Open and Close, and for a JPEG or PNG the same
    editor the results window has — rotate, flip, crop, resize, format, undo and save. The editor owns the keyboard
    while it is up; otherwise the arrows move through the tab's faces or photos, Enter opens the file in the app that
    owns it, and Space, Esc or a click outside closes it. Double-click also opens the file, as the results window does.
    The old People lightbox and its face box are gone: the shared preview shows the photo whole, exactly as the
    results window does (the face is not marked there). The picture is fitted to both sides of the sheet (the editor's
    canvas used to take the full width and overflow the stage, cropping tall pictures); the wheel zooms around the
    pointer, a drag pans the zoomed picture, and an edit redraws it at fit, as in Image Sorter. **Hovering** a face's
    crop or a photo tile for 300 ms shows the results window's peek (`shell/ui/peek.js` + `peek.css`), the same size,
    placement, caption and screen-pixel render, without moving the cursor or ticking anything; it hides on leave,
    scroll, click or a key and falls back to the helper's render when the web view can't decode the file.
  - **Editing a photo against its faces** (tested on a copy of a labelled real photo in a scratch index): an edit is
    one of two things. A **turn, flip, resize or format change** is the same picture, so the index row keeps its
    vectors, words and tags and the faces keep their groups and names; their boxes move by the known geometry
    (`FaceStore.transformed`), and the index row gets the new size/date/pixels without being read again
    (`IndexStore.touch`). Nothing is detected, embedded or sent to review. In the scratch test a 90° turn and a 50%
    resize kept label 16 (Peyton) as `group` with its face 12, and undo moved both back; a JPEG→PNG conversion kept the
    same face and source, and undo brought them back to the JPG. `FaceStore.follow` now carries the new size/date, so
    a conversion no longer looks like a changed picture to the face worker. A **crop** is a new picture: its index row
    (tags included) and face rows/labels are deleted and the file is indexed afresh, so the person's album drops it and
    **Needs review stays empty**; a face may come back as an `auto` suggestion, exactly as for any new file. Undo
    restores the bytes only — the tags and names were dropped with the old picture. The editor and the menu's rotate
    share this path; the window tells the watcher not to start the index helper mid-write.
  - **The person card** lays its buttons on their own row (they covered the counts and aliases).
  - **One batch bar, the results window's, in every tab**: Select All / Deselect All, Copy Paths, Copy To…, Move To…,
    Delete, Selected to TC and All to TC at the bottom of the window (the face-naming actions — This is…, New person…,
    Not in this group, Clear bans, Not a person — sit in a row just above the file actions). A chosen face is its
    photo's path, so several faces of one photo act on it once; Select All (Ctrl+A) takes the card under the
    keyboard — a group card after Show all, a person's Suggested card, the album's grid, or the first card when
    nothing has been touched — while the arrows/Insert/Shift+arrows move and range across the tab. The People tab holds
    persons rather than files, so its file actions are disabled and the summary
    says why (a person's Photos is where their files are chosen). The old top bars and the **Clear selection** link
    are gone. `people` in Settings keeps the window's size, restored on the next open. The file row stays one line
    while there is room: its summary truncates before the buttons wrap, and only below about 620 px do they take a
    second line. The selected line counts photos (what is copied, moved or deleted); the face row counts faces, the
    naming actions' subject. The no-selection hint is only "F5 copy · F6 move · F8 delete".
  - **A person's photos can be moved, copied and deleted** like the main window's results: the tile's checkbox,
    Ctrl/Shift+click, Ctrl+A and Space tick photos, and the same bar offers Copy To…, Move To… and Delete. Only
    ticked photos act (Delete falls back to the cursor, as in the main window); a photo's own copies are not touched.
    A move outside the folders DigUp searches warns in the sheet — the file stays on the disk but leaves the index —
    and does not block. The sheet, progress with Cancel and the report (renamed names, failures, a Recycle Bin refusal
    for long paths with an explicit permanent delete) are this page's own, since `window.css` is not loaded there.
    `file_ops`' progress now goes to every window; the ids keep the two pages' operations apart. Live-checked on a
    seeded album: 3 ticked, Copy To…, Move To… (counts 3 → 2), Delete through the Recycle Bin, and the outside-folder
    warning; the 2026-12-04 check read the bar at the window's bottom (innerHeight 660, batch bottom 660), Insert
    ticking one face ("1 photo selected"), Space previewing the whole photo and the arrows moving it, Enter
    opening the cursor's file, Select All taking the first card's 6 faces rather than all 360 (24 after Show all, with
    three unticked leaving 21), and the size 940 × 660 surviving a close
    and reopen.
  - **Migrations on a real face database**: a copy of the 6,418-face `faces.sqlite` set back to schema 2 (no `group_skip`) reopened at schema 3 through the packaged helper, with the table added and faces, labels and people unchanged. The 1 → 2 step was exercised on the same copy in the earlier pass.
  - **The #185 corpus** (40 files, 60 queries; baseline 52/60 top-1, 55/60 top-5) ran against the packaged 0.1.27 helper: **53/60 top-1, 56/60 top-5**. The misses are Q13/Q14 (images) and Q36/Q47 (video); Q46/Q55/Q56 rank second. Index and query runs used `reproduce/run_queries.py`; the corpus had to be copied out of this repo's `.build` first, because the code crawler honours `.gitignore` and indexed no code files there.
- **Next**: the portable build's review; no gate from this plan is open.
