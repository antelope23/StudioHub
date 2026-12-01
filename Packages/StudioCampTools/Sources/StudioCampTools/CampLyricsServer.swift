import Foundation
import Network

struct CampLyricsNetworkConfiguration: Sendable {
    let host: String
    var interfaceType: NWInterface.InterfaceType? = nil
    var advertisesBonjour = true
}

/// Both listeners and their connection callbacks run on the main queue.
@MainActor final class CampLyricsServer {
    enum ShareEvent {
        case waiting
        case ready(URL)
        case failed(any Error)
    }

    private struct Listeners: Sendable {
        let id = UUID()
        let token: String
        let host: String
        let http: NWListener
        let webSocket: NWListener
        let page: String

        var path: String { "/\(token)" }
    }

    private struct HTTPClient: Sendable {
        let connection: NWConnection
        var request = Data()
    }

    private struct SocketPeer: Sendable {
        let connection: NWConnection
        var ready = false
        var sending = false
        var needsUpdate = false
    }

    private var listeners: Listeners?
    private var didShareURL = false
    private var httpClients: [UUID: HTTPClient] = [:]
    private var socketPeers: [UUID: SocketPeer] = [:]
    private var payload: Data?
    var onShare: ((ShareEvent) -> Void)?
    var onEdit: ((CampLyricsEdit) -> CampLyricsUpdate?)?

    var isRunning: Bool { listeners != nil }

    func start(using configuration: CampLyricsNetworkConfiguration) throws {
        guard listeners == nil else { return }
        let page = try TeleprompterHTTP.loadPage()
        let token = UUID().uuidString.lowercased()
        let subprotocol = "studiohub-\(token)"
        let webSocketOptions = NWProtocolWebSocket.Options()
        webSocketOptions.autoReplyPing = true
        webSocketOptions.maximumMessageSize = TeleprompterHTTP.maximumEditMessageSize
        webSocketOptions.setClientRequestHandler(.main) { protocols, _ in
            guard protocols.contains(subprotocol) else { return .init(status: .reject, subprotocol: nil) }
            return .init(status: .accept, subprotocol: subprotocol)
        }

        let socketParameters = parameters(for: configuration)
        socketParameters.defaultProtocolStack.applicationProtocols.insert(webSocketOptions, at: 0)
        let webSocket = try NWListener(using: socketParameters)
        // A separate TCP listener serves the HTML before Safari opens a WebSocket.
        let http = try NWListener(using: parameters(for: configuration))
        if configuration.advertisesBonjour {
            http.service = NWListener.Service(name: "StudioHub Lyrics", type: CampLyricsSession.bonjourServiceType)
        }

        let run = Listeners(token: token, host: configuration.host, http: http, webSocket: webSocket, page: page)
        listeners = run
        let runID = run.id
        let stateChanged: @Sendable (NWListener.State) -> Void = { [weak self] state in
            MainActor.assumeIsolated { self?.listenerChanged(state, in: runID) }
        }
        http.stateUpdateHandler = stateChanged
        webSocket.stateUpdateHandler = stateChanged
        http.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.listeners?.id == runID else { connection.cancel(); return }
                self.acceptHTTP(connection)
            }
        }
        webSocket.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.listeners?.id == runID else { connection.cancel(); return }
                self.acceptWebSocket(connection)
            }
        }
        http.start(queue: .main)
        webSocket.start(queue: .main)
    }

    func stop() {
        let running = listeners
        listeners = nil
        didShareURL = false
        running?.http.cancel()
        running?.webSocket.cancel()
        for client in httpClients.values { client.connection.cancel() }
        for peer in socketPeers.values { peer.connection.cancel() }
        httpClients.removeAll()
        socketPeers.removeAll()
    }

    deinit {
        listeners?.http.cancel()
        listeners?.webSocket.cancel()
        for client in httpClients.values { client.connection.cancel() }
        for peer in socketPeers.values { peer.connection.cancel() }
    }

    func publish(_ snapshot: CampLyricsSnapshot) {
        guard let encoded = try? JSONEncoder().encode(CampLyricsUpdate(snapshot: snapshot)) else { return }
        payload = encoded
        for id in socketPeers.keys { sendSnapshot(to: id) }
    }

    private func parameters(for configuration: CampLyricsNetworkConfiguration) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.acceptLocalOnly = true
        if let interfaceType = configuration.interfaceType { parameters.requiredInterfaceType = interfaceType }
        return parameters
    }

    private func listenerChanged(_ state: NWListener.State, in runID: UUID) {
        guard let run = listeners, run.id == runID else { return }
        switch state {
        case .ready:
            guard !didShareURL, run.http.state == .ready, run.webSocket.state == .ready,
                  let httpPort = run.http.port, run.webSocket.port != nil else { return }
            var url = URLComponents()
            url.scheme = "http"
            url.host = run.host
            url.port = Int(httpPort.rawValue)
            url.path = run.path
            guard let link = url.url else {
                stop()
                onShare?(.failed(CampLyricsError.invalidShareURL))
                return
            }
            didShareURL = true
            onShare?(.ready(link))
        case .waiting:
            onShare?(.waiting)
        case .failed(let error):
            stop()
            onShare?(.failed(error))
        default:
            break
        }
    }

    private func acceptHTTP(_ connection: NWConnection) {
        let id = UUID()
        httpClients[id] = HTTPClient(connection: connection)
        connection.start(queue: .main)
        receiveRequest(from: id)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
            self?.closeHTTP(id)
        }
    }

    private func receiveRequest(from id: UUID) {
        httpClients[id]?.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            MainActor.assumeIsolated { self?.readRequest(data, from: id, done: done, failed: error != nil) }
        }
    }

    private func readRequest(_ data: Data?, from id: UUID, done: Bool, failed: Bool) {
        guard var client = httpClients[id], let run = listeners else { return }
        if failed {
            closeHTTP(id)
            return
        }
        if let data { client.request.append(data) }
        if let response = TeleprompterHTTP.response(
            to: client.request, path: run.path, template: run.page, webSocketPort: run.webSocket.port?.rawValue
        ) {
            client.connection.send(content: response, contentContext: .finalMessage, completion: .contentProcessed { [weak self] _ in
                MainActor.assumeIsolated { self?.closeHTTP(id) }
            })
        } else if done {
            closeHTTP(id)
        } else {
            httpClients[id] = client
            receiveRequest(from: id)
        }
    }

    private func closeHTTP(_ id: UUID) {
        httpClients.removeValue(forKey: id)?.connection.cancel()
    }

    private func acceptWebSocket(_ connection: NWConnection) {
        let id = UUID()
        socketPeers[id] = SocketPeer(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.socketPeers[id] != nil else { return }
                switch state {
                case .ready:
                    self.socketPeers[id]?.ready = true
                    self.sendSnapshot(to: id)
                    self.receiveSocketMessage(from: id)
                case .failed, .cancelled:
                    self.closeWebSocket(id)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
            if self?.socketPeers[id]?.ready == false { self?.closeWebSocket(id) }
        }
    }

    private func sendSnapshot(to id: UUID) {
        guard let payload, let peer = socketPeers[id], peer.ready else { return }
        if peer.sending {
            socketPeers[id]?.needsUpdate = true
            return
        }
        socketPeers[id]?.sending = true
        socketPeers[id]?.needsUpdate = false
        send(payload, to: id) { [weak self] in
            guard let self else { return }
            self.socketPeers[id]?.sending = false
            if self.socketPeers[id]?.needsUpdate == true { self.sendSnapshot(to: id) }
        }
    }

    private func receiveSocketMessage(from id: UUID) {
        socketPeers[id]?.connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, self.socketPeers[id] != nil else { return }
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if error != nil || context == nil || metadata?.opcode == .close {
                    self.closeWebSocket(id)
                } else if metadata?.opcode == .text {
                    guard let data, let edit = try? JSONDecoder().decode(CampLyricsEdit.self, from: data),
                          let reply = self.onEdit?(edit), let encoded = try? JSONEncoder().encode(reply) else {
                        self.closeWebSocket(id)
                        return
                    }
                    self.send(encoded, to: id) { [weak self] in self?.receiveSocketMessage(from: id) }
                } else {
                    self.receiveSocketMessage(from: id)
                }
            }
        }
    }

    private func send(_ payload: Data, to id: UUID, then completion: @escaping @MainActor () -> Void) {
        let text = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "lyrics", metadata: [text])
        socketPeers[id]?.connection.send(content: payload, contentContext: context, isComplete: true,
                                         completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.socketPeers[id] != nil else { return }
                if error != nil { self.closeWebSocket(id) }
                else { completion() }
            }
        })
    }

    private func closeWebSocket(_ id: UUID) {
        socketPeers.removeValue(forKey: id)?.connection.cancel()
    }
}
