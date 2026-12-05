// The big picture and its editor, shared by the results and People windows: Space's sheet, the Rotate/Flip/Crop/Resize/
// Format/Undo tools, the crop box and the save. The results window keeps its PDF, document, video, audio and code views
// around it; People uses the same sheet for its photos. Nothing here knows the page: the host supplies the notes, the
// refresh, the undo, the open and the render.
"use strict";

const PicturePreview = (() => {
  const invoke = (command, args) => window.__TAURI__.core.invoke(command, args);
  const ask = (request) => invoke("ask", { request });
  const fileURL = (path) => window.__TAURI__.core.convertFileSrc(path);
  const isMac = /Mac/.test(navigator.platform);
  const element = (tag, className, text) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  };
/// 24-grid strokes, drawn at 16 px and coloured by the button.
const EDIT_ICONS = {
  left: '<polyline points="3 5 3 10 8 10"/><path d="M4.6 15a8.5 8.5 0 1 0 1.9-8.9L3 10"/>',
  right: '<polyline points="21 5 21 10 16 10"/><path d="M19.4 15a8.5 8.5 0 1 1-1.9-8.9L21 10"/>',
  flipH: '<path d="M12 3v18"/><path d="M9 7 4 12l5 5"/><path d="m15 7 5 5-5 5"/>',
  flipV: '<path d="M3 12h18"/><path d="M7 9l5-5 5 5"/><path d="m7 15 5 5 5-5"/>',
  resize: '<path d="M15 3h6v6"/><path d="M9 21H3v-6"/><path d="m21 3-7 7"/><path d="m3 21 7-7"/>',
  crop: '<path d="M6 2v14a2 2 0 0 0 2 2h14"/><path d="M18 22V8a2 2 0 0 0-2-2H2"/>',
  reset: '<path d="M3 12a9 9 0 1 0 3-6.7"/><polyline points="3 4 3 10 9 10"/>',
  undo: '<path d="M9 14 4 9l5-5"/><path d="M4 9h11a5 5 0 0 1 0 10h-3"/>',
  link: '<path d="M10 13a5 5 0 0 0 7 0l2-2a5 5 0 0 0-7-7l-1 1"/>' +
        '<path d="M14 11a5 5 0 0 0-7 0l-2 2a5 5 0 0 0 7 7l1-1"/>',
  format: '<rect x="3" y="3" width="18" height="18" rx="2"/><path d="M3 15l5-5 4 4 3-3 6 6"/>',
  check: '<polyline points="20 6 9 17 4 12"/>',
  cancel: '<path d="M18 6 6 18"/><path d="m6 6 12 12"/>',
};

function editButton(icon, title, text = "") {
  const button = element("button", "edit-button", text);
  const svg = `<svg viewBox="0 0 24 24" aria-hidden="true">${EDIT_ICONS[icon]}</svg>`;
  button.insertAdjacentHTML("afterbegin", svg);
  button.title = title;
  button.setAttribute("aria-label", title);
  return button;
}

let bigEditorState = null;   // the operation on screen: at most one is pending; nothing is written until Save
let bigCropper = null;       // Crop mode's box, on the big canvas itself
let bigPendingTool = null;   // the tool clicked while a save stood in the way: opened once the saved file is back

function closeBigCropper() {
  if (!bigCropper) return;
  try { bigCropper.destroy(); } catch {}
  bigCropper = null;
}

/// The big preview's picture tools, in a rail down the left side: a portrait picture leaves its room to the sides, so
/// the picture keeps the window's height. One operation at a time: turn/flip, crop, size or format - Save writes it,
/// Discard drops it, and asking to leave or to use another tool while it is pending asks first.
function bigEditor(hit, dims, host) {
  closeBigCropper();
  const state = {
    angle: 0, fx: false, fy: false,
    crop: null,                         // in the turned picture's own pixels: { x, y, width, height }
    width: 0, height: 0,                // the size Save writes; the crop's own until Resize changes it
    format: "keep", quality: 92,
    sourceW: 0, sourceH: 0, renderW: 0, renderH: 0, ready: false, image: new Image(),
    panel: null,                        // "resize" | "format"
    cropping: false,
    confirm: null,                      // the question on screen, if any
  };
  bigEditorState = state;

  const body = element("div", "edit-body");
  const rail = element("div", "edit-rail");
  const stage = element("div", "edit-stage");
  const frame = element("div", "edit-frame");
  const canvas = element("canvas", "edit-canvas");
  frame.append(canvas);
  stage.append(frame);
  const confirmBar = element("div", "edit-confirm");
  confirmBar.hidden = true;

  const turned = () => state.angle % 180 !== 0;
  const base = () => turned() ? { width: state.sourceH, height: state.sourceW }
                              : { width: state.sourceW, height: state.sourceH };
  const uncropped = () => state.crop ? { width: state.crop.width, height: state.crop.height } : base();
  const target = () => state.width && state.height ? { width: state.width, height: state.height } : uncropped();
  const pendingKind = () => {
    if (!state.ready) return null;
    if (state.angle !== 0 || state.fx || state.fy) return "turn";
    if (state.crop) return "crop";
    const own = uncropped();
    const now = target();
    if (now.width !== own.width || now.height !== own.height) return "size";
    if (state.format !== "keep") return "format";
    return null;
  };
  const dirty = () => pendingKind() !== null;
  state.isDirty = dirty;
  const KIND = { turn: "turn", crop: "crop", size: "size", format: "format" };

  // The picture is fitted to the stage (both sides), then the wheel zooms it around the pointer and a drag pans it,
  // as in Image Sorter. Crop mode hands the canvas to Cropper, which has its own zoom; the view goes back to fit when
  // an edit redraws it.
  let zoom = 1, panX = 0, panY = 0, panning = false, panStart = null;
  function applyView() {
    canvas.style.transformOrigin = "center center";
    canvas.style.transform = zoom === 1 && !panX && !panY ? "" : `translate(${panX}px, ${panY}px) scale(${zoom})`;
    canvas.style.cursor = zoom > 1 ? "grab" : "";
  }
  function clampPan() {
    const width = canvas.clientWidth * zoom, height = canvas.clientHeight * zoom;
    const maxX = Math.max(0, (width - stage.clientWidth) / 2);
    const maxY = Math.max(0, (height - stage.clientHeight) / 2);
    panX = Math.max(-maxX, Math.min(maxX, panX));
    panY = Math.max(-maxY, Math.min(maxY, panY));
  }
  function fitCanvas() {
    if (!state.ready) return;
    const roomWidth = Math.max(1, stage.clientWidth - 32);
    const roomHeight = Math.max(1, stage.clientHeight - 32);
    const scale = Math.min(1, roomWidth / canvas.width, roomHeight / canvas.height);
    canvas.style.width = `${Math.max(1, Math.round(canvas.width * scale))}px`;
    canvas.style.height = `${Math.max(1, Math.round(canvas.height * scale))}px`;
    applyView();
  }
  function resetView() {
    zoom = 1;
    panX = panY = 0;
    applyView();
  }
  function zoomTo(deltaY, anchorX, anchorY) {
    const old = zoom;
    zoom = Math.max(0.1, Math.min(10, zoom + (deltaY < 0 ? 0.1 : -0.1)));
    if (zoom === old) return;
    const rect = stage.getBoundingClientRect();
    const ox = rect.left + rect.width / 2, oy = rect.top + rect.height / 2;
    const k = zoom / old;
    panX = panX * k + (anchorX - ox) * (1 - k);
    panY = panY * k + (anchorY - oy) * (1 - k);
    clampPan();
    applyView();
  }
  stage.addEventListener("wheel", (event) => {
    if (state.cropping || !state.ready) return;
    event.preventDefault();
    zoomTo(event.deltaY, event.clientX, event.clientY);
  }, { passive: false });
  stage.addEventListener("pointerdown", (event) => {
    if (state.cropping || event.button !== 0 || zoom <= 1) return;
    event.preventDefault();
    panning = true;
    panStart = { x: event.clientX, y: event.clientY, panX, panY };
    stage.setPointerCapture(event.pointerId);
    canvas.style.cursor = "grabbing";
  });
  stage.addEventListener("pointermove", (event) => {
    if (!panning) return;
    panX = panStart.panX + (event.clientX - panStart.x);
    panY = panStart.panY + (event.clientY - panStart.y);
    clampPan();
    applyView();
  });
  const stopPan = () => {
    if (!panning) return;
    panning = false;
    panStart = null;
    canvas.style.cursor = zoom > 1 ? "grab" : "";
  };
  stage.addEventListener("pointerup", stopPan);
  stage.addEventListener("pointercancel", stopPan);
  const onResize = () => { if (bigEditorState === state && !state.cropping) fitCanvas(); };
  window.addEventListener("resize", onResize);
  state.onClose = () => window.removeEventListener("resize", onResize);

  // The turned, flipped picture at the preview's own resolution; the crop and the size are then cut out of it, so the
  // screen shows exactly what Save writes.
  const draw = () => {
    if (!state.ready) return;
    const own = base();
    const scale = Math.min(1, 1800 / Math.max(own.width, own.height));
    const turnedCanvas = document.createElement("canvas");
    turnedCanvas.width = Math.max(1, Math.round(own.width * scale));
    turnedCanvas.height = Math.max(1, Math.round(own.height * scale));
    const paint = turnedCanvas.getContext("2d");
    paint.imageSmoothingQuality = "high";
    paint.translate(turnedCanvas.width / 2, turnedCanvas.height / 2);
    paint.scale(state.fx ? -1 : 1, state.fy ? -1 : 1);
    paint.rotate((state.angle * Math.PI) / 180);
    const drawWidth = turned() ? turnedCanvas.height : turnedCanvas.width;
    const drawHeight = turned() ? turnedCanvas.width : turnedCanvas.height;
    paint.drawImage(state.image, -drawWidth / 2, -drawHeight / 2, drawWidth, drawHeight);

    const { width, height } = target();
    const fit = Math.min(1, 1800 / Math.max(width, height));
    canvas.width = Math.max(1, Math.round(width * fit));
    canvas.height = Math.max(1, Math.round(height * fit));
    const context = canvas.getContext("2d");
    context.imageSmoothingQuality = "high";
    const cut = state.crop || { x: 0, y: 0, width: own.width, height: own.height };
    context.drawImage(turnedCanvas,
      cut.x * scale, cut.y * scale, cut.width * scale, cut.height * scale,
      0, 0, canvas.width, canvas.height);
    zoom = 1;
    panX = panY = 0;
    fitCanvas();
    update();
  };

  // A turn carries the crop box with it (the box is of the picture), and the size goes back to the picture's own.
  const turn = (step) => {
    if (state.crop) {
      const before = base();
      const crop = state.crop;
      state.crop = step === 90
        ? { x: before.height - (crop.y + crop.height), y: crop.x, width: crop.height, height: crop.width }
        : { x: crop.y, y: before.width - (crop.x + crop.width), width: crop.height, height: crop.width };
    }
    state.angle = (state.angle + step + 360) % 360;
    const own = uncropped();
    state.width = own.width;
    state.height = own.height;
    showSize();
    draw();
  };
  const flip = (axis) => {
    if (state.crop) {
      const own = base();
      state.crop = axis === "x"
        ? { ...state.crop, x: own.width - (state.crop.x + state.crop.width) }
        : { ...state.crop, y: own.height - (state.crop.y + state.crop.height) };
    }
    if (axis === "x") state.fx = !state.fx; else state.fy = !state.fy;
    (axis === "x" ? flipH : flipV).classList.toggle("on", axis === "x" ? state.fx : state.fy);
    draw();
  };

  const left = editButton("left", "Rotate left");
  left.onclick = () => turn(-90);
  const right = editButton("right", "Rotate right");
  right.onclick = () => turn(90);
  const flipH = editButton("flipH", "Flip horizontally");
  flipH.onclick = () => flip("x");
  const flipV = editButton("flipV", "Flip vertically");
  flipV.onclick = () => flip("y");
  const sizeButton = editButton("resize", "Resize…");
  sizeButton.onclick = () => { if (state.panel === "resize") donePanel(); else requestTool("resize"); };
  const cropButton = editButton("crop", "Crop…");
  cropButton.onclick = () => requestTool("crop");
  const formatButton = editButton("format", "Format…");
  formatButton.onclick = () => { if (state.panel === "format") donePanel(); else requestTool("format"); };
  const resetButton = editButton("reset", "Discard the changes in this preview");
  resetButton.onclick = discardPending;
  const undoButton = editButton("undo", "Undo the last saved edit (Ctrl+Z)");
  undoButton.onclick = () => { host.undo(); };
  const cancel = element("button", "", "Cancel");
  cancel.onclick = () => requestClose();
  const save = element("button", "primary", "Save");
  save.onclick = () => savePicture(null, false);
  save.disabled = true;
  undoButton.disabled = true;

  // Crop mode: the rail becomes Apply/Cancel, and the box is drawn on the same canvas, at the same size as the
  // picture - no second, smaller window to aim in.
  const cropApply = editButton("check", "Apply the crop");
  cropApply.onclick = () => applyCrop();
  const cropCancel = editButton("cancel", "Leave the picture uncropped");
  cropCancel.onclick = () => cancelCrop();
  const tools = [left, right, flipH, flipV, sizeButton, cropButton, formatButton, resetButton, undoButton];

  function showCropRail(on) {
    for (const button of tools) button.hidden = on;
    cropApply.hidden = !on;
    cropCancel.hidden = !on;
    if (on) { sizePop.hidden = true; formatPop.hidden = true; }
  }

  // One question, used by both the tool switch and the exit: Save, Discard, or stay.
  function askChoice({ title, saveLabel, discardLabel, onSave, onDiscard }) {
    state.confirm = { onSave, onDiscard };
    confirmBar.replaceChildren(element("span", "confirm-title", title));
    const yes = element("button", "text primary", saveLabel);
    yes.onclick = () => { hideConfirm(); onSave(); };
    const no = element("button", "text", discardLabel);
    no.onclick = () => { hideConfirm(); onDiscard(); };
    const stay = element("button", "text", "Keep editing");
    stay.onclick = hideConfirm;
    confirmBar.append(yes, no, stay);
    confirmBar.hidden = false;
    yes.focus({ preventScroll: true });
  }
  function hideConfirm() {
    state.confirm = null;
    confirmBar.hidden = true;
    confirmBar.replaceChildren();
  }

  function requestTool(tool) {
    if (!state.ready || state.cropping) return;
    const kind = pendingKind();
    if (!kind) return beginTool(tool);
    if (state.confirm) return;
    askChoice({
      title: `The ${KIND[kind]} isn't saved`,
      saveLabel: "Save and continue",
      discardLabel: "Discard and continue",
      onSave: () => savePicture(tool, false),
      onDiscard: () => { discardPending(); beginTool(tool); },
    });
  }
  function beginTool(tool) {
    if (tool === "crop") beginCrop();
    else if (tool === "resize") openResize();
    else if (tool === "format") openFormat();
  }
  function requestClose() {
    if (state.confirm) return hideConfirm();
    if (!state.ready || !dirty()) return host.close();
    askChoice({
      title: "Save changes?",
      saveLabel: "Save",
      discardLabel: "Don't save",
      onSave: () => savePicture(null, true),
      onDiscard: host.close,
    });
  }
  function discardPending() {
    state.angle = 0;
    state.fx = state.fy = false;
    state.crop = null;
    state.format = "keep";
    state.quality = 92;
    flipH.classList.remove("on");
    flipV.classList.remove("on");
    if (formatSelect) { formatSelect.value = "keep"; qualityInput.value = "92"; qualityRow.hidden = true; }
    state.width = 0;
    state.height = 0;
    state.panel = null;
    sizePop.hidden = true;
    formatPop.hidden = true;
    showSize();
    draw();
  }

  // Resize: pixels on either side, the chain keeping the ratio, Done keeps the size as the pending operation.
  const sizePop = element("div", "size-pop");
  sizePop.hidden = true;
  const widthRow = element("label", "row");
  widthRow.append(element("span", "", "Width"));
  const widthInput = element("input");
  widthInput.type = "number";
  widthInput.min = "1";
  widthInput.max = "16384";
  widthRow.append(widthInput, element("span", "unit", "px"));
  const heightRow = element("label", "row");
  heightRow.append(element("span", "", "Height"));
  const heightInput = element("input");
  heightInput.type = "number";
  heightInput.min = "1";
  heightInput.max = "16384";
  heightRow.append(heightInput, element("span", "unit", "px"));
  const lock = editButton("link", "Keep the aspect ratio");
  lock.classList.add("on", "lock");
  const summary = element("div", "summary");
  let resizeSnapshot = null;
  const resizeActions = element("div", "panel-actions");
  const resizeCancel = element("button", "text", "Cancel");
  resizeCancel.onclick = () => cancelPanel();
  const resizeDone = element("button", "text primary", "Done");
  resizeDone.onclick = () => donePanel();
  resizeActions.append(resizeCancel, resizeDone);
  sizePop.append(widthRow, heightRow, lock, summary, resizeActions);

  let linked = true;
  lock.onclick = () => {
    linked = !linked;
    lock.classList.toggle("on", linked);
    lock.title = linked ? "Keep the aspect ratio" : "Let width and height move on their own";
    lock.setAttribute("aria-label", lock.title);
  };
  const showSize = () => {
    if (!state.ready) return;
    const own = uncropped();
    const now = target();
    widthInput.value = String(now.width);
    heightInput.value = String(now.height);
    summary.textContent = "";
    summary.append(`Size ${own.width} × ${own.height} → `, element("b", "", `${now.width} × ${now.height}`));
  };
  const typed = (side) => {
    if (!state.ready) return;
    const own = uncropped();
    let width = Math.min(16384, Math.max(1, Math.round(Number(widthInput.value) || own.width)));
    let height = Math.min(16384, Math.max(1, Math.round(Number(heightInput.value) || own.height)));
    if (linked) {
      if (side === "width") height = Math.max(1, Math.min(16384, Math.round(width * own.height / own.width)));
      else width = Math.max(1, Math.min(16384, Math.round(height * own.width / own.height)));
    }
    state.width = width;
    state.height = height;
    widthInput.value = String(width);
    heightInput.value = String(height);
    showSize();
    draw();
  };
  widthInput.oninput = () => typed("width");
  heightInput.oninput = () => typed("height");

  // Format: the same panel, not a sheet of its own. JPEG asks for its quality.
  const formatPop = element("div", "size-pop format-pop");
  formatPop.hidden = true;
  const formatRow = element("label", "row");
  formatRow.append(element("span", "", "Format"));
  const formatSelect = element("select");
  for (const [value, label] of [["keep", "Keep"], ["jpeg", "JPEG"], ["png", "PNG"]]) {
    const option = element("option", "", label);
    option.value = value;
    formatSelect.append(option);
  }
  formatRow.append(formatSelect);
  const qualityRow = element("label", "row");
  qualityRow.append(element("span", "", "Quality"));
  const qualityInput = element("input");
  qualityInput.type = "number";
  qualityInput.min = "60";
  qualityInput.max = "100";
  qualityInput.value = "92";
  qualityInput.hidden = true;
  qualityRow.append(qualityInput);
  qualityRow.hidden = true;
  let formatSnapshot = null;
  const formatActions = element("div", "panel-actions");
  const formatCancel = element("button", "text", "Cancel");
  formatCancel.onclick = () => cancelPanel();
  const formatDone = element("button", "text primary", "Done");
  formatDone.onclick = () => donePanel();
  formatActions.append(formatCancel, formatDone);
  formatPop.append(formatRow, qualityRow, formatActions);
  const syncFormat = () => {
    const jpeg = formatSelect.value === "jpeg"
      || (formatSelect.value === "keep" && /\.(jpe?g|jpe|jfif|jfi|jif)$/i.test(hit.path));
    qualityRow.hidden = !jpeg;
    qualityInput.hidden = !jpeg;
    state.format = formatSelect.value;
    state.quality = Math.round(Number(qualityInput.value) || 92);
    update();
  };
  formatSelect.onchange = syncFormat;
  qualityInput.oninput = syncFormat;

  function openResize() {
    resizeSnapshot = { width: state.width, height: state.height };
    state.panel = "resize";
    sizePop.hidden = false;
    formatPop.hidden = true;
    showSize();
    widthInput.focus({ preventScroll: true });
    widthInput.select?.();
  }
  function openFormat() {
    formatSnapshot = { format: state.format, quality: state.quality };
    state.panel = "format";
    formatPop.hidden = false;
    sizePop.hidden = true;
    syncFormat();
    formatSelect.focus({ preventScroll: true });
  }
  function closePanel() {
    state.panel = null;
    // The focus must not stay in a field the panel took away: a hidden input would keep swallowing Space and Enter.
    const active = document.activeElement;
    if (active instanceof Element && (sizePop.contains(active) || formatPop.contains(active))) active.blur();
    sizePop.hidden = true;
    formatPop.hidden = true;
  }
  function cancelPanel() {
    if (state.panel === "resize" && resizeSnapshot) {
      state.width = resizeSnapshot.width;
      state.height = resizeSnapshot.height;
    } else if (state.panel === "format" && formatSnapshot) {
      state.format = formatSnapshot.format;
      state.quality = formatSnapshot.quality;
      formatSelect.value = formatSnapshot.format;
      qualityInput.value = String(formatSnapshot.quality);
      syncFormat();
    }
    closePanel();
    draw();
  }
  function donePanel() {
    closePanel();
    update();
  }

  function beginCrop() {
    if (!state.ready || state.cropping) return;
    closePanel();
    state.crop = null;
    const own = base();
    state.width = own.width;
    state.height = own.height;
    showSize();
    draw();
    state.cropping = true;
    showCropRail(true);
    update();
    closeBigCropper();
    bigCropper = new window.Cropper(canvas, {
      viewMode: 1, autoCrop: true, autoCropArea: 0.85, background: false, responsive: true,
      guides: false, toggleDragModeOnDblclick: false, checkOrientation: false,
      crop: () => {
        if (!bigCropper?.ready) return;
        const data = bigCropper.getData(true);
        if (!data.width || !data.height) return;
        const own = base();
        const factor = own.width / canvas.width;
        dims.textContent = `${own.width} × ${own.height} → `;
        dims.append(element("b", "",
          `${Math.max(1, Math.round(data.width * factor))} × ${Math.max(1, Math.round(data.height * factor))}`));
      },
    });
  }
  function applyCrop() {
    if (!bigCropper) return;
    const data = bigCropper.getData(true);
    const own = base();
    const factor = own.width / canvas.width;
    if (data.width > 2 && data.height > 2) {
      const x = Math.max(0, Math.min(own.width - 1, Math.round(data.x * factor)));
      const y = Math.max(0, Math.min(own.height - 1, Math.round(data.y * factor)));
      state.crop = {
        x, y,
        width: Math.max(1, Math.min(own.width - x, Math.round(data.width * factor))),
        height: Math.max(1, Math.min(own.height - y, Math.round(data.height * factor))),
      };
      state.width = state.crop.width;
      state.height = state.crop.height;
    }
    endCrop();
    draw();
  }
  function cancelCrop() {
    endCrop();
    draw();
  }
  function endCrop() {
    state.cropping = false;
    showCropRail(false);
    closeBigCropper();
    update();
  }

  let undoCount = 0;
  const syncUndo = () => { undoButton.disabled = !state.ready || dirty() || undoCount === 0; };
  const refreshUndo = async () => {
    try {
      const reply = await invoke("undo_state");
      undoCount = Number(reply?.count) || 0;
    } catch {
      undoCount = 0;
    }
    if (bigEditorState === state) syncUndo();
  };

  const update = () => {
    const now = target();
    save.disabled = !state.ready || !dirty();
    resetButton.disabled = !state.ready || !dirty();
    cropButton.disabled = state.cropping;
    cancel.disabled = state.cropping;
    syncUndo();
    // The head tells the whole story: what the picture is, and what Save will leave.
    const own = base();
    const changed = now.width !== own.width || now.height !== own.height;
    dims.textContent = changed ? `${own.width} × ${own.height} → ` : `${own.width} × ${own.height}`;
    if (changed) dims.append(element("b", "", `${now.width} × ${now.height}`));
  };

  async function savePicture(then = null, closeAfter = false) {
    if (!state.ready || state.cropping) return;
    const own = uncropped();
    const wanted = target();
    const resize = wanted.width === own.width && wanted.height === own.height
      ? null : { width: wanted.width, height: wanted.height };
    let angle = state.angle;
    let which = null;
    // Two flips make a half turn; the helper takes one axis at a time.
    if (state.fx && state.fy) angle = (angle + 180) % 360;
    else if (state.fx) which = "horizontal";
    else if (state.fy) which = "vertical";
    save.disabled = true;
    save.textContent = "Saving…";
    try {
      const reply = await invoke("edit_picture", {
        path: hit.path, rotate: angle, flip: which, crop: state.crop, resize,
        format: state.format === "keep" ? null : state.format,
        quality: Math.round(Number(qualityInput.value) || 92),
      });
      host.sized?.(reply.path, reply.width, reply.height);
      bigEditorState = null;                 // what is on screen is the written picture now
      if (reply?.converted) {
        host.note(`Converted to ${host.nameOf(reply.path)} (${reply.width}×${reply.height})`);
        host.afterConversion();
        if (closeAfter) { host.close(); return; }
        // The index has not seen the new name yet: the editor opens on the answer's own path.
        bigPendingTool = then;
        host.converted({ ...hit, path: reply.path, info: { ...hit.info, width: reply.width, height: reply.height } });
      } else {
        host.note(`Saved ${host.nameOf(reply.path)} (${reply.width}×${reply.height})${reply.lossless ? " (lossless)" : ""} — Ctrl+Z to undo`);
        if (closeAfter) { host.close(); return; }
        bigPendingTool = then;
        host.refresh(reply.path, reply);
      }
      refreshUndo();
    } catch (failure) {
      save.disabled = false;
      save.textContent = "Save";
      host.fail(`The picture couldn't be saved: ${failure}`);
    }
  }

  // The editor owns the keyboard: Escape climbs one level, Space leaves when there is nothing pending, Enter finishes
  // the panel or the crop, and the window's own shortcuts do not run underneath.
  state.onEscape = () => {
    if (state.confirm) return hideConfirm();
    if (state.panel) return cancelPanel();
    if (state.cropping) return cancelCrop();
    requestClose();
  };
  state.onSpace = () => {
    if (state.confirm || state.panel || state.cropping) return;
    requestClose();
  };
  state.onEnter = () => {
    if (state.confirm) {
      const action = state.confirm.onSave;
      hideConfirm();
      return action();
    }
    if (state.panel) return donePanel();
    if (state.cropping) return applyCrop();
  };

  rail.append(left, right, flipH, flipV, sizeButton, cropButton, formatButton, resetButton, undoButton);
  rail.append(cropApply, cropCancel, sizePop, formatPop);
  cropApply.hidden = true;
  cropCancel.hidden = true;
  body.append(rail, stage);

  state.image.onload = () => {
    // The index's size when the result carries it (the results window), else the source's own size from the helper's
    // render: the 1800 px preview is not the picture, and a crop in its coordinates would cut the wrong part.
    state.sourceW = state.renderW || Number(hit.info?.width) || state.image.naturalWidth;
    state.sourceH = state.renderH || Number(hit.info?.height) || state.image.naturalHeight;
    state.width = state.sourceW;
    state.height = state.sourceH;
    state.ready = true;
    showSize();
    draw();
    refreshUndo();
    if (bigPendingTool) {
      const tool = bigPendingTool;
      bigPendingTool = null;
      requestTool(tool);
    }
  };
  state.image.onerror = () => { dims.textContent = "the picture couldn't be read"; };
  // The helper's render is orientation-baked and keyed by the file's time, so the preview after a save is the picture
  // as it now is (the window's asset cache would happily show the one from before).
  ask({ op: "render", kind: "image", path: hit.path, pixels: 1800, data: true }).then((reply) => {
    if (!reply?.data) throw new Error("the helper sent no picture");
    if (reply.width > 0 && reply.height > 0) { state.renderW = reply.width; state.renderH = reply.height; }
    state.image.src = `data:image/jpeg;base64,${reply.data}`;
  }).catch((failure) => {
    dims.textContent = String(failure);
    host.fail(`The picture couldn't be shown: ${failure}`);
  });
  return { body, headActions: [cancel, save], confirm: confirmBar };
}


  /// A picture the editor can write back: the helper's writer is JPEG and PNG only, and the other formats stay a preview.
  function editablePicture(hit) {
    return (hit.kind === "image" || hit.kind === "screenshot") && /\.(jpe?g|png)$/i.test(hit.path);
  }

  /// The picture as big as the window allows, the same view the results window shows for a picture it can't edit.
  function imageView(hit, dims, host) {
    const view = element("div", "view");
    const what = host.renderOf(hit);
    if (!what) {
      const placeholder = element("div", "placeholder");
      placeholder.textContent = "No preview for this file.";
      view.append(placeholder);
      return view;
    }
    const image = element("img");
    image.alt = "";
    if (host.shownAsIs?.(hit)) {
      image.src = fileURL(hit.path);
    } else {
      const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
      host.rendered(hit.path, what[0], what[1], pixels)
        .then((file) => { image.src = fileURL(file); })
        .catch(() => {});
    }
    image.onload = () => {
      if (!dims.textContent && image.naturalWidth) dims.textContent = `${image.naturalWidth} × ${image.naturalHeight}`;
    };
    image.ondblclick = () => host.open(hit);
    view.append(image);
    // Wheel zoom around the pointer and drag pan when zoomed, as in Image Sorter; a fit-scale picture cannot move.
    let zoom = 1, panX = 0, panY = 0, panning = false, start = null;
    const applyView = () => {
      image.style.transformOrigin = "center center";
      image.style.transform = zoom === 1 && !panX && !panY ? "" : `translate(${panX}px, ${panY}px) scale(${zoom})`;
      view.style.cursor = zoom > 1 ? "grab" : "";
    };
    const clamp = () => {
      const width = image.clientWidth * zoom, height = image.clientHeight * zoom;
      const maxX = Math.max(0, (width - view.clientWidth) / 2);
      const maxY = Math.max(0, (height - view.clientHeight) / 2);
      panX = Math.max(-maxX, Math.min(maxX, panX));
      panY = Math.max(-maxY, Math.min(maxY, panY));
    };
    view.addEventListener("wheel", (event) => {
      event.preventDefault();
      const old = zoom;
      zoom = Math.max(0.1, Math.min(10, zoom + (event.deltaY < 0 ? 0.1 : -0.1)));
      if (zoom === old) return;
      const rect = view.getBoundingClientRect();
      const ox = rect.left + rect.width / 2, oy = rect.top + rect.height / 2;
      const k = zoom / old;
      panX = panX * k + (event.clientX - ox) * (1 - k);
      panY = panY * k + (event.clientY - oy) * (1 - k);
      clamp();
      applyView();
    }, { passive: false });
    view.addEventListener("pointerdown", (event) => {
      if (event.button !== 0 || zoom <= 1) return;
      event.preventDefault();
      panning = true;
      start = { x: event.clientX, y: event.clientY, panX, panY };
      view.setPointerCapture(event.pointerId);
      view.style.cursor = "grabbing";
    });
    view.addEventListener("pointermove", (event) => {
      if (!panning) return;
      panX = start.panX + (event.clientX - start.x);
      panY = start.panY + (event.clientY - start.y);
      clamp();
      applyView();
    });
    const stopPan = () => {
      if (!panning) return;
      panning = false;
      start = null;
      view.style.cursor = zoom > 1 ? "grab" : "";
    };
    view.addEventListener("pointerup", stopPan);
    view.addEventListener("pointercancel", stopPan);
    return view;
  }

  /// The results window's Space sheet for a picture: the name and size, Open, Close, and the editor for a JPEG or PNG;
  /// the same sheet in People. `editor` is null for a format the helper can't write back.
  function sheet(hit, host) {
    const box = element("div", "sheet");
    const head = element("div", "head");
    const title = element("div", "title");
    const dims = element("span", "dims");
    title.append(element("span", "name", host.nameOf(hit.path)), dims);
    const opening = element("button", "primary", "Open");
    opening.onclick = () => host.open(hit);
    const close = element("button", "close", "×");
    close.title = "Close (Space)";
    close.onclick = host.close;
    head.append(title);
    if (editablePicture(hit)) {
      // The picture's own tools, with the result on screen before it is written.
      const editor = bigEditor(hit, dims, host);
      head.append(...editor.headActions);
      head.append(opening, close);
      // A cross or a click beside the sheet asks the editor first, so closing never throws work away silently.
      close.onclick = () => editor.headActions[0].click();
      box.append(head, editor.confirm, editor.body);
      return { sheet: box, editor };
    }
    head.append(opening, close);
    box.append(head, imageView(hit, dims, host));
    return { sheet: box, editor: null };
  }

  /// The editor owns the keyboard while it is up: one Escape per level, Space leaves, Enter finishes the panel or the
  /// crop, Tab stays inside, and the window's own shortcuts do not run underneath.
  /// Whether the editor takes this key. An open question, panel, crop box, focused field or unsaved change means yes;
  /// in ordinary viewing the page keeps its arrows, Enter and Space, as it did before the editor was layered on.
  function ownsKey(event) {
    const editor = bigEditorState;
    if (!editor) return false;
    const target = event.target instanceof Element ? event.target : null;
    const field = target?.closest("input, select, textarea");
    const modifier = isMac ? event.metaKey : event.ctrlKey;
    if (event.key === "Escape" || event.key === " ") return true;
    if (modifier && !event.altKey && event.key.toLowerCase() === "w") return true;
    if (modifier && !event.altKey && event.key.toLowerCase() === "z") return !field;
    if (field) return true;
    return Boolean(editor.confirm || editor.panel || editor.cropping || editor.isDirty());
  }

  function key(event, root, host) {
    const target = event.target instanceof Element ? event.target : null;
    const field = target?.closest("input, select, textarea");
    const editor = bigEditorState;
    const modifier = isMac ? event.metaKey : event.ctrlKey;
    if (modifier && !event.altKey && event.key.toLowerCase() === "z") {
      if (field) return;   // the field's own undo
      event.preventDefault();
      host.undo();
      return;
    }
    // Closing the window with unsaved changes goes through the same question as Escape.
    if (modifier && !event.altKey && event.key.toLowerCase() === "w") {
      event.preventDefault();
      if (!editor) host.close(); else editor.onEscape();
      return;
    }
    if (event.key === "Tab") {
      const focusable = [...root.querySelectorAll("button:not([disabled]):not([hidden]), input:not([hidden]), select")]
        .filter((item) => item.offsetParent !== null);
      if (!focusable.length) return;
      event.preventDefault();
      const at = focusable.indexOf(document.activeElement);
      const next = event.shiftKey ? (at <= 0 ? focusable.length - 1 : at - 1) : (at + 1) % focusable.length;
      focusable[next].focus();
      return;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      if (!editor) return host.close();
      editor.onEscape();
      return;
    }
    if (event.key === " ") {
      // A space in a field is the field's (number fields ignore it); a question on screen takes no answer from it.
      if (field) return;
      event.preventDefault();
      if (!editor) return host.close();
      editor.onSpace();
      return;
    }
    if (event.key === "Enter") {
      if (target?.closest("button")) return;   // a focused button answers Enter itself
      if (!editor) return;
      if (editor.confirm || editor.panel || editor.cropping || field) {
        event.preventDefault();
        editor.onEnter();
      }
      return;
    }
    if (event.key.startsWith("Arrow")) {
      if (field) return;   // the field's own step; the results must not move
      event.preventDefault();
      return;
    }
    // Everything else belongs to the field, or to nothing while the editor is open.
  }

  /// Drops the editor and its listeners. `keepTool` keeps the tool a "Save and continue" asked for, so the sheet a
  /// host rebuilds after a save opens it as the results window's own refresh does.
  function reset(keepTool = false) {
    bigEditorState?.onClose?.();
    closeBigCropper();
    bigEditorState = null;
    if (!keepTool) bigPendingTool = null;
  }

  return { sheet, editor: bigEditor, key, ownsKey, state: () => bigEditorState, reset, closeCropper: closeBigCropper };
})();