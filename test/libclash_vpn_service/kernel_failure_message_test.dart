import 'package:flutter_test/flutter_test.dart';
import 'package:libclash_vpn_service/libclash_vpn_service.dart';

/// 回归：Windows 上内核起不来时，弹窗里必须是**人能看懂的一句话**。
///
/// 真机报障（0.0.6）：点连接弹出「提示」，正文是内核日志尾巴 ——
/// `configuration in progress" time="2026-12-11T18:55:26..." level=info
/// msg="Geodata Loader mode: memconservative" ...`，而且混着 18:55 / 22:48 /
/// 23:19 三次历史运行的日志（日志文件是 append 模式）。用户完全看不出原因。
void main() {
  group('summarizeKernelFailure', () {
    test('内核退出 + 满屏 INFO 尾巴 → 只给退出那一行，不搬日志', () {
      const errText = '''
kernel exited unexpectedly, code=1
--- tail of kernel_log.txt (this run) ---
time="2026-12-11T18:55:26.534157400+08:00" level=info msg="Geodata Loader mode: memconservative"
time="2026-12-11T18:55:26.537801700+08:00" level=info msg="Initial configuration complete, total time: 20ms"
time="2026-12-11T22:48:49.498465300+08:00" level=info msg="Start initial configuration in progress"
''';
      final msg = DesktopVpnServiceImpl.summarizeKernelFailure(errText);
      expect(msg, contains('kernel exited unexpectedly'), reason: '保留内核退出原因');
      expect(msg, isNot(contains('Geodata Loader')), reason: 'INFO 行不能进弹窗');
      expect(msg, isNot(contains('level=info')), reason: '原始日志行不能进弹窗');
      expect(msg, contains('完整日志'), reason: '要告诉用户去哪看完整日志');
      expect(msg.split('\n').where((l) => l.trim().isNotEmpty).length,
          lessThanOrEqualTo(4), reason: '弹窗最多几行');
    });

    test('有 fatal/error 行时优先抽它的 msg（真正的失败原因）', () {
      const errText = '''
kernel exited unexpectedly, code=1
--- tail of kernel_log.txt (this run) ---
time="2026-12-14T15:26:10.9+08:00" level=info msg="Initial configuration complete, total time: 20ms"
time="2026-12-14T15:26:11.0+08:00" level=fatal msg="Parse config error: proxy 285: invalid vless encryption value: 172.104.20.157;6443;jcytsbn.southbyte.xyz;5;5;/xg7+G7S2Tw3Ad1T0lFoCjJ+;false"
''';
      final msg = DesktopVpnServiceImpl.summarizeKernelFailure(errText);
      expect(msg, contains('Parse config error'));
      expect(msg, contains('invalid vless encryption value'));
      expect(msg, isNot(contains('Initial configuration complete')));
    });

    test('多条 fatal 最多取 3 条，且超长会截断', () {
      final errText = List.generate(
        6,
        (i) => 'time="t$i" level=fatal msg="fatal-$i ${'x' * 200}"',
      ).join('\n');
      final msg = DesktopVpnServiceImpl.summarizeKernelFailure(errText);
      expect(msg, contains('fatal-0'));
      expect(msg, isNot(contains('fatal-3')), reason: '最多 3 条');
      expect(msg.length, lessThan(700), reason: '整段要截断，不能刷屏');
    });

    test('空错误文本也要给可操作的话', () {
      final msg = DesktopVpnServiceImpl.summarizeKernelFailure('   \n\n ');
      expect(msg, contains('内核启动失败'));
      expect(msg, contains('完整日志'));
    });

    test('真实 Windows 报障的原始文本（多轮历史日志混在一起）', () {
      // 截图里的弹窗正文：从 "configuration in progress" 开始的一大段
      const errText = '''
configuration in progress" time="2026-12-11T18:55:26.534157400+08:00" level=info msg="Geodata Loader mode: memconservative"
time="2026-12-11T18:55:26.537801700+08:00" level=info msg="Initial configuration complete, total time: 20ms"
time="2026-12-11T22:48:49.498465300+08:00" level=info msg="Start initial configuration in progress"
time="2026-12-11T23:19:09.137058100+08:00" level=info msg="Start initial configuration in progress"
''';
      final msg = DesktopVpnServiceImpl.summarizeKernelFailure(errText);
      expect(msg, isNot(contains('memconservative')));
      expect(msg, isNot(contains('22:48:49')));
      expect(msg, contains('完整日志'));
    });
  });
}
