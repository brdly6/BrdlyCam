import Foundation
import Network

final class StreamServer: ObservableObject {
    @Published var isRunning = false
    @Published var clientCount = 0

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private weak var cameraManager: CameraManager?
    private let queue = DispatchQueue(label: "com.brdly.cam.network")

    func attach(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
        cameraManager.onJPEGFrameReady = { [weak self] data in
            self?.broadcastFrame(data)
        }
    }

    func start(port: UInt16 = 8765) {
        guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)

            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { state in
                DispatchQueue.main.async {
                    self.isRunning = (state == .ready)
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    self.connections.append(connection)
                    DispatchQueue.main.async { self.clientCount = self.connections.count }
                    self.cameraManager?.requestKeyFrame()
                }
                self.receiveCommand(on: connection)
            case .failed, .cancelled:
                self.queue.async {
                    self.connections.removeAll { $0 === connection }
                    DispatchQueue.main.async { self.clientCount = self.connections.count }
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveCommand(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, _ in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                let text = String(decoding: data, as: UTF8.self)
                for line in text.split(separator: "\n") {
                    if let lineData = line.data(using: .utf8),
                       let dict = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                        self.cameraManager?.applyCommand(dict)
                    }
                }
            }
            if !isComplete {
                self.receiveCommand(on: connection)
            }
        }
    }

    private func broadcastFrame(_ h264Data: Data) {
        queue.async {
            guard !self.connections.isEmpty else { return }
            var length = UInt32(h264Data.count).bigEndian
            var packet = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
            packet.append(h264Data)

            for conn in self.connections {
                conn.send(content: packet, completion: .contentProcessed({ _ in }))
            }
        }
    }
}
