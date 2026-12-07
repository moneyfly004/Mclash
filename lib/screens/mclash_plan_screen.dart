library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:mclash/app/utils/log.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/mf/mclash_account_info.dart';
import 'package:mclash/mf/mclash_account_service.dart';
import 'package:mclash/mf/mclash_api.dart';
import 'package:mclash/mf/mclash_plan_cache.dart';
import 'package:mclash/mf/mclash_payment.dart';
import 'package:mclash/screens/dialog_utils.dart';
import 'package:mclash/screens/payment/mclash_payment_sheet.dart';
import 'package:mclash/screens/theme_config.dart';
import 'package:mclash/screens/theme_define.dart';
import 'package:mclash/screens/widgets/framework.dart';
import 'package:mclash/screens/widgets/mclash_page_header.dart';

class MclashPlanScreen extends LasyRenderingStatefulWidget {
  const MclashPlanScreen({super.key});

  @override
  State<MclashPlanScreen> createState() => _MclashPlanScreenState();
}

class _MclashPlanScreenState extends LasyRenderingState<MclashPlanScreen> {
  bool _loading = true;
  String? _error;

  Map<String, dynamic>? _sub;
  List<Map<String, dynamic>> _plans = [];
  List<Map<String, dynamic>> _methods = [];

  int? _selectedPlanId;

  Map<String, dynamic>? _selectedMethod;

  @override
  void initState() {
    super.initState();
    MclashAccountService.instance.addListener(_onAccountChanged);
    unawaited(MclashAccountService.instance.refreshIfStale());
    unawaited(_loadFromCacheThenRefresh());
  }

  @override
  void dispose() {
    MclashAccountService.instance.removeListener(_onAccountChanged);
    super.dispose();
  }

  void _onAccountChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  /// 同一时刻只允许一轮加载（连点刷新 = N 倍请求）。
  bool _inFlight = false;

  /// 先渲染缓存（进页面立刻有内容），再后台静默刷新。
  ///
  /// 真机反馈："每次打开套餐购买都要重新拉后台配置，感觉很慢"。
  Future<void> _loadFromCacheThenRefresh() async {
    await MclashPlanCache.loadFromDisk();
    final cachedPlans = MclashPlanCache.packagesStale;
    final cachedMethods = MclashPlanCache.methodsStale;
    if (mounted && (cachedPlans?.isNotEmpty ?? false)) {
      setState(() {
        _plans = cachedPlans!;
        if (cachedMethods?.isNotEmpty ?? false) {
          _methods = cachedMethods!;
        }
        _selectedPlanId ??= _pickRecommendedId(_plans);
        _selectedMethod ??= _methods.isNotEmpty ? _methods.first : null;
        _loading = false;
      });
    }
    if (mounted && cachedPlans == null) {
      setState(() => _loading = true);
    }
    unawaited(MclashPlanCache.invalidate());
    await _load(silent: true);
  }

  int? _pickRecommendedId(List<Map<String, dynamic>> plans) {
    if (plans.isEmpty) {
      return null;
    }
    return ((plans.firstWhere(
              (p) => p["is_recommended"] == true,
              orElse: () => plans.first,
            )["id"])
            as num?)
        ?.toInt();
  }

  Future<void> _load({bool silent = false}) async {
    if (!mounted || _inFlight) {
      return;
    }
    _inFlight = true;
    final hadData = _plans.isNotEmpty;
    setState(() {
      _loading = !silent && !hadData;
    });
    try {
      Map<String, dynamic>? sub;
      List<Map<String, dynamic>> plans = [];
      List<Map<String, dynamic>> methods = [];

      await Future.wait([
        MclashApi.subscription().then((v) => sub = v).catchError((e) {
          Log.w("plan: subscription failed $e");
          return null;
        }),
        MclashApi.packages().then((v) => plans = v),
        MclashApi.availablePaymentMethods().then((v) => methods = v),
      ]);
      if (!mounted) {
        return;
      }
      setState(() {
        _sub = sub;
        _plans = plans;
        _methods = methods;
        // ⚠️ 必须复位：旧实现只写不复位，失败一次之后即使「重试」成功、数据已经
        // 拿到了，页面仍停在错误页（build 里 _error 优先），只能重启 App ——
        // 用户感知就是"套餐页打不开/特别慢"。订单页、设备页都做了复位，这里漏了。
        _error = null;
        _selectedPlanId ??= plans.isNotEmpty
            ? ((plans.firstWhere(
                        (p) => p["is_recommended"] == true,
                        orElse: () => plans.first,
                      )["id"])
                      as num?)
                  ?.toInt()
            : null;
        _selectedMethod ??= methods.isNotEmpty ? methods.first : null;
        _loading = false;
      });
      unawaited(MclashPlanCache.save(packages: plans, methods: methods));
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = "$e";
        _loading = false;
      });
    } finally {
      _inFlight = false;
    }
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
                title: t.meta.buyProfile,
                loading: _loading,
                onRefresh: () => _load(silent: true),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: _error != null
                    ? _buildError(t)
                    : ListView(
                        padding: const EdgeInsets.only(bottom: 24),
                        children: [
                          if (_sub != null) _buildCurrentSub(t, _sub!),
                          ..._buildPlans(t),
                          _buildMethods(t),
                          _buildCheckout(t),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCurrentSub(Translations t, Map<String, dynamic> sub) {
    // 与「我的」页/连接闸门同一口径：大小写、is_active、未知状态都按
    // MclashAccountInfo 的归一化规则判定。旧实现 `status == "active"` 逐字比较，
    // 服务端返回 "Active"/"ACTIVE" 时这里会显示成「禁用」——
    // 用户看到的就是「套餐显示无效」。
    final active = MclashAccountInfo(null, sub).isActive;
    final expire = sub["expire_time"]?.toString() ?? "";
    final remaining = (sub["remaining_days"] as num?)?.toInt() ?? 0;
    final used = (sub["upload"] as num?)?.toDouble() ?? 0;
    final used2 = (sub["download"] as num?)?.toDouble() ?? 0;
    final total = (sub["total"] as num?)?.toDouble() ?? 0;
    final usedGb = (used + used2) / (1024 * 1024 * 1024);

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: Text(
                    MclashApi.providerName.isNotEmpty
                        ? MclashApi.providerName
                        : t.meta.myProfiles,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: ThemeConfig.kFontWeightListItem,
                    ),
                  ),
                ),
                _pill(active ? t.meta.enable : t.meta.disable, active),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              expire.isEmpty
                  ? t.meta.none
                  : "$expire · ${t.meta.days} $remaining",
              style: const TextStyle(
                fontSize: 12,
                color: ThemeDefine.kColorGrey,
              ),
            ),
            if (total > 0) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: (usedGb * 1024 * 1024 * 1024 / total).clamp(0.0, 1.0),
                  minHeight: 4,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                "${usedGb.toStringAsFixed(1)} / "
                "${(total / (1024 * 1024 * 1024)).toStringAsFixed(0)} GB",
                style: const TextStyle(
                  fontSize: 12,
                  color: ThemeDefine.kColorGrey,
                ),
              ),
            ],
            const SizedBox(height: 14),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildPlans(Translations t) {
    if (_plans.isEmpty) {
      return [const SizedBox(height: 8)];
    }
    return [
      for (final p in _plans)
        Card(
          shape: _selectedPlanId == _asInt(p["id"])
              ? RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: const BorderSide(color: ThemeDefine.kColorBlue),
                )
              : null,
          child: InkWell(
            onTap: () => setState(() {
              _selectedPlanId = _asInt(p["id"]);
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          p["name"]?.toString() ?? "",
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: ThemeConfig.kFontWeightListItem,
                          ),
                        ),
                      ),
                      if (p["is_recommended"] == true)
                        Text(
                          t.planScreen.recommended,
                          style: const TextStyle(
                            fontSize: 12,
                            color: ThemeDefine.kColorBlue,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: "¥ ${_price(p["price"])}",
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: ThemeConfig.kFontWeightListItem,
                          ),
                        ),
                        TextSpan(
                          text: " / ${p["duration_days"] ?? 30} ${t.meta.days}",
                          style: const TextStyle(
                            fontSize: 12,
                            color: ThemeDefine.kColorGrey,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    "${p["duration_days"] ?? 30} ${t.meta.days} · "
                    "${p["device_limit"] ?? 1} ${t.planScreen.devices} · "
                    "${p["traffic_limit"] ?? "-"}",
                    style: const TextStyle(
                      fontSize: 12,
                      color: ThemeDefine.kColorGrey,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
    ];
  }

  Widget _buildMethods(Translations t) {
    if (_methods.isEmpty) {
      return const SizedBox.shrink();
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
        child: ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: _methods.length,
          separatorBuilder: (_, _) => const Divider(height: 1, thickness: 0.3),
          itemBuilder: (context, i) {
            final m = _methods[i];
            final payType = (m["pay_type"] ?? "").toString();
            final selected =
                payType == (_selectedMethod?["pay_type"] ?? "").toString();

            final label = _methodLabel(
              t,
              payType,
              (m["label"] ?? "").toString().trim(),
            );

            final isBalance = payType == "balance";
            final info = MclashAccountInfo(
              MclashAccountService.instance.dashboard,
              MclashAccountService.instance.subscription,
            );
            final plan = _plans.firstWhere(
              (p) => _asInt(p["id"]) == _selectedPlanId,
              orElse: () => const {},
            );
            final price =
                double.tryParse(plan["price"]?.toString() ?? "0") ?? 0;
            final notEnough = isBalance && info.balance < price;
            return ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                label,
                style: TextStyle(
                  color: selected ? ThemeDefine.kColorBlue : null,
                ),
              ),
              subtitle: isBalance
                  ? Text(
                      t.planScreen.balanceLabel(
                            amount: info.balance.toStringAsFixed(2),
                          ) +
                          (notEnough ? t.planScreen.balanceInsufficient : ""),
                      style: TextStyle(
                        fontSize: 12,
                        color: notEnough ? Colors.red : ThemeDefine.kColorGrey,
                      ),
                    )
                  : null,
              trailing: selected
                  ? const Icon(Icons.done, size: 20)
                  : const SizedBox(width: 20),
              onTap: () => setState(() => _selectedMethod = m),
            );
          },
        ),
      ),
    );
  }

  /// 支付通道名：已知通道用本地文案（英文界面下必须全英文），
  /// 未知通道透传服务端下发的 label（服务端原始数据不翻译）。
  static String _methodLabel(Translations t, String payType, String rawLabel) {
    switch (payType.trim().toLowerCase()) {
      case "balance":
        return t.planScreen.payBalance;
      case "alipay":
        return t.planScreen.payAlipay;
      case "wxpay":
      case "wechat":
        return t.planScreen.payWechat;
      case "codepay":
        return t.planScreen.payCodepay;
      case "codepay_alipay":
        return t.planScreen.payCodepayAlipay;
      case "codepay_wxpay":
      case "codepay_wechat":
        return t.planScreen.payCodepayWechat;
      case "epay_alipay":
        return t.planScreen.payEpayAlipay;
      case "epay_wxpay":
        return t.planScreen.payEpayWechat;
      case "stripe":
        return t.planScreen.payStripe;
      case "paypal":
        return t.planScreen.payPaypal;
      case "usdt_trc20":
        return t.planScreen.payUsdtTrc20;
      case "usdt":
      case "crypto":
        return t.planScreen.payUsdt;
    }
    if (rawLabel.isNotEmpty) {
      return rawLabel;
    }
    final key = payType.trim();
    return key.isEmpty ? t.planScreen.payOnline : key;
  }

  Widget _buildCheckout(Translations t) {
    final plan = _plans.firstWhere(
      (p) => _asInt(p["id"]) == _selectedPlanId,
      orElse: () => const {},
    );
    final price = double.tryParse(plan["price"]?.toString() ?? "0") ?? 0;
    final payable = price;
    final canPay = _selectedPlanId != null && _selectedMethod != null;

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
        child: Row(
          children: [
            Text(t.planScreen.total, style: const TextStyle(fontSize: 12.5)),
            const SizedBox(width: 6),
            Text(
              "¥${payable.toStringAsFixed(2)}",
              style: const TextStyle(
                fontSize: 17,
                fontWeight: ThemeConfig.kFontWeightListItem,
              ),
            ),
            const Spacer(),
            ElevatedButton(
              onPressed: canPay ? () => _pay(payable) : null,
              child: Text(t.planScreen.payNow),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pay(double amount) async {
    final t = Translations.of(context);
    try {
      final order = await MclashApi.createOrder(
        _selectedPlanId!,
        couponCode: "",
      );
      if (order == null) {
        return;
      }
      final orderNo = order["order_no"]?.toString() ?? "";
      final orderId = (order["id"] as num?)?.toInt();
      if (orderNo.isEmpty) {
        return;
      }

      final payType = (_selectedMethod?["pay_type"] ?? "").toString();
      final methodId = (_selectedMethod?["id"] as num?)?.toInt();

      String payUrl = "";
      if (payType == "balance") {
        if (!mounted) {
          return;
        }
        final ok = await showMclashPaymentSheet(
          context,
          orderNo: orderNo,
          amount: amount,
          payWithBalance: true,
        );
        if (ok != true) {
          await _cancelDraftOrder(orderNo);
          return;
        }
      } else {
        if (orderId == null || methodId == null) {
          throw MclashApiError(t.planScreen.errIncompleteOrder, 0);
        }
        final r = await MclashApi.createPayment(
          orderId: orderId,
          paymentMethodId: methodId,
          isMobile: Platform.isAndroid,
        );
        payUrl = MclashPay.payloadOf(r);
        if (!mounted) {
          return;
        }
        final channel = MclashPay.classify(
          payUrl,
          payType: payType,
          mode: (r?["payment_mode"] ?? "").toString(),
        );
        final ok = await showMclashPaymentSheet(
          context,
          orderNo: orderNo,
          amount: amount,
          qrCode: payUrl,
          methodName: (_selectedMethod?["name"] ?? "").toString(),
          channel: channel,
          openInBrowser: MclashPay.shouldOpenInBrowser(channel),
        );
        if (ok != true) {
          await _cancelDraftOrder(orderNo);
          return;
        }
      }

      await _load(silent: true);
    } catch (e) {
      if (!mounted) {
        return;
      }
      await DialogUtils.showAlertDialog(context, MclashPay.friendlyError(e));
    }
  }

  Future<void> _cancelDraftOrder(String orderNo) async {
    try {
      await MclashApi.cancelOrder(orderNo);
      Log.i("套餐页: 已取消未支付的订单 $orderNo");
    } catch (e) {
      Log.w("套餐页: 取消订单 $orderNo 失败 $e");
    }
  }

  Widget _buildError(Translations t) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              _error ?? "",
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, color: Colors.red),
            ),
            const SizedBox(height: 16),
            ElevatedButton(onPressed: _load, child: Text(t.planScreen.retry)),
          ],
        ),
      ),
    );
  }

  static int? _asInt(dynamic v) => v is num ? v.toInt() : int.tryParse("$v");

  static String _price(dynamic v) {
    final d = double.tryParse("$v") ?? 0;
    var s = d.toStringAsFixed(2);
    if (s.contains(".")) {
      s = s.replaceAll(RegExp(r"0+$"), "").replaceAll(RegExp(r"\.$"), "");
    }
    return s.isEmpty ? "0" : s;
  }

  Widget _pill(String text, bool ok) {
    final color = ok ? ThemeDefine.kColorGreenBright : Colors.red;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(text, style: TextStyle(fontSize: 11, color: color)),
    );
  }
}
