import Foundation
import Network

func checkAutomationListener(_ t: AppTestRunner) throws {
    func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    let stateURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: stateURL) }
    let state = DisplaySleepFakeState(.on)
    let runner = DisplaySleepFakeRunner()
    runner.handler = { _, arguments, _ in
        if arguments == ["displaysleepnow"] { state.current = .off }
        if arguments == ["-u", "-t", "1"] { state.current = .on }
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    let coordinator = makeDisplaySleepCoordinator(runner: runner, state: state, url: stateURL)
    let token = try AutomationToken.generate()
    let listener = try AutomationListener(token: token, responseTimeout: 0.25) { request, reply in
        if request.cycle != "stall" { reply(coordinator.perform(request)) }
    }
    defer { listener.stop() }
    var port: UInt16?
    var error: String?
    listener.start(onReady: { port = $0 }, onFailure: { error = $0 })
    wait { port != nil || error != nil }
    guard let port, let bound = NWEndpoint.Port(rawValue: port) else {
        t.ok(false, error ?? "no loopback port")
        return
    }
    let other = try AutomationListener(token: token, port: bound) { _, _ in }
    defer { other.stop() }
    other.start(onReady: { _ in t.ok(false, "must not share an occupied listener port") }, onFailure: { error = $0 })
    wait { error != nil || other.ready }
    t.ok(error != nil && !other.ready, "occupied port prevents publication")

    let session = URLSession(configuration: .ephemeral, delegate: nil, delegateQueue: .main)
    defer { session.invalidateAndCancel() }
    final class Reply { var status: Int?; var body = "" }
    func send(_ body: String? = nil, authorized: Bool = true) -> Reply {
        let path = body == nil ? "status" : "power"
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/monitors/\(path)")!, timeoutInterval: 2)
        if authorized { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let reply = Reply()
        session.dataTask(with: request) { data, response, _ in
            reply.body = String(decoding: data ?? Data(), as: UTF8.self)
            reply.status = (response as? HTTPURLResponse)?.statusCode ?? -1
        }.resume()
        wait { reply.status != nil }
        return reply
    }
    let off = #"{"action":"off","cycle":"night"}"#
    t.equal(send(off, authorized: false).status, 401, "authentication required before real socket writes")
    t.equal(send(#"{"action":"off","cycle":"stall"}"#).status, 504, "stalled hardware request times out")
    t.ok(send().body.contains(#""state":"on""#), "status reaches coordinator")
    t.ok(send(off).body.contains(#""state":"off""#), "power-off reaches coordinator")
    state.current = .on
    t.ok(send(off).body.contains("skipped-duplicate"), "socket retry respects manual wake")
    state.current = .off
    t.ok(send(#"{"action":"on"}"#).body.contains(#""state":"on""#), "power-on reaches coordinator")
    t.equal(runner.calls.map(\.arguments), [["displaysleepnow"], ["-u", "-t", "1"]], "one write per event")
    listener.stop()
    t.equal(send().status, -1, "stopped listener no longer accepts requests")
}
