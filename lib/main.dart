// ignore_for_file: empty_catches, unused_catch_stack

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:mclash/app/clash/clash_config.dart';
import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/app/modules/auto_update_manager.dart';
import 'package:mclash/app/modules/biz.dart';
import 'package:mclash/app/modules/clash_setting_manager.dart';
import 'package:mclash/app/modules/remote_config_manager.dart';
import 'package:mclash/app/modules/setting_manager.dart';
import 'package:mclash/app/utils/app_args.dart';
import 'package:mclash/app/utils/app_lifecycle_state_notify.dart';
import 'package:mclash/app/utils/app_utils.dart';
import 'package:mclash/app/utils/device_utils.dart';
import 'package:mclash/app/utils/local_storage.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/secure_storage.dart';
import 'package:mclash/app/utils/move_to_background_utils.dart';
import 'package:mclash/app/utils/path_utils.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/app/utils/system_scheme_utils.dart';
import 'package:mclash/app/utils/windows_version_helper.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/mf/mclash_account_service.dart';
import 'package:mclash/mf/mclash_api.dart';
import 'package:mclash/mf/mclash_entitlement.dart';
import 'package:mclash/mf/mclash_entitlement_binding.dart';
import 'package:mclash/screens/dialog_utils.dart';
import 'package:mclash/screens/mclash_gate.dart';
import 'package:mclash/screens/mclash_mode_action.dart';
import 'package:mclash/screens/launch_failed_screen.dart';
import 'package:mclash/screens/theme_data_dark.dart';
import 'package:mclash/screens/themes.dart';
import 'package:mclash/app/utils/vpn_action_handler.dart';
import 'package:mclash/screens/widgets/routes.dart';
import 'package:fast_cached_network_image/fast_cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:libclash_vpn_service/libclash_vpn_service.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_single_instance/flutter_single_instance.dart';
import 'package:mclash/mf/mclash_i18n.dart';

List<String> processArgs = [];

/// 启动计时器（main() 里创建；用于记录"首帧前各阶段耗时"）。
Stopwatch? launchStartWatch;
StartFailedReason? startFailedReason;
String? startFailedReasonDesc;

final GlobalKey<NavigatorState> mclashNavigatorKey =
    GlobalKey<NavigatorState>();

const String kCloseActionAskedKey = 'closeActionAsked';
const String kCloseActionQuitKey = 'closeActionQuit';

void main(List<String> args) async {
  // 启动耗时观测：首帧前每一段都记毫秒数，用户报的"打开黑屏很多秒"就能定位到具体阶段。
  final launchSw = Stopwatch()..start();
  launchStartWatch = launchSw;
  processArgs = args;
  WidgetsFlutterBinding.ensureInitialized();
  await LocaleSettings.useDeviceLocale();
  // 先把域名池读进内存：域名池的第一个调用方是 CBoardClient 的构造函数，
  // 不先 await 的话"上次可用域名/失败冷却"对 API/登录链路永不生效 ——
  // 用户要的"主域挂了自动换备用域，且记住上次可用的"就会退化成"每次冷启动都先撞主域"。
  await MclashDomainPool.ensureLoaded();
  await VPNService.initABI();
  await RemoteConfigManager.init();
  await SettingManager.init();
  Log.setLevel(SettingManager.getConfig().logLevel);
  // macOS：探测「免密 sudo 运行内核」的授权是否仍有效（内核路径变了会失效）。
  // 不阻塞启动 —— 失败时按未授权处理，用户点 TUN 会走一次授权引导。
  unawaited(VPNService.refreshTunPrerequisites());
  if (Platform.isWindows || Platform.isMacOS) {
    await _ensureSingleInstanceOrExit();
  }

  await run(args);
}

Future<void> run(List<String> args) async {
  try {
    do {
      String profileDir = await PathUtils.profileDir();
      if (profileDir.isEmpty) {
        startFailedReason = StartFailedReason.invalidProfile;
        break;
      }
      await Log.init();
      // 版本只有 pubspec 一个来源：先把 PackageInfo 的真实版本回填进来，
      // 否则下面的自检会拿「硬编码版本 vs 包版本」比对而误判 invalidVersion。
      await AppUtils.initBuildinVersion();
      String buildVersion = AppUtils.getBuildinVersion();
      String exePath = Platform.resolvedExecutable;
      Log.i(
        'launch $buildVersion $exePath, $args, ${Directory.current.absolute.path}, $profileDir',
      );
      String cache = await PathUtils.cacheDir();
      if (cache.isEmpty) {
        startFailedReason = StartFailedReason.invalidProfile;
        break;
      }
      String version = await AppUtils.getPackgetVersionName();
      if (AppUtils.hasBuildinVersion && AppUtils.getBuildinVersionName() != version) {
        Log.w("version mismatch: buildin=${AppUtils.getBuildinVersion()}"
            " package=$version");
        startFailedReason = StartFailedReason.invalidVersion;
        break;
      }
      if (PlatformUtils.isPC()) {
        if (path.basename(exePath).toLowerCase() !=
            PathUtils.getExeName().toLowerCase()) {
          startFailedReason = StartFailedReason.invalidProcess;
          break;
        }
      }
      const inProduction = bool.fromEnvironment("dart.vm.product");
      if (inProduction) {
        if (Platform.isMacOS) {
          if (!path.isWithin("/Applications", exePath)) {
            startFailedReason = StartFailedReason.invalidInstallPath;
            break;
          }
        }
      }
      if (Platform.isWindows) {
        var tmp = await getTemporaryDirectory();
        if (exePath.contains("UNC/") ||
            exePath.contains("UNC\\") ||
            path.isWithin(tmp.absolute.path, exePath)) {
          startFailedReason = StartFailedReason.invalidInstallPath;
          break;
        }

        if (VersionHelper.instance.majorVersion != 0 &&
            VersionHelper.instance.majorVersion < 10) {
          startFailedReason = StartFailedReason.systemVersionLow;
          startFailedReasonDesc =
              "Current: ${VersionHelper.instance.majorVersion}\nMinimum required: >= 10.0";
          break;
        }
      } else if (Platform.isAndroid) {
        String version = await FlutterVpnService.getSystemVersion();
        int? v = int.tryParse(version);
        if (v != null && v < 26) {
          startFailedReason = StartFailedReason.systemVersionLow;
          String osVersion = "";
          if (v == 25) {
            osVersion = "7.1";
          } else if (v == 24) {
            osVersion = "7.0";
          } else if (v == 23) {
            osVersion = "6.0";
          } else {
            osVersion = "< 6.0";
          }
          startFailedReasonDesc =
              "Current: $osVersion\nMinimum required: >= 8.0";
          break;
        }
      }
    } while (false);

    if (PlatformUtils.isPC()) {
      await windowManager.ensureInitialized();
      const inProduction = bool.fromEnvironment("dart.vm.product");
      if (inProduction) {

        await windowManager.setMinimumSize(Size(400, 700));
      }

      await windowManager.center();
    }

    await AutoUpdateManager.init();

    bool disableOrientation = await DeviceUtils.disableOrientation();
    if (!disableOrientation) {
      if (SettingManager.getConfig().ui.autoOrientation) {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.portraitDown,
          DeviceOrientation.landscapeRight,
        ]);
      } else {
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      }
    }
  } catch (err, stacktrace) {
    startFailedReason = StartFailedReason.exception;
    startFailedReasonDesc = err.toString();
    String cmdline = args.toString();
    Log.w("main.run exception: ${err.toString()}, $cmdline");
  }
  try {
    await FastCachedImageConfig.init(subDir: AppUtils.getName());
  } catch (err, stacktrace) {
    // 良性：图片缓存目录不可写（macOS TCC/路径变化）不影响使用，别占用 WARNING。
    Log.d("FastCachedImageConfig.init() 跳过（可忽略）: ${err.toString()}");
  }
  if (Platform.isAndroid) {
    SystemUiOverlayStyle systemUiOverlayStyle = const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
    );
    SystemChrome.setSystemUIOverlayStyle(systemUiOverlayStyle);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  registerMclashVpnService();
  registerDesktopLogSink((line) => Log.i(line));
  // 生成内核配置时剔除了坏节点（例如非法的 REALITY short-id）必须留 warning 级日志：
  // 用户会看到"少了一个节点"，得能在日志里查到为什么。
  registerKernelConfigWarnSink((line) => Log.w(line));

  // 授权闸门：到期 / 被封禁的账号必须在所有连接路径上都连不上
  // （首页按钮、托盘菜单、clash:// 深链、开机自启、订阅更新后的重连、内核自愈）。
  MclashEntitlementBinding.install();
  VPNService.connectGate = MclashEntitlement.guard;
  unawaited(MclashEntitlement.load());

  final sw = launchStartWatch ?? (Stopwatch()..start());
  Log.i("[perf] 启动：runApp 前耗时 ${sw.elapsedMilliseconds} ms");
  runApp(TranslationProvider(child: const MyApp()));
  WidgetsBinding.instance.addPostFrameCallback((_) {
    Log.i("[perf] 启动：首帧渲染完成 ${sw.elapsedMilliseconds} ms");
    unawaited(_revealWindowAfterFirstFrame(sw));
    // 首帧后再做需要读钥匙串的历史数据迁移（启动路径上做会卡黑屏）
    unawaited(SecureStorage.migrateLegacyDidKeysAfterFirstFrame());
  });
}

/// 首帧渲染完成后再把窗口显示出来（启动时窗口是透明的，见 MainFlutterWindow.swift）。
///
/// 这样「打开 App」的体验是：双击 → 窗口带着已渲染好的界面出现，
/// 而不是先出现一块黑屏、过几秒界面才刷出来。
Future<void> _revealWindowAfterFirstFrame(Stopwatch sw) async {
  Future<void> reveal() async {
    try {
      await windowManager.setOpacity(1);
      // 开机自启（--launch-at-startup）按产品要求不弹窗口，留在托盘。
      final launchAtStartup = processArgs.contains(AppArgs.launchStartup);
      if (!launchAtStartup) {
        await windowManager.show();
        await windowManager.focus();
      }
      Log.i("[perf] 启动：窗口已显示 ${sw.elapsedMilliseconds} ms");
    } catch (e) {
      Log.w("[perf] 启动：显示窗口失败（兜底强制显示）$e");
      try {
        await windowManager.show();
      } catch (_) {}
    }
  }

  // 兜底：万一首帧回调后窗口模块异常，3 秒后必须强制显示，不能让用户看不见窗口。
  Future.delayed(const Duration(seconds: 3), () async {
    try {
      final visible = await windowManager.isVisible();
      if (!visible) {
        await windowManager.setOpacity(1);
        await windowManager.show();
      }
    } catch (_) {}
  });

  await reveal();
}

Future<void> _ensureSingleInstanceOrExit() async {
  FlutterSingleInstance.debugMode = false;

  FlutterSingleInstance.processName = AppUtils.getId();
  FlutterSingleInstance.onFocus = (metadata) async {
    await windowManager.show();
    var args = metadata["args"] as List<dynamic>?;
    if (args != null && args.isNotEmpty) {
      String schemeArg = args.firstWhere((element) {
        final arg = element.toString().trim();
        return arg.startsWith(SystemSchemeUtils.getClashSchemeWith()) ||
            arg.startsWith(SystemSchemeUtils.getClashMiSchemeWith());
      }, orElse: () => '');
      if (schemeArg.isNotEmpty) {
        Biz.onEventSingletonInstance?.call(schemeArg);
      }
    }
  };

  final singleInstance = FlutterSingleInstance();
  final isFirst = await singleInstance.isFirstInstance(
    maxRetries: 1,
    retryInterval: const Duration(milliseconds: 250),
  );

  if (!isFirst) {
    try {
      await singleInstance.focus({"args": processArgs});
    } catch (err) {
      Log.w("single instance focus exception: ${err.toString()}");
    }

    exit(0);
  }
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});
  @override
  State<MyApp> createState() => MyAppState();
}

class MyAppState extends State<MyApp>
    with WidgetsBindingObserver, WindowListener, TrayListener {
  static const kMenuConnect = "connect";
  static const kMenuDisconnect = "disconnect";
  static const kMenuModeRule = "mode_rule";
  static const kMenuModeGlobal = "mode_global";
  static const kMenuModeDirect = "mode_direct";
  static const kMenuOpen = "show_window";
  static const kMenuExit = "exit_app";
  bool _launchAtStartup = false;
  bool _windowVisibleForMac = false;
  bool _trayGrey = true;
  Menu? _menu;
  String _trafficOld = "";
  String _speedOld = "";
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (PlatformUtils.isPC()) {
      windowManager.addListener(this);
      windowManager.setPreventClose(true);
      trayManager.addListener(this);
      _setTray(true, false, true);
    }
    if (Platform.isMacOS) {
      Biz.onEventTrafficChanged.add((String traffic, String speed) {
        if (!SettingManager.getConfig().showTrayTraffic) {
          traffic = "";
          speed = "";
        }
        if (_trafficOld != traffic || _speedOld != speed) {
          _trafficOld = traffic;
          _speedOld = speed;
          if (traffic.isEmpty && speed.isEmpty) {
            trayManager.setTitle("");
          }
          if (traffic.isNotEmpty && speed.isNotEmpty) {
            trayManager.setTitle("$traffic $speed");
          } else if (traffic.isNotEmpty) {
            trayManager.setTitle(traffic);
          } else if (speed.isNotEmpty) {
            trayManager.setTitle(speed);
          }
        }
      });
    }

    MclashApi.restore().then((loggedIn) {
      if (loggedIn) {
        MclashAccountService.instance.start();
      }
    });
    AppLifecycleStateNofity.init();
    LocaleSettings.getLocaleStream().listen((event) {});
    String launchStartupArg = processArgs.firstWhere(
      (element) => element == AppArgs.launchStartup,
      orElse: () => '',
    );
    _launchAtStartup = launchStartupArg.isNotEmpty;

    AppLifecycleStateNofity.stateLaunch(_launchAtStartup);
    _init();
  }

  @override
  void dispose() {
    AppLifecycleStateNofity.uninit();
    WidgetsBinding.instance.removeObserver(this);
    if (PlatformUtils.isPC()) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
      trayManager.destroy();
    }

    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    switch (state) {
      case AppLifecycleState.resumed:
        AppLifecycleStateNofity.stateResumed("resumed");
        break;
      case AppLifecycleState.inactive:
        AppLifecycleStateNofity.stateInactive("inactive");
        break;
      case AppLifecycleState.detached:
        break;
      case AppLifecycleState.paused:
        AppLifecycleStateNofity.statePaused("paused");
        break;
      case AppLifecycleState.hidden:
        AppLifecycleStateNofity.stateInactive("hidden");
        break;
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _quit();
    return AppExitResponse.cancel;
  }

  @override
  void didHaveMemoryPressure() {
    Log.w("memoryPressure");
  }

  @override
  Widget build(BuildContext context) {
    String schemeArg = processArgs.firstWhere((element) {
      final arg = element.trim();
      return arg.startsWith(SystemSchemeUtils.getClashSchemeWith()) ||
          arg.startsWith(SystemSchemeUtils.getClashMiSchemeWith());
    }, orElse: () => '');

    List<NavigatorObserver> observers = [];

    observers.add(AppRouteObserver.instance);

    return MultiProvider(
      providers: [ChangeNotifierProvider.value(value: Themes())],
      child: Consumer<Themes>(
        builder: (context, appTheme, _) {
          Provider.of<Themes>(
            context,
          ).setTheme(SettingManager.getConfig().ui.theme, false);
          Widget app = Shortcuts(
            shortcuts: const {
              SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
            },
            child: MaterialApp(
              navigatorKey: mclashNavigatorKey,

              debugShowCheckedModeBanner: false,
              locale: TranslationProvider.of(context).flutterLocale,
              supportedLocales: AppLocaleUtils.supportedLocales,
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              navigatorObservers: observers,
              home: startFailedReason != null
                  ? PopScope(
                      canPop: false,
                      onPopInvokedWithResult: (didPop, result) {
                        if (!didPop && Platform.isAndroid) {
                          MoveToBackgroundUtils.moveToBackground();
                        }
                      },
                      child: LaunchFailedScreen(
                        startFailedReason: startFailedReason!,
                        startFailedReasonDesc: startFailedReasonDesc,
                      ),
                    )
                  : MclashGate(launchUrl: schemeArg.trim()),
              builder: SettingManager.getConfig().ui.disableFontScaler
                  ? (context, widget) {
                      return MediaQuery(
                        data: MediaQuery.of(
                          context,
                        ).copyWith(textScaler: TextScaler.noScaling),
                        child: widget!,
                      );
                    }
                  : null,
              themeMode: appTheme.themeMode(),
              theme: appTheme.themeData(context),
              darkTheme: ThemeDataDark.theme(context),
            ),
          );

          return app;
        },
      ),
    );
  }

  @override
  void onWindowClose() async {
    Log.d("onWindowClose");
    if (await _shouldQuitOnWindowClose()) {
      await _quit();
      return;
    }
    await windowManager.hide();
    _windowVisibleForMac = false;
    AppLifecycleStateNofity.statePaused("close");
  }

  Future<bool> _shouldQuitOnWindowClose() async {
    try {
      final asked = await LocalStorage.read(kCloseActionAskedKey);
      if (asked == "true") {
        return await LocalStorage.read(kCloseActionQuitKey) == "true";
      }
      final ctx = mclashNavigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) {
        return false;
      }
      final minimize = await DialogUtils.showConfirmDialog(
        ctx,
        MclashI18n.t.trayShell.closeBody,
      );
      if (minimize == null) {
        return false;
      }
      await LocalStorage.write(kCloseActionAskedKey, "true");
      await LocalStorage.write(kCloseActionQuitKey, minimize ? "false" : "true");
      Log.i("onWindowClose: 用户选择 ${minimize ? "最小化到托盘" : "完全退出"}（已记住）");
      return !minimize;
    } catch (err) {
      Log.w("onWindowClose: 询问关闭行为失败 ${err.toString()}");
      return false;
    }
  }

  @override
  void onWindowMinimize() {
    _windowVisibleForMac = false;
    Log.d("onWindowMinimize");
    AppLifecycleStateNofity.statePaused("minimize");
  }

  @override
  void onWindowRestore() {
    _windowVisibleForMac = true;
    Log.d("onWindowRestore");
    AppLifecycleStateNofity.stateResumed("restore");
  }

  @override
  void onWindowFocus() {
    if (Platform.isMacOS) {
      if (!_windowVisibleForMac) {
        Log.d("onWindowFocus");
        _windowVisibleForMac = true;
        AppLifecycleStateNofity.stateResumed("restore");
      }
    }
  }

  void firstShowWindow(bool forceShow) {
    if (!PlatformUtils.isPC()) {
      return;
    }
    windowManager.waitUntilReadyToShow(null, () async {
      final settings = SettingManager.getConfig();
      if (Platform.isMacOS && settings.hideDockIcon) {
        FlutterVpnService.hideDockIcon(true);
      }
      if (forceShow || (Platform.isWindows && !settings.ui.hideAfterLaunch)) {
        await windowManager.show();
        onWindowRestore();
      }
    });
  }

  Future<void> _init() async {
    Biz.onEventExit = (() {
      _quit();
    });

    Biz.onEventVPNStateChanged = ((bool connected) {
      if (PlatformUtils.isPC()) {
        if (_trayGrey == !connected) {
          return;
        }
        _setTray(!connected, false, false);
        if (Platform.isMacOS && !connected) {
          _trafficOld = "";
          _speedOld = "";
          trayManager.setTitle("");
        }
      }
    });
    if (startFailedReason == null) {
      Biz.onEventInitHomeFinish.add(() {
        firstShowWindow(false);
      });

      await Biz.init(_launchAtStartup);
    } else {
      firstShowWindow(true);
    }
  }

  Future<void> _uninit() async {
    if (PlatformUtils.isPC()) {
      await windowManager.hide();
    }
    if (startFailedReason == null) {
      await Biz.uninit();
    }
    if (PlatformUtils.isPC()) {
      await trayManager.destroy();
    }
  }

  Future<void> _quit() async {
    try {
      await _uninit();
    } catch (err) {
      Log.w("quit: _uninit exception ${err.toString()}");
    }
    // ⚠️ 这里**不能**再调一次 VPNService.uninit()：上面的 Biz.uninit() 内部已经
    // 调过了（见 app/modules/biz.dart），而 stop 走的是串行队列、只在**并发**时合并
    // —— 串行两次会老老实实跑两遍（真机日志里就是结尾连续两条
    // "[perf] 断开：撤系统代理 + 停内核用时 ~4s"），退出要 4~8 秒，
    // 用户以为"没退出"就去强杀进程，反而把内核留成孤儿。
    Future.delayed(const Duration(seconds: 0), () async {
      await Log.uninit();
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    });
  }

  void _setTray(bool grey, bool destroy, bool quitIfFailed) {
    Future.delayed(const Duration(milliseconds: 300), () async {
      if (destroy) {
        await trayManager.destroy();
      }

      try {
        if (Platform.isWindows) {
          await trayManager.setIcon(
            grey ? 'assets/images/grey_tray.ico' : 'assets/images/tray.ico',
            isTemplate: false,
          );
        } else {
          await trayManager.setIcon(
            grey ? 'assets/images/grey_tray.png' : 'assets/images/tray.png',
            isTemplate: false,
          );
        }
        _trayGrey = grey;
      } catch (err, stacktrace) {
        Log.w("setIcon exception: ${err.toString()}");
        if (quitIfFailed) {
          Future.delayed(const Duration(milliseconds: 1000), () async {
            _quit();
          });
        }
      }
      await trayManager.setToolTip(AppUtils.getName());
    });
  }

  Future<void> _setTrayMenu(bool grey) async {
    if (!PlatformUtils.isPC()) {
      return;
    }
    final mode = ClashSettingManager.getConfigsMode();
    List<MenuItem> items = [
      if (grey) ...[
        MenuItem(key: kMenuConnect, label: "   ${t.meta.connect}   "),
      ],
      if (!grey) ...[
        MenuItem(key: kMenuDisconnect, label: "   ${t.meta.disconnect}   "),
      ],
      MenuItem.separator(),
      MenuItem.checkbox(
        key: kMenuModeRule,
        checked: mode == ClashConfigsMode.rule,
        label: "   ${t.meta.rule}   ",
      ),
      MenuItem.checkbox(
        key: kMenuModeGlobal,
        checked: mode == ClashConfigsMode.global,
        label: "   ${t.meta.global}   ",
      ),
      MenuItem.checkbox(
        key: kMenuModeDirect,
        checked: mode == ClashConfigsMode.direct,
        label: "   ${t.meta.direct}   ",
      ),
      MenuItem.separator(),
      MenuItem(key: kMenuOpen, label: "   ${t.main.tray.menuOpen}   "),
      MenuItem(key: kMenuExit, label: "   ${t.main.tray.menuExit}   "),
    ];
    _menu = Menu(items: items);
    await trayManager.setContextMenu(_menu!);
    // ignore: deprecated_member_use
    await trayManager.popUpContextMenu(bringAppToFront: true);
  }

  @override
  void onTrayIconMouseDown() async {
    if (await windowManager.isMinimized()) {
      await windowManager.restore();
    } else {
      await windowManager.show();
      onWindowRestore();
    }
  }

  @override
  void onTrayIconRightMouseDown() async {
    await _setTrayMenu(_trayGrey);
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    if (menuItem.key == kMenuConnect) {
      VpnActionHandler.vpnConnect?.call("menu", false);
    } else if (menuItem.key == kMenuDisconnect) {
      VpnActionHandler.vpnDisconnect?.call("menu", false);
    } else if (menuItem.key == kMenuModeRule) {
      await mclashSetMode(ClashConfigsMode.rule);
      menuItem.checked = true;
      _menu?.getMenuItem(kMenuModeGlobal)?.checked = false;
      _menu?.getMenuItem(kMenuModeDirect)?.checked = false;
      trayManager.setContextMenu(_menu!);
    } else if (menuItem.key == kMenuModeGlobal) {
      await mclashSetMode(ClashConfigsMode.global);
      menuItem.checked = true;
      _menu?.getMenuItem(kMenuModeRule)?.checked = false;
      _menu?.getMenuItem(kMenuModeDirect)?.checked = false;
      trayManager.setContextMenu(_menu!);
    } else if (menuItem.key == kMenuModeDirect) {
      await mclashSetMode(ClashConfigsMode.direct);
      menuItem.checked = true;
      _menu?.getMenuItem(kMenuModeRule)?.checked = false;
      _menu?.getMenuItem(kMenuModeGlobal)?.checked = false;
      trayManager.setContextMenu(_menu!);
    } else if (menuItem.key == kMenuExit) {
      await _quit();
    } else if (menuItem.key == kMenuOpen) {
      if (await windowManager.isMinimized()) {
        await windowManager.restore();
      } else {
        await windowManager.show();
        onWindowRestore();
      }
    }
  }
}
