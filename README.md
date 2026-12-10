# Desk Handoff

Native macOS menu bar app for one desk. It switches two monitors over DDC/CI,
then sends the Logitech MX Master 3 HID++ `ChangeHost` command, and monitors
the configured keyboard, mouse and webcam while the desk is on the Mac. The menu
bar dropdown is the only switch control.

This repository owns the app bundle (`io.github.deskhandoff.DeskHandoff`), signing,
login registration and release lifecycle. The Workstation Ops repository remains
the software inventory and owns the reviewed HID++ reference implementation.

## Desk topology

| Target | Mac connection | Windows connection |
| --- | --- | --- |
| Monitor 1 | USB-C, VCP value 27 | HDMI 1 (17) or HDMI 2 (18), set after reading the port label |
| Monitor 2 | HDMI 1, VCP value 17 | USB-C, VCP value 27 |
| MX Master 3 | Easy-Switch 2 | Easy-Switch 1 |
| Keyboard / webcam | USB KVM | USB KVM |

## Build

Requires macOS 13 or newer and the Xcode Command Line Tools. No package
manager and no external libraries.

```bash
./build.sh
```

Output is exactly one bundle: `build/Desk Handoff.app`, built for an explicit
`arm64-apple-macos13.0` target (override with `TARGET=` if needed). The build
prints `vtool -show-build` and fails unless the Mach-O minimum is macOS 13.0,
then ad-hoc signs and strictly verifies the bundle. The m1ddc MIT license for
the adapted DDC code ships in `Contents/Resources/Licenses/m1ddc.txt`, and
`config.sample.json` ships in `Contents/Resources/` so the test run does not
depend on the checkout. The mouse and DDC helpers are not second bundles: the
app launches its own signed executable as bounded children
(`MouseHandoff.maximumRuntimeSeconds` for the mouse; the DDC service bounds every
display command).

Because an ad-hoc signature changes identity when the code changes, TCC grants
can be lost on rebuilds. For a stable local identity:

```bash
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
```

Swift 5 language mode.

## Test

```bash
./Tests/run-tests.sh
```

This builds the bundle and runs `--run-tests` headlessly. The sample config is
read from the bundle's `Contents/Resources/config.sample.json`, so the run does
not need the checkout (standalone `swiftc` test builds fall back to the checkout
or `DESK_HANDOFF_ROOT`). The suites are synthetic: DDC frames/replies and the
set sequence, device classification, mouse protocol, app config/state/workflow.
They send no DDC writes, HID host changes or GUI events. The app suite includes:

- config defaults and validation, including role-specific Windows inputs,
  rejection of padded display serials that would alias another role, and
  peripheral roles that fail individually without disabling the displays or the
  fixed MX Master 3 identity required by the combined command;
- handoff order and failure behavior (Monitor 2 then Monitor 1, mouse last,
  one `DDC.setInput` per target, no extra readback, no retry or rollback, zero
  writes when preflight fails, and zero writes for a mouse not on channel 2);
- headless argument handling: unknown options and non-Finder launch metadata
  exit instead of starting the GUI, and `--diag` exit codes are exercised with
  fake inventory (missing or malformed config, unusable role, and success);
- alert transitions, failed scans vs empty scans, stable reconnect debounce,
  departure/away/resume, and the fast KVM leave-and-return case where the
  keyboard returns during the switch and a still-missing webcam alerts once
  after reconnect grace.

Not covered synthetically: DDC writes, HID++ switching, login registration and
TCC. Those are owner-gated below.

## Install and launch

```bash
mkdir -p "$HOME/Library/Application Support/Desk Handoff"
cp -n config.sample.json "$HOME/Library/Application Support/Desk Handoff/config.json"
# or, from a built bundle:
# cp -n "build/Desk Handoff.app/Contents/Resources/config.sample.json" \
#   "$HOME/Library/Application Support/Desk Handoff/config.json"
```

`cp -n` never overwrites an existing verified config. Edit that file: replace
every placeholder serial and VID/PID with the real local values. `--diag` lists
displays and their EDID serials read-only, which helps fill the config. Keep
`monitor1.windowsInput` as `null` until the physical port label is read; the
combined command stays disabled until it is set.

Move `build/Desk Handoff.app` to `/Applications` (recommended, especially for
Start at Login) or `~/Applications`, then launch it from Finder. The app has no
Dock icon. The menu bar icon shows monitoring state. The first launch asks for
notification permission from the app; nothing is granted automatically.

The config path is fixed: `~/Library/Application Support/Desk Handoff/config.json`.
Use **Reload Configuration** after editing. If the file is missing or invalid,
the menu shows the error and disables affected commands. A peripheral role that
is missing, malformed or has placeholder VID/PIDs is reported per role and is
left out of monitoring; it does not disable the displays or the other roles. The
sample loads with keyboard/webcam role issues and an unset Monitor 1 Windows
port until edited.

## Configuration reference

```json
{
  "displays": [
    {
      "role": "monitor1",
      "name": "Monitor 1",
      "serial": "MONITOR1_EDID_SERIAL_PLACEHOLDER",
      "macInput": 27,
      "windowsInput": null
    },
    {
      "role": "monitor2",
      "name": "Monitor 2",
      "serial": "MONITOR2_EDID_SERIAL_PLACEHOLDER",
      "macInput": 17,
      "windowsInput": 27
    }
  ],
  "peripherals": {
    "keyboard": { "vendorID": 0, "productID": 0 },
    "mouse": { "vendorID": 1133, "productID": 45091 },
    "webcam": { "vendorID": 0, "productID": 0 }
  }
}
```

- Input values are VCP `0x60` values: USB-C 27, HDMI 1 17, HDMI 2 18.
- Each display serial must be the exact EDID alphanumeric serial and unique. A
  serial with leading or trailing whitespace is rejected, because the DDC layer
  trims it and two roles could otherwise target the same physical display.
- `monitor1.windowsInput` may be unset, 17 or 18. `monitor2.windowsInput` may be
  unset or 27. An unset Windows input disables only the combined command;
  per-display menus and monitoring stay available.
- The combined command also requires the configured mouse to be the fixed HID++
  target `046D:B023` (MX Master 3 over Bluetooth). With another mouse, the
  combined command is disabled; per-display controls and monitoring remain.
- Peripherals are tracked by VID/PID plus role. A role that is missing,
  malformed or outside the USB VID/PID range is ignored and reported on its own
  (menu and `--diag`); the other roles and per-display controls keep working.
  The sample uses `0` placeholders for the keyboard and webcam; replace them
  before use. The sample has no real serials.

## Switching behavior

**Switch to Windows** preflights everything before the first input write:

1. Both configured display serials must each match exactly one enumerated
   display; missing or ambiguous matches stop the batch.
2. A read-only mouse check must report the MX Master 3 on Easy-Switch channel 2
   (Mac) with channel 1 (Windows) available. The bounded child re-reads
   `getHostInfo` immediately before its single host change and requires channel
   2 again; a mouse on channel 1 or 3 sends zero writes.
3. Monitor 2 is written and verified first, then Monitor 1, then the mouse host
   change is sent once, last.

`DDC.setInput` owns the fresh unique serial match, the initial Get, at most one
Set and the bounded readback. Display commands run in the same signed executable
as a bounded child; a timed-out Set is reported as unverified and is never
retried automatically. The app never issues a second readback or a retry.
An already-correct input is skipped inside DDC. A failed or unverifiable display
stops the batch and the report lists the successful and failed steps; DDC
verification failures are shown as unverified. There is no automatic rollback.
A mouse failure after the monitors were switched is reported with the displays
left as written. Reconnection to Windows cannot be confirmed from the Mac; the
report says the command was sent.

Each display's submenu (**USB-C**, **HDMI 1**, **HDMI 2**) runs a per-display
write. That path never checks the mouse, never sends the mouse command, and never
enters the away state. Hardware commands run off the main thread, one at a time;
peripheral sampling runs on a separate queue so it keeps observing devices while
a handoff runs. The menu action has a busy guard, so a second command cannot
overlap a running one.

## Monitoring and alerts

- Polls the configured peripherals about once per second. A stable absence of
  roughly two seconds changes the icon and posts one notification per newly
  missing device (with sound). A stable reconnect, held for the same
  confirmation window, clears that device and rearms it; a one-sample blip does
  not produce a duplicate alert.
- A short startup grace runs at launch and after a config reload. It never infers
  a Windows session from absent peripherals.
- A peripheral scan error is shown as a scan error and generates no missing
  alerts; an empty successful scan is real absence evidence. Phase deadlines
  run on the timer, but alerts are only evaluated from successful scans.
- Switching suppresses expected disconnects from before the first input write.
  If the batch fails or cannot be verified, a short settling period is followed
  by normal monitoring and alerts for devices still missing.
- After a successful batch the app waits up to 12 seconds for the mouse to leave.
  If it stays connected, the menu report records an unverified departure step
  ("Mouse departure was not confirmed within 12 seconds") and the app posts an
  unconfirmed-handoff notification, then re-arms monitoring. The menu step is
  visible even when notifications are denied or scans are failing. Devices that
  disappear during the handoff, including any KVM devices, are tracked.
- Away on Windows suppresses alerts for the deliberate departure. Monitoring
  resumes after a previously absent mouse or keyboard returns, with a brief
  reconnect grace for the others; **Resume Monitoring** does it manually.
  At grace end, every device still missing alerts, including the webcam.
  A keyboard return observed while the switch command is still running is
  remembered into the away state, so a fast KVM leave-and-return still alerts a
  webcam that did not come back.

## Recovery

If the screens are on the wrong inputs, use the monitors' physical joystick or
input buttons. If the mouse is on the wrong machine, press the underside
Easy-Switch button. If the keyboard/webcam are on the wrong machine, press the
USB KVM button. Quit and relaunch the app if its state is unclear; a fresh launch
starts with the startup grace and no inferred Windows session. **Resume
Monitoring** exits away suppression immediately. **Reload Configuration** picks
up edits. **Start at Login** is an explicit menu toggle backed by
`SMAppService.mainApp`; macOS may show "Approval Needed", which opens Login Items
settings for the owner to approve. It is intended for the installed app.

## Permissions

The app requests notification authorization from the app and never changes
privacy settings. Only the user grants notifications, Login Items approval and
any TCC permission. Opening the mouse HID++ interface can require Input
Monitoring, as documented for the reviewed HID++ helper; the app reports the
actual error and does not prompt, change or bypass TCC. No sudo is used.

The adapted DDC code is based on m1ddc (MIT); its license is bundled at
`Contents/Resources/Licenses/m1ddc.txt`.

## Headless modes

```bash
"build/Desk Handoff.app/Contents/MacOS/DeskHandoff" --diag
"build/Desk Handoff.app/Contents/MacOS/DeskHandoff" --run-tests
"build/Desk Handoff.app/Contents/MacOS/DeskHandoff" --help
```

`--diag` is public and read-only: it loads the config, enumerates DDC displays
and serials, reads current VCP `0x60` inputs, lists the configured peripherals,
and reads the mouse host channel. Display commands and the mouse read run
through their bounded children. It writes nothing and does not start the GUI.
It exits nonzero for a missing or malformed config or for any unusable
peripheral role, while still finishing the inventory. `--mouse-info`,
`--mouse-switch-windows` and `--ddc-displays`/`--ddc-read`/`--ddc-set` are hidden
child modes used by the app and are not part of `--help`. Any other argument
exits with a usage error instead of accidentally starting the GUI (`-psn_`
Finder metadata is ignored). Headless modes are dispatched before AppKit
initializes.

## Approval-gated verification

Builder checks in this slice are synthetic only: no real GUI launch, no DDC
writes, no HID host change, no login item registration, no TCC changes and no
sudo. `build.sh` produced the bundle, confirmed the macOS 13 minimum with
`vtool`, and passed strict signature verification; `--run-tests` ran the
synthetic suites.

The following requires the desk owner present and explicit approval:

- granting notifications, any Input Monitoring/TCC permission, and the login
  item (the app only requests/toggles; the user approves);
- one full handoff: Monitor 2 written and verified first, then Monitor 1, then
  the mouse command sent once, then the mouse disappears and the app enters
  away;
- the return path: mouse/keyboard reconnect grace, optional webcam alert, and
  **Resume Monitoring**;
- a fast KVM leave-and-return during switching/awaiting, watching for one webcam
  alert after grace;
- a deliberately unconfirmed handoff (mouse stays on the Mac), per-display
  switching, config reload, login toggle, and manual recovery with the monitor
  joystick, mouse Easy-Switch button and USB KVM button.

Record observations, timestamps and any permission errors. A zero exit or "sent"
message means the write was accepted, not that the remote host reconnected.
