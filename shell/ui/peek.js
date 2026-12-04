// The hover peek, shared by the results and People windows: 300 ms of stillness, the popup's bottom-right corner at
// the pointer, sized to the window and never past the picture's own size, with the file's line on top. A page opens the
// result in the source at screen pixels, so hovering warms what Space will show.
"use strict";

const Peek = (() => {
  const invoke = (command, args) => window.__TAURI__.core.invoke(command, args);
  const ask = (request) => invoke("ask", { request });
  const fileURL = (path) => window.__TAURI__.core.convertFileSrc(path);
  const element = (tag, className, text) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  };

  const PEEK_DELAY = 300;   // idle, not travel: the timer restarts on every move, so a sweep opens nothing
  const PEEK_GAP = 24;      // the room the picture keeps from the window's edges

  const $peek = element("div", "peek");
  $peek.hidden = true;
  const $peekPicture = element("img");
  $peekPicture.alt = "";
  // The strip along the top: the pointer rests at the picture's bottom-right corner, so the top is the one part of it the
  // pointer never covers. A document's text sits under it, so the strip is in the flow there (see .peek.text).
  const $peekCaption = element("div", "peek-caption");
  const $peekName = element("div", "peek-name");
  const $peekFacts = element("div", "peek-facts");
  const $peekPlace = element("div", "peek-place");
  $peekCaption.append($peekName, $peekFacts, $peekPlace);
  const $peekText = element("div", "peek-text");
  $peekText.hidden = true;
  $peek.append($peekCaption, $peekPicture, $peekText);
  document.body.append($peek);

  let host = null;
  let peekHit = null;                     // the result the pointer rests on
  let peekCell = null;                    // its element: the wheel belongs to the peek only while it is on this one
  let peekTimer = 0;                      // the 300 ms before its picture comes up
  let peekPoint = { x: 0, y: 0 };         // where the pointer stopped: the picture's bottom-right corner
  let peekHits = [];                      // the group's results (or just the one), in album order
  let peekIndex = 0;                      // which of them is on screen
  let peekShown = null;                   // the path asked for last, so a late answer for another is dropped
  let peekShowing = null;                 // the result on screen: the caption is its
  let peekWant = null;                    // the render asked for, for forgetting a preview the helper has since deleted
  let peekWheel = 0;                      // wheel travel kept, so a touchpad's trickle is one picture per notch
  let peekAt = 0;                         // a document's page or passage on screen
  let peekTotal = 0;                      // how many it has (0 for a picture)
  let peekTurn = 0;                       // the page or passage asked for last, so a late answer is dropped

  /// `host` is the page's knowledge: its album (or null), its renderer, the caption's words, its scroll box.
  function init(next) {
    if (host) return;
    host = next;
    if (host.scrollRoot) host.scrollRoot.addEventListener("scroll", hidePeek, { passive: true });
    document.addEventListener("pointerdown", hidePeek, true);
    document.addEventListener("keydown", hidePeek, true);
    document.addEventListener("wheel", onWheel, { passive: false, capture: true });
    document.addEventListener("contextmenu", hidePeek, true);
    window.addEventListener("blur", hidePeek);
    window.addEventListener("resize", hidePeek);
  }

  function hover(cell, hit) {
    if (hit.kind === "video") { host?.video?.(cell, hit); return; }
    if (!["image", "screenshot", "pdf", "doc"].includes(hit.kind)) return;
    cell.addEventListener("pointermove", (event) => {
      if (event.buttons) return hidePeek();               // a drag: nobody is looking at the picture
      if (peekHit === hit && !$peek.hidden) { peekCell = cell; return; }   // up already, still on this one
      if (peekHit !== hit) hidePeek();
      peekHit = hit;
      peekCell = cell;
      peekPoint = { x: event.clientX, y: event.clientY };
      clearTimeout(peekTimer);
      peekTimer = setTimeout(() => showPeek(hit), PEEK_DELAY);
    });
    // Like Imagus: the picture stays while the pointer is on the one it belongs to, and the next comes by the same rule.
    cell.addEventListener("pointerleave", () => { if (peekHit === hit) hidePeek(); });
  }

  /// Shows what the pointer rests on: a picture (and the album behind it), a PDF's page, or a book's passage. The wheel
  /// turns through the album, the PDF's pages or the book's passages, without opening anything.
  function showPeek(hit) {
    if (peekHit !== hit) return;
    peekHits = host.albumFor(hit) ?? [hit];
    if (!peekHits.length) return;
    peekIndex = Math.max(0, peekHits.findIndex((one) => one.path === hit.path));
    peekWheel = 0;
    peekTotal = host.partsOf(hit);
    peekAt = host.clampPart(host.partOf(hit), peekTotal);
    peekTurn = 0;
    renderPeek(peekHits[peekIndex]);
  }

  function renderPeek(hit) {
    if (hit.kind === "pdf") return renderPeekPage(hit);
    if (hit.kind === "doc") return renderPeekPart(hit);
    const what = host.renderOf(hit);
    if (!what) return hidePeek();
    // A document's peek hid the picture and showed its text: the picture comes back for a picture (a PDF did this for
    // itself, so an image after a book stayed blank until a PDF was looked at).
    $peekPicture.hidden = false;
    $peekText.hidden = true;
    // The size Space asks for: one render serves both, and hovering warms what Space will show.
    const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
    peekShown = hit.path;
    peekWant = { path: hit.path, kind: what[0], loc: what[1], pixels };
    host.rendered(hit.path, what[0], what[1], pixels).then((file) => {
      if (peekShown !== hit.path) return;
      peekShowing = hit;
      $peekPicture.onload = placePeek;
      $peekPicture.src = fileURL(file);
      if ($peekPicture.complete) placePeek();
    }).catch(hidePeek);
  }

  /// The page is rendered at 900 px: readable in the popup and about 90 ms of rasterizing, half the window's size. The
  /// next and previous pages are asked for while this one shows, so a wheel notch finds them made.
  function pagePixels() {
    return Math.round(900 * (window.devicePixelRatio || 1));
  }

  function renderPeekPage(hit) {
    const turn = ++peekTurn;
    peekShowing = hit;
    peekShown = hit.path;
    peekWant = { path: hit.path, kind: "pdf", loc: peekAt, pixels: pagePixels() };
    $peekText.hidden = true;
    $peekPicture.hidden = false;
    updatePeekCaption();
    host.rendered(hit.path, "pdf", peekAt, pagePixels()).then((file) => {
      if (turn !== peekTurn) return;
      $peekPicture.onload = placePeek;
      $peekPicture.src = fileURL(file);
      if ($peekPicture.complete) placePeek();
    }).catch(hidePeek);
    for (const page of [peekAt + 1, peekAt - 1]) {
      if (page >= 1 && (!peekTotal || page <= peekTotal)) host.rendered(hit.path, "pdf", page, pagePixels()).catch(() => {});
    }
  }

  function renderPeekPart(hit) {
    const turn = ++peekTurn;
    peekShowing = hit;
    peekShown = hit.path;
    peekWant = null;
    $peekPicture.hidden = true;
    $peekText.hidden = false;
    updatePeekCaption();
    ask({ op: "text", path: hit.path, loc: peekAt, code: false }).then((reply) => {
      if (turn !== peekTurn) return;
      const text = reply?.text ?? "";
      if (!text) $peekText.textContent = "No text in this part.";
      else host.fillText($peekText, hit, peekAt, text);
      placePeek();
    }).catch(hidePeek);
  }

  /// One wheel notch: the next page of a PDF or passage of a book, to the end and no further.
  function turnPeek(step) {
    if (!peekShowing || peekTotal < 2) return;
    const next = host.clampPart(peekAt + step, peekTotal);
    if (next === peekAt) return;
    peekAt = next;
    if (peekShowing.kind === "pdf") renderPeekPage(peekShowing);
    else renderPeekPart(peekShowing);
  }

  /// One wheel notch: the next picture of the group, round the end.
  function cyclePeek(step) {
    if (peekHits.length < 2) return;
    peekIndex = (peekIndex + step + peekHits.length) % peekHits.length;
    renderPeek(peekHits[peekIndex]);
  }

  /// The popup's bottom-right corner at the pointer, then inside the window; a picture is never larger than itself, and
  /// a document takes the width its text reads at.
  function placePeek() {
    if (!peekHit || !peekShowing) return hidePeek();
    const picture = peekShowing.kind !== "doc";
    if (picture) {
      const naturalWidth = $peekPicture.naturalWidth, naturalHeight = $peekPicture.naturalHeight;
      if (!naturalWidth || !naturalHeight) return hidePeek();
      const roomWidth = Math.max(320, innerWidth - PEEK_GAP * 2);
      const roomHeight = Math.max(240, innerHeight - PEEK_GAP * 2);
      const scale = Math.min(1, roomWidth / naturalWidth, roomHeight / naturalHeight);
      const width = Math.round(naturalWidth * scale), height = Math.round(naturalHeight * scale);
      $peekPicture.style.width = `${width}px`;
      $peekPicture.style.height = `${height}px`;
    }
    $peek.classList.toggle("text", !picture);
    $peek.hidden = false;
    const box = $peek.getBoundingClientRect();
    const width = Math.round(box.width) || 320, height = Math.round(box.height) || 240;
    $peek.style.left = `${Math.max(PEEK_GAP, Math.min(innerWidth - PEEK_GAP - width, peekPoint.x - width))}px`;
    $peek.style.top = `${Math.max(PEEK_GAP, Math.min(innerHeight - PEEK_GAP - height, peekPoint.y - height))}px`;
    updatePeekCaption();
    // What the file is: the side pane's line, so the two can't drift apart; a narrow picture drops the folder to keep
    // the strip from covering it.
    $peek.classList.toggle("small", width < 260);
  }

  /// The name, where the preview is (a page, a passage, a place in an album) and the file's facts.
  function updatePeekCaption() {
    if (!peekShowing) return;
    const album = peekHits.length > 1 ? `${peekIndex + 1} of ${peekHits.length}` : "";
    const place = peekTotal > 0 ? host.partLabel(peekShowing, peekAt, peekTotal) : "";
    const caption = host.caption(peekShowing, { album, place });
    $peekName.textContent = caption.name;
    $peekFacts.textContent = caption.facts;
    $peekPlace.textContent = caption.place;
  }

  function hidePeek() {
    clearTimeout(peekTimer);
    peekTimer = 0;
    peekHit = null;
    peekCell = null;
    peekHits = [];
    peekIndex = 0;
    peekShown = null;
    peekShowing = null;
    peekWant = null;
    peekWheel = 0;
    peekAt = 0;
    peekTotal = 0;
    peekTurn += 1;
    $peekText.hidden = true;
    $peekText.replaceChildren();
    $peek.classList.remove("text");
    $peek.hidden = true;
  }

  /// The wheel over the peek turns through a PDF's pages or a book's passages, or through the group like an album (and
  /// doesn't scroll the list under it); anywhere else it puts the peek away, as it always did. A mouse notch is ~100, a
  /// touchpad's trickle a few pixels at a time, so the travel is added up: one turn per notch, however it arrives.
  function onWheel(event) {
    if ($peek.hidden) return;
    const under = document.elementFromPoint(event.clientX, event.clientY);
    // The card and the list's row are both "the element the peek was opened on"; a cell of the row is inside it.
    const overIt = under instanceof Element && peekCell && peekCell.contains(under);
    if (!overIt || !event.deltaY) {
      hidePeek();
      return;
    }
    const turns = peekTotal > 1;
    if (!turns && peekHits.length < 2) {
      hidePeek();
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    if (Math.sign(peekWheel) !== Math.sign(event.deltaY)) peekWheel = 0;
    peekWheel += event.deltaY;
    if (Math.abs(peekWheel) < 60) return;
    peekWheel = 0;
    if (turns) turnPeek(event.deltaY > 0 ? 1 : -1);
    else cyclePeek(event.deltaY > 0 ? 1 : -1);
  }

  /// A preview the helper has since deleted (it clears them on every start) would sit here as a broken picture: forget
  /// the path, so the next hover asks again, and put it away.
  $peekPicture.onerror = () => {
    const want = peekWant;
    if (want) host?.forgetRender?.(want.path, want.kind, want.loc, want.pixels);
    hidePeek();
  };

  return { init, hover, hide: hidePeek };
})();

function peekOnHover(cell, hit) { Peek.hover(cell, hit); }
function hidePeek() { Peek.hide(); }
