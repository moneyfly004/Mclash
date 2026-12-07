
library;

class MclashAccountInfo {
  MclashAccountInfo(this.dashboard, this.subscription);

  final Map<String, dynamic>? dashboard;

  final Map<String, dynamic>? subscription;

  Map<String, dynamic>? get _inner {
    final s = dashboard?["subscription"];
    return s is Map ? s.map((k, v) => MapEntry(k.toString(), v)) : null;
  }

  Map<String, dynamic>? _first(String key) {
    for (final m in [subscription, _inner, dashboard]) {
      if (m != null && m[key] != null) {
        return m;
      }
    }
    return null;
  }

  String _str(String key) => _first(key)?[key]?.toString().trim() ?? "";

  int? _int(String key) {
    final v = _first(key)?[key];
    if (v is num) {
      return v.toInt();
    }
    return int.tryParse(v?.toString() ?? "");
  }

  String get username {
    final u = dashboard?["username"]?.toString().trim() ?? "";
    return u;
  }

  double get balance {
    final v = dashboard?["balance"];
    if (v is num) {
      return v.toDouble();
    }
    return double.tryParse(v?.toString() ?? "") ?? 0;
  }

  String get planName {
    final p = _str("package_name");
    if (p.isNotEmpty) {
      return p;
    }
    return _str("level_name");
  }

  String get expireDate {
    final at = _str("expire_at");
    if (at.isNotEmpty) {
      return at;
    }
    final t = _str("expire_time");
    if (t.isEmpty) {
      return "";
    }
    return t.length >= 10 ? t.substring(0, 10) : t;
  }

  int? get remainingDays => _int("days_remaining") ?? _int("remaining_days");

  int? get deviceUsed => _int("current_devices") ?? _int("device_count");

  int? get deviceLimit => _int("device_limit") ?? _int("total_devices");

  String get status => _str("status");

  /// 归一化后的状态（小写去空白）。服务端字段大小写并不统一（"Active"/"ACTIVE"
  /// 都出现过），旧实现按 `status == "active"` 逐字比较，遇到大写就会把
  /// **正常套餐判成「已禁用」**（界面上就是「套餐显示无效 / 无法连接」）。
  String get statusNormalized => status.trim().toLowerCase();

  static const Set<String> _kActiveStatuses = <String>{
    "active",
    "enabled",
    "enable",
    "normal",
    "ok",
    "valid",
    "running",
    "成功",
    "正常",
  };

  /// 明确表示"不可用"的状态（只有这些才允许拦连接）。
  static const Set<String> _kInactiveStatuses = <String>{
    "disabled",
    "disable",
    "inactive",
    "suspended",
    "banned",
    "invalid",
    "expired",
    "expire",
    "overdue",
    "stopped",
    "stop",
    "blocked",
    "禁用",
    "停用",
    "已禁用",
    "失效",
    "已失效",
    "过期",
    "已过期",
  };

  /// 订阅是否生效。
  ///
  /// 口径：显式 `is_active` 优先；否则看归一化状态；**未知状态按可用处理**
  /// （宁可让服务端订阅内容（伪节点/到期提示）兜底，也不要把正常账号误判成
  /// 「套餐无效」挡在门外）。
  /// 显式的 `is_active` 标记（没给 → null）。用于区分
  /// 「服务端明说停用」与「状态字段缺失/不认识」。
  bool? get explicitIsActiveFlag {
    final v = _first("is_active")?["is_active"];
    if (v is bool) return v;
    if (v != null) {
      final s = v.toString().trim().toLowerCase();
      if (s == "true" || s == "1") return true;
      if (s == "false" || s == "0") return false;
    }
    return null;
  }

  bool get isActive {
    final flag = explicitIsActiveFlag;
    if (flag != null) return flag;
    final st = statusNormalized;
    if (st.isEmpty) return true;
    if (_kActiveStatuses.contains(st)) return true;
    if (_kInactiveStatuses.contains(st)) return false;
    return true; // 未知状态：不误伤
  }

  /// 服务端**明确**说不可用（停用/禁用/封禁）。未知状态不算。
  bool get isExplicitlyDisabled =>
      _kInactiveStatuses.contains(statusNormalized) &&
      statusNormalized != "expired" &&
      statusNormalized != "expire" &&
      statusNormalized != "overdue" &&
      statusNormalized != "过期" &&
      statusNormalized != "已过期";

  /// 服务端**明确**说到期。
  bool get isExplicitlyExpired {
    final st = statusNormalized;
    return st == "expired" ||
        st == "expire" ||
        st == "overdue" ||
        st == "过期" ||
        st == "已过期";
  }

  bool get hasSubscription {
    final v = dashboard?["has_subscription"];
    if (v is bool) {
      return v;
    }
    return isActive;
  }

  int? get nodeOnline => _int("node_online");
  int? get nodeTotal => _int("node_total");

  int? get orderCount => _int("order_count");

  bool get hasData =>
      dashboard != null || subscription != null;

  String? get deviceText {
    final used = deviceUsed;
    final limit = deviceLimit;
    if (used == null && limit == null) {
      return null;
    }
    return "${used ?? "-"} / ${limit ?? "-"}";
  }
}
