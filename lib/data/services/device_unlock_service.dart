import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:path_provider/path_provider.dart';


typedef DirectoryProvider = Future<Directory> Function();

class DeviceUnlockException implements Exception {
  const DeviceUnlockException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DeviceUnlockService {
  DeviceUnlockService({
    FlutterSecureStorage? storage,
    LocalAuthentication? authentication,
    DirectoryProvider? directoryProvider,
  }) : _storage = storage ?? const FlutterSecureStorage(),
       _authentication = authentication ?? LocalAuthentication(),
       _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  static const _storageKey = 'pine_vault_device_unlock_key_v1';
  static const _markerFileName = 'device_unlock.json';
  static const _macChannel = MethodChannel(
    'app.pinevault.client/device_unlock_macos',
  );

  // 1.2.7 修复：不再使用 AndroidOptions.biometric()。
  //
  // flutter_secure_storage 11.0.0 的 biometric() 工厂会把 key/storage 算法
  // 强制定为 AES_GCM_NoPadding，并且 resetOnError 与
  // migrateOnAlgorithmChange 默认都是 true。在该配置下，KeyStore 抛出的
  // UserNotAuthenticatedException（InvalidKeyException 的子类）会被插件
  // 当作 "key mismatch"，进入 handleKeyMismatch()，迁移失败后再执行
  // deleteAllDataAndKeys()，而该方法结尾会重新调用
  // initializeStorageCipher()。只要底层的 KeyStore/认证条件没有变化，
  // 这里就会无限递归，每轮还会拼接 Log.e 字符串，最终 256MB 堆 OOM。
  // 现象就是：开启指纹解锁立刻卡死/闪退，device_unlock.json 永远写不出来。
  //
  // 因此这里改为普通配置 + local_auth 自行认证：
  // - key 不再绑定 setUserAuthenticationRequired，杜绝 UserNotAuthenticated；
  // - 显式关闭 resetOnError / migrateOnAlgorithmChange，阻断删除-重建递归；
  // - 使用新的 storageNamespace，绕开设备上已经写坏的旧命名空间状态。
  static const _androidStorageNamespace = 'pine_vault_device_unlock_v2';
  static const _androidOptions = AndroidOptions(
    resetOnError: false,
    migrateOnAlgorithmChange: false,
    migrateWithBackup: false,
    enforceBiometrics: false,
    keyCipherAlgorithm:
        KeyCipherAlgorithm.RSA_ECB_OAEPwithSHA_256andMGF1Padding,
    storageCipherAlgorithm: StorageCipherAlgorithm.AES_GCM_NoPadding,
    storageNamespace: _androidStorageNamespace,
  );
  static const _iosOptions = IOSOptions(
    accessibility: KeychainAccessibility.passcode,
    accessControlFlags: [AccessControlFlag.userPresence],
    synchronizable: false,
    label: '松匣设备解锁',
  );
  static const _macOptions = MacOsOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
    accessControlFlags: [AccessControlFlag.userPresence],
    synchronizable: false,
    usesDataProtectionKeychain: false,
    label: '松匣设备解锁',
  );

  /// 认证结果的进程内复用窗口，避免一次解锁流程里连续弹多次生物识别。
  static const _authGrace = Duration(seconds: 60);

  /// 安全存储的硬超时：即使底层 KeyStore 卡住也要把控制权交回 UI。
  static const _storageTimeout = Duration(seconds: 20);

  final FlutterSecureStorage _storage;
  final LocalAuthentication _authentication;
  final DirectoryProvider _directoryProvider;
  DateTime? _lastAuthAt;

  bool get platformSupported =>
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isMacOS ||
      Platform.isWindows;

  Future<bool> isAvailable() async {
    if (!platformSupported) return false;
    try {
      if (Platform.isMacOS) {
        return await _macChannel.invokeMethod<bool>('isAvailable') ?? false;
      }
      return await _authentication.isDeviceSupported();
    } on Object {
      return false;
    }
  }

  Future<bool> isEnabledFor(String vaultId) async {
    final marker = await _readMarker();
    return marker?['version'] == 1 && marker?['vaultId'] == vaultId;
  }

  Future<void> enable({
    required String vaultId,
    required Uint8List vaultKey,
  }) async {
    if (!await isAvailable()) {
      throw const DeviceUnlockException('当前设备没有可用的系统验证方式');
    }
    // Android 也改为先走 local_auth：安全存储的 key 不再绑定用户认证，
    // 认证责任由本服务承担，不再依赖插件内部的 BiometricPrompt。
    if (!Platform.isMacOS &&
        !await _authenticate('验证身份以开启设备验证解锁')) {
      throw const DeviceUnlockException('设备验证已取消');
    }

    if (Platform.isMacOS) {
      try {
        await _macChannel.invokeMethod<void>('enable', {
          'vaultId': vaultId,
          'vaultKey': vaultKey,
        });
        await _writeMarker(vaultId);
        return;
      } catch (error) {
        await _deleteStoredKey();
        throw DeviceUnlockException(_readableStorageError(error));
      }
    }

    final payload = jsonEncode({
      'version': 1,
      'vaultId': vaultId,
      'vaultKey': base64Encode(vaultKey),
    });
    try {
      await _storage
          .write(
            key: _storageKey,
            value: payload,
            aOptions: _androidOptions,
            iOptions: _iosOptions,
            mOptions: _macOptions,
          )
          .timeout(_storageTimeout);
      _lastAuthAt = DateTime.now();
      await _writeMarker(vaultId);
    } catch (error) {
      try {
        await _deleteStoredKey();
      } on Object {
        // 忽略清理阶段的二次失败，优先把原始错误抛给上层。
      }
      throw DeviceUnlockException(_readableStorageError(error));
    }
  }

  Future<Uint8List> readVaultKey(
    String vaultId, {
    bool requireFreshAuthentication = false,
  }) async {
    if (!await isEnabledFor(vaultId)) {
      throw const DeviceUnlockException('本机尚未开启设备验证解锁');
    }
    if (Platform.isMacOS) {
      try {
        final rawKey = await _macChannel.invokeMethod<Uint8List>('read', {
          'vaultId': vaultId,
        });
        if (rawKey == null) {
          throw const DeviceUnlockException('设备解锁信息已失效，请使用主密码重新绑定');
        }
        return Uint8List.fromList(rawKey);
      } on DeviceUnlockException {
        rethrow;
      } catch (error) {
        throw DeviceUnlockException(_readableStorageError(error));
      }
    }
    if (Platform.isWindows && !await _authenticate('验证身份以解锁松匣')) {
      throw const DeviceUnlockException('设备验证已取消');
    }
    if (Platform.isAndroid &&
        !await _ensureAuthenticated(
          '验证身份以解锁松匣',
          force: requireFreshAuthentication,
        )) {
      throw const DeviceUnlockException('设备验证已取消');
    }

    try {
      final encoded = await _storage
          .read(
            key: _storageKey,
            aOptions: _androidOptions,
            iOptions: _iosOptions,
            mOptions: _macOptions,
          )
          .timeout(_storageTimeout);
      if (encoded == null) {
        throw const DeviceUnlockException('设备解锁信息已失效，请使用主密码重新绑定');
      }
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != 1 ||
          decoded['vaultId'] != vaultId ||
          decoded['vaultKey'] is! String) {
        throw const DeviceUnlockException('设备解锁信息与当前密码库不匹配');
      }
      _lastAuthAt = DateTime.now();
      return base64Decode(decoded['vaultKey'] as String);
    } on DeviceUnlockException {
      rethrow;
    } catch (error) {
      throw DeviceUnlockException(_readableStorageError(error));
    }
  }

  Future<void> disable() async {
    try {
      await _deleteStoredKey();
      final marker = await _markerFile();
      if (await marker.exists()) await marker.delete();
      _lastAuthAt = null;
    } catch (error) {
      throw DeviceUnlockException(_readableStorageError(error));
    }
  }

  Future<bool> _ensureAuthenticated(String reason, {bool force = false}) async {
    final last = _lastAuthAt;
    if (!force && last != null && DateTime.now().difference(last) < _authGrace) {
      return true;
    }
    final ok = await _authenticate(reason);
    if (ok) _lastAuthAt = DateTime.now();
    return ok;
  }

  Future<bool> _authenticate(String reason) async {
    try {
      return await _authentication.authenticate(
        localizedReason: reason,
        sensitiveTransaction: true,
      );
    } on PlatformException catch (error) {
      throw DeviceUnlockException(
        error.message?.trim().isNotEmpty == true
            ? error.message!
            : '无法调用系统设备验证',
      );
    } on LocalAuthException catch (error) {
      throw DeviceUnlockException(
        error.description?.trim().isNotEmpty == true
            ? error.description!
            : '无法调用系统设备验证',
      );
    }
  }

  Future<void> _deleteStoredKey() async {
    if (Platform.isMacOS) {
      await _macChannel.invokeMethod<void>('disable');
      return;
    }
    await _storage
        .delete(
          key: _storageKey,
          aOptions: _androidOptions,
          iOptions: _iosOptions,
          mOptions: _macOptions,
        )
        .timeout(_storageTimeout);
  }

  Future<Map<String, dynamic>?> _readMarker() async {
    try {
      final file = await _markerFile();
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeMarker(String vaultId) async {
    final file = await _markerFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({'version': 1, 'vaultId': vaultId}),
      flush: true,
    );
  }

  Future<File> _markerFile() async {
    final support = await _directoryProvider();
    return File('${support.path}/PineVault/$_markerFileName');
  }

  String _readableStorageError(Object error) {
    if (error is TimeoutException) {
      return '设备安全存储无响应，请重新打开应用后使用主密码解锁';
    }
    if (error is PlatformException) {
      final message = error.message?.trim();
      if (error.code == 'device_unavailable') {
        return '此 Mac 没有可用的 Secure Enclave';
      }
      if (error.code == 'authentication_failed') {
        return '设备验证失败或已取消';
      }
      if (error.code == 'binding_invalid') {
        return '设备解锁信息已失效，请使用主密码重新绑定';
      }
      if (error.code == '-34018' || message?.contains('-34018') == true) {
        return 'macOS 设备安全存储权限未生效，请重新启动应用后再试';
      }
      final normalized = message?.toLowerCase() ?? '';
      if (normalized.contains('cancel') || normalized.contains('canceled')) {
        return '设备验证已取消';
      }
      if (Platform.isAndroid &&
          (normalized.contains('key') ||
              normalized.contains('keystore') ||
              normalized.contains('cipher') ||
              normalized.contains('padding'))) {
        return '设备安全存储已失效，请关闭设备验证解锁后重新开启';
      }
    }
    return '设备安全存储不可用，请使用主密码解锁';
  }
}
