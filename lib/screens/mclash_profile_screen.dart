
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mclash/screens/group_helper.dart';
import 'package:mclash/app/modules/auto_update_manager.dart';
import 'package:mclash/app/modules/setting_manager.dart';
import 'package:mclash/app/modules/clash_setting_manager.dart';
import 'package:mclash/app/modules/zashboard.dart';
import 'package:mclash/app/modules/profile_manager.dart';
import 'package:mclash/app/utils/app_utils.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/mf/mclash_account_info.dart';
import 'package:mclash/app/local_services/vpn_service.dart';
import 'package:mclash/mf/cboard_client.dart';
import 'package:mclash/mf/mclash_account_service.dart';
import 'package:mclash/mf/mclash_data_cleaner.dart';
import 'package:mclash/mf/mclash_heartbeat_service.dart';
import 'package:mclash/mf/mclash_api.dart';
import 'package:mclash/mf/mclash_entitlement.dart';
import 'package:mclash/mf/mclash_nodes_store.dart';
import 'package:mclash/mf/mclash_subscription_service.dart';
import 'package:mclash/screens/devices/mclash_devices_screen.dart';
import 'package:mclash/screens/dialog_utils.dart';
import 'package:mclash/screens/net_check_screen.dart';
import 'package:mclash/screens/mclash_orders_screen.dart';
import 'package:mclash/screens/profiles_board_screen.dart';
import 'package:mclash/screens/mclash_change_password_screen.dart';
import 'package:mclash/screens/mclash_update_prompt.dart';
import 'package:mclash/screens/mclash_tun_setting.dart';
import 'package:mclash/screens/about_screen.dart';
import 'package:mclash/screens/mclash_log_screen.dart';
import 'package:mclash/screens/theme_config.dart';
import 'package:mclash/screens/theme_define.dart';
import 'package:mclash/screens/webview_helper.dart';
import 'package:mclash/screens/widgets/framework.dart';
import 'package:mclash/screens/widgets/mclash_page_header.dart';

class MclashProfileScreen extends LasyRenderingStatefulWidget {
  const MclashProfileScreen({super.key});

  @override
  State<MclashProfileScreen> createState() => _MclashProfileScreenState();
}

/// 「账号信息读取失败」的哨兵：`_load()` 里拿不到 context，先落哨兵，
/// 展示时再按当前语言取文案（见 `_MclashProfileScreenState._errorText`）。
const String kProfileLoadFailedMarker = "__profile_load_failed__";

class _MclashProfileScreenState extends LasyRenderingState<MclashProfileScreen>
    with WidgetsBindingObserver {
  bool _loading = true;
  Map<String, dynamic>? _dash;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    MclashAccountService.instance.addListener(_onAccountChanged);
    _load();
  }

  @override
  void dispose() {
    MclashAccountService.instance.removeListener(_onAccountChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onAccountChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {

    if (state == AppLifecycleState.resumed) {
      _load(silent: true);
    }
  }

  Future<void> _load({bool silent = false}) async {
    if (!mounted) {
      return;
    }
    final hadData = _dash != null;
    setState(() {
      _loading = !silent && !hadData;
    });
    try {
      Map<String, dynamic>? dash;
      await Future.wait([
        MclashApi.dashboard().then((v) => dash = v).catchError((e) {
          Log.w("profile: dashboard failed $e");
          return null;
        }),
        MclashAccountService.instance.refresh(),
      ]);
      if (!mounted) {
        return;
      }
      setState(() {
        if (dash != null) {
          _dash = dash;
          _error = null;
        } else if (!hadData) {
          // 接口暂时不可用（网络抖动 / 更新后刚启动）时，先回退到本地账号缓存：
          // loadCache() 启动时已把 account_cache.json 回填进账号服务。以前这里
          // 直接报「账号信息读取失败：登录可能已过期或网络不通」，于是一次普通的
          // 网络抖动就满屏报错；有缓存时应该照常展示，等下次刷新成功再覆盖。
          final cached = MclashAccountService.instance.dashboard;
          if (cached != null) {
            _dash = cached;
            _error = null;
          } else {
            // 文案要走 i18n（设置英文就是英文），而这里拿不到 context：
            // 先落一个哨兵，真正显示时再按当前语言取（见 _errorText）。
            _error = kProfileLoadFailedMarker;
          }
        } else {
          Log.w("profile: 刷新失败，保留上一次的数据");
        }
        _loading = false;
      });
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        if (!hadData) {
          final cached = MclashAccountService.instance.dashboard;
          if (cached != null) {
            _dash = cached;
            _error = null;
          } else {
            _error = "$e";
          }
        } else {
          Log.w("profile: 刷新异常，保留上一次的数据 $e");
        }
        _loading = false;
      });
    }
  }

  /// 错误文案：哨兵 → 当前语言的「读取失败」；其它情况原样显示（多为异常文本）。
  String _errorText(Translations t) {
    final err = _error;
    if (err == null) {
      return "";
    }
    return err == kProfileLoadFailedMarker ? t.meScreen.loadFailed : err;
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: PreferredSize(preferredSize: Size.zero, child: AppBar()),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 20, 0, 0),
          child: Column(
            children: [
              MclashPageHeader(
                title: t.meta.user,
                loading: _loading,
                onRefresh: () => _load(silent: true),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    if (_error != null) _buildError(),

                    _buildAccountCard(t),
                    _buildSettingsCard(t),
                    _buildToolsCard(t),
                    _buildLogout(t),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAccountCard(Translations t) {
    final info = MclashAccountInfo(
      _dash,
      MclashAccountService.instance.subscription,
    );
    final active = info.isActive;
    final username = info.username.isNotEmpty
        ? info.username
        : (ProfileManager.getCurrent()?.getShowName() ?? "Mclash");
    final email = _dash?["email"]?.toString() ?? MclashApi.account;

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [

            const SizedBox(height: 14),
            Text(
              username,
              style: const TextStyle(
                fontSize: 17,
                fontWeight: ThemeConfig.kFontWeightListItem,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              email,
              style: const TextStyle(
                fontSize: 12,
                color: ThemeDefine.kColorGrey,
              ),
            ),
            const Divider(height: 24, thickness: 0.3),
            Row(
              children: [
                Text(t.meScreen.accountBalance, style: const TextStyle(fontSize: 15)),
                const Spacer(),
                Text(
                  "¥ ${info.balance.toStringAsFixed(2)}",
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: ThemeConfig.kFontWeightListItem,
                  ),
                ),
              ],
            ),
            const Divider(height: 24, thickness: 0.3),

            Row(
              children: [
                Expanded(
                  child: Text(
                    info.planName.isNotEmpty ? info.planName : t.meta.none,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: ThemeConfig.kFontWeightListItem,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: (active ? ThemeDefine.kColorGreenBright : Colors.red)
                        .withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    active ? t.meta.enable : t.meta.disable,
                    style: TextStyle(
                      fontSize: 11,
                      color: active
                          ? ThemeDefine.kColorGreenBright
                          : Colors.red,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                _cell(info.expireDate.isEmpty ? "-" : info.expireDate, t.meScreen.expireAt),
                _cell(
                  info.remainingDays == null ? "-" : "${info.remainingDays}",
                  t.meScreen.remainingDays,
                ),
                _cell(info.deviceText ?? "-", t.meScreen.deviceCount),
              ],
            ),
            const SizedBox(height: 6),
            const Divider(height: 1, thickness: 0.3),

            _row(
              t.meScreen.myOrders,
              trailing: const Icon(Icons.chevron_right, size: 20),
              onTap: () => _push(const MclashOrdersScreen()),
            ),
            _row(
              t.meScreen.deviceManagement,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    info.deviceText ?? "-",
                    style: const TextStyle(
                      fontSize: 12,
                      color: ThemeDefine.kColorGrey,
                    ),
                  ),
                  const Icon(Icons.chevron_right, size: 20),
                ],
              ),
              onTap: () => _push(const MclashDevicesScreen()),
            ),
            _row(
              t.meScreen.changePassword,
              trailing: const Icon(Icons.chevron_right, size: 20),
              onTap: () => _push(const MclashChangePasswordScreen()),
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }

  Widget _buildSettingsCard(Translations t) {
    final rows = <Widget>[
      _settingRow(
        t.meta.settingApp,
        Icons.settings,
        () => GroupHelper.showAppSettings(context),
      ),
      _settingRow(
        t.meta.settingCore,
        Icons.settings,
        () => GroupHelper.showClashSettings(context),
      ),
      _settingRow(
        t.meta.log,
        Icons.article_outlined,
        _openLog,
      ),

      _settingRow(
        t.meta.backupAndSync,
        Icons.cloud_sync_outlined,
        () => GroupHelper.showBackupAndSync(context),
      ),

      if (PlatformUtils.isPC())
        _settingRow(
          t.meScreen.clearLocalData,
          Icons.delete_forever_outlined,
          _clearLocalData,
        ),

      if (SettingManager.getConfig().devMode)
        _settingRow(
          t.meScreen.profileManagementDev,
          Icons.developer_mode,
          () => _push(const ProfilesBoardScreen()),
        ),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: rows.length,
          separatorBuilder: (_, _) => const Divider(height: 1, thickness: 0.3),
          itemBuilder: (_, i) => rows[i],
        ),
      ),
    );
  }

  Widget _buildToolsCard(Translations t) {
    final versionCheck = AutoUpdateManager.getVersionCheck();
    final rows = <Widget>[
      _settingRow(
        t.meta.board,
        Icons.dashboard_outlined,
        _openBoard,
      ),
      _settingRow(
        t.meta.networkCheck,
        Icons.network_check_outlined,
        () => _push(const NetCheckScreen()),
      ),
      if (versionCheck.newVersion)
        _settingRow(
          t.meta.hasNewVersion(p: versionCheck.version),
          Icons.fiber_new_outlined,
          () => GroupHelper.newVersionUpdate(context),
          iconColor: Colors.red,
        ),
      if (PlatformUtils.isPC())
        _settingRow(
          t.meScreen.tunAdapter,
          Icons.lan_outlined,
          () => MclashTunSetting.show(context),
          trailingText: MclashTunSetting.label(
            SettingManager.getConfig().tunMode,
            context,
          ),
          subtitle: MclashTunSetting.description(
            SettingManager.getConfig().tunMode,
            context,
          ),
        ),
      _settingRow(
        t.meScreen.checkUpdate,
        Icons.system_update_alt_outlined,
        () => MclashUpdatePrompt.checkManually(context),
        trailingText: AppUtils.getBuildinVersion(),
      ),
      _settingRow(
        t.meta.about,
        Icons.info,
        () => _push(const AboutScreen()),
      ),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: rows.length,
          separatorBuilder: (_, _) => const Divider(height: 1, thickness: 0.3),
          itemBuilder: (_, i) => rows[i],
        ),
      ),
    );
  }

  Future<void> _openBoard() async {
    final tcontext = Translations.of(context);
    final setting = SettingManager.getConfig();
    if (setting.boardOnline && setting.boardUrl.isNotEmpty) {
      final uri = Uri.tryParse(setting.boardUrl);
      if (uri == null) {
        await DialogUtils.showAlertDialog(
          context,
          "${tcontext.meta.urlInvalid}:${setting.boardUrl}",
          withVersion: true,
        );
        return;
      }
      final shortUrl = Uri(
        scheme: uri.scheme,
        userInfo: uri.userInfo,
        host: uri.host,
        port: uri.port,
      );
      final secret = ClashSettingManager.getConfig().Secret ?? "";
      final url =
          '${shortUrl.toString()}/?hostname=127.0.0.1&port=${ClashSettingManager.getControlPort()}&secret=$secret&http=true';
      if (!mounted) {
        return;
      }
      await WebviewHelper.loadUrl(
        context,
        url,
        "onlineboard",
        title: tcontext.meta.board,
        inappWebViewOpenExternal: true,
      );
      return;
    }
    if (!await VPNService.getStarted()) {
      if (!mounted) {
        return;
      }
      final go = await DialogUtils.showConfirmDialog(
        context,
        t.meScreen.boardNoKernel,
      );
      if (go != true || !mounted) {
        return;
      }
    }
    final result = await Zashboard.start();
    if (!mounted) {
      return;
    }
    if (result.error != null) {
      await DialogUtils.showAlertDialog(
        context,
        result.error!.message,
        withVersion: true,
      );
      return;
    }
    final url = result.data!;
    await WebviewHelper.loadUrl(
      context,
      url,
      "board",
      title: tcontext.meta.board,
      inappWebViewOpenExternal: false,
      useInappWebViewForPC: false,
    );
    if (PlatformUtils.isPC() && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 4),
          content: Text(t.meScreen.boardOpened),
        ),
      );
    }
    MclashNodesStore.instance.notifyCurrentMaybeChanged();
    if (PlatformUtils.isMobile()) {
      await Zashboard.stop();
    }
  }

  Widget _buildLogout(Translations t) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: InkWell(
          onTap: _confirmLogout,
          child: SizedBox(
            height: 56,
            child: Center(
              child: Text(
                t.meta.quit,
                style: const TextStyle(fontSize: 15, color: Colors.red),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmLogout() async {
    final ok = await DialogUtils.showConfirmDialog(context, t.meScreen.logoutConfirm);
    if (ok != true || !mounted) {
      return;
    }
    // 退出前先作废进行中的订阅同步：否则它会在登出后继续写账号订阅/重启内核，
    // 把刚退出的账号又「复活」回来。
    MclashSubscriptionService.cancelInflight();
    var loggedOut = false;
    try {
      await MclashApi.logout();
      loggedOut = true;
    } catch (e) {
      Log.w("MclashProfile: 服务端退出失败，改为本地强制退出 $e");
    }
    if (!loggedOut) {
      // 服务端请求失败（断网/令牌已失效）也要让用户退得掉：清掉本地会话与缓存。
      try {
        await MclashAccountService.instance.forceSignOutLocally("用户主动退出");
      } catch (_) {}
    }
    // 光清会话不够：账号缓存还会把套餐/到期信息喂给界面，看起来像「没退出去」。
    try {
      await MclashAccountService.instance.clearLocalCache();
    } catch (_) {}
    // 授权租约是按设备签的：不清掉的话，换账号后旧账号的「已校验/到期」结论
    // 会继续套在新账号上（表现为换了账号仍提示套餐状态异常）。
    try {
      await MclashEntitlement.clearLease();
    } catch (_) {}
    MclashHeartbeatService.instance.stop();
    SettingManager.save();
    // 会话可能本来就已失效（更新后 token 过期）：gate 靠 sessionChanges 切页面，
    // 但它只在值变化时触发；这里显式把状态压成「未登录」，保证一定回到登录页。
    if (CBoardClient.sessionChanges.value) {
      CBoardClient.sessionChanges.value = false;
    }
    if (!mounted) {
      return;
    }
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  Future<void> _openLog() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        settings: MclashLogScreen.routeSettings(),
        builder: (_) => const MclashLogScreen(),
      ),
    );
  }

  Future<void> _clearLocalData() async {
    final t = Translations.of(context);
    final items = MclashDataCleaner.items.map((e) => "· $e").join("\n");
    final dataDir = await MclashDataCleaner.dataDir();
    if (!mounted) {
      return;
    }
    final first = await DialogUtils.showConfirmDialog(
      context,
      t.clearData.confirmBody(items: items, dir: dataDir),
    );
    if (first != true || !mounted) {
      return;
    }
    final second = await DialogUtils.showConfirmDialog(
      context,
      t.clearData.confirmAgain,
    );
    if (second != true || !mounted) {
      return;
    }

    try {
      await VPNService.stop();
      await VPNService.restoreSystemProxy();
    } catch (e) {
      Log.w("清除数据前断开连接失败（忽略）$e");
    }
    try {
      await VPNService.setLaunchAtStartup(false);
    } catch (e) {
      Log.w("清除数据前关闭开机自启失败（忽略）$e");
    }
    // 删目录前先作废会话并停掉定时任务：
    //  · 移动端会话不在 profileDir 下（Keystore/Keychain），由 clearAll 单独删；
    //  · 还在路上的 token 刷新/心跳/账号刷新若在清理后才完成，会把刚清掉的
    //    会话或账号缓存又写回磁盘（用户看到「清完还是登录状态」）。
    MclashSubscriptionService.cancelInflight();
    MclashHeartbeatService.instance.stop();
    MclashAccountService.instance.stop();
    try {
      await CBoardSessionStore.clear();
    } catch (e) {
      Log.w("清除数据前作废登录会话失败（忽略）$e");
    }
    try {
      final removed = await MclashDataCleaner.clearAll();
      final dir = await MclashDataCleaner.dataDir();
      if (!mounted) {
        return;
      }
      await DialogUtils.showAlertDialog(
        context,
        t.clearData.clearedNotice(count: removed, dir: dir),
      );
    } catch (e) {
      if (!mounted) {
        return;
      }
      await DialogUtils.showAlertDialog(
        context,
        t.clearData.clearFailed(error: e),
      );
    }
  }

  Widget _buildError() => Padding(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
    child: Card(
      color: Colors.red.withValues(alpha: 0.06),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.error_outline, size: 16, color: Colors.red),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _errorText(t),
                    style: const TextStyle(fontSize: 13, color: Colors.red),
                  ),
                ),
              ],
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    key: const ValueKey("profile-retry"),
                    onPressed: _loading ? null : _load,
                    child: Text(t.meScreen.retry),
                  ),
                  // 旧 token 已失效时「重试」永远失败：给一条明确的
                  // 「重新登录」出口，避免用户卡在破页面里无路可走。
                  TextButton(
                    key: const ValueKey("profile-relogin"),
                    onPressed: _loading
                        ? null
                        : () async {
                            await MclashApi.logout();
                          },
                    child: const Text("重新登录"),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _cell(String value, String label) => Expanded(
    child: Column(
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: ThemeConfig.kFontWeightListItem,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 3),
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: ThemeDefine.kColorGrey),
        ),
      ],
    ),
  );

  Widget _row(
    String title, {
    required Widget trailing,
    required VoidCallback onTap,
  }) =>
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(title, style: const TextStyle(fontSize: 15)),
        trailing: trailing,
        onTap: onTap,
      );

  Widget _settingRow(
    String title,
    IconData icon,
    VoidCallback onTap, {
    Color? iconColor,
    String? trailingText,
    String? subtitle,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon, size: 20, color: iconColor),
    title: Text(title, style: const TextStyle(fontSize: 15)),
    subtitle: subtitle == null
        ? null
        : Text(
            subtitle,
            style: const TextStyle(
              fontSize: 11,
              height: 1.3,
              color: ThemeDefine.kColorGrey,
            ),
          ),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (trailingText != null && trailingText.isNotEmpty)
          Text(
            trailingText,
            style: const TextStyle(
              fontSize: 13,
              color: ThemeDefine.kColorGrey,
            ),
          ),
        const Icon(Icons.chevron_right, size: 20),
      ],
    ),
    onTap: onTap,
  );

  void _push(Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }
}
