//
//  QoeCollector.swift
//
//  Playback quality telemetry for one player: reads AVPlayer's own
//  measurements (timeControlStatus, access log, error log) and forwards them
//  to Dart as QoeEvents and a per-play QoeSummary. URLs never leave.
//

import AVFoundation
import CoreTelephony
import Flutter
import Foundation
import Network

class QoeCollector: NSObject, QoeApi {
    private let listener: QoeEventListener
    private weak var controller: PlayerController?

    private var timeControlObserver: NSKeyValueObservation?
    private var readyForDisplayObserver: NSKeyValueObservation?
    private var itemObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private weak var observedItem: AVPlayerItem?

    private let pathMonitor = NWPathMonitor()
    private var path: NWPath?

    private var playRequestedAt: TimeInterval = 0
    private var firstFrameAt: TimeInterval = 0
    private var seeking = false
    private var stallStartedAt: TimeInterval = 0
    private var stallCount = 0
    private var stallMs: Int64 = 0
    private var playingSince: TimeInterval = 0
    private var playMs: Int64 = 0
    private var lastIndicatedBitrate: Double = 0
    private var formatChanges = 0
    private var fatalErrors = 0
    private var nonFatalErrors = 0
    private var pending: QoeSummary?

    init(messenger: FlutterBinaryMessenger, suffix: String) {
        listener = QoeEventListener(binaryMessenger: messenger, messageChannelSuffix: suffix)
        super.init()
        QoeApiSetup.setUp(binaryMessenger: messenger, api: self, messageChannelSuffix: suffix)
        pathMonitor.pathUpdateHandler = { [weak self] path in self?.path = path }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    deinit { release() }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func attach(controller: PlayerController) {
        self.controller = controller
        let player = controller.player

        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) {
            [weak self] player, _ in
            DispatchQueue.main.async { self?.onTimeControl(player) }
        }
        readyForDisplayObserver = controller.playerView.playerLayer.observe(
            \.isReadyForDisplay, options: [.new]
        ) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.onFirstFrame() }
        }
        itemObserver = player.observe(\.currentItem, options: [.new]) {
            [weak self] player, _ in
            DispatchQueue.main.async { self?.observe(item: player.currentItem) }
        }
        observe(item: player.currentItem)
    }

    func release() {
        timeControlObserver?.invalidate()
        readyForDisplayObserver?.invalidate()
        itemObserver?.invalidate()
        itemStatusObserver?.invalidate()
        timeControlObserver = nil
        readyForDisplayObserver = nil
        itemObserver = nil
        itemStatusObserver = nil
        NotificationCenter.default.removeObserver(self)
        pathMonitor.cancel()
    }

    func playRequested() {
        if pending == nil && hasData() { pending = snapshot() }
        reset()
        playRequestedAt = now()
    }

    private func observe(item: AVPlayerItem?) {
        if item === observedItem { return }
        let center = NotificationCenter.default
        if let old = observedItem {
            center.removeObserver(self, name: AVPlayerItem.newAccessLogEntryNotification, object: old)
            center.removeObserver(self, name: AVPlayerItem.newErrorLogEntryNotification, object: old)
            center.removeObserver(self, name: AVPlayerItem.timeJumpedNotification, object: old)
            center.removeObserver(self, name: AVPlayerItem.failedToPlayToEndTimeNotification, object: old)
        }
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        observedItem = item
        guard let item else { return }
        center.addObserver(self, selector: #selector(onAccessLog(_:)),
                           name: AVPlayerItem.newAccessLogEntryNotification, object: item)
        center.addObserver(self, selector: #selector(onErrorLog(_:)),
                           name: AVPlayerItem.newErrorLogEntryNotification, object: item)
        center.addObserver(self, selector: #selector(onTimeJumped(_:)),
                           name: AVPlayerItem.timeJumpedNotification, object: item)
        center.addObserver(self, selector: #selector(onFailed(_:)),
                           name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async { self?.fatalErrors += 1 }
        }
    }

    private func isAd() -> Bool { (try? controller?.isPlayingIMA()) ?? false }

    private func positionMs() -> Int64 {
        guard let player = controller?.player else { return 0 }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? Int64(seconds * 1000) : 0
    }

    private func bufferAheadMs() -> Int64? {
        guard let item = controller?.player.currentItem else { return nil }
        let current = item.currentTime().seconds
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = start + range.duration.seconds
            if current >= start && current <= end && end.isFinite {
                return Int64((end - current) * 1000)
            }
        }
        return 0
    }

    private func latestAccess() -> AVPlayerItemAccessLogEvent? {
        controller?.player.currentItem?.accessLog()?.events.last
    }

    private func emit(
        _ type: QoeEventType,
        bitrate: Int64? = nil,
        width: Int64? = nil,
        height: Int64? = nil,
        durationMs: Int64? = nil,
        httpStatus: Int64? = nil,
        resource: String? = nil,
        reason: String? = nil
    ) {
        let observed = latestAccess()?.observedBitrate ?? 0
        let event = QoeEvent(
            type: type,
            atMs: Int64(Date().timeIntervalSince1970 * 1000),
            positionMs: positionMs(),
            bitrate: bitrate,
            width: width,
            height: height,
            bandwidth: observed > 0 && observed.isFinite ? Int64(observed) : nil,
            bufferMs: bufferAheadMs(),
            durationMs: durationMs,
            httpStatus: httpStatus,
            resource: resource,
            reason: reason
        )
        listener.onQoeEvent(event: event) { _ in }
    }

    private func onFirstFrame() {
        guard firstFrameAt == 0, !isAd() else { return }
        firstFrameAt = now()
        let join = playRequestedAt > 0 ? Int64((firstFrameAt - playRequestedAt) * 1000) : nil
        emit(.firstFrame, bitrate: Int64(lastIndicatedBitrate), durationMs: join)
    }

    private func onTimeControl(_ player: AVPlayer) {
        let t = now()
        switch player.timeControlStatus {
        case .playing:
            if !isAd() && playingSince == 0 { playingSince = t }
            seeking = false
            endStall(at: t)
        case .waitingToPlayAtSpecifiedRate:
            accruePlay(t)
            playingSince = 0
            guard firstFrameAt > 0, !seeking, !isAd(), stallStartedAt == 0 else { return }
            if player.reasonForWaitingToPlay == .toMinimizeStalls {
                stallStartedAt = t
                emit(.stallStart, reason: "min_stalls")
            }
        case .paused:
            accruePlay(t)
            playingSince = 0
            endStall(at: t)
        @unknown default:
            break
        }
    }

    private func endStall(at t: TimeInterval) {
        guard stallStartedAt > 0 else { return }
        let duration = Int64((t - stallStartedAt) * 1000)
        stallStartedAt = 0
        stallCount += 1
        stallMs += duration
        emit(.stallEnd, durationMs: duration, reason: "min_stalls")
    }

    private func accruePlay(_ t: TimeInterval) {
        guard playingSince > 0 else { return }
        playMs += Int64((t - playingSince) * 1000)
        playingSince = t
    }

    @objc private func onTimeJumped(_ note: Notification) {
        if controller?.player.timeControlStatus != .playing { seeking = true }
    }

    @objc private func onFailed(_ note: Notification) {
        fatalErrors += 1
    }

    @objc private func onAccessLog(_ note: Notification) {
        guard !isAd(), let entry = latestAccess() else { return }
        let indicated = entry.indicatedBitrate
        guard indicated > 0, indicated.isFinite, indicated != lastIndicatedBitrate else { return }
        if lastIndicatedBitrate > 0 { formatChanges += 1 }
        lastIndicatedBitrate = indicated
        let size = controller?.player.currentItem?.presentationSize ?? .zero
        emit(
            .variantChange,
            bitrate: Int64(indicated),
            width: size.width > 0 ? Int64(size.width) : nil,
            height: size.height > 0 ? Int64(size.height) : nil
        )
    }

    @objc private func onErrorLog(_ note: Notification) {
        guard let entry = controller?.player.currentItem?.errorLog()?.events.last else { return }
        nonFatalErrors += 1
        let status = entry.errorStatusCode
        emit(
            .loadError,
            httpStatus: status > 0 ? Int64(status) : nil,
            resource: "segment",
            reason: String(entry.errorDomain.prefix(60))
        )
    }

    func takeSummary() throws -> QoeSummary {
        if let summary = pending {
            pending = nil
            return summary
        }
        let summary = snapshot()
        reset()
        return summary
    }

    func deviceContext() throws -> DeviceContext {
        var radio = "unknown"
        var metered = false
        if let path {
            metered = path.isExpensive || path.isConstrained
            if path.status != .satisfied {
                radio = "none"
            } else if path.usesInterfaceType(.wiredEthernet) {
                radio = "ethernet"
            } else if path.usesInterfaceType(.wifi) {
                radio = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                radio = cellularGeneration()
            } else {
                radio = "other"
            }
        }
        var freeDiskMb: Int64?
        if let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
            let capacity = values.volumeAvailableCapacityForImportantUsage
        {
            freeDiskMb = capacity / (1024 * 1024)
        }
        let info = ProcessInfo.processInfo
        return DeviceContext(
            radio: radio,
            mccMnc: nil,
            linkDownKbps: nil,
            metered: metered,
            thermal: Int64(info.thermalState.rawValue),
            lowPower: info.isLowPowerModeEnabled,
            ramMb: Int64(info.physicalMemory / (1024 * 1024)),
            freeDiskMb: freeDiskMb
        )
    }

    private func cellularGeneration() -> String {
        let tech = CTTelephonyNetworkInfo().serviceCurrentRadioAccessTechnology?.values.first
        switch tech {
        case CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA: return "nr"
        case CTRadioAccessTechnologyLTE: return "lte"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA,
            CTRadioAccessTechnologyHSUPA:
            return "umts"
        case CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyGPRS: return "gsm"
        default: return "cell"
        }
    }

    private func hasData() -> Bool {
        firstFrameAt > 0 || playMs > 0 || (latestAccess()?.numberOfBytesTransferred ?? 0) > 0
    }

    private func percentile(_ values: [Double], _ p: Double) -> Int64? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return Int64(sorted[Int(Double(sorted.count - 1) * p)])
    }

    private func snapshot() -> QoeSummary {
        let t = now()
        accruePlay(t)
        if stallStartedAt > 0 {
            stallCount += 1
            stallMs += Int64((t - stallStartedAt) * 1000)
            stallStartedAt = t
        }
        let events = controller?.player.currentItem?.accessLog()?.events ?? []
        var bytes: Int64 = 0
        var dropped = 0
        var watched = 0.0
        var bitrateTime = 0.0
        var observed: [Double] = []
        for entry in events {
            bytes += entry.numberOfBytesTransferred
            if entry.numberOfDroppedVideoFrames > 0 { dropped += entry.numberOfDroppedVideoFrames }
            if entry.durationWatched > 0 && entry.indicatedBitrate > 0 {
                watched += entry.durationWatched
                bitrateTime += entry.indicatedBitrate * entry.durationWatched
            }
            if entry.observedBitrate > 0 && entry.observedBitrate.isFinite {
                observed.append(entry.observedBitrate)
            }
        }
        let meanBitrate: Int64? =
            watched > 0
            ? Int64(bitrateTime / watched)
            : (lastIndicatedBitrate > 0 ? Int64(lastIndicatedBitrate) : nil)
        let meanBandwidth: Int64? =
            observed.isEmpty ? nil : Int64(observed.reduce(0, +) / Double(observed.count))
        return QoeSummary(
            source: "avplayer",
            joinTimeMs: firstFrameAt > 0 && playRequestedAt > 0
                ? Int64((firstFrameAt - playRequestedAt) * 1000) : nil,
            playMs: playMs,
            stallCount: Int64(stallCount),
            stallMs: stallMs,
            meanBitrate: meanBitrate,
            meanBandwidth: meanBandwidth,
            formatChanges: Int64(formatChanges),
            throughputP10: percentile(observed, 0.10),
            throughputP50: percentile(observed, 0.50),
            ttfbP50Ms: nil,
            bytes: bytes,
            droppedFrames: Int64(dropped),
            hardwareDecoder: nil,
            cacheHitPerMille: nil,
            edgePop: nil,
            fatalErrors: Int64(fatalErrors),
            nonFatalErrors: Int64(nonFatalErrors)
        )
    }

    private func reset() {
        playRequestedAt = 0
        firstFrameAt = 0
        seeking = false
        stallStartedAt = 0
        stallCount = 0
        stallMs = 0
        let playingNow = controller?.player.timeControlStatus == .playing && !isAd()
        playingSince = playingNow ? now() : 0
        playMs = 0
        lastIndicatedBitrate = 0
        formatChanges = 0
        fatalErrors = 0
        nonFatalErrors = 0
    }
}
