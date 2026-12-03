// DOWNSTREAM-FORK (2026-11-18): DigUp's People window (docs/person-recognition.md §10), after Picasa's "name this face". The index helper finds
// faces and groups the similar ones; here a group is shown as a few of its faces and the person says who it is. Everything goes to
// search-service as `faces_*` questions. Faces are cut out of the photo here: the boxes are in the coordinates of the picture the face
// program read (the photo at most 1024 px on its longer side), so a larger photo is scaled down to that before the cut.
"use strict";

const tauri = window.__TAURI__;
const ask = (request) => tauri.core.invoke("ask", { request });
const invoke = (command, args) => tauri.core.invoke(command, args);
const fileURL = (path) => tauri.core.convertFileSrc(path);
const $ = (id) => document.getElementById(id);

const PICTURE_SIDE = 1024;
let tab = "groups";
let people = [];
/// null until `settings_info` answers; false shows the "turn it on" card instead of the tabs' errors.
let facesOn = null;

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
      if (!direct.test(path)) source = fileURL((await ask({ op: "render", path, kind: "image", pixels: PICTURE_SIDE })).image);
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
  canvas.ondblclick = () => openPicture(crop.path, crop);
  return canvas;
}

// MARK: The whole picture

/// A face is cut out of a photo; this shows the photo itself, with the face marked, on a double-click or Space.
let lightbox = null;

function closePicture() {
  if (lightbox) lightbox.remove();
  lightbox = null;
}

async function openPicture(path, crop) {
  closePicture();
  const image = el("img", { alt: "", title: path });
  const frame = el("div", { class: "lightbox-frame" }, image);
  const overlay = el("div", { class: "lightbox", title: "Click outside or press Esc to close" }, frame);
  overlay.onclick = (event) => { if (event.target === overlay) closePicture(); };
  document.body.append(overlay);
  lightbox = overlay;
  try {
    // `render` turns the picture the right way up and keeps its size when it is small.
    const rendered = await ask({ op: "render", path, kind: "image", pixels: PICTURE_SIDE });
    image.src = fileURL(rendered.image);
    await image.decode();
    if (crop) {
      // The face boxes are in the prepared picture's pixels (its longer side PICTURE_SIDE): the same scale
      // drawFace uses, then the size the picture is shown at.
      const longer = Math.max(image.naturalWidth, image.naturalHeight);
      const toPhoto = longer > PICTURE_SIDE ? longer / PICTURE_SIDE : 1;
      const scaleX = image.clientWidth / image.naturalWidth;
      const scaleY = image.clientHeight / image.naturalHeight;
      const mark = el("div", { class: "lightbox-box" });
      mark.style.left = `${crop.x * toPhoto * scaleX}px`;
      mark.style.top = `${crop.y * toPhoto * scaleY}px`;
      mark.style.width = `${crop.w * toPhoto * scaleX}px`;
      mark.style.height = `${crop.h * toPhoto * scaleY}px`;
      frame.append(mark);
    }
  } catch (error) {
    say(String(error), true);
    closePicture();
  }
}

window.addEventListener("keydown", (event) => { if (event.key === "Escape") closePicture(); });

// MARK: Choosing faces

// The main window's selection, for faces: a click moves the cursor (the name field acts on it), Ctrl/Shift+click
// and the checkbox tick, Ctrl+A ticks everything in sight, and Space ticks the face with the keyboard. Ticked
// faces get the batch actions; nothing here rebuilds the grid, it only repaints the tiles and the bar.
const faceTiles = new Map();      // face id -> { crop, group, element }
let faceSelected = new Set();     // ticked face ids
let faceAnchor = null;            // where a Shift+click starts
let faceCursor = null;            // the face under the last click
let bansToken = 0;
let singleInput = null, singleName = null, singleIDs = new Set();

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
  cell.onkeydown = (event) => {
    if (event.target.closest("button, input, select")) return;   // the checkbox's own Space/Enter is its own
    if (event.key === " " || event.key === "Spacebar") { event.preventDefault(); toggleFace(crop.id); }
    else if (event.key === "Enter") { event.preventDefault(); openPicture(crop.path, crop); }
    else if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "a") {
      event.preventDefault();
      selectAllFaces();
    }
  };
  faceTiles.set(crop.id, { crop, group, element: cell });
  return cell;
}

function visibleFaceIDs() { return [...faceTiles.keys()]; }

function pickFace(crop, event) {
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
  if (faceSelected.has(id)) faceSelected.delete(id);
  else faceSelected.add(id);
  faceAnchor = id;
  faceCursor = id;
  paintFaceSelection();
}

function selectAllFaces() {
  faceSelected = new Set(visibleFaceIDs());
  paintFaceSelection();
}

function resetFaceSelection() {
  faceTiles.clear();
  faceSelected.clear();
  faceAnchor = null;
  faceCursor = null;
  singleInput = singleName = null;
  singleIDs = new Set();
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
  if (singleName) singleName.disabled = !(faceCursor && singleIDs.has(faceCursor) && singleInput.value.trim() !== "");
  updateFaceBatch();
}

function selectedFaceTiles() {
  return [...faceSelected].map((id) => faceTiles.get(id)).filter(Boolean);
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
  const bar = $("face-batch");
  const tiles = selectedFaceTiles();
  bar.hidden = tiles.length === 0;
  if (tiles.length === 0) {
    $("face-batch-count").textContent = "";
    $("face-batch-bans").hidden = true;
    return;
  }
  $("face-batch-count").textContent = `${tiles.length} selected`;
  const pick = $("face-batch-person");
  if (people.length === 0) {
    pick.hidden = true;
  } else {
    pick.hidden = false;
    if (pick.options.length !== people.length + 1) {
      pick.replaceChildren(el("option", { value: "" }, "This is\u2026"),
        ...people.map((person) => el("option", { value: String(person.id) }, person.name)));
    }
  }
  // "Not in this group" only when the whole selection is shown inside one group.
  const groups = new Set(tiles.map((tile) => tile.group).filter((id) => id != null));
  $("face-batch-ban").hidden = !(groups.size === 1 && tiles.every((tile) => tile.group != null));
  $("face-batch-ban").title = groups.size === 1
    ? "These faces are not part of this group (they stay available as singles)"
    : "Select faces inside one group to leave that group";
  $("face-batch-ignore").hidden = false;
  updateFaceBatchBans(tiles);
}

$("face-batch-person").onchange = async () => {
  const person = Number($("face-batch-person").value);
  const tiles = selectedFaceTiles();
  $("face-batch-person").value = "";
  if (!person || tiles.length === 0) return;
  try {
    await ask({ op: "faces_assign", faces: tiles.map((tile) => tile.crop.id), person });
    say(`Assigned ${tiles.length} ${tiles.length === 1 ? "face" : "faces"}`);
    await show("groups");
  } catch (error) { say(String(error), true); }
};

$("face-batch-ban").onclick = async () => {
  const tiles = selectedFaceTiles();
  const groups = new Set(tiles.map((tile) => tile.group));
  if (tiles.length === 0 || groups.size !== 1 || [...groups][0] == null) return;
  const group = [...groups][0];
  try {
    await ask({ op: "faces_group_exclude", group, faces: tiles.map((tile) => tile.crop.id) });
    say("Left out of this group; they are under Single faces");
    await show("groups");
  } catch (error) { say(String(error), true); }
};

$("face-batch-clear-bans").onclick = async () => {
  const tiles = selectedFaceTiles();
  if (tiles.length === 0) return;
  try {
    await ask({ op: "faces_clear_bans", faces: tiles.map((tile) => tile.crop.id) });
    say("Bans cleared; the next grouping may place them again");
    await updateFaceBatch();
  } catch (error) { say(String(error), true); }
};

$("face-batch-ignore").onclick = async () => {
  const tiles = selectedFaceTiles();
  if (tiles.length === 0) return;
  try {
    await ask({ op: "faces_ignore", faces: tiles.map((tile) => tile.crop.id) });
    say("Left out (not people)");
    await show("groups");
  } catch (error) { say(String(error), true); }
};

$("face-batch-clear").onclick = () => { faceSelected.clear(); paintFaceSelection(); };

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
  const singles = await ask({ op: "faces_ungrouped", limit: 24 });
  if (singles.faces.length > 0) box.append(singlesCard(singles.faces));
  $("groups-count").textContent = reply.total > 0 ? String(reply.total) : "";
  if (reply.total > reply.groups.length) {
    let shown = reply.groups.length;
    const more = el("button", { class: "plain" }, "Show more groups");
    more.onclick = async () => {
      try {
        const next = await ask({ op: "faces_groups", limit: 60, sample: 6, offset: shown });
        for (const group of next.groups) box.append(groupCard(group));
        shown += next.groups.length;
        $("groups-count").textContent = String(next.total);
        if (shown >= next.total) more.remove();
      } catch (error) { say(String(error), true); }
    };
    box.append(more);
  }
}

/// The faces no group holds, offered one by one. A click puts the cursor on one (the name field acts on it); ticking
/// them is how a batch of them is named, left out or allowed back into a group.
function singlesCard(faces) {
  const grid = el("div", { class: "faces big singles" });
  const card = el("div", { class: "card" },
    el("div", { class: "head" }, el("span", { class: "title" }, "Single faces"),
      el("span", { class: "sub" }, "No group holds them")),
    grid);
  for (const crop of faces) grid.append(faceTile(crop, null));
  singleIDs = new Set(faces.map((crop) => crop.id));
  const input = el("input", { type: "text", placeholder: "Name this face", maxLength: 200 });
  const name = el("button", { class: "primary", disabled: true }, "Name");
  singleInput = input;
  singleName = name;
  input.oninput = () => { name.disabled = !(faceCursor && singleIDs.has(faceCursor) && input.value.trim() !== ""); };
  input.onkeydown = (event) => { if (event.key === "Enter" && !name.disabled) name.click(); };
  name.onclick = async () => {
    if (!faceCursor || !singleIDs.has(faceCursor)) return;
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
  const card = el("div", { class: "card" },
    el("div", { class: "head" }, el("span", { class: "title" }, "Who is this?"),
      el("span", { class: "sub" }, `${plural(group.faces, "face", "faces")} in ${plural(group.photos, "photo", "photos")}`)),
    faces);

  const input = el("input", { type: "text", placeholder: "Name", maxLength: 200 });
  const name = el("button", { class: "primary", disabled: true }, "Name");
  input.oninput = () => { name.disabled = input.value.trim() === ""; };
  const finish = async (work, message) => {
    try { await work(); say(message); card.remove(); await refreshCounts(); }
    catch (error) { say(String(error), true); }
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
          } catch (error) { say(String(error), true); }
        };
        card.append(more);
      }
    } catch (error) { say(String(error), true); }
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
/// corrections. `refresh` redraws whatever showed it.
function photoTile(entry, person, refresh) {
  const image = el("img", { loading: "lazy", title: entry.path });
  image.ondblclick = () => openPicture(entry.path);
  if (direct.test(entry.path)) image.src = fileURL(entry.path);
  else ask({ op: "render", path: entry.path, kind: "image", pixels: 256 }).then((r) => { image.src = fileURL(r.image); }).catch(() => {});
  const suggested = entry.source === "auto";
  const badge = el("span", { class: `badge ${suggested ? "suggested" : "confirmed"}` },
                      suggested ? "Suggested" : "Confirmed");
  const actions = el("div", { class: "photo-actions" });
  const act = (label, work) => {
    const button = el("button", { class: "link" }, label);
    button.onclick = async () => {
      try { await work(); await refresh(); } catch (error) { say(String(error), true); }
    };
    return button;
  };
  if (entry.face != null) {
    if (suggested) {
      actions.append(act("Confirm", () => ask({ op: "faces_confirm", face: entry.face, person: person.id })));
    }
    actions.append(act("Not this person", () => ask({ op: "faces_not_person", face: entry.face, person: person.id })));
    actions.append(act("Ignore", () => ask({ op: "faces_ignore", faces: [entry.face] })));
    const someoneElse = el("button", { class: "link" }, "Someone else");
    someoneElse.onclick = () => {
      const input = el("input", { type: "text", placeholder: "Who?", maxLength: 200 });
      const go = el("button", { class: "link" }, "Name");
      actions.replaceChildren(input, go);
      input.focus();
      go.onclick = async () => {
        const text = input.value.trim();
        if (!text) return;
        try { await ask({ op: "faces_split", person: person.id, faces: [entry.face], name: text }); await refresh(); }
        catch (error) { say(String(error), true); }
      };
      input.onkeydown = (event) => { if (event.key === "Enter") go.click(); };
    };
    actions.append(someoneElse);
  }
  return el("figure", { class: "photo" }, image, badge, actions);
}

async function showAlbum(person) {
  const box = $("album");
  resetFaceSelection();
  for (const id of ["groups", "people", "suggested"]) $(id).hidden = true;
  box.hidden = false;
  const back = el("button", { class: "plain" }, "‹ People");
  back.onclick = () => show("people");
  box.replaceChildren(el("div", { class: "actions" }, back, el("strong", {}, person.name)));
  const reply = await ask({ op: "faces_album", person: person.id, limit: 120 });
  const grid = el("div", { class: "photos" });
  const refresh = async () => { await showAlbum(person); await refreshCounts(); };
  for (const entry of reply.photos) grid.append(photoTile(entry, person, refresh));
  box.append(el("p", { class: "sub" }, `${plural(reply.total, "photo", "photos")}${reply.total > reply.photos.length ? `, the newest ${reply.photos.length} shown` : ""}`), grid);
  if (reply.total > reply.photos.length) {
    const more = el("button", { class: "plain" }, "Show more photos");
    more.onclick = async () => {
      try {
        const next = await ask({ op: "faces_album", person: person.id, limit: 120, offset: grid.children.length });
        for (const entry of next.photos) grid.append(photoTile(entry, person, refresh));
        if (grid.children.length >= next.total) more.remove();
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
  $("suggested-count").textContent = reply.total > 0 ? String(reply.total) : "";
  if (!reply.people.length) {
    box.append(el("p", { class: "note" }, "No suggestions right now. They come from the named people as photos are scanned."));
    return;
  }
  const refresh = async () => { await renderSuggested(); await refreshCounts(); };
  for (const group of reply.people) {
    const person = people.find((one) => one.id === group.id) ?? { id: group.id, name: group.name };
    const card = el("div", { class: "card" });
    card.append(el("div", { class: "name" }, group.name),
      el("p", { class: "sub" }, `${plural(group.photos.length, "photo", "photos")} the matcher thinks are ${group.name}`));
    const grid = el("div", { class: "photos" });
    for (const entry of group.photos) grid.append(photoTile(entry, person, refresh));
    card.append(grid);
    box.append(card);
  }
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
  resetFaceSelection();
  for (const button of document.querySelectorAll("#tabs button")) button.setAttribute("aria-selected", String(button.dataset.tab === name));
  for (const id of ["groups", "people", "suggested", "album"]) $(id).hidden = id !== name;
  if (facesOn === false) {
    facesOffCard($(name));
    $("groups-count").textContent = $("people-count").textContent = $("suggested-count").textContent = "";
    $("status").textContent = "Face recognition is off";
    $("undo").disabled = true;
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
  $("undo").disabled = false;
}

for (const button of document.querySelectorAll("#tabs button")) button.onclick = () => show(button.dataset.tab);
$("undo").onclick = async () => {
  try {
    const reply = await ask({ op: "faces_undo" });
    say(reply.undone ? `Undid: ${reply.undone}` : "Nothing to undo");
    await show(tab === "album" ? "people" : tab);
  } catch (error) { say(String(error), true); }
};
window.addEventListener("keydown", (event) => {
  if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "w") tauri.core.invoke("close_window");
});
// New groups can arrive while the window is open (indexing goes on). The index helper says so: the shell forwards its
// events to every window, so there is nothing to poll. `scanning` updates the counts; `grouped` redraws, unless a name
// is being typed — then the redraw waits for the field to lose focus, so it can't clear what the person wrote.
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
  if (document.activeElement?.matches("input, select")) { deferGroups = true; return; }
  await show(tab === "album" ? "groups" : tab);
}

tauri.event.listen("helper", ({ payload }) => {
  if (payload?.from !== "index") return;
  const event = payload.event || {};
  if (event.event === "faces") onFacesEvent(event).catch(() => {});
});

document.addEventListener("focusout", () => {
  if (!deferGroups || document.activeElement?.matches("input, select")) return;
  deferGroups = false;
  show(tab === "album" ? "groups" : tab);
});

window.addEventListener("focus", async () => {
  if (tab === "album" || document.activeElement?.matches("input")) return;
  try {
    const status = await ask({ op: "faces_status" });
    if (seenGroups === -1 || status.groups === seenGroups) await refreshCounts();
    else await show(tab);
    seenGroups = status.groups;
  } catch { /* the next look tries again */ }
});

async function initScan() {
  try {
    const info = await invoke("settings_info");
    facesOn = Boolean(info.faces);
    if (!facesOn) { $("scan").hidden = true; return; }
    $("scan").hidden = false;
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
}

(async () => { await initScan(); await show("groups"); })();
