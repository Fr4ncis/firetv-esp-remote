<p align="center"><img src="mac/icon.png" width="160" alt=""></p>
<h1 align="center">Fire TV ESP Remote</h1>
<p align="center">Control a Fire TV from your Mac's screen and keyboard, through an ESP32-S3 that acts as its Bluetooth remote.</p>
<p align="center"><img src="docs/app.png" width="494" alt="The app: an on-screen remote beside the list of paired Fire TVs"></p>

The Mac app sends each key over USB to the ESP32-S3, which passes it to the Fire TV over Bluetooth.
Nothing is installed on the Fire TV. It works with both Fire OS and Vega OS devices.

- Every button of the remote, plus typing straight into the Fire TV's text fields
- Up to 20 paired Fire TVs, switched with a click
- Installs the ESP32's firmware itself, and keeps itself up to date

## Getting started

You need a Mac with Apple silicon (macOS 13 or later) and an ESP32-S3 board with at least 4 MB of
flash, connected through its native USB port.

1. [Download the app](https://github.com/Fr4ncis/firetv-esp-remote/releases/latest/download/FireTVRemote-macos-arm64.zip),
   unzip it and move it to Applications. It is not notarised, so macOS may block the first launch:
   allow it in System Settings → Privacy & Security.
2. Plug in the ESP32-S3 and click the download arrow at the top right to install the firmware. If
   that fails, unplug the board, hold BOOT while plugging it back in, and try again.
3. Click **Pair a new Fire TV**. Within 60 seconds, on the Fire TV, open Settings → Controllers &
   Bluetooth Devices → Amazon Fire TV Remotes → Add New Remote.

## Keyboard

| Key | Action |
|---|---|
| Arrows, Return, Esc | Move, select, back |
| Letters, digits, symbols, Backspace | Type into the Fire TV (plain ASCII only) |
| ⌃H, ⌃M, ⌃P | Home, menu, play/pause |
| ⌃[, ⌃] | Rewind, fast-forward |
| ⌃-, ⌃=, ⌃0 | Volume down, volume up, mute |

## From the command line

`tools/send.py` sends the same commands without the app. Quit the app first, as they share the port.

```sh
tools/send.py HOME DOWN SELECT
tools/send.py "TEXT hello"
tools/send.py LIST
```

The top of [src/main.cpp](src/main.cpp) lists every command.

## Building

Needs the Xcode command line tools and [PlatformIO](https://platformio.org).

```sh
sh mac/build.sh          # the app with its firmware, in mac/build/
pio run -t upload        # the firmware alone, straight to the board
tools/send.py --check    # self-check against the plugged-in board
```

To release, raise `VERSION` in `mac/build.sh` and run `mac/release.sh`. It publishes to
the S3 bucket that the app updates from, and to GitHub Releases. It needs access to both, and the
signing key `firetv-remote-release-key` in the Mac's Keychain.

## Limits

- Three Fire TVs at most stay linked at once; switching to another takes longer.
- Only one ESP32 at a time: the app uses the first USB serial device it finds.
- To pair a Fire TV that is still in the list, forget it first.

[MIT licensed](LICENSE). Not affiliated with Amazon. The app bundles
[espflash](https://github.com/esp-rs/espflash) (MIT), and its firmware is built with
[NimBLE-Arduino](https://github.com/h2zero/NimBLE-Arduino) (Apache 2.0) and the
[Arduino core for the ESP32](https://github.com/espressif/arduino-esp32) (LGPL 2.1); see
[mac/licenses](mac/licenses).
