import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 回归：安装包必须拦得住「系统版本过低」。
///
/// 真机报障（0.0.6）：在 Windows 7 上装好后双击 mclash.exe 直接弹
/// 「无法定位程序输入点 GetHostNameW 于动态链接库 WS2_32.dll 上」。
///
/// 根因是**引擎层面的硬依赖**：flutter_windows.dll 静态导入
/// WS2_32!GetHostNameW，而该 API 只在 Windows 8+ 存在 —— 进程在加载引擎时
/// 就死了，App 里那段「系统版本太低」的 Dart 判断根本没机会执行。
/// 所以这道门槛只能放在安装器：[Setup] MinVersion + [Code] InitializeSetup。
void main() {
  final iss = File('windows/packaging/exe/inno_setup.iss').readAsStringSync();

  test('[Setup] 里必须有 MinVersion=10.0（挡掉 Win7/8/8.1）', () {
    final setup = iss.split('[Languages]').first;
    expect(
      setup,
      contains('MinVersion=10.0'),
      reason: 'Windows 7 上引擎加载即失败，必须让安装器提前拒绝，'
          '而不是装完之后双击弹系统级入口点错误',
    );
  });

  test('InitializeSetup 必须挡住 Win10 1809 之前的版本（build < 17763）', () {
    expect(iss, contains('function InitializeSetup(): Boolean;'));
    final fn = iss.split('function InitializeSetup(): Boolean;').last;
    expect(fn, contains('GetWindowsVersionEx(V)'), reason: '要读真实系统版本');
    expect(
      fn,
      contains('V.Build < 17763'),
      reason: '与 App 内 VersionHelper.isWindows10RS5OrGreater（17763）保持同一门槛',
    );
    expect(fn, contains('Result := False'), reason: '不满足版本必须终止安装');
  });

  test('拦截提示要说人话（中英双语 + 指出真正原因）', () {
    final fn = iss.split('function InitializeSetup(): Boolean;').last;
    expect(fn, contains('GetHostNameW'), reason: '要告诉用户报错的根因，而不是一句"版本太低"');
    expect(fn, contains('Windows 10'), reason: '要给出明确的最低系统版本');
    expect(
      fn,
      anyOf(contains('需要'), contains('请升级')),
      reason: '中文用户占多数，必须有中文提示',
    );
    expect(
      fn,
      contains('requires Windows 10'),
      reason: '英文提示也要有（安装语言未知时也能看懂）',
    );
  });

  test('便携版压缩包里要附带系统要求说明（没有安装器去拦）', () {
    final ci = File('.github/workflows/release.yml').readAsStringSync();
    expect(ci, contains('SYSTEM-REQUIREMENTS.txt'));
    expect(
      ci,
      contains('utf-8-sig'),
      reason: '中文内容要带 BOM，老版记事本才不会乱码',
    );
    // 必须在压缩之前写好，否则会被漏进 zip
    expect(
      ci.indexOf('SYSTEM-REQUIREMENTS.txt'),
      lessThan(ci.indexOf('Mclash-windows-x64-portable-')),
      reason: '说明文件必须在 Compress-Archive 之前落到 Release 目录',
    );
  });
}
