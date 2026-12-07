// ignore_for_file: unused_catch_stack, empty_catches

import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/secure_storage.dart';

class SecureStorageUtils {
  static Future<String?> read(String key) async {
    try {
      return await SecureStorage.read(key);
    } catch (err) {
      Log.w('SecureStorageUtils read exception ${err.toString()}');
      return null;
    }
  }

  /// 兜底：直接从钥匙串读旧键（见 [SecureStorage.readLegacyKeychain]）。
  /// 只在"本地文件缺少关键数据（如设备标识）"时调用，平时不碰钥匙串。
  static Future<String?> readLegacyKeychain(String key) =>
      SecureStorage.readLegacyKeychain(key);

  static Future<void> write(String key, String? value) async {
    try {
      await SecureStorage.write(key, value);
    } catch (err) {
      Log.w('SecureStorageUtils write exception ${err.toString()}');
    }
  }

}
