#!/usr/bin/env python3
"""Afterglow bridge: tells the extension what the Spotify desktop app is playing.

Serves http://127.0.0.1:47823/now to this Mac only. A request waits until the
song changes (up to 20 seconds), so changes arrive without constant polling.
Spotify is only read while the extension is asking, and is never launched.

POST /control plays, pauses or skips in the Spotify app.
POST /frame repaints the three images of the companion Chrome theme.
"""
import base64
import json
import re
import struct
import subprocess
import sys
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

PORT = 47823
WAIT_SECONDS = 20
IDLE_SECONDS = 60
FRAME_DIR = Path(__file__).resolve().parent / "frame"
DEFAULT_FRAME = {
    "frame": ["#4a3392", "#8a2f62", "#25508f"],
    "toolbar": ["#5b43a8"],
    "tab": ["#2f2060"],
}

# One long-lived osascript process checks Spotify every second and prints a
# line of JSON whenever something changes.
WATCHER = r"""
ObjC.import('Foundation');
ObjC.import('unistd');
const out = $.NSFileHandle.fileHandleWithStandardOutput;
let last = '';
let lastSpot = null;
let misses = 0;
let spot = null;
function read() {
  spot = null;
  try {
    const app = Application('com.spotify.client');
    if (!app.running()) return { status: 'closed' };
    const player = app.playerState();
    if (player === 'stopped') return { status: 'closed' };
    const track = app.currentTrack;
    const found = {
      status: 'ok', playing: player === 'playing',
      title: track.name() || '', artist: track.artist() || '', art: track.artworkUrl() || '',
      duration: track.duration() / 1000
    };
    spot = { position: app.playerPosition(), at: Date.now() };
    misses = 0;
    return found;
  } catch (error) {
    if (error.errorNumber === -1743) return { status: 'denied' };
    return ++misses < 3 ? null : { status: 'closed' };
  }
}
// True when the song was seeked, rather than just playing on.
function jumped(playing) {
  if (!spot || !lastSpot) return spot !== lastSpot;
  const expected = lastSpot.position + (playing ? (spot.at - lastSpot.at) / 1000 : 0);
  return Math.abs(spot.position - expected) > 2;
}
while ($.getppid() !== 1) {
  const found = read();
  const line = JSON.stringify(found);
  if (found && (line !== last || jumped(found.playing))) {
    last = line;
    lastSpot = spot;
    const message = JSON.stringify(Object.assign({}, found, spot));
    out.writeData($(message + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
  }
  delay(found && found.status === 'denied' ? 5 : 1);
}
"""

changed = threading.Condition()
state = {"status": "waiting", "version": int(time.time() * 1000)}
last_request = 0.0
watcher = None


def publish(update):
    global state
    with changed:
        state = {**update, "version": state["version"] + 1}
        changed.notify_all()


def is_idle():
    return time.monotonic() - last_request > IDLE_SECONDS


def watch_spotify():
    global watcher
    while True:
        with changed:
            changed.wait_for(lambda: last_request and not is_idle())
        watcher = subprocess.Popen(
            ["/usr/bin/osascript", "-l", "JavaScript", "-e", WATCHER],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        for line in watcher.stdout:
            publish(json.loads(line))
        watcher.wait()
        publish({"status": "waiting"})
        time.sleep(1)


def stop_when_idle():
    while True:
        time.sleep(5)
        if watcher and watcher.poll() is None and is_idle():
            watcher.terminate()


def gradient_png(colors, width=2400, height=160):
    """Returns a PNG that fades from left to right through the hex colors."""
    stops = [bytes.fromhex(color[1:]) for color in colors]
    if len(stops) == 1:
        stops, width = stops * 2, 64
    row = bytearray([0])
    for x in range(width):
        place = x / (width - 1) * (len(stops) - 1)
        i = min(int(place), len(stops) - 2)
        row += bytes(
            round(a + (b - a) * (place - i)) for a, b in zip(stops[i], stops[i + 1])
        )

    def chunk(kind, data):
        checksum = zlib.crc32(kind + data)
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", checksum)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    pixels = zlib.compress(bytes(row) * height)
    return (
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
        + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")
    )


def paint_frame(paint):
    """Saves the three theme images, sent as colors or as base64 PNG files."""
    images = {}
    for name in DEFAULT_FRAME:
        value = paint[name]
        if isinstance(value, str):
            image = base64.b64decode(value, validate=True)
            if not image.startswith(b"\x89PNG\r\n\x1a\n"):
                raise ValueError("Not a PNG image")
        else:
            if not 1 <= len(value) <= 4 or not all(
                re.fullmatch(r"#[0-9a-f]{6}", color) for color in value
            ):
                raise ValueError("Colors must look like #1a2b3c")
            image = gradient_png(value)
        images[name] = image
    for name, image in images.items():
        (FRAME_DIR / f"{name}.png").write_bytes(image)


# The only things the bridge will ever ask Spotify to do.
CONTROLS = {"playpause": "playpause", "next": "next track", "previous": "previous track"}


def press(command):
    subprocess.run(
        ["/usr/bin/osascript", "-e",
         f'if application id "com.spotify.client" is running then tell application id "com.spotify.client" to {command}'],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
    )


class Handler(BaseHTTPRequestHandler):
    def is_allowed(self, path):
        # Turn away websites. The Host check also stops DNS rebinding.
        origin = self.headers.get("Origin", "")
        return (
            self.headers.get("Host") == f"127.0.0.1:{PORT}"
            and (not origin or origin.startswith("chrome-extension://"))
            and urlparse(self.path).path == path
        )

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        path = urlparse(self.path).path
        if (path not in ("/frame", "/control") or not self.is_allowed(path)
                or not self.headers.get("Origin") or not 0 < size <= 3_000_000):
            self.send_error(403)
            return
        try:
            body = json.loads(self.rfile.read(size))
            if path == "/control":
                press(CONTROLS[body["action"]])
            else:
                paint_frame(body)
        except (AttributeError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired):
            self.send_error(400)
            return
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        global last_request
        if not self.is_allowed("/now"):
            self.send_error(403)
            return
        since = parse_qs(urlparse(self.path).query).get("since", [""])[0]
        with changed:
            last_request = time.monotonic()
            changed.notify_all()
            changed.wait_for(lambda: str(state["version"]) != since, WAIT_SECONDS)
            last_request = time.monotonic()
            body = json.dumps(state).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # Chrome closed while the request was waiting.

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    if "--paint" in sys.argv:  # setup.sh uses this to create the first images.
        paint_frame(DEFAULT_FRAME)
        sys.exit()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=watch_spotify, daemon=True).start()
    threading.Thread(target=stop_when_idle, daemon=True).start()
    server.serve_forever()
