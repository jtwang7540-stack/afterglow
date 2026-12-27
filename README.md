# Afterglow

A Chrome extension for macOS that themes your browser to match the song playing in Spotify.

- Colors taken from the album cover, with animated scenes behind every website
- A new tab page with the current song, play and skip buttons, and shortcuts
- A small music card in the corner that stays off videos
- Keeps the colors of the last song when nothing is playing
- Optional companion Chrome theme that recolors the tabs and toolbar

## Install

Needs macOS, Google Chrome, Python 3 and the Spotify app or web player.

```bash
git clone https://github.com/jtwang7540-stack/afterglow.git
bash afterglow/setup.sh
```

The script writes the extension to `~/afterglow-extension` and starts a small local helper that reads the current song from the Spotify app. The helper listens only on `127.0.0.1` and starts again when you log in.

Then open `chrome://extensions`, turn on Developer mode, click **Load unpacked** and choose `~/afterglow-extension`. To recolor tabs and the toolbar too, also load `~/afterglow-extension/frame`.

## Remove

Remove the extension in Chrome, then:

```bash
launchctl bootout "gui/$(id -u)/com.afterglow.spotify"
rm ~/Library/LaunchAgents/com.afterglow.spotify.plist
rm -rf ~/afterglow-extension
```

## Layout

- `afterglow-extension/` is the source
- `setup.sh` is a single-file installer containing that source

Afterglow is not affiliated with Spotify or Google.
