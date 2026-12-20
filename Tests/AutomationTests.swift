import AppKit
import Foundation

private let token = "secret-token-0123"

private func raw(
    _ method: String, _ path: String, auth: String? = "Bearer \(token)",
    headers: [String] = [], body: String = ""
) -> Data {
    var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1"]
    if let auth { lines.append("Authorization: \(auth)") }
    lines += headers
    if !body.isEmpty { lines.append("Content-Length: \(body.utf8.count)") }
    return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
}

private final class ServeFakeRunner: ProcessRunning {
    var calls: [[String]] = []
    var statuses: [String]
    var failArguments: [String]?
    init(statuses: [String]) { self.statuses = statuses }
    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        calls.append(arguments)
        if arguments == failArguments { return ProcessOutput(status: 1, stdout: "", stderr: "boom\n") }
        if arguments == TailscaleServeController.statusArguments {
            return ProcessOutput(status: 0, stdout: statuses.isEmpty ? "{}" : statuses.removeFirst(), stderr: "")
        }
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
}

private let host = "box.tail1.ts.net"
private func webStatus(port: Int, proxy: String) -> String {
    #"{"TCP":{"\#(port)":{"HTTPS":true}},"Web":{"\#(host):\#(port)":{"Handlers":{"/":{"Proxy":"\#(proxy)"}}}}}"#
}

func runAutomationTests() throws -> Int {
    let t = AppTestRunner("Automation")
    typealias P = AutomationHTTP.Parse

    let power = "/v1/monitors/power"
    let status = "/v1/monitors/status"
    let json = ["Content-Type: application/json"]
    func post(_ body: String) -> P { AutomationHTTP.parse(raw("POST", power, headers: json, body: body), token: token) }
    t.equal(post(#"{"action":"on"}"#), .request(.init(action: .on, cycle: nil)), "POST on")
    t.equal(post(#"{"action":"off","cycle":"leave-1"}"#), .request(.init(action: .off, cycle: "leave-1")), "POST off")
    t.equal(AutomationHTTP.parse(raw("GET", status), token: token), .request(.init(action: .status, cycle: nil)), "GET status")
    t.equal(AutomationHTTP.parse(raw("GET", power), token: token), P.reject(405, "Use POST for \(power)."), "GET power is 405")
    t.equal(AutomationHTTP.parse(raw("POST", status), token: token), P.reject(405, "Use GET for \(status)."), "POST status is 405")
    t.equal(AutomationHTTP.parse(raw("POST", power + "?x=1"), token: token), P.reject(404, "Unknown route."), "no queries")
    t.equal(AutomationHTTP.parse(raw("POST", "/run"), token: token), P.reject(404, "Unknown route."), "unknown path")

    // Auth comes before routing.
    let unauthorized = P.reject(401, "Missing or invalid bearer token.")
    t.equal(AutomationHTTP.parse(raw("POST", "/run", auth: nil), token: token), unauthorized, "no auth hides routes")
    t.equal(AutomationHTTP.parse(raw("POST", power, auth: "Bearer wrong"), token: token), unauthorized, "wrong token")
    t.equal(AutomationHTTP.parse(raw("POST", power, auth: "Bearer \(token)x"), token: token), unauthorized, "token prefix match is not enough")
    t.equal(AutomationHTTP.parse(raw("POST", power, auth: "Basic \(token)"), token: token), unauthorized, "non-bearer scheme")
    t.equal(AutomationHTTP.parse(raw("POST", power, auth: "Bearer "), token: ""), unauthorized, "empty configured token never matches")
    t.equal(AutomationHTTP.parse(raw("POST", power, headers: ["Authorization: Bearer \(token)"]), token: token),
            P.reject(400, "Duplicate authorization header."), "duplicate auth header")

    for invalid in [#"{"action":"off"}"#, #"{"action":"off","cycle":""}"#, #"{"action":"off","cycle":1}"#,
                    #"{"action":"on","cycle":false}"#, #"{"action":"off","cycle":"a b"}"#, #"{"action":"reboot"}"#,
                    #"{"action":"on","cmd":"other"}"#, #"{"action":"status"}"#, "[]", "{", "{}"] {
        if case .reject(400, _) = post(invalid) { t.ok(true, "reject invalid action or cycle") }
        else { t.ok(false, "unexpectedly accepted \(invalid)") }
    }
    t.equal(AutomationHTTP.parse(raw("POST", power, body: "{}"), token: token),
            P.reject(415, "Body must be application/json."), "body needs JSON content type")
    t.equal(AutomationHTTP.parse(raw("GET", status, headers: json, body: "{}"), token: token),
            P.reject(400, "Status takes no body."), "status with body")

    // Framing and bounds.
    let full = raw("POST", power, headers: json, body: #"{"action":"on"}"#)
    t.equal(AutomationHTTP.parse(full.prefix(20), token: token), P.needMore, "partial headers need more")
    t.equal(AutomationHTTP.parse(full.dropLast(3), token: token), P.needMore, "partial body needs more")
    t.equal(AutomationHTTP.parse(full + Data("GET".utf8), token: token),
            P.reject(400, "Unexpected bytes after body."), "pipelined bytes rejected")
    t.equal(AutomationHTTP.parse(Data(repeating: 0x41, count: AutomationHTTP.maxRequestBytes + 1), token: token),
            P.reject(413, "Request too large."), "oversized request")
    t.equal(AutomationHTTP.parse(raw("POST", power, headers: ["Content-Length: 9999"]), token: token),
            P.reject(413, "Body too large."), "oversized declared body")
    t.equal(AutomationHTTP.parse(raw("POST", power, headers: ["Content-Length: -1"]), token: token),
            P.reject(400, "Invalid Content-Length."), "negative length")
    t.equal(AutomationHTTP.parse(raw("POST", power, headers: ["Transfer-Encoding: chunked"]), token: token),
            P.reject(400, "Transfer-Encoding is not supported."), "chunked rejected")
    t.equal(AutomationHTTP.parse(raw("POST", power, headers: [" folded: x"]), token: token),
            P.reject(400, "Malformed header."), "folded header rejected")
    t.equal(AutomationHTTP.parse(Data("POST /v1/monitors/power HTTP/2\r\n\r\n".utf8), token: token),
            P.reject(400, "Malformed request."), "unsupported version")
    t.equal(AutomationHTTP.parse(Data("POST /v1/monitors/power HTTP/1.1\r\nX: caf\u{e9}\r\n\r\n".utf8), token: token),
            P.reject(400, "Malformed request."), "non-ASCII header")

    try checkPowerAutomation(t)
    try checkAutomationListener(t)
    t.ok(AutomationHTTP.constantTimeEqual("abc", "abc") && !AutomationHTTP.constantTimeEqual("abc", "abd")
         && !AutomationHTTP.constantTimeEqual("abc", "abcd"), "constant-time compare")
    if let generated = try? AutomationToken.generate() {
        t.ok(generated.count == 64 && generated.allSatisfy(\.isHexDigit), "generated token is 64 hex chars")
    } else {
        t.ok(false, "token generation")
    }

    // Tailscale Serve: fixed arguments.
    let exe = URL(fileURLWithPath: "/fake/tailscale")
    let target = "http://127.0.0.1:47863"
    let fakeCLI = TailscaleServeController(executable: URL(fileURLWithPath: "/usr/bin/true"))
    let process = try fakeCLI.start(port: 47863) { _ in }
    t.equal(process.arguments, ["serve", "--https=8443", target], "foreground only, no configuration overwrite")
    t.equal(TailscaleServeController.statusArguments, ["serve", "status", "--json"], "status arguments")
    t.equal(TailscaleServeController.locate { $0 == "/usr/local/bin/tailscale" }?.path, "/usr/local/bin/tailscale", "locate falls through candidates")
    t.ok(TailscaleServeController.locate { _ in false } == nil, "locate finds nothing")

    // Status parsing.
    t.equal(try TailscaleServeController.parseStatus("{}", target: target), .stopped, "empty config is stopped")
    t.ok((try? TailscaleServeController.parseStatus("", target: target)) == nil, "blank status is not permission to publish")
    for config in [#"{"AllowFunnel":{"box.ts.net:8443":true}}"#,
                   #"{"Foreground":{"abc":{"TCP":{"8443":{"HTTPS":true}}}}}"#,
                   webStatus(port: 8443, proxy: target).replacingOccurrences(of: "HTTPS", with: "HTTP")] {
        let fake = ServeFakeRunner(statuses: [config])
        let serve = TailscaleServeController(executable: exe, runner: fake)
        if case .conflict = try serve.status() { t.equal(fake.calls.count, 1, "inspect only when port is occupied") }
        else { t.ok(false, "occupied port must be a conflict") }
    }
    t.equal(try TailscaleServeController.parseStatus(webStatus(port: 443, proxy: "http://127.0.0.1:3000"), target: target),
            .stopped, "other ports are not ours")
    t.equal(try TailscaleServeController.parseStatus(webStatus(port: 8443, proxy: target), target: target),
            .running(endpoint: "https://\(host):8443"), "our mapping is running")
    if case .conflict? = try? TailscaleServeController.parseStatus(webStatus(port: 8443, proxy: "http://127.0.0.1:9"), target: target) {
        t.ok(true, "foreign mapping on our port is a conflict")
    } else { t.ok(false, "foreign mapping on our port is a conflict") }
    if case .conflict? = try? TailscaleServeController.parseStatus(#"{"TCP":{"8443":{"TCPForward":"127.0.0.1:22"}}}"#, target: target) {
        t.ok(true, "TCP forward on our port is a conflict")
    } else { t.ok(false, "TCP forward on our port is a conflict") }
    t.ok((try? TailscaleServeController.parseStatus("not json", target: target)) == nil, "garbage status throws")

    // Lifecycle.
    let running = webStatus(port: 8443, proxy: target)
    let foreground = #"{"TCP":{"443":{"HTTPS":true},"9443":{"HTTPS":true}},"Foreground":{"session":\#(running)}}"#
    let runner = ServeFakeRunner(statuses: [foreground, foreground])
    let controller = TailscaleServeController(executable: exe, runner: runner)
    if case .conflict = try controller.status() { t.ok(true, "pre-existing sessions are not adopted") }
    else { t.ok(false, "pre-existing sessions are not ours") }
    t.equal(try controller.status(port: 47863), .running(endpoint: "https://\(host):8443"), "verify the foreground endpoint")
    runner.failArguments = TailscaleServeController.statusArguments
    do {
        _ = try controller.status()
        t.ok(false, "CLI failure surfaces stderr")
    } catch {
        t.equal(error as? TailscaleServeError, .commandFailed("boom"), "CLI failure surfaces stderr")
    }

    do {
        _ = try TailscaleServeController(executable: nil, runner: ServeFakeRunner(statuses: [])).status()
        t.ok(false, "missing CLI reported")
    } catch {
        t.equal(error as? TailscaleServeError, .notInstalled, "missing CLI reported")
    }

    // Menu.
    let displaySleep = AppController.displaySleepMenu(isEnabled: true, target: nil)
    let displaySleepRows = displaySleep.submenu?.items ?? []
    t.equal(displaySleep.title, "Display Sleep", "display sleep menu title")
    t.equal(displaySleepRows.map(\.title), ["Sleep Displays", "Wake Displays"], "display sleep action labels")
    t.ok(displaySleepRows.count == 2 && displaySleepRows.allSatisfy(\.isEnabled),
         "display sleep actions enabled")
    let disabledDisplaySleepRows = AppController.displaySleepMenu(isEnabled: false, target: nil).submenu?.items ?? []
    t.ok(disabledDisplaySleepRows.count == 2 && disabledDisplaySleepRows.allSatisfy { !$0.isEnabled },
         "display sleep actions respect admission")

    func rows(_ state: TailscaleServeState?, busy: Bool = false) -> [String: Bool] {
        let listening: Bool
        if case .running = state { listening = true } else { listening = false }
        let menu = AppController.remoteAutomationMenu(state: state, error: nil, busy: busy, listening: listening, target: nil).submenu!
        return Dictionary(uniqueKeysWithValues: menu.items.map { ($0.title, $0.isEnabled) })
    }
    let off = rows(.stopped)
    t.ok(off["Start Serve"] == true && off["Stop Serve"] == false && off["Copy Endpoint URL"] == false, "menu when off")
    let on = rows(.running(endpoint: "https://\(host):8443"))
    t.ok(on["Start Serve"] == false && on["Stop Serve"] == true && on["Copy Endpoint URL"] == true
         && on["Serve: On — https://\(host):8443"] == false, "menu when on")
    let working = rows(.stopped, busy: true)
    t.ok(working["Start Serve"] == false && working["Serve: working…"] != nil, "menu while busy")

    return t.finish()
}
