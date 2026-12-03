# Faces: user scenarios and what they found

Written before the correction pass of 2026-12-03. Each scenario is what a person actually does, what the
first port did, and what changed (or what is still open). The ported window is Rahul's Picasa-style page;
Diffractor's Unknown → Suggested review loop is the reference for "what a suggestion is", not the source
of the page.

## Scenarios

1. **First enable, machine in use.** Settings → "Recognize people in photos", then work while it scans.
   *Before:* the backfill waited for five minutes without input and the index helper could exit before
   that; the window only said "Still going". *Now:* the backfill runs while DigUp Plus is open, the worker
   is two threads at below-normal priority, the window says "Finding faces: N of M photos", and "Scan now"
   restarts the index service. *Open:* no explicit consent dialog beyond the Settings text; the scan still
   waits until indexing has nothing pending (new photos are scanned by the normal indexing hook).

2. **A small family: one or two photos per person.** No group ever reaches three faces from two photos, so
   nobody could be named. *Now:* "Single faces" lists faces no group holds; select one, type a name, and
   `enrol` makes the person (and the `People/…` tag). *Open:* no paging beyond 24 singles.

3. **Name a group; add it to someone already named.** Works (Name box, "or: this is…"). A mixed group is
   the weak spot: naming it assigns every face. *Now:* the group's "Show all" still offers a global ignore
   per face; correcting a face inside a named person is done in the person's album (next). *Open:* a way to
   split a group before naming it.

4. **A wrong face inside a named person.** *Before:* only a global ignore (which removes the face from
   every future suggestion) or Undo. *Now:* the album marks every photo Confirmed or Suggested and offers
   Confirm, **Not this person** (`faces_not_person`), Ignore, and **Someone else** (`faces_split` with a
   new name). *Open:* the album shows the first 120 photos; no paging.

5. **New photos of a named person.** The matcher writes `auto` labels. *Before:* the person's card counted
   them, the tag did not, and the album did not say which was which. *Now:* the card says "N confirmed,
   M suggested", the album badges each, and Confirm/Not this person updates the tag. *Open:* no separate
   Suggested tab; suggestions live in the album.

6. **Wrong merge or rename.** Rename is inline; merge is a select. *Now:* a person can be forgotten
   (`faces_dissolve`), and Undo still reverses the newest operation. *Open:* one-step undo only; no
   multi-step history.

7. **Copies of one photo.** *Before:* `contentKey` was nil, so a copy was another photo and two copies
   could satisfy the group's "two photos" rule. *Now:* the index's own pHash is the content key, the
   album counts the copies as one entry, and the `People/…` tag is put on the copies too. *Open:* pHash
   copies are grouped by exact fingerprint, not by a near-duplicate threshold.

8. **Move, rename, delete a photo.** `file_op` now follows the face rows (`FaceStore.follow`); a move
   keeps the person, a delete removes the faces and the tag. A rename outside DigUp Plus is followed by
   the index service's inode move. *Open:* a move made while the index helper is off is followed on the
   next sync, as before.

9. **Delete face data.** *Before:* `faces.sqlite` went, but `People/…` tags stayed in `index.sqlite`.
   *Now:* `digup faces forget-tags` clears every `source LIKE 'face:%'` row first, then the shell deletes
   the database; a manual `user` tag survives.

10. **A big library.** Groups list 60, "Show all" 80, album 120; clustering is O(n²). *Open:* paging and
    the centroid fallback (guard: >60 s or >20k faces).

11. **Two people with the same name; aliases.** The tag is `People/<name>`, so two Sam's share one tag;
    aliases exist in the engine but the window does not edit them. *Open:* a qualifier at naming time
    (`People/Sam (2)`) or aliases in the search surface.

12. **The model changes.** `needsScan` rescans, labels whose face cannot be reattached wait in
    `reviewList`; the window never shows that list. *Open:* a review list for orphan labels.

13. **The tag manager and manual tags.** `People/…` can be renamed or deleted there; the bridge recreates
    it on the next person change. The side pane's Remove writes only `source='user'`, so it cannot remove
    a face-sourced tag from a photo. *Open:* protect `People/…` in the tag manager, and let the album's
    Not this person/Ignore be the removal path.

14. **Videos, screenshots, per-folder choice.** v1 scans still photos (`kind == .image`), not videos or
    screenshots, and the faces setting is global: a folder whose look is off still gets faces in the
    backfill. *Open:* a per-folder faces bit and video key frames.

15. **Backup/export.** `index.sqlite` holds the tags, `faces.sqlite` the faces and names; a portable
    `data/` copy has both. There is no XMP/sidecar export. *Open:* export names to files, as Diffractor
    promises for a later release.

## What changed in this pass

- Backfill runs while the app is open; below-normal worker; "Scan now"; pending/total in the window.
- Singles can be named; one person from one photo is no longer a dead end.
- Album source (Confirmed/Suggested) with Confirm, Not this person, Ignore, Someone else; person Forget.
- pHash content key; copies count once and carry the tag.
- Delete face data clears the `People/…` tags.
- `unnamedGroups` uses confirmed labels only, so an auto suggestion no longer hides the rest of a group.
- Worker timeout 30 s + 5 s/photo instead of 120 s + 15 s/photo.

## Still open, in the order they hurt

1. Group/album paging and the O(n²) guard.
2. A separate Suggested queue (the album is a workable v1, not Diffractor's review page).
3. Same-name/alias model, and the tag manager/side-pane ownership rules.
4. Per-folder faces and video key frames.
5. The orphan-label review list after a model change.
6. Export to XMP/sidecar.
