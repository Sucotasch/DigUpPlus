<p align="center"><img src="docs/logo.png" width="96" alt=""></p>

<h1 align="center">DigUp Plus</h1>

<p align="center"><b>Describe it. Dig it up.</b><br>
Search the files on your computer by what's in them, with Google DeepMind's
<a href="https://huggingface.co/google/embeddinggemma-2">EmbeddingGemma 2</a>.</p>

<p align="center">A Windows-focused fork of <a href="https://github.com/ARahim3/DigUp">DigUp</a>: paged results, file
operations in the search window (move, copy, delete), index and model folders of your own, and portable Windows
builds. <a href="#this-fork-vs-upstream">What it changes over upstream</a>.</p>

<p align="center"><a href="https://github.com/Sucotasch/DigUpPlus/releases"><b>Download for Windows</b></a><br>
<sub>Free and open source. Everything runs on your computer.</sub></p>

<p align="center">
<a href="https://github.com/Sucotasch/DigUpPlus/releases"><img src="https://img.shields.io/github/v/release/Sucotasch/DigUpPlus?style=flat-square" alt="Latest release"></a>
<a href="LICENSE"><img src="https://img.shields.io/github/license/Sucotasch/DigUpPlus?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">English · <a href="README.ru.md">Русский</a></p>

<p align="center"><img src="docs/demo.gif" width="800" alt="DigUp's search panel on a Mac, on Windows and on Linux: a zebra in a video, a podcast minute, a clause in a lease, a dog on the beach in English, Bengali and Arabic, and code that opens in Zed."></p>

EmbeddingGemma 2 is the multimodal embedding model Google DeepMind released in October 2026. It puts text, images,
audio and video into one shared space: a photo of a dog on a beach lands next to the words "a dog on the beach", and a
recording of someone talking about sleep lands next to "where they talk about sleep". It understands more than 100
languages, it's open (Apache 2.0), and at 740M parameters it's small enough to run on a laptop.

DigUp brings that to the files on your computer. Pick the folders to search, and it
reads the pictures, PDFs, documents, recordings and videos in them. Then describe what you're looking for, in your own
words, and it finds the match, whatever kind of file it is.

**Contents:** [This fork vs upstream](#this-fork-vs-upstream) · [What you can find](#what-you-can-find) ·
[Tags](#tags) · [Video](#video) · [Private](#private) · [Install](#install) · [Using it](#using-it) · [What it reads](#what-it-reads) ·
[Code](#code) · [Agents](#agents) · [How it works](#how-it-works) · [For scripts](#for-scripts) ·
[Build from source](#build-from-source) · [FAQ](#faq) · [Contributing](#contributing) · [Thanks](#thanks) ·
[License](#license)

## This fork vs upstream

The engine is the same Swift code as upstream's: one `DigUpKit` behind the app shell, the same model, the same index
format, the same privacy rules. The macOS SwiftUI app stays in the tree as the reference behavior but isn't built
here. What this fork changes is what surrounds the engine:

- **Windows only, portable.** Upstream ships a macOS app with an installer and an updater; this fork builds a portable
  Windows folder — `DigUpPlus.exe` beside `helper\` — that runs from anywhere with no install step, no admin rights
  and no updater. Releases are cut by hand; GitHub Actions is off.
- **File operations.** The big results window can move, copy and delete the files it shows. Delete goes to the
  Recycle Bin; paths it refuses (too long) get a separate, explicitly confirmed permanent delete. A taken name becomes
  `photo (2).jpg` instead of an overwrite, and the index follows every change without reading the files again.
- **Results in Total Commander.** The window's results open as a list in Total Commander's panel (the same "feed to
  listbox" its own search does): the chosen files, the ones shown, or every result of the search, in DigUp's order. No
  plugin; a portable copy's `totalcmd.exe` is chosen in Settings → General → Total Commander.
- **Look-alike groups in Find similar.** Pictures that look alike (copies, resizes, re-compressed saves, a series of
  variants) fold into one cell with how many others it holds, in the grid and in the table; a click opens the group
  (`G` opens or folds the one under the cursor, `Shift+G` all of them), ticking the best match takes the whole group, and
  **Groups only** leaves the lone pictures out. The same can be turned on for every search in Settings → Search. A
  difference in percent (on the line, and in Settings) says how close two pictures must be. A normal search is unchanged.
  **Duplicate videos join the same line in the Video chip:** videos with the same sampled frames and length within 5%
  fold the same way (a trailer or short clip never joins the full film), with a 22% frame difference and a 14%
  close-copy preset. Missing video fingerprints are computed automatically in the background (at startup, while
  indexing is idle, and on **Index Now**), with progress in the bottom status line and tray; Difference accepts
  0–50% and visibly clamps larger values to 50%.
- **Folder rules that behave like a tree.** **Rules…** opens **Subfolders** first: a lazy, paged, filterable tree
  where each folder has its own checkmark and can have its own rule; explicit choices and own rules on a folder always
  beat the choices and rules above it. A subfolder rule opens prefilled with what it inherits, and **Use parent's
  rule** / **use parent** returns to inheritance. A thousand sibling folders do not become one endless page.
- **Tags with expressions.** Exact tags from your own labels, people, embedded metadata and AI prompts; a tag browser
  with hierarchy, sources, favorites, rename/merge, delete and undo; and a filter row with `∩` include, `+` union and
  `−` exclude, evaluated left to right. See [Tags](#tags).
- **A large look on hover.** Rest the pointer on a picture for a moment and it comes up at close to its own size, up to
  the window, with the file's name, kind, date, size and folder along the top, without changing the selection or taking a
  click; the pointer alone decides, and moving on puts it away. On a **folded** look-alike group — pictures or duplicate
  videos — the wheel over that card turns through the group's members (`3 of 17`) without opening it; once the group is
  open, each copy is its own card and the wheel is the list's. A PDF comes up as its page and a book as its passage, and the wheel turns through
  them (`Page 3 of 321`, `Part 35 of 576`); a video peeks as a player at its matched moment — it starts muted, with the
  usual video controls and the sound a click away, **Pin** keeps it up while the pointer moves, and **Save frame** takes
  the frame; the table's rows peek the same way. Space shows the selected result over the whole window — on a picture it
  opens the editor instead.
- **Pictures are edited where they are.** **Space** on a picture opens an editor: rotate left/right, flip, resize, crop
  or switch JPEG/PNG on the rail, with **Reset**, **Undo**, **Cancel** and **Save**. A JPEG turn is lossless, and Save
  writes the file in place. One operation at a time — asking for another asks Save / Discard / Keep editing; a format
  change writes `<name>.<ext>` and sends the original to the Recycle Bin.
- **The index and the model live where you point them.** Settings → Storage: use an index you already have in place
  (nothing is copied, and it is checked to open before it is chosen), move one to another disk, or point at model
  files you already downloaded.
- **A first run opens Settings, not a wizard.** Nothing has to be chosen before DigUp is usable, and nothing
  downloads by itself — the model asks first.
- **Exact phrases in quotes.** `"greenhouse hush"` finds the two words only where they stand next to each other in
  that order, not a page apart or swapped; punctuation and line breaks between them don't matter, case and accents are
  ignored as everywhere, several quoted spans must all appear, and the words outside the quotes search as they always
  did. The meaning vector reads the text without the quote marks, so nothing else about the search changes.
- **The words on pictures and scanned pages** (Windows, off until a folder's rule asks for it). Windows OCR reads
  them with the system language and with English, so a Russian screenshot with English code is found either way. A
  folder keeps two separate answers for pictures — **Images** (how they look) and **OCR** (their words) — and two for
  documents — **Documents** and **OCR Documents** (scanned PDF pages' text), so a picture read only for its words has no
  place in Images and a PDF kept only for its scans is an OCR result, not a document. The recognized text shows in the
  preview beside the file, selectable, with **Copy all**.
- **Each filter chip counts its own list.** Documents 174, Images 66, OCR 1, Video 16: one number per filter for the
  whole query, the same whichever view you are in, and equal to what that view lists — Images counts the two upper
  cosine layers, OCR the words search. A click no longer recomputes them, and OCR's number is there before you open it.
- **Paged results, no cap.** The window opens on the best 120 and appends the rest 300 at a time as you scroll or
  click **Show 300 more**, and there is no limit on how far it goes: the whole ranking of what is indexed stays
  reachable. A failed page turns the button into **Retry** without losing what's already loaded.
- **Images: the whole ranking, in cosine layers.** The Images filter drops the mixed score for the **best segment's
  cosine** — the best-matching region of a picture, moment of a video or stretch of audio — and pages the entire
  ranking instead of stopping at a cap. It is cut at fixed thresholds: cosine 0.648 and up is shown at once;
  0.600–0.648 folds under *N weaker matches* — close enough to be worth a look, not close enough to open unasked;
  anything below 0.600 folds away as *N hidden images* until you open it, which keeps the irrelevant tail out of
  sight without ever losing it. Files that matched by exact words stay on top whatever their cosine, and a query
  whose own scale sits low gets both thresholds dropped under its best image, so its results aren't all hidden.
  The thresholds are not frozen: Settings → Search sets how far a meaning match must stand out (the z-gate) and
  which layer profile the Images view uses (Standard, Loose, Strict).
  Scroll on its own only fetches the visible layer — the weaker tail waits for its fold or for the **Show 300 more**
  button, so a click never pulls in rows you can't see.
- **A keyboard-first results window.** Tab switches between the search field and the results, Del deletes the file
  under the cursor (the ticked ones, when some are ticked), Enter confirms the delete sheet, and the view stays on the
  file it was on across operations and index updates.

## What you can find

- "zebra in a video" opens the clip at the moment the zebra shows up
- "where they talk about sleep" jumps to that minute of a podcast
- "the clause about pets in the lease" shows the PDF page
- "a dog on the beach" finds the photo, and "payment declined error" the screenshot
- a search in English can find a note written in Bengali, Arabic or any of the model's 100+ languages, and the other
  way around
- "code: retry a failed call with backoff" finds the function in your projects, if you turn on code search
- `"greenhouse hush"` in quotes finds only those two words, next to each other, in that order

Exact words count too. Invoice numbers, error codes and names are matched as written, in file names and document text,
so a search gets both the meaning and the exact string. On a Mac that includes the text inside screenshots; on Windows
the words on any picture or scanned PDF page can be read too, once a folder's rule asks for it, and then they are
searched as the same exact text.

## What it looks like

![The search window on All files: a query, the filter chips with their numbers, and a preview](docs/window-all.png)

One query across kinds. Every chip carries its own number for the whole query and keeps it whichever view you are in,
and the pane on the right shows what matched — here the words Windows OCR read on a picture, selectable and copyable
with **Copy all**.

![The Images view: a grid of drawings and reference sheets in cosine layers](docs/window-images.png)

**Images** ranks pictures by their best-matching region's cosine and cuts them into layers: what's clearly close is
shown at once, the middle folds as *weaker matches*, and the rest waits behind *hidden images*.

![The OCR view: a quoted phrase and the picture's recognized text](docs/window-ocr.png)

A quoted span is an exact phrase: `"greenhouse hush"` finds those two words only where they stand next to each other,
in that order. In **OCR** the recognized text of the selected picture is shown as text — select it, right-click to
copy, or **Copy all**.

![An English query finding an English and a Russian lease, the Russian page in the preview](docs/window-documents.png)

The same query in English finds an English lease, a Russian lease, an Arabic library handbook and a Bengali guide: one
meaning space for all of them, and the page opens in the preview.

![The Russian lease page in the big preview](docs/window-preview.png)

**Space** shows the selected result over the window — the Russian page here, at its own size. On a picture it opens the
editor instead; **Save** writes the change in place.

### Hover, selection, tags and rules

![The hover peek: a car at close to its own size](docs/window-peek.jpg)

Rest the pointer on a picture for a moment and it comes up at close to its own size, up to the window, with the file's
name, kind, date, size and folder — no click, and the selection stays where it was.

![The hover peek on a PDF page](docs/window-peek-pdf.jpg)

On a PDF the peek is the page itself (`Page 1 of 44`), and the wheel turns through the pages.

A video peeks as a player at its matched moment: it starts muted (the sound button is right there), with the usual video
controls, **Pin** keeps it up while the pointer moves, and **Save frame** takes the moment on screen (the matched one
until it plays). The table's rows peek the same way — a picture, a video, a PDF page or a passage — without a click.

A video can give you the frame itself too: the result menu's **Save Frame at …** (named for the moment) and **Copy Frame**
take the matched one; the side pane's **Save frame** takes the matched moment before ▶ and the current one after; the big
view saves the current frame.

![Four pictures ticked, the file operations bar below](docs/window-batch.png)

Tick a group and the bar becomes the file operations: **Copy To…**, **Move To…**, **Delete** (to the Recycle Bin),
**Copy Paths**, and Total Commander.

![Audio found by its tags](docs/window-audio.png)

A folder can read its recordings by their tags instead of their sound: a title or an artist finds them, and the pane
shows the tags that matched — no decoding, no waiting.

![Settings → Folders → Rules](docs/settings-rules.png)

Rules on a folder: which kinds it holds, the **Images**/**OCR** pair for pictures and the **Documents**/**OCR
Documents** pair for PDFs, recordings by tags or by sound, the types to skip, and whether subfolders are walked.

## Tags

Tags are exact, user-controlled filters inside the search window. They live in `index.sqlite`; nothing is written into
the pictures, videos, audio files or sidecars, so removing the index removes the tags too.

**Where tags come from**

- **Yours.** Open a result's **Tags** block in the right column, type a name into **Add a tag** and press **Add**. With
  several results ticked, add or remove acts on the ticked files; **Tag…** in the batch bar adds one tag to every
  ticked file. Tags can contain spaces and `/` (for example `People/Helena`, `Places/Kyoto/Temples`).
- **People.** Naming or confirming a person in the People window writes `People/<name>` (source: that person). Two
  people with the same name share one tag; a person's aliases also find the tag. Removing a person's tag on a photo
  from the Tags block means "this photo is not this person", and the person's name/rename/alias follows the tag.
- **Embedded metadata (read-only).** XMP (`dc:subject`, `lr:hierarchicalSubject` with `|` normalised to `/`), IPTC
  keywords and EXIF `XPKeywords` are imported with the file and marked as coming *from the file's metadata*. Removing
  one hides it from DigUp Plus; the file itself is never edited, and a rename/delete is remembered for later scans.
- **Generated-image prompts.** For A1111, ComfyUI, SwarmUI/NovelAI and similar files, the positive prompt terms are
  offered under **From the prompt** as suggestions (`+` adds the tag, `×` dismisses that suggestion for that file);
  the full prompt and negative/parameters remain under **AI prompt**. Suggestions are not tags until you add them.

**Tag browser and editing**

- When no preview is available (start screen, empty results) the right column shows the **Tags** browser. The eye
  button toggles **Hide/Show Tags** or **Hide/Show Preview**; **Manage** in a file's Tags block, **More → Tags…** and
  **+ Tags…** in the expression row open the browser explicitly. **Esc** or **Back to preview** returns.
- The filter box narrows the list; `/` names are shown as a collapsible tree, with collection-wide counts and a source
  line (`N yours`, `N from files`, `N people, N photos`). A star marks a favorite and recent tags move to the front
  as you use them; favorites and recent are kept in this computer's browser preferences, not in the index.
- Click a tag to include it (`∩`), **Alt+click** to exclude it (`−`), **Shift+click** to add it as a union (`+`).
  Double-clicking a file-card tag chip, or using **Only this tag** in a chip or browser-row menu, replaces the filter
  with just that tag and clears the query field (the current view stays). Every browser row also has visible `−` /
  `+` buttons and a `⋯` menu for the same actions without modifier keys.
- **Rename** edits inline; renaming onto an existing name asks first and merges the files. **Delete** removes the tag
  from every file after confirmation (the files stay; metadata, faces and people are unchanged). **Undo** reverses
  the last rename/merge or delete. A user tag, an embedded tag and a person tag on the same file are distinct rows;
  removing one keeps the others.

**Filter expressions**

- Chosen tags appear as chips in a row above the kind chips, in application order, with their operators and the
  overall count. Click an operator to cycle `∩ → + → −`, click `×` to remove a chip, drag (or Alt+←/→) to reorder;
  after five chips the row folds into `+N more`; **Clear tags** empties only the tag expression, not the query field.
- Evaluation is strictly left to right: `S = T1`, or `all \ T1` when the first term is `−`; each following `∩`
  intersects, `+` unions and `−` subtracts. The `+`/`−` signs apply inside the result of the preceding terms.
  Examples: `red ∩ black`, `red + black`, `red − black`, first `−red` = everything except red, `−red −black` =
  everything except red or black. `a − a` is empty; a leading `+` becomes `∩`; `+ -` is not valid syntax.
- Typing `#` opens tag autocomplete (case- and accent-insensitive; a sign before `#` sets the operator, as in `-#red`
  or `+#red`); Enter picks the highlighted tag. `tag:Name` works for a one-word tag and becomes an expression chip on
  a committed search (Enter, Refresh, a filter click); `-tag:Name` excludes, while `tag:-red` is the literal tag name
  `-red`. Multi-word tags and hierarchy names are easiest through `#` suggestions or clicking a tag.
- Words in the search field and the tag expression combine as `query ∩ expression`. A tag-only search is a flat list,
  newest first, without the meaning model; `code:` ignores tags and adding a tag leaves code-search mode. The
  expression is kept across later pages, hidden/weaker layers, Total Commander lists and look-alike groups.

## Video

**How a video is indexed**

- **Full decode (accurate, default).** ffmpeg samples a frame about every 3 seconds (more often for a short clip,
  adjusted by the frame limit), keeps a frame only when it differs from the previous kept frame (a near-identical
  8×8 average hash within 4 bits extends the previous moment), and embeds each kept frame with its time. A search
  therefore points at the scene where the words "zebra in a video" match. **Max frames per video** (300, 600 or
  1200, default 1200) spreads/limits the samples over the whole duration.
- **Keyframes only (fast).** Only the container's keyframes are decoded (`-discard nokey` or `-skip_frame nokey`,
  chosen per container/codec); on long H.264/VP9/AV1 MP4 files this is about 7–20× faster. It falls back to full
  decode for clips under 60 seconds, unsupported container/codec pairs, dense/all-intra keyframes and errors. If
  there are more keyframes than the limit, keyframes evenly spaced through the clip are kept; short clips and normal
  files keep their whole timeline covered.
- **Read the video's soundtrack.** On by default. The audio is read in overlapping 30-second windows (25-second hop),
  so "where they talk about sleep" opens at the matching moment. Turn it off to skip audio decoding and speed up
  silent or music-only videos: visual search still works, spoken-word search will not find that video.
- All three are per-folder **Rules** fields (Settings → Folders → Rules), inherited through the subfolder tree and
  overridable on any subfolder. Defaults are full decode, 1200 frames and soundtrack on. The same values are
  available to the CLI as `--video-scan full|keyframes`, `--video-max-frames N` and `--video-no-sound`.

**Frames, moments and previews**

- Search results point to the matched time in a video; Enter opens it in VLC, mpv or MPC-HC at that moment when one is
  installed (otherwise the file opens from the start), and the preview/peek player starts at the matched moment.
- Hovering a video result opens a muted player at the matched moment, with normal video controls, a sound button,
  **Pin** and **Save frame**. On a folded duplicate-video group, the wheel cycles the group's videos (`1 of 3`,
  `2 of 3`, wrapping around) without opening it; an open group is a normal list and the wheel scrolls.
- **Save frame**/_Save Frame at …_/_Copy Frame_ take the matched frame or the current one: the result menu saves or
  copies the matched frame, the side pane saves the matched frame before Play and the current frame after, and the big
  preview saves the current frame. **Frames…** extracts up to 120 JPEG stills (every second or evenly, original size
  or 1280 px) into a folder beside the video, and **Contact sheet…** builds one JPEG with up to 24 frames in a 4-column
  sheet; existing files are never overwritten (names get `(2)` etc.).

**Duplicate videos**

- In the **Video** view every search shows the **Duplicate videos** line: videos whose 16 sampled frames (taken at
  fixed fractions of the running time, 520-byte fingerprint) are within the difference threshold and whose durations
  are within 5% fold into one card with a `+N` badge. The default is **22%**; **14%** is the close-copy preset for a
  re-encode or small watermark, and the Difference field accepts 0–50% (larger typed values visibly clamp to 50).
  A trailer, short clip, 4:3 crop or unrelated video of the same length does not join the full film.
- Fingerprints are computed automatically in the background on launch, while indexing is idle and with **Index
  Now**; progress appears as **Reading video fingerprints · X of Y** in the bottom status line/tray. The group line
  only shows counts or **Checking duplicate videos…**. Opening a group shows its members as ordinary results; clicking
  the badge or **G** / **Shift+G** folds or opens it, **Groups only** hides videos with no duplicate, and the group
  supports selection, Move To/Copy To/Delete, Open and Total Commander like any other results. Video grouping settings
  (on/off, threshold, grouping in every search) are in **Settings → Search**; fingerprints survive re-indexing when
  the recipe is unchanged and are recomputed when a video changes.

## Private

Nothing you index leaves your computer. DigUp Plus goes online only to download the model once, when you open its
releases page, or when you press **Check Engine Status** for the embedding engine. No automatic update check, no account,
no telemetry.

## Install

**Windows.** Download `DigUpPlus-x.y.z-windows-x64.zip` from
[Releases](https://github.com/Sucotasch/DigUpPlus/releases), unpack it anywhere and run `DigUpPlus.exe`. Nothing is
installed, so no admin rights are needed: the helper, llama.cpp's libraries, PDFium, the Swift and C++ runtimes and
ffmpeg sit in the `helper` folder beside the app. Windows may say it doesn't recognize the app, because it isn't
signed yet: choose More info, then Run anyway. It needs 64-bit Windows 10 or 11.

The zip is portable: settings, logs, the index and the model live in `data` inside the folder you unpacked (Settings →
Storage shows it), so a new zip can replace the old one without re-indexing. To keep that folder somewhere else, launch
`DigUpPlus.exe --data <folder>` (or set `DIGUP_DATA`).

1. Open DigUp Plus. The first start opens **Settings** and stops there: nothing downloads and nothing is indexed
   until you choose.
2. **Settings → Storage** is where the model and the index live. The model is two files, 865 MB, downloaded once:
   pick the folder (**Change Folder…**; `data` beside the app by default) and press **Download Model…** — it asks
   before it starts and shows the progress — or **Use Model Files…** to point at the two GGUF files you already
   have. The same tab holds the index: **Use Existing Index…** adopts an index you already have where it is (nothing
   is copied, and it is checked to open first), **Move Index Folder…** moves it to another disk; by default the
   index lives in `data`.
3. **Settings → Folders** is what gets indexed: **Add Folders…** whole folders, or open one and tick only some of
   its subfolders. Each choice shows how long the first pass will take, measured on your computer. Once the model is
   in place, the first pass starts on its own; after that a new file is searchable a few seconds after it lands.
4. Press **Ctrl+Shift+Space** in any app and describe what you're looking for.

DigUp Plus doesn't update itself. Settings → General shows the version and opens the releases page; a new zip replaces
the old folder.

**Updating.** For a first install take the full package. When a release's notes say the helper is unchanged, its
small `-shell-only.zip` carries just `DigUpPlus.exe`: close DigUp Plus, drop it into your unpacked folder beside
`helper\`, and you're done — nothing else moves, and your `data` folder stays as it is. The exe refuses to run with a
helper from a different generation, so a mismatch can't happen silently; if it ever asks for the full package, take
the full package.

## Using it

| Key or gesture | What it does |
|---|---|
| Ctrl+Shift+Space | Opens the search panel from any app (you can change it) |
| ↓ ↑ | Moves through the results, and takes the keyboard out of the search field with it (Tab or a click on the field brings the caret back) |
| Enter | Opens the result: PDFs at the page, recordings and videos at the moment, code in your editor at the line |
| Space | A big preview on a page, a video or a book; on a picture, the editor (Save writes in place) |
| Hovering a result | A larger look at it — up to the window's size, without changing the selection or taking a click; a video's matched moment in a player (starts muted, usual controls, Pin, Save frame); the table's rows too; on a PDF or a book the wheel turns pages or passages |
| Ctrl+Enter | Shows it in Explorer or your file manager |
| Ctrl+C (⌘C on a Mac) | Copies the file, to paste anywhere |
| Ctrl+O (⌘O on a Mac) | The same search in a bigger window, with a picture grid and filters |
| Clicking a picture | Moves the preview cursor; ticks nothing (the box on the picture, or Ctrl/Shift+click, ticks) |
| Shift+arrows | Extends the ticked range, a row at a time in the grid |
| Alt+click | Lets go of that look-alike group's ticked files (Find similar) |
| Insert / Ctrl+A | Selects results in the big window to copy, move or delete (Ctrl+A outside the search field) |
| Tab | Switches the keyboard between the search field and the results (big window) |
| Del | Deletes the file under the cursor, or the ticked ones; Enter confirms the Recycle Bin sheet |
| Right click → Find similar | Searches by that file's own picture: the closest matches in the collection, with the picture itself first |
| G / Shift+G | Opens or folds the look-alike group under the cursor, or every group (Find similar) |
| Ctrl+1…6 | The big window's views: Images, OCR, Documents, Video, Audio, All files |
| F5 / F6 / F8 | Copy To… / Move To… / Delete the selected files (Windows) |

DigUp Plus lives in the tray, where you can see how indexing is going,
pause it, or open Settings. **Index Now** — in the tray, the window's menu and Settings → Folders — starts indexing at
once and at full speed, even while paused or outside the hours set for it; that run keeps the full speed, then Pause or
the schedule comes back. Opening it from the Start menu or your app list shows the search window, which opens on
the **Images** view — the fork's home ground: the whole picture ranking in cosine layers, paged as deep as it goes.
The **All files** view (the last chip, Ctrl+6) ranks everything by the mixed score and is where a query that mixes
kinds — a receipt, a lease page, a photo — shows its best across all of them. Every chip carries its own number for the
whole query and keeps it whichever view you are in; in the **OCR** view the words a picture or a scanned page had are
shown beside the result — selectable, right-click to copy, or **Copy all**.

Closing the window with its **X quits DigUp Plus outright** (indexing pauses and resumes on the next start).
**Esc** and **Ctrl+W** put the window away into the tray instead — the app keeps running and indexing.

On Windows, the big window can move, copy and delete the pictures, screenshots, video and audio a search shows:
tick the ones you mean with the box on the picture (or Ctrl/Shift+click, or Ctrl+A) and use the bar under the results
or the right-click menu. A plain click only moves the cursor and the preview, so opening, dragging or simply looking at
a picture chooses nothing; a right-click acts on the file under it — or on the whole ticked set when that file is one of
them — and never changes the selection either. A name that's taken gets a number
(`photo (2).jpg`) instead of overwriting a file; Delete goes to the Recycle Bin, and the confirmation sheet opens with
the keyboard on the delete itself (Enter confirms, Escape keeps the files). If a path is too long for the Recycle
Bin, DigUp lists the affected folders and offers a separate permanent delete only after you confirm that it cannot be
undone — there Enter keeps the files, and only the click deletes. Moving or deleting updates the index without
reading the files again, and a copy that lands in a folder you search is indexed like any new file.

Each folder in Settings → Folders also takes its own **Rules**: what kinds it holds, its **Videos** reading (full
decode or keyframes only, max frames, soundtrack), how recordings are read (by tags, by sound, or both), types to skip,
and its **Subfolders** tree. **Read subfolders by default** off is “top level only”; a subfolder checked explicitly or
given its own rule is still read and its branch is followed, and anything set on a folder beats every setting above it.
Subfolder rules open with the inherited values already chosen, and **Use parent's rule** returns to inheritance.
Changing a rule re-syncs that folder: files the new rule leaves out drop from the index, and they come back when the
rule does. **Rescan** and **Re-read** re-run a folder on demand, and **Find similar** in a result's right-click menu
searches by that file's own picture.

If Total Commander is installed (or you point Settings → General → **Total Commander** at a portable copy's
`totalcmd.exe`), the bar under the results gains **Selected to TC** and **All to TC**. The first sends the ticked
files — or the ones shown, when nothing is ticked — the second the whole ranking of the search, loaded pages or not,
in DigUp's order. They arrive as a fed list in Total Commander's panel, so F3, copy, move and delete work on them as
usual and the index catches the changes; a new tab is the default, and the active panel can take them instead.

**Find similar** (a result's right-click menu) groups what it finds by look as well as by meaning: pictures with the
same composition — a copy saved twice, a resized or re-compressed version, a series of variants — fold into one cell
with a **+N** badge, in the place of their best match. It works in the grid and in the table (the badge sits beside the
name there). A click opens the group, **Expand all** opens every one, and the keyboard has the same two moves: **G** on
the group under the cursor, **Shift+G** for all of them. The same grouping can be turned on for **every search** in
Settings → Search (off by default, so a normal list stays as it is), and then the line above the results carries the
switch, the difference and **Groups only** everywhere. Ticking a group's best match takes its copies with it — one
click for the whole group — and unticking any file, the best match included, leaves the rest: keeping one copy and
deleting the others is two clicks. When the best match is dropped while copies remain chosen, its box goes **grey**
(partial, not empty) and one more click on it clears those copies. **Alt+click** on any picture of a group lets go of
just that group's ticked files, leaving the rest of the selection alone. Folded copies stay chosen, the badge says how
many (`16 of 17 chosen`), and the delete sheet says when a group goes whole. **Groups only**, on the line above the
results, leaves the pictures that look like nothing else out of the list. Independent of meaning, the grouping compares a 256-bit visual fingerprint of
each picture, so
resizing, re-compression, a monochrome copy and a change of brightness stay together while a crop does not. How close
two pictures must be is **Difference** on that line, with **6%** and **33%** beside it (and the same number in
Settings → Search): a percentage of the fingerprint's 256 bits, 6 by default — measured: a resized or re-compressed copy
is under 2%, a 5% crop past 25%, a series of shots from 33%. The line also shows the count while in that mode; a normal
search has neither.

A few things differ by system:

- On a Mac, a video opens at its moment in QuickTime Player (macOS asks once whether DigUp may control it) or IINA,
  and a PDF opens in Preview with your words in its search. On Windows and Linux, PDFs open at the page in your PDF
  viewer if it's one that can be told a page (Edge, Chrome, Firefox, Acrobat, SumatraPDF, Evince, Okular), and
  recordings and videos at the moment in VLC, mpv or MPC-HC. Other apps open the file from the start; the big
  preview plays it from the moment either way.
- On GNOME and KDE under Wayland, which don't let apps set their own shortcuts, DigUp adds Ctrl+Shift+Space to the
  desktop's keyboard settings during setup, and you change it there. On other Wayland desktops, Settings shows the
  command to give a shortcut of your own.
- On GNOME, the tray icon needs the AppIndicator extension, which Ubuntu includes. Without it, the window's ⋯ menu has
  the same items.

## What it reads

Only the folders you choose:

- pictures and screenshots (JPEG, PNG, HEIC, WebP and more), by what they show — and, with OCR on for the folder
  (Windows), by their text too; a Mac reads screenshots' text by default
- PDFs, page by page, scans included. A long one gets its first 30 pages right away and the rest once everything
  else is in (up to 5,000 pages a file), while the computer is idle; scanned pages' text is read too when a folder's
  **OCR Documents** asks for it
- documents: txt, md, typ, rtf, docx, odt, html, and on a Mac doc, long ones the same way. Text that's mostly numbers,
  like a data export, is matched by its exact text only
- books: fb2 (UTF-8 or Windows-1251) and epub; a zip archive is one result holding the text of every readable file
  inside it
- spreadsheets and presentations: xlsx, ods, pptx and odp, read for their text: each sheet's name and rows, each
  slide's text and speaker notes
- audio of any length: the model listens to 30 seconds at a time, so DigUp takes overlapping 30-second windows and a
  match points to its moment. A folder can instead read recordings by their tags only (title, artist, album, genre,
  year) with no decoding and no audio embedding
- video of any length: full decode samples about one frame every 3 seconds and keeps one per shot, or **Keyframes
  only** decodes just the container's keyframes for speed; at most 300/600/1200 frames are kept per video, and the
  soundtrack is read like audio unless turned off (see [Video](#video))

Outside the folders you pick for code search, it never reads code, and inside a code project (a folder with `.git`,
`package.json` and the like) it reads only screenshots. It never reads keys, certificates, password files, hidden
folders like `.ssh`, apps or caches. It skips folders that look like datasets, and never downloads files that only
live in the cloud (iCloud on a Mac, OneDrive on Windows). You can skip more folders or file types in Settings. DigUp
never uploads your files. On a Mac it only reads them; on Windows it changes, moves or deletes only the results you
choose in the big window. Delete goes to the Recycle Bin; a path the Recycle Bin can't take gets a separate permanent
delete only after an explicit confirmation.

The first pass happens once. On a Mac it takes a few minutes for a few hundred files and can take an hour for a big
Downloads folder. On Windows and Linux, DigUp runs the model on the graphics card where that's faster and on the
processor otherwise; on a processor alone a picture takes a few seconds (about five on a 2017 laptop's Core i5), so a
large photo library can take hours, which is why setup shows the time first. After that, a new file is searchable a
few seconds after it lands. The last pages of long books and PDFs are read in the background **only while the computer
is idle** — five minutes without keyboard or mouse input — and stop as soon as you're back, so they never compete with
your work; the status line says how many are left. While you are at the computer, video and audio decoding gives way —
one thread instead of every core — but files you have just added (a new folder, the first run) read at full speed, and
**Index Now** reads the rest now. A file whose reading runs away is set aside and tried again later (an hour, then a
day after each further stop) instead of being marked broken; Settings → Folders says how many will be tried again.

## Code

EmbeddingGemma 2 reads code too, so DigUp can search your projects. Code search is off until you turn it on, in
Settings → Code or during setup, for the folders you pick. Each repo shows how long reading it takes and how much room
its index needs. Then start a search with `code:` and say what the code does, or type a name that's in it:

- "code: retry a failed call with backoff" finds the function, whatever it's called
- "code: refreshAccessToken" goes to the line that defines it, not the places that call it
- "code: plot how many examples each class has" finds the notebook cell

Results open in your editor at the line: Zed, VS Code, Cursor, Sublime Text, JetBrains IDEs and a few more, Xcode on
a Mac and Notepad++ on Windows (pick one in Settings). Code has an index of its own and never shows up in other
searches. DigUp reads source files, notebooks (without their outputs) and a repo's own docs. It skips what git
ignores, vendored and generated code, data files, and anything that looks like a key or a password. While you're
working on code, the index catches up a minute after things go quiet.

On a Mac, reading code takes about 20 seconds for a small app, and about 20 minutes and 130 MB of index for all of
llama.cpp.

## Agents

Claude Desktop, Claude Code and Cursor can search your files themselves through an MCP server built into DigUp Plus.
It is read-only: an agent can search this index and read a window of the text of files already in it, and nothing else —
no writes, moves or deletes, and no file outside the folders you chose. Settings → Storage → Agents copies the config
(its command, index, folders and model location) for the agent you use; `docs/agent-access.md` has the tools, limits and
scope.

## How it works

```
your folders ─► readers that turn files into pictures, text and sound
             ─► EmbeddingGemma 2 on llama.cpp, in a helper process that quits when it's done
             ─► one SQLite file: a vector for every picture, page, passage, video frame and 30 s of sound,
                plus a keyword index (code search keeps a second one, for code)
your words   ─► the same model's text part (~250 MB, only while you search) ─► nearest vectors + exact words
```

DigUp runs ggml-org's 8-bit build of EmbeddingGemma 2 through [llama.cpp](https://github.com/ggml-org/llama.cpp): on
the Mac's GPU with Metal, and on Windows and Linux on the GPU with Vulkan when a quick check at setup finds it faster
than the processor and getting the same results. Every vector lives in the same 768-dimensional space, which is why
one query can rank a video frame against a PDF page. A search embeds your words in milliseconds and compares them with
everything in the index. Exact-word matches get a boost, because no embedding holds an invoice number exactly.

The search engine is the same Swift code on every system. On a Mac it reads files with macOS's own frameworks (ImageIO,
PDFKit, AVFoundation, and Vision for the text in screenshots) and the app is SwiftUI. On Windows and Linux it reads
them with PDFium, ffmpeg, stb and miniz, and the app around it is built with [Tauri](https://tauri.app).

The index remembers which model version made its vectors. An update that leaves the vectors unchanged keeps your
index, and a test checks every llama.cpp update against stored reference vectors before it ships.

## For scripts

The engine is also a command-line program: `helper\digup.exe` in the unpacked folder, or `digup` built from source. It
takes the index folder with `--index` and the model from `DIGUP_MODELS`:

```powershell
$env:DIGUP_MODELS = ".\data\models"

# what a folder would cost to index, without indexing it
.\helper\digup.exe estimate "D:\Photos" --index ".\data\index" --json

# the same ranking the window shows, for a script
.\helper\digup.exe search "clause about pets" --index ".\data\index" --kind pdf -n 20 --json

# look-alike fingerprints for pictures indexed before Find similar knew them
.\helper\digup.exe phash --index ".\data\index" --threads 6

# a chosen folder moved: rewrite its rows without re-embedding (without --apply it only reports)
.\helper\digup.exe repick --index ".\data\index" --from "D:\Old" --to "E:\New" --apply

# the MCP config for an agent (the tools and their limits: docs/agent-access.md)
.\helper\digup.exe mcp --index ".\data\index" --root "D:\Documents" --print-config claude-desktop
```

`digup --help` lists the rest — `status`, `speed`, `eval`, `forget`, `download-model`, the helper services.

## Build from source

```sh
git clone https://github.com/Sucotasch/DigUpPlus && cd DigUpPlus
git switch main                   # this fork's default branch
scripts/fetch-vendor.sh           # SQLite, stb, miniz, PDFium (hash-pinned)
scripts/build-llama.sh            # llama.cpp at a pinned tag, with a one-line patch (a few minutes)
scripts/build-ffmpeg.sh           # in MSYS2's MINGW64 shell
swift build -c release && swift test           # tests: python .build/swift_test.py
scripts/package-portable.sh       # → shell/src-tauri/target/release/DigUpPlus.exe (+ helper, portable.txt)
```

You'll need Swift 6.4, Rust and Node, and Visual Studio's C++ build tools, with the commands run in Git for Windows'
bash inside a developer environment. `docs/development-guide.md` has the Windows steps in full, including the tests
and the live runs. This fork's releases are the portable zip, cut by hand: upstream's `scripts/package-windows.sh`
(NSIS installer) and `scripts/package-linux.sh` (.deb and AppImage) are not part of it, and [the packages
workflow](.github/workflows/packages.yml) that documents what each system needs is disabled here.

There's also a command-line tool, `.build/release/digup`, that indexes, searches and runs the evals from the terminal
(`digup --help`). `scripts/make-testbed.sh` builds a folder of test files to try it on on a Mac (it needs ffmpeg), and
`evals/` holds the queries ranking changes are measured with.

## FAQ

**How is this different from Spotlight or Windows Search?** They find files by their names, text and metadata. DigUp
also finds them by what they show or say, and takes you to the page or moment. They work fine side by side.

**What's different on Windows and Linux?** The search is the same: the same model, the same results. On Windows the
words inside screenshots and scanned PDF pages are read by Windows OCR when a folder's rule turns on **OCR** /
**OCR Documents** (the system language and English are both tried); text inside generated images and ordinary
pictures likewise goes through that rule. Old Word `.doc` files, RAW photos and SVG pictures are still read only on
a Mac.

**Why is the download 865 MB?** That's the model: the text part (310 MB) and the image and audio encoders (555 MB).
The app itself is about 20 MB on a Mac. This fork's portable zip is about 470 MB, mostly the CUDA runtime the helper
carries so the model runs on NVIDIA cards; upstream's smaller packages use the GPU through Metal or Vulkan.

**Will it slow my computer down?** Only the first pass is heavy. After that it reads new files only. The model runs in
a separate process that quits when it's done, and the search side only loads while you're searching.

**Which languages?** The model knows more than 100, and DigUp searches in all of them, across languages too. The evals
cover only English, Bengali and Arabic because those are the languages of the files DigUp was tested on, and Google
notes that the model isn't equally strong in every language. Two limits apply to exact words, not to meaning: the
text inside screenshots and scans is read by the operating system's OCR — Apple's on a Mac (about 25 languages) and
Windows OCR on Windows when OCR is enabled — and languages written without spaces, like Chinese, Japanese and Thai,
aren't split into words.

**How do I remove it?**
Quit DigUp Plus from its tray menu and delete the folder you unpacked — that is everything: settings, logs, the
index, the model and even the webview's own files live in `data` inside it. Nothing is written elsewhere, except the
open-at-login entry, which is a Run key in the registry — turn that off in Settings → General first if you used it.

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md) first: it asks for an issue
before the code, and for a change that moves what search returns, before/after numbers from the queries in `evals/`,
so the ranking can be seen to hold.

## Thanks

This fork builds on [DigUp](https://github.com/ARahim3/DigUp) by
[ARahim3](https://github.com/ARahim3) (MIT): the engine, the design and most of the code come from the original
project — the changes this fork makes on top of it are listed
[above](#this-fork-vs-upstream), and the copyright notice in [LICENSE](LICENSE) is the original's.

DigUp is built on [EmbeddingGemma 2](https://huggingface.co/google/embeddinggemma-2) by Google DeepMind (Apache 2.0)
and [llama.cpp](https://github.com/ggml-org/llama.cpp) (MIT). The app is built with [Tauri](https://tauri.app) (MIT or
Apache 2.0) and reads
files with [PDFium](https://pdfium.googlesource.com/pdfium/) (BSD), [FFmpeg](https://ffmpeg.org) (LGPL),
[stb](https://github.com/nothings/stb) (public domain) and [miniz](https://github.com/richgel999/miniz) (MIT). Their
license notices ship with the app.

DigUp isn't affiliated with Google, Apple or Microsoft. Gemma is a trademark of Google LLC; Mac and Spotlight are
trademarks of Apple Inc.; Windows is a trademark of Microsoft Corporation.

## License

MIT — the same license as the original DigUp. [LICENSE](LICENSE) carries the upstream copyright notice (© 2026
Abdur Rahim), which this fork's changes inherit; the third-party notices ship with the app
(`THIRD-PARTY-NOTICES.txt`).
