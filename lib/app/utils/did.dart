import 'dart:io';
import 'package:mclash/app/utils/app_registry_utils.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/secure_storage_utils.dart';
import 'package:uuid/uuid.dart';

abstract final class Did {
  static final DateTime _startTime = DateTime.now();
  static String? _did;
  static bool _firstTime = false;
  static bool _freshThisLaunch = false;

  static Future<void> _init() async {
    try {
      var deviceIdKey = _getDeviceIdKey();
      var did = _tryLoadFromPlatformSpecificLocation();

      if (did == null || did.isEmpty) {
        did = await SecureStorageUtils.read(deviceIdKey);
      }

      // 本地文件里没有设备标识时，先尝试从**钥匙串**找回旧值。
      //
      // 为什么不能直接生成新的：DID 是授权租约的 HMAC 密钥
      // （见 MclashEntitlement._signKey）。老版本把 DID 存在钥匙串，
      // 后来桌面端改成"只读本地 session.secure"，迁移时若漏搬这个键，
      // 就会生成一个**全新 DID** → 旧租约签名全部失效 → 用户升级后看到
      // 「授权状态异常 / 套餐显示无效」，套餐明明还在却连不上。
      // 这里在生成新 DID 之前先尝试还原，能救回就救回。
      if (did == null || did.isEmpty) {
        // 超时兜底：钥匙串可能弹系统授权框/长时间无响应，绝不能把启动卡住
        final legacy = await SecureStorageUtils.readLegacyKeychain(deviceIdKey)
            .timeout(const Duration(milliseconds: 1000), onTimeout: () => null);
        if (legacy != null && legacy.isNotEmpty) {
          did = legacy;
          Log.i("Did: 已从钥匙串恢复设备标识（避免授权租约失效）");
          // 立刻补写进本地文件，以后不再需要读钥匙串
          await SecureStorageUtils.write(deviceIdKey, did);
        }
      }

      if (did == null || did.isEmpty) {
        _firstTime = true;
        _freshThisLaunch = true;
        did = newUUID();
        _trySaveToPlatformSpecificLocation(did);
        await SecureStorageUtils.write(deviceIdKey, did);
        Log.i("Did: 未找到历史设备标识，生成新的（首次安装或数据被清空）");
      }

      _did = did;
    } catch (e) {
      Log.w("Did: 读取/生成设备标识失败 $e");
    }
  }

  /// 当前已加载的设备标识（未加载时为 null）。
  static String? get cached => _did;

  /// 本次启动是否**新生成**过设备标识（首帧后若从钥匙串找回旧值可采纳修复租约）。
  static bool get freshThisLaunch => _freshThisLaunch;

  /// 把 [did] 采纳为当前设备标识并落盘。
  ///
  /// 用于「授权租约签名不匹配但钥匙串里还留着旧 DID」时的修复：
  /// 采纳旧 DID 后，之前签发的租约重新变得有效，用户不用重新登录/续费。
  static Future<void> adopt(String did) async {
    if (did.isEmpty) {
      return;
    }
    _did = did;
    _firstTime = false;
    _freshThisLaunch = false;
    try {
      await SecureStorageUtils.write(_getDeviceIdKey(), did);
      _trySaveToPlatformSpecificLocation(did);
      Log.i("Did: 已采纳历史设备标识并落盘（授权租约可继续使用）");
    } catch (e) {
      Log.w("Did: 采纳设备标识落盘失败 $e");
    }
  }

  /// 只从钥匙串读取历史设备标识（不写入任何地方；供授权模块做签名修复）。
  static Future<String?> legacyDid() =>
      SecureStorageUtils.readLegacyKeychain(_getDeviceIdKey());

  static String? _tryLoadFromPlatformSpecificLocation() {
    if (Platform.isWindows) {
      return AppRegistryUtils.getDid();
    }
    return null;
  }

  static void _trySaveToPlatformSpecificLocation(String did) {
    if (Platform.isWindows) {
      AppRegistryUtils.saveDid(did);
    }
  }

  static String _getDeviceIdKey() {
    if (Platform.isMacOS) {
      return 'ClashMiDevIdMacOS';
    }

    return 'ClashMiDevId';
  }

  static Future<String> getDid() async {
    if (_did == null || _did!.isEmpty) {
      await _init();
    }
    // 拿不到设备标识时返回空串（以前是 `_did!` 强制解引用 → 直接抛
    // "Null check operator used on a null value"）。调用方必须自己处理空串。
    return _did ?? "";
  }

  static Future<bool> getFirstTime() async {
    if (_did == null || _did!.isEmpty) {
      await _init();
    }

    var hoursSinceStart = DateTime.now().difference(_startTime).inHours;
    if (hoursSinceStart > 24) {
      _firstTime = false;
    }

    return _firstTime;
  }

  static String newUUID() => const Uuid().v7().replaceAll(RegExp('[{}-]'), '');
}
