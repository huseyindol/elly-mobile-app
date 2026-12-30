import 'dart:convert';

import 'package:elly_mobile_app/providers/mac_device_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/fake_realtime.dart';

void main() {
  late FakeRealtime live;
  late MacDeviceProvider provider;

  setUp(() async {
    final backend = FakeBackend();
    FlutterSecureStorage.setMockInitialValues({'accessToken': 'a', 'tenantId': 't1'});
    live = FakeRealtime(backend);
    provider = MacDeviceProvider(realtime: live.realtime);
    live.realtime.start();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    provider.start(4, tenantId: 't1');
  });

  tearDown(() {
    provider.dispose();
    live.dispose();
  });

  test('subscribes to tenant-scoped device topic and relays commands', () {
    expect(live.link.destinations, contains('/topic/tenant/t1/user/4/device'));

    provider.setBrightness(21, 0.75);
    provider.setKeyboardLight(21, 0.0);
    provider.sendClipboard(21, 'https://example.com');
    provider.requestScreenshot(21);

    final sent = live.link.sent.where((e) => e.$1 == '/app/device/relay').map((e) => jsonDecode(e.$2) as Map).toList();
    expect(sent, hasLength(4));
    expect(sent[0]['action'], 'SET_BRIGHTNESS');
    expect(sent[0]['targetUserId'], 21);
    expect((sent[0]['payload'] as Map)['level'], 0.75);
    expect(sent[1]['action'], 'SET_KEYBOARD_LIGHT');
    expect(sent[2]['action'], 'CLIPBOARD_SET');
    expect(sent[3]['action'], 'SCREENSHOT_REQ');
    expect(provider.loadingScreenshot, isTrue);
  });

  test('parses STATUS_RES, CLIPBOARD_RES, SCREENSHOT_RES and SOUND_ALERT', () async {
    final alerts = <MacSoundAlert>[];
    final sub = provider.soundAlerts.listen(alerts.add);

    live.push('/topic/tenant/t1/user/4/device', {
      'senderUserId': 21,
      'senderUsername': 'mac-agent',
      'action': 'STATUS_RES',
      'payload': {
        'displayBrightness': 0.6,
        'keyboardBrightness': 0.2,
        'volume': 0.4,
        'muted': false,
        'batteryPercent': 87,
        'isCharging': true,
        'onACPower': true,
        'cpuPercent': 18.5,
        'ramUsedGb': 9.2,
        'ramTotalGb': 16.0,
        'displayCount': 2,
        'caffeineEnabled': true,
        'screenCaptureGranted': true,
        'privacyMode': 'audioOnly',
        'soundWatchEnabled': true,
        'soundThresholdDb': -25.0,
      },
    });
    expect(provider.status?.batteryPercent, 87);
    expect(provider.status?.displayCount, 2);
    expect(provider.status?.privacyMode, 'audioOnly');
    expect(provider.status?.caffeineEnabled, isTrue);

    live.push('/topic/tenant/t1/user/4/device', {
      'senderUserId': 21,
      'action': 'CLIPBOARD_RES',
      'payload': {'text': 'merhaba mac'},
    });
    expect(provider.remoteClipboard, 'merhaba mac');

    final tinyPng = base64Encode([137, 80, 78, 71]);
    live.push('/topic/tenant/t1/user/4/device', {
      'senderUserId': 21,
      'action': 'SCREENSHOT_RES',
      'payload': {'ok': true, 'jpegBase64': tinyPng},
    });
    expect(provider.loadingScreenshot, isFalse);
    expect(provider.screenshotBytes, [137, 80, 78, 71]);

    live.push('/topic/tenant/t1/user/4/device', {
      'senderUserId': 21,
      'senderUsername': 'mac-agent',
      'action': 'SOUND_ALERT',
      'payload': {'peakDb': -18.2, 'message': 'Yüksek ses algılandı'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(alerts, hasLength(1));
    expect(alerts.single.agentUserId, 21);
    expect(alerts.single.peakDb, -18.2);

    await sub.cancel();
  });

  test('applies optimistic updates when status is loaded', () {
    live.push('/topic/tenant/t1/user/4/device', {
      'senderUserId': 21,
      'action': 'STATUS_RES',
      'payload': {
        'displayBrightness': 0.5,
        'keyboardBrightness': 0.0,
        'volume': 0.5,
        'muted': false,
        'caffeineEnabled': false,
        'screenCaptureGranted': true,
        'privacyMode': 'all',
        'soundWatchEnabled': false,
        'soundThresholdDb': -28.0,
      },
    });

    provider.setBrightness(21, 0.25);
    provider.setSoundWatch(21, enabled: true, thresholdDb: -20);
    provider.setCaffeine(21, true);

    expect(provider.status?.displayBrightness, 0.25);
    expect(provider.status?.soundWatchEnabled, isTrue);
    expect(provider.status?.soundThresholdDb, -20.0);
    expect(provider.status?.caffeineEnabled, isTrue);
  });

  test('retries STATUS_REQ automatically when realtime reconnects', () async {
    final offlineBackend = FakeBackend();
    FlutterSecureStorage.setMockInitialValues({'accessToken': 'a', 'tenantId': 't1'});
    final offlineLive = FakeRealtime(offlineBackend);
    final p = MacDeviceProvider(realtime: offlineLive.realtime);
    addTearDown(() {
      p.dispose();
      offlineLive.dispose();
    });

    p.start(4, tenantId: 't1');
    p.requestStatus(21);
    expect(offlineLive.realtime.connected, isFalse);

    offlineLive.realtime.start();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final sent = offlineLive.link.sent
        .where((e) => e.$1 == '/app/device/relay')
        .map((e) => (jsonDecode(e.$2) as Map)['action'])
        .toList();
    expect(sent, contains('STATUS_REQ'));
  });

  test('setSoundWatch sends partial payloads without overwriting the other field', () {
    provider.setSoundWatch(21, enabled: false);
    provider.setSoundWatch(21, thresholdDb: -22);

    final sent = live.link.sent
        .where((e) => e.$1 == '/app/device/relay')
        .map((e) => jsonDecode(e.$2) as Map)
        .toList();
    expect(sent, hasLength(2));
    expect(sent[0]['action'], 'SET_SOUND_WATCH');
    expect(sent[0]['payload'], {'enabled': false});
    expect(sent[1]['action'], 'SET_SOUND_WATCH');
    expect(sent[1]['payload'], {'thresholdDb': -22.0});
  });
}
