library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:mclash/app/runtime/return_result.dart';
import 'package:mclash/app/utils/did.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/path_utils.dart';
import 'package:mclash/mf/mclash_account_info.dart';
import 'package:mclash/mf/mclash_i18n.dart';
import 'package:path/path.dart' as path;

/// 授权租约的判定结果。
enum MclashEntitlementState {
  /// 允许连接
  ok,

  /// 套餐已到期（离线也能判定：到期时间存在租约里）
  expired,

  /// 账号/套餐被服务端禁用或订阅下发受限
  blocked,

  /// 需要联网校验（本机没有任何可信的校验记录）
  needVerify,

  /// 联网校验失败且已超过宽限期
  verifyFailed,

  /// 系统时间被回拨 / 本地授权数据被改动
  tampered,
}

class MclashEntitlementDecision {
  const MclashEntitlementDecision(
    this.allowed,
    this.state,
    this.title,
    this.message,
  );

  final bool allowed;
  final MclashEntitlementState state;
  final String title;
  final String message;

  static const MclashEntitlementDecision allow = MclashEntitlementDecision(
    true,
    MclashEntitlementState.ok,
    "",
    "",
  );
}

/// 本地「授权租约」：把**服务端确认过的**到期时间与受限状态记在本地，
/// 并加上 HMAC 防手工篡改。
///
/// 解决的问题（产品要求：到期 / 被禁用 → 不能连、旧的配置文件也不能用）：
///  1. 以前只有「已经知道被封」才拦（`mclashCheckAccountGate` 里 `if (!isBlocked) return true`），
///     而唯一的在线受限信号（订阅伪节点）因为 `Isolate.run` 静态字段丢失从不生效；
///  2. 只要 App 处于离线 / 拿不到账号接口，`_fresh` 就是 false，
///     于是**过期的用户照样能用磁盘上旧的 profiles/*.yaml 连出去**。
///
/// 现在：
///  · 到期时间落盘 → **离线也能判到期**，到点即拒绝连接并清理配置档；
///  · 受限状态落盘 → 服务端一确认封禁，立即拒绝 + 清理；
///  · 校验新鲜度（TTL）→ 长期不联网校验就不能连（拿到旧配置也没用）；
///  · 时钟回拨检测 → 把系统时间调回去也会被要求重新联网校验。
///
/// 有意保留的宽限：接口暂时不可用（厂商侧故障）时，只要还在 [offlineGrace]
/// 之内仍允许连接，避免把**正常付费用户**一起锁死；超过就一律拒绝。
abstract final class MclashEntitlement {
  static const String fileName = "entitlement_lease.json";

  static const int _leaseFormatVersion = 1;

  /// 一次成功联网校验的有效期：超过后连接前必须先联网校验。
  static Duration leaseTtl = const Duration(hours: 24);

  /// 联网校验失败（网络/接口故障）时的最大宽限。
  static Duration offlineGrace = const Duration(hours: 72);

  /// 允许的墙钟回拨容差。
  static const Duration clockSlack = Duration(minutes: 10);

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  @visibleForTesting
  static Future<String> Function()? debugDirOverride;

  @visibleForTesting
  static Future<String> Function()? debugKeyOverride;

  @visibleForTesting
  static Future<bool> Function()? onlineVerifyOverride;

  /// 测试注入：替代「从钥匙串读旧设备标识」（生产恒为 null）。
  @visibleForTesting
  static Future<String?> Function()? debugLegacyDidOverride;

  /// 测试注入：替代「旧设备标识推导出的旧签名密钥」（生产恒为 null）。
  @visibleForTesting
  static Future<String?> Function()? debugLegacyKeyOverride;

  @visibleForTesting
  static Future<void> Function()? purgeOverride;

  /// 由 App 启动流程注入：做一次联网账号校验，成功（拿到最新账号数据）返回 true。
  /// 注意：成功路径内部会调用 [record] 把租约续上。
  static Future<bool> Function()? onlineVerify;

  /// 由 App 启动流程注入：清理本地订阅/配置档/节点缓存并停掉内核。
  static Future<void> Function()? purgeAction;

  static bool _loaded = false;

  static DateTime? _verifiedAt;
  static DateTime? _expireAt;
  static DateTime? _lastSeenAt;
  static bool _blocked = false;
  static String _blockReason = "";

  /// 受限是否属于"致命"（到期/被禁用/无套餐/设备被踢）→ 需要连本地配置档一起清掉。
  /// 设备数超限、服务端暂时不可用属于可自助恢复的受限，只拦连接不清档。
  static bool _blockFatal = true;

  static bool _tampered = false;

  /// 签名不匹配（本地授权数据/设备标识变化）—— 与"时钟回拨"分开记：
  /// 前者在已登录且联网复核失败时可以放行（服务端仍会兜底），后者必须拦。
  static bool _tamperedLocal = false;

  /// 本次加载是否已尝试用钥匙串里的旧设备标识修复签名（避免反复递归）。
  static bool _repairAttempted = false;
  static bool _purged = false;

  /// 升级播种的宽限窗口（比离线宽限更长）。
  ///
  /// 真机报障：软件更新后提示「无法确认套餐状态」。更新本身不会清数据，但租约
  /// 可能因为设备标识变化/HMAC 校验失败被丢弃；此时账号缓存里仍有几天前的
  /// 「最后成功校验时间」。72 小时的离线宽限太短，老用户一升级就撞上。
  static const Duration seedGrace = Duration(days: 7);

  /// 由 App 启动流程注入：当前是否已登录（无租约时用于区分「未登录」与「网络问题」）
  static bool Function()? hasSession;

  /// 受限状态下重新联网复核的最小间隔。
  static const Duration _recheckGap = Duration(minutes: 5);

  static DateTime? get verifiedAt => _verifiedAt;
  static DateTime? get expireAt => _expireAt;
  static bool get blocked => _blocked;
  static bool get tampered => _tampered;

  static Future<File> _file() async {
    final dir = await (debugDirOverride?.call() ?? PathUtils.profileDir());
    return File(path.join(dir, fileName));
  }

  /// 租约签名密钥。返回 null 表示**拿不到设备标识** —— 此时 fail-closed：
  /// 绝不回落成固定常量（固定常量等于公开密钥，任何人都能伪造一份"已校验"的租约，
  /// 于是过期/被封的账号可以自己造一张永久有效的许可）。
  static Future<String?> _signKey() async {
    final override = debugKeyOverride;
    if (override != null) {
      final key = await override();
      return key.isEmpty ? null : key;
    }
    try {
      final did = await Did.getDid();
      if (did.isNotEmpty) {
        return "mclash.entitlement.v1.$did";
      }
    } catch (_) {}
    return null;
  }

  static String _signature(Map<String, dynamic> body, String key) {
    final canonical = jsonEncode(body);
    return Hmac(sha256, utf8.encode(key)).convert(utf8.encode(canonical)).toString();
  }

  static Map<String, dynamic> _body() => <String, dynamic>{
    "v": _leaseFormatVersion,
    "verifiedAt": _verifiedAt?.toIso8601String(),
    "expireAt": _expireAt?.toIso8601String(),
    "lastSeenAt": _lastSeenAt?.toIso8601String(),
    "blocked": _blocked,
    "blockFatal": _blockFatal,
    "reason": _blockReason,
  };

  /// 写入租约的串行队列。
  ///
  /// 必须是串行的：check() 里有 `unawaited(_persist())`（只更新 lastSeenAt），
  /// 紧接着联网校验成功又会写一份"真正校验过"的租约。如果两次写并发，
  /// 先入队但后完成的那份（字段是旧的/空的）会把好租约覆盖掉 ——
  /// 表现就是偶发"联网校验成功了却又要校验/拒绝连接"。
  static Future<void> _persistQueue = Future<void>.value();

  static Future<void> _persist() {
    final body = _body(); // 在 await 之前同步快照（避免被 load() 重置影响）
    // 注意：不要在这里用 Future.timeout —— 它会在 widget 测试的 fake_async
    // 里留下一个 pending timer，让整个测试报 "Pending timers"。
    final next = _persistQueue.then((_) => _writeLeaseBody(body));
    _persistQueue = next.catchError((Object _) {});
    return next;
  }

  static Future<void> _writeLeaseBody(Map<String, dynamic> body) async {
    try {
      final key = await _signKey();
      if (key == null) {
        Log.w("MclashEntitlement: 拿不到设备标识，拒绝写入授权租约（fail-closed）");
        return;
      }
      final f = await _file();
      final payload = <String, dynamic>{...body, "sig": _signature(body, key)};
      await f.writeAsString(jsonEncode(payload), flush: true);
    } catch (e) {
      Log.w("MclashEntitlement: 写入授权租约失败 $e");
    }
  }

  /// 把租约 body 的字段套到内存状态上（正常加载与"修复后重签"共用）。
  static void _applyBody(Map<String, dynamic> map) {
    _verifiedAt = DateTime.tryParse(map["verifiedAt"]?.toString() ?? "");
    _expireAt = DateTime.tryParse(map["expireAt"]?.toString() ?? "");
    _lastSeenAt = DateTime.tryParse(map["lastSeenAt"]?.toString() ?? "");
    _blocked = map["blocked"] == true;
    _blockFatal = map["blockFatal"] != false;
    _blockReason = (map["reason"] ?? "").toString();
  }

  /// 尝试用「钥匙串里保留的旧设备标识」修复租约签名。
  ///
  /// 只有同时满足两条才修复（否则视为真的被改动，保持原拦截逻辑）：
  ///   1. 钥匙串里存在一个与当前不同的旧 DID；
  ///   2. 用旧 DID 算出的 HMAC **正好等于**租约里的签名 —— 这是"历史真租约"
  ///      的强证据，用户自己编不出来（普通改文件不会恰好匹配旧密钥）。
  static Future<bool> _tryRepairLeaseWithLegacyDid(
    Map<String, dynamic> body,
    String sig,
  ) async {
    try {
      // 旧设备标识：生产从钥匙串读；测试用注入
      final legacyDid = debugLegacyDidOverride != null
          ? await debugLegacyDidOverride!.call()
          : await Did.legacyDid().timeout(
              const Duration(milliseconds: 1000),
              onTimeout: () => null,
            );
      final legacyKey = debugLegacyKeyOverride != null
          ? await debugLegacyKeyOverride!.call()
          : (legacyDid == null || legacyDid.isEmpty
              ? null
              : "mclash.entitlement.v1.$legacyDid");
      if (legacyKey == null || legacyKey.isEmpty) {
        return false;
      }
      final currentKey = await _signKey();
      if (currentKey == legacyKey) {
        return false;
      }
      final legacySig = _signature(body, legacyKey);
      if (sig.isEmpty || legacySig != sig) {
        // 旧密钥也对不上 → 是真的被改过，交给调用方按"篡改"处理
        return false;
      }
      // 采纳旧设备标识（生产环境；测试注入时只有旧密钥、没有 DID）
      if (debugLegacyDidOverride == null &&
          legacyDid != null &&
          legacyDid.isNotEmpty) {
        await Did.adopt(legacyDid);
      }
      _applyBody(body);
      _tampered = false;
      _tamperedLocal = false;
      // 用**当前**密钥重签一份，避免下次启动再次判定签名不匹配
      await _persist();
      Log.i(
        "MclashEntitlement: 租约是用旧设备标识签发的 → 已修复并重签"
        "（设备标识曾被轮换，套餐无需重新校验）",
      );
      return true;
    } catch (e) {
      Log.w("MclashEntitlement: 尝试修复授权租约失败（忽略）$e");
      return false;
    }
  }

  /// 读取磁盘上的租约。`force` 为 true 时强制重读。
  static Future<void> load({bool force = false}) async {
    if (_loaded && !force) {
      return;
    }
    _loaded = true;
    _verifiedAt = null;
    _expireAt = null;
    _lastSeenAt = null;
    _blocked = false;
    _blockFatal = true;
    _blockReason = "";
    _tampered = false;
    _tamperedLocal = false;
    try {
      // fail-closed：没有设备标识就无法判断租约真伪（也签不出来），一律视为被改动。
      final key = await _signKey();
      if (key == null) {
        _tampered = true;
        Log.w("MclashEntitlement: 拿不到设备标识，无法校验授权租约 → 视为被改动");
        return;
      }
      final f = await _file();
      if (!await f.exists()) {
        return;
      }
      final raw = await f.readAsString();
      if (raw.trim().isEmpty) {
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _tampered = true;
        return;
      }
      final map = decoded.map((k, v) => MapEntry(k.toString(), v));
      final sig = (map.remove("sig") ?? "").toString();
      if (sig.isEmpty || sig != _signature(map, key)) {
        // 先别急着判"被改动"：设备标识（DID）曾因存储迁移/重装被轮换过，
        // 这种情况旧租约的签名当然对不上。若钥匙串里还留着旧 DID，
        // 采纳它就能让旧租约继续有效（用户不用重新登录/续费）。
        if (!_repairAttempted && await _tryRepairLeaseWithLegacyDid(map, sig)) {
          _repairAttempted = true;
          await load(force: true);
          return;
        }
        _tampered = true;
        _tamperedLocal = true;
        Log.w("MclashEntitlement: 授权租约签名不匹配（设备标识轮换或本地数据被改动）→ 视为未校验");
        return;
      }
      _applyBody(map);
      Log.i(
        "MclashEntitlement: 已载入授权租约（校验于 ${_verifiedAt?.toIso8601String() ?? "无"}，"
        "到期 ${_expireAt?.toIso8601String() ?? "无"}，受限=$_blocked）",
      );
    } catch (e) {
      Log.w("MclashEntitlement: 读取授权租约失败（视为未校验）$e");
    }
  }

  /// 把「服务端确认过的」结果写进租约。
  static Future<void> record({
    DateTime? expireAt,
    required bool blocked,
    String reason = "",
    bool purgeOnBlock = true,
  }) async {
    await load();
    final at = now();
    _verifiedAt = at;
    _lastSeenAt = at;
    _expireAt = expireAt;
    _blocked = blocked;
    _blockFatal = blocked ? purgeOnBlock : true;
    _blockReason = blocked ? reason : "";
    _tampered = false;
    if (!blocked) {
      _purged = false;
    }
    await _persist();
    if (blocked && purgeOnBlock) {
      await purge(reason: reason.isEmpty ? "账号受限" : reason);
    }
  }

  /// 从账号数据记录租约（`refresh()` 成功后调用）。
  static Future<void> recordFromAccount(
    MclashAccountInfo info, {
    required bool blocked,
    String reason = "",
    bool purgeOnBlock = true,
  }) {
    final at = now();
    return record(
      expireAt: parseExpireAt(info.expireDate, info.remainingDays, at),
      blocked: blocked,
      reason: reason,
      purgeOnBlock: purgeOnBlock,
    );
  }

  /// 服务端明确下发受限（订阅伪节点 / 账号接口）时调用。
  static Future<void> markBlocked(String reason, {bool purge = true}) async {
    await load();
    if (_blocked && _blockReason == reason) {
      if (purge) {
        await MclashEntitlement.purge(reason: reason);
      }
      return;
    }
    _blocked = true;
    _blockFatal = purge;
    _blockReason = reason;
    _verifiedAt = now();
    _lastSeenAt = _verifiedAt;
    await _persist();
    if (purge) {
      // 注意：参数名 purge 会遮蔽静态方法 purge()，这里必须写全限定名。
      await MclashEntitlement.purge(reason: reason.isEmpty ? "账号受限" : reason);
    }
  }

  /// 服务端下发「本机可用」（订阅里有真节点）时调用：解除**非致命**受限记录。
  ///
  /// 为什么需要它：设备数超限这类限制本来就是服务端在每次下发时重新裁决的
  /// （超限设备拿到伪节点，用户在面板删掉旧设备后立刻又能拿到真节点）。
  /// 本地那条"超限"记录要是不解除，用户明明已经恢复名额、订阅也正常，
  /// 仍然会被授权闸门按旧记录继续拒绝（[check] 最长 [_recheckGap] 才复核一次）。
  ///
  /// **不动**致命受限（到期 / 封禁 / 被踢），也**不改** [verifiedAt]／[expireAt]：
  /// 这只是解除一条可自助恢复的限制，不是一次账号校验。
  static Future<void> clearNonFatalBlock() async {
    await load();
    if (!_blocked || _blockFatal) {
      return;
    }
    Log.i(
      "MclashEntitlement: 服务端已下发可用订阅 → 解除非致命受限"
      "（${_blockReason.isEmpty ? "未知" : _blockReason}）",
    );
    _blocked = false;
    _blockReason = "";
    _blockFatal = true;
    await _persist();
  }

  /// 退出登录时清掉租约：换账号/重新登录后必须重新校验，
  /// 否则旧账号的"已校验/到期"结论会套在新账号上。
  static Future<void> clearLease() async {
    _verifiedAt = null;
    _expireAt = null;
    _lastSeenAt = null;
    _blocked = false;
    _blockFatal = true;
    _blockReason = "";
    _tampered = false;
    _loaded = true;
    try {
      final f = await _file();
      if (await f.exists()) {
        await f.delete();
      }
    } catch (e) {
      Log.w("MclashEntitlement.clearLease 删除租约失败 $e");
    }
    Log.i("MclashEntitlement: 已清除授权租约（退出登录）");
  }

  /// 首次升级 / 本机没有租约时，用账号缓存里「最后一次成功联网校验的时间」播种，
  /// 避免老用户升级后因为暂时连不上账号接口而被直接拦在门外。
  static Future<bool> seedFromAccountCache({
    required DateTime? cachedAt,
    required DateTime? expireAt,
    required bool blocked,
  }) async {
    await load();
    if (_verifiedAt != null || _blocked || _tampered || blocked) {
      return false;
    }
    if (cachedAt == null) {
      return false;
    }
    final at = now();
    if (at.difference(cachedAt) > seedGrace) {
      return false;
    }
    if (expireAt != null && !at.isBefore(expireAt)) {
      return false;
    }
    _verifiedAt = cachedAt;
    _expireAt = expireAt;
    _lastSeenAt = at;
    await _persist();
    Log.i(
      "MclashEntitlement: 已用账号缓存播种授权租约"
      "（校验于 ${cachedAt.toIso8601String()}，到期 ${expireAt?.toIso8601String() ?? "未知"}）",
    );
    return true;
  }

  /// 解析服务端给的到期时间。只给日期时按当天 23:59:59 算。
  static DateTime? parseExpireAt(String raw, int? remainingDays, DateTime from) {
    final text = raw.trim();
    if (text.isNotEmpty) {
      final normalized = text.replaceAll("T", " ").replaceAll("/", "-");
      final direct = DateTime.tryParse(normalized);
      if (direct != null) {
        if (!normalized.contains(":")) {
          return DateTime(direct.year, direct.month, direct.day, 23, 59, 59);
        }
        return direct;
      }
    }
    if (remainingDays != null && remainingDays > 0) {
      return from.add(Duration(days: remainingDays));
    }
    return null;
  }

  /// 连接前判定。这是「到期/被封 → 不能连」的唯一权威入口。
  static Future<MclashEntitlementDecision> check({bool allowNetwork = true}) async {
    await load();
    var at = now();

    // 0) 时钟回拨：把系统时间调回去并不能恢复授权
    final seen = _lastSeenAt;
    if (seen != null && at.isBefore(seen.subtract(clockSlack))) {
      Log.w("MclashEntitlement: 检测到系统时间回拨（now=$at lastSeen=$seen）→ 必须联网校验");
      final ok = allowNetwork && await _verifyOnlineBounded();
      if (!ok) {
        return MclashEntitlementDecision(
          false,
          MclashEntitlementState.tampered,
          MclashI18n.t.entitlementMsg.tamperedTitle,
          MclashI18n.t.entitlementMsg.tamperedClock,
        );
      }
      // 校验成功后账号层已在内存里更新租约（record()/debugSetLease）。
      // 不要无条件 load(force:true)：文件读写在 CI/慢盘上可能滞后，
      // 会读到旧租约导致偶发"校验成功了却仍按旧状态判定"。
      if (_verifiedAt == null) {
        await load(force: true);
      }
      at = now();
    }

    _lastSeenAt = at;
    unawaited(_persist());

    // 1) 服务端已确认受限 → 拒绝（离线同样生效）。
    //    受限可能已经被解除（例如用户删掉了超限设备），所以先按 [_recheckGap]
    //    节流尝试联网复核一次；复核后仍受限才按"致命/非致命"决定是否清档。
    if (_blocked) {
      if (allowNetwork) {
        final lastVerified = _verifiedAt;
        final needsRecheck =
            lastVerified == null || at.difference(lastVerified) >= _recheckGap;
        if (needsRecheck) {
          final ok = await _verifyOnlineBounded();
          if (ok) {
            // 同上：优先信内存（本次校验刚写入），只有内存仍无记录才回读文件。
            if (_verifiedAt == null) {
              await load(force: true);
            }
            at = now();
            if (!_blocked) {
              final exp = _expireAt;
              if (exp != null && !at.isBefore(exp)) {
                await purge(reason: "套餐已到期");
                return _expiredDecision(exp);
              }
              return MclashEntitlementDecision.allow;
            }
          }
        }
      }
      if (_blockFatal) {
        await purge(reason: _blockReason.isEmpty ? "账号受限" : _blockReason);
        return _blockedDecision();
      }
      // 非致命受限（设备数超限、服务端暂时不可用）**不能变成长期拒绝理由**：
      // 这类限制本来就该由服务端在每次订阅下发里重新裁决（超限设备拿到的是伪节点），
      // 客户端凭一份陈旧记录一直拒绝，就会把"名额刚好用满、但完全合法"的那台设备
      // （上限 5 台时的第 5 台）永久拦在门外 —— 真机报障就是这个现象。
      // 所以只在"刚刚确认过"（[_recheckGap] 之内，含本次复核成功）时才拦。
      final confirmedAt = _verifiedAt;
      final stale =
          confirmedAt == null || at.difference(confirmedAt) > _recheckGap;
      if (stale) {
        Log.w(
          "MclashEntitlement: 非致命受限（${_blockReason.isEmpty ? "未知" : _blockReason}）"
          "记录已陈旧（${confirmedAt?.toIso8601String() ?? "无"}）且无法联网复核 → 放行；"
          "设备名额类限制不构成长期拒绝理由",
        );
        return MclashEntitlementDecision.allow;
      }
      return _blockedDecision();
    }

    // 2) 到期时间到点 → 拒绝（离线同样生效），并清掉本地配置档
    final expire = _expireAt;
    if (expire != null && !at.isBefore(expire)) {
      await purge(reason: "套餐已到期");
      return _expiredDecision(expire);
    }

    // 3) 本机没有任何可信校验记录 → 必须先联网校验一次
    final verified = _verifiedAt;
    if (verified == null) {
      final ok = allowNetwork && await _verifyOnlineBounded();
      if (!ok) {
        if (_tampered) {
          // 本地数据被改动 ≠ 用户必须立即重新登录：会话仍然有效时，
          // 只需联网复核一次就能自动续上租约，不强制要求重新登录。
          // （多数场景其实是升级/重装导致设备标识轮换，旧租约签名自然对不上）
          final loggedIn = hasSession?.call() ?? false;
          if (loggedIn) {
            Log.w(
              "MclashEntitlement: 本地租约数据被改动"
              "${_tamperedLocal ? "（签名不匹配，多为升级/重装轮换）" : ""}"
              "但当前已登录 → 放行（待下次联网复核自动续租）",
            );
            return MclashEntitlementDecision.allow;
          }
          return MclashEntitlementDecision(
            false,
            MclashEntitlementState.tampered,
            MclashI18n.t.entitlementMsg.tamperedTitle,
            MclashI18n.t.entitlementMsg.tamperedLocal,
          );
        }
        // 已登录但这次联网校验失败（更新后/网络抖动/接口暂时不可用）：
        // 只凭"这次没校验成功"就拒绝连接，会出现「更新完就提示无法确认套餐状态、
        // 怎么都连不上」。账号本身由服务端订阅内容约束（到期会下发假节点），
        // 所以这里放行并留日志；未登录才提示去登录校验。
        final loggedIn = hasSession?.call() ?? false;
        if (loggedIn) {
          Log.w(
            "MclashEntitlement: 无租约且无法联网校验，但当前已登录 → 放行"
            "（到期/封禁仍由服务端订阅内容兜底）",
          );
          return MclashEntitlementDecision.allow;
        }
        return MclashEntitlementDecision(
          false,
          MclashEntitlementState.needVerify,
          MclashI18n.t.entitlementMsg.needVerifyTitle,
          MclashI18n.t.entitlementMsg.needVerifyFirst,
        );
      }
      return _decideAfterVerify("首次校验");
    }

    // 4) 租约新鲜 → 放行
    if (at.difference(verified) <= leaseTtl) {
      return MclashEntitlementDecision.allow;
    }

    // 5) 租约陈旧 → 先尝试联网校验
    final ok = allowNetwork && await _verifyOnlineBounded();
    if (ok) {
      return _decideAfterVerify("租约过期后复核");
    }
    // 已经退登（常见原因：更新后旧 token 失效，账号层已自动清理会话）时，
    // 失败原因不是「服务器连不上」。必须明确引导重新登录；否则用户会在
    // 「无法校验套餐状态」里反复重试，而真正需要的只是回到登录页。
    // hasSession 未注入（旧集成/部分单测）时保持原有判定，不擅自改变语义。
    if (hasSession?.call() == false) {
      return MclashEntitlementDecision(
        false,
        MclashEntitlementState.needVerify,
        MclashI18n.t.entitlementMsg.needVerifyTitle,
        MclashI18n.t.entitlementMsg.needVerifyFirst,
      );
    }
    if (at.difference(verified) <= offlineGrace) {
      Log.w(
        "MclashEntitlement: 联网校验失败但仍在宽限期内"
        "（已 ${at.difference(verified).inHours}h / 上限 ${offlineGrace.inHours}h）→ 放行",
      );
      return MclashEntitlementDecision.allow;
    }
    return MclashEntitlementDecision(
      false,
      MclashEntitlementState.verifyFailed,
      MclashI18n.t.entitlementMsg.verifyFailedTitle,
      MclashI18n.t.entitlementMsg.verifyFailedText,
    );
  }

  static Future<MclashEntitlementDecision> _decideAfterVerify(String why) async {
    // 校验成功时账号层已把最新租约写进内存；只有内存没有校验记录（例如
    // 校验实现只写文件）才回读，避免 CI/慢盘上读到尚未落盘的旧租约。
    if (_verifiedAt == null) {
      await load(force: true);
    }
    final at = now();
    if (_blocked) {
      if (_blockFatal) {
        await purge(reason: _blockReason.isEmpty ? "账号受限" : _blockReason);
      }
      return _blockedDecision();
    }
    final expire = _expireAt;
    if (expire != null && !at.isBefore(expire)) {
      await purge(reason: "套餐已到期");
      return _expiredDecision(expire);
    }
    if (_verifiedAt == null) {
      Log.w("MclashEntitlement: $why 后仍没有校验记录 → 拒绝");
      return MclashEntitlementDecision(
        false,
        MclashEntitlementState.needVerify,
        MclashI18n.t.entitlementMsg.needVerifyTitle,
        MclashI18n.t.entitlementMsg.needVerifyRetry,
      );
    }
    return MclashEntitlementDecision.allow;
  }

  static MclashEntitlementDecision _blockedDecision() =>
      MclashEntitlementDecision(
        false,
        MclashEntitlementState.blocked,
        MclashI18n.t.entitlementMsg.restrictedTitle,
        _blockReason.isEmpty
            ? MclashI18n.t.entitlementMsg.restrictedFallback
            : _blockReason,
      );

  static MclashEntitlementDecision _expiredDecision(DateTime expire) =>
      MclashEntitlementDecision(
        false,
        MclashEntitlementState.expired,
        MclashI18n.t.entitlementMsg.expiredTitle,
        MclashI18n.t.entitlementMsg.expiredText(
          date: expire.toIso8601String().split("T").first,
        ),
      );

  /// 连接前联网校验的等待预算。
  ///
  /// 为什么要有上限：`check()` 是**点连接时同步等待**的（连接闸门）。接口域名
  /// 抖动/超时的时候（面板会逐个域名重试），用户看到的是"点了连接半天没反应"。
  /// 超过预算就按"这次没校验上"继续走既有口径（宽限期内放行/已登录放行），
  /// 校验本身仍会在后台完成并刷新租约。
  @visibleForTesting
  static Duration verifyBudget = const Duration(seconds: 5);

  static Future<bool> _verifyOnlineBounded() async {
    try {
      return await _verifyOnline().timeout(verifyBudget, onTimeout: () {
        Log.w(
          "MclashEntitlement: 联网校验超过 ${verifyBudget.inSeconds}s 未完成 → "
          "先按未校验继续（不阻塞连接，后台仍会刷新租约）",
        );
        return false;
      });
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _verifyOnline() async {
    final fn = onlineVerifyOverride ?? onlineVerify;
    if (fn == null) {
      return false;
    }
    try {
      return await fn();
    } catch (e) {
      Log.w("MclashEntitlement: 联网校验异常 $e");
      return false;
    }
  }

  /// 清理本地订阅/配置档/节点缓存并停掉内核（幂等，重复调用只执行一次）。
  static Future<void> purge({String reason = ""}) async {
    if (_purged) {
      return;
    }
    _purged = true;
    Log.w(
      "MclashEntitlement: 清理本地订阅与配置档"
      "（原因：${reason.isEmpty ? "授权受限" : reason}）",
    );
    final action = purgeOverride ?? purgeAction;
    if (action == null) {
      return;
    }
    try {
      await action();
    } catch (e) {
      Log.w("MclashEntitlement: 清理本地数据失败 $e");
    }
  }

  /// 供 `VPNService.connectGate` 使用：返回非 null 表示拒绝连接。
  static Future<ReturnResultError?> guard() async {
    final decision = await check();
    if (decision.allowed) {
      return null;
    }
    final text = decision.message.isEmpty ? decision.title : decision.message;
    Log.w("MclashEntitlement: 已拦截连接（${decision.state.name}）：$text");
    return ReturnResultError(text);
  }

  @visibleForTesting
  static void debugReset() {
    _loaded = false;
    _verifiedAt = null;
    _expireAt = null;
    _lastSeenAt = null;
    _blocked = false;
    _blockFatal = true;
    _blockReason = "";
    _tampered = false;
    _purged = false;
    now = DateTime.now;
    debugDirOverride = null;
    debugKeyOverride = null;
    onlineVerifyOverride = null;
    debugLegacyDidOverride = null;
    debugLegacyKeyOverride = null;
    _tamperedLocal = false;
    _repairAttempted = false;
    purgeOverride = null;
    onlineVerify = null;
    purgeAction = null;
    hasSession = null;
    leaseTtl = const Duration(hours: 24);
    offlineGrace = const Duration(hours: 72);
    verifyBudget = const Duration(seconds: 5);
    _persistQueue = Future<void>.value();
  }

  /// 等所有排队中的租约写入真正落盘。
  ///
  /// 为什么测试需要它：`check()` 里有一处 `unawaited(_persist())`（只更新
  /// lastSeenAt），而 `debugReset()` 会同步把 `_persistQueue` 换掉、并把
  /// `debugKeyOverride` 清空 —— 如果测试没等这笔写完成就 `debugReset()` + 重新
  /// `load()`，那笔"迟到"的写会用一个**别的密钥**覆盖刚刚修好的租约，
  /// 表现为偶发（CI 上必现、本机不一定）的 `verifiedAt == null`。
  @visibleForTesting
  static Future<void> debugFlushPersist() async {
    try {
      await _persistQueue;
    } catch (_) {}
  }

  @visibleForTesting
  static Future<void> debugSetLease({
    DateTime? verifiedAt,
    DateTime? expireAt,
    DateTime? lastSeenAt,
    bool blocked = false,
    bool blockFatal = true,
    String reason = "",
  }) async {
    _loaded = true;
    _verifiedAt = verifiedAt;
    _expireAt = expireAt;
    _lastSeenAt = lastSeenAt;
    _blocked = blocked;
    _blockFatal = blockFatal;
    _blockReason = reason;
    _tampered = false;
    await _persist();
  }
}
