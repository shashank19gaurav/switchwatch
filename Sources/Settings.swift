import AppKit
import Foundation
import SwiftUI

/// Observable state backing the macOS HIG Settings window.
///
/// Profiles autosave on every valid change (no Save button). Steps always keep
/// Logitech pointers sorted after display steps, and custom device labels from
/// `config.json` (`Monitor 1 (DELL S2725QC)`) are applied consistently across
/// the table, step pickers, and expected-departure checkboxes.
final class SettingsStore: ObservableObject {
    typealias SaveHandler = ([SwitchProfile]) -> Bool

    @Published var profiles: [SwitchProfile]
    @Published var selectedProfileID: UUID? {
        didSet {
            if selectedProfileID != oldValue {
                selectedStepIndex = nil
                nameDraft = selectedProfile?.system ?? ""
                saveError = nil
            }
        }
    }
    @Published var nameDraft: String = ""
    @Published var selectedStepIndex: Int?
    @Published var saveError: String?

    let controls: [DeviceControl]
    let allDevices: [DeskDevice]
    let customNames: [String: String]
    let cachedNames: [String: String]
    private var onSave: SaveHandler?

    init(
        profiles: [SwitchProfile],
        controls: [DeviceControl],
        devices: [DeskDevice],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        onSave: SaveHandler? = nil
    ) {
        let normalized = profiles.map { Self.normalized($0) }
        self.profiles = normalized
        self.selectedProfileID = normalized.first?.id
        self.nameDraft = normalized.first?.system ?? ""
        self.controls = controls
        self.customNames = customNames
        self.cachedNames = cachedNames
        self.allDevices = Self.deviceUniverse(
            inventory: devices,
            controls: controls,
            profiles: normalized,
            customNames: customNames,
            cachedNames: cachedNames)
        self.onSave = onSave
    }

    var selectedIndex: Int? {
        guard let id = selectedProfileID else { return nil }
        return profiles.firstIndex { $0.id == id }
    }

    var selectedProfile: SwitchProfile? {
        selectedIndex.map { profiles[$0] }
    }

    /// Sort display steps before pointer steps while preserving relative order
    /// within each group so mice always switch last.
    static func orderedSteps(_ steps: [SwitchStep]) -> [SwitchStep] {
        let displays = steps.filter { $0.kind != .logitechChannel }
        let pointers = steps.filter { $0.kind == .logitechChannel }
        return displays + pointers
    }

    private static func normalized(_ profile: SwitchProfile) -> SwitchProfile {
        var copy = profile
        copy.steps = orderedSteps(profile.steps)
        return copy
    }

    static func deviceUniverse(
        inventory: [DeskDevice],
        controls: [DeviceControl],
        profiles: [SwitchProfile],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:]
    ) -> [DeskDevice] {
        var byID: [String: DeskDevice] = [:]
        for device in inventory { byID[device.id] = device }
        for control in controls where byID[control.device.id] == nil {
            byID[control.device.id] = control.device
        }
        var referenced = Set<String>()
        for profile in profiles {
            referenced.formUnion(profile.expectedDepartures)
            referenced.formUnion(profile.steps.map(\.deviceID))
        }
        for id in referenced where byID[id] == nil {
            let lower = id.lowercased()
            let category: DeviceCategory
            if lower.hasPrefix("display:") || lower.hasPrefix("display-inventory:") || lower.hasPrefix("edid:") {
                category = .display
            } else if lower.hasPrefix("bluetooth:") {
                category = .pointer
            } else {
                category = .usb
            }
            let name = Config.friendlyName(for: id, cachedNames: cachedNames)
            byID[id] = DeskDevice(id: id, name: name, category: category)
        }
        return byID.values.sorted { left, right in
            let leftName = Config.friendlyName(
                for: left.id, productName: left.name, cachedNames: cachedNames, customNames: customNames)
            let rightName = Config.friendlyName(
                for: right.id, productName: right.name, cachedNames: cachedNames, customNames: customNames)
            if leftName != rightName { return leftName < rightName }
            return left.id < right.id
        }
    }

    func displayName(for deviceID: String) -> String {
        let product = controls.first { $0.device.id == deviceID }?.device.name
            ?? allDevices.first { $0.id == deviceID }?.name
        return Config.friendlyName(
            for: deviceID, productName: product, cachedNames: cachedNames, customNames: customNames)
    }

    func displayName(for device: DeskDevice) -> String {
        Config.friendlyName(
            for: device.id, productName: device.name, cachedNames: cachedNames, customNames: customNames)
    }

    func actionLabel(for kind: DeviceControlKind) -> String {
        switch kind {
        case .displayInput: return "Input"
        case .logitechChannel: return "Channel"
        }
    }

    func choices(for step: SwitchStep) -> [DeviceChoice] {
        if let control = controls.first(where: { $0.device.id == step.deviceID && $0.kind == step.kind }) {
            return control.choices
        }
        switch step.kind {
        case .displayInput:
            return DeviceHardware.inputChoices(supported: [], current: step.value)
        case .logitechChannel:
            var values = [1, 2, 3]
            if let value = step.value, (1...255).contains(value), !values.contains(value) {
                values.append(value)
            }
            return values.map { DeviceChoice(value: $0, name: "Channel \($0)") }
        }
    }

    var sortedControls: [DeviceControl] {
        controls.sorted { left, right in
            if left.kind != right.kind { return left.kind != .logitechChannel }
            let leftName = displayName(for: left.device)
            let rightName = displayName(for: right.device)
            if leftName != rightName { return leftName < rightName }
            return left.device.id < right.device.id
        }
    }

    /// Controls not yet present in the selected profile's steps.
    var addableControls: [DeviceControl] {
        guard let profile = selectedProfile else { return sortedControls }
        let existing = Set(profile.steps.map { "\($0.deviceID)|\($0.kind.rawValue)" })
        return sortedControls.filter { !existing.contains("\($0.device.id)|\($0.kind.rawValue)") }
    }

    // MARK: - Mutations (autosaving)

    func addProfile() {
        let base = "New Profile"
        var name = base
        var n = 2
        while profiles.contains(where: { $0.system == name }) {
            name = "\(base) \(n)"
            n += 1
        }
        let profile = SwitchProfile(system: name, steps: [], expectedDepartures: [])
        profiles.append(profile)
        selectedProfileID = profile.id
        selectedStepIndex = nil
        autosave()
    }

    func deleteSelectedProfile() {
        guard let index = selectedIndex else { return }
        profiles.remove(at: index)
        if profiles.indices.contains(index) {
            selectedProfileID = profiles[index].id
        } else {
            selectedProfileID = profiles.last?.id
        }
        selectedStepIndex = nil
        autosave()
    }

    func updateSelectedName(_ newName: String) {
        nameDraft = newName
        guard let index = selectedIndex else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            saveError = "Enter a profile name to save."
            return
        }
        profiles[index].system = trimmed
        autosave()
    }

    func addStep(control: DeviceControl, value: Int? = nil) {
        guard let index = selectedIndex else { return }
        let chosen = value ?? control.choices.first?.value
        let step = SwitchStep(deviceID: control.device.id, kind: control.kind, value: chosen)
        profiles[index].steps.removeAll { $0.deviceID == step.deviceID && $0.kind == step.kind }
        profiles[index].steps.append(step)
        profiles[index].steps = Self.orderedSteps(profiles[index].steps)
        if control.kind == .logitechChannel,
           !profiles[index].expectedDepartures.contains(control.device.id) {
            profiles[index].expectedDepartures.append(control.device.id)
        }
        if let newIdx = profiles[index].steps.firstIndex(where: {
            $0.deviceID == step.deviceID && $0.kind == step.kind
        }) {
            selectedStepIndex = newIdx
        }
        autosave()
    }

    func updateStepTarget(at stepIndex: Int, value: Int) {
        guard let index = selectedIndex, profiles[index].steps.indices.contains(stepIndex) else { return }
        let old = profiles[index].steps[stepIndex]
        profiles[index].steps[stepIndex] = SwitchStep(deviceID: old.deviceID, kind: old.kind, value: value)
        autosave()
    }

    func removeSelectedStep() {
        guard let index = selectedIndex,
              let stepIdx = selectedStepIndex,
              profiles[index].steps.indices.contains(stepIdx) else { return }
        profiles[index].steps.remove(at: stepIdx)
        if profiles[index].steps.isEmpty {
            selectedStepIndex = nil
        } else {
            selectedStepIndex = min(stepIdx, profiles[index].steps.count - 1)
        }
        autosave()
    }

    func canMoveSelectedStep(delta: Int) -> Bool {
        guard let index = selectedIndex,
              let stepIdx = selectedStepIndex else { return false }
        let steps = profiles[index].steps
        let target = stepIdx + delta
        guard steps.indices.contains(stepIdx), steps.indices.contains(target) else { return false }
        // Keep display steps and pointer steps in their respective groups so mice stay last.
        return (steps[stepIdx].kind == .logitechChannel) == (steps[target].kind == .logitechChannel)
    }

    func moveSelectedStep(delta: Int) {
        guard canMoveSelectedStep(delta: delta),
              let index = selectedIndex,
              let stepIdx = selectedStepIndex else { return }
        let target = stepIdx + delta
        profiles[index].steps.swapAt(stepIdx, target)
        selectedStepIndex = target
        autosave()
    }

    func isExpectedDeparture(_ deviceID: String) -> Bool {
        selectedProfile?.expectedDepartures.contains(deviceID) == true
    }

    func setExpectedDeparture(_ deviceID: String, included: Bool) {
        guard let index = selectedIndex else { return }
        if included {
            if !profiles[index].expectedDepartures.contains(deviceID) {
                profiles[index].expectedDepartures.append(deviceID)
            }
        } else {
            profiles[index].expectedDepartures.removeAll { $0 == deviceID }
        }
        autosave()
    }

    private func autosave() {
        // Hold off saving while a profile's name is temporarily blank during editing.
        guard profiles.allSatisfy({ !$0.system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            saveError = "Enter a profile name to save."
            return
        }
        saveError = nil
        guard let onSave else { return }
        if !onSave(profiles) {
            saveError = "Could not save settings."
        }
    }
}

// MARK: - SwiftUI Views (macOS HIG)

private struct SettingsRootView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 195)
            Divider()
            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 760, height: 640)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $store.selectedProfileID) {
                Section("Profiles") {
                    ForEach(store.profiles) { profile in
                        let title = profile.system.trimmingCharacters(in: .whitespacesAndNewlines)
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.left.arrow.right")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text(title.isEmpty ? "Untitled Profile" : title)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if profile.steps.contains(where: { $0.value == nil }) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                            }
                        }
                        .tag(profile.id)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollIndicators(.automatic)

            Divider()

            HStack(spacing: 2) {
                Button(action: { store.addProfile() }) {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .help("Add Profile")
                .accessibilityLabel("Add Profile")

                Button(action: { store.deleteSelectedProfile() }) {
                    Image(systemName: "minus")
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(store.selectedProfileID == nil)
                .help("Remove Selected Profile")
                .accessibilityLabel("Remove Selected Profile")

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let profile = store.selectedProfile {
            Form {
                Section {
                    TextField(
                        "Profile name",
                        text: Binding(
                            get: { store.nameDraft },
                            set: { store.updateSelectedName($0) }
                        ),
                        prompt: Text("e.g. Windows")
                    )
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    .accessibilityLabel("Profile Name")

                    if let error = store.saveError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text(SettingsWindowController.sectionTitles[0])
                        .accessibilityIdentifier("settings.section.name")
                }

                Section {
                    StepsTableSection(store: store, steps: profile.steps)
                        .listRowInsets(EdgeInsets())
                } header: {
                    Text(SettingsWindowController.sectionTitles[1])
                        .accessibilityIdentifier("settings.section.steps")
                } footer: {
                    Text("Mice switch last so you keep control.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if store.allDevices.isEmpty {
                        Text("No devices detected yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.allDevices, id: \.id) { device in
                            Toggle(isOn: Binding(
                                get: { store.isExpectedDeparture(device.id) },
                                set: { store.setExpectedDeparture(device.id, included: $0) }
                            )) {
                                Label(store.displayName(for: device), systemImage: device.category.symbol)
                            }
                        }
                    }
                } header: {
                    Text(SettingsWindowController.sectionTitles[2])
                        .accessibilityIdentifier("settings.section.departures")
                } footer: {
                    Text("Alerts pause for these while you’re on the other computer, e.g. a keyboard or webcam on a USB switch.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollIndicators(.automatic)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "arrow.left.arrow.right.circle")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("No Profile Selected")
                    .font(.headline)
                Text("Click + in the sidebar to create a switch profile.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct StepsTableSection: View {
    @ObservedObject var store: SettingsStore
    let steps: [SwitchStep]

    var body: some View {
        VStack(spacing: 0) {
            // Header row
            HStack(spacing: 10) {
                Text("#")
                    .frame(width: 22, alignment: .trailing)
                Text("Device")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Action")
                    .frame(width: 68, alignment: .leading)
                Text("Target")
                    .frame(width: 145, alignment: .leading)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .quaternaryLabelColor).opacity(0.18))

            Divider()

            if steps.isEmpty {
                Text("No steps yet. Click + below to add a monitor or mouse step.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                    stepRow(index: idx, step: step)
                    if idx < steps.count - 1 {
                        Divider().padding(.leading, 10)
                    }
                }
            }

            Divider()

            // Attached +/- and reorder bar
            HStack(spacing: 4) {
                Menu {
                    if store.addableControls.isEmpty {
                        Text("All detected controls are already added")
                    } else {
                        ForEach(store.addableControls, id: \.device.id) { control in
                            Button(store.displayName(for: control.device)) {
                                store.addStep(control: control)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 22, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(store.addableControls.isEmpty)
                .help("Add Step")
                .accessibilityLabel("Add Step")

                Button(action: { store.removeSelectedStep() }) {
                    Image(systemName: "minus")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(store.selectedStepIndex == nil)
                .help("Remove Selected Step")
                .accessibilityLabel("Remove Selected Step")

                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 4)

                Button(action: { store.moveSelectedStep(delta: -1) }) {
                    Image(systemName: "chevron.up")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(!store.canMoveSelectedStep(delta: -1))
                .help("Move Step Up")
                .accessibilityLabel("Move Step Up")

                Button(action: { store.moveSelectedStep(delta: 1) }) {
                    Image(systemName: "chevron.down")
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(!store.canMoveSelectedStep(delta: 1))
                .help("Move Step Down")
                .accessibilityLabel("Move Step Down")

                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(Color(nsColor: .quaternaryLabelColor).opacity(0.08))
        }
    }

    private func stepRow(index: Int, step: SwitchStep) -> some View {
        let selected = store.selectedStepIndex == index
        let choices = store.choices(for: step)
        return HStack(spacing: 10) {
            Text("\(index + 1)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)

            Text(store.displayName(for: step.deviceID))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(store.actionLabel(for: step.kind))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)

            HStack(spacing: 4) {
                if step.value == nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .help("Choose a target value so this profile can run.")
                }
                Picker("", selection: Binding<Int>(
                    get: { step.value ?? -1 },
                    set: { newValue in
                        guard newValue >= 0 else { return }
                        store.updateStepTarget(at: index, value: newValue)
                    }
                )) {
                    if step.value == nil {
                        Text(step.kind == .displayInput ? "Choose input…" : "Choose channel…")
                            .tag(-1)
                    }
                    ForEach(choices, id: \.value) { choice in
                        Text(choice.name).tag(choice.value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
                Spacer(minLength: 0)
            }
            .frame(width: 145, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            store.selectedStepIndex = (selected ? nil : index)
        }
    }
}

// MARK: - Window Controller

final class SettingsWindowController: NSObject {
    typealias SaveHandler = ([SwitchProfile]) -> Bool

    static let sectionTitles = [
        "Name",
        "Steps",
        "Devices that leave with this profile",
    ]

    private static var shared: SettingsWindowController?
    private var window: NSWindow?
    private var store: SettingsStore?

    static func show(
        profiles: [SwitchProfile],
        controls: [DeviceControl],
        devices: [DeskDevice] = [],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        onSave: @escaping SaveHandler
    ) {
        let controller = shared ?? SettingsWindowController()
        shared = controller
        let store = SettingsStore(
            profiles: profiles,
            controls: controls,
            devices: devices,
            customNames: customNames,
            cachedNames: cachedNames,
            onSave: onSave)
        controller.store = store
        let win = controller.makeOrReuseWindow(store: store)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Test seam: builds the hosted NSWindow without showing or activating it.
    static func makeWindow(
        profiles: [SwitchProfile],
        controls: [DeviceControl],
        devices: [DeskDevice] = [],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        onSave: SaveHandler? = nil
    ) -> (window: NSWindow, store: SettingsStore) {
        let store = SettingsStore(
            profiles: profiles,
            controls: controls,
            devices: devices,
            customNames: customNames,
            cachedNames: cachedNames,
            onSave: onSave)
        let controller = SettingsWindowController()
        controller.store = store
        let win = controller.makeOrReuseWindow(store: store)
        return (win, store)
    }

    private func makeOrReuseWindow(store: SettingsStore) -> NSWindow {
        let hosting = NSHostingController(rootView: SettingsRootView(store: store))
        if let existing = window {
            existing.contentViewController = hosting
            return existing
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        win.title = "SwitchWatch Settings"
        win.collectionBehavior = [.fullScreenNone]
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        win.center()
        window = win
        return win
    }

    /// Commits a draft profile into `profiles`. Retained for profile draft validation tests.
    static func storeDraft(
        id: UUID,
        name: String,
        steps: [SwitchStep],
        expectedDepartures expected: [String],
        in profiles: inout [SwitchProfile]
    ) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = profiles.firstIndex(where: { $0.id == id }) {
            guard !trimmed.isEmpty else { return false }
            profiles[existing] = SwitchProfile(
                id: id,
                system: trimmed,
                steps: SettingsStore.orderedSteps(steps),
                expectedDepartures: expected)
            return true
        }
        if trimmed.isEmpty {
            return steps.isEmpty && expected.isEmpty
        }
        profiles.append(SwitchProfile(
            id: id,
            system: trimmed,
            steps: SettingsStore.orderedSteps(steps),
            expectedDepartures: expected))
        return true
    }
}
