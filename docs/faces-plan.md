# Faces plan: which model, and what a face becomes

Status: decided, not implemented. Branch `feature/tags`. Schema 12 is the tag schema; faces get their own
`faces.sqlite` (see the update at the end), so the main index is not migrated.

The question was whether Diffractor's face pipeline (fast, accurate on the user's photos) should be copied,
replaced, or skipped. Answer: keep its networks, not its code. They are the only permissively licensed,
tiny, CPU-only pair that meets the product's offline/no-cloud constraint.

## 1. What Diffractor actually runs

Read from its `docs/faces.md` and `docs/third-party.md` (MPL-2.0, so behaviour only, no code):

| Stage | What | Cost |
| --- | --- | --- |
| Detect | YuNet, luminance reduced to ≤640 px long edge, five landmarks, 70% confidence, ≥3% of the short edge, NMS over 45% | ~1 ms at 320² |
| Align | five landmarks → similarity (no shear) onto SFace's 112×112 template | negligible |
| Embed | SFace, a MobileFaceNet, 128 normalised floats | ~5–15 ms CPU |
| Store | box + landmarks as 16-bit fractions, confidence, quality, 128 signed bytes + scale ≈ 170 B/face | small |

Names come from files (`mwg-rs` face regions, Microsoft `MP:RegionInfo`, `Iptc4xmpExt:PersonInImage`).
Found faces are a rebuildable cache; the face book (confirmations, rule-outs, hidden faces) lives apart and
survives a reindex. A suggestion never becomes a name by itself.

Licences: SFace Apache-2.0 (OpenCV Zoo), YuNet MIT in the zoo / BSD-3-Clause upstream, libmug MIT.

## 2. The alternatives

Reported accuracy is the authors' LFW (or WIDER for detectors), not measured here.

| Option | Licence | Size | Accuracy | CPU speed | Ship it? |
| --- | --- | --- | --- | --- | --- |
| **YuNet + SFace** | MIT / Apache-2.0 | 0.12–0.23 MB + 10.2–36.9 MB | LFW 0.9932 int8, 0.9940 fp32 | fast | **yes** |
| InsightFace buffalo_l (SCRFD + ArcFace R50) | code MIT, **models non-commercial** | ~330 MB | LFW 0.998, best on hard sets | ~10× slower | no |
| AdaFace IR-101 | **commercial licence from MSU** | ~250 MB | best on IJB-B/C, low quality | slow | no |
| dlib ResNet-29 | Boost | 22 MB | LFW 0.9938 | 10–50× slower | possible, no upside |
| SeetaFace6 | BSD | ~100 MB models | good | fast | possible, stale, awkward build |
| Windows.Media.FaceAnalysis | system | 0 | detection only, no identity | fast | no |
| MediaPipe BlazeFace / Face Mesh | Apache-2.0 | ~1 MB | detection + landmarks only | fast | no |
| Existing EmbeddingGemma image vector | already shipped | 0 | scene, **not identity** | already paid | manga fallback only |

InsightFace's own README is explicit: the code is MIT, but the models (buffalo_l included) and anything
trained on their data are non-commercial. AdaFace requires a licence from Michigan State University for
commercial use. Both are dead for a released binary, so their accuracy lead cannot be bought.

That leaves YuNet + SFace as the only stack that is at once permissive, ~10 MB, offline, CPU-only and
maintained. Diffractor did not get lucky; this is the Pareto point.

## 3. Decision

**YuNet detector + SFace embedder, int8 block-quantised, run on ONNX Runtime CPU.**

- 122 KB detector + 10.2 MB embedder = 10.4 MB total; LFW 0.9932, which is 0.0008 below fp32 for a third
  of the size. Ship int8; keep fp32 as a debug switch.
- ONNX Runtime is MIT, Microsoft-signed, one DLL (~15 MB) and a stable C API. It is the least code: a small
  `CFace` C shim plus `Platform/Portable/Faces.swift`, no kernels of our own. If the DLL ever matters, ncnn
  is the same model pair at ~2 MB with a conversion step — a later swap, not a reason to wait.
- Start from Diffractor's numbers (640 px detection plane, 112 px alignment, 70% confidence, 3% floor) and
  OpenCV's published SFace cosine threshold 0.363, then tune on our own pictures.
- Detection piggybacks on `prepare`'s in-memory pixels, as pHash already does: no second decode, no second
  read.

## 4. What a face becomes

Faces are **evidence**, tags are **claims**. They never mix silently.

- `faces(file, box, landmarks, vector, quality, model)` — a rebuildable cache; no tag is written by a scan.
- A confirmed name is a `People/Name` tag (`source=user`). Confirmed names outrank imported metadata, which
  outranks derived evidence, which outranks a model suggestion. Nothing else creates a tag.
- Unknown faces are grouped by cosine in the review UI; the user names a group or rules faces out. Each
  confirmation is one more example for that person, so suggestions improve without retraining.
- `tag:` is a hard constraint evaluated before facets; the rest of the query stays semantic. That is what
  makes `tag:Helena wedding` mean "pictures of Helena at a wedding" rather than a blend.
- Manga/visual novels: the photo model is blind to line art and exaggerated proportions. Do **not** point it
  at them. Reuse the existing image-vector/pHash look-alike groups, let the user name a group, and store the
  result as `Characters/Name`. Same review, different evidence.
- Embedded face names (`mwg-rs`, Microsoft, IPTC) are read as `source=embedded` tags, read-only, exactly as
  the other embedded tags are.

## 5. Phases

1. **Headless**: `CFace` + `Faces.swift`, model download beside the GGUF, `digup faces --index …` to
   detect/embed a folder, JSON output. Measure precision and speed on ~200 local pictures.
2. **Store + group**: `faces.sqlite`, vectors, clustering, CLI listing, MCP read-only tool.
3. **Review UI**: unknown groups, per-person page, confirm/rule-out, `People/…` tag creation, click-to-filter.
4. **Later**: XMP/sidecar export, `Characters/…`, video key frames (only if the photo path proves itself).

## 6. Risks and costs

- Threshold tuning needs a real set; this machine has no `~/DigUpTestbed`, so the first measurement is a
  local folder, not the official eval.
- A separate `faces.sqlite` leaves the main index's schema 12 alone; the face store is rebuildable, so a
  failed scan costs time, not the index.
- +10.4 MB of models and ~15 MB of DLL in the portable folder; still nothing next to the 865 MB GGUF.
- Anime faces are the honest weak spot; the fallback is manual naming over look-alike groups, not a second
  model.
- Video is out of scope until the photo path is measured; key-frame reading already exists for frame
  extraction, so it is additive later.

## Update, 2026-12-03: port plan, verified on this machine

`rahulsaipandit/DigUp` (14 commits 2026-11-17…26, MIT, base `dc2651a` — the same commit as our snapshot)
implements this feature in Swift already: `Sources/DigUpKit/Faces/` (`FaceStore`, `FaceStep`, `FaceWorker`,
`FaceClustering`, `FaceMatching`, `FacePeople`, `FaceSearch`), `faces-rs/`, `Sources/digup/FacesCommand.swift`,
`shell/ui/people.*`, and tests. It is fetched as `rahul/main` with a worktree at `.build/rahul-ports`. Its
design doc is `docs/person-recognition.md`. Port it with attribution; our tags then replace its name storage.

### Verified, not assumed

- **Build:** `cargo build --release --locked` in the VS 2022 environment (cargo at
  `C:\Users\sucot\.cargo\bin\cargo.exe`) finished in 1m09s; `digup-faces.exe` is 19,708,416 bytes. `ort`
  2.0.0-rc.10 links ONNX Runtime in, so there is no separate runtime DLL.
- **Models:** the pinned files fetch and verify — `yunet.onnx` 0.22 MB, `sface.onnx` 36.9 MB, both SHA-256
  matched. The worker answers `yunet-640+sface-128/1` and returns 128 floats (512 bytes) per face; on the
  #185 corpus it found faces with plausible boxes and scores.
- **Clustering thresholds:** same person mean 0.66 / min 0.48, different people max 0.34, so 0.363 sits in
  the gap; one enrolment frame is not enough (0.43–0.46). A 512-d tier (`w600k_mbf`) needs 0.45 for a
  cross-age pair that 0.5 splits.
- **Video timestamp bug (#217):** reproduced on a 24 s corpus video at 3 s steps — the default path wrote
  9 JPEGs, `-fps_mode passthrough` wrote 8 (the true slot count). Fix verified; regression fixture pending.

### Decisions

1. **Port, do not rewrite.** Copy the Swift face layer and `faces-rs`; adapt the hooks. The port is MIT and
   the same base as ours, so the licence permits it with attribution.
2. **Runtime is the `digup-faces` subprocess.** JSON lines, paths only (never pixels over the pipe), ONNX
   Runtime linked in. A crash or runaway memory kills the worker, never indexing. This replaces §1's
   "CFace + ORT" sketch, which the fork evaluated and rejected for the same reasons.
3. **Storage is a separate `faces.sqlite` beside the index**, keyed by path + size + mtime. The main index
   stays schema 12; there is no one-way migration and "delete face data" is one file.
4. **Person and tag are a pool, not a post-filter.** `Searcher.page` gets a hard-constraint mask; the z-gate,
   `section_totals` and the ranking are computed inside the pool. Filtering a globally ranked 500-hit list
   afterwards (the fork's approach) loses a person's photos when the global field is crowded; the pool is
   what `tag:Helena wedding` means. v1's search surface is `tag:` (one word after the prefix, several
   prefixes are AND); free-text name resolution ("Helena at the beach") is deferred, because a name that is
   also a word needs the confirmation the tag already carries. `tag:Helena` resolves to the unique
   `People/Helena` by suffix when no exact tag key matches; an exact key wins.
5. **A confirmed person is a `People/<name>` tag.** Source is `face:<personID>` so a rename, merge or delete
   can be applied, and a manual `user` tag on the same photo survives. Names still come only from the user;
   no scan writes a tag.
6. **`file_operation` (Move To/Delete) must follow the face store.** The shell's move/delete updates
   `index.sqlite` through `file_op`, so the index service's next sync sees no move and `FaceStep.follow`
   never runs. `file_op` calls `FaceStore.follow` directly (the method already allows either role); a copy
   is indexed as a new photo. Without this, moving a photo loses its person.
7. **`contentKey` is nil in v1.** The fork's FNV of size + date + the first 64 KB is explicitly an
   unverified assumption ("F6" in its design). Nil means copies count as separate photos; our pHash groups
   can dedup them later. This also removes a 64 KB read per photo.
8. **Backfill is idle-gated.** It runs only when the index has nothing pending, yields to a sync, and stops
   between batches when the computer is in use (the same `--rest-when-idle` gate as long files). The worker
   timeout is 30 s + 5 s per photo per batch; a hang records the batch as failed and never fails the file.
9. **Clustering guard.** The ported Chinese Whispers is O(n²). Measure a full regroup on our index; if it
   exceeds 60 s or the store exceeds 20k faces, switch to the online-centroid path (DigUp-RS's design)
   before shipping. Regrouping at 200 and doubling is kept meanwhile.
10. **Licence posture.** Ship the pinned YuNet + SFace with both licence texts and a written note that
    YuNet's WIDER FACE and SFace's CASIA/MS1M lineage is research data; the models are model-file
    permissive, the lineage is not. No NC-lineage model (buffalo/SCRFD/AdaFace) is added. A user-supplied
    embedder is a later tier, not v1.
11. **UI is ours.** Port `people.html/js/css` into the shell as a People window, add a Settings toggle (off
    by default) with the consent text, and add the `faces_*` ops to the `ask` whitelist. The hotkey panel
    stays text-only.
12. **Packaging carries the worker and the models.** `digup-faces.exe` (19.7 MB) and `faces/*.onnx`
    (37.1 MB) go beside the helper, with the licence notices; the portable folder grows by ~57 MB. The
    packaging check asserts all three files and their hashes.

### Bugs and bad decisions found (disposition)

- **#217, video duplicate frame** — real, reproduced; fix `-fps_mode passthrough` and add a moving fixture
  regression. Independent of faces.
- **`file_op` bypasses face follow** — fixed by Decision 6; gate: move a named photo, the person survives.
- **`removeTags` removes only `source='user'`** — face-sourced tags would never be removed. Add a
  source-aware removal; gate: manual tag survives person deletion.
- **Global z for a tag/person filter** — Decision 4; gate: a 3-photo person + scene query ranks all three.
- **`contentKey` unverified** — Decision 7.
- **`tmp`/`temp` folders are crawled** — `Rules.skippedFolderNames` lacks them (verified). Add both; a
  chosen root named `tmp` stays read whole; gate: nested `tmp` skipped, chosen `tmp` indexed.
- **Backfill has no idle gate in the fork** — Decision 8.
- **Fork's person search caps candidates at 500** — Decision 4 removes the cap.

### UI review, 2026-12-03: the ported People window vs Diffractor

> Update, 2026-12-03: the four gaps below are closed in the People window — the album marks Confirmed and
> Suggested and offers Confirm / Not this person / Ignore / Someone else, a person can be Forgotten, and
> "Delete face data" clears the `People/…` tags first. This section is the comparison that drove them.

The window is `rahulsaipandit/DigUp`'s Picasa-style "name this face" page, not a rebuild of Diffractor's
review loop. It does:

- **To name**: cards of up to six sample faces per group, the face/photo counts, a Name box, "or: this is…"
  to add the group to an existing person, "Show all" (80 faces), and "Not a person" for the whole group.
- **Show all**: each face has an × that calls `faces_ignore` — a **global** "leave this face out (not
  offered or searched again)", not "this face is someone else".
- **People**: a sample face, name, photo count, "Photos", inline Rename, and "Same as…" to merge two people.
- **Album**: the newest 120 photos.
- **Undo**: one step back over the whole face book.

Diffractor's model (its `docs/faces.md`) is different: **Unknown** groups are named, then each person's
page lists **Suggested** faces to confirm or rule out one by one; a suggestion never becomes a name by
itself, every confirmation is one more example, and ruled-out/hidden faces are remembered. The face book
is separate from the index and survives a rebuild.

The engine here already has the pieces — `reject(face:notPerson:)` (a per-person rejection that
re-clustering respects), `confirm/move/split/dissolve`, `restore(ignored)` and `auto` labels from
`FaceMatching` — but the window exposes only global ignore and group-level "Not a person". Concrete gaps:

1. **No per-person "Not this person" in the UI.** `faces_not_person` is handled by `faceOp` but
   `people.js` never calls it; a wrong face in a named person can only be ignored globally or undone.
2. **No Suggested/Confirmed split.** `album(of:)` includes `auto` labels by default, so the person card's
   photo count includes suggestions; `FaceTags` counts only confirmed labels (`includeSuggested: false`),
   so the card and `tag:People/…` can disagree. The album should mark each photo and offer Confirm/Not this
   person, or the card should say "N confirmed, M suggested".
3. **No split/move/restore in the UI.** The backend has them; a face that is someone else cannot be moved
   from one person to another, and an ignored face cannot be brought back.
4. **Delete face data leaves the tags.** `delete_face_data` deletes `faces.sqlite` only; the
   `People/<name>` rows in `index.sqlite` survive as user-visible tags. It should clear `source LIKE
   'face:%'` too (a `digup faces forget-tags` step), or say that tags are kept.

The next UI patch is one PR: `faces_album` returns the label source, the person page renders
Confirmed/Suggested with Confirm / Not this person / Ignore, and `faces_split`/`faces_restore` are added
to `faceOp`; then `delete_face_data` clears the face-sourced tags.

### Order of work

1. #217 fix + regression (independent, small).
2. Port the engine files, `faces-rs`, the CLI command and the fork's tests; compile; run them.
3. Hooks: `Indexer` face step, `IndexService` backfill/prune/follow, `file_op` follow, idle gate.
4. `tag:` parser + tag bridge + pool search in `Searcher`/`SearchService`.
5. People window + Settings + `ask` whitelist.
6. Packaging, notices, live check on a copy of the real index.

`GATES-faces.md` holds the measurable gates. No step starts before its gate's check is written.
