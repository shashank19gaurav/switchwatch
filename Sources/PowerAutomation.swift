import Foundation
import Security

enum PowerAutomationAction: String, Codable {
    case on, off, status
}

struct PowerAutomationRequest: Equatable {
    let action: PowerAutomationAction
    let cycle: String?
}

struct PowerMonitorResult: Codable, Equatable {
    enum Outcome: String, Codable {
        case confirmed, failed, unverified
        case sentUnverified = "sent-unverified"
        case skipped = "skipped-duplicate"
    }
    let deviceID: String
    let name: String
    let outcome: Outcome
    let state: DisplayPowerState?
    let message: String
}

struct PowerAutomationResponse: Encodable {
    let ok: Bool
    let action: PowerAutomationAction?
    let message: String
    var results: [PowerMonitorResult] = []
    var httpStatus: Int = 200

    private enum CodingKeys: String, CodingKey { case ok, action, message, results }

    static func failure(_ status: Int, _ message: String, action: PowerAutomationAction? = nil) -> Self {
        Self(ok: false, action: action, message: message, httpStatus: status)
    }
}

/// Runs on the same serial hardware queue as profiles and manual switches.
struct PowerAutomationCoordinator {
    private struct Event: Codable {
        let key: String
        var outcomes: [String: PowerMonitorResult.Outcome]
    }

    private struct History: Codable {
        var events: [Event] = []
    }

    var displaySleep = DisplaySleep()
    var stateURL = ConfigLoader.defaultURL.deletingLastPathComponent().appendingPathComponent("automation-state.json")

    private func history() throws -> History {
        do {
            return try JSONDecoder().decode(History.self, from: Data(contentsOf: stateURL))
        } catch CocoaError.fileReadNoSuchFile {
            return History()
        }
    }

    private func save(_ history: History) throws {
        try FileManager.default.createDirectory(
            at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(history).write(to: stateURL, options: .atomic)
    }

    func perform(_ request: PowerAutomationRequest) -> PowerAutomationResponse {
        let action = request.action
        guard action != .off || request.cycle?.isEmpty == false else {
            return .failure(400, "Display sleep requires a cycle identifier.", action: action)
        }
        var history: History
        do {
            history = action == .status ? History() : try self.history()
        } catch {
            return .failure(503, "Cannot read automation history.", action: action)
        }
        let event: String? = action == .status ? nil : request.cycle.map { action.rawValue + ":" + $0 }
        if let event, let previous = history.events.first(where: { $0.key == event }) {
            let current = displaySleep.readState()
            let prior = previous.outcomes[DisplaySleep.deviceID]
            let outcome: PowerMonitorResult.Outcome
            let message: String
            if let prior, prior == .confirmed {
                outcome = current == .unknown ? .unverified : .skipped
                message = current == .unknown
                    ? "Current Mac display state is unknown. No retry sent."
                    : "Already handled. Mac display state left unchanged."
            } else if let prior {
                outcome = prior
                message = "Earlier result not confirmed. No retry sent."
            } else {
                // Legacy per-monitor outcomes are not evidence for this aggregate.
                outcome = .unverified
                message = "Earlier event has no Mac-wide result. No retry sent."
            }
            let result = PowerMonitorResult(
                deviceID: DisplaySleep.deviceID, name: DisplaySleep.displayName,
                outcome: outcome, state: current, message: message)
            return .init(ok: outcome == .skipped, action: action,
                         message: "Duplicate event. No command sent.", results: [result])
        }

        if let event {
            // Reserve before writing. A timeout or crash must not permit a retry.
            let reservation = Event(key: event, outcomes: [DisplaySleep.deviceID: .unverified])
            history.events = Array(history.events.suffix(255)) + [reservation]
            do {
                try save(history)
            } catch {
                return .failure(503, "Cannot save automation history. No command sent.", action: action)
            }
        }

        let result = displaySleep.perform(action)
        if event != nil {
            history.events[history.events.count - 1].outcomes[DisplaySleep.deviceID] = result.outcome
            do {
                try save(history)
            } catch {
                return .init(ok: false, action: action, message: "Could not save event outcomes.",
                             results: [result], httpStatus: 500)
            }
        }
        let ok = result.outcome == .confirmed
        return PowerAutomationResponse(
            ok: ok, action: action, message: ok ? "Confirmed." : "Check Mac displays.", results: [result])
    }
}

// MARK: - HTTP

enum AutomationHTTP {
    static let maxRequestBytes = 8192
    static let maxBodyBytes = 256

    enum Parse: Equatable {
        case needMore
        case request(PowerAutomationRequest)
        case reject(Int, String)
    }

    static func parse(_ data: Data, token: String) -> Parse {
        if data.count > maxRequestBytes { return .reject(413, "Request too large.") }
        let terminator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: terminator) else { return .needMore }
        let headerBytes = data[data.startIndex..<headerEnd.lowerBound]
        guard headerBytes.allSatisfy({ $0 == 0x0d || $0 == 0x0a || $0 == 0x09 || (0x20...0x7e).contains($0) }),
              let head = String(data: headerBytes, encoding: .ascii) else {
            return .reject(400, "Malformed request.")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3,
              requestLine[2] == "HTTP/1.1" || requestLine[2] == "HTTP/1.0" else {
            return .reject(400, "Malformed request.")
        }
        let method = String(requestLine[0])
        let path = String(requestLine[1])
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else {
                return .reject(400, "Malformed header.")
            }
            let name = line[..<colon].lowercased()
            guard !name.contains(" "), !name.contains("\t") else { return .reject(400, "Malformed header.") }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if ["authorization", "content-length", "content-type"].contains(name), headers[name] != nil {
                return .reject(400, "Duplicate \(name) header.")
            }
            headers[name] = value
        }
        if headers["transfer-encoding"] != nil { return .reject(400, "Transfer-Encoding is not supported.") }
        guard let auth = headers["authorization"], auth.hasPrefix("Bearer "),
              !token.isEmpty, constantTimeEqual(String(auth.dropFirst(7)), token) else {
            return .reject(401, "Missing or invalid bearer token.")
        }
        let status = path == "/v1/monitors/status"
        guard status || path == "/v1/monitors/power" else { return .reject(404, "Unknown route.") }
        let expected = status ? "GET" : "POST"
        guard method == expected else { return .reject(405, "Use \(expected) for \(path).") }
        var length = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 4, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let parsed = Int(raw) else { return .reject(400, "Invalid Content-Length.") }
            length = parsed
        }
        if length > maxBodyBytes { return .reject(413, "Body too large.") }
        let body = data[headerEnd.upperBound...]
        if body.count < length { return .needMore }
        if body.count > length { return .reject(400, "Unexpected bytes after body.") }
        if status {
            guard length == 0 else { return .reject(400, "Status takes no body.") }
            return .request(.init(action: .status, cycle: nil))
        }
        guard headers["content-type"]?.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else {
            return .reject(415, "Body must be application/json.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: String],
              Set(object.keys).isSubset(of: ["action", "cycle"]),
              let raw = object["action"], let action = PowerAutomationAction(rawValue: raw), action != .status else {
            return .reject(400, "Expected action on or off and an optional cycle string.")
        }
        let cycle = object["cycle"]
        if let cycle {
            guard (1...128).contains(cycle.utf8.count), cycle.utf8.allSatisfy({ (33...126).contains($0) }) else {
                return .reject(400, "Use 1 to 128 printable ASCII characters without spaces for cycle.")
            }
        }
        guard action != .off || cycle != nil else { return .reject(400, "Display sleep requires a cycle identifier.") }
        return .request(.init(action: action, cycle: cycle))
    }

    static func serialize(_ response: PowerAutomationResponse) -> Data {
        let body = (try? JSONEncoder().encode(response)) ?? Data("{\"ok\":false}".utf8)
        var head = "HTTP/1.1 \(response.httpStatus) \(reason(response.httpStatus))\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
        if response.httpStatus == 401 { head += "WWW-Authenticate: Bearer\r\n" }
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return status < 500 ? "Bad Request" : "Internal Server Error"
        }
    }

    static func constantTimeEqual(_ left: String, _ right: String) -> Bool {
        let a = Array(left.utf8), b = Array(right.utf8)
        var diff = UInt8(a.count == b.count ? 0 : 1)
        for index in 0..<max(a.count, b.count) {
            diff |= (index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0)
        }
        return diff == 0
    }
}

// MARK: - Bearer token

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return "Keychain: \(detail)"
    }
}

enum AutomationToken {
    private static let service = "io.github.switchwatch.SwitchWatch.automation"
    private static let account = "bearer-token"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func regenerate() throws {
        let update = [kSecValueData as String: Data(try generate().utf8)]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound { _ = try loadOrCreate() }
        else if status != errSecSuccess { throw KeychainError(status: status) }
    }

    static func loadOrCreate() throws -> String {
        var query = Self.query
        var item: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let token = String(data: data, encoding: .utf8), !token.isEmpty { return token }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        let token = try generate()
        query[kSecValueData as String] = Data(token.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(query as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return token
    }

    static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
