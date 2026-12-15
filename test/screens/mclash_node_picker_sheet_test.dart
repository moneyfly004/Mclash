import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mclash/app/clash/clash_http_api.dart';
import 'package:mclash/app/modules/clash_setting_manager.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/mf/mclash_mode_selection.dart';
import 'package:mclash/mf/mclash_node.dart';
import 'package:mclash/mf/mclash_node_autopick.dart';
import 'package:mclash/mf/mclash_nodes_store.dart';
import 'package:mclash/screens/main_tab_shell.dart';
import 'package:mclash/screens/home_screen_widgets.dart';
import 'package:mclash/screens/mclash_node_picker_sheet.dart';

void main() {
  // 固定语言：这些页面的文案现在走 i18n，而测试环境的语言取决于**宿主系统** ——
  // 不固定就会出现"英文机器挂、中文机器过"。这里固定简中，与断言里的中文一致。
  // ⚠️ zh-CN 是 deferred 加载的，只能在 setUpAll 里异步设置：放进 testWidgets 的
  //    fake async 里会永远等不到 loadLibrary（会把整套测试挂住）。
  setUpAll(() async {
    await LocaleSettings.setLocale(AppLocale.zhCn);
  });

  final sample = <MclashNode>[
    MclashNode(name: "🇭🇰 香港 01", type: "ss", server: "1.1.1.1", port: 443)
      ..latencyMs = 120
      ..online = true,
    MclashNode(name: "🇭🇰 香港 02", type: "ss", server: "1.1.1.2", port: 443)
      ..latencyMs = 60
      ..online = true,
    MclashNode(name: "🇯🇵 日本 01", type: "vmess", server: "2.2.2.2", port: 443)
      ..latencyMs = 200
      ..online = true,
    MclashNode(
      name: "🇺🇸 美国 HY2",
      type: "hysteria2",
      server: "3.3.3.3",
      port: 443,
    )..online = true,
  ];

  late List<int> tabSwitches;

  setUp(() {
    MclashNodesStore.instance.debugResetLoadState();
    MclashNodesStore.instance.debugResetCurrentNode();
    MclashNodesStore.instance.debugSetNodes(sample, loading: false);
    MclashNodeAutoPick.debugFixedNodeValue = "";
    tabSwitches = [];
    MainTabController(tabSwitches.add);
    ClashHttpApi.getControlPort = () => 9090;
    ClashHttpApi.getSecret = () => "test";
  });

  tearDown(() {
    MclashNodesStore.instance.debugSetNodes([], loading: false);
    MclashNodesStore.instance.debugResetLoadState();
    MclashNodesStore.instance.debugResetCurrentNode();
    MclashNodeAutoPick.debugFixedNodeValue = null;
    MclashNodeSelector.debugProxiesOverride = null;
    MclashNodeSelector.debugSetNodeOverride = null;
    ClashSettingManager.debugSetMode("rule");
    ClashHttpApi.getControlPort = null;
    ClashHttpApi.getSecret = null;
  });

  Future<void> pumpSheet(WidgetTester tester, {String current = ""}) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  onPressed: () =>
                      showMclashNodePickerSheet(context, current: current),
                  child: const Text("open"),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text("open"));
    await tester.pumpAndSettle();
  }

  testWidgets('弹层列出节点，点一下即切换（全局模式写 GLOBAL）并关闭', (tester) async {
    final writes = <String>[];
    final proxies = [
      ClashProxiesNode()
        ..name = "🚀 节点选择"
        ..type = "Selector"
        ..all = ["🇭🇰 香港 02"]
        ..now = "🇭🇰 香港 01",
    ];
    MclashNodeSelector.debugProxiesOverride = () async => proxies;
    MclashNodeSelector.debugSetNodeOverride = (group, node) async {
      writes.add("$group->$node");
      return null;
    };
    ClashSettingManager.debugSetMode("global");

    await pumpSheet(tester, current: "🇭🇰 香港 01");
    expect(find.text("选择节点"), findsOneWidget);
    expect(find.text("全局模式"), findsNothing);
    expect(find.textContaining("GLOBAL"), findsNothing);
    expect(find.text("按延迟排序"), findsOneWidget, reason: '让排序规则可见、可预期');

    await tester.tap(find.byKey(const ValueKey("picker-node-🇯🇵 日本 01")));
    await tester.pumpAndSettle();

    expect(writes, ["GLOBAL->🇯🇵 日本 01"]);
    expect(find.text("选择节点"), findsNothing, reason: '切完就关掉，不占着屏幕');
    expect(find.textContaining("已切换到"), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('列表按延迟升序：最快的排最前，没测到的排最后', (tester) async {
    await pumpSheet(tester);

    // On Linux CI the picker takes the mobile bottom-sheet branch, whose
    // viewport is shorter than the macOS dialog branch: the last row can be
    // built in the list cache and be offstage. Include offstage rows; this
    // test is about sort order, not about how many rows fit in the viewport.
    final tys = tester
        .widgetList<Text>(find.byType(Text, skipOffstage: false))
        .map((t) => t.data ?? "")
        .where(
          (t) =>
              t.contains("香港 0") || t.contains("日本 01") || t.contains("美国 HY2"),
        )
        .toList();
    expect(tys, [
      "🇭🇰 香港 02",
      "🇭🇰 香港 01",
      "🇯🇵 日本 01",
      "🇺🇸 美国 HY2",
    ], reason: '60ms → 120ms → 200ms → 未测速（香港 02 必须排在香港 01 前面）');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('内核内置伪目标（GLOBAL/DIRECT）不出现在可选项里', (tester) async {
    MclashNodesStore.instance.debugSetNodes([
      ...sample,
      MclashNode(name: "GLOBAL", type: "Selector", server: "", port: 0),
      MclashNode(name: "DIRECT", type: "Direct", server: "", port: 0),
    ], loading: false);
    await pumpSheet(tester);

    expect(find.byKey(const ValueKey("picker-node-GLOBAL")), findsNothing);
    expect(find.byKey(const ValueKey("picker-node-DIRECT")), findsNothing);
    expect(find.textContaining("GLOBAL"), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('当前选中标志：当前节点有勾 + 「当前」字样', (tester) async {
    await pumpSheet(tester, current: "🇭🇰 香港 01");

    expect(find.text("当前"), findsOneWidget, reason: '用户报障：切换面板里看不出哪个是当前节点');
    expect(find.byIcon(Icons.check), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('已连上后打开切换面板：能看出当前节点（回归：点一次闪一下就没标志）', (tester) async {
    MclashNodesStore.instance.setCurrentNodeName("🇯🇵 日本 01");
    await tester.pumpWidget(
      TranslationProvider(
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: HomeScreenWidgetPart1()),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.byIcon(Icons.dns_outlined));
    await tester.pumpAndSettle();

    expect(find.text("选择节点"), findsOneWidget);
    expect(
      find.text("当前"),
      findsOneWidget,
      reason:
          '主页那一行必须把**原始节点名**给弹层（不是带 "(120 ms)" 的显示串），'
          '否则永远匹配不上节点名 → 没有选中标志',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('只有「打开完整节点列表」才会切标签页（显式操作）', (tester) async {
    await pumpSheet(tester);

    expect(tabSwitches, isEmpty, reason: '打开弹层本身不该切页；否则等于又跳回「节点列表」');

    await tester.tap(find.textContaining("打开完整节点列表"));
    await tester.pumpAndSettle();
    expect(tabSwitches, [1]);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('弹层内按名字搜索（不必跳页找节点）', (tester) async {
    await pumpSheet(tester);

    expect(
      find.byKey(const ValueKey("picker-node-🇯🇵 日本 01"), skipOffstage: false),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey("picker-node-🇺🇸 美国 HY2"),
        skipOffstage: false,
      ),
      findsOneWidget,
    );

    await tester.enterText(find.byType(TextField), "日本");
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey("picker-node-🇯🇵 日本 01"), skipOffstage: false),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey("picker-node-🇺🇸 美国 HY2"),
        skipOffstage: false,
      ),
      findsNothing,
    );

    await tester.enterText(find.byType(TextField), "没有这个节点");
    await tester.pumpAndSettle();
    expect(find.textContaining("没有匹配的节点"), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('不再有国家图标那一排（用户要求：不需要、还会溢出弹窗）', (tester) async {
    await pumpSheet(tester);

    expect(
      find.byKey(const ValueKey("picker-country-all")),
      findsNothing,
      reason: '国家图标一排已按用户要求移除：主页本来就有「快速筛选国家」',
    );
    expect(find.byKey(const ValueKey("picker-country-US")), findsNothing);
    expect(find.byKey(const ValueKey("picker-country-HK")), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('UDP 节点如实标注（不编延迟，用紧凑标签不占一行）', (tester) async {
    await pumpSheet(tester);

    expect(find.text("UDP", skipOffstage: false), findsWidgets);
    expect(
      find.text("—", skipOffstage: false),
      findsWidgets,
      reason: '没测过就该显示占位符，而不是 0ms',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('主页「当前节点」行要有明显的「切换」提示（用户反馈不够明显）', (tester) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: HomeScreenWidgetPart1()),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(
      find.byKey(const ValueKey("home-node-row")),
      findsOneWidget,
      reason: '整行要是可点区域（带边框与底色）',
    );
    expect(
      find.byKey(const ValueKey("home-node-switch-button")),
      findsOneWidget,
    );
    expect(find.text("切换"), findsOneWidget, reason: '必须有明确的「切换」字样');
    expect(find.byIcon(Icons.swap_horiz), findsOneWidget);
    expect(find.text("当前节点"), findsOneWidget, reason: '这一行要说明它是什么');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('主页当前节点行 → 打开就地弹层，而不是跳到节点列表页', (tester) async {
    await tester.pumpWidget(
      TranslationProvider(
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: HomeScreenWidgetPart1()),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    final row = find.byIcon(Icons.dns_outlined);
    expect(row, findsOneWidget, reason: '主页要有「当前节点」那一行');

    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(find.text("选择节点"), findsOneWidget, reason: '点这一行应当在主页就地弹层选节点');
    expect(tabSwitches, isEmpty, reason: '不能再把用户甩到「节点列表」整页（用户反馈的原始问题）');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
