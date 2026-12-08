import 'dart:async';

import 'gen/pigeon.g.dart';

/// Playback quality telemetry for one player instance. Use `controller.qoe`.
class QoeState implements QoeEventListener {
  /// Created by [PlayerController]; [suffix] is the player id.
  QoeState(String suffix) : _api = QoeApi(messageChannelSuffix: suffix);

  final QoeApi _api;
  final StreamController<QoeEvent> _events = StreamController.broadcast();

  /// First frame, stalls, variant changes, load errors and silent recoveries,
  /// as the native player reports them.
  Stream<QoeEvent> get events => _events.stream;

  /// Returns the summary of the current play and starts a new one.
  /// Null when the native side does not support it or is gone.
  Future<QoeSummary?> takeSummary() async {
    try {
      return await _api.takeSummary();
    } catch (_) {
      return null;
    }
  }

  /// Network, thermal and power state of the device right now.
  Future<DeviceContext?> deviceContext() async {
    try {
      return await _api.deviceContext();
    } catch (_) {
      return null;
    }
  }

  @override
  void onQoeEvent(QoeEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}
