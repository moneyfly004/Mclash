// ignore_for_file: unused_catch_stack, empty_catches

import 'package:flutter/foundation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/app/modules/setting_manager.dart';
import 'package:mclash/app/runtime/return_result.dart';
import 'package:mclash/app/utils/app_lifecycle_state_notify.dart';
import 'package:mclash/app/utils/convert_utils.dart';
import 'package:mclash/app/utils/date_time_utils.dart';
import 'package:mclash/app/utils/download_utils.dart';
import 'package:mclash/app/utils/file_utils.dart';
import 'package:mclash/app/utils/http_utils.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/path_utils.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/app/utils/profile_decrypt_utils.dart';
import 'package:intl/intl.dart';

import 'package:libclash_vpn_service/state.dart';
import 'package:path/path.dart' as path;
import 'package:tuple/tuple.dart';

const int kRemarkMaxLength = 32;

class ProfileSettingProxyGroup {
  List<String> proxies = [];
  Map<String, dynamic> toJson() => {'proxies': proxies};
  void fromJson(Map<String, dynamic>? map) {
    if (map == null) {
      return;
    }
    proxies = List<String>.from(map['proxies'] ?? []);
  }

  ProfileSettingProxyGroup clone() {
    ProfileSettingProxyGroup ps = ProfileSettingProxyGroup();
    ps.proxies = proxies.toList();
    return ps;
  }
}

class ProfileSetting {
  ProfileSetting({
    this.id = "",
    this.remark = "",
    this.updateInterval,
    this.updateIntervalByProfile,
    this.updateIntervalPreferByProfile = false,
    this.update,
    this.updateFailed,
    this.url = "",
    this.xhwid = false,
    this.decryptPassword = "",
    this.userAgent = "",
    this.patch = "",
  });
  String id = "";
  String remark = "";
  String patch = "";
  Duration? updateInterval;
  Duration? updateIntervalByProfile;
  bool updateIntervalPreferByProfile = false;
  DateTime? update;
  DateTime? updateFailed;
  String url;
  String userAgent;
  bool xhwid = false;
  String decryptPassword = "";
  num upload = 0;
  num download = 0;
  num total = 0;
  String expire = "";

  bool overwriteProxyGroups = false;
  bool overwriteRules = false;
  Map<String, ProfileSettingProxyGroup> proxyGroups = {};
  Map<String, String> rules = {};
  Map<String, String> rulesForProxyGroups = {};

  Map<String, dynamic> toJson() => {
    'id': id,
    'remark': remark,
    'patch': patch,
    'update_interval': updateInterval?.inSeconds,
    'update_interval_by_profile': updateIntervalByProfile?.inSeconds,
    'update_interval_prefer_by_profile': updateIntervalPreferByProfile,
    'update': update.toString(),
    'url': url,
    'user_agent': userAgent,
    'xhwid': xhwid,
    'decrypt_password': decryptPassword,
    'upload': upload,
    'download': download,
    'total': total,
    'expire': expire,
    'overwrite_rules': overwriteRules,
    'overwrite_proxy_groups': overwriteProxyGroups,
    'proxy_groups': proxyGroups,
    'rules': rules,
    'rules_for_proxy_groups': rulesForProxyGroups,
  };
  void fromJson(Map<String, dynamic>? map) {
    if (map == null) {
      return;
    }

    id = map['id'] ?? '';
    remark = map['remark'] ?? '';
    patch = map['patch'] ?? '';

    var updateIntervalTime = map['update_interval'];
    if (updateIntervalTime is int) {
      if (updateIntervalTime < 60) {
        updateIntervalTime = 24 * 60;
      }
      updateInterval = Duration(seconds: updateIntervalTime);
    }
    var updateIntervalByProfileTime = map['update_interval_by_profile'];
    if (updateIntervalByProfileTime is int) {
      if (updateIntervalByProfileTime < 3600) {
        updateIntervalByProfileTime = 3600;
      }
      updateIntervalByProfile = Duration(seconds: updateIntervalByProfileTime);
    }
    updateIntervalPreferByProfile =
        map['update_interval_prefer_by_profile'] ?? false;
    final updateTime = map['update'];
    if (updateTime is String) {
      update = DateTime.tryParse(updateTime);
    }
    url = map['url'] ?? '';
    userAgent = map['user_agent'] ?? '';
    xhwid = map['xhwid'] ?? false;
    decryptPassword = map['decrypt_password'] ?? '';
    upload = map['upload'] ?? 0;
    download = map['download'] ?? 0;
    total = map['total'] ?? 0;
    expire = map['expire'] ?? "";
    decryptPassword = map['decrypt_password'] ?? "";
    overwriteProxyGroups = map['overwrite_proxy_groups'] ?? false;
    overwriteRules = map['overwrite_rules'] ?? false;
    final pgs = map["proxy_groups"];
    if (pgs is Map) {
      pgs.forEach((key, value) {
        ProfileSettingProxyGroup pg = ProfileSettingProxyGroup();
        pg.fromJson(value);
        proxyGroups[key] = pg;
      });
    }
    rules = ConvertUtils.convertMap(map["rules"]) ?? {};
    rules.removeWhere((key, value) {
      return key.isEmpty || value.isEmpty;
    });
    rulesForProxyGroups =
        ConvertUtils.convertMap(map["rules_for_proxy_groups"]) ?? {};
    rulesForProxyGroups.removeWhere((key, value) {
      return key.isEmpty || value.isEmpty;
    });
  }

  String getType() {
    if (url.isNotEmpty) {
      return "URL";
    }
    return "Local";
  }

  bool isRemote() {
    return url.isNotEmpty;
  }

  Duration? get effectiveUpdateInterval {
    if (updateIntervalPreferByProfile) {
      return updateIntervalByProfile ?? updateInterval;
    }
    return updateInterval;
  }

  String getShowName() {
    return remark.isEmpty ? id : remark;
  }

  void updateSubscriptionTraffic(HttpHeaders? header) {
    if (header == null) {
      return;
    }

    List<String>? subscription = header["subscription-userinfo"];
    if (subscription == null || subscription.isEmpty) {
      return;
    }
    List<String> items = subscription[0].split(';');
    if (items.isEmpty) {
      return;
    }

    for (var item in items) {
      List<String> subitems = item.split('=');
      if (subitems.length != 2) {
        continue;
      }
      String key = subitems[0].trim();
      num? value = num.tryParse(subitems[1].trim());
      if (value == null) {
        continue;
      }

      switch (key) {
        case "upload":
          upload = value;
          break;
        case "download":
          download = value;
          break;
        case "total":
          total = value;
          break;
        case "expire":
          expire =
              DateTimeUtils.millisecondSecondsToDate((value * 1000).toInt()) ??
              "";
          break;
      }
    }
  }

  Tuple2<bool, String> getExpireTime(String languageTag) {
    bool expiring = false;
    String expireTime = expire;
    if (expireTime.isNotEmpty) {
      DateTime? date = DateTime.tryParse(expireTime);
      if (date != null) {
        try {
          var dif = date.difference(DateTime.now());
          if (dif.inDays <= 14) {
            expiring = true;
          }
          if (languageTag.isNotEmpty) {
            expireTime = DateFormat.yMd(languageTag).format(date);
          }
        } catch (e) {}
      }
    }

    return Tuple2(expiring, expireTime);
  }

  ProfileSetting clone() {
    ProfileSetting ps = ProfileSetting();
    ps.id = id;
    ps.remark = remark;
    ps.patch = patch;
    ps.updateInterval = updateInterval;
    ps.updateIntervalByProfile = updateIntervalByProfile;
    ps.updateIntervalPreferByProfile = updateIntervalPreferByProfile;
    ps.update = update;
    ps.updateFailed = updateFailed;
    ps.url = url;
    ps.userAgent = userAgent;
    ps.xhwid = xhwid;
    ps.decryptPassword = decryptPassword;
    ps.upload = upload;
    ps.download = download;
    ps.total = total;
    ps.expire = expire;
    ps.overwriteProxyGroups = overwriteProxyGroups;
    ps.overwriteRules = overwriteRules;
    proxyGroups.forEach((key, value) {
      ps.proxyGroups[key] = value.clone();
    });
    rules.forEach((key, value) {
      ps.rules[key] = value;
    });
    rulesForProxyGroups.forEach((key, value) {
      ps.rulesForProxyGroups[key] = value;
    });
    return ps;
  }
}

class ProfileConfig {
  String _currentId = "";
  List<ProfileSetting> profiles = [];

  Map<String, dynamic> toJson() => {
    'current_id': _currentId,
    'profiles': profiles,
  };

  void fromJson(Map<String, dynamic>? map) {
    // 必须清空：旧实现直接 append，一旦 load() 在同一个进程里被调用多次
    // （登录/退出/切换账号等都会触发），profiles 列表会成倍复制自己 ——
    // 实测能涨到 **260 万条 / 1.9GB**，下次启动解析它直接把主线程卡死
    // （用户看到的是"软件打开就卡住、点不动"）。
    profiles.clear();
    if (map == null) {
      return;
    }
    _currentId = map['current_id'] ?? '';
    final p = map['profiles'];
    if (p is List) {
      final seen = <String>{};
      for (var value in p) {
        ProfileSetting ps = ProfileSetting();
        try {
          ps.fromJson(value);
        } catch (err) {
          Log.w("ProfileConfig.fromJson exception ${err.toString()} ");
          continue;
        }
        // 按 id 去重：损坏文件里的重复条目只保留第一条
        if (ps.id.isNotEmpty && !seen.add(ps.id)) {
          continue;
        }
        profiles.add(ps);
      }
    }
  }
}

class ProfileManager {
  static const String yamlExtension = "yaml";
  static const String urlComment = "#url:";
  static final ProfileConfig _config = ProfileConfig();

  static final List<void Function(String)> onEventCurrentChanged = [];
  static final List<void Function(String)> onEventAdd = [];
  static final List<void Function(String)> onEventRemove = [];
  static final List<void Function(String, bool)> onEventUpdate = [];
  static final Set<String> updating = {};
  static Timer? _timerChecker;
  static final FileSaver _fileSaver = FileSaver();

  @visibleForTesting
  static void debugSetProfiles(List<ProfileSetting> profiles, {String? currentId}) {
    _config.profiles = profiles;
    if (currentId != null) {
      _config._currentId = currentId;
    }
    _loaded = true;
  }

  @visibleForTesting
  static void debugClearProfiles() {
    _config.profiles = [];
    _config._currentId = "";
    _loaded = false;
  }

  static bool _loaded = false;
  static Future<void>? _loadInflight;

  static Future<void> ensureLoaded() {
    if (_loaded) {
      return Future.value();
    }
    return _loadInflight ??= load()
        .catchError((Object e) {
          Log.w("ProfileManager.ensureLoaded 失败（忽略）$e");
        })
        .whenComplete(() => _loadInflight = null);
  }

  static Future<void> init() async {
    _fileSaver.setSavePath(await PathUtils.profilesConfigFilePath());
    await load();
    VPNService.onEventStateChanged.add((
      FlutterVpnServiceState state,
      Map<String, String> params,
    ) async {
      if (state == FlutterVpnServiceState.connected) {
        Future.delayed(const Duration(seconds: 3), () async {
          updateByTicker();
        });
      }
    });
    AppLifecycleStateNofity.onStateResumed(null, () {
      Future.delayed(const Duration(seconds: 3), () async {
        updateByTicker();
      });
    });
    Future.delayed(const Duration(seconds: 30), () async {
      updateByTicker();
    });
    if (PlatformUtils.isPC()) {
      _timerChecker = Timer.periodic(const Duration(minutes: 30), (timer) {
        updateByTicker();
      });
    }
  }

  static Future<void> uninit() async {
    _timerChecker?.cancel();
    _timerChecker = null;
  }

  static Future<void> reload() async {
    final dir = await PathUtils.profilesDir();
    List<String> ids = [];
    List<String> idsToDelete = [];
    for (var profile in _config.profiles) {
      ids.add(profile.id);
    }
    _config._currentId = "";
    _config.profiles = [];
    await load();
    for (var id in ids) {
      int index = _config.profiles.indexWhere((value) {
        return value.id == id;
      });
      if (index < 0) {
        idsToDelete.add(id);
      }
    }
    for (var id in idsToDelete) {
      final filePath = path.join(dir, id);
      await FileUtils.deletePath(filePath);
    }
    for (var event in onEventCurrentChanged) {
      event(_config._currentId);
    }
  }

  static Future<void> save() async {
    // 最后一道防线：任何路径把重复条目塞进来，都不允许写进磁盘
    // （重复条目会让下次启动的 JSON 解析量暴涨，最终卡死启动）。
    if (_config.profiles.length > 200) {
      final seen = <String>{};
      final before = _config.profiles.length;
      _config.profiles = _config.profiles.where((p) => seen.add(p.id)).toList();
      if (_config.profiles.length != before) {
        Log.w(
          "ProfileManager.save：写入前清理重复配置档 $before → ${_config.profiles.length}",
        );
      }
    }
    await _fileSaver.saveAsJson(_config);
  }

  /// profiles.json 超过这个大小就判定为损坏（正常只有几 KB）。
  static const int _kMaxProfilesConfigBytes = 64 * 1024 * 1024;

  static Future<void> load() async {
    String filePath = await PathUtils.profilesConfigFilePath();
    var file = File(filePath);
    bool exists = await file.exists();
    if (exists) {
      try {
        final size = await file.length();
        if (size > _kMaxProfilesConfigBytes) {
          // 曾经出现过 1.9GB 的 profiles.json：直接 jsonDecode 会把启动主线程
          // 卡死（UI 出不来、点不动）。这里隔离坏文件，配置档列表随后会按
          // profiles/ 目录里的 yaml 文件重建（每个文件带 `#url:` 注释）。
          final corrupt = "$filePath.corrupt-${DateTime.now().millisecondsSinceEpoch}";
          try {
            await file.rename(corrupt);
            Log.w(
              "ProfileManager.load：profiles.json 异常膨胀（${size ~/ (1024 * 1024)}MB）→ "
              "已隔离到 $corrupt，按配置文件目录重建",
            );
          } catch (e) {
            Log.w("ProfileManager.load：隔离超大 profiles.json 失败 $e");
          }
        } else {
          String content = await file.readAsString();
          if (content.isNotEmpty) {
            var config = jsonDecode(content);
            _config.fromJson(config);
          }
        }
      } catch (err, stacktrace) {
        Log.w("ProfileManager.load exception ${err.toString()} ");
      }
    }

    // 兜底：解析后仍有重复（历史坏文件/并发写）→ 去重并落盘，避免继续膨胀
    if (_config.profiles.length > 200) {
      final seen = <String>{};
      final before = _config.profiles.length;
      _config.profiles = _config.profiles.where((p) => seen.add(p.id)).toList();
      if (_config.profiles.length != before) {
        Log.w(
          "ProfileManager.load：配置档列表含重复（$before 条）→ 去重后 ${_config.profiles.length} 条",
        );
        await save();
      }
    }

    Map<String, String?> existProfiles = {};
    String dir = await PathUtils.profilesDir();
    var files = FileUtils.recursionFile(
      dir,
      extensionFilter: {".yaml", ".yml"},
    );
    for (var file in files) {
      String? line = await FileUtils.readLastLineStartWith(file, urlComment);
      existProfiles[path.basename(file)] = line
          ?.substring(urlComment.length)
          .trim();
    }
    for (int i = 0; i < _config.profiles.length; ++i) {
      if (!existProfiles.containsKey(_config.profiles[i].id) &&
          !_config.profiles[i].isRemote()) {
        _config.profiles.removeAt(i);
        --i;
      }
    }
    existProfiles.forEach((key, existValue) {
      int index = _config.profiles.indexWhere((value) {
        return value.id == key;
      });
      if (index < 0) {
        _config.profiles.add(ProfileSetting(id: key, url: existValue ?? ""));
      }
    });

    if (_config._currentId.isNotEmpty) {
      int index = _config.profiles.indexWhere((value) {
        return value.id == _config._currentId;
      });

      if (index < 0) {
        _config._currentId = "";
      }
    }
    if (_config._currentId.isEmpty && _config.profiles.isNotEmpty) {
      _config._currentId = _config.profiles.first.id;
    }

    _loaded = true;
    migrateUserAgent();
  }

  static bool isLegacyUserAgent(String userAgent) {
    final ua = userAgent.trim();
    return ua.startsWith("ClashMeta/") || ua.startsWith("ClashMi/");
  }

  static String normalizedUserAgent(String userAgent) {
    if (userAgent.trim().isEmpty || isLegacyUserAgent(userAgent)) {
      return SettingManager.getConfig().userAgent();
    }
    return userAgent;
  }

  static void migrateUserAgent() {
    final current = SettingManager.getConfig().userAgent();
    var changed = false;
    for (final p in _config.profiles) {
      final ua = p.userAgent.trim();
      if (ua.isEmpty) {
        continue;
      }
      if (isLegacyUserAgent(ua)) {
        p.userAgent = current;
        changed = true;
      }
    }
    if (changed) {
      save();
      Log.i("ProfileManager: 已把配置档 UA 迁移为 $current");
    }
  }

  static ProfileSetting? getCurrent() {
    if (_config._currentId.isEmpty) {
      return null;
    }
    int index = _config.profiles.indexWhere((value) {
      return value.id == _config._currentId;
    });
    if (index < 0) {
      return null;
    }
    return _config.profiles[index];
  }

  static Future<ReturnResultError?> prepare(ProfileSetting profile) async {
    String dir = await PathUtils.profilesDir();
    final filePath = path.join(dir, profile.id);
    try {
      if (!await File(filePath).exists()) {
        if (profile.isRemote()) {
          return await update(profile.id);
        }
        return ReturnResultError("file not exist: $filePath");
      }
      return await validFileContentFormat(filePath);
    } catch (err) {
      return ReturnResultError(err.toString());
    }
  }

  static void setCurrent(String id) {
    if (_config._currentId == id) {
      return;
    }
    int index = _config.profiles.indexWhere((value) {
      return value.id == id;
    });
    if (index < 0) {
      return;
    }
    _config._currentId = id;
    for (var event in onEventCurrentChanged) {
      event(id);
    }
  }

  static void removePatch(String patch) {
    for (var profile in _config.profiles) {
      if (profile.patch == patch) {
        profile.patch = "";
      }
    }
  }

  static List<ProfileSetting> getProfiles() {
    return _config.profiles;
  }

  static Future<ReturnResult<HttpHeaders>> _downloadProfileWithFallback(
    Uri uri,
    String savePath,
    String userAgent,
    bool xhwid,
  ) async {
    final ports = <int?>[null];
    late ReturnResult<HttpHeaders> result;
    final attempts = <String>[];
    for (final port in ports) {
      final viaProxy = port != null && port != 0;
      final timeout = viaProxy
          ? const Duration(seconds: 10)
          : const Duration(seconds: 30);
      final sw = Stopwatch()..start();
      result = await DownloadUtils.downloadWithPort(
        uri,
        savePath,
        userAgent,
        xhwid,
        port,
        timeout: timeout,
      );
      sw.stop();
      final where = viaProxy ? "经内核代理 127.0.0.1:$port" : "直连";
      attempts.add(
        "$where ${result.error == null ? "成功" : "失败"} ${sw.elapsedMilliseconds}ms",
      );
      if (result.error == null) {
        Log.i("ProfileManager: 下载配置档 $where 成功（${sw.elapsedMilliseconds}ms）");
        break;
      }
      Log.w(
        "ProfileManager: 下载配置档 $where 失败（${sw.elapsedMilliseconds}ms）："
        "${result.error!.message}",
      );
    }
    if (result.error != null && attempts.length > 1) {
      Log.w("ProfileManager: 下载配置档全部尝试失败 —— ${attempts.join("；")}");
    }
    return result;
  }

  static Future<ReturnResultError?> validFileContentFormat(
    String filepath,
  ) async {
    var file = File(filepath);
    if (!await file.exists()) {
      return ReturnResultError("$file not exists:\n\n$filepath");
    }
    String content = await file.readAsString();
    content = content.trimLeft();
    if (content.startsWith("<!DOCTYPE html>") || content.startsWith("<html")) {
      return ReturnResultError("Invalid format: html");
    }
    if (!content.contains("proxies") && !content.contains("proxy-providers")) {
      return ReturnResultError(
        "Invalid Clash Yaml file: proxies and proxy-providers not found",
      );
    }
    return null;
  }

  static Future<ReturnResult<String>> addRemote(
    String url, {
    String remark = "",
    String patch = "",
    String userAgent = "",
    bool xhwid = false,
    String decryptPassword = "",
    Duration? updateInterval,
    bool updateIntervalPreferByProfile = false,
    String id = "",
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null) {
      return ReturnResult(error: ReturnResultError("invalid url"));
    }
    // 默认仍用 URL 的 hash 当配置档 id（保持既有行为）；调用方传入 id 时可以固定它，
    // 例如账号订阅在多个候选域名之间轮换时，不能让「换域名」变成「多出一个配置档」。
    if (id.isEmpty) {
      id = "${url.hashCode}.yaml";
    }
    final savePath = path.join(await PathUtils.profilesDir(), id);
    if (userAgent.isEmpty) {
      userAgent = SettingManager.getConfig().userAgent();
    }

    final result = await _downloadProfileWithFallback(
      uri,
      savePath,
      userAgent,
      xhwid,
    );
    if (result.data != null) {
      final err = _handleHwidError(result.data!);
      if (err != null) {
        return ReturnResult(error: err);
      }
    }
    if (result.error != null) {
      return ReturnResult(error: result.error);
    }
    Duration? updateIntervalByProfile;
    if (result.data != null) {
      final err = await decryptProfile(result.data, savePath, decryptPassword);
      if (err != null) {
        await FileUtils.deletePath(savePath);
        return ReturnResult(error: err);
      }

      final profileUpdateInterval = result.data!.value(
        "profile-update-interval",
      );
      if (profileUpdateInterval != null) {
        var hours = int.tryParse(profileUpdateInterval);
        if (hours != null) {
          if (hours < 1) {
            hours = 1;
          }
          updateIntervalByProfile = Duration(hours: hours);
        }
      }
      if (remark.isEmpty) {
        final profileTitle = result.data!.value("profile-title");
        if (profileTitle != null && profileTitle.isNotEmpty) {
          if (profileTitle.startsWith("base64:")) {
            final base64Str = profileTitle.substring("base64:".length);
            try {
              String de = base64.normalize(base64Str);
              remark = utf8.decode(base64.decode(de));
            } catch (e) {
              Log.w("Failed to decode base64 profile-title: $e");
            }
          } else {
            remark = profileTitle;
          }
        }
      }
    }
    final err = await validFileContentFormat(savePath);
    if (err != null) {
      await FileUtils.deletePath(savePath);
      return ReturnResult(error: err);
    }

    await FileUtils.append(savePath, "\n$urlComment$url\n");
    if (remark.isEmpty) {
      final result = await HttpUtils.httpGetTitle(url, userAgent);
      if (result.data == null || result.data!.length > 32) {
        remark = uri.host;
      } else {
        remark = result.data!;
      }
    }
    int index = _config.profiles.indexWhere((value) {
      return value.id == id;
    });
    final profile = ProfileSetting(
      id: id,
      remark: remark,
      updateInterval: updateInterval,
      updateIntervalByProfile: updateIntervalByProfile,
      updateIntervalPreferByProfile: updateIntervalPreferByProfile,
      update: DateTime.now(),
      url: url,
      userAgent: userAgent,
      xhwid: xhwid,
      decryptPassword: decryptPassword,
      patch: patch,
    );

    profile.updateSubscriptionTraffic(result.data);
    if (index < 0) {
      _config.profiles.add(profile);
    } else {
      _config.profiles[index] = profile;
    }

    for (var event in onEventAdd) {
      event(id);
    }

    if (_config._currentId.isEmpty) {
      setCurrent(id);
    }

    await save();
    return ReturnResult(data: id);
  }

  static Future<void> updateAll() async {
    for (var profile in _config.profiles) {
      update(profile.id);
    }
  }

  static Future<ReturnResultError?> update(String id) async {
    if (updating.contains(id)) {
      return null;
    }
    int index = _config.profiles.indexWhere((value) {
      return value.id == id;
    });
    if (index < 0) {
      return null;
    }
    ProfileSetting profile = _config.profiles[index];
    if (!profile.isRemote()) {
      return null;
    }
    final uri = Uri.tryParse(profile.url);
    if (uri == null) {
      return null;
    }
    updating.add(id);
    // Only the invocation that acquired the id reaches this finally. Keep the
    // guard until all awaited work (including temporary-file cleanup) is done.
    try {
      Future.delayed(const Duration(milliseconds: 10), () async {
        for (var event in onEventUpdate) {
          event(id, false);
        }
      });

      String userAgent = normalizedUserAgent(profile.userAgent);
      if (userAgent != profile.userAgent) {
        profile.userAgent = userAgent;
        save();
        Log.i("ProfileManager: 配置档 UA 已归一为 $userAgent");
      }
      final savePath = path.join(await PathUtils.profilesDir(), id);
      final savePathTmp = "$savePath.tmp";
      late ReturnResult<HttpHeaders> result;
      result = await _downloadProfileWithFallback(
        uri,
        savePathTmp,
        userAgent,
        profile.xhwid,
      );
      if (result.data != null) {
        final err = _handleHwidError(result.data!);
        if (err != null) {
          return err;
        }
      }
      if (result.error != null) {
        profile.updateFailed = DateTime.now();
        return result.error;
      }
      profile.update = DateTime.now();
      profile.updateFailed = null;
      if (result.error == null) {
        final profileUpdateInterval = result.data!.value(
          "profile-update-interval",
        );
        if (profileUpdateInterval != null) {
          var hours = int.tryParse(profileUpdateInterval);
          if (hours != null) {
            if (hours < 1) {
              hours = 1;
            }
            profile.updateIntervalByProfile = Duration(hours: hours);
          }
        }
        final err1 = await decryptProfile(
          result.data,
          savePathTmp,
          profile.decryptPassword,
        );
        if (err1 != null) {
          // 解密失败的是**临时文件**；以前这里删的是 `savePath`（线上唯一可用的
          // 配置档），于是"订阅下发的加密档坏了"会顺手把用户能用的旧档删掉。
          await FileUtils.deletePath(savePathTmp);
          return err1;
        }
        final err = await validFileContentFormat(savePathTmp);
        if (err != null) {
          await FileUtils.deletePath(savePathTmp);
          return err;
        }

        String renameError = "";
        for (var i = 0; i < 3; ++i) {
          try {
            var file = File(savePathTmp);
            await file.rename(savePath);
            renameError = "";
            break;
          } catch (err) {
            renameError = err.toString();
            await Future.delayed(const Duration(seconds: 1));
          }
        }
        if (renameError.isNotEmpty) {
          await FileUtils.deletePath(savePathTmp);
          return ReturnResultError(
            "Rename file from [$savePathTmp] to [$savePath] failed: $renameError",
          );
        }

        await FileUtils.append(savePath, "\n$urlComment${profile.url}\n");
        profile.updateSubscriptionTraffic(result.data);
      }
      await save();
      return result.error;
    } finally {
      updating.remove(id);
      Future.delayed(const Duration(milliseconds: 10), () async {
        for (var event in onEventUpdate) {
          event(id, true);
        }
      });
    }
  }

  static ReturnResultError? _handleHwidError(HttpHeaders headers) {
    final xHwidActive = headers.value("x-hwid-active");
    final xHwidNotSupported = headers.value("x-hwid-not-supported");
    final xHwidLimit = headers.value("x-hwid-limit");
    final xHwidMaxDevicesReached = headers.value("x-hwid-max-devices-reached");
    if (xHwidActive == "true" && xHwidNotSupported == "true") {
      return ReturnResultError(
        "The server has enabled HWID device restrictions; please enable your \"X-HWID\" and try again.",
      );
    }
    if (xHwidLimit == "true") {
      return ReturnResultError("You have reached the X-HWID limit.");
    }
    if (xHwidMaxDevicesReached == "true") {
      return ReturnResultError(
        "You have reached the maximum number of devices for X-HWID.",
      );
    }
    return null;
  }

  static Future<void> updateByTicker() async {
    DateTime now = DateTime.now();
    for (var profile in _config.profiles) {
      if (!profile.isRemote()) {
        continue;
      }
      final updateInterval = profile.effectiveUpdateInterval;
      if (updateInterval == null) {
        continue;
      }
      if (profile.update == null ||
          now.difference(profile.update!).inSeconds >=
              updateInterval.inSeconds) {
        if (profile.updateFailed == null ||
            now.difference(profile.updateFailed!).inSeconds >=
                updateInterval.inSeconds) {
          update(profile.id);
        }
      }
    }
  }

  static Future<void> remove(String id) async {
    _config.profiles.removeWhere((p) => p.id == id);
    for (var event in onEventRemove) {
      event(id);
    }
    if (_config._currentId == id) {
      _config._currentId = _config.profiles.isEmpty
          ? ""
          : _config.profiles.first.id;

      for (var event in onEventCurrentChanged) {
        event(_config._currentId);
      }
    }

    final filePath = path.join(await PathUtils.profilesDir(), id);
    await FileUtils.deletePath(filePath);
    await save();
  }

  static ProfileSetting? getProfile(String id) {
    for (var profile in _config.profiles) {
      if (id == profile.id) {
        return profile;
      }
    }
    return null;
  }

  static Future<String> getProfilePath(String id) async {
    final filePath = path.join(await PathUtils.profilesDir(), id);
    return filePath;
  }

  static void reorder(int oldIndex, int newIndex) {
    if (oldIndex < newIndex) {
      newIndex -= 1;
    }
    if (oldIndex >= _config.profiles.length ||
        newIndex >= _config.profiles.length) {
      return;
    }
    var item = _config.profiles.removeAt(oldIndex);
    _config.profiles.insert(newIndex, item);
  }

  static void updateProfile(String id, ProfileSetting profile) {
    for (int i = 0; i < _config.profiles.length; ++i) {
      if (_config.profiles[i].id == id) {
        _config.profiles[i] = profile;
        break;
      }
    }
  }

  static Future<ReturnResultError?> decryptProfile(
    HttpHeaders? headers,
    String filePath,
    String password,
  ) async {
    if (headers == null) {
      return null;
    }
    final subscriptionEncryption = headers['subscription-encryption'];
    if (subscriptionEncryption == null ||
        subscriptionEncryption.isEmpty ||
        subscriptionEncryption.first.trim() != "true") {
      return null;
    }
    if (password.isEmpty) {
      return ReturnResultError("profile is encrypted but no password provided");
    }
    final file = File(filePath);
    if (!await file.exists()) {
      return null;
    }
    final content = await file.readAsString();
    final decodedContent = ProfileDecryptUtils.decryptProfileContent(
      password,
      content,
    );
    if (decodedContent == null) {
      return ReturnResultError("decrypt profile failed");
    }

    // 先写 `$filePath.dec`，成功后再原子替换：以前是原地 writeAsString，
    // 一旦写到一半失败/进程被杀，用户手里就只剩半截配置档（解不开也连不上）。
    final decPath = "$filePath.dec";
    try {
      await File(decPath).writeAsString(decodedContent, flush: true);
      await FileUtils.replaceFile(filePath, decPath);
    } catch (err) {
      await FileUtils.deletePath(decPath);
      return ReturnResultError("decrypt profile failed: $err");
    }
    return null;
  }
}
