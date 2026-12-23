import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import 'package:muop_agent/core/storage/local_config_store.dart';

/// Kho lưu trữ mã hóa AES-256-GCM (file quyền 0600 trong thư mục riêng của ứng dụng)
/// cho Access Token, Refresh Token, Edge_Token và Private Key Ed25519.
/// Không phụ thuộc libsecret/jsoncpp để build sạch trên Linux/Android/macOS/iOS/test.
class SecureCredentialStore {
  SecureCredentialStore._();

  static const String _vaultFile = 'muop_proxy_vault.enc';
  static const String _keyFile = 'muop_proxy_vault.key';
  static final AesGcm _aesGcm = AesGcm.with256bits();

  @visibleForTesting
  static Map<String, dynamic>? memoryOverride;

  static final Map<String, dynamic> _testFallbackMemory = <String, dynamic>{};

  static bool get _isFlutterTest =>
      !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

  static bool get isUsingMemoryStore =>
      memoryOverride != null || _isFlutterTest;

  static Future<SecretKey> _loadOrCreateVaultKey() async {
    final dir = await LocalConfigStore.resolveConfigDir();
    final keyFile = File('${dir.path}/$_keyFile');
    if (await keyFile.exists()) {
      final raw = (await keyFile.readAsString()).trim();
      final bytes = base64Url.decode(base64Url.normalize(raw));
      if (bytes.length == 32) {
        return SecretKey(bytes);
      }
    }
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    await dir.create(recursive: true);
    final tmp = File('${keyFile.path}.tmp');
    await tmp.writeAsString(base64UrlEncode(bytes));
    await _chmod600(tmp.path);
    await tmp.rename(keyFile.path);
    return SecretKey(bytes);
  }

  static Future<void> _chmod600(String path) async {
    if (kIsWeb || Platform.isWindows) return;
    try {
      await Process.run('chmod', ['600', path]);
    } catch (_) {}
  }

  static Future<Map<String, dynamic>> readVault() async {
    if (memoryOverride != null) {
      return Map<String, dynamic>.from(memoryOverride!);
    }
    if (_isFlutterTest) {
      return Map<String, dynamic>.from(_testFallbackMemory);
    }
    if (kIsWeb) return <String, dynamic>{};
    try {
      final dir = await LocalConfigStore.resolveConfigDir();
      final file = File('${dir.path}/$_vaultFile');
      if (!await file.exists()) return <String, dynamic>{};
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map<String, dynamic>) return <String, dynamic>{};
      final nonce = base64Url.decode(base64Url.normalize('${raw['n'] ?? ''}'));
      final ct = base64Url.decode(base64Url.normalize('${raw['c'] ?? ''}'));
      final mac = base64Url.decode(base64Url.normalize('${raw['m'] ?? ''}'));
      final key = await _loadOrCreateVaultKey();
      final clear = await _aesGcm.decrypt(
        SecretBox(ct, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
      );
      final decoded = jsonDecode(utf8.decode(clear));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return <String, dynamic>{};
  }

  static Future<void> writeVault(Map<String, dynamic> data) async {
    if (memoryOverride != null) {
      memoryOverride = Map<String, dynamic>.from(data);
      return;
    }
    if (_isFlutterTest) {
      _testFallbackMemory
        ..clear()
        ..addAll(data);
      return;
    }
    if (kIsWeb) return;
    final dir = await LocalConfigStore.resolveConfigDir();
    await dir.create(recursive: true);
    final key = await _loadOrCreateVaultKey();
    final clear = utf8.encode(jsonEncode(data));
    final box = await _aesGcm.encrypt(clear, secretKey: key);
    final payload = jsonEncode({
      'v': 1,
      'n': base64UrlEncode(box.nonce),
      'c': base64UrlEncode(box.cipherText),
      'm': base64UrlEncode(box.mac.bytes),
    });
    final file = File('${dir.path}/$_vaultFile');
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(payload);
    await _chmod600(tmp.path);
    await tmp.rename(file.path);
  }
}
