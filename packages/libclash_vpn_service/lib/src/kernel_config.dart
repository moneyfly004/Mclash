library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'models.dart';

class KernelConfigResult {
  KernelConfigResult({
    required this.yaml,
    required this.workDir,
    required this.mixedPort,
    this.notes = const [],
    this.warnings = const [],
  });

  final String yaml;

  final String workDir;

  final int mixedPort;

  final List<String> notes;

  /// 必须让用户看见的告警（剔除节点等）：由平台实现调用
  /// [emitKernelConfigWarnings] 写进 App 日志（Log.w）。
  final List<String> warnings;
}

/// 「内核配置告警」回调：宿主 App 注入（app 侧接到 Log.w）。
///
/// 为什么不用 Log：libclash_vpn_service 是被 lib/ 依赖的包，不能反向 import
/// app 的日志工具；而 `desktopLog` 那条通道走的是 Log.i。剔除用户节点属于
/// 「必须让人看见」的事，所以单独留一个告警回调，没注入时退回 stderr。
typedef KernelConfigWarnSink = void Function(String message);

KernelConfigWarnSink? kernelConfigWarnSink;

void registerKernelConfigWarnSink(KernelConfigWarnSink? sink) {
  kernelConfigWarnSink = sink;
}

/// 把 [KernelConfigResult.warnings] 写进日志。
///
/// 必须在主 isolate 调用：[buildKernelConfigOffThread] 在 isolate 里跑配置生成，
/// 往 isolate 里设回调是没用的，所以由平台实现拿到结果后再发告警。
void emitKernelConfigWarnings(Iterable<String> warnings) {
  for (final message in warnings) {
    final sink = kernelConfigWarnSink;
    if (sink != null) {
      try {
        sink(message);
        continue;
      } catch (_) {}
    }
    try {
      stderr.writeln("[mclash] $message");
    } catch (_) {}
  }
}

/// 一个被剔除的代理节点（名字 + 内核一定会拒绝它的原因）。
class KernelProxyRejection {
  KernelProxyRejection(this.name, this.reason);

  final String name;
  final String reason;

  @override
  String toString() => name.isEmpty ? reason : "$name（$reason）";
}

/// [KernelConfigSanitizer.sanitize] 的结果：剔除明细 + 要写日志的告警。
class KernelConfigSanitizeResult {
  KernelConfigSanitizeResult({
    this.rejections = const [],
    this.removedGroups = const [],
    this.removedRules = 0,
    this.removedDialerProxies = 0,
    this.warnings = const [],
    this.keptProxies = 0,
    this.hadProxies = false,
  });

  final List<KernelProxyRejection> rejections;

  final List<String> removedGroups;

  final int removedRules;

  final int removedDialerProxies;

  final List<String> warnings;

  final int keptProxies;

  /// 订阅里本来有 `proxies`（用来区分「全被剔除」和「本来只用 proxy-providers」）。
  final bool hadProxies;

  bool get changed =>
      rejections.isNotEmpty ||
      removedGroups.isNotEmpty ||
      removedRules > 0 ||
      removedDialerProxies > 0;
}

/// 写进内核之前，把「内核一定会拒绝、且会连带整个内核起不来」的节点剔掉。
///
/// 背景（真机事故）：订阅里某个 vless 节点的 `reality-opts.short-id` 写成
/// `450259e7`，YAML 解析器把它当浮点数（4.50259e12），客户端重新序列化后变成
/// `4502590000000.0`；mihomo 直接
/// `level=fatal msg="Parse config error: proxy 428: invalid REALITY short ID"`
/// 拒绝启动 —— 一个坏节点让**全部**节点不可用。
///
/// 这里**只剔除、不"修正"**：原值被浮点吃掉之后已无法可靠还原，补零/截断只会
/// 造出一个"看着能用、实际连不上"的节点，比直接剔掉更糟。剔除之后还必须把所有
/// 按名引用（`proxy-groups[].proxies`、`rules` / `sub-rules` 的 target、
/// `dialer-proxy`）一起清掉，并把因此被清空的分组删掉 —— 否则内核会换一种方式
/// 拒绝启动（`proxy [x] not found` / `use` or `proxies` missing）。
///
/// 下面每条判定都用本机 `mihomo.exe -t`（内核自己的配置校验）实测过。
class KernelConfigSanitizer {
  static final RegExp _hexOnly = RegExp(r"^[0-9a-fA-F]+$");

  /// mihomo 允许的 REALITY short-id 最大长度。
  static const int maxRealityShortIdLength = 16;

  /// short-id 是否合法。
  ///
  /// `mihomo -t` 实测：
  ///   - 省略 / `null` / `''` → 合法（short-id 是可选字段）
  ///   - `0123456789abcdef` / `ABCDEF0123456789` / `450259e7`（带引号才是字符串）→ 合法
  ///   - 15 位、17 位、含 `.`、含非十六进制字符 → `invalid REALITY short ID`
  static bool isValidRealityShortId(Object? value) {
    if (value == null) {
      return true;
    }
    // 非字符串的标量（YAML 把 `450259e7` 解析成 double 就是这种）按
    // 「最终会写进配置文件的样子」判定，尽量和内核实测行为一致。
    final text = value is String ? value : value.toString();
    if (text.isEmpty) {
      return true;
    }
    if (text.length > maxRealityShortIdLength || text.length.isOdd) {
      return false;
    }
    return _hexOnly.hasMatch(text);
  }

  /// mihomo 的 vless `encryption` 合法取值（依据内核源码
  /// `transport/vless/encryption` 的 `NewClient`，mihomo v1.19.31）：
  ///   - 省略 / null / 空串 → 合法（内核为兼容性刻意不拒绝空值）
  ///   - `none` → 合法（注意是**小写精确匹配**，`NONE` 内核会拒绝）
  ///   - `mlkem768x25519plus.<native|xorpub|random>.<1rtt|0rtt>.<公钥...>` → 合法
  ///   - 其它任何值 → `invalid vless encryption value`，并且是 **fatal**：
  ///     整个内核起不来，不是单个节点不可用。
  ///
  /// 真机事故（0.0.6）：订阅里有一条 vless 节点把整串节点信息写进了
  /// `encryption`（`172.104.20.157;6443;jcytsbn...;false`），mihomo 报
  /// `parse config: proxy 285: invalid vless encryption value` → 全部 361 个节点
  /// 都用不了。这里按内核口径提前剔掉它。
  static bool isValidVlessEncryption(Object? value) {
    if (value == null) {
      return true;
    }
    // 非字符串标量（YAML 把 `none`/`123` 解析成别的类型时）按最终写进配置的样子判定。
    final text = (value is String ? value : value.toString()).trim();
    if (text.isEmpty || text == "none") {
      return true;
    }
    final parts = text.split(".");
    if (parts.length >= 4 && parts[0] == "mlkem768x25519plus") {
      const mode = {"native", "xorpub", "random"};
      const rtt = {"1rtt", "0rtt"};
      return mode.contains(parts[1]) && rtt.contains(parts[2]);
    }
    return false;
  }

  /// 日志里引用原值时截断，避免一条几百字符的垃圾值刷屏。
  static String _shortValue(Object? value, {int max = 60}) {
    final text = value is String ? value : "${value ?? ""}";
    if (text.length <= max) {
      return text;
    }
    return "${text.substring(0, max)}…（共 ${text.length} 字符）";
  }

  /// 返回 null 表示这个 node 内核能接受；否则返回内核一定会拒绝它的原因。
  ///
  /// 判定基准（全部 `mihomo -t` 实测）：mihomo 对必填字段用的是**看键在不在**，
  /// 而不是看值：
  ///   - `name` 键缺失 → `proxy N: '' has unset fields: name`；`name:`(null)、
  ///     空串、纯数字名字内核都接受（所以那些只记 warning，不剔）
  ///   - `type` 键缺失 → `missing type`；空/非字符串 → `unsupport proxy type`
  ///   - endpoint 类类型缺 `server` / `port` 键 → `has unset fields: server|port`
  ///     （`server:`(null)、`port: 0`、`port: 70000` 内核都收，只记 warning）
  ///   - `reality-opts.public-key` 缺失 → `has unset fields: public-key`
  ///   - `reality-opts.short-id` 值非法 → `invalid REALITY short ID`
  ///   - vless 的 `encryption` 非空且不是 `none` / `mlkem768x25519plus.*`
  ///     → `invalid vless encryption value`
  static String? rejectReason(Map<dynamic, dynamic> proxy) {
    if (!proxy.containsKey("name")) {
      return "缺少 name（内核：proxy N: '' has unset fields: name）";
    }
    final type = proxy["type"];
    if (type is! String || type.trim().isEmpty) {
      return "缺少 type（内核：missing type / unsupport proxy type）";
    }
    final typeName = type.trim().toLowerCase();
    if (_endpointTypes.contains(typeName)) {
      if (!proxy.containsKey("server")) {
        return "缺少 server（内核：has unset fields: server）";
      }
      if (!proxy.containsKey("port")) {
        return "缺少 port（内核：has unset fields: port）";
      }
    }
    // vless 的 encryption 只能是 none / 省略 / mlkem768x25519plus.*，
    // 其它值内核直接 fatal（真机事故：订阅把整条节点串塞进了 encryption）。
    if (typeName == "vless" && !isValidVlessEncryption(proxy["encryption"])) {
      return "vless 的 encryption 非法（${_shortValue(proxy["encryption"])}）："
          "只接受 none / 省略 / mlkem768x25519plus.*"
          "（内核：invalid vless encryption value）";
    }
    final reality = proxy["reality-opts"];
    if (reality == null) {
      return null;
    }
    if (reality is! Map) {
      return "reality-opts 不是映射";
    }
    final publicKey = reality["public-key"];
    if (publicKey == null || publicKey.toString().trim().isEmpty) {
      return "reality-opts.public-key 缺失或为空"
          "（内核：has unset fields: public-key）";
    }
    final shortId = reality["short-id"];
    if (!isValidRealityShortId(shortId)) {
      return "reality-opts.short-id 非法（$shortId）：必须是不超过 "
          "$maxRealityShortIdLength 位的偶数长度十六进制串"
          "（内核：invalid REALITY short ID）";
    }
    return null;
  }

  /// 一定会用到 server + port 的类型。
  ///
  /// 只放有把握的类型：类型不在表里时**不**因为缺 server/port 剔节点
  /// （tailscale / zerotier / direct 之类本来就没有 server，宁可少做）。
  static const Set<String> _endpointTypes = {
    "ss",
    "ssr",
    "vmess",
    "vless",
    "trojan",
    "hysteria",
    "hysteria2",
    "tuic",
    "snell",
    "http",
    "socks5",
    "anytls",
    "mieru",
    "shadowtls",
    "ssh",
    "wireguard",
  };

  /// 内核**不会**拒绝、但节点几乎肯定用不了的字段：只记日志，不剔除。
  ///
  /// `mihomo -t` 实测：`port: 0`、`port: 70000`、`server: ''`、空名字都能通过
  /// 配置解析，所以绝不因为这些剔节点（误杀比不校验更糟）。
  static List<String> suspiciousWarnings(Map<dynamic, dynamic> proxy) {
    final warnings = <String>[];
    final rawName = proxy["name"];
    final name = rawName is String ? rawName : (rawName?.toString() ?? "");
    if (name.trim().isEmpty) {
      warnings.add("节点名为空（内核不拒绝，但面板里会显示成一条空名字节点，建议改订阅）");
    }
    if (proxy.containsKey("port")) {
      final port = _parsePort(proxy["port"]);
      if (port == null || port < 1 || port > 65535) {
        warnings.add(
          "节点「$name」的 port=${proxy["port"]} 不在 1..65535，"
          "内核不会因此拒绝启动，但该节点连不上",
        );
      }
    }
    if (proxy.containsKey("server")) {
      final server = proxy["server"];
      if (server == null || server.toString().trim().isEmpty) {
        warnings.add("节点「$name」的 server 为空，内核不会因此拒绝启动，但该节点连不上");
      }
    }
    return warnings;
  }

  static int? _parsePort(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    if (value is String) {
      return int.tryParse(value.trim());
    }
    return null;
  }

  /// 配置里是否有代理提供者（有 provider 时即使 `proxies` 被清空也不是"全部不合法"）。
  static bool hasProxyProviders(Map<dynamic, dynamic> config) {
    final providers = config["proxy-providers"];
    return providers is Map && providers.isNotEmpty;
  }

  /// 就地清洗 [config]：`proxies[]` 剔坏节点，并清掉 / 删掉所有按名引用。
  ///
  /// 和其它构建步骤（[deepMerge]）一样直接修改传入的 map。
  static KernelConfigSanitizeResult sanitize(Map<String, dynamic> config) {
    final rejections = <KernelProxyRejection>[];
    final suspicious = <String>[];
    final warnings = <String>[];
    final removedGroups = <String>[];
    final keptNames = <String>{};
    final droppedNames = <String>{};

    // ---- 1) proxies[]：剔掉内核一定会拒绝的节点 ----
    final rawProxies = config["proxies"];
    final hadProxies = rawProxies is List && rawProxies.isNotEmpty;
    if (rawProxies is List) {
      final kept = <dynamic>[];
      for (final item in rawProxies) {
        if (item is! Map) {
          rejections.add(KernelProxyRejection("", "proxies 里的条目不是映射：$item"));
          continue;
        }
        final rawName = item["name"];
        // 内核会按 YAML 弱类型把数字名字转成字符串，这里跟着转，免得引用对不上。
        final name = rawName is String ? rawName : (rawName?.toString() ?? "");
        final reason = rejectReason(item);
        if (reason != null) {
          rejections.add(KernelProxyRejection(name, reason));
          if (name.isNotEmpty) {
            droppedNames.add(name);
          }
          continue;
        }
        if (!keptNames.add(name)) {
          rejections.add(
            KernelProxyRejection(
              name,
              "节点名与前面的节点重复（内核：proxy $name is the duplicate name）",
            ),
          );
          continue;
        }
        suspicious.addAll(suspiciousWarnings(item));
        kept.add(item);
      }
      if (kept.length != rawProxies.length) {
        config["proxies"] = kept;
      }
    }
    // 只有「名字彻底消失」的节点才需要清引用：重名节点里被保留的那个名字还在。
    final goneNames = <String>{
      for (final name in droppedNames)
        if (!keptNames.contains(name)) name,
    };

    // ---- 1.5) TUN 数据通路：auto-route 开启时必须 auto-detect-interface=true ----
    //
    // 真机事故（按用户观察定位）：订阅模板给的是
    //   tun: { enable: true, auto-route: true, auto-detect-interface: false }
    // 规则/全局模式一切正常，一开 TUN 就"所有节点都连不上、整机断网"。
    // 内核日志证据：
    //   [TCP] dial 🐟 漏网之鱼 ... 172.19.0.1:64690(mihomo) --> 103.78.242.95:48502
    //   error: connect error
    // 源地址 172.19.0.1 就是 TUN 网卡 —— 内核**自己到代理节点的出站连接也被
    // TUN 路由劫持了**，于是每个节点 dial 都失败（看起来像"所有节点都挂了"）。
    // 打开 auto-detect-interface 后，内核会把该连接绑定到物理网卡
    // （日志：[TUN] Auto detect interface for 1.2.3.4 --> en1），实测代理链路立刻恢复。
    final tun = config["tun"];
    if (tun is Map) {
      final tunEnabled = tun["enable"] == true;
      final autoRoute = tun["auto-route"] != false; // 缺省即 true
      if (tunEnabled && autoRoute && tun["auto-detect-interface"] != true) {
        tun["auto-detect-interface"] = true;
        warnings.add(
          "TUN：订阅里 auto-detect-interface=false，已强制改为 true"
          "（否则内核自身出站会被 TUN 劫持，所有代理节点都会连不上）",
        );
      }
    }

    // ---- 2) proxy-groups：清掉指向已剔除节点的成员；被清空的分组自己也得删 ----
    final groups = config["proxy-groups"];
    final removedGroupNames = <String>{};
    if (groups is List) {
      bool gone(Object? entry) {
        // 成员列表里写成数字的名字（YAML 弱类型）内核会当成同名字符串，这里跟着转。
        final key = entry is String ? entry : entry?.toString();
        if (key == null) {
          return false;
        }
        if (keptNames.contains(key)) {
          return false;
        }
        return goneNames.contains(key) || removedGroupNames.contains(key);
      }

      // 删掉一个分组后，引用它的分组也可能跟着变空 → 迭代到稳定。
      var changed = true;
      var guard = 0;
      while (changed && guard <= groups.length) {
        guard++;
        changed = false;
        for (final group in groups) {
          if (group is! Map) {
            continue;
          }
          final name = group["name"];
          if (name is! String || name.isEmpty) {
            continue;
          }
          if (removedGroupNames.contains(name)) {
            continue;
          }
          final members = group["proxies"];
          if (members is List && members.isNotEmpty) {
            final filtered = <dynamic>[
              for (final entry in members)
                if (!gone(entry)) entry,
            ];
            if (filtered.length != members.length) {
              group["proxies"] = filtered;
              changed = true;
            }
          }
          final now = group["proxies"];
          if (!_hasEntries(now) &&
              !_hasUseEntries(group["use"]) &&
              !_hasIncludeAll(group)) {
            // 既没有成员也没有 use 的分组内核一定拒绝：
            // `proxy group[0]: G: `use` or `proxies` missing`
            // （include-all / include-all-proxies / include-all-providers 是例外）
            removedGroupNames.add(name);
            removedGroups.add(name);
            changed = true;
          }
        }
      }
      if (removedGroupNames.isNotEmpty) {
        groups.removeWhere((group) {
          return group is Map &&
              group["name"] is String &&
              removedGroupNames.contains(group["name"]);
        });
      }
    }

    final survivingGroupNames = <String>{};
    if (groups is List) {
      for (final group in groups) {
        if (group is! Map) {
          continue;
        }
        final name = group["name"];
        if (name is String) {
          survivingGroupNames.add(name);
        }
      }
    }

    /// 这个名字在内核眼里是不是已经不存在了（保留的代理/分组都不算悬空）。
    bool dangling(Object? entry) {
      if (entry is! String) {
        return false;
      }
      if (keptNames.contains(entry) || survivingGroupNames.contains(entry)) {
        return false;
      }
      return goneNames.contains(entry) || removedGroupNames.contains(entry);
    }

    // ---- 3) dialer-proxy：被剔除的节点不能再给别的节点当跳板 ----
    // 内核实测：`proxy [p0] dialer-proxy [gone] not found`（同样拒绝启动）。
    var removedDialerProxies = 0;
    final finalProxies = config["proxies"];
    if (finalProxies is List) {
      for (final proxy in finalProxies) {
        if (proxy is! Map) {
          continue;
        }
        final dialer = proxy["dialer-proxy"];
        if (dialer is String && dangling(dialer)) {
          proxy.remove("dialer-proxy");
          removedDialerProxies++;
        }
      }
    }

    // ---- 4) rules / sub-rules：target 指向已剔除名字的规则一并删掉 ----
    // 内核实测：`rules[0] [MATCH,ghost] error: proxy [ghost] not found`。
    var removedRules = _pruneRules(config["rules"], dangling);
    final subRules = config["sub-rules"];
    if (subRules is Map) {
      for (final rules in subRules.values) {
        removedRules += _pruneRules(rules, dangling);
      }
    }

    if (rejections.isNotEmpty) {
      // 逐条列名字 + 原因：用户看到"少了一个节点"必须能在日志里查到是哪一个、
      // 为什么被剔除（多半是订阅/面板把字段写坏了，要回去改源）。
      const shown = 5;
      final head = rejections.take(shown).map((e) => e.toString()).join("；");
      final rest = rejections.length > shown
          ? "；…还有 ${rejections.length - shown} 个（详见订阅源）"
          : "";
      warnings.add(
        "已剔除 ${rejections.length} 个内核会拒绝的节点（否则整个内核都起不来）："
        "$head$rest",
      );
    }
    if (removedGroups.isNotEmpty) {
      warnings.add(
          "剔除后已删除没有成员的分组：${removedGroups.join("、")}（内核：`use` or `proxies` missing）");
    }
    if (removedRules > 0) {
      warnings.add("已删除 $removedRules 条指向被剔除节点的规则");
    }
    if (removedDialerProxies > 0) {
      warnings.add("已移除 $removedDialerProxies 个失效的 dialer-proxy");
    }
    warnings.addAll(suspicious);

    return KernelConfigSanitizeResult(
      rejections: rejections,
      removedGroups: removedGroups,
      removedRules: removedRules,
      removedDialerProxies: removedDialerProxies,
      warnings: warnings,
      keptProxies: keptNames.length,
      hadProxies: hadProxies,
    );
  }

  static bool _hasUseEntries(Object? use) {
    if (use == null) {
      return false;
    }
    if (use is List) {
      return use.isNotEmpty;
    }
    if (use is String) {
      return use.trim().isNotEmpty;
    }
    // 说不清的写法就当"有"，宁可不删分组。
    return true;
  }

  /// 分组的成员列表是否"有内容"（含 YAML 弱类型写成字符串的情况）。
  static bool _hasEntries(Object? members) {
    if (members == null) {
      return false;
    }
    if (members is List) {
      return members.isNotEmpty;
    }
    if (members is String) {
      return members.trim().isNotEmpty;
    }
    // 说不清的写法就当"有"，宁可不删分组。
    return true;
  }

  /// `include-all` / `include-all-proxies` / `include-all-providers` 的分组即使没有
  /// 显式成员内核也接受（mihomo -t 实测：前两个不看 provider，`include-all-providers`
  /// 则要求配置里真的有 `proxy-providers`）。宁可少删，所以只要看着像 true 就放过。
  static bool _hasIncludeAll(Map<dynamic, dynamic> group) {
    return _isTruthy(group["include-all"]) ||
        _isTruthy(group["include-all-proxies"]) ||
        _isTruthy(group["include-all-providers"]);
  }

  static bool _isTruthy(Object? value) {
    if (value == true) {
      return true;
    }
    if (value is String) {
      return value.trim().toLowerCase() == "true";
    }
    if (value is num) {
      return value != 0;
    }
    return false;
  }

  /// 规则字符串里可能"按名引用代理"的位置。
  ///
  /// 目标通常在最后一个字段（`MATCH,G`、`AND,((...)),G`），但带参数的规则目标在
  /// 中间（`IP-CIDR,10.0.0.0/8,G,no-resolve` 实测报的就是 `proxy [G] not found`），
  /// 所以两处都看；命中任意一个就认为这条规则悬空了。
  static Iterable<String> ruleTargets(String rule) sync* {
    final parts = rule.split(",");
    if (parts.length >= 3) {
      final third = parts[2].trim();
      if (third.isNotEmpty) {
        yield third;
      }
    }
    final last = parts.last.trim();
    if (last.isNotEmpty) {
      yield last;
    }
  }

  static int _pruneRules(Object? rules, bool Function(Object?) dangling) {
    if (rules is! List) {
      return 0;
    }
    final before = rules.length;
    rules.removeWhere((rule) {
      if (rule is! String) {
        return false;
      }
      for (final target in ruleTargets(rule)) {
        if (dangling(target)) {
          return true;
        }
      }
      return false;
    });
    return before - rules.length;
  }
}

Future<KernelConfigResult> buildKernelConfigOffThread(
  VpnServiceConfig cfg, {
  bool checkPort = true,
}) {
  final core = cfg.core_path;
  final patch = cfg.core_path_patch;
  final patchFinal = cfg.core_path_patch_final;
  final workDir = cfg.work_dir;
  final controlPort = cfg.control_port;
  final secret = cfg.secret;
  return Isolate.run(() {
    final sub = VpnServiceConfig()
      ..core_path = core
      ..core_path_patch = patch
      ..core_path_patch_final = patchFinal
      ..work_dir = workDir
      ..control_port = controlPort
      ..secret = secret;
    return buildKernelConfig(sub, checkPort: checkPort);
  });
}

Future<KernelConfigResult> buildKernelConfig(
  VpnServiceConfig cfg, {
  bool checkPort = true,
}) async {
  final notes = <String>[];
  final coreFile = File(cfg.core_path);
  if (!await coreFile.exists()) {
    throw "profile file not found: ${cfg.core_path}";
  }
  final raw = await coreFile.readAsString();
  dynamic doc;
  try {
    doc = loadYaml(raw);
  } catch (e) {
    throw "profile is not valid YAML: $e";
  }
  if (doc is! Map) {
    throw "profile is not a YAML mapping";
  }
  final config = deepCopyMap(doc);
  notes.add("profile=${p.basename(cfg.core_path)} (${raw.length}B)");

  // patch_final 是**应用自己生成**的那份（用户设置都会写进去）；
  // 订阅自带的 patch 属于服务端可控输入，不能当作"用户显式同意开局域网"。
  bool? finalPatchAllowLan;

  for (final patchPath in [cfg.core_path_patch, cfg.core_path_patch_final]) {
    if (patchPath.isEmpty) {
      continue;
    }
    final f = File(patchPath);
    if (!await f.exists()) {
      continue;
    }
    final text = await f.readAsString();
    if (text.trim().isEmpty) {
      continue;
    }
    final isFinalPatch = patchPath == cfg.core_path_patch_final;
    try {
      final patch = jsonDecode(text);
      if (patch is Map) {
        final patchMap = Map<String, dynamic>.from(patch);
        if (isFinalPatch && patchMap.containsKey("allow-lan")) {
          final v = patchMap["allow-lan"];
          finalPatchAllowLan = v is bool ? v : null;
        }
        deepMerge(config, patchMap);
        notes.add("merged=${p.basename(patchPath)} (json)");
      }
    } catch (_) {
      try {
        final patchYaml = loadYaml(text);
        if (patchYaml is Map) {
          final patchMap = deepCopyMap(patchYaml);
          if (isFinalPatch && patchMap.containsKey("allow-lan")) {
            final v = patchMap["allow-lan"];
            finalPatchAllowLan = v is bool ? v : null;
          }
          deepMerge(config, patchMap);
          notes.add("merged=${p.basename(patchPath)} (yaml)");
        }
      } catch (_) {}
    }
  }

  // ---- 剔除内核一定会拒绝的坏节点 ----
  // 一个节点的 `reality-opts.short-id` 非法（真机：`4502590000000.0`）就会让
  // mihomo `Parse config error: ... invalid REALITY short ID` 拒绝启动 —— 坏的
  // 是**一个节点**，代价却是**全部节点**都用不了。所以这里趁早剔掉它，并把所有
  // 按名引用一起清掉（引用留着的下场是换报 `proxy [x] not found`）。
  final sanitized = KernelConfigSanitizer.sanitize(config);
  if (sanitized.changed) {
    notes.add(
      "内核配置清洗：剔除节点 ${sanitized.rejections.length} 个、"
      "删除空分组 ${sanitized.removedGroups.length} 个、"
      "删除规则 ${sanitized.removedRules} 条、"
      "移除 dialer-proxy ${sanitized.removedDialerProxies} 个",
    );
  }
  if (sanitized.hadProxies &&
      sanitized.keptProxies == 0 &&
      !KernelConfigSanitizer.hasProxyProviders(config)) {
    // 直接给出人能看懂的错误，别让内核去报一个难懂的 fatal。
    throw "订阅里的节点全部不合法（共 ${sanitized.rejections.length} 个），"
        "已全部剔除，没有任何可用节点，内核无法启动。"
        "这通常是订阅下发的问题，请更新订阅或联系服务商。原因："
        "${sanitized.rejections.map((e) => e.toString()).join("；")}";
  }

  // ---- 安全默认：混合端口只监听本机 ----
  // 订阅（服务端可控）里的 allow-lan: true 会让 mihomo 监听 0.0.0.0 / ::，
  // 而客户端默认没有 authentication —— 同网段任何人都能把它当免费代理
  //（真机实测：http://<本机内网IP>:7890 直接可用）。
  // 只有用户在应用设置里**显式**打开「允许局域网」（会体现在 patch_final 里）才保留 true。
  final allowLanFromUser = finalPatchAllowLan == true;
  if (config["allow-lan"] == true && !allowLanFromUser) {
    notes.add(
      "订阅里的 allow-lan=true 已被强制关闭（混合端口只监听本机）；"
      "如需局域网共享，请在应用设置里显式打开「允许局域网」",
    );
    config["allow-lan"] = false;
  }
  if (config["allow-lan"] != true) {
    config["allow-lan"] = false;
    config["bind-address"] = "127.0.0.1";
  } else {
    notes.add(
      "allow-lan=true（用户在应用设置里显式开启）→ 混合端口会对局域网开放，且默认无认证，请注意风险",
    );
  }

  if (cfg.control_port > 0) {
    config["external-controller"] = "127.0.0.1:${cfg.control_port}";
  }
  if (cfg.secret.isNotEmpty) {
    config["secret"] = cfg.secret;
  }
  final hadMixedPort = config["mixed-port"] is num;
  var mixedPort = hadMixedPort ? (config["mixed-port"] as num).toInt() : 7890;
  if (!hadMixedPort) {
    notes.add("配置里没有 mixed-port（订阅没写、patch 也没给）→ 补上 $mixedPort");
  }

  for (final k in ["port", "socks-port", "redir-port", "tproxy-port"]) {
    config.remove(k);
  }

  if (checkPort && !await portFree(mixedPort)) {
    final picked = await pickFreePort();
    notes.add("混合端口 $mixedPort 被占用，改用 $picked");
    mixedPort = picked;
  }

  config["mixed-port"] = mixedPort;

  // ---- 规则模式下也要代理的站点（社媒 / AI）----
  // 订阅自带的规则常把这类站点落到 DIRECT，或者按 GEOIP 判成直连 ——
  // 真机反馈：规则模式下领英、TikTok、ChatGPT 等打不开。这里在规则**最前面**
  // 插一组 DOMAIN-SUFFIX 指向主代理分组（全局模式走 GLOBAL，不受影响）。
  injectAlwaysProxyRules(config, notes);

  final yaml = dumpYaml(config);
  notes.add("yaml=${yaml.length}B mixed-port=$mixedPort");
  return KernelConfigResult(
    yaml: yaml,
    workDir: cfg.work_dir,
    mixedPort: mixedPort,
    notes: notes,
    warnings: sanitized.warnings,
  );
}

/// 规则模式下强制走代理的域名（社媒 / AI 平台）。
///
/// ## 为什么必须在**客户端**兜一层
/// 订阅是服务端可控的，实测订阅规则会把这类站点落到直连，典型三种：
///   1. 兜底规则 `MATCH,🐟 漏网之鱼`，而用户把「漏网之鱼」选成了「直连」；
///   2. `DOMAIN-SUFFIX,cn,🎯 全球直连` / `GEOIP,CN` —— kimi.cn、智谱、通义
///      （aliyuncs.com）这类域名被整体判成国内直连；
///   3. 订阅更新后规则顺序变化，某个更宽的直连规则抢在前面。
/// 真机反馈就是「规则模式下领英 / TikTok / ChatGPT 打不开，切全局才行」。
/// 所以客户端在规则**最前面**插入这组 `DOMAIN-SUFFIX`（优先级最高），
/// 不受订阅规则顺序、兜底组选择影响；**全局模式走 GLOBAL、不看规则**，不受影响。
///
/// ## 维护约定
/// - 只放**国际**社媒/AI（被墙或需要海外出口 IP 才有完整体验）；
///   国内可直连的 AI 故意不放，见 [kAlwaysDirectCnAiSuffixes]；
/// - 用 `DOMAIN-SUFFIX` 匹配，只写能覆盖子域的母域（`api.openai.com` 由
///   `openai.com` 覆盖，不重复列）；
/// - 新增平台时**同时**更新 `test/libclash_vpn_service/always_proxy_rules_regression_test.dart`
///   的覆盖清单（回归测试会核对「清单里的每个域名都生成了规则」）。
const List<String> kAlwaysProxyDomainSuffixes = <String>[
  // ═══════════════════════ 社媒 / 内容平台 ═══════════════════════
  // TikTok / 字节海外
  'tiktok.com',
  'tiktokv.com',
  'tiktokcdn.com',
  'tiktokcdn-us.com',
  'tiktokcdn-eu.com',
  'ttwstatic.com',
  'musical.ly',
  'byteoversea.com',
  'ibytedtos.com',
  'ipstatp.com',
  'snssdk.com',
  // LinkedIn
  'linkedin.com',
  'licdn.com',
  'lnkd.in',
  // X / Twitter
  'x.com',
  'twitter.com',
  'twimg.com',
  't.co',
  'twttr.com',
  // Meta（Facebook / Instagram / Threads / Messenger / WhatsApp）
  'facebook.com',
  'fb.com',
  'fbcdn.net',
  'fbsbx.com',
  'fb.me',
  'fbwat.ch',
  'messenger.com',
  'meta.com',
  'instagram.com',
  'cdninstagram.com',
  'threads.net',
  'threads.com',
  'whatsapp.com',
  'whatsapp.net',
  'wa.me',
  // Telegram
  'telegram.org',
  'telegram.me',
  'cdn-telegram.org',
  't.me',
  'tdesktop.com',
  'telesco.pe',
  // YouTube / Google 视频
  'youtube.com',
  'youtu.be',
  'ytimg.com',
  'googlevideo.com',
  'youtube-nocookie.com',
  'yt3.ggpht.com',
  'youtubei.googleapis.com',
  // Reddit
  'reddit.com',
  'redd.it',
  'redditmedia.com',
  'redditstatic.com',
  'redditblog.com',
  'reddithelp.com',
  // Discord
  'discord.com',
  'discord.gg',
  'discordapp.com',
  'discordapp.net',
  'discord.media',
  'discordstatus.com',
  // Snapchat
  'snapchat.com',
  'snap.com',
  'sc-cdn.net',
  // Pinterest
  'pinterest.com',
  'pinimg.com',
  // Twitch
  'twitch.tv',
  'ttvnw.net',
  'jtvnw.net',
  'twitchcdn.net',
  // 其它国际社媒/内容
  'tumblr.com',
  'quora.com',
  'quoracdn.net',
  'medium.com',
  'substack.com',
  'substackcdn.com',
  'vk.com',
  'vk.me',
  'userapi.com',
  'vk-cdn.net',
  'line.me',
  'line-apps.com',
  'line-scdn.net',
  'lin.ee',
  'kakao.com',
  'kakaocdn.net',
  'kakaocorp.com',
  'mastodon.social',
  'mastodon.online',
  'mastodon.world',
  'mstdn.social',
  'bsky.app',
  'bsky.social',
  'clubhouse.com',

  // ═══════════════════════ AI 平台 ═══════════════════════
  // OpenAI / ChatGPT / Sora
  'openai.com',
  'chatgpt.com',
  'oaistatic.com',
  'oaiusercontent.com',
  'openaiapi-site.azureedge.net',
  'chatgpt.livekit.cloud',
  'sora.com',
  // Anthropic / Claude
  'anthropic.com',
  'claude.ai',
  'claude.com',
  'claudeusercontent.com',
  // Google Gemini / DeepMind / AI Studio
  'gemini.google',
  'bard.google',
  'generativelanguage.googleapis.com',
  'aistudio.google.com',
  'makersuite.google.com',
  'ai.google.dev',
  'deepmind.google',
  'deepmind.com',
  'notebooklm.google',
  // Perplexity
  'perplexity.ai',
  // xAI / Grok
  'x.ai',
  'grok.com',
  // Microsoft Copilot / GitHub Copilot
  'copilot.microsoft.com',
  'copilot.com',
  'githubcopilot.com',
  'copilot-proxy.githubusercontent.com',
  // Poe / Character.AI
  'poe.com',
  'poecdn.net',
  'character.ai',
  'characterai.com',
  // 图像 / 视频 / 音频生成
  'midjourney.com',
  'runwayml.com',
  'stability.ai',
  'suno.com',
  'suno.ai',
  'elevenlabs.io',
  'elevenlabs.com',
  // 模型社区 / 推理服务
  'huggingface.co',
  'hf.co',
  'civitai.com',
  'replicate.com',
  'openrouter.ai',
  'groq.com',
  'together.ai',
  'together.xyz',
  'deepseek.com',
  'mistral.ai',
  'cohere.com',
  'cohere.ai',
  'ollama.com',
  'ollama.ai',
  'lmstudio.ai',
  'dify.ai',
  // AI 搜索 / 助手 / Agent
  'you.com',
  'phind.com',
  'jasper.ai',
  'copy.ai',
  'manus.im',
  // 国际版国内大模型（.ai / .com / .io 国际站；.cn 站点见下一段说明）
  'qwen.ai',
  'qwenlm.ai',
  'moonshot.ai',
  'kimi.ai',
  'kimi.com',
  'z.ai',
  'minimax.io',
  'minimaxi.com',
  'hailuo.ai',
  // AI 应用构建平台
  'v0.dev',
  'bolt.new',
  'lovable.dev',
];

/// **故意不强制代理**的国内 AI 平台（仅用于文档与回归测试断言）。
///
/// 这些服务在国内可直连、部分还会拒绝海外出口 IP；强行走代理只会更慢甚至
/// 不可用，所以规则模式下保持订阅原有的「国内直连」判定：
/// - Kimi / 月之暗面：`moonshot.cn`、`kimi.moonshot.cn`
/// - 智谱 / 清言：`zhipuai.cn`、`bigmodel.cn`
/// - 通义 / 百炼：`dashscope.aliyuncs.com`、`bailian.console.aliyun.com`
/// - 豆包 / 火山：`volces.com`、`doubao.com`
/// - 文心一言：`yiyan.baidu.com`、`ernie.baidu.com`
/// - 讯飞星火：`xfyun.cn`
///
/// 如果确实要连国内 AI 也走代理，把对应域名加到
/// [kAlwaysProxyDomainSuffixes] 即可（回归测试里 `kAlwaysDirectCnAiSuffixes`
/// 与强制代理清单是互斥断言，加进去时记得同步移除）。
const List<String> kAlwaysDirectCnAiSuffixes = <String>[
  'moonshot.cn',
  'zhipuai.cn',
  'bigmodel.cn',
  'dashscope.aliyuncs.com',
  'bailian.console.aliyun.com',
  'volces.com',
  'doubao.com',
  'yiyan.baidu.com',
  'ernie.baidu.com',
  'xfyun.cn',
];

/// 主代理选择器的**优先名**（按顺序匹配）。
/// 订阅命名五花八门，先按常见名字找，找不到再退回「第一个可到达真实节点的
/// select 分组」。名字就是最强的语义信号，比按位置猜可靠。
const List<String> kAlwaysProxyTargetPreferredNames = <String>[
  '🚀 节点选择',
  '🚀 Proxy',
  '🚀 代理',
  '节点选择',
  '选择节点',
  '节点代理',
  '代理节点',
  'PROXY',
  'Proxy',
  '代理',
];

/// 名字里带这些词的**分组不是**目标：它们要么是直连/拦截分组，要么是兜底组
/// （用户可能把它选成直连）。把社媒/AI 指到这些分组等于没修。
const List<String> kAlwaysProxyTargetDenyKeywords = <String>[
  '直连',
  'DIRECT',
  '拦截',
  'REJECT',
  '拒绝',
  '广告',
  'AD',
  'Block',
  '漏网',
  '兜底',
  'Fallback',
];

/// 挑选「能把流量送到真实节点」的 select 分组（null = 这份配置没有可用目标）。
///
/// 判定：从分组出发 DFS，成员里能到达 `proxies`/`proxy-providers` 就算可达；
/// 同时跳过直连/拦截/兜底类分组（见 [kAlwaysProxyTargetDenyKeywords]），
/// 并优先使用 [kAlwaysProxyTargetPreferredNames] 里的常见主选择器名。
String? alwaysProxyRuleTarget(Map<String, dynamic> config) {
  final rawGroups = config['proxy-groups'];
  if (rawGroups is! List) return null;
  final groups = <String, Map>{
    for (final group in rawGroups)
      if (group is Map && group['name'] is String)
        group['name'] as String: group,
  };
  final proxies = <String>{};
  final rawProxies = config['proxies'];
  if (rawProxies is List) {
    for (final proxy in rawProxies) {
      if (proxy is Map &&
          proxy['name'] is String &&
          !const {'direct', 'reject', 'reject-drop', 'pass'}
              .contains(proxy['type']?.toString().toLowerCase())) {
        proxies.add(proxy['name'] as String);
      }
    }
  }
  final providers = config['proxy-providers'];
  bool reachable(String name, Set<String> visiting) {
    if (const {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'GLOBAL'}
        .contains(name.toUpperCase())) {
      return false;
    }
    if (proxies.contains(name)) return true;
    final group = groups[name];
    if (group == null || !visiting.add(name)) return false;
    try {
      if ((group['include-all'] == true ||
              group['include-all-proxies'] == true) &&
          proxies.isNotEmpty) {
        return true;
      }
      if (providers is Map && providers.isNotEmpty) {
        if (group['include-all'] == true ||
            group['include-all-providers'] == true) {
          return true;
        }
        final use = group['use'];
        if (use is List && use.any(providers.containsKey)) return true;
      }
      final members = group['proxies'];
      return members is List &&
          members.any(
            (member) => member is String && reachable(member, visiting),
          );
    } finally {
      visiting.remove(name);
    }
  }

  bool isSelect(String name) {
    final type = groups[name]?['type']?.toString().toLowerCase();
    return type == 'select' || type == 'selector';
  }

  bool denied(String name) {
    final upper = name.toUpperCase();
    // 'AD' 用大写单词匹配，避免误伤 'Broadcast' / 'Shadow' 这类名字
    for (final keyword in kAlwaysProxyTargetDenyKeywords) {
      if (keyword == 'AD') {
        if (RegExp(r'(^|[^A-Z])AD([^A-Z]|$)').hasMatch(upper)) return true;
      } else if (upper.contains(keyword.toUpperCase())) {
        return true;
      }
    }
    return false;
  }

  // ① 先按常见主选择器名字找（最稳的语义信号）
  for (final preferred in kAlwaysProxyTargetPreferredNames) {
    if (groups.containsKey(preferred) &&
        isSelect(preferred) &&
        !denied(preferred) &&
        reachable(preferred, <String>{})) {
      return preferred;
    }
  }
  // ② 再退回「第一个可到达真实节点、且不像直连/拦截/兜底」的 select 分组
  for (final entry in groups.entries) {
    if (isSelect(entry.key) &&
        !denied(entry.key) &&
        reachable(entry.key, <String>{})) {
      return entry.key;
    }
  }
  return null;
}

/// 把「社媒 / AI 强制走代理」规则**前置**到 `rules` 最前面。
///
/// 只影响 rule 模式：global 模式所有流量走 GLOBAL 选择器，不看规则。
/// 找不到可用代理分组时**什么都不做**（宁可不修，也不能把配置改坏）。
void injectAlwaysProxyRules(Map<String, dynamic> config, List<String> notes) {
  final target = alwaysProxyRuleTarget(config);
  if (target == null) return;
  final existing = config['rules'];
  final list = existing is List ? List<dynamic>.from(existing) : <dynamic>[];

  // 去掉旧版本注入过的同域名规则（可能指向别处）+ 订阅里与我们对同一域名
  // 但指到 DIRECT/其它组的重复项：同一域名留一条即可，避免巨大配置里出现
  // 「前面 proxy、后面 direct」这种看着就让人怀疑的重复。
  final covered = kAlwaysProxyDomainSuffixes.toSet();
  final kept = <dynamic>[];
  for (final rule in list) {
    final text = rule?.toString() ?? '';
    final parts = text.split(',');
    final type = parts.isNotEmpty ? parts.first.trim().toUpperCase() : '';
    final value = parts.length > 1 ? parts[1].trim().toLowerCase() : '';
    if ((type == 'DOMAIN' || type == 'DOMAIN-SUFFIX') && covered.contains(value)) {
      continue; // 由我们的前置规则统一接管
    }
    kept.add(rule);
  }

  final prepend = <String>[
    for (final d in kAlwaysProxyDomainSuffixes) 'DOMAIN-SUFFIX,$d,$target',
  ];
  // 幂等：多次 build 同一份配置时不要反复插入
  bool prefixMatches(List<dynamic> list) =>
      list.length >= prepend.length &&
      Iterable<int>.generate(prepend.length)
          .every((i) => list[i] == prepend[i]);
  if (prefixMatches(kept)) {
    config['rules'] = kept;
    return;
  }
  config['rules'] = <dynamic>[...prepend, ...kept];
  notes.add(
    '已前置 ${prepend.length} 条「社媒/AI 走代理」规则（目标分组：$target）',
  );
}

Map<String, dynamic> deepCopyMap(Map src) {
  final out = <String, dynamic>{};
  src.forEach((k, v) {
    final key = k.toString();
    if (v is Map) {
      out[key] = deepCopyMap(v);
    } else if (v is List) {
      out[key] = [
        for (final e in v) e is Map ? deepCopyMap(e) : e,
      ];
    } else {
      out[key] = v;
    }
  });
  return out;
}

void deepMerge(Map<String, dynamic> base, Map<String, dynamic> patch) {
  patch.forEach((k, v) {
    final key = k.toString();
    if (v is Map && base[key] is Map) {
      deepMerge(
          base[key] as Map<String, dynamic>, Map<String, dynamic>.from(v));
    } else if (v is Map) {
      base[key] = deepCopyMap(v);
    } else {
      base[key] = v;
    }
  });
}

String dumpYaml(dynamic node, [int indent = 0]) {
  final sb = StringBuffer();
  writeNode(sb, node, indent);
  return sb.toString();
}

void writeNode(StringBuffer sb, dynamic node, int indent) {
  final pad = "  " * indent;
  if (node is Map) {
    node.forEach((k, v) {
      final key = yamlScalar(k.toString());
      if (v is Map && v.isNotEmpty) {
        sb.writeln("$pad$key:");
        writeNode(sb, v, indent + 1);
      } else if (v is List && v.isNotEmpty) {
        sb.writeln("$pad$key:");
        writeList(sb, v, indent + 1);
      } else if (v is Map || v is List) {
        sb.writeln("$pad$key: ${v is Map ? '{}' : '[]'}");
      } else {
        sb.writeln("$pad$key: ${yamlScalar(v)}");
      }
    });
  }
}

void writeList(StringBuffer sb, List list, int indent) {
  final pad = "  " * indent;
  for (final item in list) {
    if (item is Map && item.isNotEmpty) {
      var first = true;
      item.forEach((k, v) {
        final key = yamlScalar(k.toString());
        final prefix = first ? "$pad- " : "$pad  ";
        first = false;
        if (v is Map && v.isNotEmpty) {
          sb.writeln("$prefix$key:");
          writeNode(sb, v, indent + 2);
        } else if (v is List && v.isNotEmpty) {
          sb.writeln("$prefix$key:");
          writeList(sb, v, indent + 2);
        } else if (v is Map || v is List) {
          sb.writeln("$prefix$key: ${v is Map ? '{}' : '[]'}");
        } else {
          sb.writeln("$prefix$key: ${yamlScalar(v)}");
        }
      });
    } else if (item is List) {
      sb.writeln("$pad-");
      writeList(sb, item, indent + 1);
    } else {
      sb.writeln("$pad- ${yamlScalar(item)}");
    }
  }
}

String yamlScalar(dynamic v) {
  if (v == null) {
    return "null";
  }
  if (v is num || v is bool) {
    return v.toString();
  }
  final s = v.toString();
  if (s.isEmpty) {
    return "''";
  }
  final needsQuote = RegExp(r'''[:#\[\]{}&*!|>'"%@`,]''').hasMatch(s) ||
      s.startsWith(" ") ||
      s.endsWith(" ") ||
      s.startsWith("-") ||
      s.toLowerCase() == "true" ||
      s.toLowerCase() == "false" ||
      s.toLowerCase() == "null" ||
      num.tryParse(s) != null ||
      s.contains("\n");
  if (!needsQuote) {
    return s;
  }
  return '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n')}"';
}

Future<bool> portFree(int port) async {
  if (port <= 0) {
    return false;
  }
  for (final addr in [
    InternetAddress.anyIPv4,
    InternetAddress.anyIPv6,
    InternetAddress.loopbackIPv4,
  ]) {
    ServerSocket? s;
    try {
      s = await ServerSocket.bind(addr, port);
    } catch (_) {
      return false;
    } finally {
      await s?.close();
    }
  }
  return true;
}

Future<int> pickFreePort() async {
  for (final p in [17890, 27890, 38890]) {
    if (await portFree(p)) {
      return p;
    }
  }
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}
