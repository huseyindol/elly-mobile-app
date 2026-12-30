import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../config/nav_config.dart';
import '../../providers/auth_provider.dart';
import '../../providers/call_provider.dart';
import '../../providers/mac_device_provider.dart';
import '../../services/api_service.dart';
import '../../services/call_machine.dart';
import '../../services/user_admin.dart';
import '../../widgets/app_snack_bar.dart';

/// Hızlı Arama & Mac Uzaktan Kumanda:
/// - **Görüntülü Konuş**: karşılıklı kamera + ses (`VIDEO`).
/// - **İzle ve Konuş**: karşı tarafı izlerken konuşma.
/// - **İzle ve Dinle**: tek yönlü kamera + ses.
/// - **Sadece Dinle**: kamera açılmadan yalnız mikrofon sesi (`AUDIO_ONLY`).
/// - **Ekranı İzle**: kamera açılmadan canlı Mac masaüstü (`SCREEN`, pinch-to-zoom).
/// - **Uzaktan Donanım Kumandası**: parlaklık, klavye ışığı, ses, mute, medya, kilit, caffeine,
///   gizlilik modları, ortam sesi nöbeti, pano köprüsü ve anlık ekran görüntüsü.
class MacCameraScreen extends StatefulWidget {
  const MacCameraScreen({super.key, this.apiService});

  /// Testlerde sahte backend; verilmezse gerçek istemci.
  final ApiService? apiService;

  @override
  State<MacCameraScreen> createState() => _MacCameraScreenState();
}

class _MacCameraScreenState extends State<MacCameraScreen> {
  static const _prefKey = 'mac_camera_target';

  late final _api = widget.apiService ?? ApiService();
  final _clipboardController = TextEditingController();
  List<Map<String, dynamic>> _users = [];
  Map<String, dynamic>? _target;
  bool _loading = true;
  String? _error;

  double? _pendingBrightness;
  double? _pendingKeyboard;
  double? _pendingVolume;
  double? _pendingThresholdDb;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _clipboardController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final auth = context.read<AuthProvider>();
      final authUserId = auth.userId;
      final data = await _api.get('/users?audience=panel');
      final users = data is List ? data.whereType<Map<String, dynamic>>().toList() : <Map<String, dynamic>>[];
      final prefs = await SharedPreferences.getInstance();
      final savedId = prefs.getInt(_prefKey);
      var target = users.where((u) => u['id'] == savedId && u['id'] != authUserId).firstOrNull;
      target ??= users.where((u) => '${u['username'] ?? ''}'.contains('mac-agent') && u['id'] != authUserId).firstOrNull;
      target ??= users.where((u) => u['id'] != authUserId).firstOrNull;
      if (!mounted) return;
      setState(() {
        _users = users;
        _target = target;
        _loading = false;
      });
      final targetId = target?['id'];
      if (targetId is int && NavConfig.quickCallUsernames.contains(auth.username)) {
        context.read<MacDeviceProvider?>()?.requestStatus(targetId);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Kullanıcılar yüklenemedi.';
      });
    }
  }

  Future<void> _pick(Map<String, dynamic>? user) async {
    setState(() => _target = user);
    if (user != null) {
      final prefs = await SharedPreferences.getInstance();
      final id = user['id'] as int;
      await prefs.setInt(_prefKey, id);
      if (mounted) {
        context.read<MacDeviceProvider?>()?.requestStatus(id);
      }
    }
  }

  void _start({
    required bool video,
    required bool recvOnly,
    bool receiveVideo = true,
    String? callMode,
  }) {
    final target = _target;
    if (target == null) {
      showAppSnackBar(context, 'Önce bir cihaz kullanıcısı seçin.', error: true);
      return;
    }
    final auth = context.read<AuthProvider>();
    if (auth.userId != null && target['id'] == auth.userId) {
      showAppSnackBar(context, 'Kendi hesabınızı arayamazsınız.', error: true);
      return;
    }
    final fullName = '${target['firstName'] ?? ''} ${target['lastName'] ?? ''}'.trim();
    final label = displayNameOf(target);
    final peerName = fullName.isNotEmpty
        ? fullName
        : ('${target['username'] ?? ''}'.contains('mac-agent')
            ? 'Hızlı Arama'
            : (label.isNotEmpty ? label : 'Hızlı Arama'));
    context.read<CallProvider>().call(
          target['id'] as int,
          peerName,
          video: video,
          recvOnly: recvOnly,
          receiveVideo: receiveVideo,
          callMode: callMode,
        );
  }

  Future<void> _confirmLockScreen(MacDeviceProvider device, int targetId) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Mac Ekranını Kilitle'),
        content: const Text('Mac oturumu kilitlenecek ve tekrar şifre isteyecektir. Devam edilsin mi?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Vazgeç')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Kilitle')),
        ],
      ),
    );
    if (ok == true && mounted) {
      device.lockScreen(targetId);
      showAppSnackBar(context, 'Ekran kilitleme komutu gönderildi.');
    }
  }

  void _openScreenshotViewer(Uint8List bytes) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          children: [
            Center(
              child: InteractiveViewer(
                minScale: 1,
                maxScale: 5,
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
            Positioned(
              top: 40,
              right: 16,
              child: IconButton.filled(
                onPressed: () => Navigator.of(ctx).pop(),
                icon: const Icon(Icons.close_rounded),
                tooltip: 'Kapat',
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final call = context.watch<CallProvider>();
    final device = context.watch<MacDeviceProvider?>();
    final inCall = call.phase != CallPhase.idle;

    // Derin bağlantı savunması: sayfa yalnız yetkili hesaplara açık (fail-closed).
    if (!NavConfig.quickCallUsernames.contains(context.watch<AuthProvider>().username)) {
      return Scaffold(
        appBar: AppBar(title: const Text('Hızlı Arama')),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.lock_outline_rounded, size: 40, color: theme.colorScheme.error),
              const SizedBox(height: 12),
              const Text('Bu alan erişiminize kapalı.'),
            ],
          ),
        ),
      );
    }

    final muted = TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.7));
    final targetId = _target?['id'] is int ? _target!['id'] as int : null;

    return Scaffold(
      appBar: AppBar(title: const Text('Hızlı Arama')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(Icons.phone_in_talk_rounded, size: 48, color: theme.colorScheme.primary),
                    const SizedBox(height: 8),
                    Text(
                      'Seçili cihaz veya kullanıcıyla tek dokunuşla görüntülü konuşun, '
                      'Mac ekranını veya ortamı izleyin ya da kamera açmadan yalnızca dinleyin.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 16),
                    if (_loading)
                      const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
                    else if (_error != null)
                      Column(
                        children: [
                          Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
                          const SizedBox(height: 8),
                          OutlinedButton(onPressed: _load, child: const Text('Tekrar Dene')),
                        ],
                      )
                    else ...[
                      DropdownButtonFormField<Map<String, dynamic>>(
                        initialValue: _target,
                        decoration: const InputDecoration(
                          labelText: 'Aranacak kişi / cihaz',
                          prefixIcon: Icon(Icons.devices_rounded),
                          border: OutlineInputBorder(),
                        ),
                        items: [
                          for (final u in _users)
                            DropdownMenuItem(
                              value: u,
                              child: Text(
                                '${u['firstName'] ?? ''} ${u['lastName'] ?? ''}'.trim().isNotEmpty
                                    ? '${'${u['firstName'] ?? ''} ${u['lastName'] ?? ''}'.trim()} (@${u['username']} · #${u['id']})'
                                    : '${u['username']} (#${u['id']})',
                              ),
                            ),
                        ],
                        onChanged: _pick,
                        menuMaxHeight: 320,
                      ),
                      const SizedBox(height: 20),
                      FilledButton.icon(
                        key: const ValueKey('mac_camera_talk'),
                        onPressed: inCall ? null : () => _start(video: true, recvOnly: false, callMode: 'VIDEO'),
                        style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                        icon: const Icon(Icons.videocam_rounded),
                        label: const Text('Görüntülü Konuş'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Karşılıklı: bu telefonun kamerası ve mikrofonu da açılır, karşı tarafta görüntünüz '
                        'görünür (~11 MB/dk).',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted.color),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.tonalIcon(
                        key: const ValueKey('mac_camera_watch_talk'),
                        onPressed: inCall ? null : () => _start(video: false, recvOnly: false),
                        style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                        icon: const Icon(Icons.mic_rounded),
                        label: const Text('İzle ve Konuş'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Karşı tarafı izlerken sesiniz gider, bu telefonun kamerası kapalı kalır (~4 MB/dk).',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted.color),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton.icon(
                        key: const ValueKey('mac_camera_watch'),
                        onPressed: inCall ? null : () => _start(video: false, recvOnly: true),
                        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                        icon: const Icon(Icons.visibility_rounded),
                        label: const Text('İzle ve Dinle'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Bu telefondan ses ya da görüntü gönderilmez; karşı tarafın kamerası ve mikrofonu '
                        'dinlenir (~4 MB/dk).',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted.color),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton.icon(
                        key: const ValueKey('mac_camera_listen'),
                        onPressed: inCall
                            ? null
                            : () => _start(video: false, recvOnly: true, receiveVideo: false, callMode: 'AUDIO_ONLY'),
                        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                        icon: const Icon(Icons.hearing_rounded),
                        label: const Text('Sadece Dinle'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Yalnızca karşı tarafın mikrofonu dinlenir; iki tarafın da kamerası açılmaz (~0.3 MB/dk).',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted.color),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton.icon(
                        key: const ValueKey('mac_camera_screen'),
                        onPressed: inCall
                            ? null
                            : () => _start(video: false, recvOnly: true, receiveVideo: true, callMode: 'SCREEN'),
                        style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                        icon: const Icon(Icons.desktop_mac_rounded),
                        label: const Text('Ekranı İzle'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Kamera açılmadan Mac ekranı ve ortam sesi canlı izlenir; yakınlaştırma destekli (~5 MB/dk).',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted.color),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (inCall) ...[
              const SizedBox(height: 8),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.phone_in_talk_rounded),
                  title: Text('Bağlantı sürüyor: ${call.peerName}'),
                  subtitle: Text(call.phase == CallPhase.active ? 'Bağlandı' : 'Bağlanıyor…'),
                  trailing: OutlinedButton(
                    onPressed: () => context.read<CallProvider>().end(),
                    child: const Text('Sonlandır'),
                  ),
                ),
              ),
            ],
            if (!_loading && _error == null && targetId != null && device != null) ...[
              const SizedBox(height: 12),
              _buildRemoteCard(theme, device, targetId),
              const SizedBox(height: 12),
              _buildSoundWatchCard(theme, device, targetId),
              const SizedBox(height: 12),
              _buildClipboardScreenshotCard(theme, device, targetId),
            ],
            if (_target == null && !_loading && _error == null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Aranacak kullanıcı bulunamadı. Yönetim panelinden kullanıcıları kontrol edin.',
                  style: theme.textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRemoteCard(ThemeData theme, MacDeviceProvider device, int targetId) {
    final s = device.status;
    final brightness = _pendingBrightness ?? s?.displayBrightness ?? 0.5;
    final keyboard = _pendingKeyboard ?? s?.keyboardBrightness ?? 0.0;
    final volume = _pendingVolume ?? s?.volume ?? 0.5;
    final muted = s?.muted ?? false;
    final caffeine = s?.caffeineEnabled ?? false;
    final privacy = s?.privacyMode ?? 'all';

    return Card(
      key: const ValueKey('mac_remote_card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.tune_rounded, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(child: Text('Mac Durum & Donanım Kumandası', style: theme.textTheme.titleMedium)),
                IconButton(
                  key: const ValueKey('mac_refresh_status'),
                  onPressed: () => device.requestStatus(targetId),
                  icon: device.loadingStatus
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh_rounded),
                  tooltip: 'Durumu Yenile',
                ),
              ],
            ),
            if (!device.connected) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.cloud_off_rounded, size: 16, color: theme.colorScheme.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Canlı bağlantı bekleniyor…',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
                ],
              ),
            ],
            if (s != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(
                    avatar: Icon(s.isCharging ? Icons.battery_charging_full_rounded : Icons.battery_std_rounded, size: 16),
                    label: Text(s.batteryPercent != null ? 'Pil %${s.batteryPercent}' : 'AC Güç'),
                  ),
                  Chip(
                    avatar: const Icon(Icons.memory_rounded, size: 16),
                    label: Text('CPU %${s.cpuPercent.round()}'),
                  ),
                  Chip(
                    avatar: const Icon(Icons.storage_rounded, size: 16),
                    label: Text('RAM ${s.ramUsedGb.toStringAsFixed(1)}/${s.ramTotalGb.round()} GB'),
                  ),
                  Chip(
                    avatar: const Icon(Icons.monitor_rounded, size: 16),
                    label: Text('${s.displayCount} Ekran'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Text('Ekran Işığı (%${(brightness * 100).round()})'),
            Row(
              children: [
                OutlinedButton(
                  key: const ValueKey('mac_brightness_zero'),
                  onPressed: () {
                    setState(() => _pendingBrightness = null);
                    device.setBrightness(targetId, 0);
                  },
                  child: const Text('%0'),
                ),
                Expanded(
                  child: Slider(
                    value: brightness.clamp(0.0, 1.0),
                    onChanged: (v) => setState(() => _pendingBrightness = v),
                    onChangeEnd: (v) {
                      setState(() => _pendingBrightness = null);
                      device.setBrightness(targetId, v);
                    },
                  ),
                ),
                OutlinedButton(
                  key: const ValueKey('mac_brightness_full'),
                  onPressed: () {
                    setState(() => _pendingBrightness = null);
                    device.setBrightness(targetId, 1);
                  },
                  child: const Text('%100'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text('Klavye Işığı (%${(keyboard * 100).round()})'),
            Row(
              children: [
                OutlinedButton(
                  key: const ValueKey('mac_kb_zero'),
                  onPressed: () {
                    setState(() => _pendingKeyboard = null);
                    device.setKeyboardLight(targetId, 0);
                  },
                  child: const Text('%0'),
                ),
                Expanded(
                  child: Slider(
                    value: keyboard.clamp(0.0, 1.0),
                    onChanged: (v) => setState(() => _pendingKeyboard = v),
                    onChangeEnd: (v) {
                      setState(() => _pendingKeyboard = null);
                      device.setKeyboardLight(targetId, v);
                    },
                  ),
                ),
                OutlinedButton(
                  key: const ValueKey('mac_kb_full'),
                  onPressed: () {
                    setState(() => _pendingKeyboard = null);
                    device.setKeyboardLight(targetId, 1);
                  },
                  child: const Text('%100'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text('Hoparlör Sesi (%${(volume * 100).round()})'),
            Row(
              children: [
                IconButton.outlined(
                  key: const ValueKey('mac_mute_toggle'),
                  onPressed: () => device.setMuted(targetId, !muted),
                  icon: Icon(muted ? Icons.volume_off_rounded : Icons.volume_up_rounded),
                  tooltip: muted ? 'Sesi Aç' : 'Sustur',
                ),
                Expanded(
                  child: Slider(
                    value: volume.clamp(0.0, 1.0),
                    onChanged: (v) => setState(() => _pendingVolume = v),
                    onChangeEnd: (v) {
                      setState(() => _pendingVolume = null);
                      device.setVolume(targetId, v);
                    },
                  ),
                ),
                IconButton.outlined(
                  key: const ValueKey('mac_media_toggle'),
                  onPressed: () => device.toggleMedia(targetId),
                  icon: const Icon(Icons.play_arrow_rounded),
                  tooltip: 'Medya Oynat / Durdur',
                ),
              ],
            ),
            const Divider(height: 24),
            SwitchListTile(
              key: const ValueKey('mac_caffeine_toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Uykuyu Engelle (Caffeine)'),
              subtitle: const Text('Mac ve ekran uyanık kalır'),
              value: caffeine,
              onChanged: (v) => device.setCaffeine(targetId, v),
            ),
            const SizedBox(height: 8),
            const Text('Gizlilik Modu'),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('Tümü'),
                  selected: privacy == 'all',
                  onSelected: (_) => device.setPrivacyMode(targetId, 'all'),
                ),
                ChoiceChip(
                  label: const Text('Yalnız Ses'),
                  selected: privacy == 'audioOnly',
                  onSelected: (_) => device.setPrivacyMode(targetId, 'audioOnly'),
                ),
                ChoiceChip(
                  label: const Text('30 dk DND'),
                  selected: privacy == 'dnd',
                  onSelected: (_) => device.setPrivacyMode(targetId, 'dnd', dndMinutes: 30),
                ),
              ],
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const ValueKey('mac_lock_screen'),
              onPressed: () => _confirmLockScreen(device, targetId),
              icon: const Icon(Icons.lock_rounded),
              label: const Text('Mac Ekranını Kilitle'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSoundWatchCard(ThemeData theme, MacDeviceProvider device, int targetId) {
    final s = device.status;
    final enabled = s?.soundWatchEnabled ?? false;
    final threshold = _pendingThresholdDb ?? s?.soundThresholdDb ?? -28.0;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.sensors_rounded, color: theme.colorScheme.secondary),
                const SizedBox(width: 8),
                Expanded(child: Text('Nöbet Modu (Ortam Ses Algılama)', style: theme.textTheme.titleMedium)),
              ],
            ),
            SwitchListTile(
              key: const ValueKey('mac_sound_watch_toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Ses Algılamayı Aç'),
              subtitle: const Text('Eşik üstü seste bildirim gönderir ve tek dokunuşla dinleme sunar'),
              value: enabled,
              onChanged: (v) => device.setSoundWatch(targetId, enabled: v),
            ),
            Text('Hassasiyet Eşiği: ${threshold.round()} dB'),
            Slider(
              min: -50,
              max: -10,
              divisions: 40,
              value: threshold.clamp(-50.0, -10.0),
              onChanged: (v) => setState(() => _pendingThresholdDb = v),
              onChangeEnd: (v) {
                setState(() => _pendingThresholdDb = null);
                device.setSoundWatch(targetId, thresholdDb: v);
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClipboardScreenshotCard(ThemeData theme, MacDeviceProvider device, int targetId) {
    final bytes = device.screenshotBytes;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.content_paste_rounded, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(child: Text('Pano Paylaşımı & Ekran Görüntüsü', style: theme.textTheme.titleMedium)),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Telefon ve Mac arasında kopyalanan metin/linki anında aktarır veya Mac ekranının fotoğrafını çeker.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurface.withValues(alpha: 0.7)),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('mac_clipboard_input'),
              controller: _clipboardController,
              decoration: const InputDecoration(
                labelText: 'Mac panosuna gönderilecek metin / link',
                border: OutlineInputBorder(),
              ),
              minLines: 1,
              maxLines: 3,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const ValueKey('mac_clipboard_send'),
                    onPressed: () {
                      final text = _clipboardController.text;
                      if (text.isEmpty) return;
                      device.sendClipboard(targetId, text);
                      showAppSnackBar(context, 'Metin Mac panosuna gönderildi.');
                    },
                    icon: const Icon(Icons.upload_rounded),
                    label: const Text('Panoya Gönder'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('mac_clipboard_get'),
                    onPressed: () => device.fetchClipboard(targetId),
                    icon: const Icon(Icons.download_rounded),
                    label: const Text('Mac Panosunu Al'),
                  ),
                ),
              ],
            ),
            if (device.remoteClipboard != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        device.remoteClipboard!.isEmpty ? '(Mac panosu boş)' : device.remoteClipboard!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      onPressed: device.remoteClipboard!.isEmpty
                          ? null
                          : () {
                              Clipboard.setData(ClipboardData(text: device.remoteClipboard!));
                              showAppSnackBar(context, 'Telefona kopyalandı.');
                            },
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      tooltip: 'Kopyala',
                    ),
                  ],
                ),
              ),
            ],
            const Divider(height: 24),
            OutlinedButton.icon(
              key: const ValueKey('mac_screenshot_btn'),
              onPressed: device.loadingScreenshot ? null : () => device.requestScreenshot(targetId),
              icon: device.loadingScreenshot
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.screenshot_monitor_rounded),
              label: const Text('Anlık Ekran Görüntüsü Al'),
            ),
            if (device.screenshotError != null) ...[
              const SizedBox(height: 8),
              Text(device.screenshotError!, style: TextStyle(color: theme.colorScheme.error)),
            ],
            if (bytes != null) ...[
              const SizedBox(height: 10),
              GestureDetector(
                onTap: () => _openScreenshotViewer(bytes),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Image.memory(bytes, height: 180, width: double.infinity, fit: BoxFit.cover),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
