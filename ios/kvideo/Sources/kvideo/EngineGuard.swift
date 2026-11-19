import Flutter
import Foundation

final class EngineLiveness {
    private weak var registrar: FlutterPluginRegistrar?
    private weak var engine: FlutterEngine?
    private var sawEngine = false

    init(registrar: FlutterPluginRegistrar) {
        self.registrar = registrar
    }

    var isRunning: Bool {
        if let current = (registrar?.viewController as? FlutterViewController)?.engine {
            engine = current
            sawEngine = true
        }
        guard sawEngine else { return registrar != nil }
        guard let engine else { return false }
        return engine.isolateId != nil
    }
}

final class GuardedMessenger: NSObject, FlutterBinaryMessenger {
    private let inner: FlutterBinaryMessenger
    private let isAlive: () -> Bool
    private let onEngineGone: () -> Void
    private var reportedGone = false

    init(
        _ inner: FlutterBinaryMessenger,
        isAlive: @escaping () -> Bool,
        onEngineGone: @escaping () -> Void
    ) {
        self.inner = inner
        self.isAlive = isAlive
        self.onEngineGone = onEngineGone
        super.init()
    }

    private func canSend() -> Bool {
        if isAlive() { return true }
        if !reportedGone {
            reportedGone = true
            DispatchQueue.main.async(execute: onEngineGone)
        }
        return false
    }

    func send(onChannel channel: String, message: Data?) {
        guard canSend() else { return }
        inner.send(onChannel: channel, message: message)
    }

    func send(
        onChannel channel: String,
        message: Data?,
        binaryReply callback: FlutterBinaryReply?
    ) {
        guard canSend() else { return }
        inner.send(onChannel: channel, message: message, binaryReply: callback)
    }

    func setMessageHandlerOnChannel(
        _ channel: String,
        binaryMessageHandler handler: FlutterBinaryMessageHandler?
    ) -> FlutterBinaryMessengerConnection {
        return inner.setMessageHandlerOnChannel(
            channel,
            binaryMessageHandler: handler
        )
    }

    func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
        inner.cleanUpConnection(connection)
    }
}
