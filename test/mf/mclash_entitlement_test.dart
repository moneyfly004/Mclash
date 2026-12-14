import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mclash/mf/mclash_entitlement.dart';
import 'package:mclash/mf/mclash_subscription_nodes.dart';
import 'package:mclash/mf/mclash_subscription_notice.dart';
import 'package:path/path.dart' as path;

void main() {
  late Directory dir;
  var purgeCount = 0;
  var verifyCount = 0;
  var verifyResult = true;

  final fixedNow = DateTime(2026, 1, 1, 12, 0, 0);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp("mclash_entitlement_test");
    purgeCount = 0;
    verifyCount = 0;
    verifyResult = true;

    MclashEntitlement.debugReset();
    MclashEntitlement.debugDirOverride = () async => dir.path;
    MclashEntitlement.debugKeyOverride = () async => "test-key";
    MclashEntitlement.now = () => fixedNow;
    MclashEntitlement.onlineVerifyOverride = () async {
      verifyCount++;
      if (!verifyResult) {
        return false;
      }
      // 模拟真实的成功校验：账号层会把新租约写下来
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );
      return true;
    };
    MclashEntitlement.purgeOverride = () async {
      purgeCount++;
    };
  });

  tearDown(() async {
    // 同上：先让排队写入落盘，避免它跨用例污染下一个用例的租约文件。
    await MclashEntitlement.debugFlushPersist();
    MclashEntitlement.debugReset();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  group('到期 / 封禁（产品的硬要求：不能连、旧配置也不能用）', () {
    test('套餐已到期：离线也拒绝，并且清掉本地配置档', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: DateTime(2025, 12, 31, 12),
        expireAt: DateTime(2026, 1, 1, 0, 0, 1),
        lastSeenAt: fixedNow,
      );

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.expired);
      expect(purgeCount, 1, reason: '到期必须清掉本地订阅配置档');
      expect(verifyCount, 0, reason: '到期是离线就能判定的，不需要联网');
    });

    test('服务端已封禁：直接拒绝并清档', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        reason: "❌ 原因: 账号已被禁用",
      );

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.blocked);
      expect(d.message, contains("禁用"));
      expect(purgeCount, 1);
    });

    test('清理是幂等的（每 5 分钟刷新不会反复删档）', () async {
      await MclashEntitlement.debugSetLease(
        expireAt: DateTime(2025, 1, 1),
        verifiedAt: DateTime(2024, 12, 31),
        lastSeenAt: fixedNow,
      );

      await MclashEntitlement.check(allowNetwork: false);
      await MclashEntitlement.check(allowNetwork: false);
      await MclashEntitlement.check(allowNetwork: false);

      expect(purgeCount, 1);
    });

    test('设备数超限（非致命受限）：拦连接，但不清掉配置档（用户可自助恢复）',
        () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: false,
        reason: "设备数量已达上限（10/10）",
      );

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.blocked);
      expect(purgeCount, 0, reason: '设备超限不该清档，否则用户删完设备还得重新下载订阅');
    });

    test('设备超限（非致命）：复核成功后本机仍超限 → 继续拒绝（第 6 台设备）',
        () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 2)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: false,
        reason: "❌ 原因: 设备数量超限",
      );
      // 模拟账号层复核：服务端确认本机确实超限（订阅仍只下发伪节点）
      MclashEntitlement.onlineVerifyOverride = () async {
        verifyCount++;
        await MclashEntitlement.debugSetLease(
          verifiedAt: fixedNow,
          expireAt: DateTime(2026, 6, 1),
          lastSeenAt: fixedNow,
          blocked: true,
          blockFatal: false,
          reason: "❌ 原因: 设备数量超限",
        );
        return true;
      };

      final d = await MclashEntitlement.check();

      expect(verifyCount, 1, reason: '陈旧的非致命受限要先联网复核');
      expect(d.allowed, isFalse, reason: '服务端确认超限的设备必须继续被拒');
      expect(d.state, MclashEntitlementState.blocked);
      expect(purgeCount, 0);
    });

    test('联网校验成功但租约文件落盘滞后（慢盘/CI）→ 以内存为准，仍拒绝超限设备',
        () async {
      // CI 回归：真实校验成功后账号层会把新租约写进内存再落盘；如果判定时
      // 无条件回读文件，慢盘上可能读到旧租约 → 把"已确认超限"的设备误放行。
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 2)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: false,
        reason: "❌ 原因: 设备数量超限",
      );
      MclashEntitlement.onlineVerifyOverride = () async {
        verifyCount++;
        await MclashEntitlement.debugSetLease(
          verifiedAt: fixedNow,
          expireAt: DateTime(2026, 6, 1),
          lastSeenAt: fixedNow,
          blocked: true,
          blockFatal: false,
          reason: "❌ 原因: 设备数量超限",
        );
        // 模拟"落盘滞后"：内存已更新，但文件里还是旧租约
        final oldBody = <String, dynamic>{
          "v": 1,
          "verifiedAt": fixedNow.subtract(const Duration(hours: 2)).toIso8601String(),
          "expireAt": DateTime(2026, 6, 1).toIso8601String(),
          "lastSeenAt": fixedNow.toIso8601String(),
          "blocked": true,
          "blockFatal": false,
          "reason": "❌ 原因: 设备数量超限",
        };
        final sig = Hmac(sha256, utf8.encode("test-key"))
            .convert(utf8.encode(jsonEncode(oldBody)))
            .toString();
        await File(path.join(dir.path, MclashEntitlement.fileName))
            .writeAsString(jsonEncode({...oldBody, "sig": sig}));
        return true;
      };

      final d = await MclashEntitlement.check();

      expect(d.allowed, isFalse,
          reason: '以本次校验结果为准：服务端确认超限就不能放行');
      expect(d.state, MclashEntitlementState.blocked);
    });

    test('设备超限（非致命）：记录陈旧且复核不上 → 放行（不得长期拒绝合法设备）',
        () async {
      // 回归：上限 5 台时的第 5 台完全合法。旧版本把它误判成超限并写进租约，
      // 之后即使复核不上（离线/接口故障）也一直拒绝 —— 用户表现为
      // 「更新订阅后点连接连不上、还提示要升级设备」。
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 2)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: false,
        reason: "设备数量已达上限（5/5）",
      );
      verifyResult = false;

      final d = await MclashEntitlement.check();

      expect(verifyCount, 1, reason: '先尝试复核一次');
      expect(
        d.allowed,
        isTrue,
        reason: '非致命受限不能变成长期拒绝理由（设备名额类限制由服务端每次下发裁决）',
      );
      expect(purgeCount, 0);
    });

    test('服务端恢复下发真节点：解除非致命受限（否则用户恢复了也连不上）',
        () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: false,
        reason: "❌ 原因: 设备数量超限",
      );
      expect(
        (await MclashEntitlement.check(allowNetwork: false)).allowed,
        isFalse,
      );

      await MclashEntitlement.clearNonFatalBlock();

      final d = await MclashEntitlement.check(allowNetwork: false);
      expect(d.allowed, isTrue, reason: '名额已经恢复（服务端下发真节点）→ 必须能连');
      expect(
        MclashEntitlement.expireAt,
        DateTime(2026, 6, 1),
        reason: '解除受限不能顺手把到期时间抹掉',
      );
    });

    test('解除非致命受限：不碰致命受限（封禁/到期照旧拒绝）', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        blockFatal: true,
        reason: "❌ 原因: 账号已被禁用",
      );

      await MclashEntitlement.clearNonFatalBlock();

      final d = await MclashEntitlement.check(allowNetwork: false);
      expect(d.allowed, isFalse, reason: '致命受限不能被"服务端下发真节点"洗掉');
      expect(d.state, MclashEntitlementState.blocked);
    });

    test('guard() 给服务层的返回值非空（否则连接会被放行）', () async {
      await MclashEntitlement.debugSetLease(
        expireAt: DateTime(2025, 1, 1),
        verifiedAt: DateTime(2024, 12, 31),
        lastSeenAt: fixedNow,
      );
      final err = await MclashEntitlement.guard();
      expect(err, isNotNull);
      expect(err!.message, isNotEmpty);
    });
  });

  group('校验新鲜度（防止拿旧配置长期离线使用）', () {
    test('新鲜租约：直接放行，且不触发联网校验', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 1)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isTrue);
      expect(verifyCount, 0);
    });

    test('超过 TTL：联网校验成功后放行', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 30)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isTrue);
      expect(verifyCount, 1);
      // 把后台那个"迟到"的校验放完，避免影响后续用例
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });

    test('超过 TTL 且联网失败，但在宽限期内：放行（不误伤付费用户）', () async {
      verifyResult = false;
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 30)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isTrue);
      expect(verifyCount, 1);
      // 把后台那个"迟到"的校验放完，避免影响后续用例
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });

    test('超过宽限期且联网失败：拒绝', () async {
      verifyResult = false;
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 100)),
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.verifyFailed);
    });

    test('本机没有任何校验记录：联网失败时拒绝（不能靠旧配置离线连）', () async {
      verifyResult = false;

      final d = await MclashEntitlement.check();

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.needVerify);
    });

    test('本机没有任何校验记录但已登录：联网失败也放行（不弹"无法校验套餐状态"）',
        () async {
      verifyResult = false;
      // 模拟真实启动链路：hasSession 由 MclashEntitlementBinding 注入
      MclashEntitlement.hasSession = () => true;

      final d = await MclashEntitlement.check();

      expect(
        d.allowed,
        isTrue,
        reason: '已登录用户不能仅因本次网络抖动就被拦（到期/封禁由服务端订阅内容兜底）',
      );
      expect(verifyCount, 1, reason: '仍然要先尝试一次联网校验');
    });

    test('本机没有任何校验记录：联网成功后放行', () async {
      final d = await MclashEntitlement.check();

      expect(d.allowed, isTrue);
      expect(verifyCount, 1);
      // 把后台那个"迟到"的校验放完，避免影响后续用例
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
  });

  group('防绕过', () {
    test('系统时间回拨 + 联网失败：拒绝', () async {
      verifyResult = false;
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        // 曾经观察到「未来」的时间 → 说明时钟被调回去了
        lastSeenAt: fixedNow.add(const Duration(days: 2)),
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.tampered);
    });

    test('租约签名损坏但已登录：联网失败也放行（不锁死付费用户）', () async {
      verifyResult = false;
      MclashEntitlement.hasSession = () => true;
      // 手工写入一份签名不符的租约（模拟更新后设备标识变化导致 HMAC 对不上）
      final f = File(path.join(dir.path, MclashEntitlement.fileName));
      await f.writeAsString(
        jsonEncode(<String, dynamic>{
          "v": 1,
          "verifiedAt": "2025-12-31T00:00:00.000",
          "expireAt": "2030-01-01T00:00:00.000",
          "lastSeenAt": "2025-12-31T00:00:00.000",
          "blocked": false,
          "reason": "",
          "sig": "deadbeef",
        }),
      );

      final d = await MclashEntitlement.check();

      expect(
        d.allowed,
        isTrue,
        reason: '签名损坏但会话有效时，联网复核失败不再被当作"本地被改动"锁死',
      );
    });

    test('系统时间回拨但联网校验成功：放行（并刷新租约）', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow.add(const Duration(days: 2)),
      );

      final d = await MclashEntitlement.check();

      expect(d.allowed, isTrue);
      expect(verifyCount, 1);
      // 把后台那个"迟到"的校验放完，避免影响后续用例
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });

    test('手工改本地租约（签名不符）→ 视为未校验', () async {
      final f = File(path.join(dir.path, MclashEntitlement.fileName));
      await f.writeAsString(
        jsonEncode(<String, dynamic>{
          "v": 1,
          "verifiedAt": "2025-12-31T00:00:00.000",
          "expireAt": "2030-01-01T00:00:00.000",
          "lastSeenAt": "2025-12-31T00:00:00.000",
          "blocked": false,
          "reason": "",
          "sig": "deadbeef",
        }),
      );

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isFalse);
      expect(
        d.state,
        MclashEntitlementState.tampered,
        reason: '签名不符 = 本地授权数据被改动，要明确报异常而不是含糊的"需校验"',
      );
    });

    test('已封禁的租约被改成未封禁（签名不符）也不能放行', () async {
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow,
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
        blocked: true,
        reason: "账号已被禁用",
      );
      final f = File(path.join(dir.path, MclashEntitlement.fileName));
      final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      raw["blocked"] = false;
      await f.writeAsString(jsonEncode(raw));
      // 强制重读，模拟「改完文件后重启 App」
      await MclashEntitlement.load(force: true);

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.tampered);
    });
  });

  group('设备标识轮换（升级/重装后「套餐显示无效」的根因）', () {
    /// 用指定密钥手工签一份租约（模拟"旧版本用旧设备标识签发"）。
    Future<void> writeLeaseSignedWith(String key) async {
      final body = <String, dynamic>{
        "v": 1,
        "verifiedAt": fixedNow.toIso8601String(),
        "expireAt": DateTime(2026, 6, 1).toIso8601String(),
        "lastSeenAt": fixedNow.toIso8601String(),
        "blocked": false,
        "blockFatal": true,
        "reason": "",
      };
      final sig = Hmac(sha256, utf8.encode(key))
          .convert(utf8.encode(jsonEncode(body)))
          .toString();
      await File(path.join(dir.path, MclashEntitlement.fileName))
          .writeAsString(jsonEncode({...body, "sig": sig}));
    }

    test('钥匙串里留着旧设备标识 → 自动修复租约，套餐继续有效（不再误报无效）',
        () async {
      await writeLeaseSignedWith("mclash.entitlement.v1.legacy-did");
      MclashEntitlement.debugLegacyDidOverride =
          () async => "legacy-did";

      final d = await MclashEntitlement.check(allowNetwork: false);

      expect(d.allowed, isTrue, reason: '旧标识签的租约应被修复后继续可用');
      expect(MclashEntitlement.tampered, isFalse);
      // 模拟"重启 App"：重置内存态后重新加载 —— 文件里已是重签过的租约，
      // 必须能正常解析（否则用户每次启动都会再看到一次"授权异常"）
      //
      // 先把排队中的写入落盘：check() 里有一处 unawaited(_persist())，不等它
      // 完成就 debugReset()（会换掉队列并清掉密钥覆盖），那笔迟到的写会用别的
      // 密钥覆盖刚修好的租约 —— CI 上就是这么偶发挂的。
      await MclashEntitlement.debugFlushPersist();
      MclashEntitlement.debugReset();
      MclashEntitlement.debugDirOverride = () async => dir.path;
      MclashEntitlement.debugKeyOverride = () async => "test-key";
      MclashEntitlement.now = () => fixedNow;
      await MclashEntitlement.load();
      expect(MclashEntitlement.verifiedAt, isNotNull);
      expect(MclashEntitlement.tampered, isFalse);
    });

    test('签名对不上且无法修复 + 已登录：联网复核失败也不拦连接（不误伤付费用户）',
        () async {
      await File(path.join(dir.path, MclashEntitlement.fileName))
          .writeAsString(jsonEncode(<String, dynamic>{
        "v": 1,
        "verifiedAt": "2025-12-31T00:00:00.000",
        "expireAt": "2030-01-01T00:00:00.000",
        "lastSeenAt": "2025-12-31T00:00:00.000",
        "blocked": false,
        "reason": "",
        "sig": "deadbeef",
      }));
      MclashEntitlement.hasSession = () => true;
      verifyResult = false; // 联网复核失败（接口域名抖动）

      final d = await MclashEntitlement.check(allowNetwork: true);

      expect(d.allowed, isTrue,
          reason: '已登录用户不应因为设备标识轮换而看到「授权状态异常/套餐无效」');
      MclashEntitlement.hasSession = null;
    });

    test('签名对不上 + 未登录：仍然拒绝（防绕过口径不变）', () async {
      await File(path.join(dir.path, MclashEntitlement.fileName))
          .writeAsString(jsonEncode(<String, dynamic>{
        "v": 1,
        "verifiedAt": "2025-12-31T00:00:00.000",
        "expireAt": "2030-01-01T00:00:00.000",
        "lastSeenAt": "2025-12-31T00:00:00.000",
        "blocked": false,
        "reason": "",
        "sig": "deadbeef",
      }));
      MclashEntitlement.hasSession = () => false;
      verifyResult = false; // 联网复核也失败

      final d = await MclashEntitlement.check(allowNetwork: true);

      expect(d.allowed, isFalse);
      expect(d.state, MclashEntitlementState.tampered);
      MclashEntitlement.hasSession = null;
    });
  });

  group('连接不被慢接口拖住（流畅度）', () {
    test('联网校验超时 → 按"未校验"继续，最多等预算时间（宽限期内放行）', () async {
      MclashEntitlement.verifyBudget = const Duration(milliseconds: 50);
      MclashEntitlement.onlineVerifyOverride = () async {
        verifyCount++;
        await Future<void>.delayed(const Duration(milliseconds: 300)); // 模拟接口卡住
        return false;
      };
      await MclashEntitlement.debugSetLease(
        verifiedAt: fixedNow.subtract(const Duration(hours: 30)), // 超过 TTL
        expireAt: DateTime(2026, 6, 1),
        lastSeenAt: fixedNow,
      );

      final sw = Stopwatch()..start();
      final d = await MclashEntitlement.check();
      sw.stop();

      expect(d.allowed, isTrue, reason: '宽限期内、接口卡住也应按未校验放行');
      expect(sw.elapsedMilliseconds, lessThan(1200),
          reason: '不能等满 2s 的接口超时（连接闸门会卡住）');
      expect(verifyCount, 1);
      // 把后台那个"迟到"的校验放完，避免影响后续用例
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
  });

  group('到期时间解析', () {
    test('只给日期 → 当天 23:59:59', () {
      final at = MclashEntitlement.parseExpireAt("2028-06-25", null, fixedNow);
      expect(at, DateTime(2028, 6, 25, 23, 59, 59));
    });

    test('带时间 → 原样解析', () {
      final at = MclashEntitlement.parseExpireAt(
        "2028-06-25T12:44:45Z",
        null,
        fixedNow,
      );
      expect(at, isNotNull);
      expect(at!.toUtc().hour, 12);
    });

    test('只有剩余天数 → 用当前时间推算', () {
      final at = MclashEntitlement.parseExpireAt("", 10, fixedNow);
      expect(at, fixedNow.add(const Duration(days: 10)));
    });

    test('都没有 → null（不拦）', () {
      expect(MclashEntitlement.parseExpireAt("", null, fixedNow), isNull);
    });
  });

  group('订阅受限信号（回归：Isolate 静态字段丢失）', () {
    test('只有伪节点时，受限结论随返回值带回主 isolate', () {
      const yaml = '''
proxies:
  - {name: "📢 官网: example.com", type: ss, server: a.example.com, port: 443}
  - {name: "❌ 原因: 套餐已过期", type: ss, server: b.example.com, port: 443}
  - {name: "💡 解决: 请前往官网续费", type: ss, server: c.example.com, port: 443}
''';
      final parsed = MclashSubscriptionNodes.parseNodesWithNotice(yaml);
      expect(parsed.nodes, isEmpty, reason: '伪节点不算真节点');
      expect(
        parsed.notice.blocked,
        isTrue,
        reason: '以前这里恒为 unknown，导致「已过期/被封禁」永远检测不到',
      );
      expect(parsed.notice.state, MclashNoticeState.expired);
    });

    test('有真节点时不受限', () {
      const yaml = '''
proxies:
  - {name: "🇭🇰 香港 01", type: ss, server: hk.example.com, port: 443}
  - {name: "❌ 原因: 套餐已过期", type: ss, server: b.example.com, port: 443}
''';
      final parsed = MclashSubscriptionNodes.parseNodesWithNotice(yaml);
      expect(parsed.nodes.length, 1);
      expect(parsed.notice.blocked, isFalse);
      expect(parsed.notice.state, MclashNoticeState.ok);
    });
  });
}
