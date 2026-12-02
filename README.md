# T503 Driver for Apple Silicon Macs

An unofficial, open-source macOS driver for the **10moons T503** drawing tablet that works on
**Apple Silicon (M1, M2, M3, M4)** Macs. The official 10moons Mac driver doesn't support these chips.

It's a small menu-bar app. No kernel extension, nothing installed into the system.

## Features

- **Drawing with pressure.** Clicks, drags and pressure work in Krita, Photoshop, Procreate-style apps and more.
- **Correct orientation.** Landscape or portrait, switched in the tablet's own hardware, so there's a single cursor.
- **Pressure feel.** Choose soft, normal or firm.
- **Button mapping.** Assign the pen's second button and the tablet's 4 buttons to any of these:
  - Undo, redo, hold Space, hold ⇧ / ⌥ / ⌘, zoom, brush size, and more
  - A **Krita** list: rotate or mirror the canvas, swap colors, opacity, tools, layers and more
  - F1–F12, or any custom shortcut you record

  The pen's right-click button keeps working as it always has.
- **Open at Login.** Can start automatically when you log in.

## Install

1. Download `T503-Driver.zip` from [Releases](../../releases), unzip it, and move **T503 Driver.app** to **Applications**.
2. The app isn't notarized by Apple, so the first time you open it, right-click it and choose **Open**, then **Open** again.
   If macOS still blocks it, run:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/T503 Driver.app"
   ```
3. Plug in the tablet. In **System Settings → Privacy & Security**, turn on **T503 Driver** under both
   **Input Monitoring** (to read the tablet) and **Accessibility** (to send clicks and pressure).
   Then quit and reopen the app from its pencil icon in the menu bar.

## Usage

Click the pencil icon in the menu bar:

- **Pen Clicks, Pressure & Buttons:** turns the driver on or off.
- **Tablet Orientation:** landscape or portrait.
- **Pressure:** soft, normal or firm.
- **Buttons:** pick an action for each button. "Last pressed" shows which button you just pressed.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh
```

This builds `T503 Driver.app`, signs it ad hoc, and installs it into `/Applications`. Each rebuild
has a new signature, so macOS asks for the two permissions again. If it doesn't, remove the app
from those lists in System Settings and add it again.

## How it works

The T503 (USB `08F2:6811`) is a standard HID digitizer, so macOS already moves the cursor with it,
but it never reports the pen tip as a click. The driver does the following:

- It reads the tablet's raw pen reports: `[id] [status] [x] [y] [pressure]`. Status `0xC1` means the tip is touching, and pressure runs from 0 to 2047.
- While the tip touches, it posts tablet mouse-down, drag and mouse-up events with pressure. It holds back macOS's own move events during a stroke.
- It sends feature report 8 (`08 06 00 0X`) to rotate the tablet in hardware.
- It reads the buttons, which arrive as keyboard shortcuts (Shift, Alt, Space, Tab, Ctrl+Shift+2). It silences them for this tablet only with `hidutil` and runs your assigned action instead.

`tools/` contains the small programs used to work out the protocol (a raw report logger, the
rotation command, a USB string reader).

## Troubleshooting

- **The menu shows a ⚠︎ permission item:** click it and turn on the permission, then reopen the app.
- **It still doesn't work:** check `~/Library/Logs/T503Driver.log`, and open an issue with what it says.
- **Other 10moons models:** only the T503 has been tested. Other models with the same chip may work if their USB IDs are added. Pull requests are welcome.

## Disclaimer

This is an independent project and is not affiliated with or endorsed by 10moons.
Use it at your own risk.

## License

MIT
