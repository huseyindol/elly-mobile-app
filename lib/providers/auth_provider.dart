import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/login_response.dart';
import '../services/api_service.dart';
import '../services/user_admin.dart';

class AuthProvider with ChangeNotifier {
  final ApiService _apiService;
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  AuthProvider({ApiService? apiService}) : _apiService = apiService ?? ApiService() {
    ApiService.onSessionExpired = () => logout(revokeRemote: false);
  }

  static const _savedPasswordKey = 'savedPassword';

  bool _isLoading = false;
  bool _isAuthenticated = false;
  String? _errorMessage;
  LoginResponse? _currentUser;

  // 2FA second step: set while waiting for the 6-digit code.
  String? _mfaToken;
  String? _mfaTenantId;
  String? _pendingMfaPassword;

  // null = not loaded yet (or failed before any load) → UI hides gated actions.
  Set<String>? _permissions;
  List<String> _roles = const [];
  String? _permissionsError;
  bool _permissionsLoading = false;

  // GET /users/me (DtoUserResponse); null until loaded — the login response has only the username.
  Map<String, dynamic>? _profile;

  String? _tenantId;
  String? _cachedUsername;
  int? _cachedUserId;

  bool get isLoading => _isLoading;
  bool get isAuthenticated => _isAuthenticated;
  String? get errorMessage => _errorMessage;
  LoginResponse? get currentUser => _currentUser;
  bool get mfaPending => _mfaToken != null;
  bool get permissionsLoaded => _permissions != null;
  String? get permissionsError => _permissionsError;

  /// Role names (SUPER_ADMIN, ADMIN, …). Gating uses permissions; roles only where the backend itself checks a
  /// role: the user-management hierarchy ([roleLevel]) and `ROLE_SUPER_ADMIN` endpoints (storage quota limit).
  List<String> get roles => _roles;

  /// Highest role level (SUPER_ADMIN 4 … VIEWER 1; unknown/none 1 = most restrictive), admin `useMyRoleLevel`.
  int get roleLevel => maxRoleLevel(_roles);

  /// Sorted `<module>:<action>` keys (profile "İzinler").
  List<String> get permissions => (_permissions?.toList() ?? <String>[])..sort();

  Map<String, dynamic>? get profile => _profile;

  /// Own id and roles are known. User-management self guards and the role hierarchy fail closed without them
  /// (an unknown id cannot tell the own row; no roles = level 1).
  bool get identityKnown => userId != null && _roles.isNotEmpty;

  /// Signed-in user's id (self-action guards); from the profile, else the login response or persisted cache.
  int? get userId => (_profile?['id'] as num?)?.toInt() ?? int.tryParse(_currentUser?.userId ?? '') ?? _cachedUserId;

  /// Signed-in user's username; from the profile, else the login response or persisted cache; null while
  /// unknown (user-specific items stay hidden — fail-closed).
  String? get username {
    final fromProfile = _profile?['username']?.toString();
    if (fromProfile != null && fromProfile.isNotEmpty) return fromProfile;
    final fromLogin = _currentUser?.username;
    if (fromLogin != null && fromLogin.isNotEmpty) return fromLogin;
    return (_cachedUsername != null && _cachedUsername!.isNotEmpty) ? _cachedUsername : null;
  }

  /// Tenant of the signed-in session (`tenant1`); null when signed out. User ids are numbered per tenant
  /// database, so every per-user WebSocket topic must carry the tenant
  /// (`/topic/tenant/{tenantId}/user/{userId}/…`).
  String? get tenantId => _tenantId;

  /// Drawer / dashboard name: "Ad Soyad" (admin sidebar), else the username; '' while unknown.
  String get displayName {
    final name = displayNameOf(_profile);
    return name.isNotEmpty ? name : (_currentUser?.username ?? _cachedUsername ?? '');
  }

  /// GET /users/me. Errors are swallowed (callers that show the profile use [fetchProfile]); the drawer then
  /// falls back to the login username.
  Future<void> loadProfile() async {
    try {
      await fetchProfile();
    } catch (_) {}
  }

  /// GET /users/me → [profile] (throws on failure).
  Future<Map<String, dynamic>> fetchProfile() async {
    final data = await _apiService.get('/users/me');
    setProfile(Map<String, dynamic>.from(data as Map));
    return _profile!;
  }

  /// After PUT /users/me: the response is the new profile.
  void setProfile(Map<String, dynamic> profile) {
    if (!_isAuthenticated) return; // a late response after logout must not resurrect the old user
    _profile = profile;
    final uname = profile['username']?.toString();
    if (uname != null && uname.isNotEmpty) {
      _cachedUsername = uname;
      unawaited(_secureStorage.write(key: 'cachedUsername', value: uname));
    }
    final uid = (profile['id'] as num?)?.toInt();
    if (uid != null) {
      _cachedUserId = uid;
      unawaited(_secureStorage.write(key: 'cachedUserId', value: '$uid'));
    }
    notifyListeners();
  }

  /// Same label as the admin sidebar profile card.
  String get roleLabel {
    for (final (role, label) in const [
      ('SUPER_ADMIN', 'Süper Admin'),
      ('ADMIN', 'Admin'),
      ('EDITOR', 'Editör'),
      ('VIEWER', 'Görüntüleyici'),
    ]) {
      if (_roles.contains(role)) return label;
    }
    return _roles.isNotEmpty ? _roles.first : 'Kullanıcı';
  }

  /// UI gating only; the backend enforces the same keys with @PreAuthorize.
  /// [action]: read | create | update | delete.
  bool can(String module, String action) => has('$module:$action');

  /// Full `<module>:<action>` key, e.g. `users:manage`.
  bool has(String permission) => _permissions?.contains(permission) ?? false;

  Future<void> checkAuthStatus() async {
    final token = await _secureStorage.read(key: 'accessToken');
    if (token != null) {
      _tenantId = await _secureStorage.read(key: 'tenantId');
      _cachedUsername = await _secureStorage.read(key: 'cachedUsername');
      final rawUid = await _secureStorage.read(key: 'cachedUserId');
      _cachedUserId = rawUid != null ? int.tryParse(rawUid) : null;
      _isAuthenticated = true;
      notifyListeners();
      await _apiService.ensureFreshToken();
      if (!_isAuthenticated) return;
      await Future.wait([loadPermissions(), loadProfile()]);
    }
    notifyListeners();
  }

  /// GET /users/me/permissions. On failure the last known set is kept (if any) and
  /// [permissionsError] is set so the UI can offer a retry.
  Future<void> loadPermissions() async {
    if (_permissionsLoading) return;
    _permissionsLoading = true;
    _permissionsError = null; // back to the spinner while retrying
    notifyListeners();
    try {
      final data = await _apiService.get('/users/me/permissions');
      final list = (data is Map ? data['permissions'] as List? : null) ?? const [];
      _permissions = list.map((e) => e.toString()).toSet();
      final roles = data is Map ? data['roles'] as List? : null;
      if (roles != null) _roles = roles.map((e) => e.toString()).toList();
      _permissionsError = null;
    } catch (e) {
      if (_isAuthenticated) _permissionsError = e.toString().replaceAll('Exception: ', '');
    }
    _permissionsLoading = false;
    notifyListeners();
  }

  Future<bool> login({required String usernameOrEmail, required String password, required String tenantId}) =>
      _authenticate(
        () => _apiService.post('/auth/login', {
          'usernameOrEmail': usernameOrEmail,
          'password': password,
          'tenantId': tenantId,
          'loginType': 'admin', // As requested, behaves like the admin panel
        }, tenantId: tenantId),
        tenantId,
        sessionPassword: password,
      );

  /// Second login step for 2FA users: POST /auth/mfa/verify with the login's mfaToken.
  Future<bool> verifyMfa(String code) {
    final tenantId = _mfaTenantId!;
    return _authenticate(
      () => _apiService.post('/auth/mfa/verify', {'mfaToken': _mfaToken, 'code': code}, tenantId: tenantId),
      tenantId,
      sessionPassword: _pendingMfaPassword,
    );
  }

  /// Leave the code step and return to the credentials form.
  void cancelMfa() {
    _mfaToken = null;
    _mfaTenantId = null;
    _pendingMfaPassword = null;
    _errorMessage = null;
    notifyListeners();
  }

  /// Reads the current session's password from OS-encrypted secure storage (Keychain / Keystore),
  /// if saved on sign-in or password change. Returns null when signed out or not yet stored.
  Future<String?> readSavedPassword() async {
    if (!_isAuthenticated) return null;
    final saved = await _secureStorage.read(key: _savedPasswordKey);
    return (saved != null && saved.isNotEmpty) ? saved : null;
  }

  /// Updates the session password in OS-encrypted secure storage after a successful password change.
  Future<void> saveSessionPassword(String password) async {
    if (!_isAuthenticated || password.isEmpty) return;
    await _secureStorage.write(key: _savedPasswordKey, value: password);
  }

  Future<bool> _authenticate(
    Future<dynamic> Function() request,
    String tenantId, {
    String? sessionPassword,
  }) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final user = LoginResponse.fromJson(Map<String, dynamic>.from(await request() as Map));
      _currentUser = user;

      if (user.mfaRequired) {
        _mfaToken = user.mfaToken;
        _mfaTenantId = tenantId;
        _pendingMfaPassword = sessionPassword;
        if (_mfaToken == null) _errorMessage = '2FA doğrulama token\'ı alınamadı.';
        _isLoading = false;
        notifyListeners();
        return false;
      }

      await _secureStorage.write(key: 'accessToken', value: user.token);
      await _secureStorage.write(key: 'refreshToken', value: user.refreshToken);
      await _secureStorage.write(key: 'tenantId', value: tenantId);
      if (sessionPassword != null && sessionPassword.isNotEmpty) {
        await _secureStorage.write(key: _savedPasswordKey, value: sessionPassword);
      }
      if (user.expiredDate != null) {
        await _secureStorage.write(key: 'tokenExpiresAt', value: '${user.expiredDate}');
      }
      if (user.username.isNotEmpty) {
        _cachedUsername = user.username;
        await _secureStorage.write(key: 'cachedUsername', value: user.username);
      }
      final parsedId = int.tryParse(user.userId);
      if (parsedId != null) {
        _cachedUserId = parsedId;
        await _secureStorage.write(key: 'cachedUserId', value: '$parsedId');
      }

      _mfaToken = null;
      _mfaTenantId = null;
      _pendingMfaPassword = null;
      // Seed from the auth response so a failed permissions call still leaves a usable UI.
      _permissions = user.permissions?.toSet();
      _roles = user.roles ?? const [];
      _permissionsError = null;
      _tenantId = tenantId; // authenticated'dan ÖNCE: dinleyiciler aynı anda hem id hem tenant görür
      _isAuthenticated = true;
      await Future.wait([loadPermissions(), loadProfile()]);
      _isLoading = false;
      notifyListeners();
      return true;
    } catch (e) {
      _errorMessage = e.toString().replaceAll('Exception: ', '');
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<void> logout({bool revokeRemote = true}) async {
    String? accessToken;
    String? refreshToken;
    String? tenantId;
    if (revokeRemote) {
      accessToken = await _secureStorage.read(key: 'accessToken');
      refreshToken = await _secureStorage.read(key: 'refreshToken');
      tenantId = _tenantId ?? await _secureStorage.read(key: 'tenantId');
    }
    await _secureStorage.deleteAll();
    _isAuthenticated = false;
    _currentUser = null;
    _tenantId = null;
    _cachedUsername = null;
    _cachedUserId = null;
    _mfaToken = null;
    _mfaTenantId = null;
    _pendingMfaPassword = null;
    _permissions = null;
    _roles = const [];
    _permissionsError = null;
    _profile = null;
    notifyListeners();
    if (revokeRemote && accessToken != null && accessToken.isNotEmpty) {
      unawaited(
        _apiService.revokeSession(
          accessToken: accessToken,
          refreshToken: refreshToken,
          tenantId: tenantId,
        ),
      );
    }
  }
}
