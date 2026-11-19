import AVFoundation
import Flutter
import UIKit

public class KVideoPlugin: NSObject, FlutterPlugin, PlayerInstance {

    public var controllers: [String: PlayerController] = [:]

    private var binaryMessenger: FlutterBinaryMessenger!
    private var eventMessenger: FlutterBinaryMessenger!

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = KVideoPlugin()
        let liveness = EngineLiveness(registrar: registrar)

        instance.binaryMessenger = registrar.messenger()
        instance.eventMessenger = GuardedMessenger(
            registrar.messenger(),
            isAlive: { liveness.isRunning },
            onEngineGone: { [weak instance] in instance?.disposeAll() }
        )
        registrar.publish(instance)

        // Player Controller
        PlayerInstanceSetup.setUp(
            binaryMessenger: registrar.messenger(),
            api: instance
        )

        // Register PlatformView
        registrar.register(
            PlayerFactory { [unowned instance] id in instance.controllers[id]! },
            withId: "dev.khaled.kvideo"
        )

        // Download Manager
        let downloader = DownloadManager(messenger: instance.eventMessenger)
        DownloadManagerApiSetup.setUp(
            binaryMessenger: registrar.messenger(),
            api: downloader
        )

        // Necessary for PiP
        try? AVAudioSession.sharedInstance().setCategory(
            AVAudioSession.Category.playback
        )
    }

    // MARK: - PlayerInstance (Pigeon API)

    public func create(id: String) throws {
        controllers[id]?.dispose()
        controllers[id] = PlayerController(
            suffix: id,
            messenger: eventMessenger
        )
    }

    public func dispose(id: String) throws {
        controllers[id]?.dispose()
        controllers[id] = nil
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        disposeAll()
    }

    func disposeAll() {
        controllers.values.forEach { $0.dispose() }
        controllers.removeAll()
    }
    
    func setAutoEnterPiPMode(value: Bool) throws {}
}

class PlayerFactory: NSObject, FlutterPlatformViewFactory {

    private let getController: (String) -> PlayerController

    init(getController: @escaping (String) -> PlayerController) {
        self.getController = getController
        super.init()
    }

    func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let id = args as! String
        return getController(id) as FlutterPlatformView
    }

    public func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        return PigeonPigeonCodec.shared
    }
}

protocol PlayerViewDelegate: NSObject {
    func playerViewDidMoveToWindow()
}

class PlayerView: UIView {

    weak var delegate: PlayerViewDelegate?

    // MARK: - Player & Layer
    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    var playerLayer: AVPlayerLayer { return layer as! AVPlayerLayer }

    // MARK: - Ad Container
    let adContainerView: UIView = {
        let view = UIView()
        view.backgroundColor = .clear
        return view
    }()

    // MARK: - Init
    override init(frame: CGRect) {
        super.init(frame: frame)
        adContainerView.frame = bounds
        adContainerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(adContainerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layer
    override class var layerClass: AnyClass { return AVPlayerLayer.self }

    // MARK: - Lifecycle
    // IMA Requires View to be attached before requesting Ads.
    // So we fire a callback in case view is initialized after controller
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { delegate?.playerViewDidMoveToWindow() }
    }
}
