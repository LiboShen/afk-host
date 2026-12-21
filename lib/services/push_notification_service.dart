/// Relays host attention messages to the most recently connected phone via
/// signaling, keeping notification sources independent of APNs delivery.
library;

import 'device_storage.dart';
import 'log_service.dart';
import 'signaling_service.dart';

class PushNotificationService {
  static const _recencyWindow = Duration(minutes: 30);
  static const _source = 'PushNotification';

  final SignalingService _signalingService;
  final DeviceStorage _storage;
  final DateTime Function() _now;

  PushNotificationService({
    required SignalingService signalingService,
    DeviceStorage? storage,
    DateTime Function()? now,
  }) : _signalingService = signalingService,
       _storage = storage ?? DeviceStorage.shared,
       _now = now ?? DateTime.now;

  /// Best-effort delivery to the last connected client, even if disconnected.
  /// The recency policy is based on connection time, not ongoing activity.
  void send(String message) {
    final apnsToken = _storage.lastConnectedApnsToken;
    if (apnsToken == null) {
      hlog(
        'No APNs token available, skipping push notification',
        source: _source,
      );
      return;
    }

    final lastConnectedAt = _storage.lastConnectedAt;
    if (lastConnectedAt == null ||
        _now().toUtc().difference(lastConnectedAt) > _recencyWindow) {
      hlog(
        'Skipping push notification: last client connection is older than 30 minutes',
        source: _source,
      );
      return;
    }

    _signalingService.sendServerMessage('push_notification', {
      'apnsToken': apnsToken,
      'title': 'AFK',
      'body': message,
    });
  }
}
