import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mclash/app/utils/did.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/path_utils.dart';
import 'package:path/path.dart' as path;

class SecureStorage {
  static FlutterSecureStorage? _storageInstance;
  static FlutterSecureStorage get _storage =>
      _storageInstance ??= _initStorage();

  static const String _desktopFileName = "session.secure";

  /// CBoard 账号会话令牌的键名（与 cboard_client.dart 保持一致）。
  static const String _cboardSessionKey = "mclash.cboard.session.v1";

  /// 老版本把会话存在钥匙串（flutter_secure_storage），新版本改成
  /// profileDir/session.secure。升级后若不回填，用户会「莫名其妙掉登录」：
  /// 接口返回「Token 无效或已过期」，连接闸门随之拒绝，界面上看起来就是
  /// 「需要联网校验、无法连接」。
  /// 迁移只做一次：完成后写 [_migratedFlag]。
  /// 否则会形成死循环——「退出登录清空会话 → 下次读取又从钥匙串搬回来」，
  /// 用户永远退不出去、也回不到登录页。
  static const String _migratedFlag = "mclash.secure.migrated.v1";

  /// 钥匙串时代由旧版本写入、启动时要迁移到本地文件的键。
  ///
  /// ⚠️ **启动路径只搬会话令牌**：flutter_secure_storage 在 macOS 上读钥匙串
  /// 可能等系统授权（弹框/超时），一次读 5 个键实测把启动从 40ms 拖到 **5 秒**
  /// （用户看到的就是"打开黑屏/没反应"）。设备标识（DID）与安装时间改成
  /// 首帧后异步、且带超时兜底地迁移（见 [migrateLegacyDidKeysAfterFirstFrame]）。
  static const List<String> _legacyKeysToMigrate = <String>[
    _cboardSessionKey,
  ];

  /// 首帧之后再迁移设备标识/安装时间这类非关键键（带超时，失败就下回再说）。
  ///
  /// DID 是授权租约的 HMAC 密钥（`mclash.entitlement.v1.<did>`）：迁移时漏掉它
  /// 会让旧租约签名失效（用户升级后看到「授权状态异常/套餐显示无效」）。
  /// 但绝不能放在启动路径上同步读钥匙串 —— 会卡住首帧。
  static Future<void> migrateLegacyDidKeysAfterFirstFrame() async {
    const keys = <String>[
      "ClashMiDevIdMacOS",
      "ClashMiDevId",
      "ClashMiInstallDateMacOS",
      "ClashMiInstallDate",
    ];
    try {
      final all = await _readAll();
      var migrated = 0;
      for (final key in keys) {
        if (all.containsKey(key)) {
          continue;
        }
        String? v;
        try {
          v = await _storage
              .read(key: key)
              .timeout(const Duration(milliseconds: 800));
        } catch (_) {
          continue;
        }
        if (v != null && v.isNotEmpty) {
          all[key] = v;
          migrated++;
        }
      }
      if (migrated > 0) {
        await _writeAll(all);
        Log.i("SecureStorage: 首帧后迁移 $migrated 个历史键（含设备标识）");
      }
      // 本次启动如果已经生成了新 DID（启动路径拿不到旧值），而钥匙串里找回了
      // 旧 DID，就采纳旧值：授权租约（HMAC 用 DID 当密钥）立刻恢复有效，
      // 用户不会看到「授权状态异常/套餐显示无效」。
      final legacyDid = all["ClashMiDevIdMacOS"] ?? all["ClashMiDevId"];
      if (Did.freshThisLaunch &&
          legacyDid != null &&
          legacyDid.isNotEmpty &&
          legacyDid != Did.cached) {
        await Did.adopt(legacyDid);
        Log.i("SecureStorage: 已采纳钥匙串里的历史设备标识（授权租约恢复有效）");
      }
    } catch (e) {
      Log.w("SecureStorage: 首帧后迁移历史键失败（忽略）$e");
    }
  }

  static bool _legacyMigrated = false;

  static Future<void> _migrateFromKeychainIfNeeded(
    Map<String, String> all,
  ) async {
    if (_legacyMigrated) {
      return;
    }
    _legacyMigrated = true;
    if (all.containsKey(_migratedFlag)) {
      return; // 已迁移过（或用户已退出登录）
    }
    try {
      var migrated = 0;
      for (final key in _legacyKeysToMigrate) {
        if (all.containsKey(key)) {
          continue;
        }
        String? legacy;
        try {
          legacy = await _storage.read(key: key);
        } catch (e) {
          // 单个键读失败（钥匙串未授权 / 条目不存在）不影响其它键
          Log.w("SecureStorage: 钥匙串读取 $key 失败 $e");
          continue;
        }
        if (legacy != null && legacy.isNotEmpty) {
          all[key] = legacy;
          migrated++;
        }
      }
      if (migrated > 0) {
        Log.i("SecureStorage: 已从钥匙串迁移 $migrated 个键到本地会话文件（含设备标识）");
      }
      all[_migratedFlag] = "1";
      await _writeAll(all);
    } catch (e) {
      // 钥匙串未授权 / 条目不存在都会走到这里：不影响正常登录，只是需要重登
      Log.w("SecureStorage: 钥匙串会话迁移失败（需重新登录）$e");
    }
  }

  /// 删除老版本留在钥匙串里的同名条目。
  /// 退出登录时调用：只删本地文件不够，钥匙串副本会在下次读取时被迁移回来。
  static Future<void> deleteKeychainCopy(String key) async {
    try {
      await _storage.delete(key: key);
    } catch (e) {
      Log.w("SecureStorage: 删除钥匙串副本失败（忽略）$e");
    }
  }

  /// **仅用于兜底**：直接从钥匙串读一个旧键（不经过本地文件、不受迁移标记影响）。
  ///
  /// 场景：本地文件里丢了设备标识（老版本只把它存在钥匙串，迁移时漏搬），
  /// 直接生成新 DID 会让授权租约签名失效。这里先尝试找回旧值，找不到/未授权
  /// 就返回 null（调用方回退到"生成新 DID"）。
  ///
  /// 桌面端平时**不读钥匙串**（避免反复弹授权框），只有在这种"缺数据"的
  /// 一次性恢复路径上才尝试。
  static Future<String?> readLegacyKeychain(String key) async {
    if (!(Platform.isMacOS || Platform.isWindows)) {
      return null;
    }
    try {
      final v = await _storage.read(key: key);
      return (v == null || v.isEmpty) ? null : v;
    } catch (e) {
      Log.w("SecureStorage: 读取钥匙串旧键 $key 失败（忽略）$e");
      return null;
    }
  }

  static bool get _useDesktopFile =>
      Platform.isMacOS || Platform.isWindows;

  static Future<File> _desktopFile() async {
    final dir = await PathUtils.profileDir();
    return File(path.join(dir, _desktopFileName));
  }

  static Future<Map<String, String>> _readAll() async {
    try {
      final f = await _desktopFile();
      if (!await f.exists()) {
        return {};
      }
      final raw = await f.readAsString();
      if (raw.trim().isEmpty) {
        return {};
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return {};
      }
      return decoded.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ""));
    } catch (e) {
      Log.w("SecureStorage: 读取本地会话文件失败 $e");
      return {};
    }
  }

  static Future<void> _writeAll(Map<String, String> values) async {
    final f = await _desktopFile();
    await f.writeAsString(jsonEncode(values), flush: true);

    if (!Platform.isWindows) {
      try {
        await Process.run("chmod", ["600", f.path]);
      } catch (e) {
        Log.w("SecureStorage: chmod 600 失败 $e");
      }
    }
  }

  static Future<String?> read(String key) async {
    if (_useDesktopFile) {
      final all = await _readAll();
      if (!all.containsKey(key)) {
        // 老版本存在钥匙串里：命中缺失时做一次回填
        await _migrateFromKeychainIfNeeded(all);
      }
      return all[key];
    }
    return await _storage.read(key: key);
  }

  static Future<void> write(String key, String? value) async {
    if (_useDesktopFile) {
      final all = await _readAll();
      if (value == null || value.isEmpty) {
        all.remove(key);
      } else {
        all[key] = value;
      }
      await _writeAll(all);
      return;
    }
    await _storage.write(key: key, value: value);
  }

  static FlutterSecureStorage _initStorage() {
    AndroidOptions getAndroidOptions() => const AndroidOptions(
      // ignore: deprecated_member_use
      encryptedSharedPreferences: true,
    );

    return FlutterSecureStorage(
      aOptions: getAndroidOptions(),
      mOptions: const MacOsOptions(usesDataProtectionKeychain: false),

      iOptions: const IOSOptions(
        accessibility: KeychainAccessibility.first_unlock,
      ),
    );
  }
}
