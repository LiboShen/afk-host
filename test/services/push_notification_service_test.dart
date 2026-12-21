/// Tests push routing and connection-recency policy independently of triggers.
library;

import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/services/push_notification_service.dart';
import 'package:afk_host/services/signaling_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_private_key_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime.utc(2026, 10, 6, 12);
  late _RecordingSignalingService signaling;
  late PushNotificationService notifications;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DeviceStorage.shared.initialize(
      privateKeyStore: FakePrivateKeyStore(),
    );
    signaling = _RecordingSignalingService();
    notifications = PushNotificationService(
      signalingService: signaling,
      now: () => now,
    );
  });

  Future<void> recordClient({DateTime? connectedAt}) async {
    await DeviceStorage.shared.storeApnsToken('phone-a', 'token-a');
    await DeviceStorage.shared.setLastConnectedClient('phone-a');
    if (connectedAt != null) {
      await DeviceStorage.shared.setLastConnectedAt(connectedAt);
    }
  }

  test(
    'relays the existing push contract without a connected session',
    () async {
      await recordClient(connectedAt: now);

      notifications.send('Terminal needs attention');

      expect(signaling.messages, [
        {
          'type': 'push_notification',
          'data': {
            'apnsToken': 'token-a',
            'title': 'AFK',
            'body': 'Terminal needs attention',
          },
        },
      ]);
    },
  );

  test('routes only to the most recently connected phone', () async {
    await recordClient(connectedAt: now);
    await DeviceStorage.shared.storeApnsToken('phone-b', 'token-b');
    await DeviceStorage.shared.setLastConnectedClient('phone-b');

    notifications.send('Attention');

    expect(signaling.messages.single['data']['apnsToken'], 'token-b');
  });

  test('skips when the latest client has no APNs token', () async {
    await recordClient(connectedAt: now);
    await DeviceStorage.shared.setLastConnectedClient('phone-without-token');

    notifications.send('Attention');

    expect(signaling.messages, isEmpty);
  });

  test('skips when there is no last connected client', () async {
    await DeviceStorage.shared.storeApnsToken('phone-a', 'token-a');
    await DeviceStorage.shared.setLastConnectedAt(now);

    notifications.send('Attention');

    expect(signaling.messages, isEmpty);
  });

  test('skips when connection time is unknown', () async {
    await recordClient();

    notifications.send('Attention');

    expect(signaling.messages, isEmpty);
  });

  test('skips connections older than 30 minutes', () async {
    await recordClient(
      connectedAt: now.subtract(const Duration(minutes: 30, microseconds: 1)),
    );

    notifications.send('Attention');

    expect(signaling.messages, isEmpty);
  });

  test('allows a connection exactly 30 minutes ago', () async {
    await recordClient(connectedAt: now.subtract(const Duration(minutes: 30)));

    notifications.send('Attention');

    expect(signaling.messages, hasLength(1));
  });
}

class _RecordingSignalingService extends SignalingService {
  final List<Map<String, dynamic>> messages = [];

  @override
  void sendServerMessage(String type, Map<String, dynamic> data) {
    messages.add({'type': type, 'data': data});
  }
}
