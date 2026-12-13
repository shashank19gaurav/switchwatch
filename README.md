# SwitchWatch

<p align="center">
  <img src="Assets/app-icon-512.png" alt="SwitchWatch Eye Swap app icon" width="128" height="128">
</p>

A native macOS menu bar app for Apple silicon that switches monitor inputs and Logitech Bluetooth mouse channels between computers in one click, and alerts you loudly when watched peripherals disconnect.

No runtime dependency on BetterDisplay, Apple Shortcuts, or `m1ddc`.

## Features

<p align="center">
  <img src="docs/settings.png" alt="SwitchWatch macOS Settings window" width="680">
</p>

- **One-click desk profiles:** Top-level **Switch to &lt;system&gt;** action runs preflighted monitor DDC input changes first and Logitech HID++ mouse channel switches last so you keep pointer control.
- **Per-device manual controls:** **Monitors & Mice** submenu lets you switch any individual monitor input (`USB-C`, `HDMI 1`, `HDMI 2`, etc.) or Logitech channel with live readback checkmarks.
- **Interview-safe disconnect alerts (Style B):**
  - Normal monitoring uses the monochrome **Eye Swap** template glyph (`Assets/menu-normal-18@2x.png`).
  - When any watched, unsuppressed device disconnects (including cold-start missing devices or an unexpected webcam drop during a handoff), the menu bar glyph turns red with a white `!` badge (`Assets/menu-alert-colored-18@2x.png`), a red **`⚠ Disconnected: <device> (since HH:mm)`** row appears at the top of the dropdown, and a macOS notification fires.
  - Expected departures configured on a profile stay quiet while away and automatically rearm monitoring when your input devices return.
- **Clean device list & custom monitor labels:** One row per physical device (USB hubs, generic HID placeholders, virtual/display audio, Continuity iPhone/Apple Watch, and transient serial-less display placeholders are filtered out; unwatched absent devices auto-prune after 60 s). Optional `deviceNames` in `config.json` label identical monitors cleanly (e.g. `Monitor 1 (DELL S2725QC)` / `Monitor 2 (DELL S2725QC)`).
- **Native macOS Settings:** `NavigationSplitView` profile sidebar (`+`/`−`) paired with a grouped `Form` (`Name`, `Steps`, `Devices that leave with this profile`) that autosaves on every valid edit.

## Requirements

- Apple silicon Mac with macOS 13 or later and the Xcode Command Line Tools (`swiftc`, `codesign`, `iconutil`, `sips`).
- **DDC/CI** enabled on external monitors you want to switch. SwitchWatch uses Apple's private IOKit `IOAVService` API and is built for local distribution outside the Mac App Store.
- A **Logitech HID++** device supporting ChangeHost (`0x1814`) for mouse/keyboard channel switching.

## Build and install

```sh
./build.sh
./Tests/run-tests.sh
```

Copy `build/SwitchWatch.app` to `/Applications` or `~/Applications` and launch it from there.

To preserve macOS privacy grants across rebuilds, sign with a stable personal or Developer ID certificate:

```sh
CODESIGN_IDENTITY="Your signing identity" ./build.sh
```

Or store it once per checkout (kept out of version control):

```sh
git config --local switchwatch.codesignIdentity "<SHA-1 fingerprint>"
```

`build.sh` then uses it automatically (env still wins). With a stable
identity, macOS keeps Input Monitoring/Bluetooth grants across
rebuilds instead of invalidating them on every ad-hoc signature.

## Permissions

SwitchWatch only asks for the permissions required by the features you use:

1. **Notifications** (`System Settings → Notifications → SwitchWatch`): required for disconnect alert banners and sound. The **Notifications** row in the menu opens this pane directly.
2. **Input Monitoring** (`System Settings → Privacy & Security → Input Monitoring`): required by macOS to send HID++ ChangeHost commands to Logitech Bluetooth devices. Device presence listing does not capture keystrokes, camera, or microphone data.
3. **Bluetooth** (`System Settings → Privacy & Security → Bluetooth`): used for best-effort paired Bluetooth accessory discovery.
4. **Login Items** (`Start at Login` in the menu): uses `SMAppService` and may request approval in `System Settings → General → Login Items`.

## Configuration

Preferences live at `~/Library/Application Support/SwitchWatch/config.json` (existing `~/Library/Application Support/Desk Handoff/config.json` files are copied automatically on first launch without deleting the original).

See [`config.sample.json`](config.sample.json) for the JSON format using synthetic IDs. Add an optional `deviceNames` map to label identical monitors:

```json
"deviceNames": {
  "display:DEMO001": "Monitor 1",
  "display:DEMO002": "Monitor 2"
}
```

With hardware awake, run the read-only diagnostic to inspect stable device IDs and detected controls:

```sh
"build/SwitchWatch.app/Contents/MacOS/SwitchWatch" --diag
```

## Known limits

- **Ad-hoc rebuilds invalidate TCC grants:** `./build.sh` ad-hoc signs (`-`) by default. Each ad-hoc rebuild changes the binary's CDHash, so macOS requires toggling **Input Monitoring** (and **Bluetooth**) off/on again unless you build with a stable `CODESIGN_IDENTITY`.
- **One-way handoff from macOS:** Switching back from Windows to Mac is left to the Windows side or physical monitor/mouse controls.
- **No blind retries:** Each DDC or HID++ write executes once; a failed or unverified step stops the profile immediately. Recover manually with the monitor's input button or the mouse's underside channel button.
- **Private IOKit API:** DDC over `IOAVService` is undocumented and Apple silicon only; future macOS releases could change it.

## Contributing

Run `./Tests/run-tests.sh` before opening a pull request. The suite uses synthetic fixtures and never touches real hardware. Keep private device serials, Bluetooth addresses, and diagnostic logs out of commits.

## License

[MIT](LICENSE). The DDC transport adapts [m1ddc](https://github.com/waydabber/m1ddc). [mxswitch](https://github.com/marcocosta97/mxswitch) and [logi_mx_auto_switch](https://github.com/omar16100/logi_mx_auto_switch) informed the original HID++ implementation. The app bundle includes the [m1ddc notice](Licenses/m1ddc.txt) and [mxswitch notice](Licenses/mxswitch.txt).
