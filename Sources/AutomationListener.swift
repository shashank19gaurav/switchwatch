import Foundation
import Network

/// Network events and command admission run on main. The app runs hardware work off main.
final class AutomationListener {
    typealias Reply = (PowerAutomationResponse) -> Void
    private let listener: NWListener
    private let token: String
    private let responseTimeout: TimeInterval
    private let perform: (PowerAutomationRequest, @escaping Reply) -> Void
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    var port: UInt16? { listener.port?.rawValue }
    private(set) var ready = false
    private var stopped = false

    init(token: String, port: NWEndpoint.Port = .any, responseTimeout: TimeInterval = 45,
         perform: @escaping (PowerAutomationRequest, @escaping Reply) -> Void) throws {
        self.token = token
        self.responseTimeout = responseTimeout
        self.perform = perform
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        listener = try NWListener(using: parameters)
    }

    func start(onReady: @escaping (UInt16) -> Void, onFailure: @escaping (String) -> Void) {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard !self.ready, let port = self.listener.port else { return }
                self.ready = true
                onReady(port.rawValue)
            case .failed(let error), .waiting(let error):
                self.stop()
                onFailure("Listener failed: \(error.localizedDescription)")
            default: break
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopped = true
        ready = false
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard ready, connections.count < 16,
              case .hostPort(.ipv4(let address), _) = connection.endpoint, address == .loopback else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: .main)
        let state = ConnectionState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard !state.finished, self?.connections[id] != nil else { return }
            state.finished = true
            Self.reply(connection, .failure(408, "Request timed out."))
        }
        receive(connection, buffer: Data(), state: state)
    }

    private final class ConnectionState { var finished = false }

    private func receive(_ connection: NWConnection, buffer: Data, state: ConnectionState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: AutomationHTTP.maxRequestBytes) {
            [weak self, connection] content, _, isComplete, error in
            guard let self, self.ready, !state.finished else { return }
            var buffer = buffer
            if let content { buffer.append(content) }
            if error != nil {
                state.finished = true
                connection.cancel()
                return
            }
            let outcome = AutomationHTTP.parse(buffer, token: self.token)
            if case .needMore = outcome, !isComplete {
                self.receive(connection, buffer: buffer, state: state)
                return
            }
            state.finished = true
            switch outcome {
            case .needMore: Self.reply(connection, .failure(400, "Incomplete request."))
            case .reject(let status, let message): Self.reply(connection, .failure(status, message))
            case .request(let request):
                var replied = false
                let finish: Reply = { [weak self, weak connection] response in
                    guard !replied, self?.ready == true, let connection else { return }
                    replied = true
                    Self.reply(connection, response)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + self.responseTimeout) {
                    finish(.failure(504, "Result unknown. Check status before sending a new event."))
                }
                self.perform(request, finish)
            }
        }
    }

    private static func reply(_ connection: NWConnection, _ response: PowerAutomationResponse) {
        connection.send(content: AutomationHTTP.serialize(response), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}
