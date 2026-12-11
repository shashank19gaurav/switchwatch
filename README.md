# SwitchWatch

A native macOS menu bar app for switching monitor inputs and Logitech mouse channels between computers, and alerting when watched peripherals disconnect.

## Requirements

- Apple silicon Mac with macOS 13 or later and the Xcode Command Line Tools to build.
- DDC/CI enabled on monitors you want to switch. The app uses the private IOKit `IOAVService` API and is intended for local distribution outside the Mac App Store.
- A Logitech HID++ device with ChangeHost (`0x1814`) for channel switching. Availability depends on the device and transport. The app may need Input Monitoring to open the device for HID++ commands. The device list does not require permission to capture input, camera, or microphone data.

## Build and install

```sh
./build.sh
./Tests/run-tests.sh
```

Copy `build/SwitchWatch.app` to `/Applications` or `~/Applications` and open it from there. Allow notifications when prompted. Use **Start at Login** if you want it to open automatically. macOS may ask for approval in Login Items. The build is ad-hoc signed by default. To use an existing signing identity, pass `CODESIGN_IDENTITY="Your signing identity" ./build.sh`. An ad-hoc rebuild may require granting permissions again.

## Use

1. In **Settings**, create a profile by naming the destination system and adding steps from the detected controls. Select which devices will leave the Mac. The profile appears at the top of the dropdown as **Switch to &lt;system&gt;**.
2. Use the per-monitor and per-Logitech submenus for individual changes. The menus show the current input or channel when it can be read. Monitor inputs come from DDC capabilities when available and a standard fallback otherwise.
3. Open a device’s row to toggle **Notify when disconnected**. Keyboards and pointers default on. Webcams, displays, audio, and other devices default off. Choices persist by device identity. Devices without a persistent hardware identifier may appear as new devices when moved to another port.

A profile checks that every target is present and controllable, then executes the steps with pointers last. A failed or unverified step stops the run. Expected departures stay quiet while the desk is away. Returning input devices rearm monitoring after a grace period. Use **Resume Monitoring** to return manually. To recover from an interrupted switch, use the display’s physical input control or the pointer’s channel button.

Preferences live at `~/Library/Application Support/SwitchWatch/config.json`. [The sample config](config.sample.json) uses synthetic IDs. With hardware awake, run the diagnostic to see device IDs and supported controls:

```sh
"build/SwitchWatch.app/Contents/MacOS/SwitchWatch" --diag
```

## Contributing

Run `./Tests/run-tests.sh` before opening a pull request. The suite uses synthetic devices and never changes hardware. Keep private device IDs and diagnostic logs out of commits. For hardware tests, report the Mac, macOS version, device model, connection type, and observed outcome.

## License

[MIT](LICENSE). The DDC transport adapts [m1ddc](https://github.com/waydabber/m1ddc). [mxswitch](https://github.com/marcocosta97/mxswitch) and [logi_mx_auto_switch](https://github.com/omar16100/logi_mx_auto_switch) informed the original HID++ implementation. The bundle includes the [m1ddc notice](Licenses/m1ddc.txt) and [mxswitch notice](Licenses/mxswitch.txt).
