# Tags: user scenarios, the reference products, and what the first pass missed

Written 2026-12-03, after the face review. The tag feature is v1: tags live in `index.sqlite`, embedded
metadata is read-only, and nothing is written to media files. This document asks what a person actually
does with tags, what the window offers, and where Diffractor, Lightroom, digiKam, PhotoPrism and Immich
set a bar we do not meet yet.

## Where the feature is in the UI

- **Side pane, one file:** Tags block with **Manage**, an Add box with autocomplete (`tag_counts`), the
  file's tags (user tags removable, embedded marked "From the file's metadata"), a star for Favorites,
  Favorites/Recent shortcut rows, prompt terms under "From the prompt", and the AI prompt details.
- **Batch bar:** **Tag:** adds one tag to every selected file. There is no batch remove, rename or merge.
- **Tag manager (modal):** all tags in the connected scope, with counts, a star, Rename (inline) and
  Delete (confirmed). Rename into an existing name silently merges. It shows no source, no tree, no
  search, no "show files", and no paging.
- **Result bar:** a tag chip filters; the chips' counts come from the tag pool. A tag chosen from a chip, a
  result, Recent or Favorites **does not change the kind filter** (an Images view stays Images).
- **Search:** `#` opens the tag autocomplete from `tag_counts` (`#Chl` → `People/Chloë Grace Moretz`), also over
  names with spaces and accents; choosing one adds a structured tag chip, and several chips are ANDed. `tag:Helena`
  still works for one-word tags; `tag:` with several words is not split into a multi-word tag — use `#` and choose.
  A tag-only query lists the tagged files newest first.
- **Adding a tag is the `+`:** in Recent and in the prompt suggestions the name filters and a separate `+` adds the
  tag to the open file. A manual `People/…` add says it is a tag only (Photos of a person come from faces).
- **Face tags:** a confirmed person writes `People/<name>` with source `face:<id>`; the side pane shows it
  as "Your tag" (no Remove), the manager can rename or delete it, and the face bridge recreates it on the
  next person change.
- **MCP / CLI:** `search.tag`, a read-only `tags` tool, `digup tags`, `digup search --tag`.

## What the reference products do

| Product | Model |
| --- | --- |
| **Diffractor** | Tags are file metadata: `dc:subject` with `exif:XPKeywords` beside it, IPTC keywords, container tags; `lr:hierarchicalSubject` keeps a Lightroom path. Edits are staged and read back; the Tags view has favourite/common/removable tags; search refinements offer tags from the matching items; history records `Tag: +beach`. Face names are **not** written as keywords. |
| **Lightroom Classic** | Hierarchical keywords, synonyms, keyword sets, private ("Will Export") keywords, import/export of the keyword list, spray can, autocomplete. |
| **digiKam** | Tag tree and tag manager: create/rename/delete/merge, drag and drop, synonyms, colour and icon, tag filters, batch assignment; reads/writes XMP. |
| **PhotoPrism** | Flat labels, albums, `label:` search, batch edit, automatic labels; no hierarchy or synonyms. |
| **Immich** | Flat tags and albums, a Tags page, batch assign; no hierarchy or synonyms. |
| **Windows** | File property tags (`XPKeywords`), Explorer details, no manager or tree. |

Diffractor's bar is the one that matters here: tags are the user's vocabulary, **in the file**, with a
hierarchy, favourites and history. Our v1 deliberately differs on the first point (DB-only) and has no
hierarchy, history or source-aware manager.

## Scenarios and what they found

1. **First tag on a photo.** Side pane → Add → suggests existing tags; good. A new tag is created
   case-insensitively; good. No length/character warning.
2. **Tag a batch.** Batch **Tag:** adds one tag to all; good. There is no **Remove tag** for a batch, and
   a partial failure (a file gone) is not shown per file.
3. **Suggestions from the prompt.** The side pane lists up to 12 terms from the positive prompt, minus
   quality/LoRA terms; good. There is no "not this" and no persistent dismissal, so a term the user
   rejected comes back; the dedup against existing tags is case-sensitive (`Beach` vs `beach` shows both).
4. **Exclude a wrong tag.** A user tag has Remove; an embedded tag has none (correct: it is the file's);
   a **face** tag has neither Remove nor a source label — it is called "Your tag" but cannot be removed.
   The only path is the People album (Not this person / Ignore), which is not discoverable from the tag.
5. **Rename.** Manager inline; a case-only rename works; rename into an existing name **merges silently**,
   with no count and no confirmation. Favourites and Recent keep the old spelling; a portable copy keeps
   localStorage but not the index.
6. **Delete.** Manager confirms; the files lose the tag; the tag row goes. Favourites/Recent keep it.
   Deleting an **embedded** tag is undone by the next scan (`replaceEmbeddedTags` re-adds it); deleting a
   **face** tag is undone by the next person change (`FaceTags.sync`). No tag undo/history.
7. **Hierarchy.** `lr:hierarchicalSubject` is stored as one flat tag `"People|Jane"` (the reader says so);
   the face bridge writes `"People/Jane"`. They are two tags for one person, and `tag:Jane` only resolves
   `/` by suffix, so it finds neither. No tree, no parent creation, no drag/drop.
8. **Synonyms/aliases.** None. A tag "vacation" and "holiday" are unrelated; a person's aliases do not
   appear in tags.
9. **Tag manager at scale.** All tags in one flat list sorted by favourite then count; no search, no
   filter by source, no tree, no paging; 1,000 tags is a scroll.
10. **Tag on a moved/deleted file.** Move keeps the row (and the tag); delete cascades; a deletion outside
    the app is visible after the next sync. Good.
11. **User tag over embedded.** Adding the same name makes the row `user` and removable; removing it
    deletes the row, and the embedded tag returns only on the next read. The user sees it disappear and
    then reappear.
12. **Face tag vs tags.** Naming a person adds `People/…`; the main window's tag list and datalist are
    cached and are not refreshed by the People window; the manager can rename/delete the tag and the
    bridge recreates it. Two owners, no source display.
13. **Tag syntax in the UI.** `#` with autocomplete and structured chips covers names with spaces; `tag:` remains
    for one-word tags (a multi-word `tag:` is a word search, not a tag). `tag:` + `code:` remains silent.
14. **Code index.** Tags live in the main index; `tag:` on a code query has no effect.
15. **Scope.** `tag_counts` is scoped to connected folders; a tag used only on an unplugged drive is not
    listed, and the manager looks as if it were gone.
16. **Persistence.** Tags survive `--reindex`; deleting the index loses them; nothing is written to XMP or
    a sidecar, so leaving DigUp Plus loses the tags (Diffractor writes them).
17. **Privacy.** Tags are in the index, not in media; the MCP `tags` tool exposes names and counts; the
    path-scoped read-only contract holds.

## What I missed, in priority order

1. **Hierarchy mismatch.** `People|Jane` (embedded, Lightroom) and `People/Jane` (our face tags) are the
   same person as two tags; `tag:Jane` finds neither `|`. Normalise on import (or resolve both) and add a
   tree before claiming hierarchy support.
2. **Source-blind manager.** Rename/delete applies to embedded and face tags; both are re-created. The
   manager must show `yours` / `from the file` / `from a person`, and protect the last two (or explain).
3. **Face tag removal.** The side pane cannot remove a `face:` tag; it is labelled "Your tag". The album
   path works but is not discoverable; the side pane should say "From a person" and offer the album.
4. **No tag undo.** Rename/delete/merge are immediate and destructive; Diffractor has history, faces have
   undo. At minimum confirm a merge with its count; better, journal tag operations.
5. **Suggestions cannot be dismissed.** A rejected prompt term returns; dedup is case-sensitive.
6. **Favourites/Recent stale.** Rename/delete/merge leave old names; the People window does not refresh the
   main window's tag cache.
7. **No batch remove/rename/merge.** Only batch add.
8. **Manager scale.** No search, source filter, tree or paging.
9. **No synonyms/aliases, colours, keyword sets, private tags.**
10. **No write/export.** DB-only v1; XMP/sidecar export is the portability feature Diffractor already has.
11. **`#` and `tag:`.** `#` autocompletes from the tag list and adds a chip; `tag:` is one word (a quoted span is
    still a phrase, not a tag); `#` + `code:` is not offered.
12. **Embedded shadow removal.** Removing a user tag reveals the embedded tag only after a rescan.

## Correction pass, 2026-12-03: honour the edit

The first proposal blocked Rename/Delete for `embedded` and `face:` tags and sent the person to another
window. That was wrong: the person already said what they want, so the store now persists the intent.

- **Imported tags.** Index schema 13 adds `tag_aliases` and `tag_mutes`. A rename records the alias;
  `replaceEmbeddedTags` maps the file's key to the new tag on every scan. A delete records a global mute; a
  per-file Remove records a file mute (file 0 is every file). Adding the tag back clears the file mute.
  `tag:` follows the alias, so the old name still finds the tag.
- **Face tags.** Faces schema 2 adds `person.tag_name`: NULL follows the person's name (`People/<name>`),
  `""` turns the tag off, a value is the person's own tag (a tag-manager rename, or another hierarchy). A
  tag-manager rename or delete updates it and the bridge follows; the person and the faces stay. The
  person card shows "Tag off — turn on" and restores it.
- **Side pane.** Remove works for every source: a `face:` tag rejects the person on that photo (the album's
  "not this person"), an `embedded` tag is muted, a `user` tag is removed; a user tag that matches a person
  also corrects that person. The chip says where it comes from.
- **Manager.** Rows show `N yours · N from files · N from people`, never disable Rename/Delete, and the
  delete text says what stays (people/faces, file metadata). A merge asks with the target's file count.
  Favorites and Recent follow a rename and drop a deleted tag.

Still open: tag undo/history, `A|B` → `A/B` normalization and a tree, synonyms/aliases, batch
remove/rename, prompt-suggestion dismissal, and XMP export (the last phase in `docs/tags-plan.md`).
