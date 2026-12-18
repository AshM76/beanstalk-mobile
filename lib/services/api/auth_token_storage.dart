import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Platform-secure storage for the three auth values: session token (JWT),
/// user id, and display name. iOS Keychain; Android Keystore-backed storage.
///
/// Only those three live here. The user's PASSWORD is never stored — not
/// here, not anywhere: the token alone keeps a session signed in.
/// Non-sensitive app state (profile_display_name, feature flags, ...) stays
/// in SharedPreferences.
class AuthTokenStorage {
  AuthTokenStorage._();
  static final AuthTokenStorage instance = AuthTokenStorage._();

  static const kJwt = 'api_jwt';
  static const kUserId = 'api_user_id';
  static const kUserName = 'api_user_name';
  static const _authKeys = [kJwt, kUserId, kUserName];

  // first_unlock: readable any time after the device's first unlock since
  // boot, which covers every launch path this app has.
  static const _secure = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  /// Widget tests run without platform channels; this swaps the Keychain for
  /// a process-local map so init()/setAuth()/logout() work unchanged.
  static Map<String, String>? _testStore;
  static void useInMemoryForTesting() => _testStore = <String, String>{};

  Future<String?> read(String key) async {
    final t = _testStore;
    if (t != null) return t[key];
    try {
      return await _secure.read(key: key);
    } catch (_) {
      // A keychain/keystore read can fail (e.g. right after a backup
      // restore). Treat it as signed-out instead of crashing before the
      // first frame; the user re-authenticates once.
      return null;
    }
  }

  Future<void> write(String key, String value) async {
    final t = _testStore;
    if (t != null) {
      t[key] = value;
      return;
    }
    try {
      await _secure.write(key: key, value: value);
    } catch (_) {}
  }

  Future<void> delete(String key) async {
    final t = _testStore;
    if (t != null) {
      t.remove(key);
      return;
    }
    try {
      await _secure.delete(key: key);
    } catch (_) {}
  }

  Future<void> deleteAll() async {
    for (final k in _authKeys) {
      await delete(k);
    }
  }

  /// One-time upgrade path: builds before secure storage kept these three in
  /// SharedPreferences. If the plaintext copies are still there, move them
  /// into secure storage (unless a newer secure session already exists) and
  /// delete the plaintext — so a tester with a still-valid token is never
  /// forced to re-login by the upgrade, and the token stops living in plain
  /// text either way.
  Future<void> migrateLegacyAuth(SharedPreferences prefs) async {
    final legacy = {for (final k in _authKeys) k: prefs.getString(k)};
    if (legacy.values.every((v) => v == null)) return;
    final existingJwt = await read(kJwt);
    if (existingJwt == null || existingJwt.isEmpty) {
      for (final e in legacy.entries) {
        final v = e.value;
        if (v != null && v.isNotEmpty) await write(e.key, v);
      }
    }
    for (final k in _authKeys) {
      await prefs.remove(k);
    }
  }
}
