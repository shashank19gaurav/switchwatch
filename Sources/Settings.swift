import AppKit
import Foundation

/// The Settings window: create, edit and remove named switch profiles.
///
/// A profile picker selects which saved profile is being edited. Steps are
/// built only from detected supported controls, so a step can only name a
/// device and value the hardware offered. Expected departures are picked
/// from *all* known devices — including ones with no switch control, such
/// as a keyboard or webcam on the same KVM — because a profile suppresses
/// alerts only for the devices it is expected to take away from this Mac.
/// A saved profile may still hold an unresolved step (`value == nil`),
/// which keeps it disabled in the menu until edited. Changes are pushed
/// back through the save handler.
final class SettingsWindowController: NSObject {
    typealias SaveHandler = ([SwitchProfile]) -> Bool

    private static var shared: SettingsWindowController?

    private var window: NSWindow?
    private var profilePopup: NSPopUpButton!
    private var nameField: NSTextField!
    private var stepsTable: NSTableView!
    private var devicePopup: NSPopUpButton!
    private var valuePopup: NSPopUpButton!
    private var expectedStack: NSStackView!
    private var expectedCheckboxes: [NSButton] = []

    private var editingProfileID = UUID()
    private var controls: [DeviceControl] = []
    /// Every device that can be named an expected departure: detected
    /// inventory unioned with control devices and any IDs the saved
    /// profiles already reference.
    private var allDevices: [DeskDevice] = []
    private var profiles: [SwitchProfile] = []
    private var stepsForEditing: [SwitchStep] = []
    private var expectedForEditing: [String] = []
    private var onSave: SaveHandler?

    static func show(
        profiles: [SwitchProfile],
        controls: [DeviceControl],
        devices: [DeskDevice] = [],
        onSave: @escaping SaveHandler
    ) {
        let controller = shared ?? SettingsWindowController()
        shared = controller
        controller.profiles = profiles
        controller.controls = controls
        controller.allDevices = Self.deviceUniverse(
            inventory: devices, controls: controls, profiles: profiles)
        controller.onSave = onSave
        controller.ensureWindow()
        controller.reloadProfilePicker(selectingFirst: true)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func deviceUniverse(
        inventory: [DeskDevice],
        controls: [DeviceControl],
        profiles: [SwitchProfile]
    ) -> [DeskDevice] {
        var byID: [String: DeskDevice] = [:]
        for device in inventory { byID[device.id] = device }
        for control in controls where byID[control.device.id] == nil {
            byID[control.device.id] = control.device
        }
        // IDs named only inside profiles still get a row, shown by ID.
        var referenced = Set<String>()
        for profile in profiles {
            referenced.formUnion(profile.expectedDepartures)
            referenced.formUnion(profile.steps.map { $0.deviceID })
        }
        for id in referenced where byID[id] == nil {
            byID[id] = DeskDevice(id: id, name: id, category: .usb)
        }
        return byID.values.sorted { $0.name < $1.name }
    }

    private func ensureWindow() {
        guard window == nil else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false)
        win.title = "Desk Handoff Settings"
        win.contentMinSize = NSSize(width: 480, height: 420)

        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        win.contentView = root

        let profileLabel = NSTextField(labelWithString: "Profile")
        root.addArrangedSubview(profileLabel)

        profilePopup = NSPopUpButton()
        profilePopup.target = self
        profilePopup.action = #selector(profileSelected(_:))
        root.addArrangedSubview(profilePopup)

        let nameLabel = NSTextField(labelWithString: "Profile name")
        root.addArrangedSubview(nameLabel)

        nameField = NSTextField()
        nameField.placeholderString = "e.g. Windows"
        root.addArrangedSubview(nameField)

        let stepsLabel = NSTextField(labelWithString: "Steps (run in this order; pointers last)")
        root.addArrangedSubview(stepsLabel)

        stepsTable = NSTableView()
        stepsTable.dataSource = self
        stepsTable.delegate = self
        stepsTable.rowHeight = 22
        for (title, width) in [("Device", 220.0), ("Kind", 130.0), ("Value", 170.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(title))
            column.title = title
            column.width = width
            stepsTable.addTableColumn(column)
        }
        stepsTable.target = self
        stepsTable.doubleAction = #selector(removeStep(_:))
        let scroll = NSScrollView()
        scroll.documentView = stepsTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        root.addArrangedSubview(scroll)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true

        let stepControls = NSStackView()
        stepControls.orientation = .horizontal
        stepControls.spacing = 8
        devicePopup = NSPopUpButton()
        devicePopup.target = self
        devicePopup.action = #selector(deviceChanged(_:))
        valuePopup = NSPopUpButton()
        valuePopup.target = self
        stepControls.addArrangedSubview(devicePopup)
        stepControls.addArrangedSubview(valuePopup)

        let addButton = NSButton(title: "Add Step", target: self, action: #selector(addStep(_:)))
        stepControls.addArrangedSubview(addButton)
        let removeButton = NSButton(title: "Remove Selected Step", target: self, action: #selector(removeStep(_:)))
        stepControls.addArrangedSubview(removeButton)
        root.addArrangedSubview(stepControls)

        let expectedLabel = NSTextField(labelWithString:
            "Expected departures (alerts suppressed for these during this profile)")
        root.addArrangedSubview(expectedLabel)

        expectedStack = NSStackView()
        expectedStack.orientation = .vertical
        expectedStack.spacing = 4
        expectedStack.alignment = .leading
        let expectedScroll = NSScrollView()
        expectedScroll.documentView = expectedStack
        expectedScroll.hasVerticalScroller = true
        expectedScroll.borderType = .lineBorder
        root.addArrangedSubview(expectedScroll)
        expectedScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.alignment = .trailing
        let newButton = NSButton(title: "New Profile", target: self, action: #selector(newProfile(_:)))
        buttons.addArrangedSubview(newButton)
        let deleteButton = NSButton(title: "Delete Profile", target: self, action: #selector(deleteProfile(_:)))
        buttons.addArrangedSubview(deleteButton)
        let saveButton = NSButton(title: "Save Profiles", target: self, action: #selector(save(_:)))
        saveButton.keyEquivalent = "\r"
        buttons.addArrangedSubview(saveButton)
        root.addArrangedSubview(buttons)

        let hint = NSTextField(labelWithString:
            "A profile with an unresolved step stays disabled in the menu. " +
            "Expected departures may include devices with no switch control, such as a keyboard or webcam.")
        hint.lineBreakMode = .byWordWrapping
        hint.maximumNumberOfLines = 3
        root.addArrangedSubview(hint)

        window = win
    }

    // MARK: - Loading

    private func reloadProfilePicker(selectingFirst: Bool) {
        // Step device choices come from detected controls only.
        devicePopup.removeAllItems()
        for control in controls.sorted(by: { $0.device.name < $1.device.name }) {
            devicePopup.addItem(withTitle: control.device.name)
            devicePopup.lastItem?.representedObject = control.device.id
        }
        deviceChanged(devicePopup)

        profilePopup.removeAllItems()
        for profile in profiles {
            profilePopup.addItem(withTitle: profile.system)
            profilePopup.lastItem?.representedObject = profile.id
        }
        if selectingFirst, let first = profiles.first {
            loadProfile(first)
        } else {
            loadBlank()
        }
        rebuildExpectedCheckboxes()
    }

    private func loadProfile(_ profile: SwitchProfile) {
        editingProfileID = profile.id
        nameField.stringValue = profile.system
        stepsForEditing = profile.steps
        expectedForEditing = profile.expectedDepartures
        if let item = profilePopup.itemArray.first(where: {
            ($0.representedObject as? UUID) == profile.id
        }) {
            profilePopup.select(item)
        }
        stepsTable.reloadData()
        rebuildExpectedCheckboxes()
    }

    private func loadBlank() {
        editingProfileID = UUID()
        nameField.stringValue = ""
        stepsForEditing = []
        expectedForEditing = []
        stepsTable.reloadData()
        rebuildExpectedCheckboxes()
    }

    private func rebuildExpectedCheckboxes() {
        for view in expectedStack.arrangedSubviews {
            expectedStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        expectedCheckboxes = allDevices.enumerated().map { index, device in
            let button = NSButton(checkboxWithTitle: device.name, target: self, action: #selector(expectedToggled(_:)))
            button.tag = index
            button.state = expectedForEditing.contains(device.id) ? .on : .off
            if let image = NSImage(systemSymbolName: device.category.symbol, accessibilityDescription: nil) {
                button.image = image
            }
            return button
        }
        for button in expectedCheckboxes {
            expectedStack.addArrangedSubview(button)
        }
        if expectedCheckboxes.isEmpty {
            let label = NSTextField(labelWithString: "No devices detected yet.")
            expectedStack.addArrangedSubview(label)
        }
    }

    @objc private func expectedToggled(_ sender: NSButton) {
        guard allDevices.indices.contains(sender.tag) else { return }
        let id = allDevices[sender.tag].id
        if sender.state == .on {
            if !expectedForEditing.contains(id) { expectedForEditing.append(id) }
        } else {
            expectedForEditing.removeAll { $0 == id }
        }
    }

    @objc private func profileSelected(_ sender: NSPopUpButton) {
        guard commitCurrent() else {
            sender.select(sender.itemArray.first { ($0.representedObject as? UUID) == editingProfileID })
            return
        }
        guard let id = sender.selectedItem?.representedObject as? UUID,
              let profile = profiles.first(where: { $0.id == id }) else {
            loadBlank()
            return
        }
        loadProfile(profile)
    }

    @objc private func deviceChanged(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String,
              let control = controls.first(where: { $0.device.id == id }) else { return }
        valuePopup.removeAllItems()
        for choice in control.choices {
            valuePopup.addItem(withTitle: choice.name)
            valuePopup.lastItem?.representedObject = choice.value
        }
    }

    @objc private func addStep(_ sender: NSButton) {
        guard let deviceID = devicePopup.selectedItem?.representedObject as? String,
              let control = controls.first(where: { $0.device.id == deviceID }),
              let value = valuePopup.selectedItem?.representedObject as? Int else { return }
        let step = SwitchStep(deviceID: deviceID, kind: control.kind, value: value)
        // Choosing a device that is already a step resolves that step in
        // place (this is how a staged unresolved step gets its value);
        // appending would duplicate the target and fail validation.
        if let index = stepsForEditing.firstIndex(where: {
            $0.deviceID == deviceID && $0.kind == control.kind
        }) {
            stepsForEditing[index] = step
        } else {
            stepsForEditing.append(step)
        }
        // A switched pointer is expected to leave; pre-check it so the
        // common case needs no extra click.
        if control.device.category == .pointer && !expectedForEditing.contains(deviceID) {
            expectedForEditing.append(deviceID)
            rebuildExpectedCheckboxes()
        }
        stepsTable.reloadData()
    }

    @objc private func removeStep(_ sender: Any?) {
        let row = stepsTable.selectedRow
        guard stepsForEditing.indices.contains(row) else { return }
        stepsForEditing.remove(at: row)
        stepsTable.reloadData()
    }

    @objc private func newProfile(_ sender: NSButton) {
        guard commitCurrent() else { return }
        loadBlank()
    }

    @objc private func deleteProfile(_ sender: NSButton) {
        let retained = profiles.filter { $0.id != editingProfileID }
        guard retained.count != profiles.count, onSave?(retained) == true else { return }
        profiles = retained
        reloadProfilePicker(selectingFirst: true)
    }

    @objc private func save(_ sender: NSButton) {
        guard commitCurrent(), onSave?(profiles) == true else { return }
        window?.close()
    }

    private func commitCurrent() -> Bool {
        guard Self.storeDraft(id: editingProfileID, name: nameField.stringValue, steps: stepsForEditing,
                              expectedDepartures: expectedForEditing, in: &profiles) else {
            let alert = NSAlert()
            alert.messageText = "Name this profile before saving or changing drafts."
            alert.runModal()
            window?.makeFirstResponder(nameField)
            return false
        }
        return true
    }

    @discardableResult
    static func storeDraft(id: UUID, name: String, steps: [SwitchStep], expectedDepartures: [String],
                           in profiles: inout [SwitchProfile]) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = profiles.firstIndex { $0.id == id }
        if name.isEmpty {
            return existing == nil && steps.isEmpty && expectedDepartures.isEmpty
        }
        let profile = SwitchProfile(id: id, system: name, steps: steps, expectedDepartures: expectedDepartures)
        if let index = existing {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        return true
    }
}

extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { stepsForEditing.count }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        let step = stepsForEditing[row]
        let control = controls.first {
            $0.device.id == step.deviceID && $0.kind == step.kind
        }
        switch tableColumn?.identifier.rawValue {
        case "Device":
            return control?.device.name ?? step.deviceID
        case "Kind":
            return step.kind == .displayInput ? "Display input" : "Logitech channel"
        case "Value":
            guard let value = step.value else { return "Unresolved" }
            return control?.choices.first(where: { $0.value == value })?.name
                ?? (step.kind == .displayInput ? DeviceHardware.inputName(value) : nil)
                ?? "Value \(value)"
        default:
            return nil
        }
    }
}
