/// Every STOMP destination the app uses — same ones as elly-admin `chat-ws-store.ts` (backend `ChatTopics`,
/// `ChatWebSocketController`, `NotificationPublisher`, `ChatMembershipNotifier`). Ids are validated before use
/// ([isUuid] / [isSafeTenantId]) so a value can never reach into another destination.
/// WebRTC call signalling (backend `CallSignalController` / `CallSessionService`, admin `call-store.ts`) uses the same
/// connection: call ids are UUIDs ([isUuid]) — the call screen only ever stores ids that passed it.
library;

final _uuid = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
final _tenant = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

/// Chat group / message ids are UUIDs.
bool isUuid(String? value) => value != null && _uuid.hasMatch(value);

/// Tenant ids are single path/destination segments (`tenant1`).
bool isSafeTenantId(String? value) => value != null && _tenant.hasMatch(value);

abstract final class StompDest {
  // ── Server → client (subscribe) ──
  static const presence = '/topic/presence';
  static const groupsNew = '/topic/groups/new';

  /// Body is the group id.
  static const groupsDeleted = '/topic/groups/deleted';

  /// `DtoChatWsError` of a rejected `/app/...` frame (sender only).
  static const chatErrors = '/user/queue/chat-errors';
  static const notifications = '/user/queue/notifications';
  static const notificationsUnreadCount = '/user/queue/notifications/unread-count';

  // Kullanıcıya özel konular TENANT'LI (`/topic/tenant/{tenantId}/user/{userId}/…`, backend `ChatTopics`):
  // kullanıcı numaraları her tenant veritabanında ayrı sayılır; tenant'sız eski kullanıcı konusu başka
  // tenant'taki aynı numaralı kullanıcıya da açık olduğundan sunucu onu kaldırdı. Çağıran tenant'ı önce
  // [isSafeTenantId] ile doğrular (bilinmiyorsa abone olunmaz); güvenli olmayan değer burada yakalanır.

  /// JOINED (with the group) / REMOVED events of the signed-in user (backend's primary path).
  static String membership(String tenantId, int userId) {
    assert(isSafeTenantId(tenantId), 'unsafe tenant id: $tenantId');
    return '/topic/tenant/$tenantId/user/$userId/membership';
  }

  /// WebRTC signals for the signed-in user (backend's primary path). The backend also copies every signal to
  /// `/user/queue/rtc`; that one is not subscribed — where it delivers, each signal would arrive twice.
  static String userRtc(String tenantId, int userId) {
    assert(isSafeTenantId(tenantId), 'unsafe tenant id: $tenantId');
    return '/topic/tenant/$tenantId/user/$userId/rtc';
  }

  /// Remote Mac device control & status signals (Mac agent ↔ mobile/panel).
  static String userDevice(String tenantId, int userId) {
    assert(isSafeTenantId(tenantId), 'unsafe tenant id: $tenantId');
    return '/topic/tenant/$tenantId/user/$userId/device';
  }

  static String group(String tenantId, String groupId) => '/topic/tenant/$tenantId/group/$groupId';
  static String typing(String tenantId, String groupId) => '/topic/tenant/$tenantId/group/$groupId/typing';
  static String read(String tenantId, String groupId) => '/topic/tenant/$tenantId/group/$groupId/read';
  static String bans(String tenantId, String groupId) => '/topic/tenant/$tenantId/group/$groupId/bans';

  // ── Client → server (send) ──
  static String sendTyping(String tenantId, String groupId) => '/app/tenant-chat/$tenantId/$groupId/typing';
  static String sendRead(String tenantId, String groupId) => '/app/tenant-chat/$tenantId/$groupId/read';

  /// `DtoCallStart {calleeUserId, groupId?}` — panel-to-panel call (same chat group skips the role hierarchy).
  static const rtcCall = '/app/rtc/call';
  static String rtcAnswer(String callId) => '/app/rtc/$callId/answer';
  static String rtcReject(String callId) => '/app/rtc/$callId/reject';
  static String rtcCancel(String callId) => '/app/rtc/$callId/cancel';
  static String rtcHangup(String callId) => '/app/rtc/$callId/hangup';

  /// `DtoCallSdp {sdpType, sdp}` / `DtoCallIce {candidate, sdpMid, sdpMLineIndex}`, relayed opaquely to the peer.
  static String rtcSdp(String callId) => '/app/rtc/$callId/sdp';
  static String rtcIce(String callId) => '/app/rtc/$callId/ice';

  /// `DtoDeviceRelayRequest {targetUserId, action, requestId?, payload?}` — admin-only device control relay.
  static const deviceRelay = '/app/device/relay';
}
