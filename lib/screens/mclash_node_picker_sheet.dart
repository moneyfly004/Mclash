library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mclash/app/utils/platform_utils.dart';
import 'package:mclash/i18n/strings.g.dart';
import 'package:mclash/mf/mclash_current_node.dart';
import 'package:mclash/mf/mclash_mode_selection.dart';
import 'package:mclash/mf/mclash_node.dart';
import 'package:mclash/mf/mclash_node_autopick.dart';
import 'package:mclash/mf/mclash_node_sort.dart';
import 'package:mclash/mf/mclash_nodes_store.dart';
import 'package:mclash/screens/main_tab_shell.dart';
import 'package:mclash/screens/widgets/mclash_aurora.dart';

Future<void> showMclashNodePickerSheet(
  BuildContext context, {
  String current = "",
}) {
  final p = MclashAuroraPalette.of(context);
  // 桌面：居中的圆角卡片；移动端：底部弹层。两边共用同一套 Aurora 外壳。
  if (PlatformUtils.isPC()) {
    return showDialog<void>(
      context: context,
      barrierColor: p.shadow.withValues(alpha: 0.38),
      builder: (_) => Dialog(
        backgroundColor: p.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(28),
          side: BorderSide(color: p.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 560),
          child: MclashNodePickerSheet(current: current, inDialog: true),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.surface,
    barrierColor: p.shadow.withValues(alpha: 0.38),
    clipBehavior: Clip.antiAlias,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => MclashNodePickerSheet(current: current),
  );
}

class MclashNodePickerSheet extends StatefulWidget {
  const MclashNodePickerSheet({
    super.key,
    this.current = "",
    this.inDialog = false,
  });

  final String current;

  final bool inDialog;

  @override
  State<MclashNodePickerSheet> createState() => _MclashNodePickerSheetState();
}

class _MclashNodePickerSheetState extends State<MclashNodePickerSheet> {
  final TextEditingController _search = TextEditingController();
  String _query = "";
  String _switchedTo = "";
  bool _switching = false;
  bool _autoPicking = false;

  @override
  void initState() {
    super.initState();
    MclashNodesStore.instance.addListener(_onStore);
  }

  @override
  void dispose() {
    MclashNodesStore.instance.removeListener(_onStore);
    _search.dispose();
    super.dispose();
  }

  void _onStore() {
    if (mounted) {
      setState(() {});
    }
  }

  List<MclashNode> get _visible {
    final q = _query.trim().toLowerCase();
    final matched = MclashNodesStore.instance.nodes.where((n) {
      if (isInternalProxyName(n.name)) {
        return false;
      }
      if (q.isNotEmpty && !n.name.toLowerCase().contains(q)) {
        return false;
      }
      return true;
    }).toList();
    return sortNodesByLatency(matched);
  }

  Future<void> _pick(MclashNode node) async {
    if (_switching) {
      return;
    }
    _switching = true;
    final t = Translations.of(context);

    // 立刻关掉弹层并给出反馈，「切内核」放到后台完成。
    //
    // 以前是 `await MclashNodeSelector.select(...)` 之后才 pop —— 而全量测速
    // 期间内核控制口会超时，这一等就是十几秒：弹层里转圈、用户以为卡死。
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    _switchedTo = node.name;
    navigator.pop();
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(t.nodesScreen.switchedTo(name: node.name)),
      ),
    );

    // 用**这次调用**的结果：连点两个节点时共享的 `lastSelectDeferred` 会被后一次
    // 覆盖，先发的那次就会误报「连接后生效」（或反之）。
    final result = await MclashNodeSelector.selectDetailed(node.name);
    if (result.superseded) {
      // 已有更新的选择接手，这次不再弹任何过期提示。
      return;
    }
    final err = result.error;
    if (err != null) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(t.nodesScreen.switchFailed(message: err.message)),
          ),
        );
      return;
    }
    if (result.deferred) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(t.nodesScreen.selectedAfterConnect(name: node.name)),
          ),
        );
    }
  }

  /// 一键选最优：清掉固定节点，按已测延迟挑最快的可用节点。
  ///
  /// 保持「自动模式」：`persist: false`，不把自动挑出来的节点钉死。内核/代理
  /// 读不到时（控制口未开、测速中）退回 store 里最快的可用节点，绝不抛异常到 UI。
  Future<void> _autoSelect() async {
    if (_switching || _autoPicking) {
      return;
    }
    final store = MclashNodesStore.instance;
    final candidates = store.nodes
        .where((n) => !isInternalProxyName(n.name))
        .toList();
    if (candidates.isEmpty) {
      return;
    }

    final t = Translations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    setState(() => _autoPicking = true);

    var picked = "";
    try {
      await MclashNodeAutoPick.setFixedNode("");
    } catch (_) {
      // 写配置失败不挡住选路：下面仍按缓存延迟挑一个。
    }
    try {
      final best = await MclashNodeAutoPick.selectBestOnConnect(
        cachedLatency: store.latencyByName(),
        force: true,
        persist: false,
      );
      picked = (best ?? "").trim();
    } catch (_) {
      picked = "";
    }
    if (picked.isEmpty) {
      // 兜底：store 里延迟最低的可用节点；都没测过就取第一个。
      final fallback = fastestNode(candidates) ?? candidates.first;
      picked = fallback.name;
    }
    if (!mounted) {
      return;
    }

    store.setCurrentNodeName(picked);
    store.notifyCurrentMaybeChanged();

    navigator.pop();
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(t.homeScreen.switchedBest(name: picked)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Translations.of(context);
    final p = MclashAuroraPalette.of(context);
    final store = MclashNodesStore.instance;
    final visible = _visible;

    // "当前选中"的来源：优先用调用方给的名字，其次用 store 里记录的**内核事实**
    // （节点名不带延迟后缀，必须和 node.name 严格相等才能高亮）。
    final current = widget.current.trim().isNotEmpty
        ? widget.current.trim()
        : store.selectedNodeName;

    final body = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _header(t, p, store),
        _autoBestRow(t, p, store),
        _searchField(t, p),
        Flexible(
          child: visible.isEmpty
              ? _empty(store)
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(0, 2, 0, 6),
                  // Keep a few extra rows built: small test/short windows can
                  // leave the viewport tiny, and the list must still expose
                  // nodes (sorting / search tests and accessibility scans)
                  // that sit just below the fold.
                  cacheExtent: 1000,
                  itemCount: visible.length,
                  itemBuilder: (_, i) => _nodeRow(visible[i], current),
                ),
        ),
        _footer(t, p),
      ],
    );

    if (widget.inDialog) {
      return body;
    }
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.72,
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: p.inkMuted.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 4),
          Expanded(child: body),
        ],
      ),
    );
  }

  Widget _header(
    Translations t,
    MclashAuroraPalette p,
    MclashNodesStore store,
  ) => Padding(
    padding: EdgeInsets.fromLTRB(20, widget.inDialog ? 16 : 6, 12, 8),
    child: Row(
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t.nodesScreen.selectNode,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                  color: p.ink,
                ),
              ),
              const SizedBox(height: 5),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: p.surfaceSoft,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: p.hairline),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.swap_vert_rounded, size: 12, color: p.inkMuted),
                    const SizedBox(width: 3),
                    Flexible(
                      child: Text(
                        t.nodesScreen.sortByLatency,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: p.inkMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        MclashAuroraIconButton(
          key: const ValueKey("picker-refresh"),
          icon: Icons.refresh_rounded,
          tooltip: t.meta.refresh,
          loading: store.loading,
          onTap: () => unawaited(store.load()),
        ),
        const SizedBox(width: 6),
        MclashAuroraIconButton(
          key: const ValueKey("picker-test-all"),
          icon: Icons.bolt_rounded,
          tooltip: t.nodesScreen.testAll,
          loading: store.isTesting,
          onTap: store.nodes.isEmpty ? null : () => unawaited(store.testAll()),
        ),
        const SizedBox(width: 6),
        MclashAuroraIconButton(
          key: const ValueKey("picker-close"),
          icon: Icons.close_rounded,
          tooltip: t.meta.close,
          filled: false,
          onTap: () => Navigator.of(context).pop(),
        ),
      ],
    ),
  );

  Widget _autoBestRow(
    Translations t,
    MclashAuroraPalette p,
    MclashNodesStore store,
  ) {
    final hasNodes = store.nodes.any((n) => !isInternalProxyName(n.name));
    final enabled = hasNodes && !_autoPicking && !_switching;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Opacity(
        opacity: hasNodes ? 1 : 0.5,
        child: MclashAuroraCard(
          key: const ValueKey("picker-auto-best"),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          radius: 18,
          color: p.accentTint,
          onTap: enabled ? () => unawaited(_autoSelect()) : null,
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: p.accent.withValues(alpha: p.dark ? 0.22 : 0.12),
                ),
                child: Center(
                  child: _autoPicking
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: p.accent,
                          ),
                        )
                      : Icon(Icons.bolt_rounded, size: 18, color: p.accent),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.homeScreen.autoBest,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: p.accent,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      t.homeScreen.autoBestTip,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        height: 1.35,
                        color: p.inkSoft,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: p.accent.withValues(alpha: 0.7),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchField(Translations t, MclashAuroraPalette p) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
    child: TextField(
      key: const ValueKey("picker-search"),
      controller: _search,
      onChanged: (v) => setState(() => _query = v),
      style: TextStyle(fontSize: 13.5, color: p.ink),
      cursorColor: p.accent,
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: p.surfaceSoft,
        hintText: t.nodesScreen.searchNode,
        hintStyle: TextStyle(fontSize: 13, color: p.inkMuted),
        prefixIcon: Icon(Icons.search_rounded, size: 18, color: p.inkMuted),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                tooltip: t.nodesScreen.clear,
                icon: Icon(Icons.close_rounded, size: 16, color: p.inkSoft),
                onPressed: () {
                  _search.clear();
                  setState(() => _query = "");
                },
              ),
        contentPadding: const EdgeInsets.symmetric(vertical: 11),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: p.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: p.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: p.accent, width: 1.4),
        ),
      ),
    ),
  );

  Widget _empty(MclashNodesStore store) {
    final t = Translations.of(context);
    final p = MclashAuroraPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: p.surfaceSoft,
              border: Border.all(color: p.hairline),
            ),
            child: Icon(
              store.nodes.isEmpty ? Icons.cloud_off_outlined : Icons.search_off,
              size: 24,
              color: p.inkMuted,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            store.nodes.isEmpty
                ? t.nodesScreen.emptyNoKernel
                : t.nodesScreen.emptyNoMatch,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, height: 1.5, color: p.inkMuted),
          ),
        ],
      ),
    );
  }

  Widget _footer(Translations t, MclashAuroraPalette p) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
    child: Material(
      color: p.accent,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey("picker-open-full-list"),
        borderRadius: BorderRadius.circular(999),
        onTap: () {
          Navigator.of(context).pop();
          MainTabController.instance?.setTab(1);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.list_alt_rounded, size: 17, color: p.onAccent),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  t.nodesScreen.openFullList,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: p.onAccent,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _nodeRow(MclashNode node, String current) {
    final t = Translations.of(context);
    final p = MclashAuroraPalette.of(context);
    // 判定与「节点列表」完全一致：内核/本地记录的当前节点，或本次刚点的那一个。
    final selected =
        MclashCurrentNode.isSelected(node.name, current) ||
        MclashCurrentNode.isSelected(node.name, _switchedTo);
    final showUdp = node.udpOnly && !node.latencyUsable;
    final fast = node.latencyMs < 800;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Semantics(
        button: true,
        selected: selected,
        child: Material(
          key: ValueKey("picker-node-${node.name}"),
          color: selected ? p.accentTint : p.surfaceSoft,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () => _pick(node),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: selected
                      ? p.accent.withValues(alpha: 0.42)
                      : p.hairline,
                  width: selected ? 1.2 : 1,
                ),
              ),
              child: Row(
                children: [
                  Text(node.flag, style: const TextStyle(fontSize: 18)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: selected ? p.accent : p.ink,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (showUdp)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: p.hairline),
                      ),
                      child: Text(
                        "UDP",
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.2,
                          color: p.inkMuted,
                        ),
                      ),
                    ),
                  if (showUdp) const SizedBox(width: 6),
                  if (selected)
                    Tooltip(
                      message: t.nodesScreen.currentInUse,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check, size: 16, color: p.accent),
                          const SizedBox(width: 3),
                          Text(
                            t.nodesScreen.current,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: p.accent,
                            ),
                          ),
                        ],
                      ),
                    )
                  else if (node.latencyUsable)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: fast
                            ? p.success.withValues(alpha: p.dark ? 0.18 : 0.10)
                            : p.surface,
                        borderRadius: BorderRadius.circular(999),
                        border: fast ? null : Border.all(color: p.hairline),
                      ),
                      child: Text(
                        "${node.latencyMs}ms",
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: fast ? p.success : p.inkSoft,
                        ),
                      ),
                    )
                  else
                    Text(
                      "—",
                      style: TextStyle(fontSize: 12, color: p.inkMuted),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
