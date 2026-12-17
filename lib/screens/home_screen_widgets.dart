import 'dart:async';
import 'dart:io';

import 'package:mclash/app/clash/clash_config.dart';
import 'package:mclash/app/clash/clash_http_api.dart';
import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/app/modules/biz.dart';
import 'package:mclash/app/modules/clash_setting_manager.dart';
import 'package:mclash/app/modules/profile_manager.dart';
import 'package:mclash/app/modules/setting_manager.dart';
import 'package:mclash/app/modules/zashboard.dart';
import 'package:mclash/app/utils/app_lifecycle_state_notify.dart';
import 'package:mclash/app/utils/app_scheme_actions.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/move_to_background_utils.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/app/utils/vpn_action_handler.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/screens/dialog_utils.dart';
import 'package:mclash/mf/mclash_account_service.dart';
import 'package:mclash/mf/mclash_subscription_service.dart';
import 'package:mclash/mf/clash_traffic_watcher.dart';
import 'package:mclash/mf/mclash_current_node.dart';
import 'package:mclash/mf/mclash_mode_selection.dart';
import 'package:mclash/mf/mclash_kernel_sync.dart';
import 'package:mclash/mf/mclash_node.dart';
import 'package:mclash/mf/mclash_node_country.dart';
import 'package:mclash/mf/mclash_node_autopick.dart';
import 'package:mclash/mf/mclash_nodes_store.dart';
import 'package:mclash/screens/home_mclash_widgets.dart';
import 'package:mclash/screens/mclash_mode_action.dart';
import 'package:mclash/screens/mclash_tun_setting.dart';
import 'package:mclash/screens/mclash_node_picker_sheet.dart';
import 'package:mclash/screens/widgets/mclash_aurora.dart';
import 'package:flutter/material.dart';
import 'package:libclash_vpn_service/state.dart';
import 'package:quick_actions/quick_actions.dart';

class ProxyHttpOverrides extends HttpOverrides {
  ProxyHttpOverrides(this.proxyPort);

  final int proxyPort;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (Uri uri) => "PROXY 127.0.0.1:$proxyPort";
    return client;
  }
}

class HomeScreenWidgetPart1 extends StatefulWidget {
  @visibleForTesting
  static Future<bool> Function(String from)? debugStartOverride;

  @visibleForTesting
  static Future<void> Function()? debugStopOverride;

  /// Wall-clock source for the connected timer. Tests can advance this to
  /// prove the elapsed time label keeps ticking without waiting in real time.
  @visibleForTesting
  static DateTime Function() debugNow = DateTime.now;

  const HomeScreenWidgetPart1({super.key});

  @override
  State<HomeScreenWidgetPart1> createState() => _HomeScreenWidgetPart1();
}

class _HomeScreenWidgetPart1 extends State<HomeScreenWidgetPart1> {
  static final String _kNoSpeed = "↑ 0 B/s   ↓ 0 B/s";
  static final String _kNoTrafficTotal = "↑ 0 B   ↓ 0 B";

  final FocusNode _focusNodeConnect = FocusNode();
  FlutterVpnServiceState _state = FlutterVpnServiceState.disconnected;

  FlutterVpnServiceState? _pendingState;

  void _setPending(FlutterVpnServiceState s) {
    if (!mounted || _pendingState == s) {
      return;
    }
    setState(() => _pendingState = s);
  }

  void _clearPending() {
    if (_pendingState == null) {
      return;
    }
    if (!mounted) {
      _pendingState = null;
      return;
    }
    setState(() => _pendingState = null);
  }

  DateTime? _connectedAt;
  Timer? _timerConnectedTicker;
  Timer? _timerStateChecker;
  Timer? _timerConnectToCore;
  QuickActions? _quickActions;
  bool _quickActionWorking = false;

  final ValueNotifier<String> _trafficSpeed = ValueNotifier<String>(_kNoSpeed);
  final ValueNotifier<String> _trafficTotal = ValueNotifier<String>(
    _kNoTrafficTotal,
  );
  final ValueNotifier<String> _proxyNow = ValueNotifier<String>("");
  Timer? _timerProxyMode;
  int _trafficLogTick = 0;

  /// 是否已有一次「读内核当前节点」在飞；[_proxyNowDirty] 表示读完之后要再读一次
  /// （合并并发请求，但**绝不丢弃**用户刚触发的那一次）。
  bool _proxyNowFetching = false;
  bool _proxyNowDirty = false;

  @override
  void initState() {
    super.initState();
    VPNService.onEventStateChanged.add(_onStateChanged);

    MclashAccountService.instance.addListener(_onAccountChanged);
    AppLifecycleStateNofity.onStateResumed(hashCode, _onStateResumed);
    AppLifecycleStateNofity.onStatePaused(hashCode, _onStatePaused);
    ProfileManager.onEventCurrentChanged.add(_onCurrentChanged);
    ProfileManager.onEventUpdate.add(_onUpdate);
    if (!AppLifecycleStateNofity.isPaused()) {
      _onStateResumed();
    }
    Biz.onEventInitAllFinish.add(() async {
      if (Platform.isAndroid) {
        if (SettingManager.getConfig().excludeFromRecent) {
          FlutterVpnService.setExcludeFromRecents(true);
        }
      }
      await _onInitAllFinish();
    });
    ClashSettingManager.onEventModeChanged.add(_onModeChanged);
  }

  void _onModeChanged() {
    if (mounted) setState(() {});
  }

  bool _modeApplying = false;

  @override
  void dispose() {
    _timerConnectedTicker?.cancel();
    _timerConnectedTicker = null;
    _timerStateChecker?.cancel();
    _timerStateChecker = null;
    _timerConnectToCore?.cancel();
    _timerConnectToCore = null;
    _stopProxyModeTimer();
    _trafficSpeed.dispose();
    _trafficTotal.dispose();
    _proxyNow.dispose();
    ClashSettingManager.onEventModeChanged.remove(_onModeChanged);
    VPNService.onEventStateChanged.remove(_onStateChanged);
    AppLifecycleStateNofity.onStateResumed(hashCode, null);
    AppLifecycleStateNofity.onStatePaused(hashCode, null);
    ProfileManager.onEventCurrentChanged.remove(_onCurrentChanged);
    ProfileManager.onEventUpdate.remove(_onUpdate);
    _focusNodeConnect.dispose();
    MclashAccountService.instance.removeListener(_onAccountChanged);
    super.dispose();
  }

  void initQuickAction() async {
    if (!Platform.isAndroid) {
      return;
    }
    String connect = AppSchemeActions.connectAction();
    String disconnect = AppSchemeActions.disconnectAction();
    try {
      _quickActions ??= QuickActions();
      await _quickActions!.initialize((String shortcutType) async {
        if (_quickActionWorking) {
          return;
        }
        _quickActionWorking = true;
        var state = await VPNService.getState();
        if (shortcutType == connect) {
          if (state != FlutterVpnServiceState.invalid &&
              state != FlutterVpnServiceState.disconnected) {
            MoveToBackgroundUtils.moveToBackground(
              duration: const Duration(milliseconds: 300),
            );
            _quickActionWorking = false;
            return;
          }

          bool ok = await start("quickAction");
          if (ok) {
            MoveToBackgroundUtils.moveToBackground(
              duration: const Duration(milliseconds: 300),
            );
          }
        } else if (shortcutType == disconnect) {
          if (state == FlutterVpnServiceState.connected) {
            await stop();
          }
          MoveToBackgroundUtils.moveToBackground(
            duration: const Duration(milliseconds: 300),
          );
        }
        _quickActionWorking = false;
      });

      await _quickActions!.setShortcutItems(<ShortcutItem>[
        ShortcutItem(type: connect, localizedTitle: 'ON', icon: 'ic_launcher'),
        ShortcutItem(
          type: disconnect,
          localizedTitle: 'OFF',
          icon: 'ic_launcher',
        ),
      ]);
    } catch (err, stacktrace) {
      Log.w("initQuickAction exception ${err.toString()}");
    }
  }

  /// 连接开关的切换动作（开关本身与"点整张卡"共用同一条路径）。
  Future<void> _toggleConnection(bool value) async {
    _setPending(
      value
          ? FlutterVpnServiceState.connecting
          : FlutterVpnServiceState.disconnecting,
    );
    if (value && !(await mclashCheckAccountGate(context))) {
      _clearPending();
      return;
    }
    if (value) {
      await start("switch");
    } else {
      await stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final tcontext = Translations.of(context);
    final palette = MclashAuroraPalette.of(context);
    final shownState = _pendingState ?? _state;
    final connected = shownState == FlutterVpnServiceState.connected;
    final connecting =
        shownState == FlutterVpnServiceState.connecting ||
        shownState == FlutterVpnServiceState.reasserting;
    final disconnecting = shownState == FlutterVpnServiceState.disconnecting;
    // While the VPN is connecting/reasserting, tapping the orb means "cancel
    // this connection". Internal mode-switch restarts have no _pendingState,
    // so the old expression treated a tap mid-restart as a new connect while
    // the UI was still busy. While disconnecting the orb is disabled below.
    final switchOn =
        _pendingState == FlutterVpnServiceState.connecting ||
        (_pendingState == null && (connected || connecting));
    final blocked = MclashAccountService.instance.isBlocked;
    final busy = connecting || disconnecting;
    final timer = connected && !busy ? _stateText(context, true) : "";
    final statusTitle = connecting
        ? tcontext.meta.connecting
        : (disconnecting
              ? tcontext.homeScreen.disconnecting
              : (connected
                    ? (timer.isEmpty
                          ? tcontext.meta.connected
                          : "${tcontext.meta.connected} $timer")
                    : tcontext.meta.disconnected));
    final statusHint = disconnecting
        ? ""
        : (connecting
              ? tcontext.homeScreen.connecting
              : (connected
                    ? tcontext.homeScreen.tapToDisconnect
                    : tcontext.homeScreen.tapToConnect));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: MclashAuroraOrb(
            connected: connected,
            busy: busy,
            enabled: !blocked && !disconnecting,
            tapKey: const ValueKey('home-connect-card-tap'),
            semanticLabel: statusHint.isEmpty ? statusTitle : statusHint,
            onTap: () => _toggleConnection(!switchOn),
          ),
        ),
        const SizedBox(height: 2),
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                statusTitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 22,
                  height: 1.15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.4,
                  color: connected ? palette.accent : palette.ink,
                ),
              ),
              if (statusHint.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  statusHint,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: palette.inkMuted),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildNodeRow(context, palette),
        const SizedBox(height: 10),
        const SystemProxyWarningBar(),
        if (connected) _buildAutoPickNote(context, palette),
        const SizedBox(height: 10),
        _buildModeCard(context, palette, tcontext),
      ],
    );
  }

  Widget _buildNodeRow(BuildContext context, MclashAuroraPalette palette) {
    final t = Translations.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge([_proxyNow, MclashNodesStore.instance]),
      builder: (context, _) {
        final store = MclashNodesStore.instance;
        final selected = store.selectedNodeName.trim();
        final proxyNow = _proxyNow.value.trim();
        // 直连模式没有"当前节点"：内核会清掉当前节点、但 store 的
        // selectedNodeName 会回退到固定节点；显示时必须优先认 "DIRECT"，
        // 否则会显示一个其实没在用的节点。
        final direct = selected == "DIRECT" || proxyNow == "DIRECT";
        final rawName = direct
            ? "DIRECT"
            : (selected.isNotEmpty ? selected : proxyNow);
        final node = direct ? null : _findNode(rawName);
        final isTesting = node != null && store.isNodeInFlight(node.name);
        final String flag;
        if (node != null) {
          flag = node.flag;
        } else {
          final code = direct || rawName.isEmpty
              ? null
              : MclashNodeCountry.codeOf(rawName);
          flag = code == null ? "🌐" : MclashNodeCountry.flagFor(code);
        }
        final nameText = rawName.isEmpty || direct
            ? (direct ? t.meta.direct : t.homeScreen.noNodeSelected)
            : rawName;
        final latency = node != null && node.latencyUsable
            ? "${node.latencyMs} ms"
            : null;

        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: MclashAuroraCard(
                key: const ValueKey('home-node-row'),
                padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
                radius: 22,
                onTap: () => showMclashNodePickerSheet(
                  context,
                  current: store.selectedNodeName,
                ),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: palette.accentTint,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.dns_outlined,
                        size: 17,
                        color: palette.accent,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            t.homeScreen.currentNode,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: palette.inkMuted,
                              height: 1.2,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Text(
                                flag,
                                style: const TextStyle(
                                  fontSize: 15,
                                  height: 1.1,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  nameText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: palette.ink,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                              if (latency != null) ...[
                                const SizedBox(width: 6),
                                Text(
                                  latency,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: palette.success,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      key: const ValueKey('home-node-switch-button'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: palette.accentTint,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.swap_horiz,
                            size: 14,
                            color: palette.accent,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            t.homeScreen.switchAction,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: palette.accent,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            MclashAuroraIconButton(
              key: const ValueKey('home-node-ping-button'),
              icon: Icons.bolt_rounded,
              tooltip: t.meta.latencyTest,
              size: 42,
              loading: isTesting,
              onTap: node == null
                  ? null
                  : () => unawaited(_testCurrentNode(node)),
            ),
          ],
        );
      },
    );
  }

  MclashNode? _findNode(String name) {
    if (name.isEmpty) {
      return null;
    }
    for (final n in MclashNodesStore.instance.nodes) {
      if (n.name == name) {
        return n;
      }
    }
    return null;
  }

  Future<void> _testCurrentNode(MclashNode node) async {
    await MclashNodesStore.instance.testOne(node);
  }

  Widget _buildAutoPickNote(BuildContext context, MclashAuroraPalette palette) {
    return AnimatedBuilder(
      animation: MclashNodesStore.instance,
      builder: (context, _) {
        final note = MclashNodesStore.instance.autoPickNote;
        if (note.isEmpty) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.auto_awesome_rounded,
                  size: 14,
                  color: palette.accent,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: palette.accent),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildModeCard(
    BuildContext context,
    MclashAuroraPalette palette,
    Translations t,
  ) {
    final options = <MclashAuroraModeOption>[
      MclashAuroraModeOption(
        value: ClashConfigsMode.rule.index,
        label: t.meta.rule,
      ),
      MclashAuroraModeOption(
        value: ClashConfigsMode.global.index,
        label: t.meta.global,
      ),
      if (!Platform.isAndroid)
        const MclashAuroraModeOption(value: 2, label: "TUN"),
    ];
    return MclashAuroraCard(
      padding: const EdgeInsets.all(8),
      radius: 22,
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: palette.accentTint,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              Icons.call_split_rounded,
              size: 17,
              color: palette.accent,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: MclashAuroraModeSelector(
              key: ValueKey('home-mode-${_homeSegmentIndex()}-$_modeApplying'),
              options: options,
              selectedValue: _homeSegmentIndex(),
              enabled: !_modeApplying,
              onChanged: _applyModeSegment,
            ),
          ),
        ],
      ),
    );
  }

  /// Applies a routing-mode segment (规则 / 全局 / TUN).
  Future<void> _applyModeSegment(int value) async {
    if (_modeApplying) return;
    setState(() => _modeApplying = true);
    try {
      if (value == 2) {
        final tunOn = SettingManager.getConfig().tunEnabled;
        // 开 TUN 前若还停在「直连」，先回到规则模式：直连 + TUN
        // 会让内核不起代理，用户会以为 TUN 没生效。
        if (!tunOn &&
            ClashSettingManager.getConfigsMode() == ClashConfigsMode.direct) {
          final error = await mclashSetMode(ClashConfigsMode.rule);
          if (!mounted) return;
          if (error != null) {
            await DialogUtils.showAlertDialog(context, error.message);
            return;
          }
        }
        await MclashTunSetting.apply(
          context,
          tunOn ? SettingConfig.kTunModeOff : SettingConfig.kTunModeForce,
        );
        _updateProxyNow();
        return;
      }
      final type = ClashConfigsMode.values[value];
      // 「规则 / 全局」是**代理模式**（走系统代理），与 TUN 互斥。
      // 旧实现只热切内核 mode、不碰 tunMode，于是开过一次 TUN 后
      // 再点「规则」「全局」，TUN 仍然接管全部流量 —— 用户看到的就是
      // 「三个模式全是 TUN」。这里先把 TUN 落成 off，切完模式再重启
      // 一次内核让配置生效（只有重启才会移除 tun inbound）。
      final previousTunMode = SettingManager.getConfig().tunMode;
      final tunWasOn = SettingManager.getConfig().tunEnabled;
      if (tunWasOn) {
        SettingManager.getConfig().tunMode = SettingConfig.kTunModeOff;
        SettingManager.save();
        Log.i("主页模式切换：TUN 已开启 → 先关闭 TUN 再切到 ${type.name}");
      }
      var error = await mclashSetMode(type);
      if (tunWasOn) {
        final started = await VPNService.getStarted();
        if (started) {
          final rerr = await VPNService.restart(const Duration(seconds: 60));
          if (rerr != null) {
            if (SettingManager.getConfig().tunMode ==
                SettingConfig.kTunModeOff) {
              SettingManager.getConfig().tunMode = previousTunMode;
              SettingManager.save();
            }
            error ??= rerr;
          }
        }
      }
      if (!mounted) {
        return;
      }
      if (error != null) {
        DialogUtils.showAlertDialog(context, error.message, withVersion: true);
        return;
      }
      _updateProxyNow();
    } finally {
      _modeApplying = false;
      if (mounted) setState(() {});
    }
  }

  /// 主页三段式的高亮项：TUN 开启时高亮第三段，否则按内核分流模式。
  /// 历史上 index 2 表示「直连」，该段已被换成 TUN；直连模式下没有可高亮
  /// 的分段，回落到「规则」，避免把 TUN 误显示为已开启。
  int _homeSegmentIndex() {
    // Android 永远走 VPN(TUN)，没有可切换的 TUN 段（见上方 segments 注释）
    if (!Platform.isAndroid && SettingManager.getConfig().tunEnabled) {
      return 2;
    }
    final idx = ClashSettingManager.getConfigsMode().index;
    return idx == 2 ? 0 : idx;
  }

  String _stateText(BuildContext context, bool connected) {
    final tcontext = Translations.of(context);
    if (_state == FlutterVpnServiceState.connecting) {
      return tcontext.meta.connecting;
    }
    if (!connected) {
      return tcontext.meta.disconnected;
    }
    final secs = _connectedSeconds();
    final h = secs ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    String two(int v) => v.toString().padLeft(2, "0");
    return h > 0 ? "$h:${two(m)}:${two(s)}" : "${two(m)}:${two(s)}";
  }

  int _connectedSeconds() {
    final start = _connectedAt;
    if (start == null) {
      return 0;
    }
    return HomeScreenWidgetPart1.debugNow().difference(start).inSeconds;
  }

  Future<void> _onInitAllFinish() async {
    MclashNodesStore.instance.onNodeSwitched = _updateProxyNow;
    VpnActionHandler.vpnConnect = _vpnConnect;
    VpnActionHandler.vpnDisconnect = _vpnDisconnect;
    VpnActionHandler.vpnReconnect = _vpnReconnect;
    initQuickAction();
    if (PlatformUtils.isPC()) {
      if (SettingManager.getConfig().autoConnectAfterLaunch) {
        await start("launch");
      }
    }
  }

  Future<void> stop() async {
    final sw = Stopwatch()..start();
    _setPending(FlutterVpnServiceState.disconnecting);
    try {
      final override = HomeScreenWidgetPart1.debugStopOverride;
      if (override != null) {
        await override();
        return;
      }
      await VPNService.stop();
    } finally {
      Log.i("[perf] 断开：从点击到 VPNService.stop 返回 ${sw.elapsedMilliseconds} ms");
      _clearPendingIfSettled();
    }
  }

  void _clearPendingIfSettled() {
    final s = _state;
    if (s == FlutterVpnServiceState.connecting ||
        s == FlutterVpnServiceState.disconnecting ||
        s == FlutterVpnServiceState.reasserting) {
      return;
    }
    _clearPending();
  }

  Future<bool> start(String from) async {
    final sw = Stopwatch()..start();
    _setPending(FlutterVpnServiceState.connecting);
    try {
      final override = HomeScreenWidgetPart1.debugStartOverride;
      if (override != null) {
        return await override(from);
      }
      return await _startInner();
    } finally {
      Log.i(
        "[perf] 连接($from)：从点击到 VPNService.start 返回 ${sw.elapsedMilliseconds} ms",
      );
      _clearPendingIfSettled();
    }
  }

  Future<bool> _startInner() async {
    if (!await mclashCheckAccountGate(context)) {
      return false;
    }
    if (ProfileManager.getCurrent() == null) {
      if (!mounted) {
        return false;
      }
      MclashSubSyncResult? result;
      try {
        result = await MclashSubscriptionService.sync();
      } catch (_) {}
      await MclashAccountService.instance.refresh();
      if (!mounted) {
        return false;
      }
      setState(() {});
      for (
        var i = 0;
        i < 10 &&
            result?.status == MclashSubSyncStatus.ok &&
            ProfileManager.getCurrent() == null;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (!mounted) {
        return false;
      }
      if (ProfileManager.getCurrent() == null) {
        final msg = switch (result?.status) {
          MclashSubSyncStatus.ok => t.homeScreen.subSyncedNotReady,
          MclashSubSyncStatus.noSubscription => t.homeScreen.noPlan,
          MclashSubSyncStatus.notLoggedIn => t.homeScreen.loginExpired,
          MclashSubSyncStatus.skipped => t.homeScreen.syncingWait,
          MclashSubSyncStatus.failed => t.homeScreen.syncFailedNetwork(
            message: result?.message ?? "",
          ),
          null => t.homeScreen.syncFailed,
        };
        await DialogUtils.showAlertDialog(context, msg, withVersion: true);
        return false;
      }
      Log.i("VPNService: 连接前已同步订阅并拿到配置档，直接继续连接（不需要用户再点一次）");
    }
    var state = await VPNService.getState();
    if (state == FlutterVpnServiceState.connecting ||
        state == FlutterVpnServiceState.disconnecting ||
        state == FlutterVpnServiceState.reasserting) {
      setState(() {});
      return false;
    }

    var err = await VPNService.start(const Duration(seconds: 60));
    if (!mounted) {
      return false;
    }
    setState(() {});
    if (err != null) {
      if (err.message == "willCompleteAfterRebootInstall") {
        err.message = t.meta.willCompleteAfterRebootInstall;
      } else if (err.message == "requestNeedsUserApproval") {
        err.message = t.meta.requestNeedsUserApproval;
      } else if (err.message.contains("FullDiskAccessPermissionRequired")) {
        err.message = t.meta.FullDiskAccessPermissionRequired;
      } else if (err.message.contains(
        "configure tun interface: Access is denied",
      )) {
        err.message += "\n${t.meta.tunModeRunAsAdmin}";
      }

      DialogUtils.showAlertDialog(context, err.message, withVersion: true);
      return false;
    }
    return true;
  }

  Future<void> _vpnConnect(String from, bool background) async {
    Future.delayed(const Duration(seconds: 0), () async {
      bool ok = await start(from);
      if (ok) {
        if (background) {
          MoveToBackgroundUtils.moveToBackground(
            duration: const Duration(milliseconds: 300),
          );
        }
      }
    });
  }

  Future<void> _vpnDisconnect(String from, bool background) async {
    Future.delayed(const Duration(seconds: 0), () async {
      await stop();
      if (background) {
        MoveToBackgroundUtils.moveToBackground(
          duration: const Duration(milliseconds: 300),
        );
      }
    });
  }

  Future<void> _vpnReconnect(String from, bool background) async {
    Future.delayed(const Duration(seconds: 0), () async {
      await stop();
      bool ok = await start(from);
      if (ok) {
        if (background) {
          MoveToBackgroundUtils.moveToBackground(
            duration: const Duration(milliseconds: 300),
          );
        }
      }
    });
  }

  Future<void> _onStateChanged(
    FlutterVpnServiceState state,
    Map<String, String> params,
  ) async {
    final hadPending = _pendingState != null;
    if (state == FlutterVpnServiceState.connected ||
        state == FlutterVpnServiceState.disconnected) {
      _pendingState = null;
    }
    if (_state == state) {
      _syncConnectedTicker();
      if (hadPending && mounted) {
        setState(() {});
      }
      return;
    }
    _state = state;
    if (state == FlutterVpnServiceState.connected) {
      _connectedAt ??= HomeScreenWidgetPart1.debugNow();
    } else if (state == FlutterVpnServiceState.disconnected) {
      _connectedAt = null;
    }
    if (state == FlutterVpnServiceState.disconnected) {
      _disconnectToCore();
      Biz.vpnStateChanged(false);
    } else if (state == FlutterVpnServiceState.connecting) {
    } else if (state == FlutterVpnServiceState.connected) {
      if (!AppLifecycleStateNofity.isPaused()) {
        _connectToCore();
      }
      Biz.vpnStateChanged(true);
    } else if (state == FlutterVpnServiceState.reasserting) {
      _disconnectToCore();
    } else if (state == FlutterVpnServiceState.disconnecting) {
      _stopStateCheckTimer();
      Zashboard.stop();
    } else {
      _disconnectToCore();
      Biz.vpnStateChanged(false);
    }
    if (!mounted) {
      return;
    }
    setState(() {});
    _syncConnectedTicker();
  }

  /// Keep the "Connected mm:ss" label alive while the VPN is up.
  ///
  /// The periodic state poll intentionally ignores unchanged state events, so
  /// nothing else rebuilds the home while the connection sits idle. Without
  /// this ticker the elapsed time froze at 00:00 until an unrelated event
  /// (node switch, traffic update, resume) rebuilt the widget.
  void _syncConnectedTicker() {
    final shouldTick =
        mounted &&
        _state == FlutterVpnServiceState.connected &&
        !AppLifecycleStateNofity.isPaused();
    if (!shouldTick) {
      _timerConnectedTicker?.cancel();
      _timerConnectedTicker = null;
      return;
    }
    _timerConnectedTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted ||
          _state != FlutterVpnServiceState.connected ||
          AppLifecycleStateNofity.isPaused()) {
        return;
      }
      setState(() {});
    });
  }

  Future<void> _onStateResumed() async {
    _checkState();
    _startStateCheckTimer();
    _connectToCore();
    _syncConnectedTicker();

    _updateProxyNow();
  }

  Future<void> _onStatePaused() async {
    _stopStateCheckTimer();
    _syncConnectedTicker();
    if (Platform.isMacOS && SettingManager.getConfig().showTrayTraffic) {
      return;
    }
    _disconnectToCore(resetUI: false);
  }

  void _onAccountChanged() {
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  String _lastCurrentId = "";

  /// 「内核暂时读不到」日志的节流时间戳（避免刷屏 + 放大磁盘 I/O）
  DateTime? _lastKernelStateMissLog;
  DateTime _lastCurrentAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _onCurrentChanged(String id) async {
    // 订阅同步 / 自动选路会把 current-changed 连发多次，每次都会走
    // restart()（= stop + start）。不拦的话就是「自动连接 → 自动断开 →
    // 又连接」的抖动，用户完全没法用。这里做两件事：
    //   1. 同一 id 在 10 秒内重复触发 → 忽略；
    //   2. 当前本来就没连接 → 只更新界面，不触发重连。
    final now = DateTime.now();
    if (id == _lastCurrentId &&
        now.difference(_lastCurrentAt) < const Duration(seconds: 10)) {
      Log.i("HomeScreen: 忽略重复的 current 变更（$id）");
      return;
    }
    _lastCurrentId = id;
    _lastCurrentAt = now;

    // ⚠️ 这里**只更新界面，绝不 stop/restart 内核**。
    // 历史实现：「current 变了」→ restart()（= 断开 + 重连）：
    //   · 切节点 / 切模式 / 订阅刷新 / 自动选路都会发 current 变更；
    //   · 于是用户点一下「切换节点」就看到断线重连（真机「热切换就断线」）；
    //   · 更糟：控制口短暂的 /proxies 超时也会走到这里，等于把好好的连接打断。
    // mihomo 的 `PUT /proxies/{group}` 本身就是热切换，不需要重启内核；
    // 当前节点由 controls 的回调驱动 UI 即可。
    if (!await VPNService.getStarted()) {
      Log.i("HomeScreen: current 变更（$id），内核未运行 → 只刷新界面");
      if (mounted) setState(() {});
      return;
    }
    Log.i("HomeScreen: current 变更（$id）→ 刷新界面（不断线、不重启内核）");
    if (mounted) setState(() {});
  }

  Future<void> _onUpdate(String id, bool finish) async {
    setState(() {});
  }

  bool _stateCheckInFlight = false;
  bool _proxyModeInFlight = false;
  int _corePollGeneration = 0;

  Future<void> _checkState() async {
    if (!mounted || _stateCheckInFlight) return;
    _stateCheckInFlight = true;
    try {
      final state = await VPNService.getState();
      if (!mounted) return;
      await _onStateChanged(state, {});
    } finally {
      _stateCheckInFlight = false;
    }
  }

  void _startStateCheckTimer() {
    const Duration duration = Duration(seconds: 2);
    _timerStateChecker ??= Timer.periodic(duration, (timer) async {
      if (!Platform.isMacOS) {
        if (AppLifecycleStateNofity.isPaused()) {
          return;
        }
      }
      await _checkState();
    });
  }

  void _stopStateCheckTimer() {
    if (!Platform.isMacOS) {
      _timerStateChecker?.cancel();
      _timerStateChecker = null;
    }
  }

  Future<void> _updateConnections() async {
    final traffic = ClashTrafficWatcher.instance;
    final speed =
        "↑ ${ClashHttpApi.convertTrafficToStringDouble(traffic.upload.value)}/s"
        "  ↓ ${ClashHttpApi.convertTrafficToStringDouble(traffic.download.value)}/s";
    final total =
        "↑ ${ClashHttpApi.convertTrafficToStringDouble(traffic.uploadTotal.value)}"
        "  ↓ ${ClashHttpApi.convertTrafficToStringDouble(traffic.downloadTotal.value)}";
    Biz.trafficChanged(total, speed);
    if (AppLifecycleStateNofity.isPaused()) {
      return;
    }
    _trafficTotal.value = total;
    _trafficSpeed.value = speed;

    _trafficLogTick++;
    if (_trafficLogTick % 30 == 0) {
      Log.i(
        "流量: 速度 ${traffic.upload.value}/${traffic.download.value} B/s "
        "累计 ${traffic.uploadTotal.value}/${traffic.downloadTotal.value} B "
        "（流量流已连接=${traffic.connected}）",
      );
    }
  }

  void _startProxyModeTimer() {
    _timerProxyMode?.cancel();
    _timerProxyMode = Timer.periodic(const Duration(seconds: 30), (_) {
      // 窗口隐藏/最小化到托盘时不做：读内核 + 重建界面在后台没有意义。
      if (AppLifecycleStateNofity.isPaused()) {
        return;
      }
      if (_state != FlutterVpnServiceState.connected) {
        return;
      }
      if (MclashNodesStore.instance.isTesting) {
        return;
      }
      if (!mounted || _proxyModeInFlight) return;
      final generation = _corePollGeneration;
      _proxyModeInFlight = true;
      unawaited(() async {
        try {
          await MclashKernelSync.syncFromKernel();
          if (!mounted || generation != _corePollGeneration) return;
          await _updateProxyNow();
        } catch (e) {
          Log.w("首页定时节点刷新失败 $e");
        } finally {
          _proxyModeInFlight = false;
        }
      }());
    });
  }

  void _stopProxyModeTimer() {
    _timerProxyMode?.cancel();
    _timerProxyMode = null;
  }

  Future<void> _connectToCore() async {
    final generation = ++_corePollGeneration;
    bool current() => mounted && generation == _corePollGeneration;
    bool started = await VPNService.getStarted();
    if (!current() || !started) {
      return;
    }
    if (AppLifecycleStateNofity.isPaused()) {
      return;
    }
    ClashTrafficWatcher.instance.start(
      port: ClashSettingManager.getControlPort(),
      secret: ClashSettingManager.getConfig().Secret ?? "",
    );
    await _updateConnections();

    unawaited(() async {
      // 连上以后**尽快**把「当前节点」读出来显示（而不是死等 3 秒才读一次）。
      //
      // 真机报障：「连上后主页那一行当前节点要等好一会才出现」。
      // 旧实现固定等 3 秒再读一次内核；而这时全量测速往往刚开始（500+ 节点要跑
      // 好几分钟），控制口一旦被挤占，那唯一一次读取就超时了 —— 界面上就是长时间
      // 空白。现在改成短间隔重试：内核一就绪就显示，最多重试 [retryDelays] 次。
      const retryDelays = <Duration>[
        Duration(milliseconds: 250),
        Duration(milliseconds: 700),
        Duration(milliseconds: 1500),
        Duration(seconds: 3),
        Duration(seconds: 5),
      ];
      for (var i = 0; i < retryDelays.length; i++) {
        await Future<void>.delayed(retryDelays[i]);
        if (!current() || _state != FlutterVpnServiceState.connected) {
          return;
        }
        try {
          await MclashKernelSync.syncFromKernel();
          if (!current()) return;
          await _updateProxyNow();
        } catch (e) {
          Log.w("首页当前节点：读取失败（第 ${i + 1} 次）$e");
        }
        if (!current()) return;
        if (_proxyNow.value.isNotEmpty &&
            MclashNodesStore.instance.selectedNodeName.isNotEmpty) {
          break;
        }
      }
      if (!current() || _state != FlutterVpnServiceState.connected) {
        return;
      }
      _startProxyModeTimer();
      const Duration duration = Duration(seconds: 2);
      var tickInFlight = false;
      _timerConnectToCore ??= Timer.periodic(duration, (timer) async {
        if (!mounted || tickInFlight || AppLifecycleStateNofity.isPaused()) {
          return;
        }
        final tickGeneration = _corePollGeneration;
        tickInFlight = true;
        try {
          await _updateConnections();
          if (!mounted || tickGeneration != _corePollGeneration) return;
          if (_proxyNow.value.isEmpty) {
            await Future<void>.delayed(const Duration(seconds: 1));
            if (!mounted ||
                tickGeneration != _corePollGeneration ||
                AppLifecycleStateNofity.isPaused()) {
              return;
            }
            await _updateProxyNow();
          }
        } catch (e) {
          Log.w("首页流量/节点刷新失败 $e");
        } finally {
          tickInFlight = false;
        }
      });
    }());
  }

  Future<void> _disconnectToCore({bool resetUI = true}) async {
    ++_corePollGeneration;
    _timerConnectToCore?.cancel();
    _timerConnectToCore = null;
    _stopProxyModeTimer();
    ClashTrafficWatcher.instance.stop();
    if (resetUI) {
      _trafficTotal.value = _kNoTrafficTotal;
      _trafficSpeed.value = _kNoSpeed;
      Biz.trafficChanged("", "");

      _proxyNow.value = "";
    }
  }

  Future<void> _updateProxyNow() async {
    if (!mounted || AppLifecycleStateNofity.isPaused()) {
      return;
    }
    if (_state != FlutterVpnServiceState.connected) {
      // **未连接**也要把「当前选的是哪个节点」显示出来。
      //
      // 旧实现在这里直接 return（理由是"清空由 _disconnectToCore 负责"），结果是
      // 未连接时在节点列表/切换弹层里点选节点，主页那一行**永远不动** ——
      // 用户报障"点了没反应"。用户选中的节点是本地事实，不需要内核在线。
      _showNodeFromLocal();
      return;
    }
    if (ClashSettingManager.getConfigsMode() == ClashConfigsMode.direct) {
      // 直连模式没有"当前节点"：清掉记录，避免面板还高亮着上一个节点
      MclashNodesStore.instance.clearCurrentNode();
      _proxyNow.value = "DIRECT";
      return;
    }

    // 先把用户刚选中的节点**立刻**回显出来（不等内核 HTTP）。
    _showNodeFromLocal();

    if (_proxyNowFetching) {
      // 已有一次在读：**不丢弃**这次请求，只标记"读完再读一次"。
      //
      // 旧实现（`if (_proxyNowUpdating) return;`）会把用户点选节点触发的这次刷新
      // 整次丢掉，主页最长要等下一个 15s 定时器才更新（真机报障：点了节点
      // 主页迟迟不显示；测速期间更明显）。
      _proxyNowDirty = true;
      return;
    }
    _proxyNowFetching = true;
    try {
      do {
        _proxyNowDirty = false;
        await _refreshProxyNowFromKernel();
      } while (_proxyNowDirty);
    } finally {
      _proxyNowFetching = false;
    }
  }

  /// 从内核读"现在用的是哪个节点"并更新那一行。
  Future<void> _refreshProxyNowFromKernel() async {
    // 没有固定节点时只需要「主选择组现在指向谁」：读单个组（几十字节）而不是
    // 全量 /proxies（500+ 节点 + history，几百 KB）。这个刷新在切节点/定时器/
    // 内核事件里都会触发，Windows 上手感差别很明显。
    var lightName = "";
    if (MclashNodeAutoPick.fixedNode().isEmpty) {
      lightName = await MclashKernelSync.resolveNowViaGroups();
      if (!mounted) return;
    }
    final result = await ClashHttpApi.getProxies();
    if (!mounted) return;
    final proxies = result.data;
    if (lightName.isNotEmpty && (result.error != null || proxies == null)) {
      // 全量读失败但组读成功：直接用组读结果，别把节点名清空。
      if (mounted) {
        setState(() {
          MclashNodesStore.instance.setCurrentNodeName(lightName);
        });
      }
      return;
    }
    if (result.error != null || proxies == null || proxies.isEmpty) {
      // 内核暂时读不到（正忙着测速 / 重载内核时控制口会超时）：用本地记录的
      // 当前节点名撑住那一行。旧实现在这里赋空串 —— 用户看到的就是
      // "已连上但当前节点空白 / 点一次闪一下就没了"（真机报障）。
      // 降噪：控制口超时会把这条刷几百次（每 15s 一次、持续几十分钟），
      // 无谓地放大日志写入量与磁盘 I/O。60 秒记一条足够定位。
      final now = DateTime.now();
      if (_lastKernelStateMissLog == null ||
          now.difference(_lastKernelStateMissLog!) >
              const Duration(seconds: 60)) {
        _lastKernelStateMissLog = now;
        Log.i("首页当前节点：内核暂时读不到，沿用本地记录（${result.error?.message ?? "无数据"}）");
      }
      _showNodeFromLocal();
      return;
    }
    // 以内核事实为准：有固定节点就是它，否则取生效组 now 链路上的真实节点。
    final name = MclashCurrentNode.resolveName(
      proxies,
      fixed: MclashNodeAutoPick.fixedNode(),
      groupName: MclashNodeSelector.groupNameForMode(proxies),
    );
    if (name.isEmpty) {
      Log.i("首页当前节点：内核还没给出当前节点，沿用本地记录");
      _showNodeFromLocal();
      return;
    }
    MclashNodesStore.instance.setCurrentNodeName(name);
    final delay =
        MclashNodesStore.instance.latencyByName()[name] ??
        MclashCurrentNode.delayOf(proxies, name);
    _proxyNow.value = formatCurrentProxyName([name], delayMs: delay);
  }

  /// 内核读不到时，用本地记录的当前节点名（用户刚切的那个 / 固定节点）把那一行撑住。
  /// 一次读取失败绝不能让节点名变成空白。
  void _showNodeFromLocal() {
    var name = MclashNodesStore.instance.selectedNodeName;
    if (name.isEmpty) {
      // 还没记录过任何名字时（例如刚启动、内核正忙着测速），至少把「固定节点」
      // 显示出来 —— 那是用户明确选过的节点，比显示「未选择节点」正确得多。
      name = MclashNodeAutoPick.fixedNode();
    }
    if (name.isEmpty) {
      return;
    }
    _proxyNow.value = formatCurrentProxyName([
      name,
    ], delayMs: MclashNodesStore.instance.latencyByName()[name]);
  }
}

/// 系统代理告警条。
///
/// 出现的场景：系统代理被其它程序关掉/改掉（看守会尝试恢复），或者看守已经
/// 退让（反复被抢）—— 这时候界面**必须**明确告诉用户"当前流量没走代理"，
/// 否则就是"显示已连接、实际裸奔"（真机报障）。
class SystemProxyWarningBar extends StatelessWidget {
  const SystemProxyWarningBar({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: VPNService.systemProxyWarning,
      builder: (context, warning, _) {
        if (warning.isEmpty) {
          return const SizedBox.shrink();
        }
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            color: Colors.orange.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.orange.withValues(alpha: 0.55)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(
                Icons.warning_amber_rounded,
                size: 18,
                color: Colors.orange,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  warning,
                  style: const TextStyle(fontSize: 12, height: 1.35),
                ),
              ),
              TextButton(
                onPressed: () async {
                  await VPNService.setSystemProxy(true);
                  // 立刻复检：成功就收起告警，不必等下一个 15 秒周期
                  if (await VPNService.getSystemProxyEnable()) {
                    VPNService.systemProxyWarning.value = "";
                  }
                },
                child: Text(t.homeScreen.resetProxy),
              ),
            ],
          ),
        );
      },
    );
  }
}
