// The Antumbra test bench's page: noVNC's core (from Ubuntu's novnc package)
// shows the virtual phone's screen. The WebSocket goes to this same address
// (/websockify), behind the same password as the page.
import RFB from "./core/rfb.js";

const $ = (id) => document.getElementById(id);
let rfb = null;

function connect() {
  const scheme = location.protocol === "https:" ? "wss://" : "ws://";
  $("status").textContent = "Connecting";
  rfb = new RFB($("screen"), scheme + location.host + "/websockify", { shared: true });
  rfb.scaleViewport = true;
  rfb.resizeSession = false;
  rfb.focusOnClick = true;
  rfb.addEventListener("connect", () => {
    $("status").textContent = "Connected";
    rfb.focus();
  });
  rfb.addEventListener("disconnect", (ev) => {
    $("status").textContent = ev.detail.clean ? "Disconnected" : "Connection lost: press Reconnect";
    rfb = null;
  });
}

// keysym for one character: Latin-1 as it is, anything else as Unicode
// (0x01000000 + code point), as X11 defines them.
function keysym(ch) {
  const cp = ch.codePointAt(0);
  if ((cp >= 0x20 && cp <= 0x7e) || (cp >= 0xa0 && cp <= 0xff)) return cp;
  return 0x01000000 + cp;
}

function press(sym, code) {
  if (!rfb) return;
  rfb.sendKey(sym, code, true);
  rfb.sendKey(sym, code, false);
}

// Text typed in the box goes to the phone key by key (a phone's own
// keyboard cannot type into the screen's canvas).
$("type").addEventListener("submit", (ev) => {
  ev.preventDefault();
  for (const ch of $("text").value) press(keysym(ch), null);
  $("text").value = "";
});
$("enter").addEventListener("click", () => press(0xff0d, "Enter"));
$("backspace").addEventListener("click", () => press(0xff08, "Backspace"));
$("reconnect").addEventListener("click", () => {
  if (rfb) rfb.disconnect();
  connect();
});

connect();
