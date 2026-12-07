import 'dart:async';

import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/app/modules/auto_update_manager.dart';
import 'package:mclash/app/modules/clash_setting_manager.dart';
import 'package:mclash/mf/mclash_data_cleaner.dart';
import 'package:mclash/app/modules/profile_manager.dart';
import 'package:mclash/app/modules/profile_patch_manager.dart';
import 'package:mclash/app/modules/diversion_template_manager.dart';

import 'package:mclash/app/utils/app_lifecycle_state_notify.dart';
import 'package:mclash/app/utils/log.dart';

class Biz {
  static final List<void Function()> onEventInitFinish = [];
  static final List<void Function()> onEventInitHomeFinish = [];
  static final List<void Function()> onEventInitAllFinish = [];
  static final List<Function(String traffic, String speed)>
  onEventTrafficChanged = [];

  static bool _initFinish = false;
  static bool _initHomeFinish = false;

  static void Function()? onEventExit;
  static void Function(bool)? onEventVPNStateChanged;
  static void Function(String)? onEventSingletonInstance;

  static Future<void> init(bool launchAtStartup) async {
    unawaited(MclashDataCleaner.removeLegacyFiles());
    await ClashSettingManager.init();
    await ProfileManager.init();
    await ProfilePatchManager.init();
    await DiversionTemplateManager.init();
    await VPNService.init();
    // 上一次异常退出（崩溃 / macOS Cmd+Q 被系统直接终止 / 强制结束进程）时，
    // 系统代理可能仍指着已经死掉的本机端口 → 浏览器和几乎所有 App 都"连不上网"。
    // 内核此刻一定没在跑，先把残留的系统代理还原；随后的连接流程会按需重新设置。
    // （这个函数长期存在却没被调用过，等于自愈能力是死代码。）
    await restoreSystemProxyIfStale();

    for (var callback in onEventInitFinish) {
      callback();
    }
    _initFinish = true;
    Log.d("initFinish");
    initAllFinish();

    AppLifecycleStateNofity.init();
  }

  static Future<void> uninit() async {
    await AutoUpdateManager.uninit();
    AppLifecycleStateNofity.uninit();

    await VPNService.uninit();
    await ProfilePatchManager.uninit();
    await ProfileManager.uninit();
    await DiversionTemplateManager.uninit();
    await ClashSettingManager.uninit();
  }

  static Future<void> restoreSystemProxyIfStale() async {
    try {
      if (!VPNService.getSupportSystemProxy()) {
        return;
      }
      if (await VPNService.getStarted()) {
        return;
      }
      // VPNService.init() 的 stop() 已经做过一次启动清理（会 fork 多个 networksetup，
      // 重复执行既慢又刷屏）→ 直接跳过；异常退出留下的残留它也已经收掉了。
      if (VPNService.launchProxyCleanupDone) {
        return;
      }
      await VPNService.restoreSystemProxy(reason: "启动清理");
    } catch (e) {
      Log.w("Biz: 启动清理系统代理失败（忽略）$e");
    }
  }

  static void clearCache() {}

  static void initHomeFinish() {
    for (var callback in onEventInitHomeFinish) {
      callback();
    }
    _initHomeFinish = true;
    Log.d("initHomeFinish");
    initAllFinish();
  }

  static void initAllFinish() {
    if (_initFinish && _initHomeFinish) {
      Log.d("initAllFinish");
      for (var callback in onEventInitAllFinish) {
        callback();
      }
    }
  }

  static void quit() {
    Future.delayed(const Duration(milliseconds: 10), () {
      if (onEventExit != null) {
        onEventExit!();
      }
    });
  }

  static void vpnStateChanged(bool isConnected) {
    if (onEventVPNStateChanged != null) {
      onEventVPNStateChanged!(isConnected);
    }
  }

  static void trafficChanged(String traffic, String speed) {
    for (var callback in onEventTrafficChanged) {
      callback(traffic, speed);
    }
  }
}
