import AppKit
import Foundation
import IOKit.hid
import os
import ServiceManagement
import UserNotifications

/// Effective Input Monitoring access for HID++ mouse switching. macOS reports
/// the current grant, not whether an earlier grant went stale after a rebuild.
enum InputMonitoringAccess: Equatable {
    case granted, denied, unknown

    static func current() -> InputMonitoringAccess {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied: return .denied
        default: return .unknown
        }
    }

    var needsAttention: Bool { self != .granted }
}

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private static let notificationLog = Logger(
        subsystem: "io.github.switchwatch.SwitchWatch", category: "notifications")
    private let statusItem: NSStatusItem?
    private let menu = NSMenu()
    private let hardwareQueue = DispatchQueue(label: "switchwatch.commands")
    private let scanQueue = DispatchQueue(label: "switchwatch.inventory")
    private let controlsQueue = DispatchQueue(label: "switchwatch.controls")
    private let displayQueue = DispatchQueue(label: "switchwatch.displays")
    private let hardware: DeviceHardware
    private let executor: ProfileExecutor

    private var pollTimer: Timer?
    private var scanInFlight = false
    private var scanGeneration = 0
    private var displayScanInFlight = false
    private var busy = false

    private var config: Config? { didSet { syncAudioNameMaps() } }
    private var configError: String?
    private var engine: MonitorEngine?
    private(set) var lastReport: HandoffReport?
    private(set) var lastReportTitle: String?
    private var cachedControls: [DeviceControl] = []
    private var latestPeripherals: [DeskDevice] = []
    private var controlsInFlight = false
    private var controlsGeneration = 0
    private var audioController: AudioVolumeController?
    private var audioState = AudioControlState()
    weak var activeSpeakerItem: NSMenuItem?
    weak var volumeMenuView: VolumeSliderMenuView?
    weak var volumeNoteItem: NSMenuItem?

    private var notificationStatus: UNAuthorizationStatus = .notDetermined
    private var notificationRefresh = NotificationSettingsRefresh()
    private weak var notificationsItem: NSMenuItem?
    private var loginError: String?
    private var blockerPresenter: ((String) -> Void)?
    /// Seam for tests; production reads the live TCC grant each menu build.
    var inputMonitoringAccessProvider: () -> InputMonitoringAccess = { InputMonitoringAccess.current() }

    // Remote automation: opt-in Tailscale Serve in front of a loopback listener.
    private static let automationEnabled = "remoteAutomationEnabled"
    lazy var powerCoordinator = PowerAutomationCoordinator()
    private let serveQueue = DispatchQueue(label: "switchwatch.serve")
    private let serve = TailscaleServeController()
    private var automationListener: AutomationListener?
    private var serveProcess: Process?
    private var serveState: TailscaleServeState?
    private var serveError: String?
    private var serveBusy = false

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        hardware = DeviceHardware()
        executor = ProfileExecutor(hardware: hardware)
        super.init()
        let service = DDCService()
        audioController = AudioVolumeController(
            displays: { try service.displayIdentities() },
            readDDCVolume: { try service.readVolume(serial: $0) },
            setDDCVolume: { try service.setVolume(serial: $0, value: $1) },
            onStateChange: { [weak self] state in
                // Controller delivers on its queue; hop to main before touching menu/UI.
                DispatchQueue.main.async { self?.audioStateChanged(state) }
            })
    }

    /// Test seam: no status item or polling, synthetic config and controls,
    /// and a presenter that records the blocker. The app uses `init()`.
    init(
        config: Config,
        controls: [DeviceControl],
        executor: ProfileExecutor,
        presentBlocker: @escaping (String) -> Void
    ) {
        statusItem = nil
        hardware = DeviceHardware(sources: .init())
        self.executor = executor
        blockerPresenter = presentBlocker
        super.init()
        self.config = config
        cachedControls = controls
        engine = MonitorEngine(timing: MonitorTiming(), start: Date())
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem?.menu = menu
        UNUserNotificationCenter.current().delegate = self
        loadConfig()
        audioController?.startObserving()
        audioController?.refresh()
        refreshNotificationStatus(requestIfNeeded: true)
        refreshUI()
        if UserDefaults.standard.bool(forKey: Self.automationEnabled) { startServe() }
    }

    /// Push a locked copy of the name maps to the audio controller (main thread
    /// only) so its background queue never reads `config` directly.
    private func syncAudioNameMaps() {
        audioController?.updateNameMaps(
            customNames: config?.deviceNames ?? [:],
            cachedNames: config?.cachedProductNames ?? [:])
    }

    // internal (not private) so testAudioMenu can drive the live-update path
    func audioStateChanged(_ state: AudioControlState) {
        assert(Thread.isMainThread)
        audioState = state
        guard let item = activeSpeakerItem else { return }
        item.title = Self.activeSpeakerTitle(state: state)
        if let submenu = item.submenu {
            let shown = submenu.items.compactMap { $0.representedObject as? String }
            if shown != state.speakers.map(\.output.uid) {
                // Rebuild directly into the live submenu. Reparenting items
                // from a throwaway menu throws NSInternalInconsistencyException.
                submenu.removeAllItems()
                Self.populateActiveSpeakerSubmenu(submenu, state: state, target: self)
            } else {
                for child in submenu.items {
                    guard let uid = child.representedObject as? String else { continue }
                    child.state = (uid == state.active?.output.uid) ? .on : .off
                }
            }
        }
        volumeMenuView?.configure(state: state)
        if let note = volumeNoteItem {
            let text = Self.volumeNoteText(state: state)
            note.title = text ?? ""
            note.toolTip = text
            note.isHidden = text == nil
        }
    }

    @objc private func selectSpeaker(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        audioController?.selectSpeaker(uid: uid)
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
        audioController?.stopObserving()
        pollTimer?.invalidate()
        pollTimer = nil
        closeListener()
    }

    // MARK: - Remote automation

    private var canWritePower: Bool { !busy && engine?.phase.isHandoffInProgress != true }

    func runPower(_ request: PowerAutomationRequest, reply: @escaping AutomationListener.Reply) {
        assert(Thread.isMainThread)
        guard request.action == .status ? !busy : canWritePower else {
            reply(.failure(409, "A hardware command or handoff is in progress.", action: request.action))
            return
        }
        busy = true
        let coordinator = powerCoordinator
        hardwareQueue.async {
            let response = coordinator.perform(request)
            DispatchQueue.main.async {
                self.busy = false
                defer { reply(response) }
                guard request.action != .status else { return }
                self.lastReportTitle = request.action == .off ? "Sleep Displays" : "Wake Displays"
                var report = HandoffReport()
                report.steps = response.results.map { result in
                    let status: StepStatus
                    switch result.outcome {
                    case .confirmed, .skipped: status = .ok
                    case .failed: status = .failed
                    case .unverified, .sentUnverified: status = .unverified
                    }
                    return .init(title: result.name, status: status, detail: result.message)
                }
                if response.httpStatus >= 400 || (!response.ok && !report.failed) {
                    report.steps.append(.init(title: "Display Sleep", status: .failed, detail: response.message))
                }
                self.lastReport = report
                self.refreshUI()
            }
        }
    }

    @objc private func manualPower(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? PowerAutomationAction else { return }
        runPower(.init(action: action, cycle: UUID().uuidString)) { _ in }
    }

    @objc private func startServe() { checkServe(start: true) }
    @objc private func refreshServe() { checkServe() }

    @objc private func stopServe() {
        UserDefaults.standard.set(false, forKey: Self.automationEnabled)
        closeListener()
    }

    @objc private func copyServeEndpoint() {
        guard case .running(let endpoint) = serveState else { return }
        copyToPasteboard(endpoint + "/v1/monitors/power")
    }

    @objc private func copyAutomationToken() {
        do { copyToPasteboard(try AutomationToken.loadOrCreate()) }
        catch { serveError = AppText.describe(error) }
    }

    @objc private func regenerateToken() {
        let alert = NSAlert()
        alert.messageText = "Replace the bearer token?"
        alert.informativeText = "Update your Shortcuts with the new token before starting Serve again."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Replace Token")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try AutomationToken.regenerate() }
        catch { serveError = AppText.describe(error) }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func closeListener(error: String? = nil) {
        if let process = serveProcess, process.isRunning { process.terminate() }
        serveProcess = nil
        automationListener?.stop()
        automationListener = nil
        serveBusy = false
        serveState = .stopped
        serveError = error
    }

    private func checkServe(start: Bool = false, attempts: Int = 0) {
        guard !serveBusy else { return }
        serveBusy = true
        serveError = nil
        let port = automationListener?.port
        let process = serveProcess
        let serve = self.serve
        serveQueue.async {
            let result = Result { try serve.status(port: port) }
            DispatchQueue.main.async {
                guard self.serveProcess === process else { return }
                self.serveBusy = false
                do {
                    let state = try result.get()
                    switch state {
                    case .conflict:
                        self.closeListener()
                        self.serveState = state
                    case .stopped where start:
                        try self.openListener()
                    case .stopped where attempts > 0:
                        self.serveBusy = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            guard self.serveProcess === process else { return }
                            self.serveBusy = false
                            self.checkServe(attempts: attempts - 1)
                        }
                    case .stopped:
                        self.closeListener(error: process == nil ? nil : "Serve unavailable. Check Tailscale login and HTTPS permissions.")
                    case .running:
                        self.serveState = state
                        UserDefaults.standard.set(true, forKey: Self.automationEnabled)
                    }
                } catch {
                    if case .running = self.serveState, process?.isRunning == true {
                        self.serveError = AppText.describe(error)
                    } else { self.closeListener(error: AppText.describe(error)) }
                }
            }
        }
    }

    private func openListener() throws {
        let listener = try AutomationListener(token: AutomationToken.loadOrCreate()) { [weak self] request, reply in
            guard let self, case .running = self.serveState, self.serveProcess?.isRunning == true else {
                reply(.failure(503, "Serve is not ready."))
                return
            }
            self.runPower(request, reply: reply)
        }
        serveBusy = true
        automationListener = listener
        listener.start(onReady: { [weak self] port in
            guard let self else { return }
            do {
                self.serveProcess = try self.serve.start(port: port) { [weak self] process in
                    guard let self, self.serveProcess === process else { return }
                    self.closeListener(error: "Serve exited (\(process.terminationStatus)). Check Tailscale login and Serve permissions.")
                }
                self.serveBusy = false
                self.checkServe(attempts: 10)
            } catch { self.closeListener(error: AppText.describe(error)) }
        }, onFailure: { [weak self] message in self?.closeListener(error: message) })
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
            try ConfigLoader.migrateLegacyIfNeeded()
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
                    self.rememberProductNames(displays)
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
                    self.rememberProductNames(devices)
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
                self.rememberProductNames(controls.map(\.device))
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
        // An unresolved step stays clickable so the click can name its
        // blocker; it stops here, before any scan or write.
        let customNames = config?.deviceNames ?? [:]
        let cachedNames = config?.cachedProductNames ?? [:]
        guard Self.profileBlocker(
            profile, controls: cachedControls,
            customNames: customNames, cachedNames: cachedNames,
            present: { [weak self] in self?.showBlocker($0) }
        ) == nil else { return }
        busy = true
        lastReport = nil
        lastReportTitle = profile.system
        updateEngine { $0.beginSwitch(expectedDepartures: Set(profile.expectedDepartures), at: Date()) }
        let executor = self.executor
        hardwareQueue.async {
            let report = executor.run(
                profile: profile, cachedNames: cachedNames, customNames: customNames)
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
        let customNames = config?.deviceNames ?? [:]
        let cachedNames = config?.cachedProductNames ?? [:]
        busy = true
        lastReport = nil
        lastReportTitle = stepTitle(step)
        updateEngine { $0.beginSingleStep(at: Date()) }
        let executor = self.executor
        hardwareQueue.async {
            let report = executor.run(
                step: step, cachedNames: cachedNames, customNames: customNames)
            let finishedAt = Date()
            DispatchQueue.main.async {
                self.finish(report: report, title: self.stepTitle(step), profile: nil, finishedAt: finishedAt)
            }
        }
    }

    private func stepTitle(_ step: SwitchStep) -> String {
        let customNames = config?.deviceNames ?? [:]
        let cachedNames = config?.cachedProductNames ?? [:]
        if let control = cachedControls.first(where: {
            $0.device.id == step.deviceID && $0.kind == step.kind
        }), let value = step.value,
           let choice = control.choices.first(where: { $0.value == value }) {
            let name = Config.friendlyName(
                for: step.deviceID,
                productName: control.device.name,
                cachedNames: cachedNames,
                customNames: customNames)
            return "\(name): \(choice.name)"
        }
        return Config.friendlyName(
            for: step.deviceID,
            productName: engine?.devices[step.deviceID]?.name,
            cachedNames: cachedNames,
            customNames: customNames)
    }

    /// A click that cannot run names its blocker instead of doing nothing.
    private func showBlocker(_ message: String) {
        if let presenter = blockerPresenter {
            presenter(message)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Cannot switch"
        alert.informativeText = message
        alert.runModal()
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
                Self.notificationLog.notice(
                    "Notification authorization status: \(settings.authorizationStatus.rawValue, privacy: .public)")
                if let item = self.notificationsItem {
                    self.configureNotificationsItem(item, status: settings.authorizationStatus)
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
                let title = Config.friendlyName(
                    for: id,
                    productName: engine?.devices[id]?.name ?? name,
                    cachedNames: config?.cachedProductNames ?? [:],
                    customNames: config?.deviceNames ?? [:])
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

    private func rememberProductNames(_ devices: [DeskDevice]) {
        guard var current = config else { return }
        var changed = false
        for device in devices {
            let trimmed = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !Config.isRawDeviceKey(trimmed),
                  !Config.isGenericDeviceName(trimmed) else { continue }
            if current.cachedProductNames[device.id] != trimmed {
                current.cachedProductNames[device.id] = trimmed
                changed = true
            }
        }
        guard changed else { return }
        if configError == nil {
            if (try? ConfigLoader.save(current)) != nil {
                config = current
            }
        } else {
            // First-run in-memory config: keep cached names in memory until saved.
            config = current
        }
    }

    @objc private func openSettings() {
        let profiles = config?.profiles ?? []
        let controls = cachedControls
        let devices = engine.map { Array($0.devices.values) } ?? []
        let customNames = config?.deviceNames ?? [:]
        let cachedNames = config?.cachedProductNames ?? [:]
        SettingsWindowController.show(
            profiles: profiles,
            controls: controls,
            devices: devices,
            customNames: customNames,
            cachedNames: cachedNames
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
        audioController?.refresh()
        rebuildMenu()
    }

    func rebuildMenu() {
        menu.removeAllItems()
        let customNames = config?.deviceNames ?? [:]
        let cachedNames = config?.cachedProductNames ?? [:]

        if let missing = engine?.confirmedMissingEntries, !missing.isEmpty {
            for item in Self.disconnectedHeaderItems(
                for: missing, customNames: customNames, cachedNames: cachedNames) {
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        // 1. Profiles, first — before status and the last report. Titles read
        // "Switch to <system>"; an unresolved profile stays clickable so the
        // click can name its blocker, while the command gate still disables
        // it while busy or away.
        let blockers = commandBlockers()
        if let profiles = config?.profiles, configError == nil, !profiles.isEmpty {
            for profile in profiles {
                menu.addItem(Self.switchItem(
                    for: profile,
                    blockers: blockers,
                    controls: cachedControls,
                    customNames: customNames,
                    cachedNames: cachedNames,
                    target: self))
            }
        } else if configError == nil {
            let item = NSMenuItem(title: "No profiles yet — open Settings", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // A profile that switches a mouse needs Input Monitoring; without it
        // the channel probe finds nothing and preflight stops the whole run.
        // Display-only profiles never see this row.
        if Self.needsInputMonitoringWarning(profiles: config?.profiles ?? [], access: inputMonitoringAccessProvider()) {
            let item = NSMenuItem(
                title: "Mouse switching: check Input Monitoring…",
                action: #selector(showInputMonitoringHelp),
                keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        // 2. Every scannable control grouped under one "Monitors & Mice"
        // menu, immediately below the switches.
        menu.addItem(.separator())
        let monitors = cachedControls.filter { $0.kind == .displayInput }
        let logitechs = cachedControls.filter { $0.kind == .logitechChannel }
        if let controls = Self.controlsMenu(
            monitors: monitors,
            logitechs: logitechs,
            blockers: blockers,
            customNames: customNames,
            cachedNames: cachedNames,
            target: self) {
            menu.addItem(controls)
        } else if configError == nil {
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
            let sorted = engine.devices.values.sorted { left, right in
                let leftName = Config.friendlyName(
                    for: left.id, productName: left.name, cachedNames: cachedNames, customNames: customNames)
                let rightName = Config.friendlyName(
                    for: right.id, productName: right.name, cachedNames: cachedNames, customNames: customNames)
                if leftName != rightName { return leftName < rightName }
                return left.id < right.id
            }
            for device in sorted {
                let label = Config.friendlyName(
                    for: device.id, productName: device.name, cachedNames: cachedNames, customNames: customNames)
                let present = engine.presentIDs.contains(device.id)
                let title = present ? label : "\(label) (missing)"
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
                item.toolTip = "Alert when \(label) goes missing"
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
        configureNotificationsItem(notificationItem, status: notificationStatus)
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

        menu.addItem(Self.displaySleepMenu(isEnabled: canWritePower, target: self))
        menu.addItem(Self.remoteAutomationMenu(
            state: serveState,
            error: serveError,
            busy: serveBusy,
            listening: automationListener?.ready == true,
            optedIn: UserDefaults.standard.bool(forKey: Self.automationEnabled),
            target: self))

        menu.addItem(.separator())

        let activeSpeaker = Self.activeSpeakerMenuItem(state: audioState, target: self)
        activeSpeakerItem = activeSpeaker
        menu.addItem(activeSpeaker)
        let volumeItems = Self.volumeMenuItems(
            state: audioState,
            onVolume: { [weak self] percent, uid in
                self?.audioController?.requestVolume(percent: percent, forSpeakerUID: uid) ?? 0
            },
            onMute: { [weak self] uid in
                self?.audioController?.toggleMute(forSpeakerUID: uid)
            })
        volumeNoteItem = volumeItems.count > 1 ? volumeItems[1] : nil
        for item in volumeItems { menu.addItem(item) }
        volumeMenuView = volumeItems.first?.view as? VolumeSliderMenuView

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit SwitchWatch",
            action: #selector(quit),
            keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu item construction

    /// System-wide display sleep actions; no per-monitor power commands.
    static func displaySleepMenu(isEnabled: Bool, target: AnyObject?) -> NSMenuItem {
        let item = NSMenuItem(title: "Display Sleep", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for (title, action) in [("Sleep Displays", PowerAutomationAction.off), ("Wake Displays", .on)] {
            let row = NSMenuItem(title: title, action: #selector(AppController.manualPower(_:)), keyEquivalent: "")
            row.representedObject = action
            row.target = target
            row.isEnabled = isEnabled
            submenu.addItem(row)
        }
        item.submenu = submenu
        return item
    }

    /// "Remote Automation" submenu: opt-in Serve controls, status and the
    /// endpoint/token copy actions. No Shortcuts setup lives in the app.
    static func remoteAutomationMenu(
        state: TailscaleServeState?,
        error: String?,
        busy: Bool,
        listening: Bool,
        optedIn: Bool = false,
        target: AnyObject?
    ) -> NSMenuItem {
        let item = NSMenuItem(title: "Remote Automation", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let running: Bool
        let statusText: String
        switch state {
        case nil: running = false; statusText = busy ? "Serve: checking…" : "Serve: unknown"
        case .stopped?: running = false; statusText = "Serve: Off"
        case .running(let endpoint)?: running = true; statusText = listening ? "Serve: On — \(endpoint)" : "Serve mapped, listener off"
        case .conflict(let detail)?: running = false; statusText = "Serve: \(detail)"
        }
        var rows: [(String, Selector?, Bool)] = [(busy ? "Serve: working…" : statusText, nil, false)]
        if let error { rows.append(("Error: \(error)", nil, false)) }
        rows += [
            ("Start Serve", #selector(startServe), !busy && !listening),
            ("Stop Serve", #selector(stopServe), listening || (!busy && (running || optedIn))),
            ("Refresh Status", #selector(refreshServe), !busy),
            ("Copy Endpoint URL", #selector(copyServeEndpoint), running && listening && !busy),
            ("Copy Bearer Token", #selector(copyAutomationToken), true),
            ("Regenerate Token…", #selector(regenerateToken), !listening && !busy),
        ]
        for (title, action, enabled) in rows {
            let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
            row.target = target
            row.isEnabled = enabled
            row.toolTip = action == nil ? title : nil
            submenu.addItem(row)
        }
        item.submenu = submenu
        return item
    }

    /// The "Switch to <system>" item. The command gate disables it while a
    /// command runs; an unresolved step does not, because the click must be
    /// able to show the blocker.
    static func switchItem(
        for profile: SwitchProfile,
        blockers: [String],
        controls: [DeviceControl],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        target: AnyObject?
    ) -> NSMenuItem {
        let title = profile.system.lowercased().hasPrefix("switch to ")
            ? profile.system
            : "Switch to \(profile.system)"
        let item = NSMenuItem(
            title: title,
            action: #selector(AppController.runProfile(_:)),
            keyEquivalent: "")
        item.target = target
        item.representedObject = profile.id.uuidString
        item.isEnabled = blockers.isEmpty
        item.toolTip = unresolvedBlocker(
            profile, controls: controls, customNames: customNames, cachedNames: cachedNames)
            ?? (blockers.isEmpty ? nil : blockers.joined(separator: "; "))
        return item
    }

    /// The concise reason a profile cannot run, or nil when every step has a
    /// value. Clicking such a profile presents this and writes nothing.
    static func unresolvedBlocker(
        _ profile: SwitchProfile,
        controls: [DeviceControl] = [],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:]
    ) -> String? {
        guard let step = profile.steps.first(where: { $0.value == nil }) else { return nil }
        let matched = controls.first {
            $0.device.id == step.deviceID && $0.kind == step.kind
        }
        let target = Config.friendlyName(
            for: step.deviceID,
            productName: matched?.device.name,
            cachedNames: cachedNames,
            customNames: customNames)
        let choice = step.kind == .displayInput ? "an input" : "a channel"
        return "Choose \(choice) for \(target) in Settings, then switch to \(profile.system). Nothing was written."
    }

    /// Presents the blocker when a step is unresolved. A non-nil result means
    /// the click must stop before any scan or write.
    @discardableResult
    static func profileBlocker(
        _ profile: SwitchProfile,
        controls: [DeviceControl],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        present: (String) -> Void
    ) -> String? {
        guard let message = unresolvedBlocker(
            profile, controls: controls, customNames: customNames, cachedNames: cachedNames) else {
            return nil
        }
        present(message)
        return message
    }

    /// Every detected monitor and Logitech control under one submenu. Nil
    /// when no control was discovered.
    static func controlsMenu(
        monitors: [DeviceControl],
        logitechs: [DeviceControl],
        blockers: [String],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        target: AnyObject?
    ) -> NSMenuItem? {
        guard !monitors.isEmpty || !logitechs.isEmpty else { return nil }
        let item = NSMenuItem(title: "Monitors & Mice", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let orderedMonitors = customNames.isEmpty ? monitors : monitors.sorted { left, right in
            let leftName = Config.friendlyName(
                for: left.device.id, productName: left.device.name,
                cachedNames: cachedNames, customNames: customNames)
            let rightName = Config.friendlyName(
                for: right.device.id, productName: right.device.name,
                cachedNames: cachedNames, customNames: customNames)
            if leftName != rightName { return leftName < rightName }
            return left.device.id < right.device.id
        }
        let orderedLogitechs = customNames.isEmpty ? logitechs : logitechs.sorted { left, right in
            let leftName = Config.friendlyName(
                for: left.device.id, productName: left.device.name,
                cachedNames: cachedNames, customNames: customNames)
            let rightName = Config.friendlyName(
                for: right.device.id, productName: right.device.name,
                cachedNames: cachedNames, customNames: customNames)
            if leftName != rightName { return leftName < rightName }
            return left.device.id < right.device.id
        }
        for control in orderedMonitors + orderedLogitechs {
            submenu.addItem(controlItem(
                control, blockers: blockers, customNames: customNames,
                cachedNames: cachedNames, target: target))
        }
        item.submenu = submenu
        return item
    }

    static func controlItem(
        _ control: DeviceControl,
        blockers: [String],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        target: AnyObject?
    ) -> NSMenuItem {
        let title = Config.friendlyName(
            for: control.device.id, productName: control.device.name,
            cachedNames: cachedNames, customNames: customNames)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for choice in control.choices {
            let choiceItem = NSMenuItem(
                title: choice.name,
                action: #selector(AppController.runStep(_:)),
                keyEquivalent: "")
            choiceItem.target = target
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
        return item
    }

    static func activeSpeakerTitle(state: AudioControlState) -> String {
        state.active.map { "Active Speaker: \($0.label)" } ?? "Active Speaker"
    }

    static func populateActiveSpeakerSubmenu(_ submenu: NSMenu, state: AudioControlState, target: AnyObject?) {
        submenu.autoenablesItems = false
        if state.speakers.isEmpty {
            let empty = NSMenuItem(title: "No audio outputs detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for row in state.speakers {
                // Selectable even when its volume backend is unavailable.
                let child = NSMenuItem(
                    title: row.label,
                    action: #selector(AppController.selectSpeaker(_:)),
                    keyEquivalent: "")
                child.target = target
                child.representedObject = row.output.uid
                child.state = (row.output.uid == state.active?.output.uid) ? .on : .off
                submenu.addItem(child)
            }
        }
    }

    static func activeSpeakerMenuItem(state: AudioControlState, target: AnyObject?) -> NSMenuItem {
        let item = NSMenuItem(title: activeSpeakerTitle(state: state), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        populateActiveSpeakerSubmenu(submenu, state: state, target: target)
        item.submenu = submenu
        return item
    }

    static func volumeNoteText(state: AudioControlState) -> String? {
        if case .unavailable(let reason) = state.active?.backend { return reason }
        if let error = state.error, !error.isEmpty { return error }
        return nil
    }

    static func volumeMenuItems(
        state: AudioControlState,
        onVolume: @escaping (Int, String) -> UInt64,
        onMute: @escaping (String) -> Void
    ) -> [NSMenuItem] {
        let view = VolumeSliderMenuView(onVolume: onVolume, onMute: onMute)
        view.configure(state: state)
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.view = view
        // The note row always follows the slider so live updates never
        // insert/remove rows while the menu is open.
        let note = NSMenuItem(title: volumeNoteText(state: state) ?? "", action: nil, keyEquivalent: "")
        note.isEnabled = false
        note.toolTip = volumeNoteText(state: state)
        note.isHidden = volumeNoteText(state: state) == nil
        return [item, note]
    }

    func configureNotificationsItem(_ item: NSMenuItem, status: UNAuthorizationStatus) {
        item.target = nil
        item.action = nil
        item.isEnabled = false
        item.toolTip = nil
        switch status {
        case .authorized, .provisional, .ephemeral:
            item.title = "Notifications: On"
            item.toolTip = "Open Notifications settings for SwitchWatch"
            item.target = self
            item.action = #selector(openNotificationSettings)
            item.isEnabled = true
        case .denied:
            item.title = "Notifications: Off…"
            item.toolTip = "Open Notifications settings for SwitchWatch"
            item.target = self
            item.action = #selector(openNotificationSettings)
            item.isEnabled = true
        case .notDetermined:
            item.title = "Enable Notifications…"
            item.target = self
            item.action = #selector(enableNotifications)
            item.isEnabled = true
        @unknown default:
            item.title = "Notifications: Unknown"
        }
    }

    /// The app-specific pane inside System Settings > Notifications.
    static func notificationSettingsURL(bundleID: String?) -> URL? {
        let id = bundleID ?? "io.github.switchwatch.SwitchWatch"
        return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")
    }

    @objc private func openNotificationSettings() {
        guard let url = Self.notificationSettingsURL(bundleID: Bundle.main.bundleIdentifier) else { return }
        NSWorkspace.shared.open(url)
    }

    /// The Input Monitoring pane in System Settings > Privacy & Security.
    static func inputMonitoringSettingsURL() -> URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    static let inputMonitoringHelpText =
        "Mouse switching needs Input Monitoring.\n\n"
        + "Enable SwitchWatch in Privacy & Security → Input Monitoring. "
        + "If it is already on, toggle it off and on, then quit and reopen SwitchWatch. "
        + "Ad-hoc rebuilds invalidate the old grant, so this also fixes a stale grant.\n\n"
        + "Then check Monitors & Mice → your mouse → Channel choices."

    /// True only when some profile switches a mouse channel and the running
    /// app lacks effective Input Monitoring access.
    static func needsInputMonitoringWarning(
        profiles: [SwitchProfile],
        access: InputMonitoringAccess
    ) -> Bool {
        access.needsAttention
            && profiles.contains { $0.steps.contains { $0.kind == .logitechChannel } }
    }

    @objc private func showInputMonitoringHelp() {
        // Unknown access may mean SwitchWatch isn't listed at all yet;
        // requesting access adds the entry and shows the system prompt.
        if inputMonitoringAccessProvider() == .unknown {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Mouse switching: check Input Monitoring"
        alert.informativeText = Self.inputMonitoringHelpText
        alert.addButton(withTitle: "Open Input Monitoring")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = Self.inputMonitoringSettingsURL() {
            NSWorkspace.shared.open(url)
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

    // MARK: - Status icon and alert header

    struct StatusBarPresentation {
        let image: NSImage?
        let isTemplate: Bool
        let title: String
        let description: String
    }

    static func disconnectedHeaderItems(
        for entries: [(id: String, name: String, since: Date)],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:],
        timeZone: TimeZone = .current
    ) -> [NSMenuItem] {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = timeZone
        let font = NSFont.systemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .semibold)
        return entries.map { entry in
            let label = Config.friendlyName(
                for: entry.id,
                productName: entry.name,
                cachedNames: cachedNames,
                customNames: customNames)
            let text = "⚠ Disconnected: \(label) (since \(formatter.string(from: entry.since)))"
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .foregroundColor: NSColor.systemRed,
                    .font: font,
                ])
            item.isEnabled = false
            return item
        }
    }

    static func bundledIcon(named baseName: String, isTemplate: Bool, description: String) -> NSImage? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Icons") else { return nil }
        let url1x = dir.appendingPathComponent("\(baseName)-18.png")
        let url2x = dir.appendingPathComponent("\(baseName)-18@2x.png")
        let image = NSImage(size: NSSize(width: 18, height: 18))
        var loaded = false
        for url in [url2x, url1x] {
            if let rep = NSImageRep(contentsOf: url) {
                rep.size = NSSize(width: 18, height: 18)
                image.addRepresentation(rep)
                loaded = true
            }
        }
        guard loaded else { return nil }
        image.isTemplate = isTemplate
        image.accessibilityDescription = description
        return image
    }

    /// Style B: colored red Eye Swap + '!' badge (`isTemplate = false`, no title)
    /// whenever any watched, unsuppressed device is confirmed missing; monochrome
    /// template Eye Swap (`isTemplate = true`) while monitoring normally.
    static func statusBarPresentation(
        state: MonitorIcon,
        missingCount: Int,
        configError: String?,
        iconLoader: (String, Bool, String) -> NSImage? = bundledIcon
    ) -> StatusBarPresentation {
        if missingCount > 0 {
            let desc = "SwitchWatch: device missing"
            let image = iconLoader("menu-alert-colored", false, desc)
                ?? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: desc)
            image?.isTemplate = false
            return StatusBarPresentation(image: image, isTemplate: false, title: "", description: desc)
        }
        if state == .monitoring,
           let icon = iconLoader("menu-normal", true, "SwitchWatch monitoring") {
            return StatusBarPresentation(
                image: icon, isTemplate: true, title: "", description: "SwitchWatch monitoring")
        }
        let symbol: String
        let description: String
        switch state {
        case .starting:
            symbol = "hourglass"
            description = "SwitchWatch starting"
        case .monitoring:
            symbol = "display"
            description = "SwitchWatch monitoring"
        case .missing:
            symbol = "exclamationmark.triangle.fill"
            description = "SwitchWatch: device missing"
        case .switching:
            symbol = "arrow.left.arrow.right"
            description = "SwitchWatch: switching"
        case .awaiting:
            symbol = "arrow.right.circle"
            description = "SwitchWatch: awaiting departure"
        case .away:
            symbol = "moon.fill"
            description = "SwitchWatch: away"
        case .scanError:
            symbol = "exclamationmark.circle"
            description = configError != nil
                ? "SwitchWatch: configuration error"
                : "SwitchWatch: scan failed"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        return StatusBarPresentation(image: image, isTemplate: true, title: "", description: description)
    }

    private func refreshUI() {
        guard let button = statusItem?.button else { return }
        let missingCount = engine?.confirmedMissingEntries.count ?? 0
        let state: MonitorIcon
        if configError != nil {
            state = .scanError
        } else {
            state = engine?.icon ?? .starting
        }
        let presentation = Self.statusBarPresentation(
            state: state, missingCount: missingCount, configError: configError)
        button.image = presentation.image
        button.image?.isTemplate = presentation.isTemplate
        button.imagePosition = .imageOnly
        button.title = presentation.title
        button.toolTip = presentation.description
    }
}

/// Bottom volume row: mute button + slider + readout, hosted in a menu item.
final class TrackingSlider: NSSlider {
    var onMouseDown: (() -> Void)?
    var onMouseUp: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
        onMouseUp?()
    }
}

final class VolumeSliderMenuView: NSView {
    let slider = TrackingSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let muteButton = NSButton()
    let readout = NSTextField(labelWithString: "—")
    private(set) var speakerUID: String?
    private var isDDC = false
    private var tracking = false
    private var dragDirty = false
    private var deferredState: AudioControlState?
    // Our last committed write; readbacks older than it must not move the thumb.
    private var awaiting: (generation: UInt64, uid: String)?
    private var shownPercent: Int?
    private let onVolume: (Int, String) -> UInt64
    private let onMute: (String) -> Void

    init(onVolume: @escaping (Int, String) -> UInt64, onMute: @escaping (String) -> Void) {
        self.onVolume = onVolume
        self.onMute = onMute
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        muteButton.isBordered = false
        muteButton.setAccessibilityLabel("Mute")
        slider.setAccessibilityLabel("Volume")
        muteButton.contentTintColor = .labelColor
        muteButton.target = self
        muteButton.action = #selector(muteClicked)
        muteButton.imageScaling = .scaleProportionallyDown
        addSubview(muteButton)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        addSubview(slider)
        readout.alignment = .right
        readout.font = .monospacedDigitSystemFont(ofSize: 0, weight: .regular)
        readout.textColor = .secondaryLabelColor
        addSubview(readout)
        slider.onMouseDown = { [weak self] in self?.beginTracking() }
        slider.onMouseUp = { [weak self] in self?.endTracking() }
    }

    /// Test/driving seam: simulate the full mouseDown…mouseUp gesture.
    func beginTracking() {
        tracking = true
        dragDirty = false
    }

    func endTracking() {
        tracking = false
        let dirty = dragDirty
        dragDirty = false
        let percent = Int(slider.doubleValue.rounded())
        if dirty, isDDC, let uid = speakerUID {
            let latest = deferredState?.active?.output.uid == uid ? deferredState?.level?.percent : shownPercent
            // Skip the I2C round-trip when releasing on the level the display already has.
            if awaiting != nil || percent != latest { awaiting = (onVolume(percent, uid), uid) }
        }
        if let pending = deferredState {
            deferredState = nil
            configure(state: pending)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = bounds.width
        muteButton.frame = NSRect(x: 14, y: 4, width: 22, height: 22)
        readout.frame = NSRect(x: width - 52, y: 7, width: 38, height: 16)
        slider.frame = NSRect(x: 14 + 22 + 6, y: 5, width: width - 52 - 42 - 6, height: 20)
    }

    func configure(state: AudioControlState) {
        // Mid-gesture (mouseDown…mouseUp): keep the bound UID and thumb; the
        // latest state is applied on mouse-up so a stale readback can't snap
        // the thumb back or rebind queued drag events to another speaker.
        if tracking { deferredState = state; return }
        speakerUID = state.active?.output.uid
        if let pending = awaiting, pending.uid != speakerUID || state.writeGeneration >= pending.generation {
            awaiting = nil
        }
        toolTip = nil
        guard let active = state.active else { setUnavailable(); return }
        if case .unavailable(let reason) = active.backend {
            isDDC = false
            toolTip = reason
            setUnavailable()
            return
        }
        if case .ddc = active.backend { isDDC = true } else { isDDC = false }
        slider.isEnabled = true
        muteButton.isEnabled = true
        guard let level = state.level else { setUnavailable(); return }
        guard awaiting == nil else { return }
        shownPercent = level.percent
        slider.doubleValue = Double(level.percent)
        updateReadout(percent: level.percent, muted: level.isMuted)
    }

    private func setUnavailable() {
        shownPercent = nil
        slider.isEnabled = false
        muteButton.isEnabled = false
        muteButton.setAccessibilityLabel("Mute")
        slider.doubleValue = 0
        readout.stringValue = "—"
        muteButton.image = applySymbol("speaker.slash.fill")
    }

    private func updateReadout(percent: Int, muted: Bool) {
        let effective = muted ? 0 : percent
        readout.stringValue = muted ? "Muted" : "\(effective)%"
        muteButton.setAccessibilityLabel(muted ? "Unmute" : "Mute")
        let name: String
        if muted || effective == 0 { name = "speaker.slash.fill" }
        else if effective < 50 { name = "speaker.wave.1.fill" }
        else { name = "speaker.wave.2.fill" }
        muteButton.image = applySymbol(name)
    }

    private func applySymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: name)?.withSymbolConfiguration(config)
    }

    @objc private func sliderChanged() {
        guard let uid = speakerUID else { return }
        let percent = Int(slider.doubleValue.rounded())
        updateReadout(percent: percent, muted: percent == 0)
        // DDC drags commit once on mouse-up; CoreAudio writes live.
        if tracking && isDDC { dragDirty = true; return }
        awaiting = (onVolume(percent, uid), uid)
    }

    @objc private func muteClicked() {
        guard let uid = speakerUID else { return }
        onMute(uid)
    }
}
