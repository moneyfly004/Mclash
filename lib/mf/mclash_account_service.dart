
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/path_utils.dart';
import 'package:mclash/mf/mclash_account_info.dart';
import 'package:mclash/mf/mclash_api.dart';
import 'package:mclash/mf/mclash_entitlement.dart';
import 'package:mclash/mf/mclash_i18n.dart';
import 'package:mclash/mf/mclash_subscription_notice.dart';
import 'package:path/path.dart' as path;

enum MclashBlockKind {
  none,

  noSubscription,

  expired,

  subscriptionDisabled,

  accountDisabled,

  deviceFull,

  deviceKicked,

  serverUnavailable,
}

class MclashAccountService extends ChangeNotifier {
  MclashAccountService._();

  static final MclashAccountService instance = MclashAccountService._();

  Map<String, dynamic>? _dash;
  Map<String, dynamic>? _sub;

  bool _loading = false;

  /// 当前正在执行的账号刷新。
  ///
  /// 旧实现遇到 `_loading == true` 直接 `return`，调用方会把它误当成
  /// 「这次刷新已经完成」：授权校验于是可能读到一个早前刷新留下的 `fresh=true`，
  /// 根本没联网也报告校验成功。现在让并发调用共享同一个 Future，全部等待
  /// 同一次真实刷新的结果。
  Future<void>? _refreshInflight;

  /// dashboard 与 subscription 常常同时返回 401；共享退登 Future，避免重复
  /// 请求 logout、重复清文件以及租约清除/写入交错。
  Future<void>? _signOutInflight;

  bool _kicked = false;

  MclashSubscriptionNotice _payloadNotice = MclashSubscriptionNotice.unknown;
  MclashSubscriptionNotice get payloadNotice => _payloadNotice;

  void markPayloadNotice(MclashSubscriptionNotice notice) {
    if (notice.state == _payloadNotice.state &&
        notice.reason == _payloadNotice.reason &&
        notice.solution == _payloadNotice.solution) {
      return;
    }
    _payloadNotice = notice;
    Log.i(
      "MclashAccountService: 订阅下发状态 -> ${notice.state.name}"
      "${notice.reason.isEmpty ? "" : "（${notice.reason}）"}",
    );
    notifyListeners();
    if (isBlocked) {
      unawaited(disconnectIfBlocked());
      // 服务端明确受限（订阅下发伪节点）→ 立刻写进授权租约：
      // 之后即使离线、即使还留着旧配置档，也无法再连接。
      unawaited(
        MclashEntitlement.markBlocked(
          blockText,
          purge: shouldPurgeOnBlock(blockKind),
        ),
      );
      return;
    }
    if (notice.state == MclashNoticeState.ok) {
      // 服务端这次下发的是真节点 → 本机没有被拒绝。把之前那条非致命的
      // 「设备超限」记录解除，否则用户已经恢复名额、订阅也正常，
      // 授权闸门仍会按旧记录继续拒绝（真机表现：订阅更新成功却连不上）。
      unawaited(MclashEntitlement.clearNonFatalBlock());
    }
  }

  /// 哪些受限类型要连本地配置档一起清掉。
  ///
  /// 到期 / 被禁用 / 无套餐 / 设备被踢 → 清档（旧的配置文件不能再被利用）；
  /// 设备数超限、服务端暂时不可用 → 只拦连接，不清档（用户可自助恢复）。
  static bool shouldPurgeOnBlock(MclashBlockKind kind) {
    switch (kind) {
      case MclashBlockKind.expired:
      case MclashBlockKind.subscriptionDisabled:
      case MclashBlockKind.accountDisabled:
      case MclashBlockKind.noSubscription:
      case MclashBlockKind.deviceKicked:
        return true;
      case MclashBlockKind.deviceFull:
      case MclashBlockKind.serverUnavailable:
      case MclashBlockKind.none:
        return false;
    }
  }

  Map<String, dynamic>? get dashboard => _dash;
  Map<String, dynamic>? get subscription => _sub;

  MclashAccountInfo get info => MclashAccountInfo(_dash, _sub);

  @visibleForTesting
  void debugSetData(
    Map<String, dynamic>? dash,
    Map<String, dynamic>? sub, {
    bool fresh = true,
  }) {
    _dash = dash;
    _sub = sub;
    _fresh = fresh;
    notifyListeners();
  }

  @visibleForTesting
  void debugClearPayloadNotice() {
    _payloadNotice = MclashSubscriptionNotice.unknown;
    _pendingLoginNotice = "";
  }
  bool get loading => _loading;

  bool _fresh = false;
  bool get fresh => _fresh;

  DateTime? _cachedAt;
  DateTime? get cachedAt => _cachedAt;

  static const String _cacheFileName = "account_cache.json";

  Future<File> _cacheFile() async {
    final dir = await PathUtils.profileDir();
    return File(path.join(dir, _cacheFileName));
  }

  Future<void> loadCache() async {
    try {
      final f = await _cacheFile();
      if (!await f.exists()) {
        return;
      }
      final raw = await f.readAsString();
      if (raw.trim().isEmpty) {
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return;
      }
      final dash = decoded['dashboard'];
      final sub = decoded['subscription'];
      if (dash is Map) {
        _dash = dash.map((k, v) => MapEntry(k.toString(), v));
      }
      if (sub is Map) {
        _sub = sub.map((k, v) => MapEntry(k.toString(), v));
      }
      final at = DateTime.tryParse(decoded['cachedAt']?.toString() ?? "");
      _cachedAt = at;
      _fresh = false;
      notifyListeners();
      Log.i("MclashAccountService: 已回填账号缓存（${at?.toIso8601String() ?? '未知时间'}）");
      // 老用户升级上来时本机还没有授权租约：用「最后一次成功联网校验的时间」播种，
      // 避免因为一时联系不上账号接口（或刚更新完）就把正常用户拦在门外。
      unawaited(
        MclashEntitlement.seedFromAccountCache(
          cachedAt: at,
          expireAt: MclashEntitlement.parseExpireAt(
            info.expireDate,
            info.remainingDays,
            at ?? DateTime.now(),
          ),
          blocked: isBlocked,
        ),
      );
    } catch (e) {
      Log.w("MclashAccountService.loadCache 失败 $e");
    }
  }

  Future<void> _saveCache() async {
    try {
      final f = await _cacheFile();
      await f.writeAsString(
        jsonEncode({
          'dashboard': _dash,
          'subscription': _sub,
          'cachedAt': DateTime.now().toIso8601String(),
        }),
        flush: true,
      );
    } catch (e) {
      Log.w("MclashAccountService.saveCache 失败 $e");
    }
  }

  /// 退出登录 / 令牌失效时把**账号缓存**也清掉。
  ///
  /// 只清会话（CBoardSessionStore）不够：account_cache.json 还会把套餐、到期
  /// 时间喂给界面，用户看到的仍是「已登录」的账号卡片，于是出现
  /// 「点退出登录没反应 / 退不出去也回不到登录页」的死锁。
  ///
  /// 注意：这里**不能**调 MclashEntitlement.purge() —— 那会连带删掉本地订阅
  /// 与配置档，退出登录不该有这种破坏性。
  Future<void> clearLocalCache() async {
    _dash = null;
    _sub = null;
    _cachedAt = null;
    _fresh = false;
    _kicked = false;
    try {
      final f = await _cacheFile();
      if (await f.exists()) {
        await f.delete();
      }
    } catch (e) {
      Log.w("MclashAccountService.clearLocalCache 删除缓存失败 $e");
    }
    notifyListeners();
  }

  /// 会话被服务端判定无效（业务码 40100 或 HTTP 401）。
  ///
  /// 实测后端鉴权失败会返回 **HTTP 401 + 空响应体**，异常文本只有
  /// 「请求失败（code 401）」。旧实现只匹配 40100 / Unauthorized 等字符串，
  /// 因而永远识别不到这种最真实的过期响应。优先看结构化状态码，字符串匹配
  /// 仅作为旧后端的兼容兜底。
  static bool isTokenInvalid(Object e) {
    if (e is MclashApiError && e.isUnauthorized) {
      return true;
    }
    if (e is CBoardException && e.isUnauthorized) {
      return true;
    }
    final s = e.toString().toLowerCase();
    return s.contains("40100") ||
        s.contains("token 无效") ||
        s.contains("token invalid") ||
        s.contains("unauthorized") ||
        RegExp(r"(?:http|code)\s*[:：]?\s*401\b").hasMatch(s);
  }

  Future<void> forceSignOutLocally(String reason) {
    final running = _signOutInflight;
    if (running != null) {
      return running;
    }
    final future = _forceSignOutLocally(reason);
    _signOutInflight = future;
    return future.whenComplete(() {
      if (identical(_signOutInflight, future)) {
        _signOutInflight = null;
      }
    });
  }

  Future<void> _forceSignOutLocally(String reason) async {
    Log.w("MclashAccountService: 本地强制退出登录（$reason）");
    if (MclashApi.isLoggedIn) {
      try {
        await MclashApi.logout();
      } catch (_) {}
    }
    // 停止 5 分钟定时刷新，避免已经退登的账号服务继续持有旧数据。
    stop();
    await clearLocalCache();
    // 令牌失效与用户主动退出一样，都必须清掉按设备签发的授权租约；
    // 否则旧账号的「已校验/已封禁」结论会套到下一次登录的账号上。
    await MclashEntitlement.clearLease();
  }

  Timer? _timer;

  bool _started = false;

  void start() {
    if (_started) {
      unawaited(refresh());
      return;
    }
    _started = true;
    unawaited(loadCache());
    refresh();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => refresh());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _started = false;
    _dash = null;
    _sub = null;
    _kicked = false;
    _fresh = false;
    notifyListeners();
  }

  Future<void> refreshIfStale({
    Duration maxAge = const Duration(seconds: 60),
  }) async {
    if (!isStale(_cachedAt, maxAge)) {
      return;
    }
    await refresh();
  }

  @visibleForTesting
  static bool isStale(DateTime? cachedAt, Duration maxAge, {DateTime? now}) {
    if (cachedAt == null) {
      return true;
    }
    final at = now ?? DateTime.now();
    return at.difference(cachedAt) >= maxAge;
  }

  void markKicked() {
    _kicked = true;
    notifyListeners();
  }

  Future<void> disconnectIfBlocked() async {
    if (!isBlocked) {
      return;
    }
    if (!_fresh && !_loading) {
      Log.i("MclashAccountService: 受限判定不是最新数据($blockTitle)，先复核再断开");
      await refresh();
      return;
    }
    // 账号被封禁 → 直接退出登录：不能让被封的账号继续挂在「已登录」状态里。
    // 退出后用户回到登录页，并在那里看到具体原因（服务端也会继续拒绝其登录）。
    if (blockKind == MclashBlockKind.accountDisabled) {
      await _forceLogoutForBan();
      return;
    }
    final started = await VPNService.getStarted();
    if (!started) {
      return;
    }
    Log.w("MclashAccountService: 账号受限($blockTitle)，已断开连接");
    await VPNService.stop();
  }

  /// 被强制下线时要带给登录页的原因。
  static String _pendingLoginNotice = "";

  static String get pendingLoginNotice => _pendingLoginNotice;

  static void setPendingLoginNotice(String text) {
    _pendingLoginNotice = text;
  }

  /// 登录页取走原因（取走即清空，避免每次进登录页都弹）。
  static String takePendingLoginNotice() {
    final text = _pendingLoginNotice;
    _pendingLoginNotice = "";
    return text;
  }

  /// 封禁原因文案里是不是在说「账号」被封（而不是套餐被停用）。
  /// 账号封禁要在登录环节处理；套餐停用只拦连接。
  static bool looksLikeAccountBan(String reason) {
    final text = reason.replaceAll(" ", "");
    if (text.isEmpty) {
      return false;
    }
    final aboutAccount = text.contains("账号") ||
        text.contains("帐号") ||
        text.contains("账户") ||
        text.contains("用戶") ||
        text.contains("用户");
    final banned = text.contains("禁用") ||
        text.contains("封禁") ||
        text.contains("停用") ||
        text.contains("封号") ||
        text.contains("冻结");
    return aboutAccount && banned;
  }

  Future<void> _forceLogoutForBan() async {
    final reason =
        blockText.isEmpty ? MclashI18n.t.accountBlock.banFallback : blockText;
    if (_pendingLoginNotice.isEmpty) {
      _pendingLoginNotice = reason;
    }
    Log.w("MclashAccountService: 账号被封禁，强制退出登录并提示原因");
    if (!MclashApi.isLoggedIn) {
      // 测试 / 本来就没登录：只留下提示，不发网络请求
      return;
    }
    try {
      await MclashApi.logout();
    } catch (e) {
      Log.w("MclashAccountService: 强制退出登录失败（忽略）$e");
    }
    // 一起清掉账号缓存，否则界面还挂着被封账号的套餐信息
    await clearLocalCache();
  }

  Future<void> refresh() {
    if (!MclashApi.isLoggedIn) {
      return Future<void>.value();
    }
    final running = _refreshInflight;
    if (running != null) {
      return running;
    }
    final future = _refresh();
    _refreshInflight = future;
    return future.whenComplete(() {
      if (identical(_refreshInflight, future)) {
        _refreshInflight = null;
      }
    });
  }

  Future<void> _refresh() async {
    _loading = true;
    try {
      Map<String, dynamic>? dash;
      Map<String, dynamic>? sub;
      await Future.wait([
        MclashApi.dashboard().then((v) => dash = v).catchError((e) async {
          Log.w("account: dashboard failed $e");
          if (isTokenInvalid(e)) {
            // 必须等待本地会话、账号缓存和租约都清完，后面的成功分支才能
            // 通过 isLoggedIn 检查阻止「退登后又把旧账号租约写回来」。
            await forceSignOutLocally("dashboard: $e");
          }
          return null;
        }),
        MclashApi.subscription().then((v) => sub = v).catchError((e) async {
          Log.w("account: subscription failed $e");
          if (isTokenInvalid(e)) {
            await forceSignOutLocally("subscription: $e");
          }
          return null;
        }),
      ]);
      // 两个请求并发时，其中一个可能已确认 401 并完成本地退登。
      // 此时另一个请求即使侥幸成功，也不能把旧账号数据/租约重新写回来。
      if (!MclashApi.isLoggedIn) {
        _fresh = false;
        return;
      }
      if (dash != null) {
        _dash = dash;
      }
      if (sub != null) {
        _sub = sub;
      }
      if (dash != null || sub != null) {
        _fresh = true;
        _cachedAt = DateTime.now();
        unawaited(_saveCache());
        // 一次成功的联网校验 → 续上授权租约（到期时间一并落盘，离线也能判到期）。
        //
        // 这里**必须 await**：授权闸门在复核成功后会紧跟着 `load(force:true)` 重读
        // 租约，如果本次写入还在路上（以前是 unawaited），闸门就会读到上一版旧租约，
        // 把"刚复核出来的结论"覆盖掉 —— 表现就是"已经复核通过、却仍然被拦"。
        await MclashEntitlement.recordFromAccount(
          info,
          blocked: isBlocked,
          reason: blockText,
          purgeOnBlock: shouldPurgeOnBlock(blockKind),
        );
      }
    } finally {
      _loading = false;
      notifyListeners();
      unawaited(disconnectIfBlocked());
    }
  }

  bool get isBlocked => blockKind != MclashBlockKind.none;

  /// 设备名额是否已用满（`used >= limit`）—— **软提示，绝不拦连接**。
  ///
  /// 与 [isBlocked] 的分工：
  ///  · [isBlocked]（含 deviceFull）= 服务端明确拒绝了本机（订阅下发伪节点）；
  ///  · [deviceQuotaReached] = 名额恰好用满，本机仍在授权范围内。
  ///    上限 5 台时的第 5 台就是这种：能正常更新订阅、正常连接，
  ///    只是"再加新设备得先升级/删设备"，所以在界面上提示一下就够了。
  bool get deviceQuotaReached {
    if (isBlocked) {
      return false;
    }
    final acc = info;
    if (!acc.hasData) {
      return false;
    }
    final limit = acc.deviceLimit ?? 0;
    final used = acc.deviceUsed ?? 0;
    return limit > 0 && used >= limit;
  }

  /// 名额用满时的**非阻断**提示文案（空串 = 不提示）。
  String get deviceQuotaHint {
    if (!deviceQuotaReached) {
      return "";
    }
    final limit = info.deviceLimit ?? 0;
    final used = info.deviceUsed ?? 0;
    return MclashI18n.t.accountBlock.quotaFull(used: used, limit: limit);
  }

  bool get blockingDataFresh => _fresh;

  MclashBlockKind get blockKind {
    if (_kicked) {
      return MclashBlockKind.deviceKicked;
    }
    switch (_payloadNotice.state) {
      case MclashNoticeState.expired:
        return MclashBlockKind.expired;
      case MclashNoticeState.inactive:
        return looksLikeAccountBan(_payloadNotice.reason)
            ? MclashBlockKind.accountDisabled
            : MclashBlockKind.subscriptionDisabled;
      case MclashNoticeState.deviceOverLimit:
        return MclashBlockKind.deviceFull;
      case MclashNoticeState.notFound:
        return MclashBlockKind.noSubscription;
      case MclashNoticeState.other:
        return MclashBlockKind.serverUnavailable;
      case MclashNoticeState.ok:
      case MclashNoticeState.unknown:
        break;
    }
    if (!_fresh) {
      return MclashBlockKind.none;
    }
    final acc = info;
    if (!acc.hasData) {
      return MclashBlockKind.none;
    }
    final status = acc.statusNormalized;

    // 只认**明确**的停用/到期（大小写/中文/服务端变体都归一化过）。
    // 旧实现用 `status == "active"` 逐字比较：服务端返回 "Active"/"ACTIVE"
    // 或任何没见过的取值时，正常套餐会被判成「套餐已被禁用」，用户看到的就是
    // 「套餐显示无效、连不上」；未知状态现在交回给服务端订阅内容兜底。
    final expired = _sub?["is_expired"] == true ||
        acc.isExplicitlyExpired ||
        status == "expired" ||
        status == "expire";

    if (acc.explicitIsActiveFlag == false) {
      // 服务端明确置 is_active=false → 停用
      return MclashBlockKind.subscriptionDisabled;
    }
    if (acc.isExplicitlyDisabled || status == "disabled" || status == "inactive") {
      return MclashBlockKind.subscriptionDisabled;
    }
    if (expired) {
      return MclashBlockKind.expired;
    }
    if (!acc.isActive) {
      // 走到这里说明状态不明确（既不是可用也不是明确停用）→ 不拦连接
      Log.w("MclashAccountService: 订阅状态不明确（status=\"$status\"）→ 不拦连接，交由服务端订阅内容兜底");
      return MclashBlockKind.none;
    }

    // ⚠️ 这里以前有一条 `limit > 0 && used >= limit → deviceFull`。**已删除**：
    //    「名额用满」不等于「本机不被允许」。上限 5 台时，第 5 台用的就是最后一个
    //    合法名额，used/limit 恰好是 5/5 —— 旧判定把这一台也当成超限，于是
    //    第 5 台设备一更新订阅就被拦：VPNService.stop() 主动断开 + 连接闸门拒绝，
    //    界面上弹「设备数量已达上限 / 升级设备数量」。用户看到的正是
    //    「还在允许范围内，却提示要升级设备、点连接连不上」。
    //
    //    本机到底有没有超限，**只有服务端说了算**：超限设备拿到的是伪节点
    //    （`❌ 原因: 设备数量超限` + `💡 解决:`），上面 `_payloadNotice` 那条分支
    //    会把它判成 deviceFull 并硬拦（第 6 台设备走的就是这条）。
    //    名额满则只做升级引导，见 [deviceQuotaReached] / [deviceQuotaHint]。

    if (acc.hasSubscription) {
      return MclashBlockKind.none;
    }
    final url = (_sub?["subscription_url"] ?? _sub?["subscribe_url"] ?? "")
        .toString();
    if (url.isEmpty && acc.planName.isEmpty && acc.remainingDays == null) {
      return MclashBlockKind.noSubscription;
    }
    return MclashBlockKind.none;
  }

  String get blockTitle {
    switch (blockKind) {
      case MclashBlockKind.expired:
        return MclashI18n.t.accountBlock.titleExpired;
      case MclashBlockKind.deviceFull:
        return MclashI18n.t.accountBlock.titleDeviceFull;
      case MclashBlockKind.accountDisabled:
        return MclashI18n.t.accountBlock.titleAccountDisabled;
      case MclashBlockKind.subscriptionDisabled:
        return MclashI18n.t.accountBlock.titlePlanDisabled;
      case MclashBlockKind.noSubscription:
        return MclashI18n.t.accountBlock.titleNoPlan;
      case MclashBlockKind.deviceKicked:
        return MclashI18n.t.accountBlock.titleDeviceRemoved;
      case MclashBlockKind.serverUnavailable:
        return MclashI18n.t.accountBlock.titleServiceUnavailable;
      case MclashBlockKind.none:
        return "";
    }
  }

  String get blockText {
    final notice = _payloadNotice;
    if (notice.blocked && notice.fullText.isNotEmpty) {
      return notice.fullText;
    }
    switch (blockKind) {
      case MclashBlockKind.expired:
        return MclashI18n.t.accountBlock.textExpired;
      case MclashBlockKind.deviceFull:
        final limit = info.deviceLimit ?? 0;
        final used = info.deviceUsed ?? 0;
        return MclashI18n.t.accountBlock.textDeviceFull(used: used, limit: limit);
      case MclashBlockKind.accountDisabled:
        return MclashI18n.t.accountBlock.textAccountDisabled;
      case MclashBlockKind.subscriptionDisabled:
        return MclashI18n.t.accountBlock.textPlanDisabled;
      case MclashBlockKind.noSubscription:
        return MclashI18n.t.accountBlock.textNoPlan;
      case MclashBlockKind.deviceKicked:
        return MclashI18n.t.accountBlock.textDeviceRemoved;
      case MclashBlockKind.serverUnavailable:
        return MclashI18n.t.accountBlock.textServiceUnavailable;
      case MclashBlockKind.none:
        return "";
    }
  }

  Future<MclashBlockKind> verifyBeforeConnect() async {
    final payloadBlocked = _payloadNotice.blocked;
    if (!_fresh && !payloadBlocked && MclashApi.isLoggedIn) {
      await refresh();
    }
    return blockKind;
  }

  String get blockEmoji {
    switch (blockKind) {
      case MclashBlockKind.expired:
        return "⏰";
      case MclashBlockKind.deviceFull:
        return "📱";
      case MclashBlockKind.accountDisabled:
      case MclashBlockKind.subscriptionDisabled:
        return "🚫";
      case MclashBlockKind.noSubscription:
        return "🛒";
      case MclashBlockKind.deviceKicked:
        return "⚠️";
      case MclashBlockKind.serverUnavailable:
        return "🛠";
      case MclashBlockKind.none:
        return "";
    }
  }

  String get statusBarText {
    if (isBlocked) {
      return "$blockEmoji $blockTitle";
    }
    final acc = info;
    final parts = <String>[
      if (acc.planName.isNotEmpty) acc.planName,
      if ((acc.remainingDays ?? 0) > 0)
        MclashI18n.t.accountBlock.remainingDays(days: acc.remainingDays!),
      if ((acc.deviceLimit ?? 0) > 0)
        MclashI18n.t.accountBlock.deviceUsage(
          used: acc.deviceUsed ?? 0,
          limit: acc.deviceLimit!,
        ),
    ];
    return parts.isEmpty ? "" : parts.join(" · ");
  }

  bool get expiringSoon {
    if (isBlocked) {
      return false;
    }
    final remaining = info.remainingDays ?? 0;
    return remaining > 0 && remaining <= 7;
  }
}
