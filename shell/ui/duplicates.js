// Duplicate videos window: asks the search helper for grouped video fingerprints; missing fingerprints are computed
// in the background on request. No files are changed here — only Open and Show in folder.
"use strict";

const tauri = window.__TAURI__;
const ask = (request) => tauri.core.invoke("ask", { request });
const invoke = (command, args) => tauri.core.invoke(command, args);
const $ = (id) => document.getElementById(id);

let data = { groups: [], total: 0, fingerprinted: 0, failed: 0, remaining: 0, working: false };
let timer = null;
let loading = false;

const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

function clock(seconds) {
  const total = Math.round(Number(seconds) || 0);
  if (total >= 3600) {
    const h = Math.floor(total / 3600), m = Math.floor(total % 3600 / 60), s = total % 60;
    return `${h}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
  }
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
}

function bytes(size) {
  const n = Number(size) || 0;
  if (n >= 1024 ** 3) return `${(n / 1024 ** 3).toFixed(2)} GB`;
  if (n >= 1024 ** 2) return `${(n / 1024 ** 2).toFixed(0)} MB`;
  if (n >= 1024) return `${Math.round(n / 1024)} KB`;
  return `${n} B`;
}

function splitPath(path) {
  const native = String(path || "").replace(/\\/g, "/");
  const cut = native.lastIndexOf("/");
  return cut < 0 ? { name: native, dir: "" } : { name: native.slice(cut + 1), dir: native.slice(0, cut) };
}

function actionButton(label, title, handler) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = label;
  if (title) button.title = title;
  button.onclick = (event) => { event.stopPropagation(); handler(); };
  return button;
}

function fileRow(item) {
  const { name, dir } = splitPath(item.path);
  const row = document.createElement("div");
  row.className = "file-row";
  row.title = item.path;
  row.ondblclick = () => openFile(item.path);

  const text = document.createElement("div");
  text.className = "file-text";
  const nameNode = document.createElement("div");
  nameNode.className = "file-name";
  nameNode.textContent = name;
  const dirNode = document.createElement("div");
  dirNode.className = "file-dir";
  dirNode.textContent = dir;
  text.append(nameNode, dirNode);

  const meta = document.createElement("div");
  meta.className = "file-meta";
  const duration = document.createElement("b");
  duration.textContent = clock(item.duration);
  meta.append(duration, document.createElement("br"), document.createTextNode(bytes(item.size)));

  const actions = document.createElement("div");
  actions.className = "file-actions";
  actions.append(actionButton("Open", "", () => openFile(item.path)),
                 actionButton("Show in folder", "", () => revealFile(item.path)));
  row.append(text, meta, actions);
  return row;
}

async function openFile(path) {
  try {
    await invoke("open_path", { path });
  } catch (error) {
    $("status").textContent = String(error);
  }
}

async function revealFile(path) {
  try {
    await invoke("reveal", { path });
  } catch (error) {
    $("status").textContent = String(error);
  }
}

function emptyState(icon, title, text, buttonLabel, buttonAction) {
  const wrap = document.createElement("div");
  wrap.className = "empty";
  const mark = document.createElement("div");
  mark.className = "mark";
  mark.innerHTML = icon;
  const heading = document.createElement("h2");
  heading.textContent = title;
  wrap.append(mark, heading);
  if (text) {
    const p = document.createElement("p");
    p.textContent = text;
    wrap.append(p);
  }
  if (buttonLabel && buttonAction) {
    const button = document.createElement("button");
    button.className = "primary big";
    button.type = "button";
    button.textContent = buttonLabel;
    button.onclick = buttonAction;
    wrap.append(button);
  }
  return wrap;
}

const FILM_ICON = `<svg viewBox="0 0 24 24"><rect x="3.5" y="5" width="17" height="14" rx="2.5"/><path d="M8 5 V19 M16 5 V19 M3.5 9.5 H8 M16 9.5 H20.5 M3.5 14.5 H8 M16 14.5 H20.5"/></svg>`;
const COPY_ICON = `<svg viewBox="0 0 24 24"><rect x="7.5" y="7.5" width="12" height="12" rx="2"/><path d="M5 15.5 V6.5 A2 2 0 0 1 7 4.5 H16"/></svg>`;

function scanCount() {
  return Math.max(0, Number(data.total || 0) - Number(data.fingerprinted || 0) - Number(data.failed || 0));
}

function render() {
  const working = Boolean(data.working);
  const remaining = scanCount();
  const scanned = Number(data.fingerprinted || 0);
  const total = Number(data.total || 0);
  const failed = Number(data.failed || 0);
  const groups = Array.isArray(data.groups) ? data.groups : [];
  const comparable = Math.max(1, total - failed);

  const headerScan = $("scan");
  if (!groups.length && (remaining > 0 || working)) headerScan.hidden = true;
  else if (remaining > 0 || working) {
    headerScan.hidden = false;
    headerScan.disabled = working;
    headerScan.textContent = working ? "Scanning…" : `Scan ${plural(remaining, "video", "videos")}`;
    headerScan.onclick = startScan;
  } else headerScan.hidden = true;

  $("progress").hidden = !working;
  if (working) $("progress-fill").style.width = `${Math.min(100, 100 * scanned / comparable)}%`;

  if (working) $("status").textContent = `Scanning ${scanned} of ${comparable} videos…`;
  else if (groups.length) $("status").textContent = `${plural(groups.length, "group", "groups")} · ${scanned} of ${total} videos compared`;
  else if (failed > 0 && remaining === 0) $("status").textContent = `${plural(failed, "video", "videos")} couldn't be read`;
  else $("status").textContent = "";

  const main = $("main");
  main.replaceChildren();
  const wrap = document.createElement("div");
  wrap.className = "wrap";
  if (!groups.length) {
    if (!total) {
      wrap.append(emptyState(FILM_ICON, "No indexed videos yet", "Videos appear here once they are in the index."));
    } else if (working) {
      wrap.append(emptyState(FILM_ICON, "Scanning videos…", `${scanned} of ${comparable} checked.`));
    } else if (remaining > 0) {
      wrap.append(emptyState(COPY_ICON, "Find duplicate videos",
        "Compares sampled frames and duration; trailer and short clips stay out of full-film groups.",
        `Scan ${plural(remaining, "video", "videos")}`, startScan));
    } else {
      wrap.append(emptyState(FILM_ICON, "No similar videos found", ""));
    }
  } else {
    for (const group of groups) {
      const card = document.createElement("section");
      card.className = "group";
      const head = document.createElement("div");
      head.className = "group-head";
      const title = document.createElement("span");
      title.className = "group-title";
      title.textContent = plural(group.paths.length, "copy", "copies");
      const sub = document.createElement("span");
      sub.className = "group-sub";
      const diff = Number(group.difference || 0);
      const spread = Number(group.durationSpread || 0) * 100;
      sub.textContent = `frames differ by up to ${diff.toFixed(1)}% · duration within ${spread.toFixed(1)}%`;
      head.append(title, sub);
      card.append(head);
      for (const item of group.paths) card.append(fileRow(item));
      wrap.append(card);
    }
  }
  main.append(wrap);
}

async function query(scan) {
  return ask({ op: "video_duplicates", scan: Boolean(scan),
               difference: 22, duration_tolerance: 0.05 });
}

async function refresh(scan = false) {
  if (loading) return;
  loading = true;
  try {
    data = await query(scan);
    $("status").style.color = "";
    render();
    schedulePoll();
  } catch (error) {
    $("status").style.color = "#c4441c";
    $("status").textContent = String(error);
  } finally {
    loading = false;
  }
}

function schedulePoll() {
  clearTimeout(timer);
  if (data.working) timer = setTimeout(() => refresh(false), 700);
}

function startScan() {
  clearTimeout(timer);
  refresh(true).then(() => {
    // If the background pass finished between starting and answering, one more request stores its results.
    if (!timer && !data.working && scanCount() > 0) timer = setTimeout(() => refresh(false), 300);
  });
}

refresh(false);
