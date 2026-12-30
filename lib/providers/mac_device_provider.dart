import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../services/realtime_service.dart';
import '../services/stomp_destinations.dart';

/// Mac ajanından gelen canlı donanım ve durum özeti (`STATUS_RES`).
class MacDeviceStatus {
  final double displayBrightness;
  final double keyboardBrightness;
  final double volume;
  final bool muted;
  final int? batteryPercent;
  final bool isCharging;
  final bool onACPower;
  final double cpuPercent;
  final double ramUsedGb;
  final double ramTotalGb;
  final int displayCount;
  final bool caffeineEnabled;
  final bool screenCaptureGranted;
  final String privacyMode;
  final bool soundWatchEnabled;
  final double soundThresholdDb;

  const MacDeviceStatus({
    required this.displayBrightness,
    required this.keyboardBrightness,
    required this.volume,
    required this.muted,
    this.batteryPercent,
    required this.isCharging,
    required this.onACPower,
    required this.cpuPercent,
    required this.ramUsedGb,
    required this.ramTotalGb,
    required this.displayCount,
    required this.caffeineEnabled,
    required this.screenCaptureGranted,
    required this.privacyMode,
    required this.soundWatchEnabled,
    required this.soundThresholdDb,
  });

  factory MacDeviceStatus.fromMap(Map<String, dynamic> map) {
    double asDouble(String key, double fallback) {
      final v = map[key];
      if (v is num) return v.toDouble();
      return fallback;
    }

    int? asOptInt(String key) {
      final v = map[key];
      if (v is num) return v.toInt();
      return null;
    }

    return MacDeviceStatus(
      displayBrightness: asDouble('displayBrightness', 0).clamp(0, 1),
      keyboardBrightness: asDouble('keyboardBrightness', 0).clamp(0, 1),
      volume: asDouble('volume', 0.5).clamp(0, 1),
      muted: map['muted'] == true,
      batteryPercent: asOptInt('batteryPercent'),
      isCharging: map['isCharging'] == true,
      onACPower: map['onACPower'] != false,
      cpuPercent: asDouble('cpuPercent', 0),
      ramUsedGb: asDouble('ramUsedGb', 0),
      ramTotalGb: asDouble('ramTotalGb', 0),
      displayCount: asOptInt('displayCount') ?? 1,
      caffeineEnabled: map['caffeineEnabled'] == true,
      screenCaptureGranted: map['screenCaptureGranted'] == true,
      privacyMode: (map['privacyMode'] as String?) ?? 'all',
      soundWatchEnabled: map['soundWatchEnabled'] == true,
      soundThresholdDb: asDouble('soundThresholdDb', -28).clamp(-50, -10),
    );
  }

  MacDeviceStatus copyWith({
    double? displayBrightness,
    double? keyboardBrightness,
    double? volume,
    bool? muted,
    bool? caffeineEnabled,
    String? privacyMode,
    bool? soundWatchEnabled,
    double? soundThresholdDb,
  }) => MacDeviceStatus(
    displayBrightness: displayBrightness ?? this.displayBrightness,
    keyboardBrightness: keyboardBrightness ?? this.keyboardBrightness,
    volume: volume ?? this.volume,
    muted: muted ?? this.muted,
    batteryPercent: batteryPercent,
    isCharging: isCharging,
    onACPower: onACPower,
    cpuPercent: cpuPercent,
    ramUsedGb: ramUsedGb,
    ramTotalGb: ramTotalGb,
    displayCount: displayCount,
    caffeineEnabled: caffeineEnabled ?? this.caffeineEnabled,
    screenCaptureGranted: screenCaptureGranted,
    privacyMode: privacyMode ?? this.privacyMode,
    soundWatchEnabled: soundWatchEnabled ?? this.soundWatchEnabled,
    soundThresholdDb: soundThresholdDb ?? this.soundThresholdDb,
  );
}

/// Mac ajanından gelen yüksek ortam sesi uyarısı (`SOUND_ALERT`).
class MacSoundAlert {
  final int agentUserId;
  final String agentUsername;
  final double peakDb;
  final String message;

  const MacSoundAlert({
    required this.agentUserId,
    required this.agentUsername,
    required this.peakDb,
    required this.message,
  });
}

/// Uzaktan Mac kontrolü, durum izleme, Nöbet Modu uyarıları ve pano/ekran görüntüsü köprüsü.
/// Sinyaller mevcut tek STOMP bağlantısı üzerinden `/topic/tenant/{tid}/user/{myId}/device` ve
/// `/app/device/relay` yollarını kullanır.
class MacDeviceProvider extends ChangeNotifier {
  final RealtimeService realtime;

  MacDeviceProvider({required this.realtime}) {
    _lastSeq = realtime.connectionSeq;
    realtime.addListener(_onRealtimeChanged);
  }

  RealtimeSubscription? _sub;
  int? _userId;
  int? _lastTargetUserId;
  int _lastSeq = 0;
  int _reqCounter = 0;

  MacDeviceStatus? _status;
  String? _remoteClipboard;
  Uint8List? _screenshotBytes;
  String? _screenshotError;
  bool _loadingStatus = false;
  bool _loadingScreenshot = false;
  Timer? _statusTimer;
  Timer? _screenshotTimer;

  final _soundAlerts = StreamController<MacSoundAlert>.broadcast();

  bool get connected => realtime.connected;
  MacDeviceStatus? get status => _status;
  String? get remoteClipboard => _remoteClipboard;
  Uint8List? get screenshotBytes => _screenshotBytes;
  String? get screenshotError => _screenshotError;
  bool get loadingStatus => _loadingStatus;
  bool get loadingScreenshot => _loadingScreenshot;
  Stream<MacSoundAlert> get soundAlerts => _soundAlerts.stream;

  void start(int userId, {String? tenantId}) {
    if (_userId == userId) return;
    reset();
    if (tenantId == null || !isSafeTenantId(tenantId)) return;
    _userId = userId;
    _sub = realtime.subscribe(StompDest.userDevice(tenantId, userId), _onEnvelope);
  }

  void reset() {
    _statusTimer?.cancel();
    _statusTimer = null;
    _screenshotTimer?.cancel();
    _screenshotTimer = null;
    _sub?.cancel();
    _sub = null;
    _userId = null;
    _lastTargetUserId = null;
    _status = null;
    _remoteClipboard = null;
    _screenshotBytes = null;
    _screenshotError = null;
    _loadingStatus = false;
    _loadingScreenshot = false;
    notifyListeners();
  }

  @override
  void dispose() {
    realtime.removeListener(_onRealtimeChanged);
    reset();
    _soundAlerts.close();
    super.dispose();
  }

  void _onRealtimeChanged() {
    final seq = realtime.connectionSeq;
    final reconnected = realtime.connected && seq != _lastSeq;
    _lastSeq = seq;
    if (reconnected && _lastTargetUserId != null && _userId != null) {
      requestStatus(_lastTargetUserId!);
    } else {
      notifyListeners();
    }
  }

  void _patchStatus(MacDeviceStatus Function(MacDeviceStatus current) update) {
    final cur = _status;
    if (cur == null) return;
    _status = update(cur);
    notifyListeners();
  }

  bool _send(int targetUserId, String action, [Map<String, Object?>? payload]) {
    if (!realtime.connected) return false;
    final reqId = 'dev-${++_reqCounter}';
    final body = jsonEncode({
      'targetUserId': targetUserId,
      'action': action,
      'requestId': reqId,
      'payload': ?payload,
    });
    return realtime.send(StompDest.deviceRelay, body);
  }

  void requestStatus(int targetUserId) {
    _lastTargetUserId = targetUserId;
    if (_send(targetUserId, 'STATUS_REQ')) {
      _loadingStatus = true;
      _statusTimer?.cancel();
      _statusTimer = Timer(const Duration(seconds: 6), () {
        if (!_loadingStatus) return;
        _loadingStatus = false;
        notifyListeners();
      });
      notifyListeners();
    }
  }

  void setBrightness(int targetUserId, double level) {
    final clamped = level.clamp(0.0, 1.0);
    if (_send(targetUserId, 'SET_BRIGHTNESS', {'level': clamped})) {
      _patchStatus((s) => s.copyWith(displayBrightness: clamped));
    }
  }

  void setKeyboardLight(int targetUserId, double level) {
    final clamped = level.clamp(0.0, 1.0);
    if (_send(targetUserId, 'SET_KEYBOARD_LIGHT', {'level': clamped})) {
      _patchStatus((s) => s.copyWith(keyboardBrightness: clamped));
    }
  }

  void setVolume(int targetUserId, double level) {
    final clamped = level.clamp(0.0, 1.0);
    if (_send(targetUserId, 'SET_VOLUME', {'level': clamped})) {
      _patchStatus((s) => s.copyWith(volume: clamped));
    }
  }

  void setMuted(int targetUserId, bool muted) {
    if (_send(targetUserId, 'SET_MUTE', {'muted': muted})) {
      _patchStatus((s) => s.copyWith(muted: muted));
    }
  }

  void toggleMedia(int targetUserId) {
    _send(targetUserId, 'MEDIA_PLAY_PAUSE');
  }

  void lockScreen(int targetUserId) {
    _send(targetUserId, 'LOCK_SCREEN');
  }

  void setCaffeine(int targetUserId, bool enabled) {
    if (_send(targetUserId, 'SET_CAFFEINE', {'enabled': enabled})) {
      _patchStatus((s) => s.copyWith(caffeineEnabled: enabled));
    }
  }

  void setPrivacyMode(int targetUserId, String mode, {int dndMinutes = 30}) {
    if (_send(targetUserId, 'SET_PRIVACY_MODE', {'mode': mode, 'dndMinutes': dndMinutes})) {
      _patchStatus((s) => s.copyWith(privacyMode: mode));
    }
  }

  void setSoundWatch(int targetUserId, {bool? enabled, double? thresholdDb}) {
    final clamped = thresholdDb?.clamp(-50.0, -10.0);
    final payload = <String, Object?>{
      'enabled': ?enabled,
      'thresholdDb': ?clamped,
    };
    if (payload.isEmpty) return;
    if (_send(targetUserId, 'SET_SOUND_WATCH', payload)) {
      _patchStatus((s) => s.copyWith(soundWatchEnabled: enabled, soundThresholdDb: clamped));
    }
  }

  void sendClipboard(int targetUserId, String text) {
    _send(targetUserId, 'CLIPBOARD_SET', {'text': text});
  }

  void fetchClipboard(int targetUserId) {
    _send(targetUserId, 'CLIPBOARD_GET');
  }

  void requestScreenshot(int targetUserId) {
    if (_send(targetUserId, 'SCREENSHOT_REQ')) {
      _loadingScreenshot = true;
      _screenshotError = null;
      _screenshotTimer?.cancel();
      _screenshotTimer = Timer(const Duration(seconds: 15), () {
        if (!_loadingScreenshot) return;
        _loadingScreenshot = false;
        _screenshotError = 'Ekran görüntüsü zaman aşımına uğradı.';
        notifyListeners();
      });
      notifyListeners();
    }
  }

  void _onEnvelope(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final action = decoded['action'];
    if (action is! String) return;
    final rawPayload = decoded['payload'];
    final payload = rawPayload is Map ? Map<String, dynamic>.from(rawPayload) : <String, dynamic>{};

    switch (action) {
      case 'STATUS_RES':
        _statusTimer?.cancel();
        _statusTimer = null;
        _status = MacDeviceStatus.fromMap(payload);
        _loadingStatus = false;
        notifyListeners();
      case 'CLIPBOARD_RES':
        final text = payload['text'];
        _remoteClipboard = text is String ? text : '';
        notifyListeners();
      case 'SCREENSHOT_RES':
        _screenshotTimer?.cancel();
        _screenshotTimer = null;
        _loadingScreenshot = false;
        if (payload['ok'] == true && payload['jpegBase64'] is String) {
          try {
            _screenshotBytes = base64Decode(payload['jpegBase64'] as String);
            _screenshotError = null;
          } catch (_) {
            _screenshotError = 'Ekran görüntüsü çözülemedi.';
          }
        } else {
          _screenshotError = (payload['error'] as String?) ?? 'Ekran görüntüsü alınamadı.';
        }
        notifyListeners();
      case 'SOUND_ALERT':
        final senderId = decoded['senderUserId'];
        final senderName = decoded['senderUsername'];
        final peak = payload['peakDb'];
        final message = payload['message'];
        if (!_soundAlerts.isClosed) {
          _soundAlerts.add(
            MacSoundAlert(
              agentUserId: senderId is int ? senderId : 0,
              agentUsername: senderName is String ? senderName : 'Mac Ajan',
              peakDb: peak is num ? peak.toDouble() : 0,
              message: message is String && message.isNotEmpty
                  ? message
                  : 'Mac ortamında yüksek ses algılandı!',
            ),
          );
        }
    }
  }
}
