# Desk Handoff

Desk Handoff is a native Apple silicon menu bar app for discovering desk hardware, switching supported devices, and noticing disconnects. The GitHub repository stays private until its existing personal metadata has been addressed with owner approval.

## Device model

A `DeskDevice` has a stable `id`, product `name`, `DeviceCategory`, and optional vendor and product IDs. `DeviceCategory` provides the SF Symbol and notification default. Keyboards and pointers default on. Other categories default off. A composite device occupies one row. Discovery does not need to open the keyboard or camera or listen for key events. Control discovery runs separately. A transient inventory failure preserves the last complete sample. Prefer hardware serial or persistent transport identity. When hardware exposes neither, scope the identity to a port and note that moving it can yield a new identity. Reject duplicate control targets before writing.

`DeviceHardware.inventory()` reads macOS device registries. `DeviceHardware.controls()` discovers native DDC and HID++ controls as `DeviceControl` records with a device ID, name, category, kind, supported choices, and optional current value. A display ID uses its EDID alphanumeric serial. A Logitech target uses its exact unique device ID. A monitor with no valid input capability response uses the standard fallback list. The input currently in use comes from the low byte of VCP `0x60`. HID++ device support is established by discovering ChangeHost `0x1814` and reading `getHostInfo`.

Bound DDC and HID++ commands in a child of the signed executable. A DDC exchange holds the lock from request through readback. DDC writes at most one input change and confirms it by readback. HID++ validates the selected device, channel count and current channel immediately before a single ChangeHost write. A currently selected value is a no-op. A timeout or lost reply after a possible write is reported as unverified.

## Profiles and alerts

A `SwitchProfile` has a durable ID, a system name, ordered steps, and stable IDs for devices expected to leave the Mac. Profile settings select a device from the detected supported controls and a value from that control's choices. A saved profile with an unresolved target stays disabled. The menu presents profiles first, monitor input submenus next, Logitech channel submenus next, device rows with per-device alert toggles, and Settings last.

Preflight against fresh controls before the first write. The executor preserves configured order within each group and runs every pointer after the other devices. A failed or unverified step stops the run without retrying or rolling back. Individual and profile actions share the command guard. A profile suppresses alerts only for its expected departures. Automatic return waits for fresh stable presence from a previously absent expected input device, with a manual Resume Monitoring action as fallback. Devices still missing alert when monitoring resumes. Per-device alert choices persist by stable ID across launches, and a newly seen ID inherits its category default.

The old desk-specific config remains readable for migration. The user-local upgrade seeds Windows with Monitor 2 on USB-C, Monitor 1 on an unresolved HDMI input, and the matched MX Master 3 on channel 1. It requests keyboard, mouse, and webcam alerts. Resolve the monitor port by visual confirmation during the live test. The sample contains only synthetic identifiers.

## Verification

Build and verify the signature on the Apple silicon Mac. Hardware-free tests cover identity/classification, DDC capability parsing, exact HID++ targeting and channel bounds, persistence, profile validation/order/partial failure, and alert suppression and return. Main and Muse Ember review each other's work against the same commit. The owner-present test covers webcam alerts, Monitor 1 input identification with Monitor 2 left on Mac HDMI 1, the complete Windows profile, and Start at Login.
