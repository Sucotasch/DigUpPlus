// The fields of a folder's rule, shared by Settings and the setup's folders page. Kinds and their OCR reading are two
// independent results, as a recording's tags and sound are: Images (the look) and OCR (the words) for pictures;
// Documents (the document) and OCR Documents (scanned PDF pages) for documents; Faces (the People scan) is a third
// picture bit, on unless the folder says no. Either picture bit keeps the kind in the rule; neither leaves it out. Both
// pages build these here, so they can't drift.
"use strict";

/// A rule's picture bits. A rule saved before them looked at the pictures its kinds included; OCR was off before it
/// existed (the screenshots-only value of the 0.1.16 betas means OCR on, now for every picture).
function pictureBits(rule) {
  const kinds = rule.kinds || [];
  const included = kinds.length === 0 || kinds.includes("image") || kinds.includes("screenshot");
  return {
    images: rule.looksPictures ?? included,
    ocr: rule.ocrPictures != null && rule.ocrPictures !== "off",
  };
}

/// A rule's document bits. A rule saved before them had documents exactly when its kinds included pdf/doc.
function documentBits(rule) {
  const kinds = rule.kinds || [];
  const included = kinds.length === 0 || kinds.includes("pdf") || kinds.includes("doc");
  return {
    documents: rule.looksDocuments ?? included,
    ocrDocuments: rule.ocrScans === true,
  };
}

/// Appends a rule's fields to `box` and returns what the page needs to save or react to them. The caller keeps the
/// hint's text (it knows which audio types are missing); `values()` is exactly what both UIs save.
function ruleControls(rule, box, allowFastStart = true) {
  const make = (tag, className, text) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  };
  const choice = (label, checked, kind) => {
    const labelNode = make("label", "choice");
    const input = document.createElement("input");
    input.type = "checkbox";
    input.checked = checked;
    if (kind) input.dataset.kind = kind;
    labelNode.append(input, label);
    box.append(labelNode);
    return input;
  };
  // Subfolders first: the folder's own depth default and the explicit choices/rules below it.
  const section = make("div", "rule-subfolders");
  section.append(make("div", "rule-title", "Subfolders"));
  const shallow = make("label", "choice rule-depth");
  const depth = document.createElement("input");
  depth.type = "checkbox";
  depth.checked = !rule.shallow;
  shallow.append(depth, "Read subfolders by default");
  shallow.title = "Off: only this folder's own files are read by default. A subfolder checked here or given its own rule is still read.";
  const listSlot = make("div", "subfolders");
  section.append(shallow, make("p", "note tree-hint", "A checkmark or rule on a folder overrides the choices above it; folders without one inherit."), listSlot);
  box.append(section);
  box.append(make("div", "rule-content-title", "What to read"));

  const bits = pictureBits(rule);
  const images = choice("Images", bits.images);
  // Faces are their own bit, on unless the folder says no: a folder can stay searchable and keep its people out.
  const faces = choice("Faces", rule.facesPictures ?? bits.images);
  const ocr = choice("OCR", bits.ocr);
  const wordsOnly = make("p", "note", "Pictures are kept as OCR results only: not shown in Images.");
  const refreshNote = () => { wordsOnly.hidden = images.checked || !ocr.checked; };
  refreshNote();
  box.append(wordsOnly);
  images.addEventListener("change", refreshNote);
  ocr.addEventListener("change", refreshNote);
  const docs = documentBits(rule);
  const documents = choice("Documents", docs.documents);
  const ocrDocuments = choice("OCR Documents", docs.ocrDocuments);
  const scansOnly = make("p", "note",
    "Only the text on scanned PDF pages is kept: no document results (text documents are not read).");
  const refreshScans = () => { scansOnly.hidden = documents.checked || !ocrDocuments.checked; };
  refreshScans();
  box.append(scansOnly);
  documents.addEventListener("change", refreshScans);
  ocrDocuments.addEventListener("change", refreshScans);
  // A rule from the Images/OCR split stores kinds for what no bit owns (video) alone; an older rule's empty list meant
  // every kind, and its bits are absent.
  const oldRule = rule.looksPictures == null && rule.ocrPictures == null;
  const videosOn = oldRule ? (rule.kinds || []).length === 0 || rule.kinds.includes("video")
                           : rule.kinds.includes("video");
  const videos = choice("Videos", videosOn, "video");
  // How videos are sampled: full decode (accurate) or only container keyframes (fast); frame cap; soundtrack.
  const scanLabel = make("label", "option");
  scanLabel.append(make("span", "text", "Video scan"));
  const videoScan = make("select", "field");
  for (const [value, label] of [["full", "Full decode (accurate)"], ["keyframes", "Keyframes only (fast)"]]) {
    const option = make("option", "", label);
    option.value = value;
    videoScan.append(option);
  }
  videoScan.value = rule.videoScan === "keyframes" ? "keyframes" : "full";
  scanLabel.append(videoScan);
  box.append(scanLabel);
  const framesLabel = make("label", "option");
  framesLabel.append(make("span", "text", "Max frames per video"));
  const videoMaxFrames = make("select", "field");
  const frameChoices = [300, 600, 1200];
  const currentFrames = Number(rule.videoMaxFrames);
  if (Number.isInteger(currentFrames) && currentFrames >= 1 && !frameChoices.includes(currentFrames)) {
    frameChoices.push(currentFrames);
    frameChoices.sort((a, b) => a - b);
  }
  for (const frames of frameChoices) {
    const option = make("option", "", String(frames));
    option.value = String(frames);
    videoMaxFrames.append(option);
  }
  videoMaxFrames.value = String(frameChoices.includes(currentFrames) ? currentFrames : 1200);
  framesLabel.append(videoMaxFrames);
  box.append(framesLabel);
  const videoSound = choice("Read the video's soundtrack", rule.videoSound ?? true);
  const audioChoice = (label, checked) => choice(label, checked);
  const inKinds = (rule.kinds || []).length === 0 || (rule.kinds || []).includes("audio");
  // A rule saved before the bits existed read recordings exactly when its kinds included them.
  const tags = audioChoice("Recordings by their tags", rule.audioTags ?? inKinds);
  const content = audioChoice("Recordings by their sound", rule.audioContent ?? inKinds);
  const hint = make("p", "note");
  hint.hidden = true;
  box.append(hint);
  // Types this folder leaves out on top of the ones skipped everywhere: "html, log".
  const skipLabel = make("label", "option");
  skipLabel.append(make("span", "text", "Skip types"));
  const skip = document.createElement("input");
  skip.type = "text";
  skip.className = "field";
  skip.placeholder = "html, log";
  skip.value = (rule.skipTypes || []).join(", ");
  skipLabel.append(skip);
  box.append(skipLabel);
  // A read-only collection (reference books, videos, an external archive): the startup sync leaves it alone. Its
  // changes while the app runs are still watched, and Index Now checks it.
  let fastStart = null;
  if (allowFastStart) {
    const label = make("label", "choice");
    fastStart = document.createElement("input");
    fastStart.type = "checkbox";
    fastStart.checked = rule.fastStart === true;
    fastStart.title = "Compares folder dates, so only folders that changed are read. A file edited in place without "
      + "changing its folder's date waits for Index Now.";
    label.append(fastStart, "Fast start: check only folders that changed");
    box.append(label);
  }

  const values = () => {
    // The bits decide image/screenshot/pdf/doc/audio; the kind list carries only what no bit owns (video). The shell
    // derives the rest from the bits in one place (clean_rule), so the two can't disagree — the reason three copies of
    // this mapping drifted before. An empty list is "every kind", which is how the shell reads it too.
    const any = images.checked || ocr.checked || documents.checked || ocrDocuments.checked || videos.checked
      || tags.checked || content.checked;
    return { kinds: videos.checked ? ["video"] : [], empty: !any,
             audioTags: tags.checked, audioContent: content.checked, shallow: !depth.checked,
             skipTypes: skip.value.split(",").map((type) => type.trim()).filter(Boolean),
             looksPictures: images.checked, facesPictures: faces.checked, ocrPictures: ocr.checked ? "all" : "off",
             looksDocuments: documents.checked, ocrScans: ocrDocuments.checked,
             videoScan: videoScan.value === "keyframes" ? "keyframes" : "full",
             videoMaxFrames: Number(videoMaxFrames.value) || 1200,
             videoSound: videoSound.checked,
             fastStart: fastStart ? fastStart.checked : false };
  };
  return { values, hint, listSlot, images, faces, ocr, documents, ocrDocuments, videos, tags, content, skip, depth,
           videoScan, videoMaxFrames, videoSound, fastStart };
}

// MARK: Subfolder tree
// One lazy tree for a folder's subfolders, shared by Settings and Setup. Each row shows the folder's effective state:
// an explicit checkbox or own rule on a folder beats every choice and rule above it; anything else inherits from the
// folder it sits in. Children load only when their folder is opened, and rows are drawn a page at a time.

/// Builds the tree under `rootFolder`. `options`: key/same/inside/nameOf, describe(folder), setRead(folder, read),
/// resetRead(folder), openRule(folder), loadFolder(folder), fail(error), ruleText(rule), and `ui` (persistent state:
/// expanded Set, children Map key→{status, paths, error}, shown Map key→number, filters Map key→string).
function subfolderTree(rootFolder, options) {
  const { ui, key, nameOf } = options;
  const PAGE = 25;
  const rootKey = key(rootFolder);
  const wrap = document.createElement("div");
  wrap.className = "folder-tree";
  const filterRow = document.createElement("div");
  filterRow.className = "tree-filter";
  const filterInput = document.createElement("input");
  filterInput.type = "search";
  filterInput.placeholder = "Filter subfolders by name";
  filterInput.setAttribute("aria-label", "Filter subfolders by name");
  filterInput.value = ui.filters.get(rootKey) || "";
  filterInput.oninput = () => {
    ui.filters.set(rootKey, filterInput.value);
    renderBody();
  };
  filterRow.append(filterInput);
  const body = document.createElement("div");
  body.className = "tree-body";
  wrap.append(filterRow, body);

  function filterTerm() { return (ui.filters.get(rootKey) || "").trim().toLowerCase(); }
  function startLoad(folder) {
    const k = key(folder);
    const at = ui.children.get(k);
    if (at && (at.status === "loading" || at.status === "ready")) return;
    const entry = { status: "loading", paths: [], error: "" };
    ui.children.set(k, entry);
    Promise.resolve().then(() => options.loadFolder(folder)).then((paths) => {
      entry.status = "ready";
      entry.paths = paths || [];
    }).catch((error) => {
      entry.status = "error";
      entry.error = String(error?.message || error);
    }).finally(() => {
      if (wrap.isConnected) renderBody();
    });
  }

  function allReadyCount() {
    let big = false;
    for (const entry of ui.children.values()) if (entry.status === "ready" && entry.paths.length > 8) big = true;
    return big || !!filterTerm();
  }

  function renderBody() {
    const scroll = body.scrollTop;
    const active = document.activeElement instanceof HTMLElement
      ? (document.activeElement.dataset.treeFocus || "") : "";
    const nodes = [];
    drawChildren(rootFolder, nodes, 0, "");
    body.replaceChildren(...nodes);
    body.scrollTop = scroll;
    filterRow.hidden = !allReadyCount();
    if (active && body.isConnected) {
      body.querySelector(`[data-tree-focus="${CSS.escape(active)}"]`)?.focus({ preventScroll: true });
    }
  }

  function drawChildren(folder, out, depth, trail) {
    const entry = ui.children.get(key(folder));
    if (!entry) {
      startLoad(folder);
      out.push(note("Looking inside it…", depth));
      return;
    }
    if (entry.status === "loading") {
      out.push(note("Looking inside it…", depth));
      return;
    }
    if (entry.status === "error") {
      const box = document.createElement("div");
      box.className = "tree-note tree-error";
      box.style.setProperty("--depth", String(depth));
      box.append(document.createTextNode(`Can't look inside: ${entry.error} `));
      const retry = document.createElement("button");
      retry.type = "button";
      retry.className = "link";
      retry.textContent = "Try again";
      retry.dataset.treeFocus = `retry:${key(folder)}`;
      retry.onclick = () => {
        ui.children.delete(key(folder));
        startLoad(folder);
        renderBody();
      };
      box.append(retry);
      out.push(box);
      return;
    }
    const term = filterTerm();
    const paths = entry.paths.filter((path) => !term || nameOf(path).toLowerCase().includes(term));
    if (!paths.length) {
      if (term) return;
      out.push(note(depth === 0 ? "No subfolders." : "No subfolders here.", depth));
      return;
    }
    const k = key(folder);
    const shown = ui.shown.get(k) || PAGE;
    const visible = paths.slice(0, shown);
    for (const path of visible) drawNode(path, out, depth, trail);
    if (paths.length > visible.length) {
      const more = document.createElement("button");
      more.type = "button";
      more.className = "more tree-more";
      more.style.setProperty("--depth", String(depth));
      const left = paths.length - visible.length;
      more.textContent = `Show ${Math.min(PAGE, left)} more (${left} left)`;
      more.dataset.treeFocus = `more:${k}`;
      more.onclick = () => {
        ui.shown.set(k, visible.length + PAGE);
        renderBody();
      };
      out.push(more);
    }
  }

  function note(text, depth) {
    const node = document.createElement("div");
    node.className = "tree-note";
    node.style.setProperty("--depth", String(depth));
    node.textContent = text;
    return node;
  }

  function drawNode(folder, out, depth, trail) {
    const k = key(folder);
    const desc = options.describe(folder);
    const item = document.createElement("div");
    item.className = "tree-item" + (desc.included ? "" : " off");
    const row = document.createElement("div");
    row.className = "tree-row" + (desc.included ? "" : " off") + (desc.inherited ? " inherited" : "");
    row.style.setProperty("--depth", String(depth));
    row.dataset.path = folder;

    const expanded = ui.expanded.has(k);
    const childEntry = ui.children.get(k);
    const toggle = document.createElement("button");
    toggle.type = "button";
    toggle.className = "tree-toggle";
    toggle.dataset.treeFocus = `toggle:${k}`;
    const knownEmpty = childEntry?.status === "ready" && childEntry.paths.length === 0;
    toggle.disabled = knownEmpty;
    toggle.textContent = knownEmpty ? "" : expanded ? "▾" : "▸";
    toggle.setAttribute("aria-expanded", String(expanded && !knownEmpty));
    toggle.setAttribute("aria-label", `${expanded ? "Collapse" : "Expand"} ${nameOf(folder)}`);
    toggle.title = `${desc.included ? "Read" : "Not read"} · ${desc.sourceText}`;
    toggle.onclick = () => {
      if (ui.expanded.has(k)) ui.expanded.delete(k);
      else {
        ui.expanded.add(k);
        startLoad(folder);
      }
      renderBody();
    };
    row.append(toggle);

    const check = document.createElement("input");
    check.type = "checkbox";
    check.className = "tree-check" + (desc.inherited ? " inherited" : "");
    check.checked = desc.included;
    check.dataset.treeFocus = `check:${k}`;
    check.title = desc.included
      ? `Read · ${desc.sourceText}`
      : `Not read · ${desc.sourceText}`;
    check.setAttribute("aria-label", `Read ${nameOf(folder)}`);
    check.onchange = async () => {
      check.disabled = true;
      try {
        await options.setRead(folder, check.checked);
      } catch (error) {
        check.checked = !check.checked;
        options.fail(error);
      }
      if (wrap.isConnected) renderBody();
    };
    row.append(check);

    const name = document.createElement("span");
    name.className = "tree-name";
    name.textContent = nameOf(folder);
    name.title = `${folder}\n${desc.included ? "Read" : "Not read"} · ${desc.sourceText}`;
    name.onclick = () => toggle.click();
    row.append(name);

    if (desc.ownRule) {
      const rule = document.createElement("span");
      rule.className = "tree-badge own";
      const summary = options.ruleText(desc.ownRule);
      rule.textContent = summary ? `own rule: ${summary}` : "own rule";
      rule.title = summary || "Own rule";
      row.append(rule);
    }
    if (desc.explicitSkipped) {
      const badge = document.createElement("span");
      badge.className = "tree-badge off";
      badge.textContent = "excluded here";
      row.append(badge);
    } else if (desc.explicitIncluded) {
      const badge = document.createElement("span");
      badge.className = "tree-badge on";
      badge.textContent = "chosen here";
      row.append(badge);
    }
    if (desc.canResetChoice) {
      const reset = document.createElement("button");
      reset.type = "button";
      reset.className = "link tree-reset";
      reset.textContent = "use parent";
      reset.title = "Drop this folder's own checkmark and inherit the choice above";
      reset.dataset.treeFocus = `reset:${k}`;
      reset.onclick = async () => {
        reset.disabled = true;
        try {
          await options.resetRead(folder);
        } catch (error) {
          reset.disabled = false;
          options.fail(error);
        }
        if (wrap.isConnected) renderBody();
      };
      row.append(reset);
    }
    const rules = document.createElement("button");
    rules.type = "button";
    rules.className = "link tree-rules";
    rules.textContent = desc.ownRule ? "Rules ✓" : "Rules…";
    rules.title = desc.ownRule ? "Edit this folder's own rule" : "Give this folder its own rule";
    rules.dataset.treeFocus = `rules:${k}`;
    rules.onclick = () => options.openRule(folder);
    row.append(rules);
    item.append(row);
    out.push(...placeNode(item, folder, expanded, depth, row));
  }

  // Append the row and, when open, its child list (which may be loading or a retry note).
  function placeNode(item, folder, expanded, depth, row) {
    item.replaceChildren(row);
    const out = [item];
    if (expanded) {
      const children = [];
      drawChildren(folder, children, depth + 1, "");
      if (children.length) {
        const box = document.createElement("div");
        box.className = "tree-children";
        box.append(...children);
        item.append(box);
      }
    }
    return out;
  }

  renderBody();
  wrap.refreshTree = renderBody;
  return wrap;
}
