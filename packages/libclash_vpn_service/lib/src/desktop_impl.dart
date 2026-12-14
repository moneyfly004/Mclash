
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:path/path.dart' as p;

import 'geo_data.dart';
import 'kernel_config.dart';
import 'kernel_task_probe.dart';
import 'kernel_vbs.dart';
import 'models.dart';
import 'vpn_service_platform.dart';
import 'windows_job.dart';
import 'windows_wininet.dart';

bool usePerConnectionProxyWrite = true;

const String kSystemProxyOwnerValueName = "MclashProxyOwner";

const String _kInternetSettingsKey =
    r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings";

class SystemProxySnapshot {
  String? enableRaw;
  String? serverRaw;
  String? overrideRaw;

  String? enableValue;
  String? serverValue;
  String? overrideValue;

  int? connFlags;
  String connServer = "";
  String connBypass = "";

  List<int>? connBlob;

  bool blobOverwritten = false;

  bool captured = false;

  static String? valueText(String? raw, String name) {
    if (raw == null || !raw.contains(name)) {
      return null;
    }
    for (final line in raw.split("\n")) {
      final i = line.indexOf(name);
      if (i < 0) {
        continue;
      }
      final rest = line.substring(i + name.length);
      final m = RegExp(r"\s+REG_[A-Z_]+\s+([^\r\n]*)").firstMatch(rest);
      if (m != null) {
        return m.group(1)!.trim();
      }
    }
    return null;
  }

  static bool isEnabledRaw(String? value) {
    if (value == null) {
      return false;
    }
    final v = value.trim().toLowerCase();
    return v == "0x1" || v == "1";
  }
}

class SystemProxyDiagnostics {
  static bool? internetSetOption;
  static bool? wmSettingChange;
  static bool? perConnectionApi;
  static String lastError = "";

  static String lastCleanSkip = "";

  static String _lastProxyServer = "";

  static void noteProxyServer(String host, int port) {
    _lastProxyServer = "$host:$port";
  }

  static Future<String> report() async {
    final buf = StringBuffer();
    buf.writeln("平台: ${Platform.operatingSystem}");
    if (!Platform.isWindows) {
      buf.writeln("（本报告主要针对 Windows；macOS 用的是 networksetup，界面即时可见）");
      return buf.toString();
    }
    buf.writeln("注册表 ProxyEnable: ${await _regQueryValue('ProxyEnable')}");
    buf.writeln("注册表 ProxyServer: ${await _regQueryValue('ProxyServer')}");
    buf.writeln("注册表 ProxyOverride: ${await _regQueryValue('ProxyOverride')}");
    buf.writeln("界面读的每连接 ProxyServer: ${querySystemProxyForConnection()}");
    buf.writeln("界面读的每连接 代理已启用: ${connectionProxyEnabled()}");
    buf.writeln(
      "界面读的每连接 旁路: ${querySystemProxyBypassForConnection()}",
    );
    buf.writeln(
      "归属标记($kSystemProxyOwnerValueName): "
      "${await _regQueryValue(kSystemProxyOwnerValueName)}",
    );
    buf.writeln("最后一次 InternetSetOption 广播: $internetSetOption");
    buf.writeln("最后一次 WM_SETTINGCHANGE 广播: $wmSettingChange");
    buf.writeln("最后一次每连接官方 API 写入: $perConnectionApi");
    if (perConnectionApi == false) {
      buf.writeln(
        "每连接官方 API 失败: GetLastError=${PerConnectionDiagnostics.lastError} "
        "dwOptionError=${PerConnectionDiagnostics.optionError} "
        "兜底=${PerConnectionDiagnostics.fallbackUsed.isEmpty ? "未记录" : PerConnectionDiagnostics.fallbackUsed}",
      );
    }
    final blob = readDefaultConnectionSettings();
    final blobServer = await _regQueryValueBlobServer(blob);
    buf.writeln(
      "界面真正读的 DefaultConnectionSettings: "
      "flags=${parseDefaultConnectionSettingsFlags(blob) ?? "?"} "
      "含地址=${blobServer.isEmpty ? "(无)" : blobServer}",
    );
    final connNames = enumerateConnectionValueNames();
    if (connNames.isEmpty) {
      buf.writeln("Connections 键下无其它值（只有默认连接）");
    } else {
      buf.writeln("Connections 键下所有值（共 ${connNames.length} 个）:");
      for (final name in connNames) {
        final b = readDefaultConnectionSettings(connection: name);
        final flags = parseDefaultConnectionSettingsFlags(b);
        final hasAddr = b == null
            ? false
            : defaultConnectionSettingsContains(b, _lastProxyServer);
        buf.writeln(
          "  · $name: flags=${flags ?? "?"} 含地址=${hasAddr ? "是" : "否"}",
        );
      }
    }
    if (lastCleanSkip.isNotEmpty) {
      buf.writeln("最近一次清理跳过原因: $lastCleanSkip");
    }
    if (lastError.isNotEmpty) {
      buf.writeln("最后错误: $lastError");
    }
    return buf.toString();
  }

  static Future<String> _regQueryValueBlobServer(List<int>? blob) async {
    if (blob == null || blob.length < 16) {
      return "";
    }
    final len = blob[12] | (blob[13] << 8) | (blob[14] << 16) | (blob[15] << 24);
    if (len <= 0 || 16 + len > blob.length) {
      return "";
    }
    return String.fromCharCodes(blob.sublist(16, 16 + len));
  }

  static Future<String> _regQueryValue(String name) async {
    try {
      const key =
          r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings";
      final r = await Process.run("reg", ["query", key, "/v", name]);
      if (r.exitCode != 0) {
        return "(不存在)";
      }
      final text = r.stdout.toString().trim();
      final lines = text.split("\n");
      return lines.isEmpty ? text : lines.last.trim();
    } catch (e) {
      return "(查询失败: $e)";
    }
  }
}

typedef DesktopLogSink = void Function(String line);

DesktopLogSink? desktopLogSink;

bool _logging = false;

void desktopLog(String line) {
  if (_logging) {
    try {
      stderr.writeln(line);
    } catch (_) {}
    return;
  }
  _logging = true;
  try {
    final sink = desktopLogSink;
    if (sink != null) {
      try {
        sink(line);
        return;
      } catch (_) {
      }
    }
    stderr.writeln(line);
  } catch (_) {
  } finally {
    _logging = false;
  }
}

class DesktopVpnServiceImpl extends VpnServicePlatform {
  DesktopVpnServiceImpl();

  Process? _proc;

  /// Windows + TUN + 非管理员时，内核是通过 UAC 单独提起来的（PowerShell 只是壳），
  /// 真正要杀的是这个 PID。null 表示内核由本进程直接启动（普通路径）。
  int? _uacKernelPid;

  /// 本次内核是否由「Mclash Kernel」计划任务拉起（安装时创建、最高权限）。
  /// 走这条路时停内核要用 `schtasks /end`，不能用 taskkill。
  bool _kernelViaTask = false;

  static const String kKernelTaskName = "Mclash Kernel";

  /// 计划任务的启动脚本（安装包 / App 补装时写入）。
  static const String kKernelHostVbsName = "kernel_host.vbs";

  /// 任务就绪状态短缓存：探测要起一次 wscript，不能每次点连接都跑；
  /// 安装任务后由 [invalidateKernelTaskCache] 立即失效。
  static final KernelTaskReadinessCache _kernelTaskReadiness =
      KernelTaskReadinessCache();

  static bool _kernelHostScriptExists() {
    final candidates = <String>[];
    try {
      candidates.add(p.join(
        File(Platform.resolvedExecutable).parent.path,
        kKernelHostVbsName,
      ));
    } catch (_) {}
    final appData = Platform.environment["APPDATA"] ?? "";
    if (appData.isNotEmpty) {
      candidates.add(p.join(appData, "mclash", "mclash", kKernelHostVbsName));
    }
    for (final path in candidates) {
      try {
        if (File(path).existsSync()) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// 「Mclash Kernel」计划任务是否**真的就绪**（查询任务本身，不是只看脚本文件）。
  ///
  /// 旧实现只看 `kernel_host.vbs` 是否存在：安装包先写脚本、再建任务，建任务失败
  /// （或卸载残留脚本）时旧判断仍为 true → App 走计划任务路径，`schtasks /run`
  /// 静默失败 → TUN 永远起不来（0.0.5 真机确认）。现在改成无窗口查询任务，
  /// 并校验启动脚本仍在。
  ///
  /// 结果缓存 [KernelTaskReadinessCache.ttl]（30 秒）。
  static Future<bool> kernelTaskExists() async {
    if (!Platform.isWindows) {
      return false;
    }
    return _kernelTaskReadiness.resolve(_probeKernelTaskReadiness);
  }

  /// 立即重新探测（绕过缓存）：连接前判定走哪条路径、安装任务后校验都用它。
  static Future<bool> verifyKernelTaskReady() async {
    if (!Platform.isWindows) {
      return false;
    }
    return _kernelTaskReadiness.resolve(
      _probeKernelTaskReadiness,
      forceRefresh: true,
    );
  }

  /// 任务被创建 / 删除后清掉缓存。
  static void invalidateKernelTaskCache() {
    _kernelTaskReadiness.invalidate();
  }

  /// 真实探测：无窗口查询计划任务 + 校验启动脚本存在。
  /// 任何异常 / 超时都按「不可用」处理（fail-closed → 调用方退回 UAC 路径）。
  static Future<bool> _probeKernelTaskReadiness() async {
    if (!Platform.isWindows) {
      return false;
    }
    bool? marker;
    try {
      marker = await _queryKernelTaskViaWscript();
    } catch (err) {
      desktopLog("[mclash] 查询计划任务失败（按不存在处理）：$err");
      marker = null;
    }
    final scriptExists = _kernelHostScriptExists();
    final ready = evaluateKernelTaskProbe(
      markerResult: marker,
      hostScriptExists: scriptExists,
    );
    if (!ready) {
      desktopLog(
        "[mclash] 计划任务「$kKernelTaskName」不可用"
        "（查询=${marker == null ? "未知" : (marker ? "存在" : "不存在")}，"
        "启动脚本=${scriptExists ? "存在" : "缺失"}）",
      );
    }
    return ready;
  }

  static int _kernelTaskProbeSeq = 0;

  /// 无窗口查询计划任务：写一个只含 ASCII 的 VBS，用 `wscript.exe`（GUI 子系统，
  /// 不创建控制台）执行；VBS 内部以隐藏窗口（0）同步运行
  /// `schtasks /query /tn ...`，再把退出码写到脚本同目录的标记文件。
  ///
  /// 返回 true = 任务存在，false = 任务不存在，null = 探测没跑完（未知）。
  static Future<bool?> _queryKernelTaskViaWscript() async {
    final tempDir = Directory.systemTemp;
    final stamp = "${pid}_${_kernelTaskProbeSeq++}";
    final markerName = "mclash_task_probe_$stamp.txt";
    final vbsPath = p.join(tempDir.path, "mclash_task_probe_$stamp.vbs");
    final markerFile = File(p.join(tempDir.path, markerName));
    try {
      await File(vbsPath).writeAsString(
        buildKernelTaskProbeVbs(
          taskName: kKernelTaskName,
          markerFileName: markerName,
        ),
        flush: true,
      );
      if (await markerFile.exists()) {
        await markerFile.delete();
      }
      final proc = await Process.start("wscript.exe", [vbsPath]);
      final int rc;
      try {
        rc = await proc.exitCode.timeout(const Duration(seconds: 10));
      } on TimeoutException {
        proc.kill();
        desktopLog("[mclash] 查询计划任务超时（wscript 未返回）");
        return null;
      }
      if (rc != 0) {
        desktopLog("[mclash] 查询计划任务的 wscript 退出码=$rc");
      }
      if (!await markerFile.exists()) {
        return null;
      }
      return parseKernelTaskProbeMarker(await markerFile.readAsString());
    } finally {
      try {
        if (await markerFile.exists()) {
          await markerFile.delete();
        }
      } catch (_) {}
      try {
        final script = File(vbsPath);
        if (await script.exists()) {
          await script.delete();
        }
      } catch (_) {}
    }
  }

  VpnServiceConfig? _config;
  FlutterVpnServiceState _state = FlutterVpnServiceState.disconnected;

  bool _starting = false;
  Future<void>? _stopInFlight;
  bool _intentionalStop = false;

  bool _wantConnected = false;

  /// 生命周期代号：每次 start / stop 自增。
  /// 断开的「后台代理清理」要跑好几秒，期间用户可能已经重新连上 ——
  /// 清理任务发现代号变了就必须放弃，否则会把新会话刚写好的系统代理
  /// 又还原成「原始状态」（= 关闭），表现为「一连上就断、反复抖动」。
  int _lifecycleGen = 0;

  int _autoRecoveries = 0;
  static const int kMaxAutoRecover = 3;

  /// 上一次内核**启动完成**的时刻。
  ///
  /// 用来判断"启动成功但立刻崩溃"：这种内核每次 start() 都返回成功，如果成功就
  /// 清零 [_autoRecoveries]，[kMaxAutoRecover] 就形同虚设 —— 界面会在
  /// connected / disconnected 之间无限来回跳（无界自愈循环）。
  DateTime? _lastStartAt;

  /// 内核至少存活这么久，才认为这次启动是"真的稳定"，可以清零自愈计数。
  static const Duration kStableKernelUptime = Duration(seconds: 20);

  Timer? _kernelWatchdog;
  int _watchdogMisses = 0;
  static const Duration kWatchdogInterval = Duration(seconds: 20);
  static const int kWatchdogMaxMisses = 4;

  int _mixedPort = 0;

  bool _systemProxyApplied = false;

  /// 本进程最后一次**成功写入**的系统代理地址（host:port）。
  /// 清理时用它判断"现在注册表里的是不是还是我们写的"，
  /// 避免被别的代理软件改写后，我们拿旧快照去还原、把人家的配置抹掉。
  String _appliedProxyServer = "";

  bool _teardownInProgress = false;

  final SystemProxySnapshot _systemProxySnapshot = SystemProxySnapshot();

  List<String> _missingGeo = const [];

  @override
  FlutterVpnServiceState get state => _state;

  void _setState(FlutterVpnServiceState s, [Map<String, String>? params]) {
    if (_state == s) {
      return;
    }
    _state = s;
    emitStateChanged(s, params ?? const {});
  }

  static String get _exeName => Platform.isWindows ? "mihomo.exe" : "mihomo";

  static Future<String?> _userKernelDir() async {
    try {
      final base = await getApplicationSupportDir();
      final dir = Directory(p.join(base, "kernel"));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir.path;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> resolveKernelPath() async {
    final override = Platform.environment["MCLASH_MIHOMO"];
    if (override != null && override.isNotEmpty && File(override).existsSync()) {
      return override;
    }
    final userDir = await _userKernelDir();
    if (userDir != null) {
      final f = File(p.join(userDir, _exeName));
      if (await f.exists()) {
        return f.path;
      }
    }

    final exeDir = p.dirname(Platform.resolvedExecutable);
    for (final c in [
      p.join(exeDir, _exeName),
      p.join(exeDir, "..", "Resources", _exeName),
    ]) {
      if (File(c).existsSync()) {
        return File(c).absolute.path;
      }
    }
    return null;
  }

  static String cfg0AssetsDir = "";

  @override
  Future<VpnServiceResultError?> prepareConfig(Map<String, dynamic> args) async {
    final cfg = VpnServiceConfig()..fromJson(Map<String, dynamic>.from(args["config"] as Map));
    cfg.tunnel_service_path = args["tunnelServicePath"]?.toString() ?? "";
    cfg.config_file_path = args["configFilePath"]?.toString() ?? "";
    cfg.system_extension = args["systemExtension"] == true;
    cfg.bundle_identifier = args["bundleIdentifier"]?.toString() ?? "";
    cfg.control_kind = args["controlKind"]?.toString() ?? "";
    cfg.ui_server_address = args["uiServerAddress"]?.toString() ?? "";
    cfg.ui_localized_description = args["uiLocalizedDescription"]?.toString() ?? "";
    final ports = args["excludePorts"];
    if (ports is List) {
      cfg.exclude_ports = [for (final e in ports) (e as num).toInt()];
    }
    _config = cfg;
    return null;
  }

  @override
  Future<VpnServiceWaitResult> start(Duration timeout) => _startInternal(timeout);

  @override
  Future<VpnServiceWaitResult> restart(Duration timeout) async {
    await stop();
    return _startInternal(timeout);
  }

  Future<VpnServiceWaitResult> _startInternal(Duration timeout) async {
    if (_starting) {
      return VpnServiceWaitResult(
        type: VpnServiceWaitType.error,
        err: VpnServiceResultError(code: -1, message: "service is starting"),
      );
    }
    _starting = true;
    try {
      // 新的启动开始：让上一次断开遗留的「后台代理清理」失效
      _lifecycleGen++;
      final cfg = _config;
      if (cfg == null) {
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(code: -2, message: "config not prepared"),
        );
      }

      final kernel = await resolveKernelPath();
      if (kernel == null) {
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(
            code: -3,
            message: "未找到 mihomo 内核。请确认安装包完整，"
                "或在设置 → 内核管理中下载内核。",
          ),
        );
      }

      _setState(FlutterVpnServiceState.connecting);
      _intentionalStop = false;
      final swStart = Stopwatch()..start();

      final String yamlText;
      final String workDir;
      try {
        final resolved = await _buildFinalConfig(cfg);
        yamlText = resolved.yaml;
        workDir = resolved.workDir;
      } catch (e) {
        _setState(FlutterVpnServiceState.disconnected);
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(code: -4, message: "生成配置失败：$e"),
        );
      }

      final home = Directory(workDir);
      final configFile = File(p.join(workDir, "config.yaml"));
      try {
        if (!await home.exists()) {
          await home.create(recursive: true);
        }
        await _ensureGeoData(workDir);
        await configFile.writeAsString(yamlText, flush: true);
      } catch (e) {
        _setState(FlutterVpnServiceState.disconnected);
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(
            code: -6,
            message: "无法写入内核工作目录（$workDir）：$e\n"
                "请确认该目录可写，或把应用安装到用户可写的位置。",
          ),
        );
      }

      final logFile = cfg.log_path.isNotEmpty
          ? File(cfg.log_path)
          : File(p.join(workDir, "kernel_log.txt"));
      final errFile = cfg.err_path.isNotEmpty
          ? File(cfg.err_path)
          : File(p.join(workDir, "kernel_stderr.txt"));
      int logStart = 0;
      try {
        await logFile.parent.create(recursive: true);
        await errFile.writeAsString("", flush: true);
        // 只把「本次运行」写进日志的内容算作失败原因（见 _tail 的 from 说明）。
        logStart = await logFile.exists() ? await logFile.length() : 0;
      } catch (_) {}

      final logSink = logFile.openWrite(mode: FileMode.append);
      // 任何时刻只允许存在一个内核。`_proc` 还在说明上一个内核没被回收
      // （自愈/重复 start 等路径），先把它彻底杀掉再启动新的；否则新进程会覆盖
      // `_proc`，旧进程的 exitCode 回调因为 `if (_proc != proc) return;` 永远不会
      // 回收它 —— 端口、内存都留在系统里。
      final previous = _proc;
      if (previous != null) {
        _proc = null;
        desktopLog(
          "[mclash] 启动前发现旧内核仍在运行（PID=${previous.pid}）→ 先终止它",
        );
        try {
          if (Platform.isWindows) {
            await Process.run("taskkill", [
              "/PID",
              "${previous.pid}",
              "/T",
              "/F",
            ]);
          } else {
            previous.kill(ProcessSignal.sigterm);
          }
        } catch (e) {
          desktopLog("[mclash] 终止旧内核失败（继续启动新内核）: $e");
        }
        try {
          await previous.exitCode.timeout(const Duration(seconds: 3));
        } catch (_) {
          try {
            previous.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
      }
      // macOS + TUN：创建 utun 网卡、改路由表都必须 root。
      // 这里走 `sudo -n`（免密），权限由 App 侧 MacTunHelper 一次性写入
      // /etc/sudoers.d/mclash-tun 授予；未授权时 sudo 会立即失败，
      // 上层据此判断「需要提权」并引导用户。
      final useSudo = Platform.isMacOS && cfg.tun_enabled;
      // Windows + TUN + 非管理员：建 wintun 网卡/改路由必须管理员权限。
      // 这里只把**内核**用 UAC 提起来（Start-Process -Verb RunAs），
      // App 本身仍然以普通用户运行 —— 用户不需要「以管理员身份运行 Mclash」。
      final useUac =
          Platform.isWindows && cfg.tun_enabled && !(await isRunAsAdmin());
      // 首选：安装时创建好的最高权限计划任务（零 UAC，用户也不用「以管理员身份运行」）。
      // 没有这个任务（老版本装的 / 建任务失败）才退回每次点 TUN 走 UAC 提权内核。
      //
      // ⚠️ 这里必须**查任务本身**并绕过缓存：只看 kernel_host.vbs 的旧判断在
      // 「脚本已写、任务没建成」时为 true，于是走任务路径 → `schtasks /run`
      // 静默失败 → TUN 起不来。任务缺失时必须落到下面的 UAC 分支。
      final useTask = useUac && await verifyKernelTaskReady();
      if (useUac && !useTask) {
        desktopLog(
          "[mclash] Windows TUN：计划任务「$kKernelTaskName」不存在或校验失败 → "
          "回退 UAC 提权启动（本次会弹一次 UAC）",
        );
      }
      _kernelViaTask = useTask;
      final execPath = useSudo ? "/usr/bin/sudo" : kernel;
      final execArgs = useSudo
          ? ["-n", kernel, "-d", workDir, "-f", configFile.path]
          : ["-d", workDir, "-f", configFile.path];
      Process proc;
      try {
        if (useTask) {
          // 任务动作固定为：<app>\mihomo.exe -d <dataDir> -f <dataDir>\config.yaml，
          // 与 App 写入的 workDir/config.yaml 是同一份。
          // 这里起一个「观察者」Shell：先触发任务，再一直等到 mihomo 消失，
          // 这样 _proc.exitCode 仍然能准确反映内核生命周期（自愈/重连逻辑不变）。
          // 观察者必须是 GUI 子系统程序（wscript），不能用 PowerShell：
          // powershell 是控制台程序，即使 -WindowStyle Hidden 也会先建控制台
          // → 用户看到「一闪而逝」的黑框。VBS 全程无控制台。
          final pidFile = p.join(workDir, "kernel.pid");
          try {
            if (File(pidFile).existsSync()) File(pidFile).deleteSync();
          } catch (_) {}
          final vbsPath = p.join(workDir, "kernel_watch.vbs");
          final vbs = buildKernelWatchVbs(
            taskName: kKernelTaskName,
            pidFilePath: pidFile,
          );
          try {
            await File(vbsPath).writeAsString(vbs, flush: true);
          } catch (_) {}
          proc = await Process.start(
            "wscript.exe",
            [vbsPath],
            environment: {"PATH": Platform.environment["PATH"] ?? ""},
            workingDirectory: workDir,
          );
          _uacKernelPid = null;
          // 观察者会把 mihomo 的真实 PID 落盘（停止时要按 PID 提权杀，
          // 因为 `schtasks /end` 只结束任务外壳，不会杀掉子进程）。
          for (var i = 0; i < 80; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            final f = File(pidFile);
            if (f.existsSync()) {
              _uacKernelPid = int.tryParse(f.readAsStringSync().trim());
              if (_uacKernelPid != null) break;
            }
          }
          desktopLog(
            "[mclash] Windows TUN：内核由计划任务「$kKernelTaskName」以最高权限启动"
            "（无需 UAC；观察者 PID=${proc.pid}）",
          );
        } else if (useUac) {
          // UAC 提权路径：必须用 wscript.exe + VBS，不能用 PowerShell。
          // PowerShell 即使 -WindowStyle Hidden 也会先建控制台再隐藏 → 用户看到黑框闪一下。
          // wscript.exe 是 GUI 子系统程序，全程无控制台窗口。
          final pidFile = p.join(workDir, "kernel.pid");
          try {
            if (File(pidFile).existsSync()) File(pidFile).deleteSync();
          } catch (_) {}
          final vbsPath = p.join(workDir, "kernel_uac.vbs");
          // VBS 里用 Shell.Application 的 ShellExecute 方法 + "runas" verb 触发 UAC 提权，
          // 等价于 PowerShell 的 Start-Process -Verb RunAs，但全程无控制台。
          String vbsEscape(String s) => s.replaceAll('"', '""');
          // 每个参数都要**独立加引号**：'-d' '/path' '-f' '/path/config.yaml'
          // 旧写法 join('" "') 会拼成 -d" "/path" "-f" ... → 内核拿到畸形参数。
          final args = execArgs.map((a) => '"$a"').join(' ');
          final vbs = 'Set sh = CreateObject("Shell.Application")\r\n'
              'Set fso = CreateObject("Scripting.FileSystemObject")\r\n'
              'Set svc = GetObject("winmgmts:\\\\.\\root\\cimv2")\r\n'
              'sh.ShellExecute "${vbsEscape(kernel)}", "${vbsEscape(args)}", "", "runas", 0\r\n'
              'WScript.Sleep 500\r\n'
              'Dim procs, pid, seen\r\n'
              'seen = False\r\n'
              'For i = 1 To 100\r\n'
              '  Set procs = svc.ExecQuery("SELECT ProcessId,CommandLine FROM Win32_Process WHERE Name=\'mihomo.exe\'")\r\n'
              '  For Each pe In procs\r\n'
              '    If InStr(pe.CommandLine, "${vbsEscape(workDir)}") > 0 Then\r\n'
              '      pid = pe.ProcessId\r\n'
              '      seen = True\r\n'
              '      Exit For\r\n'
              '    End If\r\n'
              '  Next\r\n'
              '  If seen Then Exit For\r\n'
              '  WScript.Sleep 100\r\n'
              'Next\r\n'
              'If seen Then\r\n'
              '  On Error Resume Next\r\n'
              '  fso.OpenTextFile("${vbsEscape(pidFile)}", 2, True).Write CStr(pid)\r\n'
              '  Do\r\n'
              '    Set procs = svc.ExecQuery("SELECT ProcessId FROM Win32_Process WHERE ProcessId=" & pid)\r\n'
              '    If procs.Count = 0 Then Exit Do\r\n'
              '    WScript.Sleep 500\r\n'
              '  Loop\r\n'
              'End If\r\n';
          try {
            await File(vbsPath).writeAsString(vbs, flush: true);
          } catch (_) {}
          proc = await Process.start(
            "wscript.exe",
            [vbsPath],
            environment: {"PATH": Platform.environment["PATH"] ?? ""},
            workingDirectory: workDir,
          );
          _uacKernelPid = null;
          for (var i = 0; i < 80; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            final f = File(pidFile);
            if (f.existsSync()) {
              final txt = f.readAsStringSync().trim();
              _uacKernelPid = int.tryParse(txt);
              if (_uacKernelPid != null) break;
            }
          }
          desktopLog(
            "[mclash] Windows TUN：内核已通过 UAC 提权启动（观察者 PID=${proc.pid}，"
            "内核 PID=${_uacKernelPid ?? "未取到"}）",
          );
        } else {
          _uacKernelPid = null;
          _kernelViaTask = false;
          proc = await Process.start(
            execPath,
            execArgs,
            environment: {"PATH": Platform.environment["PATH"] ?? ""},
            workingDirectory: workDir,
          );
        }
      } catch (e) {
        await logSink.close();
        _setState(FlutterVpnServiceState.disconnected);
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(code: -5, message: "启动内核失败：$e"),
        );
      }
      _proc = proc;

      if (Platform.isWindows && _uacKernelPid == null && !_kernelViaTask) {
        final joined = assignToKillOnCloseJob(proc.pid);
        desktopLog(
          "[mclash] 内核 PID=${proc.pid} 加入「退出即终止」作业对象: "
          "${joined ? "成功" : "失败（退回退出时显式 taskkill）"}",
        );
      }

      proc.stdout.listen((d) => logSink.add(d), onDone: () {}, onError: (_) {});
      proc.stderr.listen((d) => logSink.add(d), onDone: () {}, onError: (_) {});

      unawaited(proc.exitCode.then((code) async {
        try {
          await logSink.flush();
          await logSink.close();
        } catch (_) {}
        if (_proc != proc) {
          return;
        }
        _proc = null;
        if (_intentionalStop) {
          _setState(FlutterVpnServiceState.disconnected);
          return;
        }

        try {
          await errFile.writeAsString(
            "kernel exited unexpectedly, code=$code\n"
            "--- tail of kernel_log.txt (this run) ---\n"
            "${await _tail(logFile, 200, from: logStart)}",
            flush: true,
          );
        } catch (_) {}
        if (await _tryAutoRecover("内核进程意外退出 (code=$code)")) {
          return;
        }
        if (_systemProxyApplied) {
          await cleanSystemProxy();
        }
        _wantConnected = false;
        _setState(
          FlutterVpnServiceState.disconnected,
          {"code": "$code", "reason": "kernel exited"},
        );
      }));

      final ok = await _waitReady(
        cfg.control_port,
        cfg.secret,
        _mixedPort,
        timeout == Duration.zero ? const Duration(seconds: 10) : timeout,
        proc,
      );
      if (!ok) {
        final errText = await _readErr(errFile);
        final kernelTail = await _tail(logFile, 40, from: logStart);
        await stop();

        final String message;
        final apiUp = await _controlApiAlive(cfg);
        if (errText.isNotEmpty) {
          // 弹窗只给人话结论：完整日志留在 kernel_log.txt / 日志页。
          // 原来直接把 errText（"kernel exited unexpectedly..." + 200 行日志）
          // 整段塞进弹窗 —— 用户看到的是一屏 INFO 行，等于没提示。
          message = summarizeKernelFailure(errText);
        } else if (apiUp && _mixedPort > 0) {
          message =
              "内核已就绪，但没有监听混合端口 $_mixedPort（配置里缺少入站监听）。\n"
              "这通常是订阅/覆写补丁里没有 mixed-port 导致的，请重新连接一次；"
              "若持续出现请反馈（已自动补写 mixed-port）。";
        } else if (_missingGeo.isNotEmpty) {
          message = "缺少内置分流数据（${_missingGeo.join("、")}），"
              "内核已尝试联网补拉并卡住。请检查网络后重试；"
              "若反复出现，说明安装包不完整，请重新下载完整安装包。";
        } else if (kernelTail.contains("External controller listen error") ||
            kernelTail.contains("controller listen error")) {
          message =
              "控制端口 ${cfg.control_port} 被占用（另一个代理软件的内核可能在用 9090）。"
              "已自动改用其它端口，请再点一次连接。";
        } else if (kernelTail.contains("address already in use")) {
          message = "本地代理端口被占用（多为另一个代理程序或残留内核仍在运行）。"
              "请退出其它代理软件后重试，或在「核心设置」中更换本地端口。";
        } else if (kernelTail.contains("Can't find MMDB") ||
            kernelTail.contains("start download")) {
          message = "内核正在联网下载分流数据（GitHub 不可达时会一直卡住）。"
              "请检查网络，或使用带内置分流数据的完整安装包。";
        } else {
          message = "内核启动超时（${timeout.inSeconds}s）。"
              "可能被安全软件拦截，或端口被占用。";
        }
        return VpnServiceWaitResult(
          type: VpnServiceWaitType.error,
          err: VpnServiceResultError(code: -6, message: message),
        );
      }

      await _applyDataPathFallback(logFile);
      desktopLog(
        "[perf] 连接：内核就绪用时 ${swStart.elapsedMilliseconds} ms"
        "（含配置生成 / geo 数据 / 启动等待）",
      );
      _wantConnected = true;
      // 只有这次启动"活得够久"才清零自愈计数：能启动但几秒就崩的内核会让
      // start() 每次都成功，清零后再崩 → 自愈 → 再成功 → 无限循环。
      final startedAt = DateTime.now();
      final prevStartedAt = _lastStartAt;
      if (prevStartedAt != null &&
          startedAt.difference(prevStartedAt) < kStableKernelUptime) {
        desktopLog(
          "[mclash] 上一次内核启动后仅存活 "
          "${startedAt.difference(prevStartedAt).inSeconds}s"
          "（< ${kStableKernelUptime.inSeconds}s）→ 这次成功不代表稳定，"
          "保留自愈计数 $_autoRecoveries/$kMaxAutoRecover",
        );
      } else {
        _autoRecoveries = 0;
      }
      _lastStartAt = startedAt;
      _setState(FlutterVpnServiceState.connected);
      _startKernelWatchdog();
      return VpnServiceWaitResult(type: VpnServiceWaitType.done);
    } finally {
      _starting = false;
    }
  }

  bool _systemProxyFallbackActive = false;

  int tunTeardownRequests = 0;

  @override
  bool get systemProxyFallbackActive => _systemProxyFallbackActive;

  static const List<String> kTunFatalMarkers = [
    "start tun listening error",
    "start tun interface timeout",
    "configure tun interface",
  ];

  static const List<String> kTunBenignMarkers = [
    "auto detect interface",
    "default interface changed",
    "default interface lost",
    "tun name failed",
    "unsupported tunname",
    "tun adapter listening at",
    "use tun name",
    "error writing to tun device",
    "failed to read packet from tun device",
  ];

  static const List<String> kTunPrivilegeMarkers = [
    "access is denied",
    "access denied",
    "permission denied",
    "operation not permitted",
    "requires elevation",
    "administrator",
    "run as root",
  ];

  static const List<String> kTunBusyMarkers = [
    "already exists",
    "already in use",
    "address already in use",
    "file exists",
    "device is in use",
    "in use",
  ];

  static const List<String> kTunDriverMarkers = [
    "wintun",
    "unable to load library",
    "load library",
    "driver",
    ".dll",
    "not found",
  ];

  @override
  TunStartFailureKind tunFailureKind = TunStartFailureKind.none;

  static bool _hasAny(String line, List<String> markers) =>
      markers.any(line.contains);

  static bool isFatalTunLine(String line) {
    final s = line.toLowerCase();
    if (_hasAny(s, kTunBenignMarkers)) {
      return false;
    }
    return _hasAny(s, kTunFatalMarkers);
  }

  static TunStartFailureKind classifyTunFailure(String logTail) {
    final lines = [for (final l in logTail.split("\n")) l.toLowerCase()];
    var lastFatal = -1;
    for (var i = 0; i < lines.length; i++) {
      if (isFatalTunLine(lines[i])) {
        lastFatal = i;
      }
    }
    if (lastFatal < 0) {
      return TunStartFailureKind.none;
    }
    final window = lines.sublist(
      lastFatal,
      (lastFatal + 4).clamp(0, lines.length),
    );
    if (window.any((l) => _hasAny(l, kTunPrivilegeMarkers))) {
      return TunStartFailureKind.privilege;
    }
    if (window.any((l) => _hasAny(l, kTunDriverMarkers))) {
      return TunStartFailureKind.driver;
    }
    if (window.any((l) => _hasAny(l, kTunBusyMarkers))) {
      return TunStartFailureKind.adapterBusy;
    }
    return TunStartFailureKind.unknown;
  }

  static bool logIndicatesTunUnavailable(String kernelLogTail) =>
      classifyTunFailure(kernelLogTail) != TunStartFailureKind.none;

  static String tunFailureHint(TunStartFailureKind kind) {
    switch (kind) {
      case TunStartFailureKind.none:
        return "";
      case TunStartFailureKind.privilege:
        return Platform.isWindows
            ? "TUN 需要管理员权限：右键 Mclash →「以管理员身份运行」；"
                  "或在「我的 → TUN 虚拟网卡」里选「关闭」（仅系统代理）。"
            : "TUN 需要管理员权限：请以 root 启动 Mclash；"
                  "或在「我的 → TUN 虚拟网卡」里选「关闭」（仅系统代理）。";
      case TunStartFailureKind.adapterBusy:
        return "虚拟网卡已被占用（同名网卡残留）：重启电脑后再试，"
            "或在「网络连接」里删除名为 Mclash 的虚拟网卡。";
      case TunStartFailureKind.driver:
        return "虚拟网卡驱动加载失败（多被安全软件拦截）："
            "把 Mclash 与 mihomo 加入杀毒/安全软件白名单后重试。";
      case TunStartFailureKind.unknown:
        return "TUN 启动失败（原因未能归类）：请在「我的 → 连接自检」里复制日志给客服。";
    }
  }

  /// macOS：用 `netstat -rn` 里 auto-route 装出来的路由判断 TUN 是否真的接管了数据通路。
  ///
  /// 为什么需要它（真机事故）：内核 `log-level` 默认是 error，**不会打印**
  /// "TUN started" 之类的 info 标记，原逻辑因此把**已经生效**的 TUN 误判成失败，
  /// 又去兜底设置系统代理；用户看到的是"开了 TUN 反而没网"。
  /// mihomo 的 TUN auto-route 会写 `0/1`、`128/1`（以及 1、2/7…）这类路由，
  /// 且 Netif 是 utun*。这个证据和日志级别无关，最可靠。
  static bool macTunAutoRouteProbe(String netstatOutput) {
    const routeTargets = <String>{
      "0/1",
      "1",
      "2/7",
      "4/6",
      "8/5",
      "16/4",
      "32/3",
      "64/2",
      "128/1",
      "128.0/1",
    };
    for (final raw in netstatOutput.split("\n")) {
      final parts = raw.trim().split(RegExp(r"\s+"));
      if (parts.length < 4) {
        continue;
      }
      if (!routeTargets.contains(parts[0])) {
        continue;
      }
      // Destination Gateway Flags Netif [Expire]
      if (parts[3].startsWith("utun")) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _tunAutoRouteProbeMacos() async {
    try {
      final r = await Process.run("netstat", ["-rn", "-f", "inet"]);
      return macTunAutoRouteProbe(r.stdout.toString());
    } catch (e) {
      desktopLog("[mclash] macOS TUN 路由探测失败（按未接管处理）: $e");
      return false;
    }
  }

  /// 提权内核的日志不可见时，用 WMI 查网卡作为第二条独立证据。
  ///
  /// 用 `wscript.exe`（GUI 子系统）执行，不产生控制台窗口；结果写标记文件读回。
  /// 任何异常都返回 false（fail-closed，退回原兜底行为）。
  Future<bool> _tunAdapterProbe() async {
    if (!Platform.isWindows) {
      return false;
    }
    final dir = Directory.systemTemp;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final vbsPath = p.join(dir.path, "mclash_tun_probe_$stamp.vbs");
    final markerPath = p.join(dir.path, "mclash_tun_probe_$stamp.txt");
    try {
      // Windows 上的网卡名就是配置里的 tun.device（本产品是 `Mclash`，
      // 描述是 `Meta Tunnel`）。没有该字段时退回产品默认值。
      const hint = "mclash";
      await File(vbsPath).writeAsString(
        buildTunAdapterProbeVbs(
          deviceHint: hint,
          markerFileName: p.basename(markerPath),
        ),
        flush: true,
      );
      final proc = await Process.start("wscript.exe", [
        vbsPath,
      ], environment: {"PATH": Platform.environment["PATH"] ?? ""});
      await proc.exitCode.timeout(const Duration(seconds: 10));
      final marker = File(markerPath);
      if (!await marker.exists()) {
        return false;
      }
      return parseTunAdapterProbeMarker(await marker.readAsString());
    } catch (e) {
      desktopLog("[mclash] TUN 网卡探测失败（按未接管处理）: $e");
      return false;
    } finally {
      for (final f in [vbsPath, markerPath]) {
        try {
          final file = File(f);
          if (await file.exists()) {
            await file.delete();
          }
        } catch (_) {}
      }
    }
  }

  Future<void> _applyDataPathFallback(File logFile) async {
    _systemProxyFallbackActive = false;
    var tail = await _tail(logFile, 200);
    var kind = classifyTunFailure(tail);
    var established = tunLooksEstablished(tail);
    final tunWanted = _config?.tun_enabled == true;

    if (tunWanted && kind == TunStartFailureKind.none && !established) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      tail = await _tail(logFile, 200);
      kind = classifyTunFailure(tail);
      established = tunLooksEstablished(tail);
    }

    // 提权启动（计划任务 / UAC）的内核日志抓不到，`tunLooksEstablished` 必然
    // 为 false。此时用「网卡真的建起来了吗」作为独立证据，避免把**正常工作**的
    // TUN 误判成失败并额外设上系统代理（真机实测：Mclash Meta Tunnel 明明 Up，
    // App 却回退系统代理）。
    if (tunWanted && !established && kind == TunStartFailureKind.none) {
      var probed = false;
      if (Platform.isMacOS) {
        probed = await _tunAutoRouteProbeMacos();
        if (probed) {
          desktopLog(
            "[mclash] 内核日志里没有 TUN 标记（日志级别限制），但 auto-route 已生效 → 判定 TUN 接管成功",
          );
        }
      } else if (_kernelViaTask || _uacKernelPid != null) {
        probed = await _tunAdapterProbe();
        if (probed) {
          desktopLog("[mclash] 提权内核日志不可见，但网卡已就绪 → 判定 TUN 接管成功");
        }
      }
      if (probed) {
        established = true;
      }
    }

    tunFailureKind = kind;
    final needsFallback =
        kind != TunStartFailureKind.none || (tunWanted && !established);
    if (!needsFallback) {
      return;
    }
    if (kind == TunStartFailureKind.none) {
      tunFailureKind = TunStartFailureKind.unknown;
    }
    desktopLog(
      "[mclash] TUN 未能接管数据通路（${tunFailureKind.name}）"
      "${established ? "" : "（日志里没有 TUN 就绪标记）"} → 改为兜底系统代理",
    );
    final port = _mixedPort;
    if (port <= 0) {
      desktopLog("[mclash] 兜底失败：拿不到混合端口");
      return;
    }
    try {
      final option = ProxyOption(
        InternetAddress.loopbackIPv4.address,
        port,
        const [],
      );
      final ok = await setSystemProxy(option);
      final readBack = ok ? await getSystemProxyEnable(option) : false;
      if (ok) {
        _systemProxyFallbackActive = true;
        desktopLog(
          "[mclash] TUN 不可用，已把系统代理指向 127.0.0.1:$port"
          "（读回校验: ${readBack ? "一致" : "不一致，请检查系统代理设置"}）",
        );
      } else {
        desktopLog("[mclash] TUN 不可用，且系统代理写入失败（用户将没有数据通路）");
      }
    } catch (e) {
      desktopLog("[mclash] TUN 兜底设系统代理失败: $e");
    }
  }

  @override
  Future<void> stop() async {
    if (_stopInFlight != null) {
      return _stopInFlight;
    }
    final fut = _stopInternal();
    _stopInFlight = fut;
    try {
      await fut;
    } finally {
      _stopInFlight = null;
    }
  }

  Future<bool> _tryAutoRecover(String why) async {
    if (!_wantConnected || _intentionalStop) {
      return false;
    }
    final cfg = _config;
    if (cfg == null) {
      return false;
    }
    if (_autoRecoveries >= kMaxAutoRecover) {
      desktopLog(
        "[mclash] $why —— 已连续自愈 $_autoRecoveries 次仍失败，停止重试并如实断开。",
      );
      desktopLog(
        "[mclash] 自愈已放弃（连续 $_autoRecoveries 次没能稳定运行超过 "
        "${kStableKernelUptime.inSeconds}s），避免无限重启内核；"
        "请检查订阅/内核日志后手动重连。",
      );
      return false;
    }
    _autoRecoveries++;
    final backoff = Duration(seconds: 2 * _autoRecoveries);
    desktopLog(
      "[mclash] $why —— 第 $_autoRecoveries 次自愈：${backoff.inSeconds}s 后重启内核…",
    );
    _setState(FlutterVpnServiceState.reasserting);
    await Future<void>.delayed(backoff);
    if (!_wantConnected || _intentionalStop) {
      return false;
    }
    try {
      final result = await start(const Duration(seconds: 30));
      if (result.type == VpnServiceWaitType.done) {
        desktopLog("[mclash] 自愈成功：内核已恢复（第 $_autoRecoveries 次）");
        return true;
      }
      desktopLog(
        "[mclash] 自愈失败：${result.err?.message ?? "未知原因"}",
      );
    } catch (e) {
      desktopLog("[mclash] 自愈异常: $e");
    }
    return false;
  }

  void _startKernelWatchdog() {
    _stopKernelWatchdog();
    _watchdogMisses = 0;
    _kernelWatchdog = Timer.periodic(kWatchdogInterval, (_) async {
      if (!_wantConnected || _intentionalStop || _proc == null) {
        return;
      }
      final cfg = _config;
      if (cfg == null || cfg.control_port <= 0) {
        return;
      }
      final ok = await _controlApiAlive(cfg);
      if (ok) {
        _watchdogMisses = 0;
        return;
      }
      _watchdogMisses++;
      desktopLog(
        "[mclash] 存活探测失败 $_watchdogMisses/$kWatchdogMaxMisses"
        "（控制端口 ${cfg.control_port}）",
      );
      if (_watchdogMisses < kWatchdogMaxMisses) {
        return;
      }
      _watchdogMisses = 0;
      final proc = _proc;
      _proc = null;
      if (proc != null) {
        try {
          await Process.run("taskkill", [
            "/PID",
            "${proc.pid}",
            "/T",
            "/F",
          ]);
        } catch (_) {
          try {
            proc.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
      }
      await _tryAutoRecover("内核控制接口连续 $kWatchdogMaxMisses 次无响应（假活）");
    });
  }

  void _stopKernelWatchdog() {
    _kernelWatchdog?.cancel();
    _kernelWatchdog = null;
    _watchdogMisses = 0;
  }

  Future<bool> _controlApiAlive(VpnServiceConfig cfg) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client
          .getUrl(
            Uri.parse("http://127.0.0.1:${cfg.control_port}/version"),
          )
          .timeout(const Duration(seconds: 3));
      if (cfg.secret.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, "Bearer ${cfg.secret}");
      }
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _stopInternal() async {
    _intentionalStop = true;
    _wantConnected = false;
    _autoRecoveries = 0;
    _teardownInProgress = true;
    _stopKernelWatchdog();
    _setState(FlutterVpnServiceState.disconnecting);
    try {
      final sw = Stopwatch()..start();
      // 1) 先杀内核 —— 用户点「断开」的体感就等于这一刻。
      //    mihomo 收到 SIGTERM 会自行拆 utun/路由，最多等 800ms，
      //    超时直接 SIGKILL，别让僵进程把断开拖到 1.5 秒以上。
      final proc = _proc;
      _proc = null;
      if (proc != null) {
        try {
          if (Platform.isWindows) {
            if (_kernelViaTask) {
              // 只结束计划任务，**绝不**额外 taskkill mihomo：
              // 杀掉内核会直接断连（用户明确要求不能杀）。
              await Process.run("schtasks", [
                "/end",
                "/tn",
                kKernelTaskName,
              ]).timeout(const Duration(seconds: 10));
            } else if (_uacKernelPid != null) {
              // 内核是提权进程，普通 taskkill 会被拒绝 → 用 VBS + wscript 提权杀（无窗口）
              // 停止内核时不需要观察者，直接用 UAC 提权 taskkill 即可
              try {
                final cfg = _config;
                if (cfg != null && cfg.work_dir.isNotEmpty) {
                  final vbsPath = p.join(cfg.work_dir, "kill_kernel.vbs");
                  final vbs = 'Set sh = CreateObject("Shell.Application")\r\n'
                      'sh.ShellExecute "taskkill", "/PID $_uacKernelPid /T /F", "", "runas", 0\r\n';
                  await File(vbsPath).writeAsString(vbs, flush: true);
                  await Process.run("wscript.exe", [vbsPath]);
                }
              } catch (_) {}
            } else {
              await Process.run("taskkill", ["/PID", "${proc.pid}", "/T", "/F"]);
            }
          } else {
            proc.kill(ProcessSignal.sigterm);
          }
        } catch (_) {}
        try {
          await proc.exitCode.timeout(const Duration(milliseconds: 800));
        } catch (_) {
          try {
            proc.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
      }
      _systemProxyFallbackActive = false;
      desktopLog("[perf] 断开：内核已停 ${sw.elapsedMilliseconds} ms");

      // 2) 系统代理 / TUN 收尾放后台。每个网络服务一条 networksetup，
      //    本机 7 个服务就要 3~5 秒，绝不能挡住「已断开」的体感。
      //    始终跑一次 cleanSystemProxy：TUN 模式虽不写系统代理，但上一轮
      //    非 TUN 会话可能留下归属记录，必须收干净（否则流量打到死端口）。
      //    若期间用户已重新连接，则跳过，避免把新会话刚设好的代理又关掉。
      unawaited(() async {
        final gen = ++_lifecycleGen;
        bool stillSame() =>
            gen == _lifecycleGen && _proc == null && !_wantConnected;
        try {
          if (!stillSame()) {
            desktopLog("[mclash] 断开后台清理跳过：期间已重新连接");
            return;
          }
          await _disableTunBeforeStop();
          // 拆 TUN 也要几百毫秒，期间用户可能又连上了——必须再确认一次。
          // 少了这道检查，就会出现「连上 → 旧清理把代理还原 → 断网 → 重连」的抖动。
          if (!stillSame()) {
            desktopLog("[mclash] 断开后台清理跳过：拆 TUN 期间已重新连接");
            return;
          }
          await cleanSystemProxy();
          desktopLog("[perf] 断开：后台清理完成 ${sw.elapsedMilliseconds} ms");
        } catch (e) {
          desktopLog("[mclash] 断开后台清理失败: $e");
        }
      }());
    } finally {
      _teardownInProgress = false;
      _setState(FlutterVpnServiceState.disconnected);
    }
  }

  Future<void> _disableTunBeforeStop() async {
    final cfg = _config;
    if (cfg == null || cfg.control_port <= 0) {
      return;
    }
    if (cfg.tun_enabled != true) {
      return;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client
          .patchUrl(
            Uri.parse(
              "http://127.0.0.1:${cfg.control_port}/configs",
            ),
          )
          .timeout(const Duration(milliseconds: 1200));
      if (cfg.secret.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, "Bearer ${cfg.secret}");
      }
      req.headers.contentType = ContentType.json;
      req.write('{"tun":{"enable":false}}');
      final resp = await req.close().timeout(
        const Duration(milliseconds: 1200),
      );
      await resp.drain<void>();
      if (resp.statusCode == 200 || resp.statusCode == 204) {
        tunTeardownRequests++;
      }
      desktopLog(
        "[mclash] 退出前已请求内核关闭 TUN（HTTP ${resp.statusCode}）",
      );
    } catch (e) {
      desktopLog("[mclash] 退出前关闭 TUN 失败（继续退出）: $e");
    } finally {
      client.close(force: true);
    }
  }

  Future<KernelConfigResult> _buildFinalConfig(VpnServiceConfig cfg) async {
    final sw = Stopwatch()..start();
    final result = await buildKernelConfigOffThread(cfg);
    sw.stop();
    desktopLog("[perf] 生成内核配置（后台 isolate）: ${sw.elapsedMilliseconds} ms");
    for (final note in result.notes) {
      desktopLog("[mclash] 内核配置: $note");
    }
    // 剔除坏节点这类事必须让用户看见（app 侧接到 Log.w）；desktopLog 只走 Log.i。
    emitKernelConfigWarnings(result.warnings);
    _mixedPort = result.mixedPort;
    return result;
  }

  Future<void> _ensureGeoData(String workDir) async {
    String support;
    try {
      support = await getApplicationSupportDir();
    } catch (_) {
      support = "";
    }
    final extra = <String>[
      if (cfg0AssetsDir.isNotEmpty) cfg0AssetsDir,
    ];
    _missingGeo = await installGeoData(
      workDir,
      supportDir: support,
      extraSourceDirs: extra,
    );
    if (_missingGeo.isNotEmpty) {
      desktopLog(
        "[mclash] geo data missing in -d dir: ${_missingGeo.join(", ")} "
        "(searched: ${geoSourceDirs(workDir, support, extraSourceDirs: extra).join(" | ")})",
      );
    }
  }

  Future<bool> _waitReady(
    int controlPort,
    String secret,
    int mixedPort,
    Duration timeout,
    Process proc,
  ) async {
    final deadline = DateTime.now().add(timeout);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      while (DateTime.now().isBefore(deadline)) {
        if (_proc != proc) {
          return false; 
        }
        var apiOk = controlPort == 0;
        if (controlPort > 0) {
          try {
            final req = await client
                .getUrl(Uri.parse("http://127.0.0.1:$controlPort/configs"))
                .timeout(const Duration(seconds: 2));
            if (secret.isNotEmpty) {
              req.headers.set(HttpHeaders.authorizationHeader, "Bearer $secret");
            }
            final resp = await req.close().timeout(const Duration(seconds: 2));
            await resp.drain<void>();
            apiOk = resp.statusCode == 200;
          } catch (_) {
            apiOk = false;
          }
        }
        if (apiOk && mixedPort > 0) {
          try {
            final s = await Socket.connect(
              InternetAddress.loopbackIPv4,
              mixedPort,
              timeout: const Duration(milliseconds: 600),
            );
            s.destroy();
            return true;
          } catch (_) {
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> _readErr(File errFile) async {
    try {
      if (await errFile.exists()) {
        final c = await errFile.readAsString();
        return c.trim();
      }
    } catch (_) {}
    return "";
  }

  /// 把内核失败时的原始错误（含 200 行日志尾巴）压成**用户看得懂的一句话**。
  ///
  /// 真机报障（Windows 0.0.6）：点连接弹出「提示」，内容是
  /// `configuration in progress" time=... level=info msg="Geodata Loader mode..."` ——
  /// 全是 INFO 行，真正的原因（比如 `parse config: proxy 285: invalid vless
  /// encryption value`）被埋在里面。用户看不懂、客服也没法定位。
  ///
  /// 规则：
  ///   1. 优先找 `level=fatal|error` 的 `msg="..."`（mihomo 就是这么报致命错误的）；
  ///   2. 找不到就退回第一条非空行（通常是 `kernel exited unexpectedly, code=1`）；
  ///   3. 最多 [maxLines] 行、[maxChars] 字符，并统一加一句"完整日志看哪里"。
  static String summarizeKernelFailure(
    String errText, {
    int maxLines = 3,
    int maxChars = 400,
  }) {
    final lines = errText
        .split("\n")
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) {
      return "内核启动失败（未拿到具体原因）。完整日志见「我的 → 日志」。";
    }
    final causes = <String>[];
    final fatalRe = RegExp(r'level=(fatal|error)');
    final msgRe = RegExp(r'msg="([^"]*)"');
    for (final line in lines) {
      if (!fatalRe.hasMatch(line)) {
        continue;
      }
      final m = msgRe.firstMatch(line);
      final text = (m?.group(1) ?? line).trim();
      if (text.isNotEmpty && !causes.contains(text)) {
        causes.add(text);
      }
      if (causes.length >= maxLines) {
        break;
      }
    }
    if (causes.isEmpty) {
      // 没有 fatal/error 级别的行：绝不把 INFO 日志当结论塞给用户 ——
      // 那是纯噪音（真机弹窗原样就是这种）。只找「像原因」的行。
      final causeRe = RegExp(
        r'(kernel exited unexpectedly|parse config error|panic:|\berror\b|\bfatal\b)',
        caseSensitive: false,
      );
      final infoRe = RegExp(r'level=info');
      for (final line in lines) {
        if (line.startsWith("---") || infoRe.hasMatch(line)) {
          continue;
        }
        if (causeRe.hasMatch(line)) {
          causes.add(line.length > maxChars ? line.substring(0, maxChars) : line);
          break;
        }
      }
    }
    if (causes.isEmpty) {
      return "内核启动失败（没能从日志里拿到明确原因）。"
          "完整日志见「我的 → 日志」（或安装目录下的 kernel_log.txt）。";
    }
    var body = causes.join("\n");
    if (body.length > maxChars) {
      body = "${body.substring(0, maxChars)}…";
    }
    return "$body\n\n完整日志见「我的 → 日志」（或安装目录下的 kernel_log.txt）。";
  }

  @visibleForTesting
  static bool tunLooksEstablished(String logText) {
    if (logText.isEmpty) {
      return false;
    }
    final lower = logText.toLowerCase();
    for (final marker in const [
      "tun started",
      "tun adapter listening at",
      "use tun name",
    ]) {
      if (lower.contains(marker)) {
        return true;
      }
    }
    return false;
  }

  /// 读日志文件末尾 [lines] 行；[from] 给定时**只读该偏移之后的内容**。
  ///
  /// 为什么要有 [from]：`kernel_log.txt` 是用 append 方式写的，跨越多天/多次启动。
  /// 不加偏移就会把**上一次甚至上周**的日志当成这次的失败原因弹给用户
  ///（真机报障：弹窗里全是 18:55 / 22:48 / 23:19 的历史 INFO 行）。
  static Future<String> _tail(File f, int lines, {int from = 0}) async {
    RandomAccessFile? raf;
    try {
      if (!await f.exists()) {
        return "";
      }
      const maxBytes = 256 * 1024;
      final length = await f.length();
      if (length <= 0) {
        return "";
      }
      final floor = from > 0 && from < length ? from : 0;
      var readFrom = length > maxBytes ? length - maxBytes : 0;
      if (floor > readFrom) {
        readFrom = floor;
      }
      raf = await f.open();
      await raf.setPosition(readFrom);
      final bytes = await raf.read(length - readFrom);
      var text = utf8.decode(bytes, allowMalformed: true);
      if (readFrom > 0) {
        final firstBreak = text.indexOf("\n");
        if (firstBreak >= 0) {
          text = text.substring(firstBreak + 1);
        }
      }
      final all = text.split("\n");
      final start = all.length > lines ? all.length - lines : 0;
      return all.sublist(start).join("\n");
    } catch (_) {
      return "";
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  @override
  Future<bool> setSystemProxy(ProxyOption option) async {
    if (Platform.isWindows) {
      return _setSystemProxyWindows(option);
    }
    if (Platform.isMacOS) {
      return _setSystemProxyMacos(option);
    }
    return true;
  }

  @override
  Future<bool> cleanSystemProxy() async {
    if (Platform.isWindows) {
      return _cleanSystemProxyWindows();
    }
    if (Platform.isMacOS) {
      return _cleanSystemProxyMacos();
    }
    return true;
  }

  @override
  Future<bool> getSystemProxyEnable(ProxyOption option) async {
    if (Platform.isWindows) {
      // ⚠️ 必须**同时**看 ProxyEnable，不能只比对 ProxyServer 字符串。
      // 只比字符串时，「别的程序只把开关关掉、地址值留着」这种改动会被判成
      // 「已生效」→ 看守永远不恢复、界面一直显示已连接，但流量其实不走代理了。
      // 真机报障就是这个：v2rayN 退出时把 ProxyEnable 置 0、ProxyServer 留着，
      // Mclash 40 多分钟一次都没发现。
      final enable = SystemProxySnapshot.valueText(
        await readSystemProxyRaw(value: "ProxyEnable"),
        "ProxyEnable",
      );
      if (!SystemProxySnapshot.isEnabledRaw(enable)) {
        return false;
      }
      final raw = await readSystemProxyRaw(value: "ProxyServer");
      return proxyServerValueMatches(
        SystemProxySnapshot.valueText(raw, "ProxyServer") ?? "",
        option.host,
        option.port,
      );
    }
    if (Platform.isMacOS) {
      // 并发检查 + 分批早退：串行逐个 `networksetup -getwebproxy` 在本机
      // （网络服务多、且别的代理软件频繁改设置时）一次要好几秒，而这是
      // **连接看守的周期任务**，会把"点断开/点连接"的执行队列拖住。
      final services = await _macNetworkServices();
      const perBatch = 8;
      for (var i = 0; i < services.length; i += perBatch) {
        final batch = services.sublist(
          i,
          i + perBatch > services.length ? services.length : i + perBatch,
        );
        final results = await Future.wait(
          batch.map((svc) => _macServiceProxyMatches(svc, option)),
        );
        if (results.contains(true)) {
          return true;
        }
      }
      return false;
    }
    return false;
  }

  static Future<_RegResult> _reg(List<String> args) async {
    try {
      final r = await Process.run("reg", args);
      return _RegResult(
        exitCode: r.exitCode,
        stdout: r.stdout.toString(),
        stderr: r.stderr.toString(),
      );
    } catch (err) {
      return _RegResult(exitCode: -1, stdout: "", stderr: "$err");
    }
  }

  static Future<String> readSystemProxyRaw({
    String value = "ProxyServer",
  }) async {
    if (windowsRegistryAvailable) {
      final text = queryRegistryValueAsRegText(value);
      return text ??
          "\r\nERROR: The system was unable to find the specified "
              "registry key or value.\r\n\r\n";
    }
    final r = await _reg([
      "query",
      _kInternetSettingsKey,
      "/v",
      value,
    ]);
    return r.exitCode == 0 ? r.stdout : r.stderr;
  }

  Future<bool> _setSystemProxyWindows(ProxyOption option) async {
    if (option.port <= 0) {
      desktopLog("[mclash] 拒绝设置无端口的系统代理（port=${option.port}）");
      return false;
    }
    if (_teardownInProgress) {
      desktopLog("[mclash] 忽略一次系统代理写入：正在断开");
      return false;
    }
    try {
      final server = "${option.host}:${option.port}";
      SystemProxyDiagnostics.noteProxyServer(option.host, option.port);

      await _captureSystemProxyOriginal();

      final bypassItems = <String>[];
      for (final d in option.bypassDomains) {
        final item = d.trim();
        if (item.isNotEmpty &&
            item != "<local>" &&
            !item.contains("::") &&
            !bypassItems.contains(item)) {
          bypassItems.add(item);
        }
      }
      final bypass = bypassItems.join(';');

      var perConnOk = false;
      if (usePerConnectionProxyWrite) {
        perConnOk = applySystemProxyForConnection(
          server: server,
          bypass: bypass,
        );
        SystemProxyDiagnostics.perConnectionApi = perConnOk;
        if (perConnOk) {
          PerConnectionDiagnostics.fallbackUsed = "official";
          desktopLog("[mclash] 官方 API 写「当前连接」成功（FlClash 同款流程）");
        }
      } else {
        SystemProxyDiagnostics.perConnectionApi = null;
      }

      _writeProxyRegistryString(kSystemProxyOwnerValueName, server);

      if (!perConnOk) {
        final wroteEnable = _writeProxyRegistryDword("ProxyEnable", 1);
        final wroteServer = _writeProxyRegistryString("ProxyServer", server);
        _writeProxyRegistryString("ProxyOverride", bypass);
        if (!wroteEnable || !wroteServer) {
          desktopLog("[mclash] 官方 API 失败且手动写注册表也失败");
          return false;
        }
        final targets = <String>[""];
        try {
          targets.addAll(enumerateRasConnections());
        } catch (_) {}
        var blobOk = true;
        for (final conn in targets) {
          final prev = readDefaultConnectionSettings(connection: conn);
          final prevCounter = (prev != null && prev.length >= 8)
              ? (prev[4] | (prev[5] << 8) | (prev[6] << 16) | (prev[7] << 24))
              : 0;
          final blob = buildDefaultConnectionSettingsBlob(
            flags: kProxyTypeDirect | kProxyTypeProxy,
            server: server,
            bypass: bypass,
            counter: prevCounter + 1,
          );
          final ok = writeDefaultConnectionSettings(blob, connection: conn);
          blobOk = blobOk && ok;
          if (conn.isEmpty) {
            _systemProxySnapshot.blobOverwritten = ok;
          }
        }
        PerConnectionDiagnostics.fallbackUsed = blobOk ? "blob" : "none";
        desktopLog(
          "[mclash] 官方 API 失败（GetLastError="
          "${PerConnectionDiagnostics.lastError} dwOptionError="
          "${PerConnectionDiagnostics.optionError}）→ 手动写注册表 + "
          "DefaultConnectionSettings（及 ${targets.length - 1} 个 RAS 连接）兜底: "
          "${blobOk ? "成功" : "失败"}",
        );
      }

      final swNotify = Stopwatch()..start();
      final notified = notifySystemProxyChanged();
      swNotify.stop();
      SystemProxyDiagnostics.internetSetOption = notified;
      desktopLog(
        "[mclash] 已广播 Internet 设置变更（SETTINGS_CHANGED+REFRESH）: $notified"
        "（用时 ${swNotify.elapsedMilliseconds} ms）",
      );
      final wm = broadcastInternetSettingsChangedAsync();
      if (!wm) {
        unawaited(broadcastInternetSettingsViaPowerShell());
        desktopLog("[mclash] WM_SETTINGCHANGE：FFI 失败，已改用 PowerShell 广播");
      }
      SystemProxyDiagnostics.wmSettingChange = wm;
      desktopLog("[mclash] 已发起 WM_SETTINGCHANGE(InternetSettings) 广播: $wm");

      final connServer = querySystemProxyForConnection();
      final connOn = connectionProxyEnabled();
      final registryOk = await _windowsProxyMatches(option);
      final blobNow = readDefaultConnectionSettings();
      final blobHasServer = defaultConnectionSettingsContains(blobNow, server);
      desktopLog(
        "[mclash] 读回：注册表=${registryOk ? "一致" : "不一致"} / "
        "DefaultConnectionSettings 含地址=${blobHasServer ? "是" : "否"
            }（官方 API 读回的 ProxyServer=${connServer.isEmpty ? "(空)" : connServer}、"
        "代理已启用=$connOn）",
      );
      if (!registryOk) {
        desktopLog(
          "[mclash] 系统代理写入后校验不一致（期望 $server），"
          "可能被其它代理软件覆盖",
        );
        return false;
      }
      if (usePerConnectionProxyWrite && !connOn) {
        desktopLog(
          "[mclash] ⚠️ 「当前连接」的代理未启用（界面会显示空白）："
          "官方 API 返回 ${SystemProxyDiagnostics.perConnectionApi}，读到 '$connServer'",
        );
      }
      _systemProxyApplied = true;
      _appliedProxyServer = server;
      return true;
    } catch (err) {
      SystemProxyDiagnostics.lastError = "$err";
      return false;
    }
  }

  Future<void> _captureSystemProxyOriginal() async {
    if (_systemProxySnapshot.captured) {
      return;
    }
    final snap = _systemProxySnapshot;
    snap.enableRaw = await readSystemProxyRaw(value: "ProxyEnable");
    snap.serverRaw = await readSystemProxyRaw(value: "ProxyServer");
    snap.overrideRaw = await readSystemProxyRaw(value: "ProxyOverride");
    snap.enableValue = SystemProxySnapshot.valueText(snap.enableRaw, "ProxyEnable");
    snap.serverValue = SystemProxySnapshot.valueText(snap.serverRaw, "ProxyServer");
    snap.overrideValue =
        SystemProxySnapshot.valueText(snap.overrideRaw, "ProxyOverride");
    snap.connFlags = queryConnectionFlagsForConnection();
    snap.connServer = querySystemProxyForConnection();
    snap.connBypass = querySystemProxyBypassForConnection();
    snap.connBlob = readDefaultConnectionSettings();
    snap.captured = true;
    desktopLog(
      "[mclash] 已记录用户原有代理配置：注册表 "
      "ProxyEnable=${snap.enableValue ?? "(无)"} "
      "ProxyServer=${snap.serverValue ?? "(无)"} "
      "ProxyOverride=${snap.overrideValue ?? "(无)"} "
      "/ 界面那份 flags=${snap.connFlags} server='${snap.connServer}'",
    );
    await _persistSystemProxySnapshot();
  }

  static const String kSystemProxySnapshotFile = "system_proxy_snapshot.json";

  Future<File?> _systemProxySnapshotFile() async {
    try {
      final base = await getApplicationSupportDir();
      if (base.isEmpty) {
        return null;
      }
      return File(p.join(base, kSystemProxySnapshotFile));
    } catch (_) {
      return null;
    }
  }

  /// 把「用户原有代理配置」落到磁盘。
  ///
  /// 之前只存在内存里：一旦进程卡死/被强杀（例如广播死锁后任务管理器结束进程），
  /// 下次启动时 `_cleanSystemProxyWindows()` 拿不到快照就**什么都不还原**，
  /// 于是系统代理会一直指向已经死掉的 `127.0.0.1:端口` —— 浏览器直接没网。
  Future<void> _persistSystemProxySnapshot() async {
    final snap = _systemProxySnapshot;
    if (!snap.captured) {
      return;
    }
    try {
      final f = await _systemProxySnapshotFile();
      if (f == null) {
        return;
      }
      final map = <String, dynamic>{
        "capturedAt": DateTime.now().toIso8601String(),
        "enableValue": snap.enableValue,
        "serverValue": snap.serverValue,
        "overrideValue": snap.overrideValue,
        "connFlags": snap.connFlags,
        "connServer": snap.connServer,
        "connBypass": snap.connBypass,
        "connBlob": snap.connBlob == null ? null : base64Encode(snap.connBlob!),
        "blobOverwritten": snap.blobOverwritten,
      };
      await f.writeAsString(jsonEncode(map), flush: true);
      desktopLog("[mclash] 已把代理原始配置写入磁盘快照（${f.path}）");
    } catch (err) {
      desktopLog("[mclash] 写入代理磁盘快照失败（忽略）：$err");
    }
  }

  /// 进程重启后从磁盘快照恢复「用户原有代理配置」。成功返回 true。
  Future<bool> _restoreSystemProxyFromDisk() async {
    final snap = _systemProxySnapshot;
    if (snap.captured) {
      return true;
    }
    try {
      final f = await _systemProxySnapshotFile();
      if (f == null || !await f.exists()) {
        return false;
      }
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map) {
        return false;
      }
      snap.enableValue = decoded["enableValue"]?.toString();
      snap.serverValue = decoded["serverValue"]?.toString();
      snap.overrideValue = decoded["overrideValue"]?.toString();
      final flags = decoded["connFlags"];
      snap.connFlags = flags is num ? flags.toInt() : null;
      snap.connServer = decoded["connServer"]?.toString() ?? "";
      snap.connBypass = decoded["connBypass"]?.toString() ?? "";
      final blob = decoded["connBlob"]?.toString();
      snap.connBlob = (blob == null || blob.isEmpty)
          ? null
          : base64Decode(blob);
      snap.blobOverwritten = decoded["blobOverwritten"] == true;
      snap.captured = true;
      desktopLog(
        "[mclash] 已从磁盘快照恢复用户原有代理配置"
        "（记录于 ${decoded["capturedAt"] ?? "未知时间"}）",
      );
      return true;
    } catch (err) {
      desktopLog("[mclash] 读取代理磁盘快照失败（忽略）：$err");
      return false;
    }
  }

  Future<void> _deleteSystemProxySnapshot() async {
    try {
      final f = await _systemProxySnapshotFile();
      if (f != null && await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }

  /// 确认系统代理是本程序设置的、但没有任何快照时使用：
  /// 直接恢复成「不使用代理」，绝不留一个指向死端口（127.0.0.1:xxx）的代理。
  void _forceSystemProxyDirect() {
    _writeProxyRegistryDword("ProxyEnable", 0);
    _deleteProxyRegistryValue("ProxyServer");
    _deleteProxyRegistryValue("ProxyOverride");
    var counter = 1;
    try {
      final prev = readDefaultConnectionSettings();
      if (prev != null && prev.length >= 8) {
        counter =
            (prev[4] | (prev[5] << 8) | (prev[6] << 16) | (prev[7] << 24)) + 1;
      }
    } catch (_) {}
    final ok = writeDefaultConnectionSettings(
      buildDefaultConnectionSettingsBlob(
        flags: kProxyTypeDirect,
        server: "",
        bypass: "",
        counter: counter,
      ),
    );
    desktopLog(
      "[mclash] 无快照兜底：系统代理已强制恢复为「不使用代理」"
      "（DefaultConnectionSettings 直连写入: $ok）",
    );
  }

  /// 清理完成后复位"快照已捕获"状态，让下一次连接**重新抓取**用户当前代理配置。
  ///
  /// 以前 `captured` 一旦置 true 就永不复位（清理时只删了磁盘快照），于是第二次连接
  /// 不再重新抓取 —— 断开时就会拿**过期快照**去还原注册表，把用户在两次会话之间
  /// 手动配的代理（或别的代理软件写的值）抹掉。
  void _resetSystemProxySnapshotState() {
    _systemProxySnapshot.captured = false;
    _appliedProxyServer = "";
  }

  Future<({bool owned, String reason})> _systemProxyOwnership() async {
    if (_systemProxyApplied) {
      // "我写过" ≠ "现在还是我的"：别的代理软件可能已经改掉了。
      // 值已经不是我们写的那个时，绝不能拿旧快照去还原（会抹掉别人的配置）。
      if (_appliedProxyServer.isNotEmpty) {
        final nowRaw = await readSystemProxyRaw(value: "ProxyServer");
        final nowServer =
            SystemProxySnapshot.valueText(nowRaw, "ProxyServer") ?? "";
        if (nowServer == _appliedProxyServer) {
          return (owned: true, reason: "本进程写入 $_appliedProxyServer 且值未被改动");
        }
        return (
          owned: false,
          reason: "本进程写过 $_appliedProxyServer，但当前 ProxyServer="
              "${nowServer.isEmpty ? "(空)" : nowServer} 已被别的程序改写 → 不还原用户快照",
        );
      }
      return (owned: true, reason: "本进程刚写入");
    }
    final markerRaw = await readSystemProxyRaw(
      value: kSystemProxyOwnerValueName,
    );
    final marker = SystemProxySnapshot.valueText(
      markerRaw,
      kSystemProxyOwnerValueName,
    );
    final enable = SystemProxySnapshot.valueText(
      await readSystemProxyRaw(value: "ProxyEnable"),
      "ProxyEnable",
    );
    // 严格判定（0x1 / 1 才算启用）：以前这里写 `enable.contains("0x1")`，
    // `0x10`、`0x100` 这类值会被误判成"系统代理已启用"，于是我们会去认领一个
    // 根本不属于我们的代理配置。统一沿用 SystemProxySnapshot.isEnabledRaw。
    if (!SystemProxySnapshot.isEnabledRaw(enable)) {
      return (
        owned: false,
        reason: "注册表 ProxyEnable 不是 1（系统里没有启用的代理）",
      );
    }
    final serverRaw = await readSystemProxyRaw(value: "ProxyServer");
    final server = SystemProxySnapshot.valueText(serverRaw, "ProxyServer");
    if (marker != null && marker.isNotEmpty) {
      if (server == marker) {
        return (owned: true, reason: "归属标记=$marker 一致");
      }
      return (
        owned: false,
        reason: "归属标记=$marker，但当前 ProxyServer=${server ?? "(空)"} —— 已被别的程序改写",
      );
    }
    final port = loopbackProxyPort(server);
    if (port == null) {
      return (
        owned: false,
        reason: "没有归属标记，且 ProxyServer=${server ?? "(空)"} 不是本机回环地址",
      );
    }
    if (await isLocalPortAlive(port)) {
      return (
        owned: false,
        reason: "没有归属标记，但 127.0.0.1:$port 仍有程序在监听"
            "（很可能是其它代理软件正在使用）→ 不碰",
      );
    }
    return (owned: true, reason: "无标记，但 127.0.0.1:$port 已无人监听（异常退出的残留）");
  }

  Future<bool> _cleanSystemProxyWindows() async {
    try {
      final own = await _systemProxyOwnership();
      if (!own.owned) {
        SystemProxyDiagnostics.lastCleanSkip = own.reason;
        desktopLog("[mclash] 清理系统代理已跳过（不是我们设置的）：${own.reason}");
        _systemProxyApplied = false;
        _resetSystemProxySnapshotState();
        return true;
      }
      SystemProxyDiagnostics.lastCleanSkip = "";
      desktopLog("[mclash] 清理系统代理：${own.reason}");

      final snap = _systemProxySnapshot;
      if (!snap.captured) {
        // 进程重启/上次被强杀：快照不在内存里，但磁盘上留了一份。
        await _restoreSystemProxyFromDisk();
      }
      if (snap.captured) {
        final rawEnable =
            snap.enableValue ?? SystemProxySnapshot.valueText(snap.enableRaw, "ProxyEnable");
        _writeProxyRegistryDword(
          "ProxyEnable",
          SystemProxySnapshot.isEnabledRaw(rawEnable) ? 1 : 0,
        );
        _restoreWindowsValueOrDelete(
          "ProxyServer",
          snap.serverValue ?? SystemProxySnapshot.valueText(snap.serverRaw, "ProxyServer"),
        );
        _restoreWindowsValueOrDelete(
          "ProxyOverride",
          snap.overrideValue ??
              SystemProxySnapshot.valueText(snap.overrideRaw, "ProxyOverride"),
        );
      } else {
        // 没有任何快照，但上面 `_systemProxyOwnership()` 已确认这份代理是我们写的：
        // 宁可恢复成「不使用代理」，也不能留一个指向死端口的代理（那会直接断网）。
        _forceSystemProxyDirect();
      }
      _deleteProxyRegistryValue(kSystemProxyOwnerValueName);

      if (snap.captured) {
        final hadOriginalBlob = snap.connBlob != null;
        if (snap.blobOverwritten || hadOriginalBlob) {
          final target = snap.connBlob ??
              buildDefaultConnectionSettingsBlob(
                flags: kProxyTypeDirect,
                server: "",
                bypass: "",
              );
          final ok = writeDefaultConnectionSettings(target);
          desktopLog(
            "[mclash] 清理：还原 DefaultConnectionSettings blob"
            "（写入前${hadOriginalBlob ? "有原值" : "不存在"}）: $ok",
          );
        } else {
          final flags = snap.connFlags ?? kProxyTypeDirect;
          final hadProxy =
              (flags & kProxyTypeProxy) != 0 && snap.connServer.trim().isNotEmpty;
          final restored = hadProxy
              ? restoreSystemProxyForConnection(
                  flags: flags,
                  server: snap.connServer,
                  bypass: snap.connBypass,
                )
              : clearSystemProxyForConnection();
          desktopLog(
            "[mclash] 清理：「当前连接」那份已还原"
            "（原本${hadProxy ? "配着 ${snap.connServer}" : "是直连"}）: $restored",
          );
        }
      } else {
        desktopLog(
          "[mclash] 清理：没有原始快照，「当前连接」那一份已按直连重置"
          "（见上面的无快照兜底）",
        );
      }

      final swNotify = Stopwatch()..start();
      notifySystemProxyChanged();
      swNotify.stop();
      if (!broadcastInternetSettingsChangedAsync()) {
        unawaited(broadcastInternetSettingsViaPowerShell());
      }
      await _deleteSystemProxySnapshot();
      _systemProxyApplied = false;
      _resetSystemProxySnapshotState();
      desktopLog(
        "[mclash] 已清理系统代理（注册表 + 界面读的那份 + 广播，"
        "InternetSetOption 用时 ${swNotify.elapsedMilliseconds} ms）",
      );
      return true;
    } catch (err) {
      SystemProxyDiagnostics.lastError = "$err";
      return false;
    }
  }

  static bool _writeProxyRegistryString(String name, String value) {
    try {
      if (writeRegistryString(name, value)) {
        return true;
      }
    } catch (err) {
      desktopLog("[mclash] FFI 写注册表 $name 异常，改用 reg.exe：$err");
    }
    return _regFallbackSync([
      "add",
      _kInternetSettingsKey,
      "/v",
      name,
      "/t",
      "REG_SZ",
      "/d",
      value,
      "/f",
    ]);
  }

  static bool _writeProxyRegistryDword(String name, int value) {
    try {
      if (writeRegistryDword(name, value)) {
        return true;
      }
    } catch (err) {
      desktopLog("[mclash] FFI 写注册表 $name 异常，改用 reg.exe：$err");
    }
    return _regFallbackSync([
      "add",
      _kInternetSettingsKey,
      "/v",
      name,
      "/t",
      "REG_DWORD",
      "/d",
      "$value",
      "/f",
    ]);
  }

  static bool _deleteProxyRegistryValue(String name) {
    try {
      if (deleteRegistryValue(name)) {
        return true;
      }
    } catch (err) {
      desktopLog("[mclash] FFI 删注册表值 $name 异常，改用 reg.exe：$err");
    }
    return _regFallbackSync([
      "delete",
      _kInternetSettingsKey,
      "/v",
      name,
      "/f",
    ]);
  }

  static bool _regFallbackSync(List<String> args) {
    try {
      return Process.runSync("reg", args).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  void _restoreWindowsValueOrDelete(String name, String? value) {
    if (value != null) {
      _writeProxyRegistryString(name, value);
      return;
    }
    _deleteProxyRegistryValue(name);
  }

  Future<List<String>> _macNetworkServices() async {
    final r = await Process.run("networksetup", ["-listallnetworkservices"]);
    if (r.exitCode != 0) {
      return const [];
    }
    return [
      for (final line in r.stdout.toString().split("\n"))
        if (line.trim().isNotEmpty &&
            !line.startsWith("An asterisk") &&
            !line.startsWith("*"))
          line.trim(),
    ];
  }

  static Future<bool> _macServiceProxyMatches(
    String svc,
    ProxyOption option,
  ) async {
    try {
      final r = await Process.run("networksetup", ["-getwebproxy", svc]);
      final out = r.stdout.toString();
      if (!out.contains("Enabled: Yes")) {
        return false;
      }
      final pm = RegExp(r"Port:\s*(\d+)").firstMatch(out);
      final port = int.tryParse(pm?.group(1) ?? "");
      return out.contains("Server: ${option.host}") && port == option.port;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _windowsProxyMatches(ProxyOption option) async {
    try {
      String lastServer = "";
      for (var attempt = 0; attempt < 3; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        final en = queryRegistryValueAsRegText("ProxyEnable");
        if (en == null || !en.contains(RegExp(r"0x1\b"))) {
          continue;
        }
        final sv = queryRegistryValueAsRegText("ProxyServer");
        lastServer = sv ?? "(不存在)";
        if (sv != null &&
            proxyServerValueMatches(sv, option.host, option.port)) {
          return true;
        }
      }
      desktopLog(
        "[mclash] 系统代理读回校验未通过（期望 ${option.host}:${option.port}），"
        "注册表实际内容：${lastServer.replaceAll("\n", " | ").trim()}",
      );
      return false;
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  static bool proxyServerValueMatches(String raw, String host, int port) {
    if (port <= 0) {
      return false;
    }
    final wanted = "${host.toLowerCase()}:$port";
    for (final entry in raw.split(RegExp(r"[\s;\r\n]+"))) {
      if (entry.isEmpty) {
        continue;
      }
      final eq = entry.indexOf("=");
      final value = (eq >= 0 ? entry.substring(eq + 1) : entry).toLowerCase();
      if (value == wanted) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _setSystemProxyMacos(ProxyOption option) async {
    if (option.port <= 0) {
      desktopLog("[mclash] 拒绝设置无端口的系统代理（port=${option.port}）");
      return false;
    }
    final bypass = [
      "localhost",
      "127.0.0.1",
      "10.0.0.0/8",
      "172.16.0.0/12",
      "192.168.0.0/16",
      "*.local",
      ...option.bypassDomains,
    ];
    try {
      var anyOk = false;
      final failed = <String>[];
      final applied = <String>[];
      final services = await _macNetworkServices();
      // ⚠️ 必须并发写：每个服务要跑 3~4 条 networksetup（写入 web/secureweb、
      // bypass、再读回校验），本机网络服务多的时候串行要 **2 秒以上**，
      // 用户点「连接」会明显感觉卡顿（"点了半天没反应"）。这里按批并发，
      // 每批 8 个服务，既快又不会一瞬间 fork 出上百个进程。
      const perBatch = 8;
      for (var i = 0; i < services.length; i += perBatch) {
        final batch = services.sublist(
          i,
          i + perBatch > services.length ? services.length : i + perBatch,
        );
        final results = await Future.wait(
          batch.map((svc) => _macSetOneService(svc, option, bypass)),
        );
        for (var j = 0; j < batch.length; j++) {
          if (results[j]) {
            anyOk = true;
            applied.add(batch[j]);
          } else {
            failed.add(batch[j]);
          }
        }
      }
      // 记录归属：退出时只清这些服务、且只在值仍是我们的时才清。
      _macAppliedServices
        ..clear()
        ..addAll(applied);
      _macAppliedHost = option.host;
      _macAppliedPort = option.port;
      unawaited(_persistMacProxyOwnership());
      if (!anyOk && failed.isNotEmpty) {
        desktopLog(
          "[mclash] 普通权限设置系统代理失败（${failed.take(3).join(", ")}…），"
          "改用系统授权重试",
        );
        anyOk = await _macSetByAdmin(failed, option);
      }
      _systemProxyApplied = anyOk;
      if (!anyOk) {
        desktopLog("[mclash] 系统代理设置失败：请检查是否允许修改网络设置");
      }
      return anyOk;
    } catch (e) {
      desktopLog("[mclash] 设置系统代理异常: $e");
      return false;
    }
  }

  Future<bool> _macSetOneService(
    String svc,
    ProxyOption option,
    List<String> bypass,
  ) async {
    // 写入之前先拍快照（每个服务只拍一次，保活 reassert 不覆盖）：
    // 断开时要还原成用户原来的样子，而不是一律关掉。
    if (!_macOriginal.containsKey(svc)) {
      final snap = await _macReadProxyState(svc);
      if (snap != null) {
        _macOriginal[svc] = snap;
      }
    }
    Future<void> run(List<String> args) async {
      final r = await Process.run("networksetup", args);
      if (r.exitCode != 0) {
        desktopLog(
          "[mclash] networksetup ${args.first} $svc 失败(${r.exitCode}): "
          "${r.stderr.toString().trim()}",
        );
      }
    }

    await run(["-setwebproxy", svc, option.host, "${option.port}"]);
    await run(["-setsecurewebproxy", svc, option.host, "${option.port}"]);
    await run(["-setproxybypassdomains", svc, ...bypass]);
    return _macServiceProxyMatches(svc, option);
  }

  Future<bool> _macSetByAdmin(List<String> services, ProxyOption option) async {
    final cmds = <String>[];
    for (final svc in services) {
      final s = svc.replaceAll('"', r'\"');
      cmds.add('networksetup -setwebproxy "$s" ${option.host} ${option.port}');
      cmds.add(
        'networksetup -setsecurewebproxy "$s" ${option.host} ${option.port}',
      );
    }
    final script =
        'do shell script "${cmds.join("; ")}" with administrator privileges';
    try {
      final r = await Process.run("osascript", ["-e", script]);
      if (r.exitCode != 0) {
        desktopLog("[mclash] 授权设置系统代理失败: ${r.stderr.toString().trim()}");
        return false;
      }
      var ok = false;
      for (final svc in services) {
        if (await _macServiceProxyMatches(svc, option)) {
          ok = true;
          break;
        }
      }
      return ok;
    } catch (e) {
      desktopLog("[mclash] 授权设置系统代理异常: $e");
      return false;
    }
  }

  /// macOS：我们**改过**哪些网络服务、写成了什么值。
  ///
  /// 为什么必须有它（真机现场）：旧实现 `_cleanSystemProxyMacos()` 对
  /// `networksetup -listallnetworkservices` 里的**所有**服务无条件关代理——
  /// 本机有 26 个服务，其中还有别的代理软件（如 MoneyFly/Clash 系）留下的伪服务。
  /// 结果：**启动/退出 Mclash 就会把别人的系统代理一起关掉**（现场 Wi-Fi 代理指向
  /// 127.0.0.1:2080 是另一个客户端设的，一启动 Mclash 就没了）。
  /// Windows 侧早就有归属判定 + 快照，macOS 侧一直缺 —— 这里补齐：
  /// 只清理"确实是我们写过的那些服务"，且**只在该服务当前值仍是我们写的值**时才关。
  final Set<String> _macAppliedServices = <String>{};
  String _macAppliedHost = "";
  int _macAppliedPort = 0;

  /// 每个网络服务在**我们第一次写入之前**的原始代理状态。
  ///
  /// 只记「我改过哪些服务」是不够的：别的代理软件（或用户手动）原本设的代理，
  /// 在我们断开后应当**原样回来**，而不是被一律关掉。这正是「系统代理被争抢」
  /// 的典型表现 —— 关掉 Mclash 之后，另一个软件的代理也跟着没了 / 直接断网。
  /// 结构：service → {web_enabled, web_server, web_port, secureweb_*}。
  final Map<String, Map<String, String>> _macOriginal =
      <String, Map<String, String>>{};

  static const String kMacProxyOwnershipFile = "macos_proxy_ownership.json";

  Future<File?> _macProxyOwnershipFile() async {
    try {
      final base = await getApplicationSupportDir();
      if (base.isEmpty) {
        return null;
      }
      return File(p.join(base, kMacProxyOwnershipFile));
    } catch (_) {
      return null;
    }
  }

  Future<void> _persistMacProxyOwnership() async {
    try {
      final f = await _macProxyOwnershipFile();
      if (f == null) {
        return;
      }
      await f.writeAsString(
        jsonEncode({
          "services": _macAppliedServices.toList(),
          "host": _macAppliedHost,
          "port": _macAppliedPort,
          // 连原始快照一起落盘：被强杀后下次启动才能把用户原来的代理还回去，
          // 而不是只能一律关掉。
          "original": _macOriginal,
          "at": DateTime.now().toIso8601String(),
        }),
        flush: true,
      );
    } catch (e) {
      desktopLog("[mclash] 写 macOS 代理归属快照失败（忽略）: $e");
    }
  }

  /// 读回上次运行留下的归属快照（被强杀时内存丢了，磁盘还在）。
  Future<void> _loadMacProxyOwnership() async {
    if (_macAppliedServices.isNotEmpty) {
      return;
    }
    try {
      final f = await _macProxyOwnershipFile();
      if (f == null || !await f.exists()) {
        return;
      }
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map) {
        return;
      }
      final list = decoded["services"];
      if (list is List) {
        _macAppliedServices.addAll(list.map((e) => e.toString()));
      }
      _macAppliedHost = (decoded["host"] ?? "").toString();
      _macAppliedPort = (decoded["port"] as num?)?.toInt() ?? 0;
      final orig = decoded["original"];
      if (orig is Map) {
        orig.forEach((k, v) {
          if (v is Map) {
            _macOriginal[k.toString()] = v.map(
              (ik, iv) => MapEntry(ik.toString(), iv.toString()),
            );
          }
        });
      }
    } catch (_) {}
  }

  /// 读一个网络服务的 web / secure web 代理现状。
  /// 返回 null 表示读不到（那就退化成"断开时一律关掉"的旧行为）。
  Future<Map<String, String>?> _macReadProxyState(String svc) async {
    try {
      final out = <String, String>{};
      for (final kind in ["web", "secureweb"]) {
        final r = await Process.run("networksetup", ["-get${kind}proxy", svc]);
        if (r.exitCode != 0) {
          continue;
        }
        bool? enabled;
        var server = "";
        var port = "";
        for (final line in r.stdout.toString().split("\n")) {
          final i = line.indexOf(":");
          if (i < 0) {
            continue;
          }
          final k = line.substring(0, i).trim().toLowerCase();
          final v = line.substring(i + 1).trim();
          if (k == "enabled") {
            final lv = v.toLowerCase();
            if (lv == "yes") enabled = true;
            if (lv == "no") enabled = false;
          } else if (k == "server") {
            server = v;
          } else if (k == "port") {
            port = v;
          }
        }
        if (enabled == null) {
          continue;
        }
        out["${kind}_enabled"] = enabled ? "1" : "0";
        out["${kind}_server"] = server;
        out["${kind}_port"] = port;
      }
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  /// 把一个服务还原成快照里的状态（可能是"开着且指向别的软件"）。
  Future<void> _macRestoreService(String svc, Map<String, String> orig) async {
    for (final kind in ["web", "secureweb"]) {
      final enabled = orig["${kind}_enabled"];
      if (enabled == null) {
        continue;
      }
      final setName = kind == "web" ? "-setwebproxy" : "-setsecurewebproxy";
      final setState = kind == "web"
          ? "-setwebproxystate"
          : "-setsecurewebproxystate";
      if (enabled == "1") {
        final server = orig["${kind}_server"] ?? "";
        final port = orig["${kind}_port"] ?? "0";
        if (server.isNotEmpty && port != "0") {
          await Process.run("networksetup", [setName, svc, server, port]);
        }
        await Process.run("networksetup", [setState, svc, "on"]);
      } else {
        await Process.run("networksetup", [setState, svc, "off"]);
      }
    }
  }

  /// 只关"我们写的那份"代理；别人的代理一律不碰（并如实记账为什么跳过）。
  Future<bool> _cleanSystemProxyMacos() async {
    try {
      await _loadMacProxyOwnership();
      final services = _macAppliedServices.toList();
      if (services.isEmpty) {
        desktopLog(
          "[mclash] macOS 系统代理：没有本程序的归属记录 → 不清理任何服务"
          "（避免误关其它代理软件设置的代理）",
        );
        _systemProxyApplied = false;
        return true;
      }
      final owner = ProxyOption(_macAppliedHost, _macAppliedPort, const []);
      var cleaned = 0;
      var restored = 0;
      var skipped = 0;
      // 并发执行：本机 26 个服务 × 2 条 networksetup 串行要 3~5 秒，
      // 用户会以为"退出卡住"从而去强杀进程（那样反而把内核留成孤儿）。
      await Future.wait([
        for (final svc in services)
          () async {
            // 归属判定：只有当前值仍是我们写的 host:port 才动。
            // 已被别人改走 → 说明有其它代理软件接管了，绝不碰它的设置。
            if (_macAppliedPort > 0 &&
                !await _macServiceProxyMatches(svc, owner)) {
              skipped++;
              return;
            }
            final orig = _macOriginal[svc];
            if (orig != null) {
              // 有快照就还原成用户原来的配置：可能是「开着，指向别的软件」，
              // 也可能本来就是关的。只按"关掉"处理会连带毁掉别人的代理。
              await _macRestoreService(svc, orig);
              restored++;
              return;
            }
            await Process.run("networksetup", [
              "-setwebproxystate",
              svc,
              "off",
            ]);
            await Process.run("networksetup", [
              "-setsecurewebproxystate",
              svc,
              "off",
            ]);
            cleaned++;
          }(),
      ]);
      if (skipped > 0) {
        desktopLog(
          "[mclash] macOS 系统代理：跳过 $skipped 个服务（当前值不是本程序写的）",
        );
      }
      desktopLog(
        "[mclash] macOS 系统代理：还原原始配置 $restored 个服务，"
        "无快照直接关闭 $cleaned 个服务",
      );
      _macAppliedServices.clear();
      _macOriginal.clear();
      _systemProxyApplied = false;
      try {
        final f = await _macProxyOwnershipFile();
        if (f != null && await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<VpnServiceResultError?> installService() async => null;

  @override
  Future<VpnServiceResultError?> uninstallService() async => null;

  @override
  Future<void> setAlwaysOn(bool enable) async {}

  @override
  Future<bool> isRunAsAdmin() async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final r = await Process.run("net", ["session"]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static final Set<String> _firewallRulesAdded = {};

  @override
  Future<bool> firewallAddApp(String path, String name) async {
    if (!Platform.isWindows || path.isEmpty) {
      return false;
    }
    final cacheKey = "app|$name|$path";
    if (_firewallRulesAdded.contains(cacheKey)) {
      return true;
    }
    try {
      final r = await Process.run("netsh", [
        "advfirewall", "firewall", "add", "rule",
        "name=Mclash - $name", "dir=in", "action=allow",
        "program=$path", "enable=yes",
      ]);
      final ok = r.exitCode == 0;
      if (ok) {
        _firewallRulesAdded.add(cacheKey);
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> firewallAddPorts(List<int> ports, String name) async {
    if (!Platform.isWindows || ports.isEmpty) {
      return false;
    }
    var ok = true;
    for (final port in ports) {
      final cacheKey = "port|$name|$port";
      if (_firewallRulesAdded.contains(cacheKey)) {
        continue;
      }
      try {
        final r = await Process.run("netsh", [
          "advfirewall", "firewall", "add", "rule",
          "name=Mclash - $name - $port", "dir=in", "action=allow",
          "protocol=TCP", "localport=$port", "enable=yes",
        ]);
        ok = ok && r.exitCode == 0;
        if (r.exitCode == 0) {
          _firewallRulesAdded.add(cacheKey);
        }
      } catch (_) {
        ok = false;
      }
    }
    return ok;
  }

  @override
  Future<bool> autoStartCreate(
    String name,
    String path, {
    String? processArgs,
    bool runElevated = false,
  }) async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final args = (processArgs == null || processArgs.isEmpty)
          ? ""
          : " $processArgs";
      final r = await Process.run("schtasks", [
        "/Create", "/TN", name, "/TR", '"$path"$args',
        "/SC", "ONLOGON", "/RL",
        runElevated ? "HIGHEST" : "LIMITED", "/F",
      ]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> autoStartDelete(String name) async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final r = await Process.run("schtasks", ["/Delete", "/TN", name, "/F"]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> autoStartIsActive(String name) async {
    if (!Platform.isWindows) {
      return false;
    }
    try {
      final r = await Process.run("schtasks", ["/Query", "/TN", name]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isServiceAuthorized(String path) async => true;

  @override
  Future<VpnServiceResultError?> authorizeService(
    String path,
    String password,
  ) async =>
      null;

  @override
  Future<Directory?> getAppGroupDirectory(String groupId) async =>
      Directory(await getApplicationSupportDir());

  @override
  Future<String> getSystemVersion() async => Platform.operatingSystemVersion;

  @override
  Future<String?> setExcludeFromRecents(bool exclude) async => null;

  @override
  Future<void> hideDockIcon(bool hide) async {}

  @override
  Future<String> getABIs() async => "";

  @override
  Future<String> clashiApiConnections(bool all) async {
    final cfg = _config;
    if (cfg == null || cfg.control_port == 0) {
      return "";
    }
    return _clashGet(cfg, "/connections").then((v) => v).catchError((_) => "");
  }

  @override
  Future<String> clashiApiTraffic() async {
    final cfg = _config;
    if (cfg == null || cfg.control_port == 0) {
      return "";
    }
    return _clashGet(cfg, "/traffic").then((v) => v).catchError((_) => "");
  }

  Future<String> _clashGet(VpnServiceConfig cfg, String path) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
        Uri.parse("http://127.0.0.1:${cfg.control_port}$path"),
      );
      if (cfg.secret.isNotEmpty) {
        req.headers.set(
          HttpHeaders.authorizationHeader,
          "Bearer ${cfg.secret}",
        );
      }
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      return body;
    } finally {
      client.close(force: true);
    }
  }

  static bool _staleKernelScanDone = false;

  static Future<List<int>> killStaleKernels({
    bool includeOwn = false,
    bool force = false,
  }) async {
    if (Platform.isWindows && _staleKernelScanDone && !force) {
      return const [];
    }
    final killed = <int>[];
    try {
      final kernel = await resolveKernelPath();
      if (Platform.isWindows) {
        final platform = VpnServicePlatform.instance;
        final keepPid = platform is DesktopVpnServiceImpl
            ? (platform._proc?.pid ?? 0)
            : 0;
        final script = r"""
$mine = '__KERNEL__'
$keep = __KEEP_PID__
$onlyOrphan = __ONLY_ORPHAN__
$targets = @(Get-Process -Name mihomo -ErrorAction SilentlyContinue)
foreach ($p in $targets) {
  if ($keep -ne 0 -and $p.Id -eq $keep) { continue }
  $exe = $p.Path
  if ($mine -ne '' -and $exe -and ($exe.ToLower() -ne $mine.ToLower())) { continue }
  if ($onlyOrphan) {
    $ppid = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction SilentlyContinue).ParentProcessId
    if ($ppid -and (Get-Process -Id $ppid -ErrorAction SilentlyContinue)) { continue }
  }
  try { Stop-Process -Id $p.Id -Force; Write-Output $p.Id } catch {}
}
"""
            .replaceFirst('__KERNEL__', (kernel ?? '').replaceAll("'", "''"))
            .replaceFirst('__KEEP_PID__', '$keepPid')
            .replaceFirst('__ONLY_ORPHAN__', includeOwn ? r'$false' : r'$true');
        final r = await Process.run("powershell", [
          "-NoProfile",
          "-WindowStyle",
          "Hidden",
          "-ExecutionPolicy",
          "Bypass",
          "-Command",
          script,
        ]);
        _staleKernelScanDone = true;
        for (final line in r.stdout.toString().split("\n")) {
          final pid = int.tryParse(line.trim());
          if (pid != null) {
            killed.add(pid);
          }
        }
        return killed;
      }

      final want = kernel == null ? "" : File(kernel).absolute.path;
      if (want.isEmpty) {
        return killed;
      }
      final r = await Process.run("pgrep", ["-x", "mihomo"]);
      if (r.exitCode != 0) {
        return killed;
      }
      for (final line in r.stdout.toString().split("\n")) {
        final pid = int.tryParse(line.trim());
        if (pid == null) {
          continue;
        }
        try {
          final ps = await Process.run("ps", [
            "-o",
            "ppid=,command=",
            "-p",
            "$pid",
          ]);
          final out = ps.stdout.toString().trim();
          // ⚠️ 不能拿"第一个空格分隔的 token"当可执行路径：安装路径/家目录里
          // **只要有空格就永远失配**（`/Applications/My App.app/...`），
          // 于是残留内核清不掉，用户还会看到端口被占用后静默换端口。
          // 改成：剥掉 ppid 后，用「命令行里包含我们的内核绝对路径」判定。
          final firstSpace = out.indexOf(RegExp(r"\s"));
          if (firstSpace <= 0) {
            continue;
          }
          final ppid = int.tryParse(out.substring(0, firstSpace).trim());
          if (ppid != 1) {
            continue; // 只清孤儿（父进程已经不在了）
          }
          final command = out.substring(firstSpace).trim();
          if (!command.contains(want)) {
            continue;
          }
          Process.killPid(pid, ProcessSignal.sigkill);
          killed.add(pid);
        } catch (_) {}
      }
    } catch (_) {}
    return killed;
  }
}

@visibleForTesting
bool notifySystemProxyChangedForTest() => notifySystemProxyChanged();

class _RegResult {
  _RegResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}
