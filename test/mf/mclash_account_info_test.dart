import 'package:flutter_test/flutter_test.dart';
import 'package:mclash/mf/mclash_account_info.dart';

void main() {
  Map<String, dynamic> realDashboard() => {
    "username": "454487210",
    "balance": 100000.87,
    "has_subscription": true,
    "device_count": 10,
    "node_online": 297,
    "node_total": 560,
    "order_count": 38,
    "discount_rate": 0,
    "level_name": "",
    "subscription": {
      "id": 2,
      "package_id": 6,
      "device_limit": 500,
      "current_devices": 10,
      "is_active": true,
      "status": "active",
      "expire_time": "2028-06-25T12:44:45Z",
    },
  };

  Map<String, dynamic> realSubscription() => {
    "id": 2,
    "package_id": 6,
    "package_name": "test",
    "days_remaining": 648,
    "expire_at": "2028-06-25",
    "expire_time": "2028-06-25T12:44:45Z",
    "device_limit": 500,
    "current_devices": 10,
    "is_active": true,
    "status": "active",
    "subscription_url": "https://example.invalid/sub",
    "token_clash_url": "https://example.invalid/clash",
  };

  group('真实字段映射（回归：到期/剩余/设备全显示「—」）', () {
    test('套餐名读 package_name', () {
      final i = MclashAccountInfo(realDashboard(), realSubscription());
      expect(i.planName, "test");
    });

    test('剩余天数读 days_remaining', () {
      expect(
        MclashAccountInfo(realDashboard(), realSubscription()).remainingDays,
        648,
      );
    });

    test('到期时间读 expire_at（取到日期，不带时间）', () {
      final i = MclashAccountInfo(realDashboard(), realSubscription());
      expect(i.expireDate, "2028-06-25");
    });

    test('设备数读 current_devices / device_limit', () {
      final i = MclashAccountInfo(realDashboard(), realSubscription());
      expect(i.deviceUsed, 10);
      expect(i.deviceLimit, 500);
      expect(i.deviceText, "10 / 500");
    });

    test('只有 dashboard 时也能显示（设备用 device_count、到期用内嵌 subscription）', () {
      final i = MclashAccountInfo(realDashboard(), null);
      expect(i.deviceUsed, 10, reason: 'dashboard.device_count 作兜底');
      expect(i.deviceLimit, 500, reason: 'dashboard.subscription.device_limit');
      expect(i.expireDate, "2028-06-25", reason: '内嵌 subscription.expire_time');
      expect(i.username, "454487210");
      expect(i.balance, closeTo(100000.87, 0.001));
      expect(i.nodeOnline, 297);
      expect(i.nodeTotal, 560);
    });

    test('只有订阅、没有 dashboard 时同样可用（缓存只剩一半也不能变「—」）', () {
      final i = MclashAccountInfo(null, realSubscription());
      expect(i.planName, "test");
      expect(i.remainingDays, 648);
      expect(i.expireDate, "2028-06-25");
      expect(i.deviceText, "10 / 500");
      expect(i.isActive, isTrue);
    });

    test('完全没有数据时给出 null/空串，让 UI 显示占位而不是 0', () {
      final i = MclashAccountInfo(null, null);
      expect(i.hasData, isFalse);
      expect(i.planName, isEmpty);
      expect(i.expireDate, isEmpty);
      expect(i.remainingDays, isNull);
      expect(i.deviceText, isNull);
      expect(i.deviceUsed, isNull);
    });
  });

  group('可用性判定', () {
    test('is_active=false 视为不可用', () {
      final sub = realSubscription()..["is_active"] = false;
      expect(MclashAccountInfo(realDashboard(), sub).isActive, isFalse);
    });

    test('status 非 active（如 disabled）不被当成可用', () {
      final sub = realSubscription()
        ..["is_active"] = false
        ..["status"] = "disabled";
      final i = MclashAccountInfo(realDashboard(), sub);
      expect(i.isActive, isFalse);
      expect(i.status, "disabled");
    });

    test('两处都没有 is_active 时退回 status', () {
      Map<String, dynamic> dashNoActive() {
        final d = realDashboard();
        (d["subscription"] as Map).remove("is_active");
        return d;
      }

      final sub = realSubscription()..remove("is_active");
      expect(MclashAccountInfo(dashNoActive(), sub).isActive, isTrue);

      final sub2 = realSubscription()
        ..remove("is_active")
        ..["status"] = "expired";
      expect(MclashAccountInfo(dashNoActive(), sub2).isActive, isFalse);
    });

    test('状态大小写不敏感：ACTIVE/Active 不能被判成「套餐无效」', () {
      for (final v in ['ACTIVE', 'Active', ' active ', 'Enabled', 'NORMAL']) {
        final sub = realSubscription()
          ..remove('is_active')
          ..['status'] = v;
        final i = MclashAccountInfo(null, sub);
        expect(i.isActive, isTrue, reason: 'status=$v 应视为可用');
        expect(i.isExplicitlyDisabled, isFalse, reason: 'status=$v 不能被判成停用');
      }
    });

    test('未知状态不误判：既不拦连接也不显示「已禁用」', () {
      final sub = realSubscription()
        ..remove('is_active')
        ..['status'] = 'weird-unknown';
      final i = MclashAccountInfo(null, sub);
      expect(i.isActive, isTrue, reason: '未知状态按可用处理（服务端订阅内容兜底）');
      expect(i.isExplicitlyDisabled, isFalse);
      expect(i.isExplicitlyExpired, isFalse);
    });

    test('明确停用/到期仍然认得出来（含中文取值）', () {
      for (final v in ['disabled', 'DISABLED', 'suspended', 'banned', '停用']) {
        final sub = realSubscription()
          ..remove('is_active')
          ..['status'] = v;
        final i = MclashAccountInfo(null, sub);
        expect(i.isExplicitlyDisabled, isTrue, reason: 'status=$v 是明确停用');
        expect(i.isActive, isFalse, reason: 'status=$v 不可用');
      }
      for (final v in ['expired', 'EXPIRED', 'overdue', '已过期']) {
        final sub = realSubscription()
          ..remove('is_active')
          ..['status'] = v;
        final i = MclashAccountInfo(null, sub);
        expect(i.isExplicitlyExpired, isTrue, reason: 'status=$v 是明确到期');
        expect(i.isActive, isFalse);
      }
    });

    test('has_subscription=false 时也认得出来', () {
      final dash = realDashboard()..["has_subscription"] = false;
      expect(MclashAccountInfo(dash, realSubscription()).hasSubscription, isFalse);
    });
  });
}
