import 'dart:convert';

/// 把内核（mihomo）原始日志行格式化成 App 统一的日志格式。
///
/// 内核原样输出的是 logrus 格式：
///   `time="2026-12-07T21:33:24.421567000+08:00" level=info msg="Geosite Matcher implementation: succinct"`
/// 而 App 日志格式是：
///   `[2026-12-07 21:33:24.421 +08][内核][INFO] Geosite Matcher implementation: succinct`
///
/// 两者混在「核心日志」页里，时间格式不一致、级别大小写不一致、还夹着
/// `time= level= msg=` 这种键值噪音（用户反馈「核心日志格式不规范」）。
/// 这里统一转换，并去掉连续重复行（内核启动时同一段配置会连着打多遍）。
abstract final class KernelLogFormat {
  static final RegExp _logrus = RegExp(
    r'^time="([^"]+)"\s+level=([a-zA-Z]+)\s+msg="(.*)"\s*$',
  );
  static final RegExp _appLine = RegExp(r'^\[[\d-]+ [\d:.]{8,12} [+-]\d{2,4}\]\[\d+\]\[[A-Z]+\]');

  static const Map<String, String> _levels = <String, String>{
    "trace": "TRACE",
    "debug": "DEBUG",
    "info": "INFO",
    "warning": "WARNING",
    "warn": "WARNING",
    "error": "ERROR",
    "fatal": "ERROR",
    "panic": "ERROR",
  };

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String? _formatTime(String raw) {
    final t = DateTime.tryParse(raw);
    if (t == null) {
      return null;
    }
    final local = t.toLocal();
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final zone = "$sign${_two(offset.inHours.abs())}";
    return "${local.year}-${_two(local.month)}-${_two(local.day)} "
        "${_two(local.hour)}:${_two(local.minute)}:${_two(local.second)}."
        "${local.millisecond.toString().padLeft(3, '0')} $zone";
  }

  /// 单行格式化：内核 logrus 行 → App 格式；其它行原样保留（去掉尾部空白）。
  static String formatLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      return "";
    }
    if (_appLine.hasMatch(trimmed)) {
      return trimmed;
    }
    final m = _logrus.firstMatch(trimmed);
    if (m != null) {
      final time = _formatTime(m.group(1)!);
      final level = _levels[m.group(2)!.toLowerCase()] ?? m.group(2)!.toUpperCase();
      // msg 里的 `\n` 是内核转义的换行：压成可见的 ⏎，保证一条日志仍是一行
      final msg = m
          .group(3)!
          .replaceAll(r'\n', ' ⏎ ')
          .replaceAll(r'\"', '"')
          .trim();
      final ts = time ?? "--";
      return "[$ts][内核][$level] $msg";
    }
    return trimmed;
  }

  /// 整段日志格式化：逐行转换 + 去掉连续重复行（内核/原生日志经常重复刷屏）。
  static String formatText(String raw) {
    if (raw.isEmpty) {
      return raw;
    }
    final out = <String>[];
    String? last;
    for (final line in const LineSplitter().convert(raw)) {
      final formatted = formatLine(line);
      if (formatted.isEmpty) {
        continue;
      }
      if (formatted == last) {
        continue;
      }
      out.add(formatted);
      last = formatted;
    }
    return out.join("\n");
  }
}
