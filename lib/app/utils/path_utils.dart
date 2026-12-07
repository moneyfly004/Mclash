// ignore_for_file: unused_catch_stack, empty_catches

import "dart:io";

import "package:mclash/app/utils/app_utils.dart";
import "package:mclash/app/utils/file_utils.dart";
import "package:mclash/app/utils/log.dart";
import "package:path/path.dart" as path;
import "package:libclash_vpn_service/vpn_service.dart";

class PathUtils {
  static String _appAssetsDir = "";
  static String _profileDir = "";
  static bool _portableMode = false;
  static bool portableMode() {
    return _portableMode;
  }

  static String appAssetsDir() {
    if (_appAssetsDir.isNotEmpty) {
      return _appAssetsDir;
    }

    if (Platform.isMacOS) {
      _appAssetsDir = frameworkDir();
      _appAssetsDir = path.join(_appAssetsDir, "App.framework", "Resources");
    } else if (Platform.isAndroid) {
      _appAssetsDir = "";
    } else if (Platform.isWindows) {
      _appAssetsDir = frameworkDir();
      _appAssetsDir = path.join(_appAssetsDir, "data");
    }
    return _appAssetsDir;
  }

  static String flutterAssetsDir() {
    return path.join(appAssetsDir(), "flutter_assets");
  }

  static String _serviceWorkDirCache = "";

  /// 安装目录不可写的告警只打一次（每次连接都会走到这里，重复刷 WARNING 没意义）。
  static bool _installDirWarned = false;

  static Future<String> serviceWorkDir() async {
    if (_serviceWorkDirCache.isNotEmpty) {
      return _serviceWorkDirCache;
    }
    final assets = appAssetsDir();
    // macOS: .app 包内必须保持只读。内核工作目录若落在 App.framework/Resources，
    // 内核每次写 config.yaml 都会改动包内容、破坏代码签名封印，
    // 导致系统无法校验 App 身份 -> 钥匙串 ACL 永远匹配失败 -> 每次启动都弹授权框。
    // geo 数据由 _ensureGeoDataOnDisk() 复制到工作目录，不依赖包内可写。
    if (!Platform.isMacOS && assets.isNotEmpty && await _isWritable(assets)) {
      _serviceWorkDirCache = assets;
      return assets;
    }
    final profile = await profileDir();
    if (profile.isNotEmpty) {
      if (assets.isEmpty) {
        Log.w("PathUtils: 无法确定安装资源目录，内核工作目录改用 $profile");
      } else {
        if (!_installDirWarned) {
          _installDirWarned = true;
          Log.w("PathUtils: 安装目录不可写（$assets），内核工作目录改用 $profile");
        }
      }
      _serviceWorkDirCache = profile;
      return profile;
    }
    _serviceWorkDirCache = assets;
    return assets;
  }

  static Future<bool> _isWritable(String dir) async {
    if (dir.isEmpty) {
      return false;
    }
    try {
      final d = Directory(dir);
      if (!await d.exists()) {
        await d.create(recursive: true);
      }
      final probe = File(path.join(dir, "__write_probe__.tmp"));
      await probe.writeAsString("x", flush: true);
      await probe.delete();
      return true;
    } catch (err) {
      return false;
    }
  }

  static String profileDirForPortableMode() {
    return path.join(exeDir(), "portable");
  }

  static Future<String> profileDirNonPortable() async {
    Directory? sharedDirectory = await FlutterVpnService.getAppGroupDirectory(
      AppUtils.getGroupId(),
    );
    if (sharedDirectory != null) {
      if (!await sharedDirectory.exists()) {
        await sharedDirectory.create(recursive: true);
      }

      return sharedDirectory.path;
    }
    return "";
  }

  static Future<String> profileDir() async {
    if (_profileDir.isNotEmpty) {
      return _profileDir;
    }
    if (Platform.isWindows) {
      try {
        String profileDir = profileDirForPortableMode();
        var file = Directory(profileDir);
        bool exist = await file.exists();
        if (exist) {
          var testDir = Directory(path.join(profileDir, "__test_dir__"));
          await testDir.create(recursive: true);
          await testDir.delete();
          _profileDir = profileDir;
          _portableMode = true;
          return _profileDir;
        }
      } catch (err, stacktrace) {}
    }

    _profileDir = await profileDirNonPortable();
    return _profileDir;
  }

  static Future<String> profilesDir() async {
    String dir = await profileDir();
    String cdir = path.join(dir, profilesName());
    await FileUtils.createDir(cdir);
    return cdir;
  }

  static String profilesName() {
    return "profiles";
  }

  static Future<String> profilePatchsDir() async {
    String dir = await profileDir();
    String cdir = path.join(dir, profilePatchsName());
    await FileUtils.createDir(cdir);
    return cdir;
  }

  static String profilePatchsName() {
    return "profilePatchs";
  }

  static Future<String> cacheDir() async {
    String dir = await profileDir();
    String cdir = path.join(dir, "cache");
    await FileUtils.createDir(cdir);
    return cdir;
  }

  static Future<String> webviewCacheDir() async {
    String dir = await profileDirNonPortable();
    String cdir = path.join(dir, "webviewCache");
    await FileUtils.createDir(cdir);
    return cdir;
  }

  static String exeDir() {
    String dir = path.dirname(Platform.resolvedExecutable);
    return dir;
  }

  static String frameworkDir() {
    String filepath = PathUtils.exeDir();
    if (Platform.isMacOS) {
      filepath = path.dirname(filepath);
      filepath = path.join(filepath, "Frameworks");
    } else if (Platform.isWindows) {
    } else if (Platform.isAndroid) {
      return "";
    } else {
      throw "unsupport platform";
    }
    return filepath;
  }

  static String getExeName() {
    if (Platform.isWindows) {
      return "mclash.exe";
    }
    if (Platform.isMacOS) {
      return "Mclash";
    }
    return "";
  }

  static String serviceExeName() {
    if (Platform.isWindows) {
      return "mclashService.exe";
    }
    return "";
  }

  static String serviceExePath() {
    if (Platform.isWindows) {
      String filePath = exeDir();
      return path.join(filePath, serviceExeName());
    }
    return "";
  }

  static String logFileName() {
    return "app.log";
  }

  static Future<String> _profileFilePath(String fileName) async {
    return path.join(await profileDir(), fileName);
  }

  static Future<String> logFilePath() async {
    return _profileFilePath(logFileName());
  }

  static String serviceStdErrorFileName() {
    return "service_error.log";
  }

  static Future<String> serviceStdErrorFilePath() async {
    return _profileFilePath(serviceStdErrorFileName());
  }

  static String serviceLogFileName() {
    return "service_core.log";
  }

  static Future<String> serviceLogFilePath() async {
    return _profileFilePath(serviceLogFileName());
  }

  static String serviceConfigFileName() {
    return "service.json";
  }

  static Future<String> serviceConfigFilePath() async {
    return _profileFilePath(serviceConfigFileName());
  }

  static String settingFileName() {
    return "setting.json";
  }

  static Future<String> diversionTemplateConfigFilePath() async {
    return _profileFilePath(diversionTemplateFileName());
  }

  static Future<String> profilesConfigFilePath() async {
    return _profileFilePath(profilesFileName());
  }

  static Future<String> profilePatchsConfigFilePath() async {
    return _profileFilePath(profilePatchsFileName());
  }

  static String serviceCoreSettingFileName() {
    return "service_core_setting.json";
  }

  static Future<String> serviceCoreSettingFilePath() async {
    return _profileFilePath(serviceCoreSettingFileName());
  }

  static String serviceCorePatchFileName() {
    return "service_core_patch.yaml";
  }

  static Future<String> serviceCorePatchPath() async {
    return _profileFilePath(serviceCorePatchFileName());
  }

  static String serviceCorePatchFinalFileName() {
    return "service_core_patch_final.json";
  }

  static Future<String> serviceCorePatchFinalPath() async {
    return _profileFilePath(serviceCorePatchFinalFileName());
  }

  static String profilesFileName() {
    return "profiles.json";
  }

  static String profilePatchsFileName() {
    return "profile_patchs.json";
  }

  static String diversionTemplateFileName() {
    return "diversion_template.json";
  }

  static Future<String> settingFilePath() async {
    return _profileFilePath(settingFileName());
  }

  static String autoUpdateFileName() {
    return "auto_update.json";
  }

  static Future<String> autoUpdateFilePath() async {
    return _profileFilePath(autoUpdateFileName());
  }

  static String providerNoticeFileName() {
    return "provider_notice.json";
  }

  static String remoteConfigFileName() {
    return "remote_config.json";
  }

  static Future<String> remoteConfigFilePath() async {
    return _profileFilePath(remoteConfigFileName());
  }

  static String storageFileName() {
    return "storage.json";
  }

  static Future<String> storageFilePath() async {
    return _profileFilePath(storageFileName());
  }

}
