import AppKit
import Foundation
import ServiceManagement
import UserNotifications

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let hardwareQueue = DispatchQueue(label: "desk-handoff.commands")
    private let scanQueue = DispatchQueue(label: "desk-handoff.inventory")
    private let controlsQueue = DispatchQueue(label: "desk-handoff.controls")
    private let displayQueue = DispatchQueue(label: "desk-handoff.displays")
    private let hardware: DeviceHardware
    private let executor: ProfileExecutor

    private var pollTimer: Timer?
    private var scanInFlight = false
    private var scanGeneration = 0
    private var displayScanInFlight = false
    private var busy = false

    private var config: Config?
    private var configError: String?
    private var engine: MonitorEngine?
    private var lastReport: HandoffReport?
    private var lastReportTitle: String?
    private var cachedControls: [DeviceControl] = []
    private var latestPeripherals: [DeskDevice] = []
    private var controlsInFlight = false
    private var controlsGeneration = 0

    private var notificationStatus: UNAuthorizationStatus = .notDetermined
    private var notificationRefresh = NotificationSettingsRefresh()
    private weak var notificationsItem: NSMenuItem?
    private var loginError: String?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        hardware = DeviceHardware()
        executor = ProfileExecutor(hardware: hardware)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        UNUserNotificationCenter.current().delegate = self
        loadConfig()
        refreshNotificationStatus(requestIfNeeded: true)
        refreshUI()
    }

    /// Menu-only app: show notifications even while it is frontmost.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshNotificationStatus()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Configuration and polling

    private func loadConfig() {
        pollTimer?.invalidate()
        pollTimer = nil
        scanGeneration += 1
        controlsGeneration += 1
        scanInFlight = false
        controlsInFlight = false
        do {
            let loaded = try ConfigLoader.load()
            config = loaded
            configError = nil
            engine = MonitorEngine(
                timing: MonitorTiming(),
                start: Date())
            startPolling()
            refreshControls()
        } catch ConfigIssue.missingFile {
            // First run: start from an empty in-memory config so Settings
            // can create the first profile. Nothing is written until an
            // explicit save; the missing-file hint stays in the status.
            config = Config()
            configError = "No config yet — open Settings to create your first profile."
            engine = MonitorEngine(
                timing: MonitorTiming(),
                start: Date())
            startPolling()
            refreshControls()
        } catch {
            // Malformed or unreadable file: keep the error visible and
            // Settings disabled until the file is fixed and reloaded.
            config = nil
            engine = nil
            configError = AppText.describe(error)
        }
        refreshUI()
    }

    private func startPolling() {
        let interval = engine?.timing.pollInterval ?? 1
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        poll()
    }

    /// Inventory runs on its own serial queue so it keeps observing devices
    /// while a command runs.
    private func poll() {
        guard config != nil, engine != nil else { return }
        updateEngine { $0.tick(at: Date()) }
        if !displayScanInFlight {
            displayScanInFlight = true
            displayQueue.async {
                let sampledAt = Date()
                let displays = try? self.hardware.displaySample()
                DispatchQueue.main.async {
                    self.displayScanInFlight = false
                    guard let displays else { return }
                    let prefs = self.config?.alertPreferences ?? [:]
                    self.updateEngine {
                        $0.scanSucceeded(displays, alerts: prefs, scope: .displays, startedAt: sampledAt, at: Date())
                    }
                }
            }
        }
        guard !scanInFlight else { return }
        scanInFlight = true
        let generation = scanGeneration
        let prefs = config?.alertPreferences ?? [:]
        scanQueue.async {
            let sampledAt = Date()
            let result: Result<[DeskDevice], Error>
            do {
                result = .success(try self.hardware.peripherals())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard generation == self.scanGeneration else { return }
                self.scanInFlight = false
                let now = Date()
                switch result {
                case .success(let devices):
                    self.latestPeripherals = devices
                    self.bindPendingDevices()
                    // Pass the stored preferences verbatim; the engine
                    // resolves category defaults itself. Resolving here
                    // would drop preferences for absent devices and could
                    // overwrite a toggle changed while the scan ran.
                    let currentPrefs = self.config?.alertPreferences ?? prefs
                    self.updateEngine {
                        $0.scanSucceeded(devices, alerts: currentPrefs, scope: .peripherals, startedAt: sampledAt, at: now)
                    }
                case .failure(let error):
                    self.updateEngine { $0.scanFailed(AppText.describe(error), at: now) }
                }
            }
        }
    }

    private func refreshControls() {
        guard config != nil, !controlsInFlight else { return }
        controlsInFlight = true
        let generation = controlsGeneration
        controlsQueue.async {
            let controls = (try? self.hardware.controls()) ?? []
            DispatchQueue.main.async {
                guard generation == self.controlsGeneration else { return }
                self.controlsInFlight = false
                self.cachedControls = controls
                self.bindPendingDevices()
                self.refreshUI()
            }
        }
    }

    private func bindPendingDevices() {
        guard !busy, configError == nil, var updated = config,
              updated.bindPendingDevices(in: latestPeripherals, controls: cachedControls) else { return }
        do {
            try ConfigLoader.save(updated)
            config = updated
        } catch {
            configError = AppText.describe(error)
        }
    }

    private func updateEngine(_ body: (inout MonitorEngine) -> [MonitorEffect]) {
        guard var engine = engine else { return }
        let effects = body(&engine)
        self.engine = engine
        emit(effects)
        refreshUI()
    }

    // MARK: - Commands

    private func commandBlockers() -> [String] {
        HandoffGate.blockers(
            busy: busy,
            configError: configError,
            phase: engine?.phase)
    }

    /// True while a run is executing, so no other command may replace its
    /// report or overlap its writes.
    private var commandRunning: Bool { busy }

    /// Runs one profile on the shared guard. Preflight happens inside the
    /// executor against a fresh control scan before the first write.
    @objc private func runProfile(_ sender: NSMenuItem) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.runProfile(sender) }
            return
        }
        guard commandBlockers().isEmpty,
              let profileID = sender.representedObject as? String,
              let profile = config?.profiles.first(where: { $0.id.uuidString == profileID }) else { return }
        busy = true
        lastReport = nil
        lastReportTitle = profile.system
        updateEngine { $0.beginSwitch(expectedDepartures: Set(profile.expectedDepartures), at: Date()) }
        let executor = self.executor
        hardwareQueue.async {
            let report = executor.run(profile: profile)
            let finishedAt = Date()
            DispatchQueue.main.async {
                self.finish(report: report, title: profile.system, profile: profile, finishedAt: finishedAt)
            }
        }
    }

    /// Runs one menu step (a monitor input or a Logitech channel) through
    /// the same executor and guard. Suppresses nothing by itself.
    @objc private func runStep(_ sender: NSMenuItem) {
        guard Thread.isMainThread, commandBlockers().isEmpty,
              let step = sender.representedObject as? SwitchStep else { return }
        busy = true
        lastReport = nil
        lastReportTitle = stepTitle(step)
        updateEngine { $0.beginSingleStep(at: Date()) }
        let executor = self.executor
        hardwareQueue.async {
            let report = executor.run(step: step)
            let finishedAt = Date()
            DispatchQueue.main.async {
                self.finish(report: report, title: self.stepTitle(step), profile: nil, finishedAt: finishedAt)
            }
        }
    }

    private func stepTitle(_ step: SwitchStep) -> String {
        if let control = cachedControls.first(where: {
            $0.device.id == step.deviceID && $0.kind == step.kind
        }), let value = step.value,
           let choice = control.choices.first(where: { $0.value == value }) {
            return "\(control.device.name): \(choice.name)"
        }
        return step.deviceID
    }

    private func finish(
        report: HandoffReport,
        title: String,
        profile: SwitchProfile?,
        finishedAt: Date = Date()
    ) {
        busy = false
        lastReport = report
        lastReportTitle = title
        // Away suppression is driven by the profile's expected departures:
        // a display-only profile that expects devices to leave still
        // awaits them, and a pointer command with nothing expected to
        // leave never waits for a departure that cannot be confirmed.
        let expected = Set(profile?.expectedDepartures ?? [])
        if !report.commandSent {
            updateEngine { $0.switchFailed(at: Date()) }
        } else if !expected.isEmpty {
            updateEngine { $0.switchSucceeded(at: finishedAt) }
        } else {
            updateEngine { $0.resumeMonitoring(at: Date()) }
        }
        refreshUI()
    }

    @objc private func resumeMonitoring() {
        updateEngine { $0.resumeMonitoring(at: Date()) }
    }

    // MARK: - Notifications

    private func refreshNotificationStatus(requestIfNeeded: Bool = false) {
        let query = notificationRefresh.begin(requestIfNeeded: requestIfNeeded)
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                guard let requestIfNeeded = self.notificationRefresh.accept(query) else { return }
                let deliverable: Bool
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    deliverable = true
                default:
                    deliverable = false
                }
                self.engine?.notificationsAuthorized = deliverable
                self.notificationStatus = settings.authorizationStatus
                if let item = self.notificationsItem {
                    self.configureNotificationsItem(item)
                }
                if requestIfNeeded && settings.authorizationStatus == .notDetermined {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                        DispatchQueue.main.async { self.refreshNotificationStatus() }
                    }
                }
            }
        }
    }

    @objc private func enableNotifications() {
        refreshNotificationStatus(requestIfNeeded: true)
    }

    private func emit(_ effects: [MonitorEffect]) {
        for effect in effects {
            switch effect {
            case .notifyMissing(let id, let name):
                let title = engine?.devices[id]?.name ?? name
                guard let attempt = engine?.alertAttempt(for: id) else { continue }
                post(
                    title: "Device missing",
                    body: "\(title) is missing on this Mac. If you switched computers, choose Resume Monitoring when you return.",
                    completion: { [weak self] error in
                        guard let error = error as? UNError, error.code == .notificationsNotAllowed else { return }
                        DispatchQueue.main.async { [weak self] in
                            self?.engine?.notificationDenied(for: id, attempt: attempt)
                            self?.refreshNotificationStatus()
                        }
                    })
            case .notifyUnconfirmedDeparture(let detail):
                if let report = lastReport {
                    lastReport = HandoffReporting.appendingUnconfirmedDeparture(
                        to: report,
                        timeout: engine?.timing.departureTimeout ?? 12)
                }
                post(title: "Departure unconfirmed", body: detail)
            }
        }
    }

    private func post(title: String, body: String, completion: ((Error?) -> Void)? = nil) {
        // Submit every alert: the cached authorization may be stale after a
        // System Settings change, and the notification center decides delivery.
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
    }

    // MARK: - Login item

    @objc private func toggleLogin() {
        loginError = nil
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                } else {
                    try SMAppService.mainApp.register()
                }
            } catch {
                loginError = "Start at Login: \(error.localizedDescription)"
            }
        } else {
            loginError = "Start at Login needs macOS 13 or newer."
        }
        refreshUI()
    }

    @objc private func openLoginItems() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    // MARK: - Config folder and settings

    @objc private func reloadConfiguration() {
        guard !busy else { return }
        loadConfig()
        refreshUI()
    }

    @objc private func openConfigFolder() {
        let folder = ConfigLoader.defaultURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    @objc private func openSettings() {
        let profiles = config?.profiles ?? []
        let controls = cachedControls
        let devices = engine.map { Array($0.devices.values) } ?? []
        SettingsWindowController.show(
            profiles: profiles, controls: controls, devices: devices
        ) { [weak self] saved in
            self?.saveProfiles(saved) ?? false
        }
    }

    private func saveProfiles(_ profiles: [SwitchProfile]) -> Bool {
        guard var current = config else { return false }
        current.profiles = profiles
        defer { refreshUI() }
        do {
            try ConfigLoader.save(current)
            config = current
            configError = nil
            return true
        } catch {
            configError = AppText.describe(error)
            NSAlert(error: error).runModal()
            return false
        }
    }

    @objc private func toggleAlert(_ sender: NSMenuItem) {
        guard var current = config,
              let deviceID = sender.representedObject as? String,
              let device = engine?.devices[deviceID] else { return }
        let enabled = !(current.alertPreferences[deviceID] ?? device.category.defaultNotify)
        current.alertPreferences[deviceID] = enabled
        do {
            try ConfigLoader.save(current)
            config = current
            // Re-resolve every known device's switch at once.
            if var engine = engine {
                for (id, known) in engine.devices {
                    engine.setAlertsEnabled(
                        current.alertPreferences[id] ?? known.category.defaultNotify,
                        for: id)
                }
                self.engine = engine
            }
        } catch {
            configError = AppText.describe(error)
        }
        refreshUI()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Pick up authorization granted in System Settings while running.
        refreshNotificationStatus()
        refreshControls()
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // 1. Profiles, first — before status and the last report.
        let blockers = commandBlockers()
        if let profiles = config?.profiles, configError == nil, !profiles.isEmpty {
            for profile in profiles {
                let item = NSMenuItem(
                    title: profile.system,
                    action: #selector(runProfile(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = profile.id.uuidString
                let unresolved = profile.steps.contains { $0.value == nil }
                item.isEnabled = blockers.isEmpty && !unresolved
                if unresolved {
                    item.toolTip = "A step has no value chosen; set it in Settings."
                } else if !blockers.isEmpty {
                    item.toolTip = blockers.joined(separator: "; ")
                }
                menu.addItem(item)
            }
        } else if configError == nil {
            let item = NSMenuItem(title: "No profiles yet — open Settings", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // 2. Scannable controls immediately after profiles: monitors,
        // then Logitech devices.
        let monitors = cachedControls.filter { $0.kind == .displayInput }
        let logitechs = cachedControls.filter { $0.kind == .logitechChannel }
        for control in monitors { addControlSubmenu(control, blockers: blockers) }
        for control in logitechs { addControlSubmenu(control, blockers: blockers) }
        if monitors.isEmpty && logitechs.isEmpty && configError == nil {
            let item = NSMenuItem(title: "No switchable devices detected", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // 3. Devices with per-device alert toggles.
        menu.addItem(.separator())
        if let engine = engine, !engine.devices.isEmpty {
            if let scanError = engine.scanError {
                let item = NSMenuItem(title: "Scan error: \(scanError)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            let sorted = engine.devices.values.sorted { $0.name < $1.name }
            for device in sorted {
                let present = engine.presentIDs.contains(device.id)
                let title = present ? device.name : "\(device.name) (missing)"
                let item = NSMenuItem(
                    title: title,
                    action: #selector(toggleAlert(_:)),
                    keyEquivalent: "")
                item.target = self
                item.representedObject = device.id
                item.state = engine.alertEnabled(for: device.id) ? .on : .off
                if let image = NSImage(
                    systemSymbolName: device.category.symbol,
                    accessibilityDescription: nil) {
                    item.image = image
                }
                item.toolTip = "Alert when \(device.name) goes missing"
                menu.addItem(item)
            }
        } else if configError != nil {
            let item = NSMenuItem(title: "Configuration unavailable", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            let item = NSMenuItem(title: "Discovering devices…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        let resume = NSMenuItem(
            title: "Resume Monitoring",
            action: #selector(resumeMonitoring),
            keyEquivalent: "")
        resume.target = self
        resume.isEnabled = engine?.phase.isAway == true
        menu.addItem(resume)

        // Status and the last report sit below the actionable rows.
        menu.addItem(.separator())
        let status = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.toolTip = statusLine()
        menu.addItem(status)

        if let report = lastReport {
            let title = lastReportTitle ?? "Last command"
            let item = NSMenuItem(title: "Last: \(title)", action: nil, keyEquivalent: "")
            let steps = NSMenu()
            steps.autoenablesItems = false
            for step in report.steps {
                let stepItem = NSMenuItem(
                    title: "\(step.status.symbol)  \(step.title) — \(step.detail)",
                    action: nil,
                    keyEquivalent: "")
                stepItem.isEnabled = false
                steps.addItem(stepItem)
            }
            if steps.items.isEmpty {
                let empty = NSMenuItem(title: "No steps", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                steps.addItem(empty)
            }
            item.submenu = steps
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // 4. Settings last, above the app utilities. Enabled on first run
        // (missing file -> empty in-memory config) so a profile can be
        // created; disabled only for a malformed file.
        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ",")
        settings.target = self
        settings.isEnabled = config != nil && !busy
        menu.addItem(settings)

        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status == .requiresApproval {
                let item = NSMenuItem(
                    title: "Start at Login: Approval Needed…",
                    action: #selector(openLoginItems),
                    keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            } else {
                let item = NSMenuItem(
                    title: "Start at Login",
                    action: #selector(toggleLogin),
                    keyEquivalent: "")
                item.target = self
                item.state = SMAppService.mainApp.status == .enabled ? .on : .off
                menu.addItem(item)
            }
        } else {
            let item = NSMenuItem(title: "Start at Login (needs macOS 13)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        let notificationItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        configureNotificationsItem(notificationItem)
        notificationsItem = notificationItem
        menu.addItem(notificationItem)

        let reload = NSMenuItem(
            title: "Reload Configuration",
            action: #selector(reloadConfiguration),
            keyEquivalent: "")
        reload.target = self
        reload.isEnabled = !busy
        menu.addItem(reload)

        let folder = NSMenuItem(
            title: "Open Config Folder",
            action: #selector(openConfigFolder),
            keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Desk Handoff",
            action: #selector(quit),
            keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addControlSubmenu(_ control: DeviceControl, blockers: [String]) {
        let item = NSMenuItem(title: control.device.name, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for choice in control.choices {
            let choiceItem = NSMenuItem(
                title: choice.name,
                action: #selector(runStep(_:)),
                keyEquivalent: "")
            choiceItem.target = self
            choiceItem.representedObject = SwitchStep(
                deviceID: control.device.id,
                kind: control.kind,
                value: choice.value)
            choiceItem.state = control.current == choice.value ? .on : .off
            choiceItem.isEnabled = blockers.isEmpty
            if !blockers.isEmpty {
                choiceItem.toolTip = blockers.joined(separator: "; ")
            }
            submenu.addItem(choiceItem)
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    private func configureNotificationsItem(_ item: NSMenuItem) {
        item.target = nil
        item.action = nil
        item.isEnabled = notificationStatus == .notDetermined
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
            item.title = "Notifications: On"
        case .denied:
            item.title = "Notifications: Off (grant in System Settings)"
        case .notDetermined:
            item.title = "Enable Notifications…"
            item.target = self
            item.action = #selector(enableNotifications)
        @unknown default:
            item.title = "Notifications: Unknown"
        }
    }

    private func statusLine() -> String {
        if let configError = configError {
            return "Config error: \(configError)"
        }
        guard let engine = engine else {
            return "Loading…"
        }
        var text = engine.statusText
        if busy { text += " (working…)" }
        if let loginError = loginError { text += " — \(loginError)" }
        return text
    }

    // MARK: - Status icon

    private func refreshUI() {
        guard let button = statusItem.button else { return }
        let state: MonitorIcon
        if configError != nil {
            state = .scanError
        } else {
            state = engine?.icon ?? .starting
        }
        let symbol: String
        let description: String
        switch state {
        case .starting:
            symbol = "hourglass"
            description = "Desk Handoff starting"
        case .monitoring:
            symbol = "display"
            description = "Desk Handoff monitoring"
        case .missing:
            symbol = "exclamationmark.triangle.fill"
            description = "Desk Handoff: device missing"
        case .switching:
            symbol = "arrow.left.arrow.right"
            description = "Desk Handoff: switching"
        case .awaiting:
            symbol = "arrow.right.circle"
            description = "Desk Handoff: awaiting departure"
        case .away:
            symbol = "moon.fill"
            description = "Desk Handoff: away"
        case .scanError:
            symbol = "exclamationmark.circle"
            description = configError != nil
                ? "Desk Handoff: configuration error"
                : "Desk Handoff: scan failed"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.toolTip = description
    }
}
