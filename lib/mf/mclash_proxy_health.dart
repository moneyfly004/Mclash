library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mclash/app/clash/clash_http_api.dart';
import 'package:mclash/app/modules/setting_manager.dart';
import 'package:mclash/app/runtime/return_result.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/mf/mclash_mode_selection.dart';
import 'package:mclash/mf/mclash_pseudo_nodes.dart';

/// 代理链路健康检查结果。
class ProxyHealthResult {
  const ProxyHealthResult({
    this.node,
    this.ms,
    this.error,
    this.switched = false,
  });

  /// 当前（切换后）节点名。
  final String? node;

  /// 探测出的延迟（毫秒）。
  final int? ms;

  /// 非空 = 没有可用代理链路（此时 TUN 模式必须 fail-open 断开，否则整机会断网）。
  final String? error;

  /// 是否发生了自动切换。
  final bool switched;

  bool get ok => error == null;
}

/// TUN 模式的「保命」检查：确认当前代理节点真的能访问外网。
///
/// 背景（真机事故）：用户固定/自动选中的节点已经失效，TUN 又把整机流量接管了 ——
/// 于是**整个电脑都没网**（连 App 自己的心跳/API 都 TLS 失败），只能手动断开才恢复。
/// 这里在连接后做一次真实探测（走内核 `/proxies/{node}/delay`），节点不可用就
/// 自动切到组内可用节点；如果**一个可用节点都没有**，调用方必须立即断开连接
/// （fail-open：内核一停，TUN 路由自动撤销，系统网络恢复），绝不能让用户整机断网。
abstract final class MclashProxyHealth {
  /// 探测目标：204 空响应，走代理节点，能反映"节点是否真的能出网"。
  static const String kProbeUrl = "https://www.gstatic.com/generate_204";
  static const Duration kProbeTimeout = Duration(seconds: 5);
  static const Duration kRetryGap = Duration(milliseconds: 1200);

  @visibleForTesting
  static Future<List<ClashProxiesNode>> Function()? debugProxiesOverride;

  @visibleForTesting
  static Future<Map<String, int>> Function(String group)? debugGroupDelayOverride;

  @visibleForTesting
  static Future<bool> Function(String group, String node)? debugSwitchOverride;

  @visibleForTesting
  static Future<ReturnResult<int>> Function(String node)? debugDelayOverride;

  static Future<int> _delayOf(String node) async {
    try {
      final override = debugDelayOverride;
      final r = override != null
          ? await override(node)
          : await ClashHttpApi.getDelay(
              node,
              url: kProbeUrl,
              timeout: kProbeTimeout,
            );
      if (r.error != null) {
        return -1;
      }
      final d = r.data ?? -1;
      return d > 0 ? d : -1;
    } catch (_) {
      return -1;
    }
  }

  static Future<List<ClashProxiesNode>> _getProxies() async {
    final override = debugProxiesOverride;
    if (override != null) {
      return override();
    }
    final r = await ClashHttpApi.getProxies(force: true);
    if (r.error != null || r.data == null) {
      throw StateError(r.error?.message ?? "代理列表为空");
    }
    return r.data!;
  }

  /// 顺手修复其它 select 组里"选中节点已失效"的情况（只做 best-effort，不阻塞）。
  static Future<void> _repairOtherSelectGroups(
    List<ClashProxiesNode> proxies,
    String primaryGroupName,
  ) async {
    for (final g in proxies) {
      if (g.name == primaryGroupName) {
        continue;
      }
      if (g.type.toLowerCase() != "selector" || g.now.isEmpty) {
        continue;
      }
      final picked = MclashNodeSelector.byName(proxies, g.now);
      // 只处理叶子节点（直接选节点的组）；选的是"另一个组"时不展开
      if (picked == null || picked.all.isNotEmpty) {
        continue;
      }
      var ms = await _delayOf(g.now);
      if (ms > 0) {
        continue;
      }
      Map<String, int> delays = const {};
      try {
        final override = debugGroupDelayOverride;
        delays = override != null
            ? await override(g.name)
            : await ClashHttpApi.getGroupDelay(
                g.name,
                url: SettingManager.getConfig().delayTestUrl,
              );
      } catch (_) {}
      var bestName = "";
      var bestMs = 1 << 30;
      for (final e in delays.entries) {
        final node = MclashNodeSelector.byName(proxies, e.key);
        if (e.value <= 0 || (node != null && node.all.isNotEmpty)) {
          continue;
        }
        if (MclashPseudoNodes.isPseudo(e.key)) {
          continue;
        }
        if (e.value < bestMs) {
          bestMs = e.value;
          bestName = e.key;
        }
      }
      if (bestName.isEmpty) {
        Log.w("ProxyHealth: 分组 ${g.name} 的节点 [${g.now}] 不可用，且没有可替代节点");
        continue;
      }
      var switched = false;
      try {
        final override = debugSwitchOverride;
        if (override != null) {
          switched = await override(g.name, bestName);
        } else {
          switched = (await ClashHttpApi.setProxiesNode(g.name, bestName)) == null;
        }
      } catch (_) {}
      if (switched) {
        Log.i("ProxyHealth: 分组 ${g.name} 的节点 [${g.now}] 不可用 → 已切到 [$bestName]");
      }
    }
  }

  /// 检查当前节点；不可用则自动切到组内最快可用节点。
  ///
  /// 返回 [ProxyHealthResult.ok]==false 表示**没有任何可用代理链路**，调用方要 fail-open。
  static Future<ProxyHealthResult> ensureNodeAlive() async {
    List<ClashProxiesNode> proxies;
    try {
      proxies = await _getProxies();
    } catch (e) {
      return ProxyHealthResult(error: "读不到内核代理列表：$e");
    }
    final group = MclashNodeSelector.primarySelector(proxies);
    if (group == null) {
      return const ProxyHealthResult(error: "找不到主选择组");
    }
    final current = group.now;
    if (current.isEmpty) {
      return const ProxyHealthResult(error: "当前没有选中节点");
    }

    // 2 次探测（间隔 1.2s）：避免节点刚启动/网络抖动造成误判直接断网。
    var ms = await _delayOf(current);
    if (ms <= 0) {
      await Future<void>.delayed(kRetryGap);
      ms = await _delayOf(current);
    }
    if (ms > 0) {
      // 主链路健康时，顺手把其它 select 组里"选中的死节点"也换掉（best-effort）
      unawaited(_repairOtherSelectGroups(proxies, group.name));
      return ProxyHealthResult(node: current, ms: ms);
    }
    Log.w("ProxyHealth: 当前节点 [$current] 不可用（探测失败）→ 自动找可用节点");

    // 组延迟找最快可用节点
    Map<String, int> delays = const {};
    try {
      final url = SettingManager.getConfig().delayTestUrl;
      final override = debugGroupDelayOverride;
      delays = override != null
          ? await override(group.name)
          : await ClashHttpApi.getGroupDelay(group.name, url: url);
    } catch (e) {
      Log.w("ProxyHealth: 组延迟探测失败 $e");
    }

    var bestName = "";
    var bestMs = 1 << 30;
    for (final entry in delays.entries) {
      final name = entry.key;
      final d = entry.value;
      if (d <= 0 || d > 5000) {
        continue;
      }
      if (name == current ||
          name == "DIRECT" ||
          name == "REJECT" ||
          MclashPseudoNodes.isPseudo(name)) {
        continue;
      }
      final node = MclashNodeSelector.byName(proxies, name);
      if (node != null && node.all.isNotEmpty) {
        continue; // 组名不能当节点固定/切换
      }
      if (d < bestMs) {
        bestMs = d;
        bestName = name;
      }
    }

    if (bestName.isEmpty) {
      return ProxyHealthResult(
        error: "当前节点 [$current] 不可用，且组内没有可用节点",
      );
    }
    final best = bestName;

    final target = MclashNodeSelector.groupNameForMode(proxies) ?? group.name;
    var switched = false;
    try {
      final override = debugSwitchOverride;
      if (override != null) {
        switched = await override(target, best);
      } else {
        final err = await ClashHttpApi.setProxiesNode(target, best);
        switched = err == null;
      }
    } catch (e) {
      Log.w("ProxyHealth: 切换节点异常 $e");
    }
    if (!switched) {
      return ProxyHealthResult(
        error: "找到可用节点 [$best]，但切换失败（$target）",
      );
    }

    // 切换后再真实探测一次，防止组延迟数据是假的
    final verify = await _delayOf(best);
    if (verify <= 0) {
      return ProxyHealthResult(error: "已切换 [$best]，但探测仍失败");
    }
    Log.i("ProxyHealth: 已自动切换到可用节点 [$best]（${verify}ms）");
    unawaited(_repairOtherSelectGroups(proxies, group.name));
    return ProxyHealthResult(node: best, ms: verify, switched: true);
  }
}
