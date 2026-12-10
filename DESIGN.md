# Desk Handoff design

Desk Handoff is a native macOS menu bar app for one desk. Its private repository owns the app bundle, signing identity, login registration, and release lifecycle. Workstation Ops remains the software inventory. Reuse the reviewed HID++ implementation from `workstation-ops` commit `18ec4186be16acfb5e57fd4b54645549e96d55df`. Keep Workstation Ops PR #2 open for its owner's review. The app can ship independently of that PR. The app may supersede the standalone tool for this desk once the hardware test passes.

## Configuration and hardware

The app loads `~/Library/Application Support/Desk Handoff/config.json`. The repository includes a sample with placeholders for local identifiers. Each display has a stable identity (the exact EDID alphanumeric serial), a Mac input, and a Windows input. The monitor pair is ordered by its role in the config, independent of registry order.

| Target | Mac connection | Windows connection |
| --- | --- | --- |
| Monitor 1 | USB-C, VCP value 27 | HDMI 1 or HDMI 2, configure after reading the port label |
| Monitor 2 | HDMI 1, VCP value 17 | USB-C, VCP value 27 |
| MX Master 3 | Easy-Switch 2 | Easy-Switch 1 |

Track the configured keyboard, mouse, and webcam by VID/PID and role, and use the product names reported by macOS in the menu. Detect a USB keyboard through its keyboard HID usage, the MX Master 3 through its exact VID/PID and Bluetooth transport, and a USB webcam through its USB Video interface and parent device identity. The mouse can advertise keyboard usage. Read registry properties without opening HID devices or starting a capture session. Opening the mouse for ChangeHost is a separate operation with different permission requirements.

## Switching

Use an AppKit status item. The menu offers one command for the Windows handoff and a submenu with USB-C, HDMI 1, and HDMI 2 for each display. Missing or invalid configuration disables affected commands. Each display write targets a fresh, unique serial match. Ambiguity, missing hardware, and an unknown Monitor 1 Windows HDMI port prevent the combined command from starting. Check both displays and the mouse before the first input change.

The Perixx M1 macro replays the configurable global shortcut, Control+Option+Command+W by default. Register the shortcut through Carbon `RegisterEventHotKey`. The menu shows the registered combination or a registration error. Both triggers use the same main-thread action and reject overlapping requests. The action enters Switching before hardware work starts, so a keyboard that leaves right after M1 triggers is covered by the same departure rules. If the action cannot start, normal monitoring stays armed.

Run hardware commands off the main thread, one command at a time. Serialize each native DDC exchange, including the VCP request and reply, across the app and its diagnostic entry point. Build and validate DDC/CI frames for IOAVService at chip `0x37`, offset `0x51`. Read VCP `0x60` as a 16-bit value and use its low byte. After each Set VCP, use bounded readback to confirm the target. Each target gets at most one Set VCP. If a target is already correct, skip its write. If a display cannot be verified, report the result and stop the batch. Do not issue an automatic rollback. Through the combined command, Monitor 2 is verified first, then Monitor 1, then the HID++ host change is sent once. Report the mouse command as sent and check local disappearance. Reconnection to Windows can only be confirmed there.

## Monitoring and recovery

- **On Mac.** Poll named peripherals about once per second. A stable absence of roughly two seconds changes the icon and generates one notification for each newly missing device, with optional sound. A stable reconnect clears that device and allows a later disconnect to alert again. At initial launch, use a short grace period before alerting on missing configured devices.
- **Switching.** Start suppressing expected disconnect alerts before the first input write. Keep sampling peripherals. If the batch fails or readback is inconclusive, show the failed step and successful steps and resume normal monitoring after a short settling period.
- **Awaiting departure.** After the host command, suppress expected losses while waiting up to 12 seconds for the mouse to disappear from the Mac. Report an unconfirmed handoff and rearm if it stays connected. Track devices that disappear, including any KVM devices that move while the handoff is in progress.
- **Away on Windows.** Suppress alerts for deliberate departure. Resume after a previously absent mouse or keyboard comes back, allowing a brief reconnect grace for the other devices. Also offer a manual **Resume Monitoring** action. At the end of the grace period, alert for any device still missing, including the webcam. A per-display input selection never enters the away state.

A fresh app launch begins monitoring after its startup grace period. The app does not infer a Windows session merely because peripherals are absent. Status and notification permission are visible in the menu. Notification permission is requested from the app, without changing system privacy settings. Use `SMAppService.mainApp` with an explicit Start at Login menu switch for the installed app. An ad-hoc build is acceptable for local testing. A stable personal identity is preferable if future rebuilds need to retain privacy grants.

## Verification

Synthetic tests cover DDC frames and replies, input decoding, device classification, alert transitions, and the order and failure behavior of a complete handoff. A headless diagnostic uses the same hardware code to list displays, read inputs, list peripherals, and read the mouse channel. The GUI, switches, and login registration are exercised with the desk owner present. Manual recovery uses the monitor joysticks, the MX Master underside Easy-Switch button, and the USB KVM button.
