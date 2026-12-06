// DOWNSTREAM-FORK (2026-11-18): DigUp's People window (docs/person-recognition.md §10), after Picasa's "name this face". The index helper finds
// faces and groups the similar ones; here a group is shown as a few of its faces and the person says who it is. Everything goes to
// search-service as `faces_*` questions. Faces are cut out of the photo here: the boxes are in the coordinates of the picture the face
// program read (the photo at most 1024 px on its longer side), so a larger photo is scaled down to that before the cut.
"use strict";

const tauri = window.__TAURI__;
const ask = (request) => tauri.core.invoke("ask", { request });
const invoke = (command, args) => tauri.core.invoke(command, args);
const fileURL = (path) => tauri.core.convertFileSrc(path);
/// The helper's answer as an `img` source: a session-folder file for a small copy, a data URL for a bigger preview
/// (the search helper keeps no big file). `results.js` has the same name for its pages.
const renderURL = (reply) => {
  if (reply?.data) return `data:image/jpeg;base64,${reply.data}`;
  if (!reply?.image) throw new Error("the helper made no picture");
  return fileURL(reply.image);
};
const $ = (id) => document.getElementById(id);

const PICTURE_SIDE = 1024;
const isWindows = /Win/.test(navigator.platform);
let tab = "groups";
let people = [];
/// null until `settings_info` answers; false shows the "turn it on" card instead of the tabs' errors.
let facesOn = null;
/// Total Commander's program, from `settings_info`; null hides its two buttons.
let tc = null;
/// The source picture's displayed size, from the helper's render: a face crop has the face box and the file's size
/// and date, not the whole picture's width and height.
const photoInfo = new Map();

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (key === "class") node.className = value;
    else node[key] = value;   // properties, handlers (onclick…) included
  }
  for (const child of children) node.append(child);
  return node;
}

function say(text, isError = false) {
  $("message").textContent = text;
  $("message").style.color = isError ? "#c4441c" : "";
}

const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

// MARK: Pictures

const direct = /\.(jpe?g|png|gif|webp|bmp)$/i;
const pictures = new Map();   // path -> Promise<HTMLImageElement>
let loading = 0;
const waiting = [];

function slot() {
  return new Promise((resolve) => {
    const go = () => { loading += 1; resolve(); };
    if (loading < 4) go(); else waiting.push(go);
  });
}
function release() {
  loading -= 1;
  const next = waiting.shift();
  if (next) next();
}

function picture(path) {
  if (pictures.has(path)) return pictures.get(path);
  const promise = (async () => {
    await slot();
    try {
      let source = fileURL(path);
      if (!direct.test(path)) source = renderURL(await ask({ op: "render", path, kind: "image", pixels: PICTURE_SIDE }));
      const image = new Image();
      image.src = source;
      await image.decode();
      return image;
    } finally {
      release();
    }
  })();
  pictures.set(path, promise);
  promise.catch(() => pictures.delete(path));
  // The window holds the pictures it is showing, not every one it has shown.
  if (pictures.size > 48) pictures.delete(pictures.keys().next().value);
  return promise;
}

/// Draws a face, with a margin, into a square canvas.
function drawFace(canvas, crop) {
  const size = 144;
  canvas.width = size;
  canvas.height = size;
  picture(crop.path).then((image) => {
    const longer = Math.max(image.naturalWidth, image.naturalHeight);
    const toPhoto = longer > PICTURE_SIDE ? longer / PICTURE_SIDE : 1;
    const side = Math.max(crop.w, crop.h) * 1.5 * toPhoto;
    const cx = (crop.x + crop.w / 2) * toPhoto, cy = (crop.y + crop.h / 2) * toPhoto;
    canvas.getContext("2d").drawImage(image, cx - side / 2, cy - side / 2, side, side, 0, 0, size, size);
  }).catch(() => {});
}

function faceCanvas(crop) {
  const canvas = el("canvas", { title: crop.path.split(/[\\/]/).pop() });
  canvas.dataset.face = String(crop.id);
  drawFace(canvas, crop);
  canvas.ondblclick = () => openPath(crop.path);
  peekOnHover(canvas, { path: crop.path, kind: "image", size: crop.size, modified: crop.modified,
                         info: photoInfo.get(crop.path) });
  return canvas;
}

// MARK: The whole picture

/// Space opens the results window's own sheet: its name and size, Open and Close, and for a JPEG or PNG its picture
/// editor (rotate, flip, crop, resize, format, undo). The arrows move through what the tab shows while no edit is
/// pending; the editor owns the keyboard while it is, exactly as in the results window.
let lightbox = null;
let lightboxItems = [];
let lightboxAt = 0;
let albumPerson = null;   // the person whose album is open, for a refresh after an edit

function closePictureElement() {
  if (lightbox) lightbox.remove();
  lightbox = null;
}

function closePicture() {
  PicturePreview.reset();
  closePictureElement();
  lightboxItems = [];
  lightboxAt = 0;
}

/// The results window's Enter and double-click: the file in the app that owns it, not an internal viewer.
function openPath(path) {
  invoke("open_path", { path }).catch((error) => say(String(error), true));
}

function openPicture(path, crop = null) {
  hidePeek();
  const items = tab === "groups"
    ? [...faceTiles.values()].map((tile) => ({ path: tile.crop.path, crop: tile.crop }))
    : [...photoTiles.keys()].map((shown) => ({ path: shown, crop: null }));
  let at = items.findIndex((item) => item.path === path && (!crop || item.crop?.id === crop.id));
  if (at < 0) { items.push({ path, crop }); at = items.length - 1; }
  lightboxItems = items;
  lightboxAt = at;
  showPicture();
}

function stepPicture(step) {
  if (!lightboxItems.length) return;
  lightboxAt = (lightboxAt + step + lightboxItems.length) % lightboxItems.length;
  showPicture();
}

function showPicture(keepTool = false) {
  closePictureElement();
  PicturePreview.reset(keepTool);
  const item = lightboxItems[lightboxAt];
  if (!item) return;
  const built = PicturePreview.sheet({ path: item.path, kind: "image" }, peoplePreviewHost);
  const overlay = el("div", { class: "preview" }, built.sheet);
  overlay.onclick = (event) => {
    if (event.target !== overlay) return;
    if (built.editor) built.editor.headActions[0].click(); else closePicture();
  };
  document.body.append(overlay);
  lightbox = overlay;
}

// The edited photo, wherever this page shows it: its tile, its faces and the open sheet are re-read; nothing else on
// the page is rebuilt, so ticks, the cursor, the scroll and every "Show more" stay where they are.
function refreshPeoplePicture(path, saved = null) {
  pictures.delete(path);
  // The size and date a move or delete compares: ours are now the file's, not the scan's from before the edit.
  if (saved?.size) {
    for (const tile of photoTiles.get(path) ?? []) {
      if (tile.entry) { tile.entry.size = saved.size; tile.entry.modified = saved.mtime; }
    }
  }
  for (const list of photoTiles.get(path) ?? []) {
    const image = list.figure.querySelector("img");
    if (!image) continue;
    // A direct asset URL would keep the bytes the web view already has; the helper's render is a fresh file.
    ask({ op: "render", path, kind: "image", pixels: 256 })
      .then((reply) => { image.src = fileURL(reply.image); }).catch(() => {});
  }
  for (const tile of faceTiles.values()) {
    if (tile.crop.path !== path) continue;
    const canvas = tile.element.querySelector("canvas");
    if (canvas) drawFace(canvas, tile.crop);
  }
  if (lightboxItems[lightboxAt]?.path === path) showPicture(true);
}

/// A converted photo keeps its place: the page's tiles, ticks and cursor move to the new name instead of the sheet
/// closing and the whole tab reloading (which used to lose all of them).
function replacePeoplePath(oldPath, newPath) {
  if (!oldPath || oldPath === newPath) return;
  const photos = photoTiles.get(oldPath);
  if (photos) {
    photoTiles.delete(oldPath);
    for (const tile of photos) {
      if (tile.entry) tile.entry.path = newPath;
      tile.figure.dataset.path = newPath;
      const image = tile.figure.querySelector("img");
      if (image && direct.test(newPath)) image.src = fileURL(newPath);
    }
    photoTiles.set(newPath, photos);
  }
  for (const tile of faceTiles.values()) if (tile.crop.path === oldPath) tile.crop.path = newPath;
  if (photoSelected.delete(oldPath)) photoSelected.add(newPath);
  if (photoCursor === oldPath) photoCursor = newPath;
  if (photoAnchor === oldPath) photoAnchor = newPath;
  for (const item of lightboxItems) if (item.path === oldPath) item.path = newPath;
}

async function undoPeoplePicture() {
  try {
    const reply = await invoke("undo_image_edit");
    if (!reply?.path) { say("Nothing to undo"); return; }
    say(`Edit undone: ${fileBasename(reply.path)}`);
    // The undo stack is the shell's: the undone photo may not be the one on screen, so refresh that one only and
    // never jump to another picture.
    refreshPeoplePicture(reply.path, reply);
  } catch (error) { say(String(error), true); }
}

// The results window's sheet, with this page's notes, refresh and open. A saved picture is re-read (the preview cache
// and the tab), and a conversion to another name closes the sheet and lets the index catch up.
const peoplePreviewHost = {
  note: (text) => say(text),
  fail: (error) => say(String(error), true),
  refresh: refreshPeoplePicture,
  afterConversion: () => {},
  converted: (hit) => {
    const old = lightboxItems[lightboxAt]?.path;
    replacePeoplePath(old, hit.path);
    pictures.delete(hit.path);
    const item = lightboxItems[lightboxAt];
    if (item) { item.path = hit.path; item.crop = null; showPicture(true); }
    paintPhotoSelection();
  },
  undo: undoPeoplePicture,
  close: closePicture,
  nameOf: (path) => fileBasename(path),
  sized: () => {},
  open: (hit) => { closePicture(); openPath(hit.path); },
  renderOf: () => ["image", 0],
  rendered: (path, kind, loc, pixels) => ask({ op: "render", path, kind, pixels }).then((reply) => reply.image),
  shownAsIs: (hit) => direct.test(hit.path),
};

// MARK: Choosing faces

// The main window's selection, for faces: a click moves the cursor (the name field acts on it), Ctrl/Shift+click
// and the checkbox tick, Ctrl+A ticks everything in sight, and Space ticks the face with the keyboard. Ticked
// faces get the batch actions; nothing here rebuilds the grid, it only repaints the tiles and the bar.
const faceTiles = new Map();      // face id -> { crop, group, element }
let faceSelected = new Set();     // ticked face ids
let faceAnchor = null;            // where a Shift+click starts
let faceCursor = null;            // the face under the last click
let bansToken = 0;
let bansFor = null;             // the face selection the ban list was fetched for
let activeCard = null;          // the card Select All acts on: the group card, a Suggested card, or the album grid
let singleCards = [];            // the Single faces and Low quality faces cards, each with its own name field
let newPersonFor = null;        // the selection the inline "New person" form is open for
const groupCards = new Map();   // group id -> { card, grid, count, group }

const CHECK_ICON = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M3 8.5l3.2 3.2L13 4.8" '
  + 'fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>';

function faceCheckbox(crop) {
  const box = el("button", { class: "checkbox", type: "button" });
  box.setAttribute("role", "checkbox");
  box.setAttribute("aria-label", `Select ${crop.path.split(/[\\/]/).pop()}`);
  box.innerHTML = CHECK_ICON;
  box.onmousedown = (event) => { event.stopPropagation(); event.preventDefault(); };
  box.onclick = (event) => {
    event.stopPropagation();
    if (event.shiftKey) pickFace(crop, event);
    else toggleFace(crop.id);
  };
  return box;
}

/// One face in a group or under Single faces. `group` is the group it is shown in, so "Not in this group" knows
/// which one; nil in Single faces (a ban is then not offered).
function faceTile(crop, group) {
  const cell = el("div", { class: "face", tabIndex: 0 });
  cell.dataset.face = String(crop.id);
  cell.append(faceCanvas(crop), faceCheckbox(crop));
  cell.onclick = (event) => {
    cell.focus({ preventScroll: true });
    pickFace(crop, event);
  };
  faceTiles.set(crop.id, { crop, group, element: cell });
  return cell;
}

function visibleFaceIDs() { return [...faceTiles.keys()]; }

function pickFace(crop, event) {
  const tile = faceTiles.get(crop.id);
  if (tile?.element) activeCard = tile.element.closest(".card");
  const list = visibleFaceIDs();
  if (event.shiftKey && faceAnchor != null && list.includes(faceAnchor)) {
    if (!event.ctrlKey && !event.metaKey) faceSelected.clear();
    const from = list.indexOf(faceAnchor), to = list.indexOf(crop.id);
    for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) faceSelected.add(list[index]);
  } else if (event.ctrlKey || event.metaKey) {
    if (faceSelected.has(crop.id)) faceSelected.delete(crop.id);
    else faceSelected.add(crop.id);
  }
  faceAnchor = crop.id;
  faceCursor = crop.id;
  paintFaceSelection();
}

function toggleFace(id) {
  const tile = faceTiles.get(id);
  if (tile?.element) activeCard = tile.element.closest(".card");
  if (faceSelected.has(id)) faceSelected.delete(id);
  else { faceSelected.add(id); faceAnchor = id; }
  faceCursor = id;
  paintFaceSelection();
}

function resetFaceSelection() {
  faceTiles.clear();
  faceSelected.clear();
  faceAnchor = null;
  faceCursor = null;
  activeCard = null;
  singleCards = [];
  groupCards.clear();
  paintFaceSelection();
}

function paintFaceSelection() {
  for (const [id, tile] of faceTiles) {
    const chosen = faceSelected.has(id);
    tile.element.classList.toggle("checked", chosen);
    tile.element.classList.toggle("selected", faceCursor === id);
    tile.element.setAttribute("aria-selected", String(chosen));
    const box = tile.element.querySelector(".checkbox");
    if (box) box.setAttribute("aria-checked", String(chosen));
  }
  for (const state of singleCards) {
    state.name.disabled = !(faceCursor && state.ids.has(faceCursor) && state.input.value.trim() !== "");
  }
  updateFaceBatch();
}

function selectedFaceTiles() {
  return [...faceSelected].map((id) => faceTiles.get(id)).filter(Boolean);
}

/// A card leaving the page takes its face tiles out of the selection registry; a stale id must not be counted or
/// painted after its element is gone.
function dropCardFaces(card) {
  for (const canvas of card.querySelectorAll("[data-face]")) faceTiles.delete(Number(canvas.dataset.face));
  for (const id of [...faceSelected]) if (!faceTiles.has(id)) faceSelected.delete(id);
}

/// A group card's count after faces left it: exact numbers from the face store, the card removed when the group no
/// longer has 3 faces from 2 photos. The page is not rebuilt, so the scroll place and the other cards stay.
async function updateGroupCount(id) {
  const record = groupCards.get(id);
  if (!record) return;
  try {
    const info = await ask({ op: "faces_group", group: id, limit: 0 });
    if ((info.total ?? 0) < 3 || (info.photos ?? 0) < 2) {
      dropCardFaces(record.card);
      record.card.remove();
      groupCards.delete(id);
      renderBatch();
      return;
    }
    record.group.faces = info.total;
    record.group.photos = info.photos;
    record.count.textContent = `${plural(info.total, "face", "faces")} in ${plural(info.photos, "photo", "photos")}`;
    // Every shown face left the card while the group still waits for a name: show some of the rest.
    if (!record.grid.querySelector(".face") && info.total > 0) {
      const reply = await ask({ op: "faces_group", group: id, limit: 6 });
      for (const crop of reply.faces) record.grid.append(faceTile(crop, id));
    }
    renderBatch();
  } catch {
    dropCardFaces(record.card);
    record.card.remove();
    groupCards.delete(id);
    renderBatch();
  }
}

/// Faces just acted on (named, banned, ignored): their tiles go, the groups they were shown in update their counts,
/// and nothing else on the page moves.
async function refreshAfterFaces(tiles) {
  const groups = new Set();
  for (const tile of tiles) {
    if (tile.group != null) groups.add(tile.group);
    tile.element.remove();
    faceTiles.delete(tile.crop.id);
  }
  faceSelected.clear();
  faceCursor = null;
  paintFaceSelection();
  for (const id of groups) await updateGroupCount(id);
  dropEmptySingleCards();
  await refreshCounts();
}

/// A card whose faces all went (named, ignored, deleted) leaves the page; the other card keeps its tiles.
function dropEmptySingleCards() {
  singleCards = singleCards.filter((state) => {
    if (state.card.querySelector(".face")) return true;
    state.card.remove();
    return false;
  });
}

async function updateFaceBatchBans(tiles) {
  const token = ++bansToken;
  const box = $("face-batch-bans");
  const clear = $("face-batch-clear-bans");
  try {
    const reply = await ask({ op: "faces_bans", faces: tiles.map((tile) => tile.crop.id) });
    if (token !== bansToken) return;
    const bans = reply.bans || [];
    clear.hidden = bans.length === 0;
    clear.textContent = bans.length > 1 ? `Clear bans (${bans.length})` : "Clear ban";
    box.replaceChildren();
    // One face chosen: each mark is its own line, with a face of that group (groups have no names).
    if (tiles.length === 1) {
      for (const ban of bans) {
        const row = el("span", { class: "face-ban" });
        if (ban.sample) {
          const thumb = faceCanvas(ban.sample);
          thumb.classList.add("ban-sample");
          row.append(thumb);
        }
        row.append(el("span", { class: "sub" }, `${ban.faces} in the group`));
        const drop = el("button", { class: "link", title: "Allow this face into that group again" }, "\u00d7");
        drop.onclick = async () => {
          try {
            await ask({ op: "faces_clear_ban", face: ban.face, group: ban.group });
            bansFor = null;
            await updateFaceBatch();
          } catch (error) { say(String(error), true); }
        };
        row.append(drop);
        box.append(row);
      }
    }
    box.hidden = !(tiles.length === 1 && bans.length > 0);
  } catch { /* the bar stays usable; the next selection tries again */ }
}

function updateFaceBatch() {
  const tiles = selectedFaceTiles();
  const row = $("batch-face");
  row.hidden = tiles.length === 0;
  if (tiles.length === 0) {
    $("face-batch-count").textContent = "";
    $("face-batch-bans").hidden = true;
    $("face-batch-new").hidden = true;
    newPersonFor = null;
    bansFor = null;
    bansToken += 1;
    renderBatch();
    return;
  }
  const signature = tiles.map((tile) => tile.crop.id).sort((a, b) => a - b).join(",");
  if (signature !== newPersonFor) {
    $("face-batch-new").hidden = true;
    $("face-batch-new-name").value = "";
    newPersonFor = null;
  }
  $("face-batch-count").textContent = `${plural(tiles.length, "face", "faces")} selected`;
  const pick = $("face-batch-person");
  pick.hidden = false;
  if (pick.options.length !== people.length + 2) {
    pick.replaceChildren(el("option", { value: "" }, "This is\u2026"),
      ...people.map((person) => el("option", { value: String(person.id) }, person.name)),
      el("option", { value: "new" }, "New person\u2026"));
  }
  // "Not in this group" only when the whole selection is shown inside one group.
  const groups = new Set(tiles.map((tile) => tile.group).filter((id) => id != null));
  $("face-batch-ban").hidden = !(groups.size === 1 && tiles.every((tile) => tile.group != null));
  $("face-batch-ban").title = groups.size === 1
    ? "These faces are not part of this group (they stay available as singles)"
    : "Select faces inside one group to leave that group";
  $("face-batch-ignore").hidden = false;
  // The ban list costs a request: fetch it when the selection changes, not on every cursor move.
  if (signature !== bansFor) {
    bansFor = signature;
    updateFaceBatchBans(tiles);
  }
  renderBatch();
}

$("face-batch-person").onchange = async () => {
  const value = $("face-batch-person").value;
  const tiles = selectedFaceTiles();
  if (value === "new" && tiles.length > 0) {
    $("face-batch-person").value = "";
    newPersonFor = tiles.map((tile) => tile.crop.id).sort((a, b) => a - b).join(",");
    $("face-batch-new").hidden = false;
    $("face-batch-new-name").value = "";
    $("face-batch-new-name").focus();
    return;
  }
  const person = Number(value);
  $("face-batch-person").value = "";
  if (!person || tiles.length === 0) return;
  try {
    await ask({ op: "faces_assign", faces: tiles.map((tile) => tile.crop.id), person });
    say(`Assigned ${tiles.length} ${tiles.length === 1 ? "face" : "faces"}`);
    await refreshAfterFaces(tiles);
  } catch (error) { say(String(error), true); }
};

$("face-batch-new-go").onclick = async () => {
  const tiles = selectedFaceTiles();
  const name = $("face-batch-new-name").value.trim();
  if (!name || tiles.length === 0) { $("face-batch-new-name").focus(); return; }
  try {
    await ask({ op: "faces_name", faces: tiles.map((tile) => tile.crop.id), name });
    say(`New person: ${name}`);
    $("face-batch-new").hidden = true;
    $("face-batch-new-name").value = "";
    newPersonFor = null;
    await refreshAfterFaces(tiles);
  } catch (error) { say(String(error), true); }
};

$("face-batch-new-cancel").onclick = () => {
  $("face-batch-new").hidden = true;
  $("face-batch-new-name").value = "";
  newPersonFor = null;
};

$("face-batch-new-name").onkeydown = (event) => {
  if (event.key === "Enter") { event.preventDefault(); $("face-batch-new-go").click(); }
  if (event.key === "Escape") $("face-batch-new-cancel").click();
};

$("face-batch-ban").onclick = async () => {
  const tiles = selectedFaceTiles();
  const groups = new Set(tiles.map((tile) => tile.group));
  if (tiles.length === 0 || groups.size !== 1 || [...groups][0] == null) return;
  const group = [...groups][0];
  try {
    await ask({ op: "faces_group_exclude", group, faces: tiles.map((tile) => tile.crop.id) });
    say("Left out of this group; they are under Single faces");
    await refreshAfterFaces(tiles);
  } catch (error) { say(String(error), true); }
};

$("face-batch-clear-bans").onclick = async () => {
  const tiles = selectedFaceTiles();
  if (tiles.length === 0) return;
  try {
    await ask({ op: "faces_clear_bans", faces: tiles.map((tile) => tile.crop.id) });
    say("Bans cleared; the next grouping may place them again");
    bansFor = null;
    await updateFaceBatch();
  } catch (error) { say(String(error), true); }
};

$("face-batch-ignore").onclick = async () => {
  const tiles = selectedFaceTiles();
  if (tiles.length === 0) return;
  try {
    await ask({ op: "faces_ignore", faces: tiles.map((tile) => tile.crop.id) });
    say("Left out (not people)");
    await refreshAfterFaces(tiles);
  } catch (error) { say(String(error), true); }
};

// MARK: The groups to name

async function renderGroups() {
  const box = $("groups");
  const reply = await ask({ op: "faces_groups", limit: 60, sample: 6 });
  box.replaceChildren();
  if (reply.groups.length === 0) {
    const status = await ask({ op: "faces_status" });
    const [title, lines] = status.faces === 0 && status.scanned === 0
      ? ["No faces yet", ["DigUp looks for faces while it indexes, once “Recognize people in photos” is on in Settings, and groups the similar ones here for you to name."]]
      : (status.pending ?? 0) > 0
        ? ["Still going through your photos",
           [`${status.scanned.toLocaleString()} photos looked at so far, ${plural(status.faces, "face", "faces")} found.`,
            "A group shows up here once at least 3 faces from 2 photos look alike. This list updates as more photos are scanned."]]
        : ["Nothing waiting to be named", ["New groups show up here as DigUp finds more photos."]];
    box.append(el("div", { class: "empty" }, el("div", { class: "mark" }, "☺"), el("h2", {}, title), ...lines.map((text) => el("p", {}, text))));
  }
  for (const group of reply.groups) box.append(groupCard(group));
  // A family with one photo of someone never reaches the three-face group: those faces are offered one by one.
  const singles = await ask({ op: "faces_ungrouped", limit: 24, quality: "usable" });
  if (singles.faces.length > 0) box.append(singlesCard(singles.faces, singles.total ?? singles.faces.length));
  // The grouper ignores too-small and unclear faces; they stay visible apart, so naming or ignoring them is still
  // possible instead of losing them behind the "no group holds" count.
  const low = await ask({ op: "faces_ungrouped", limit: 24, quality: "low" });
  if (low.faces.length > 0) {
    box.append(singlesCard(low.faces, low.total ?? low.faces.length,
      { title: "Low quality faces", quality: "low",
        note: "Too small or unclear to group automatically. You can still name or ignore them." }));
  }
  $("groups-count").textContent = reply.total > 0 ? String(reply.total) : "";
  if (reply.total > reply.groups.length) {
    let shown = reply.groups.length;
    const more = el("button", { class: "plain show-more-groups" }, "Show more groups");
    more.onclick = async () => {
      try {
        const next = await ask({ op: "faces_groups", limit: 60, sample: 6, offset: shown });
        // The new cards go before the button, which spans the row: appending after it left it in the first cell,
        // with the new groups to its right and the button still in sight (review of 2026-12-04).
        for (const group of next.groups) box.insertBefore(groupCard(group), more);
        shown += next.groups.length;
        $("groups-count").textContent = String(next.total);
        if (shown >= next.total || next.groups.length === 0) more.remove();
        renderBatch();
      } catch (error) { say(String(error), true); }
    };
    box.append(more);
  }
  renderBatch();
}

/// The faces no group holds, offered one by one. A click puts the cursor on one (the name field acts on it); ticking
/// them is how a batch of them is named, left out or allowed back into a group. `quality` pages the same split the
/// caller asked for; the low-quality card must not quietly page in grouper-eligible faces.
function singlesCard(faces, total = faces.length, { title = "Single faces", quality = "usable", note = null } = {}) {
  const grid = el("div", { class: "faces big singles" });
  const card = el("div", { class: "card" },
    el("div", { class: "head" }, el("span", { class: "title" }, title),
      el("span", { class: "sub" }, `${plural(total, "face", "faces")} ${quality === "low" ? "too small or unclear to group" : "no group holds"}`)));
  if (note) card.append(el("p", { class: "sub hint" }, note));
  card.append(grid);
  for (const crop of faces) grid.append(faceTile(crop, null));
  const ids = new Set(faces.map((crop) => crop.id));
  let loaded = faces.length;
  if (loaded < total) {
    const more = el("button", { class: "link show-more-singles" },
      quality === "low" ? "Show more low-quality faces" : "Show more single faces");
    more.onclick = async () => {
      try {
        const next = await ask({ op: "faces_ungrouped", limit: 24, offset: loaded, quality });
        for (const crop of next.faces) {
          grid.append(faceTile(crop, null));
          ids.add(crop.id);
        }
        loaded += next.faces.length;
        total = next.total ?? total;
        if (loaded >= total || next.faces.length === 0) more.remove();
        renderBatch();
      } catch (error) { say(String(error), true); }
    };
    card.append(more);
  }
  const input = el("input", { type: "text", placeholder: "Name this face", maxLength: 200 });
  const name = el("button", { class: "primary", disabled: true }, "Name");
  singleCards.push({ card, ids, input, name });
  input.oninput = () => { name.disabled = !(faceCursor && ids.has(faceCursor) && input.value.trim() !== ""); };
  input.onkeydown = (event) => { if (event.key === "Enter" && !name.disabled) name.click(); };
  name.onclick = async () => {
    if (!faceCursor || !ids.has(faceCursor)) return;
    try {
      await ask({ op: "faces_name", faces: [faceCursor], name: input.value.trim() });
      say(`Named ${input.value.trim()}`);
      await show("groups");
    } catch (error) { say(String(error), true); }
  };
  card.append(el("div", { class: "actions" }, input, name));
  return card;
}

function groupCard(group) {
  const faces = el("div", { class: "faces" });
  for (const crop of group.samples) faces.append(faceTile(crop, group.id));
  const count = el("span", { class: "sub" }, `${plural(group.faces, "face", "faces")} in ${plural(group.photos, "photo", "photos")}`);
  const card = el("div", { class: "card" },
    el("div", { class: "head" }, el("span", { class: "title" }, "Who is this?"), count),
    faces);
  groupCards.set(group.id, { card, grid: faces, count, group });

  const input = el("input", { type: "text", placeholder: "Name", maxLength: 200 });
  const name = el("button", { class: "primary", disabled: true }, "Name");
  input.oninput = () => { name.disabled = input.value.trim() === ""; };
  const finish = async (work, message) => {
    try {
      await work();
      say(message);
      dropCardFaces(card);
      card.remove();
      groupCards.delete(group.id);
      await refreshCounts();
    } catch (error) { say(String(error), true); }
  };
  name.onclick = () => finish(() => ask({ op: "faces_name", group: group.id, name: input.value.trim() }), `Named ${input.value.trim()}`);
  input.onkeydown = (event) => { if (event.key === "Enter" && !name.disabled) name.click(); };

  const actions = el("div", { class: "actions" }, input, name);
  if (people.length > 0) {
    const select = el("select", { title: "Someone already named" }, el("option", { value: "" }, "The whole group is…"),
      ...people.map((person) => el("option", { value: String(person.id) }, person.name)));
    select.onchange = () => {
      if (select.value) finish(() => ask({ op: "faces_name", group: group.id, person: Number(select.value) }), `Added to ${select.selectedOptions[0].textContent}`);
    };
    actions.append(select);
  }
  const all = el("button", { class: "link" }, "Show all");
  all.onclick = async () => {
    activeCard = card;
    all.remove();
    faces.classList.add("big");
    // The six samples are already drawn: the rest is appended, so the thumbnails that are on screen are not loaded
    // again (the review of 2026-12-04 saw the whole group flash on every click).
    const shown = new Set([...faces.querySelectorAll("canvas")].map((canvas) => Number(canvas.dataset.face)));
    const add = (crops) => {
      for (const crop of crops) {
        if (shown.has(crop.id)) continue;
        shown.add(crop.id);
        faces.append(faceTile(crop, group.id));
      }
    };
    try {
      const first = await ask({ op: "faces_group", group: group.id, limit: 200 });
      add(first.faces);
      if (first.total > shown.size) {
        const more = el("button", { class: "link" }, "Show more faces");
        more.onclick = async () => {
          try {
            const next = await ask({ op: "faces_group", group: group.id, limit: 200, offset: shown.size });
            add(next.faces);
            if (next.total <= shown.size) more.remove();
            renderBatch();
          } catch (error) { say(String(error), true); }
        };
        card.append(more);
      }
    } catch (error) { say(String(error), true); }
    renderBatch();
  };
  const skip = el("button", { class: "link", title: "These are not faces of people to name (a poster, a pattern, a crowd)" }, "Not a person");
  skip.onclick = () => finish(() => ask({ op: "faces_ignore_group", group: group.id }), "Left out");
  actions.append(all, skip);
  card.append(actions);
  return card;
}

// MARK: The people

/// Labels that lost their face after a model change wait in the review list; the photo still carries the name
/// until the person clears it (docs/people-tags-plan.md, D10).
async function reviewCard() {
  const reply = await ask({ op: "faces_review", limit: 120 });
  if (!reply.labels.length) return null;
  const card = el("div", { class: "card" });
  card.append(el("div", { class: "name" }, `Needs review (${reply.total})`),
    el("p", { class: "sub" }, "These photos kept their name but the face could not be found again after the face model changed."));
  const grid = el("div", { class: "photos" });
  for (const label of reply.labels) {
    const remove = el("button", { class: "link" }, "Remove label");
    remove.onclick = async () => {
      try { await ask({ op: "faces_review_forget", labels: [label.id] }); await show("people"); }
      catch (error) { say(String(error), true); }
    };
    grid.append(el("figure", { class: "photo" }, faceCanvas(label),
      el("div", { class: "sub" }, label.person || "Someone"),
      el("div", { class: "photo-actions" }, remove)));
  }
  card.append(grid);
  return card;
}

async function renderPeople() {
  const box = $("people");
  box.replaceChildren();
  const review = await reviewCard();
  if (people.length === 0) {
    box.append(el("p", { class: "note" }, "Nobody is named yet. Name a group under “To name”."));
  } else {
    for (const person of people) box.append(personCard(person));
  }
  if (review) box.append(review);
  renderBatch();
}

function personCard(person) {
  const picture = person.sample ? faceCanvas(person.sample) : el("canvas");
  const name = el("div", { class: "name" }, person.name);
  const card = el("div", { class: "card" });
  const counts = person.suggested > 0
    ? `${plural(person.photos, "photo", "photos")} confirmed, ${plural(person.suggested, "suggested", "suggested")}`
    : plural(person.photos, "photo", "photos");
  const tagLine = person.tag
    ? el("div", { class: "sub" }, `Tag: ${person.tag}`)
    : el("button", { class: "link" }, "Tag off — turn on");
  if (!person.tag) {
    tagLine.onclick = async () => {
      try {
        await ask({ op: "faces_tag", person: person.id, name: null });
        say(`${person.name}'s tag is on`);
        await refreshCounts();
        await show("people");
      } catch (error) { say(String(error), true); }
    };
  }
  const aliasLine = el("div", { class: "sub" },
                       person.aliases.length ? `Also: ${person.aliases.join(", ")}` : "");
  const editAliases = el("button", { class: "plain" }, "Aliases");
  editAliases.title = "Other names for this person; each one also finds their tag";
  editAliases.onclick = () => {
    const input = el("input", { type: "text", value: person.aliases.join(", "), maxLength: 400 });
    input.placeholder = "Mary, M.";
    aliasLine.replaceChildren(input);
    input.focus();
    const save = async () => {
      const aliases = input.value.split(",").map((text) => text.trim()).filter(Boolean);
      try {
        await ask({ op: "faces_aliases", person: person.id, aliases });
        person.aliases = aliases;
      } catch (error) { say(String(error), true); }
      aliasLine.textContent = person.aliases.length ? `Also: ${person.aliases.join(", ")}` : "";
    };
    input.onkeydown = (event) => {
      if (event.key === "Enter") save();
      if (event.key === "Escape") input.blur();
    };
    input.onblur = save;
  };
  // The details on one line and the buttons on another: squeezed into the same row the buttons covered the counts
  // and aliases (the review of 2026-12-04).
  const row = el("div", { class: "person" }, picture,
    el("div", { class: "text" }, name, el("div", { class: "sub" }, counts), tagLine, aliasLine));
  const actions = el("div", { class: "person-actions" });
  const photos = el("button", { class: "plain" }, "Photos");
  photos.onclick = () => showAlbum(person);
  const rename = el("button", { class: "plain" }, "Rename");
  rename.onclick = () => {
    const input = el("input", { type: "text", value: person.name, maxLength: 200 });
    name.replaceChildren(input);
    input.focus();
    input.select();
    const save = async () => {
      const text = input.value.trim();
      if (text && text !== person.name) {
        try { await ask({ op: "faces_rename", person: person.id, name: text }); person.name = text; say(`Renamed to ${text}`); await refreshCounts(); }
        catch (error) { say(String(error), true); }
      }
      name.textContent = person.name;
    };
    input.onkeydown = (event) => { if (event.key === "Enter") save(); if (event.key === "Escape") name.textContent = person.name; };
    input.onblur = save;
  };
  actions.append(photos, rename, editAliases);
  if (people.length > 1) {
    const merge = el("select", { title: "The same person as…" }, el("option", { value: "" }, "Same as…"),
      ...people.filter((other) => other.id !== person.id).map((other) => el("option", { value: String(other.id) }, other.name)));
    merge.onchange = async () => {
      if (!merge.value) return;
      const target = people.find((other) => other.id === Number(merge.value));
      try { await ask({ op: "faces_merge", from: person.id, into: target.id }); say(`${person.name} and ${target.name} are one person now`); await refreshCounts(); await show("people"); }
      catch (error) { say(String(error), true); }
    };
    actions.append(merge);
  }
  const forget = el("button", { class: "plain" }, "Forget");
  forget.onclick = async () => {
    if (!confirm(`Forget ${person.name}? Their faces go back to the unnamed pool; the photos stay.`)) return;
    try {
      await ask({ op: "faces_dissolve", person: person.id });
      say(`Forgot ${person.name}`);
      await refreshCounts();
      await show("people");
    } catch (error) { say(String(error), true); }
  };
  actions.append(forget);
  row.append(actions);
  card.append(row);
  return card;
}

/// One photo in a person's album or the Suggested queue: the picture, its Confirmed/Suggested badge and the
/// corrections. The tile answers in place — a confirmation turns the badge, a removal takes the tile — so the list
/// never rebuilds and the scroll place stays (`onChanged` only updates counts).
function photoTile(entry, person, onChanged = () => {}, removeOnConfirm = false) {
  const image = el("img", { loading: "lazy", title: entry.path });
  image.ondblclick = () => openPath(entry.path);
  peekOnHover(image, { path: entry.path, kind: "image", size: entry.size, modified: entry.modified,
    info: photoInfo.get(entry.path)
      ?? (entry.width && entry.height ? { width: entry.width, height: entry.height } : undefined) });
  if (direct.test(entry.path)) image.src = fileURL(entry.path);
  else ask({ op: "render", path: entry.path, kind: "image", pixels: 256 }).then((r) => {
    rememberPhotoInfo(entry.path, r);
    image.src = fileURL(r.image);
  }).catch(() => {});
  const suggested = entry.source === "auto";
  const badge = el("span", { class: `badge ${suggested ? "suggested" : "confirmed"}` },
                      suggested ? "Suggested" : "Confirmed");
  const actions = el("div", { class: "photo-actions" });
  const figure = el("figure", { class: "photo", tabIndex: 0 }, image, badge,
                    ...(isWindows ? [photoCheckbox(entry)] : []), actions);
  figure.dataset.path = entry.path;
  figure.onclick = (event) => {
    figure.focus({ preventScroll: true });
    pickPhoto(entry.path, event);
  };
  const tile = { figure, drop: null, entry };
  const drop = (paint = true) => {
    forgetPhoto(entry.path, tile);
    figure.remove();
    onChanged("removed");
    if (paint) paintPhotoSelection();
  };
  tile.drop = drop;
  registerPhoto(entry.path, tile);
  if (entry.face != null) {
    if (suggested) {
      const confirm = el("button", { class: "link" }, "Confirm");
      confirm.onclick = async () => {
        try {
          await ask({ op: "faces_confirm", face: entry.face, person: person.id });
          if (removeOnConfirm) { drop(); return; }
          badge.className = "badge confirmed";
          badge.textContent = "Confirmed";
          confirm.remove();
          onChanged("confirmed");
        } catch (error) { say(String(error), true); }
      };
      actions.append(confirm);
    }
    const notPerson = el("button", { class: "link" }, "Not this person");
    notPerson.onclick = async () => {
      try { await ask({ op: "faces_not_person", face: entry.face, person: person.id }); drop(); }
      catch (error) { say(String(error), true); }
    };
    actions.append(notPerson);
    const ignore = el("button", { class: "link" }, "Ignore");
    ignore.onclick = async () => {
      try { await ask({ op: "faces_ignore", faces: [entry.face] }); drop(); }
      catch (error) { say(String(error), true); }
    };
    actions.append(ignore);
    const someoneElse = el("button", { class: "link" }, "Someone else");
    someoneElse.onclick = () => {
      const input = el("input", { type: "text", placeholder: "Who?", maxLength: 200 });
      const go = el("button", { class: "link" }, "Name");
      actions.replaceChildren(input, go);
      input.focus();
      go.onclick = async () => {
        const text = input.value.trim();
        if (!text) return;
        try { await ask({ op: "faces_split", person: person.id, faces: [entry.face], name: text }); drop(); }
        catch (error) { say(String(error), true); }
      };
      input.onkeydown = (event) => { if (event.key === "Enter") go.click(); };
    };
    actions.append(someoneElse);
  }
  return figure;
}

// MARK: Choosing photos, and their files

// The main window's selection again, for photos: a click moves the cursor, Ctrl/Shift+click and the checkbox tick,
// Ctrl+A ticks everything in sight, Space ticks the photo with the keyboard. Only ticked photos are moved, copied or
// deleted; a photo's copies are not touched. Nothing here rebuilds the grid, it only repaints the tiles and the bar.
// A photo can stand in two people's suggestions at once: the map keeps every tile of a path, the tick is the path's.
const photoTiles = new Map();   // path -> [{ figure, drop }]
let photoSelected = new Set();  // ticked photo paths
let photoAnchor = null;         // where a Shift+click starts
let photoCursor = null;         // the photo under the last click

function registerPhoto(path, tile) {
  const list = photoTiles.get(path) ?? [];
  list.push(tile);
  photoTiles.set(path, list);
}

function photoCheckbox(entry) {
  const box = el("button", { class: "checkbox", type: "button" });
  box.setAttribute("role", "checkbox");
  box.setAttribute("aria-label", `Select ${fileBasename(entry.path)}`);
  box.innerHTML = CHECK_ICON;
  box.onmousedown = (event) => { event.stopPropagation(); event.preventDefault(); };
  box.onclick = (event) => {
    event.stopPropagation();
    if (event.shiftKey) pickPhoto(entry.path, event);
    else togglePhoto(entry.path);
  };
  return box;
}

function visiblePhotoPaths() { return [...photoTiles.keys()]; }

function pickPhoto(path, event) {
  const tile = photoTiles.get(path)?.[0];
  if (tile) activeCard = tile.figure.closest(".card") ?? tile.figure.closest(".photos");
  const list = visiblePhotoPaths();
  if (event.shiftKey && photoAnchor != null && list.includes(photoAnchor)) {
    if (!event.ctrlKey && !event.metaKey) photoSelected.clear();
    const from = list.indexOf(photoAnchor), to = list.indexOf(path);
    for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) photoSelected.add(list[index]);
  } else if (event.ctrlKey || event.metaKey) {
    if (photoSelected.has(path)) photoSelected.delete(path);
    else photoSelected.add(path);
  }
  photoAnchor = path;
  photoCursor = path;
  paintPhotoSelection();
}

function togglePhoto(path) {
  const tile = photoTiles.get(path)?.[0];
  if (tile) activeCard = tile.figure.closest(".card") ?? tile.figure.closest(".photos");
  if (photoSelected.has(path)) photoSelected.delete(path);
  else { photoSelected.add(path); photoAnchor = path; }
  photoCursor = path;
  paintPhotoSelection();
}

function resetPhotoSelection() {
  photoTiles.clear();
  photoSelected.clear();
  photoAnchor = photoCursor = null;
  activeCard = null;
  paintPhotoSelection();
}

function forgetPhoto(path, tile = null) {
  const list = photoTiles.get(path);
  if (list) {
    if (tile) {
      const at = list.indexOf(tile);
      if (at >= 0) list.splice(at, 1);
    }
    if (!list.length || !tile) photoTiles.delete(path);
  }
  if (!photoTiles.has(path)) {
    photoSelected.delete(path);
    if (photoAnchor === path) photoAnchor = null;
    if (photoCursor === path) photoCursor = null;
  }
}

function paintPhotoSelection() {
  for (const [path, list] of photoTiles) {
    const chosen = photoSelected.has(path);
    for (const tile of list) {
      tile.figure.classList.toggle("checked", chosen);
      tile.figure.classList.toggle("selected", photoCursor === path);
      tile.figure.setAttribute("aria-selected", String(chosen));
      const box = tile.figure.querySelector(".checkbox");
      if (box) box.setAttribute("aria-checked", String(chosen));
    }
  }
  renderBatch();
}

// MARK: What the batch bar acts on

// The results window's batch bar, for faces and photos: the same eight actions at the bottom. A face is a file too,
// so a chosen face is its photo's path; several faces of one photo act on that photo once (chosenPaths dedupes).
function activeKeys() {
  if (tab === "groups") return [...faceTiles.keys()];
  if (tab === "suggested" || tab === "album") return [...photoTiles.keys()];
  return [];
}

function keyPath(key) {
  if (tab === "groups") return faceTiles.get(key)?.crop.path ?? null;
  return typeof key === "string" ? key : null;
}

function chosenKeys() {
  return tab === "groups" ? [...faceSelected] : tab === "suggested" || tab === "album" ? [...photoSelected] : [];
}

function chosenPaths() {
  const paths = new Set();
  if (tab === "groups") {
    for (const id of faceSelected) {
      const tile = faceTiles.get(id);
      if (tile) paths.add(tile.crop.path);
    }
  } else if (tab === "suggested" || tab === "album") {
    for (const path of photoSelected) paths.add(path);
  }
  return [...paths];
}

function cursorKey() {
  return tab === "groups" ? faceCursor : tab === "suggested" || tab === "album" ? photoCursor : null;
}

function cursorPath() {
  const key = cursorKey();
  return key == null ? null : keyPath(key);
}

/// Delete's paths: the ticked ones, or the one under the cursor, as the main window's Delete does.
function operationPaths() {
  const paths = chosenPaths();
  if (!paths.length) {
    const path = cursorPath();
    if (path) paths.push(path);
  }
  return paths;
}

function activeColumns() {
  if (tab === "groups") {
    const grid = $("groups").querySelector(".faces");
    if (!grid) return 3;
    return Math.max(1, getComputedStyle(grid).gridTemplateColumns.split(" ").filter(Boolean).length);
  }
  const grid = (tab === "album" ? $("album") : $("suggested")).querySelector(".photos");
  if (!grid) return 1;
  return Math.max(1, getComputedStyle(grid).gridTemplateColumns.split(" ").filter(Boolean).length);
}

function setCursor(key) {
  if (tab === "groups") faceCursor = key;
  else photoCursor = key;
  const element = tab === "groups"
    ? faceTiles.get(key)?.element
    : photoTiles.get(key)?.[0]?.figure;
  if (element) activeCard = element.closest(".card") ?? element.closest(".photos");
  if (tab === "groups") paintFaceSelection();
  else paintPhotoSelection();
  element?.focus({ preventScroll: true });
  element?.scrollIntoView({ block: "nearest" });
}

function moveCursor(step) {
  const keys = activeKeys();
  if (!keys.length) return;
  const at = keys.indexOf(cursorKey());
  setCursor(keys[Math.max(0, Math.min(keys.length - 1, (at < 0 ? -1 : at) + step))]);
}

/// Shift+arrows: the range from where choosing started to the cursor now.
function extendCursorSelection(step) {
  const keys = activeKeys();
  if (!keys.length) return;
  const at = keys.indexOf(cursorKey());
  if (at < 0) return;
  const to = Math.max(0, Math.min(keys.length - 1, at + step));
  if (tab === "groups") {
    if (!faceAnchor || !keys.includes(faceAnchor)) faceAnchor = keys[to];
    const from = Math.max(0, keys.indexOf(faceAnchor));
    faceSelected.clear();
    for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) faceSelected.add(keys[index]);
  } else {
    if (!photoAnchor || !keys.includes(photoAnchor)) photoAnchor = keys[to];
    const from = Math.max(0, keys.indexOf(photoAnchor));
    photoSelected.clear();
    for (let index = Math.min(from, to); index <= Math.max(from, to); index += 1) photoSelected.add(keys[index]);
  }
  setCursor(keys[to]);
}

function toggleCurrent() {
  const key = cursorKey();
  if (key == null) return;
  if (tab === "groups") toggleFace(key);
  else if (tab === "suggested" || tab === "album") togglePhoto(key);
}

/// The card Select All acts on: the one the keyboard is in (a group card after Show all, a person's Suggested card,
/// or the album's grid). A 55-face group can be taken whole, three unsuitable faces unticked, and the rest named in
/// one This is… — without clicking 52 faces. Without a card under the keyboard, the first card of the tab.
function scopeContainer() {
  if (activeCard && document.body.contains(activeCard)) return activeCard;
  if (tab === "groups") return $("groups").querySelector(".card");
  if (tab === "suggested") return $("suggested").querySelector(".card");
  if (tab === "album") return $("album").querySelector(".photos");
  return null;
}

function scopeKeys() {
  const scope = scopeContainer();
  if (!scope) return [];
  if (tab === "groups") {
    return [...faceTiles].filter(([, tile]) => scope.contains(tile.element)).map(([id]) => id);
  }
  if (tab === "suggested" || tab === "album") {
    return [...photoTiles].filter(([, tiles]) => tiles.some((tile) => scope.contains(tile.figure))).map(([path]) => path);
  }
  return [];
}

function selectAllCurrent() {
  const keys = scopeKeys();
  if (!keys.length) return;
  if (tab === "groups") {
    faceSelected = new Set(keys);
    faceAnchor = keys.includes(faceCursor) ? faceCursor : keys[0];
    paintFaceSelection();
  } else if (tab === "suggested" || tab === "album") {
    photoSelected = new Set(keys);
    photoAnchor = keys.includes(photoCursor) ? photoCursor : keys[0];
    paintPhotoSelection();
  }
}

/// Deselect All keeps the cursor where it is: the results window clears what is chosen, not where the keyboard sits.
function clearCurrentSelection() {
  if (tab === "groups") {
    faceSelected.clear();
    faceAnchor = null;
    paintFaceSelection();
  } else if (tab === "suggested" || tab === "album") {
    photoSelected.clear();
    photoAnchor = null;
    paintPhotoSelection();
  }
}

/// The bar the results window has, at the bottom: how much is chosen and what can be done with it. It stays in every
/// tab; the People tab holds persons rather than files, so its file actions are disabled and the line says why.
function renderBatch() {
  const bar = $("batch");
  bar.hidden = facesOn === false;
  if (bar.hidden) return;
  const keys = activeKeys();
  const chosen = chosenKeys();
  const paths = chosenPaths();
  const any = chosen.length > 0;
  if (paths.length) {
    $("batch-summary").textContent = `${plural(paths.length, "photo", "photos")} selected`;
  } else if (tab === "people") {
    $("batch-summary").textContent = "Person cards aren't files — open Photos to choose them.";
  } else if (!keys.length) {
    $("batch-summary").textContent = "Nothing to choose here.";
  } else {
    $("batch-summary").textContent = "F5 copy · F6 move · F8 delete";
  }
  const toggle = $("batch-toggle");
  toggle.hidden = !keys.length;
  toggle.textContent = any ? "Deselect All" : "Select All";
  toggle.title = any ? "Deselect All (Ctrl+Shift+A)" : "Select All here (Ctrl+A)";
  toggle.setAttribute("aria-keyshortcuts", any ? "Control+Shift+A" : "Control+A");
  $("batch-paths").disabled = !paths.length;
  $("batch-copy").disabled = !paths.length;
  $("batch-move").disabled = !paths.length;
  $("batch-delete").disabled = !paths.length;
  $("batch-file-divider").hidden = !keys.length;
  $("batch-tc-divider").hidden = !tc;
  for (const id of ["batch-tc", "batch-tc-all"]) {
    $(id).hidden = !tc;
    $(id).disabled = !tc || !keys.length;
  }
}

const fileBasename = (path) => path.split(/[\\/]/).pop();

// MARK: Moving, copying and deleting photos

let fileBusy = null;        // the operation under way: cancel and the helper's events go by its id
let fileView = null;        // the sheet's bar, line and Cancel while it runs
let fileSheet = null;       // the timer that shows the sheet only if the work takes a moment
let fileNumber = Date.now(); // this window's numbers, apart from the main window's (events reach both)

function showSheet(box) {
  const host = $("photo-modal");
  host.replaceChildren(box);
  host.hidden = false;
  (box.querySelector("button.primary") ?? box.querySelector("[data-default]") ?? box.querySelector("button"))
    ?.focus({ preventScroll: true });
}

function hideSheet() {
  $("photo-modal").hidden = true;
  $("photo-modal").replaceChildren();
}

async function fileSettings() {
  try {
    const info = await invoke("settings_info");
    return {
      confirmMoveCopy: info.confirmMoveCopy !== false,
      confirmDelete: info.confirmDelete !== false,
      folders: Array.isArray(info.folders) ? info.folders : null,
    };
  } catch {
    // Unreadable settings: ask, never claim a folder is outside what DigUp searches.
    return { confirmMoveCopy: true, confirmDelete: true, folders: null };
  }
}

/// Whether the destination is one of the folders DigUp searches (or inside one). Windows paths compare without case
/// and with either separator, since the picker and the settings can spell them differently.
function withinWatchedFolders(destination, folders) {
  if (!folders) return true;
  const clean = (text) => text.replace(/\//g, "\\").replace(/\\+$/, "").toLowerCase();
  const target = clean(destination);
  return folders.some((folder) => {
    const root = clean(folder);
    return target === root || target.startsWith(`${root}\\`);
  });
}

async function destinationConflicts(destination, paths) {
  try {
    const reply = await invoke("destination_conflicts", { destination, paths });
    return { count: Number(reply.count) || 0, example: reply.example || null };
  } catch {
    return { count: 0, example: null };
  }
}

/// Move To… / Copy To… / Delete on the chosen faces' photos and photos: the folder (the system's picker), a sheet
/// saying what will happen, the same sheet while it happens with Cancel, and a report if anything needs saying. A move
/// outside the folders DigUp searches warns — the photos stay on the disk but leave the index — and is not blocked.
async function chooseFileOperation(kind) {
  const paths = kind === "delete" ? operationPaths() : chosenPaths();
  if (!paths.length || fileBusy || !$("photo-modal").hidden) return;
  let destination = null;
  if (kind !== "delete") {
    try {
      destination = await invoke("pick_destination_folder", {
        title: kind === "move" ? "Move Photos to Folder" : "Copy Photos to Folder",
      });
    } catch (error) {
      say(String(error), true);
      return;
    }
    if (!destination) return;
  }
  const settings = await fileSettings();
  const outside = kind === "move" && !withinWatchedFolders(destination, settings.folders);
  const asks = kind === "delete" ? settings.confirmDelete : paths.length > 1 && settings.confirmMoveCopy;
  if (!asks && !outside) {
    startFiles(kind, destination, paths);
    return;
  }
  const conflicts = kind !== "delete" && paths.length > 1
    ? await destinationConflicts(destination, paths) : { count: 0, example: null };
  showOperationSheet(kind, destination, paths, outside, conflicts);
}

/// The sheet before a move, a copy or a delete: what goes where, what is taken, and — for a move outside the
/// folders DigUp searches — that the photos leave the index though they stay on the disk.
function showOperationSheet(kind, destination, paths, outside, conflicts) {
  const box = el("div", { class: "modal-box" });
  if (kind === "delete") {
    box.append(el("h2", {}, `Move ${paths.length === 1 ? "this photo" : `${paths.length} photos`} to the Recycle Bin?`));
    box.append(el("p", {}, "You can put it back from the Recycle Bin. A photo too large for it may be deleted for good "
      + "instead; Windows asks before that."));
  } else {
    box.append(el("h2", {}, `${kind === "move" ? "Move" : "Copy"} ${plural(paths.length, "photo", "photos")}?`));
    box.append(el("div", { class: "modal-path" }, destination));
    const taken = conflicts.count
      ? `${plural(conflicts.count, "name", "names")} ${conflicts.count === 1 ? "is" : "are"} already there: `
        + `${conflicts.count === 1 ? "it gets" : "they get"} a number`
        + (conflicts.example ? ` (${conflicts.example})` : "") + "."
      : "Nothing is overwritten.";
    box.append(el("p", {}, taken));
    if (outside) {
      box.append(el("p", { class: "warn" }, "This folder isn't one DigUp searches: the photos moved there won't be "
        + "found in DigUp any more (they stay on the disk)."));
    }
  }
  const actions = el("div", { class: "modal-actions" });
  const cancel = el("button", {}, "Cancel");
  cancel.onclick = hideSheet;
  const go = el("button", { class: kind === "delete" ? "danger" : "primary" },
                kind === "delete" ? "Move to Recycle Bin" : kind === "move" ? "Move" : "Copy");
  if (kind === "delete") go.setAttribute("data-default", "");   // Enter confirms: the Recycle Bin is reversible
  go.onclick = () => startFiles(kind, destination, paths);
  actions.append(cancel, go);
  box.append(actions);
  showSheet(box);
}

function startFiles(kind, destination, paths) {
  if (fileBusy || !paths.length) return;
  hideSheet();
  const id = ++fileNumber;
  fileBusy = { id, kind, done: 0, total: paths.length, path: null, destination, bytes: null, size: null };
  // A single quick photo shouldn't flash a sheet; a copy that takes a while gets its bar and Cancel.
  fileSheet = setTimeout(() => {
    fileSheet = null;
    if (fileBusy?.id !== id) return;
    showSheet(progressBox());
    renderFileOperation();
  }, 300);
  invoke("file_operation", { request: { kind, id, destination, items: selectedItemsFor(paths) } })
    .then((report) => finishFiles(report))
    .catch((error) => {
      clearTimeout(fileSheet);
      fileSheet = null;
      fileBusy = null;
      fileView = null;
      hideSheet();
      say(String(error), true);
    });
}

function selectedItemsFor(paths) {
  // The same size and date the face store scanned: a photo replaced since then is refused, as in the main window, not
  // moved or sent to the Recycle Bin as content the person never saw.
  return paths.map((path) => {
    const photo = photoTiles.get(path)?.[0]?.entry;
    const face = photo ? null : [...faceTiles.values()].find((tile) => tile.crop.path === path)?.crop;
    const seen = photo ?? face;
    return seen?.size ? { path, size: seen.size, mtime: seen.modified } : { path };
  });
}

function verbOf(kind) {
  return kind === "move" ? "Moving" : kind === "copy" ? "Copying"
    : kind === "delete_permanent" ? "Deleting permanently" : "Moving to the Recycle Bin";
}

function progressBox() {
  const { kind, total, destination } = fileBusy;
  const box = el("div", { class: "modal-box" });
  box.append(el("h2", {}, `${verbOf(kind)} ${plural(total, "photo", "photos")}…`));
  if (destination) box.append(el("div", { class: "modal-path" }, destination));
  const bar = el("div", { class: "modal-progress" });
  bar.setAttribute("role", "progressbar");
  bar.setAttribute("aria-label", "Progress");
  bar.setAttribute("aria-valuemin", "0");
  bar.setAttribute("aria-valuemax", "100");
  bar.setAttribute("aria-valuenow", "0");
  const fill = el("span");
  bar.append(fill);
  const line = el("div", { class: "modal-line" }, `0 of ${total}`);
  const cancel = el("button", {}, "Cancel");
  cancel.onclick = cancelFiles;
  const actions = el("div", { class: "modal-actions" }, cancel);
  box.append(bar, line, actions);
  fileView = { bar, fill, line, cancel };
  return box;
}

function renderFileOperation() {
  if (!fileBusy || !fileView) return;
  const { done, total, path, bytes, size } = fileBusy;
  const shown = Math.min(done, total);
  const partial = bytes != null && size ? Math.min(bytes / size, 1) : 0;
  const fraction = total ? Math.min((shown + partial) / total, 1) : 0;
  const percent = Math.round(fraction * 100);
  const text = `${shown.toLocaleString()} of ${total.toLocaleString()}`
    + (path ? ` — ${fileBasename(path)}` : "") + (partial > 0 && partial < 1 ? ` (${Math.round(partial * 100)}%)` : "");
  fileView.fill.style.width = `${percent}%`;
  fileView.line.textContent = text;
  fileView.bar.setAttribute("aria-valuenow", String(percent));
  fileView.bar.setAttribute("aria-valuetext", text);
}

function cancelFiles() {
  if (!fileBusy || !fileView || fileView.cancel.disabled) return;
  invoke("cancel_file_operation", { id: fileBusy.id }).catch(() => {});
  fileView.cancel.disabled = true;
  fileView.cancel.textContent = "Cancelling…";
}

function removePhotoTile(path, paint = true) {
  const list = photoTiles.get(path);
  if (!list) {
    forgetPhoto(path);
    return;
  }
  for (const tile of [...list]) tile.drop(paint);
}

/// A photo that moved or was deleted leaves every tile it had, face or photo; its groups then count what is left.
function removeTilesForPath(path, groups) {
  removePhotoTile(path, false);
  for (const [id, tile] of [...faceTiles]) {
    if (tile.crop.path !== path) continue;
    if (tile.group != null) groups.add(tile.group);
    tile.element.remove();
    faceTiles.delete(id);
    faceSelected.delete(id);
  }
  if (faceAnchor != null && !faceTiles.has(faceAnchor)) faceAnchor = null;
  if (faceCursor != null && !faceTiles.has(faceCursor)) faceCursor = null;
}

function finishFiles(report) {
  clearTimeout(fileSheet);
  fileSheet = null;
  fileBusy = null;
  fileView = null;
  if (report.kind === "copy") {
    photoSelected.clear();
    faceSelected.clear();
  } else {
    // Moved and deleted photos leave the page; the ones that stayed (a failure, a skip, one a stop never reached) stay
    // ticked, so they can be tried again.
    const groups = new Set();
    for (const item of report.items) if (item.ok) removeTilesForPath(item.from, groups);
    photoAnchor = photoCursor = null;
    for (const id of groups) updateGroupCount(id).catch(() => {});
    dropEmptySingleCards();
    // The preview was of a file that has just left the disk: put it away rather than show a stale picture.
    const shown = lightboxItems[lightboxAt]?.path;
    if (lightbox && shown && report.items.some((item) => item.ok && item.from === shown)) closePicture();
  }
  paintFaceSelection();
  paintPhotoSelection();
  hideSheet();
  if (report.kind !== "copy") refreshCounts().catch(() => {});
  say(fileOperationNote(report));
  const problems = report.items.filter((item) => !item.ok);
  if (problems.length || report.renamed || report.index === false) showFileReport(report, problems);
}

function fileOperationNote(report) {
  const verb = report.kind === "move" ? "Moved" : report.kind === "copy" ? "Copied"
    : report.kind === "delete_permanent" ? "Permanently deleted" : "Moved";
  let text = report.cancelled ? `Stopped: ${verb.toLowerCase()} ${report.done} of ${report.total}`
    : `${verb} ${plural(report.done, "photo", "photos")}`;
  if (report.kind === "delete") text += " to the Recycle Bin (or for good, if one was too large for it)";
  if (report.renamed) text += ` · ${report.renamed} renamed`;
  if (report.failed) text += ` · ${report.failed} failed`;
  if (report.skipped) text += ` · ${report.skipped} skipped`;
  if (report.index === false) text += " · index update failed; resyncing";
  return text;
}

function showFileReport(report, problems) {
  const box = el("div", { class: "modal-box report" });
  box.append(el("h2", {}, fileOperationNote(report)));
  if (report.index === false) {
    box.append(el("p", {}, "The index couldn't follow the files that changed; DigUp Plus is rescanning your folders."));
  }
  const renamed = report.items.filter((item) => item.ok && item.renamed);
  if (renamed.length) {
    box.append(el("p", {}, "The names were taken, so DigUp Plus added a number:"));
    const list = el("ul", { class: "report-list" });
    for (const item of renamed) list.append(el("li", {}, `${fileBasename(item.from)} → ${fileBasename(item.to)}`));
    box.append(list);
  }
  if (problems.length) {
    box.append(el("p", {}, "Not done:"));
    const list = el("ul", { class: "report-list" });
    for (const item of problems) {
      list.append(el("li", {}, el("div", {}, fileBasename(item.from)),
        el("div", { class: "why" }, item.error || "it wasn't done")));
    }
    box.append(list);
  }
  const actions = el("div", { class: "modal-actions" });
  const longer = problems.filter((item) => item.reason === "path_too_long");
  if (longer.length) {
    const go = el("button", { class: "danger" }, `Delete ${plural(longer.length, "photo", "photos")} Permanently…`);
    go.onclick = () => confirmPermanentFiles(longer.map((item) => item.from));
    actions.append(go);
  }
  const close = el("button", { class: "primary" }, "Close");
  close.onclick = hideSheet;
  actions.append(close);
  box.append(actions);
  showSheet(box);
}

/// The second, explicit action after the Recycle Bin refused paths that are too long (the main window's rule): only
/// those paths, and the first button is Keep.
function confirmPermanentFiles(paths) {
  if (!paths.length || fileBusy) return;
  const box = el("div", { class: "modal-box" });
  box.append(el("h2", {}, `Delete ${plural(paths.length, "photo", "photos")} permanently?`));
  box.append(el("p", {}, "Their paths are too long for the Recycle Bin (260 characters). Permanent deletion cannot "
    + "be undone."));
  const actions = el("div", { class: "modal-actions" });
  const keep = el("button", {}, "Keep Photos");
  keep.setAttribute("data-default", "");
  keep.onclick = hideSheet;
  const go = el("button", { class: "danger" }, `Delete ${plural(paths.length, "photo", "photos")} Permanently`);
  go.onclick = () => startFiles("delete_permanent", null, paths);
  actions.append(keep, go);
  box.append(actions);
  showSheet(box);
}

$("batch-copy").onclick = () => chooseFileOperation("copy").catch((error) => say(String(error), true));
$("batch-move").onclick = () => chooseFileOperation("move").catch((error) => say(String(error), true));
$("batch-delete").onclick = () => chooseFileOperation("delete").catch((error) => say(String(error), true));
$("batch-paths").onclick = () => copyPaths();
$("batch-toggle").onclick = () => {
  if (chosenKeys().length) clearCurrentSelection();
  else selectAllCurrent();
};
$("batch-tc").onclick = () => toTotalCommander(false);
$("batch-tc-all").onclick = () => toTotalCommander(true);
// The bar's buttons take the clicks but not the keyboard: the arrows keep working after a click.
$("batch").onmousedown = (event) => { if (event.target.closest("button")) event.preventDefault(); };
$("photo-modal").onmousedown = (event) => {
  if (event.target === $("photo-modal") && !fileBusy) hideSheet();
};

/// Copy Paths: the chosen photos' paths, one a line, as the main window's bar does.
function copyPaths() {
  const paths = chosenPaths();
  if (!paths.length) return;
  navigator.clipboard.writeText(paths.join("\n"))
    .then(() => say(paths.length === 1 ? "Copied the path" : `Copied ${paths.length.toLocaleString()} paths`))
    .catch((error) => say(`The paths couldn't be copied: ${error}`, true));
}

/// One file alone isn't worth a panel (DigUp handles it faster): two is the smallest list.
const TC_MIN = 2;

/// The chosen photos in Total Commander's panel, or the ones shown when nothing is chosen; `every` asks for every
/// photo shown in this tab. The panel holds the real files, so operations there are the usual ones.
async function toTotalCommander(every) {
  if (!tc) return;
  const chosen = chosenPaths();
  let paths = every || !chosen.length ? activeKeys().map(keyPath) : chosen;
  paths = [...new Set(paths.filter(Boolean))];
  if (paths.length < TC_MIN) {
    say("One file is quicker to handle here.");
    return;
  }
  try {
    const answer = await invoke("open_in_totalcmd", { paths });
    say(answer.opened === answer.total
      ? `Opened ${answer.opened.toLocaleString()} in Total Commander`
      : answer.capped ? `Opened the first ${answer.opened.toLocaleString()} of ${answer.total.toLocaleString()}`
      : `Opened ${answer.opened.toLocaleString()} of ${answer.total.toLocaleString()}: the rest are gone`);
  } catch (error) {
    say(String(error), true);
  }
}

// The main window's keys, for faces and photos: arrows move the cursor, Shift+arrows take a range, Insert ticks and
// moves on, Space shows the big preview, Enter opens the file in its own app, Ctrl+A ticks everything in sight, and
// Delete/F5/F6/F8 are the file actions. The sheets and the preview own the keyboard while they are up.
document.addEventListener("keydown", (event) => {
  if (event.isComposing) return;
  hidePeek();
  const modifier = event.ctrlKey || event.metaKey;
  const inField = event.target instanceof Element && event.target.closest("input, select, textarea");
  if (!$("photo-modal").hidden) {
    if (event.key === "Tab") {
      const buttons = [...$("photo-modal").querySelectorAll("button:not(:disabled)")];
      event.preventDefault();
      if (!buttons.length) return;
      const at = buttons.indexOf(document.activeElement);
      const next = event.shiftKey ? (at <= 0 ? buttons.length - 1 : at - 1) : (at + 1) % buttons.length;
      buttons[next].focus();
    } else if (event.key === "Escape") {
      event.preventDefault();
      if (fileBusy) cancelFiles();
      else hideSheet();
    }
    return;
  }
  if (lightbox) {
    if (PicturePreview.ownsKey(event)) {
      PicturePreview.key(event, lightbox, peoplePreviewHost);
      return;
    }
    if (event.target instanceof Element && event.target.closest("button")
        && (event.key === "Enter" || event.key === " ")) return;
    if (event.key === "Escape" || event.key === " ") { event.preventDefault(); closePicture(); return; }
    if (event.key === "ArrowLeft" || event.key === "ArrowRight"
        || event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault();
      const step = event.key === "ArrowLeft" || event.key === "ArrowUp" ? -1 : 1;
      stepPicture(event.key === "ArrowUp" || event.key === "ArrowDown" ? step * activeColumns() : step);
      return;
    }
    if (event.key === "Enter") {
      const item = lightboxItems[lightboxAt];
      if (item) { event.preventDefault(); openPath(item.path); closePicture(); }
      return;
    }
  }
  // A window shortcut, but not while the editor has unsaved changes: the editor answered it above.
  if (modifier && !event.altKey && event.key.toLowerCase() === "w") {
    event.preventDefault();
    tauri.core.invoke("close_window");
    return;
  }
  if (inField) return;
  if (event.target instanceof Element && event.target.closest("button")
      && (event.key === "Enter" || event.key === " ")) return;
  if (modifier && !event.altKey && event.key.toLowerCase() === "a") {
    event.preventDefault();
    if (event.shiftKey) clearCurrentSelection();
    else selectAllCurrent();
    return;
  }
  switch (event.key) {
    case "ArrowLeft":
    case "ArrowRight":
      if (event.altKey || event.ctrlKey || event.metaKey) return;
      event.preventDefault();
      if (event.shiftKey) extendCursorSelection(event.key === "ArrowRight" ? 1 : -1);
      else moveCursor(event.key === "ArrowRight" ? 1 : -1);
      return;
    case "ArrowUp":
    case "ArrowDown":
      if (event.altKey || event.ctrlKey || event.metaKey) return;
      event.preventDefault();
      if (event.shiftKey) extendCursorSelection((event.key === "ArrowDown" ? 1 : -1) * activeColumns());
      else moveCursor((event.key === "ArrowDown" ? 1 : -1) * activeColumns());
      return;
    case " ":
      if (event.altKey || event.ctrlKey || event.metaKey) return;
      if (!activeKeys().length) return;
      event.preventDefault();
      {
        const key = cursorKey() ?? activeKeys()[0];
        if (cursorKey() == null) setCursor(key);
        const path = keyPath(key);
        if (path) openPicture(path, tab === "groups" ? faceTiles.get(key)?.crop : null);
      }
      return;
    case "Insert":
      if (event.altKey || event.ctrlKey || event.metaKey) return;
      if (cursorKey() == null) {
        if (!activeKeys().length) return;
        setCursor(activeKeys()[0]);
      }
      event.preventDefault();
      toggleCurrent();
      moveCursor(1);
      return;
    case "Enter":
      if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
      {
        const path = cursorPath();
        if (path) { event.preventDefault(); openPath(path); }
      }
      return;
    case "Delete":
      if (!isWindows) return;
      event.preventDefault();
      if (!operationPaths().length) return;
      chooseFileOperation("delete").catch((error) => say(String(error), true));
      return;
    case "F5":
    case "F6":
    case "F8":
      if (!isWindows) return;
      event.preventDefault();
      if (event.key === "F8") {
        if (!operationPaths().length) return;
        chooseFileOperation("delete").catch((error) => say(String(error), true));
      } else {
        if (!chosenPaths().length) return;
        chooseFileOperation(event.key === "F5" ? "copy" : "move").catch((error) => say(String(error), true));
      }
      return;
  }
});

// The files being moved, copied or deleted: the sheet's line moves along. The report comes back from the command
// itself, so `done` here only closes the gap before it. The event is sent to every window; the id tells whose it is.
tauri.event.listen("file-op", ({ payload }) => {
  if (!fileBusy || payload.id !== fileBusy.id || payload.phase !== "progress") return;
  fileBusy.done = payload.done;
  fileBusy.path = payload.path;
  fileBusy.bytes = payload.bytes ?? null;
  fileBusy.size = payload.size ?? null;
  renderFileOperation();
});

async function showAlbum(person) {
  const box = $("album");
  tab = "album";
  albumPerson = person;
  hidePeek();
  resetFaceSelection();
  resetPhotoSelection();
  for (const id of ["groups", "people", "suggested"]) $(id).hidden = true;
  box.hidden = false;
  const back = el("button", { class: "plain" }, "‹ People");
  back.onclick = () => show("people");
  const subtitle = el("p", { class: "sub" });
  const grid = el("div", { class: "photos" });
  box.replaceChildren(el("div", { class: "actions" }, back, el("strong", {}, person.name)), subtitle, grid);
  const reply = await ask({ op: "faces_album", person: person.id, limit: 120 });
  let total = reply.total, loaded = reply.photos.length, more = null;
  const updateSubtitle = () => {
    subtitle.textContent = `${plural(total, "photo", "photos")}`
      + (total > grid.children.length ? `, the newest ${grid.children.length} shown` : "");
  };
  const onChanged = (outcome) => {
    if (outcome === "removed") total = Math.max(0, total - 1);
    updateSubtitle();
    if (more && loaded >= total) more.remove();
    refreshCounts();
  };
  for (const entry of reply.photos) grid.append(photoTile(entry, person, onChanged));
  updateSubtitle();
  renderBatch();
  if (total > loaded) {
    more = el("button", { class: "plain" }, "Show more photos");
    more.onclick = async () => {
      try {
        const next = await ask({ op: "faces_album", person: person.id, limit: 120, offset: loaded });
        for (const entry of next.photos) grid.append(photoTile(entry, person, onChanged));
        loaded += next.photos.length;
        if (loaded >= total) more.remove();
        renderBatch();
      } catch (error) { say(String(error), true); }
    };
    box.append(more);
  }
}

// MARK: The suggestions

/// Photos the matcher thinks are a named person, unconfirmed: one card a person, the same tile and corrections the
/// album uses. Confirming one makes it a `user` label; a copy carries it.
async function renderSuggested() {
  const box = $("suggested");
  box.replaceChildren();
  const reply = await ask({ op: "faces_suggestions", limit: 120 });
  let total = reply.total;
  const setCount = () => { $("suggested-count").textContent = total > 0 ? String(total) : ""; };
  const empty = () => el("p", { class: "note" }, "No suggestions right now. They come from the named people as photos are scanned.");
  setCount();
  if (!reply.people.length) {
    box.append(empty());
    renderBatch();
    return;
  }
  for (const group of reply.people) {
    const person = people.find((one) => one.id === group.id) ?? { id: group.id, name: group.name };
    const card = el("div", { class: "card" });
    const sub = el("p", { class: "sub" });
    let shown = group.photos.length;
    const update = () => { sub.textContent = `${plural(shown, "photo", "photos")} the matcher thinks are ${group.name}`; };
    update();
    card.append(el("div", { class: "name" }, group.name), sub);
    const grid = el("div", { class: "photos" });
    const onChanged = (outcome) => {
      if (outcome === "removed") {
        shown = Math.max(0, shown - 1);
        total = Math.max(0, total - 1);
        update();
        setCount();
        if (shown === 0) card.remove();
        if (total === 0) box.replaceChildren(empty());
      }
      refreshCounts();
    };
    for (const entry of group.photos) grid.append(photoTile(entry, person, onChanged, true));
    card.append(grid);
    box.append(card);
  }
  renderBatch();
}

// MARK: The window

async function refreshCounts() {
  const [status, list] = await Promise.all([ask({ op: "faces_status" }), ask({ op: "faces_people" })]);
  people = list.people;
  $("people-count").textContent = people.length > 0 ? String(people.length) : "";
  $("groups-count").textContent = status.groups > 0 ? String(status.groups) : "";
  $("suggested-count").textContent = status.suggested > 0 ? String(status.suggested) : "";
  const left = status.faces - status.named_faces;
  const pending = status.pending ?? 0;
  const total = status.total ?? 0;
  $("status").textContent = pending > 0
    ? `Finding faces: ${(status.scanned ?? 0).toLocaleString()} of ${total.toLocaleString()} photos (it goes on while this window is closed)`
    : status.faces === 0
      ? (status.scanned > 0 ? `${status.scanned.toLocaleString()} photos looked at, no faces found` : "")
      : `${plural(status.faces, "face", "faces")} in ${plural(status.photos, "photo", "photos")}, ${left.toLocaleString()} not named yet`;
}

/// Face recognition is off: one card that says so and turns it on, instead of three tabs of "Can't read faces".
function facesOffCard(box) {
  const turnOn = el("button", { class: "primary" }, "Turn on face recognition");
  turnOn.onclick = async () => {
    turnOn.disabled = true;
    try {
      await invoke("set_faces", { on: true });
      facesOn = true;
      $("scan").hidden = false;
      $("toolbar").hidden = false;
      loadStrictness();
      say("Looking for faces…");
      await show(tab);
    } catch (error) {
      say(String(error), true);
      turnOn.disabled = false;
    }
  };
  box.replaceChildren(el("div", { class: "card" },
    el("div", { class: "name" }, "Face recognition is off"),
    el("p", { class: "sub" }, "DigUp can find faces while it indexes and group the similar ones, so you can name people. "
      + "Photos and everything else stay searchable without it; turning it on scans the photos already indexed."),
    el("div", { class: "actions" }, turnOn)));
}

async function show(name) {
  tab = name;
  albumPerson = null;
  hidePeek();
  resetFaceSelection();
  resetPhotoSelection();
  $("refresh-groups").hidden = true;
  for (const button of document.querySelectorAll("#tabs button")) button.setAttribute("aria-selected", String(button.dataset.tab === name));
  for (const id of ["groups", "people", "suggested", "album"]) $(id).hidden = id !== name;
  if (facesOn === false) {
    facesOffCard($(name));
    $("groups-count").textContent = $("people-count").textContent = $("suggested-count").textContent = "";
    $("status").textContent = "Face recognition is off";
    $("undo").disabled = true;
    renderBatch();
    return;
  }
  try {
    await refreshCounts();
    if (name === "groups") await renderGroups();
    else if (name === "suggested") await renderSuggested();
    else await renderPeople();
  } catch (error) {
    const box = $(name);
    box.replaceChildren(el("p", { class: "error" }, `Can't read the faces: ${error}`));
  }
  renderBatch();
  $("undo").disabled = false;
}

for (const button of document.querySelectorAll("#tabs button")) button.onclick = () => show(button.dataset.tab);
$("refresh-groups").onclick = async () => {
  $("refresh-groups").hidden = true;
  await show(tab === "album" ? "groups" : tab);
};
$("undo").onclick = async () => {
  try {
    const reply = await ask({ op: "faces_undo" });
    say(reply.undone ? `Undid: ${reply.undone}` : "Nothing to undo");
    await show(tab === "album" ? "people" : tab);
  } catch (error) { say(String(error), true); }
};
// The helper's events say when its work changed, not when the window should jump: counts update in place, and a
// regroup only offers a Refresh link. A redraw would lose the scroll place and any "Show more" pages, which the
// main window never does while someone is browsing.
let seenGroups = -1;
let deferGroups = false;

async function onFacesEvent(event) {
  if (facesOn === false) return;
  if (event.state === "scanning") {
    if (!document.activeElement?.matches("input, select")) await refreshCounts();
    return;
  }
  if (event.state !== "grouped") return;
  if (typeof event.groups === "number") seenGroups = event.groups;
  // The user asked for this regroup by changing the strictness: redraw the list they are looking at. A background
  // regroup only shows the link, so it cannot move the page while someone is browsing.
  if (refreshAfterRegroup) {
    refreshAfterRegroup = false;
    await show(tab === "album" ? "groups" : tab);
    $("face-strictness-note").textContent = "Groups rebuilt.";
    return;
  }
  await refreshCounts();
  $("refresh-groups").hidden = false;
}

tauri.event.listen("helper", ({ payload }) => {
  if (payload?.from !== "index") return;
  const event = payload.event || {};
  if (event.event === "faces") onFacesEvent(event).catch(() => {});
});

window.addEventListener("focus", async () => {
  if (tab === "album" || document.activeElement?.matches("input")) return;
  try {
    const status = await ask({ op: "faces_status" });
    await refreshCounts();
    if (seenGroups !== -1 && status.groups !== seenGroups) $("refresh-groups").hidden = false;
    seenGroups = status.groups;
  } catch { /* the next look tries again */ }
});

async function initScan() {
  try {
    const info = await invoke("settings_info");
    facesOn = Boolean(info.faces);
    tc = info.totalcmd?.path || null;
    $("toolbar").hidden = !facesOn;
    if (!facesOn) { $("scan").hidden = true; renderBatch(); return; }
    $("scan").hidden = false;
    loadStrictness();
    $("scan").onclick = async () => {
      $("scan").disabled = true;
      try {
        await invoke("set_faces", { on: true });
        say("Looking for faces...");
        await refreshCounts();
      } catch (error) { say(String(error), true); }
      $("scan").disabled = false;
    };
  } catch { $("scan").hidden = true; }
  renderBatch();
}

// MARK: Grouping strictness

/// How alike two faces must be to be offered as one person: the results window's look-alike Difference, for faces. The
/// value lives in faces.sqlite's thresholds, which the search helper owns; the index helper regroups when it starts, so
/// the change bounces it once. The People window is told by its grouped event.
let strictnessTimer = null;
/// The next `grouped` event is the answer to the user's strictness change: redraw instead of offering the link. A
/// background regroup keeps the link, so browsing is not yanked away.
let refreshAfterRegroup = false;

function setStrictness(percent) {
  $("face-strictness").value = percent;
  for (const preset of [45, 55, 65]) $(`face-preset-${preset}`).classList.toggle("on", percent === preset);
}

async function loadStrictness() {
  try {
    const thresholds = await ask({ op: "faces_thresholds" });
    setStrictness(Math.round((thresholds.clustering ?? 0.55) * 100));
  } catch { /* the default (55) stays */ }
}

function saveStrictness() {
  const percent = Number($("face-strictness").value);
  const note = $("face-strictness-note");
  if (!Number.isFinite(percent) || percent < 35 || percent > 75) {
    note.textContent = "Grouping strictness is a percentage, 35 to 75.";
    return;
  }
  note.textContent = "";
  setStrictness(percent);
  clearTimeout(strictnessTimer);
  strictnessTimer = setTimeout(async () => {
    try {
      await ask({ op: "faces_set_thresholds", clustering: percent / 100, margin: 0.05 });
      // The index helper regroups on start: bounce it, so the new strictness shows up now rather than at the next launch.
      await invoke("set_faces", { on: true });
      refreshAfterRegroup = true;
      note.textContent = "Groups are being rebuilt with the new strictness.";
    } catch (error) {
      note.textContent = String(error);
    }
  }, 500);
}

$("face-strictness").oninput = () => {
  const percent = Number($("face-strictness").value);
  for (const preset of [45, 55, 65]) $(`face-preset-${preset}`).classList.toggle("on", percent === preset);
  saveStrictness();
};
for (const preset of [45, 55, 65]) {
  $(`face-preset-${preset}`).onclick = () => {
    $("face-strictness").value = preset;
    saveStrictness();
  };
}

// Settings → General → Total Commander: the bar's two buttons show the moment a program is chosen there.
tauri.event.listen("totalcmd", ({ payload }) => {
  tc = payload || null;
  renderBatch();
});

// Its size, for the next time it opens (the shell keeps it when the window closes).
let sizeTimer = null;
function reportSize() {
  invoke("people_resized", { width: window.innerWidth, height: window.innerHeight }).catch(() => {});
}
window.addEventListener("resize", () => {
  clearTimeout(sizeTimer);
  sizeTimer = setTimeout(reportSize, 300);
});
reportSize();

// The results window's hover peek, unchanged: the same 300 ms, the same bottom-right corner at the pointer, the same
// caption strip and the same screen-pixel render. People has no PDF/doc or look-alike album behind a tile, so those are
// the one item and no pages.
function rememberPhotoInfo(path, reply) {
  if (reply?.width > 0 && reply?.height > 0) photoInfo.set(path, { width: reply.width, height: reply.height });
}

function dateOf(seconds) {
  return new Date(seconds * 1000).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
}

/// Sizes the way file managers count them (1 KB = 1,000 bytes): "62 KB", "2.1 MB".
function bytes(count) {
  if (count < 1000) return `${count} bytes`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = count / 1000, unit = 0;
  while (value >= 1000 && unit < units.length - 1) { value /= 1000; unit += 1; }
  return `${value >= 10 || unit === 0 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`;
}

/// The same facts line as the results window: type, date, the picture's shown size and its file size.
function photoFacts(hit) {
  const info = photoInfo.get(hit.path) ?? hit.info ?? {};
  const parts = ["Image"];
  if (hit.modified) parts.push(dateOf(hit.modified));
  if (info.width && info.height) parts.push(`${info.width} × ${info.height}`);
  if (hit.size > 0) parts.push(bytes(hit.size));
  return parts.join(" · ");
}

Peek.init({
  albumFor: () => null,
  video: null,
  partsOf: () => 0,
  partOf: () => 0,
  clampPart: (value) => value,
  partLabel: () => "",
  renderOf: (hit) => (hit.kind === "image" ? ["image", 0] : null),
  rendered: (path, kind, loc, pixels) => ask({ op: "render", path, kind, pixels }).then((reply) => {
    rememberPhotoInfo(path, reply);
    return renderURL(reply);
  }),
  forgetRender: () => {},
  caption: (hit) => ({
    name: fileBasename(hit.path),
    facts: photoFacts(hit),
    place: hit.path.replace(/[\\/][^\\/]*$/, ""),
  }),
  fillText: null,
  scrollRoot: $("main"),
});

(async () => { await initScan(); await show("groups"); })();
