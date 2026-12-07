
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:protocol_handler/protocol_handler.dart';
import 'package:mclash/app/modules/profile_manager.dart';
import 'package:mclash/mf/mclash_account_service.dart';
import 'package:mclash/app/utils/http_utils.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/move_to_background_utils.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/mf/mclash_api.dart';
import 'package:mclash/mf/mclash_heartbeat_service.dart';
import 'package:mclash/mf/mclash_nodes_store.dart';
import 'package:mclash/mf/mclash_subscription_service.dart';
import 'package:mclash/screens/main_tab_shell.dart';
import 'package:mclash/screens/mclash_login_screen.dart';
import 'package:mclash/screens/theme_define.dart';

enum MclashGateStage {

  loading,

  login,

  preparing,

  prepareFailed,

  main,
}

MclashGateStage stageFor(
  bool? loggedIn, {
  bool preparing = false,
  bool prepareFailed = false,
  bool validating = false,
}) {
  if (loggedIn == null) {
    return MclashGateStage.loading;
  }
  if (!loggedIn) {
    return MclashGateStage.login;
  }
  // 启动时先验证会话（旧 token 过期/被服务端作废）：验证期间不要进主界面，
  // 否则会先闪一下「账号信息读取失败」的破页面再被迫退登录。
  if (validating) {
    return MclashGateStage.preparing;
  }
  if (prepareFailed) {
    return MclashGateStage.prepareFailed;
  }
  if (preparing) {
    return MclashGateStage.preparing;
  }
  return MclashGateStage.main;
}

class MclashGate extends StatefulWidget {
  const MclashGate({super.key, this.launchUrl = ""});

  final String launchUrl;

  @override
  State<MclashGate> createState() => _MclashGateState();
}

class _MclashGateState extends State<MclashGate> with WidgetsBindingObserver {

  bool? _loggedIn;

  /// 启动时正在验证会话是否仍然有效（旧 token 可能已在服务端失效）。
  bool _validating = false;

  bool _preparing = false;
  bool _prepareFailed = false;
  String _prepareError = "";

  static const int _prepareAttempts = 3;

  static const Duration _resumeSyncMinGap = Duration(minutes: 30);

  String _initialUrl = "";

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CBoardClient.sessionChanges.addListener(_onSessionChanged);
    _restore();
    unawaited(_loadInitialDeepLink());
  }

  Future<void> _loadInitialDeepLink() async {
    if (!PlatformUtils.isMobile()) {
      return;
    }
    try {
      final url = await protocolHandler.getInitialUrl();
      if (!mounted || url == null || url.isEmpty) {
        return;
      }
      // 深链接常常整个带着订阅地址（`?url=<编码后的订阅链接>`，里面有 token），
      // 直接落盘到 app.log 就等于把账号写进日志。
      Log.i("MclashGate: 冷启动深链接 ${HttpUtils.redact(url)}");
      setState(() => _initialUrl = url);
    } catch (e) {
      Log.w("MclashGate: 读取冷启动深链接失败（忽略）$e");
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      MclashSubscriptionService.syncIfStale(_resumeSyncMinGap);
      if (_loggedIn == true) {
        MclashHeartbeatService.instance.start();
        unawaited(MclashAccountService.instance.refreshIfStale());
      }
    } else if (state == AppLifecycleState.paused) {
      MclashHeartbeatService.instance.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    CBoardClient.sessionChanges.removeListener(_onSessionChanged);
    super.dispose();
  }

  void _onSessionChanged() {
    final now = CBoardClient.sessionChanges.value;
    if (!mounted || _loggedIn == now) {
      return;
    }
    setState(() => _loggedIn = now);
    if (!now) {
      // 先作废进行中的订阅同步，再清账号订阅档：否则旧同步会在登出后继续
      // addRemote/update/setCurrent/applyToRunningKernel，把刚清掉的账号订阅
      // 又「复活」回来。
      MclashSubscriptionService.cancelInflight();
      MclashHeartbeatService.instance.stop();
      MclashSubscriptionService.purgeAccountProfiles();
    } else {
      _onLoggedIn(forceSync: true);
      unawaited(_prepareAfterLogin());
    }
  }

  Future<void> _prepareAfterLogin() async {
    // 这次准备属于哪个登录会话：退出登录/换账号之后，旧的准备循环必须立刻
    // 放弃，否则它会把旧账号的同步结果（甚至「失败」）写到新账号的准备状态上。
    final generation = MclashApi.client.sessionGeneration;
    bool stale() =>
        !mounted || generation != MclashApi.client.sessionGeneration;

    if (mounted) {
      setState(() {
        _preparing = true;
        _prepareFailed = false;
        _prepareError = "";
      });
    }

    for (var i = 1; i <= _prepareAttempts; i++) {
      if (stale()) {
        Log.i("MclashGate: 登录会话已变化，放弃本次登录准备");
        return;
      }
      MclashSubSyncResult? result;
      try {
        result = await MclashSubscriptionService.sync();
      } catch (e) {
        Log.w("MclashGate: 登录后同步订阅异常 $e");
      }
      if (stale()) {
        Log.i("MclashGate: 登录会话已变化，放弃本次登录准备");
        return;
      }
      final status = result?.status;
      if (status == MclashSubSyncStatus.ok ||
          status == MclashSubSyncStatus.noSubscription) {
        if (!mounted) return;
        setState(() {
          _preparing = false;
          _prepareFailed = false;
        });
        return;
      }
      Log.w(
        "MclashGate: 登录后拉取配置失败（第 $i/$_prepareAttempts 次）"
        "${result?.message.isEmpty == false ? "：${result!.message}" : ""}",
      );
      if (i < _prepareAttempts) {
        await Future<void>.delayed(Duration(seconds: 2 * i));
      } else {
        if (!mounted) return;
        setState(() {
          _preparing = false;
          _prepareFailed = true;
          _prepareError = result?.message ?? "";
        });
      }
    }
  }

  Future<void> _restore() async {
    final ok = await MclashApi.restore();
    if (!mounted) {
      return;
    }
    if (!ok) {
      setState(() => _loggedIn = false);
      return;
    }
    // 有本地会话，但 token 可能已过期/被作废（重装后沿用旧数据时最常见）。
    // 先走一次账号刷新：401 会触发本地退登 + 切回登录页；网络不通则保留
    // 会话继续用缓存，最多等 5 秒，避免拖慢启动。
    setState(() {
      _loggedIn = true;
      _validating = true;
    });
    try {
      await MclashAccountService.instance
          .refresh()
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
    if (!mounted) {
      return;
    }
    final stillLoggedIn = MclashApi.isLoggedIn;
    setState(() {
      _validating = false;
      _loggedIn = stillLoggedIn;
    });
    if (stillLoggedIn) {
      _onLoggedIn(forceSync: false);
    }
  }

  void _onLoggedIn({required bool forceSync}) {
    Log.i("MclashGate: _onLoggedIn(forceSync=$forceSync)");
    ProfileManager.migrateUserAgent();
    MclashAccountService.instance.start();
    MclashSubscriptionService.syncOnLaunch(force: forceSync);
    MclashHeartbeatService.instance.start();

    MclashNodesStore.instance.init();
  }

  @override
  Widget build(BuildContext context) {
    final stage = stageFor(
      _loggedIn,
      preparing: _preparing,
      prepareFailed: _prepareFailed,
      validating: _validating,
    );
    switch (stage) {
      case MclashGateStage.login:
        return _wrapBack(const MclashLoginScreen());
      case MclashGateStage.preparing:
        return _wrapBack(_buildPreparing(context));
      case MclashGateStage.prepareFailed:
        return _wrapBack(_buildPrepareFailed(context));
      case MclashGateStage.main:
        return MainTabShell(
          launchUrl: widget.launchUrl.isNotEmpty
              ? widget.launchUrl
              : _initialUrl,
        );
      case MclashGateStage.loading:
        return _wrapBack(_buildLoading(context));
    }
  }

  /// 未登录/准备阶段的返回键：移到后台（不退出 App）。
  ///
  /// 真机报障：登录后在「我的订单」这类子页按返回会**直接回到桌面**。
  /// 根因是这里（原来在 `main.dart` 的 `home:` 上）挂了一个 `canPop: false`
  /// 的 `PopScope`，它和 `MainTabShell` 自己的 `PopScope` 注册在**同一条路由**上，
  /// 一次返回会依次回调两者：外壳把子页弹掉了，这里却无脑把 App 切到后台。
  /// 修法：主界面（`MainTabShell`）阶段**不再外套** PopScope，返回键由外壳独占决策。
  Widget _wrapBack(Widget child) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          MoveToBackgroundUtils.moveToBackground();
        }
      },
      child: child,
    );
  }

  Widget _buildPreparing(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image(
              image: AssetImage('assets/images/logo-round.png'),
              width: 64,
              height: 64,
            ),
            SizedBox(height: 18),
            SizedBox(
              width: 22,
              height: 22,
              child: RepaintBoundary(
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
            ),
            SizedBox(height: 16),
            Text("正在获取订阅配置…", style: TextStyle(fontSize: 14)),
          ],
        ),
      ),
    );
  }

  Widget _buildPrepareFailed(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_outlined, size: 40),
              const SizedBox(height: 14),
              const Text(
                "获取订阅配置失败",
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Text(
                _prepareError.isEmpty
                    ? "请检查网络后重试。"
                    : "请检查网络后重试。\n$_prepareError",
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 13,
                  color: ThemeDefine.kColorGrey,
                ),
              ),
              const SizedBox(height: 20),
              ElevatedButton(
                onPressed: _prepareAfterLogin,
                child: const Text("重试"),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLoading(BuildContext context) {
    if (_loggedIn == null) {

      return Scaffold(
        backgroundColor: Theme.of(context).colorScheme.surface,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Image(
                image: AssetImage('assets/images/logo-round.png'),
                width: 64,
                height: 64,
              ),
              SizedBox(height: 18),
              SizedBox(
                width: 22,
                height: 22,
                child: RepaintBoundary(
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return const SizedBox.shrink();
  }
}
