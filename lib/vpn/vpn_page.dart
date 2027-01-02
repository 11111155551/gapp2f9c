/// 节点代理页（iOS 风格，与设置/我的页一致：GroupCard 胶囊卡片）。
/// 本地代理模式：只在 app 内生效、按模块勾选分流、无授权弹窗。
///
/// 入口：「我的」页条目 + 设置→网络条目。
/// 延迟颜色：绿 <200ms / 黄 <500ms / 红 >=500ms / 灰未测；超时红色文案。
/// 测延迟需要核心已启动（原生 testDelay 经节点真实请求），未启动时
/// 弹窗询问是否先启动 VPN 再测速。
library;

import 'package:flutter/material.dart';

import '../app_language.dart';
import '../ui/shell/app_shell.dart' show openPage;
import '../ui/widgets/app_switch.dart';
import '../ui/widgets/group_card.dart';
import '../ui/widgets/page_header.dart';
import 'proxy_routing.dart';
import 'subscription_manager.dart';
import 'subscription_parser.dart';
import 'vpn_channel.dart' show VpnStatus;

Future<void> openVpnPage(BuildContext context) =>
    openPage<void>(context, (_) => const VpnPage());

class VpnPage extends StatelessWidget {
  const VpnPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: GlassAppBar(frosted: false, title: Text(tr('节点代理'))),
    body: const VpnView(),
  );
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = units.first;
  for (final next in units) {
    unit = next;
    if (value < 1024) break;
    value /= 1024;
  }
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)} $unit';
}

Color delayColor(BuildContext context, DelayState delay) =>
    switch (delay.kind) {
      DelayStateKind.ok =>
        delay.ms < 200
            ? const Color(0xFF34C759)
            : delay.ms < 500
            ? const Color(0xFFFF9F0A)
            : const Color(0xFFFF3B30),
      DelayStateKind.timeout ||
      DelayStateKind.failed => const Color(0xFFFF3B30),
      _ => Theme.of(context).colorScheme.onSurfaceVariant,
    };

/// 类型展示名（与 FlClash 一致的写法：Vless / URLTest / Select…）。
String typeLabel(String type) => switch (type.toLowerCase()) {
  'vless' => 'Vless',
  'vmess' => 'Vmess',
  'ss' || 'shadowsocks' => 'Shadowsocks',
  'ssr' || 'shadowsocksr' => 'ShadowsocksR',
  'trojan' => 'Trojan',
  'hysteria' => 'Hysteria',
  'hysteria2' || 'hy2' => 'Hysteria2',
  'tuic' => 'Tuic',
  'wireguard' => 'WireGuard',
  'socks' || 'socks5' => 'Socks5',
  'http' => 'Http',
  'https' => 'Https',
  'anytls' => 'AnyTLS',
  'snell' => 'Snell',
  'naive' => 'Naive',
  'url-test' || 'urltest' => 'URLTest',
  'select' => 'Select',
  'fallback' => 'Fallback',
  'load-balance' => 'LoadBalance',
  'direct' => 'Direct',
  'reject' => 'Reject',
  '' => 'Proxy',
  _ => type,
};

String delayLabel(DelayState delay) => switch (delay.kind) {
  DelayStateKind.untested => tr('未测'),
  DelayStateKind.testing => tr('测试中'),
  DelayStateKind.ok => '${delay.ms} ms',
  DelayStateKind.timeout => tr('超时'),
  DelayStateKind.failed => tr('失败'),
};

class VpnView extends StatefulWidget {
  const VpnView({super.key});

  @override
  State<VpnView> createState() => _VpnViewState();
}

class _VpnViewState extends State<VpnView> {
  final _controller = VpnController.instance;
  String? _visibleGroup;

  @override
  void initState() {
    super.initState();
    _controller.ensureLoaded();
  }

  void _showError(Object error) {
    if (!mounted) return;
    final message = _controller.actionError.isNotEmpty
        ? _controller.actionError
        : '$error';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggle(bool enable) async {
    try {
      await _controller.setRunning(enable);
    } catch (e) {
      _showError(e);
    }
  }

  /// 测延迟入口：核心未启动时先询问是否启动（testDelay 需要核心加载配置）。
  Future<void> _testDelays(List<String> names, {String testUrl = ''}) async {
    if (names.isEmpty) return;
    if (!_controller.running) {
      final start = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr('测延迟需要先开启代理')),
          content: Text(tr('延迟由核心经节点真实请求测得，开启代理后开始测速？')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('开启并测速')),
            ),
          ],
        ),
      );
      if (start != true || !mounted) return;
      await _toggle(true);
      if (!_controller.running) return;
    }
    await _controller.testDelays(names, testUrl: testUrl);
    // 单节点重测失败时把核心日志原因直接弹出来，方便定位。
    if (names.length == 1 && mounted) {
      final delay = _controller.delayOf(names.first, fallbackTestUrl: testUrl);
      if (delay.kind == DelayStateKind.failed ||
          delay.kind == DelayStateKind.timeout) {
        _showDelayError(names.first, delay);
      }
    }
  }

  void _showDelayError(
    String name,
    DelayState delay, {
    VoidCallback? onSelect,
  }) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(name),
        content: SelectableText(
          delay.error.isNotEmpty ? delay.error : tr('核心未给出具体原因，长按卡片可重测'),
        ),
        actions: [
          if (onSelect != null)
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                onSelect();
              },
              child: Text(tr('仍然选中')),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('知道了')),
          ),
        ],
      ),
    );
  }

  /// 当前分组要展示的卡片：成员逐个解析，节点用节点类型，嵌套分组
  /// （如自动选择 URLTest）用分组类型，DIRECT/REJECT 用其名作类型，
  /// 与 FlClash 代理页一致。无分组时展示全部节点。
  List<ProxyNodeInfo> _visibleNodes(ProxyGroupInfo? group) {
    final all = _controller.nodes;
    if (group == null) return _sorted(List<ProxyNodeInfo>.of(all), group);
    final byName = {for (final node in all) node.name: node};
    final groupByName = {for (final g in _controller.groups) g.name: g};
    final visible = <ProxyNodeInfo>[
      for (final member in group.members)
        byName[member] ??
            ProxyNodeInfo(
              name: member,
              type: groupByName[member]?.type ?? member,
            ),
    ];
    return _sorted(visible, group);
  }

  List<ProxyNodeInfo> _sorted(
    List<ProxyNodeInfo> visible,
    ProxyGroupInfo? group,
  ) {
    if (_controller.sortByDelay) {
      int rank(ProxyNodeInfo node) {
        // 测速中用批次快照排序，整批测完才换序，卡片不实时跳动。
        final delay = _controller.delayForSort(
          node.name,
          fallbackTestUrl: group?.testUrl ?? '',
        );
        return switch (delay.kind) {
          DelayStateKind.ok => delay.ms,
          DelayStateKind.testing => 1 << 29,
          DelayStateKind.untested => 1 << 30,
          _ => 1 << 31 - 1,
        };
      }

      // rank 预计算一遍：比较器里反复解析延迟是 O(n log n) 次
      // 查表，几百节点测速重建时每 120ms 一轮明显顿挫。
      final ranks = {for (final node in visible) node.name: rank(node)};
      visible.sort(
        (a, b) => (ranks[a.name] ?? 0).compareTo(ranks[b.name] ?? 0),
      );
    }
    return visible;
  }

  /// 卡片延迟：管理器内解析到叶子节点并按 (testUrl, 叶子) 取值，
  /// 分组卡显示其当前成员在该分组 testUrl 下的延迟（同 FlClash）。
  DelayState _delayFor(ProxyNodeInfo node, ProxyGroupInfo? group) =>
      _controller.delayOf(node.name, fallbackTestUrl: group?.testUrl ?? '');

  /// 分组胶囊：隐藏 GLOBAL（核心内置全局组），其余照订阅顺序；
  /// 只剩 GLOBAL 或无分组时不显示胶囊，只看全部节点。
  List<ProxyGroupInfo> get _chipGroups {
    final groups = _controller.groups;
    final visible = groups.where((g) => g.name != 'GLOBAL').toList();
    return visible.isEmpty ? const [] : visible;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      final controller = _controller;
      final groups = _chipGroups;
      final group =
          groups.where((g) => g.name == _visibleGroup).firstOrNull ??
          groups.where((g) => g.name == controller.selectedGroup).firstOrNull ??
          groups.firstOrNull;
      final visibleNodes = _visibleNodes(group);
      final colors = Theme.of(context).colorScheme;
      return CustomScrollView(
        // 节点多时快滑预建一屏多卡片，避免滑到才建的顿挫。
        scrollCacheExtent: const ScrollCacheExtent.pixels(1200),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  if (controller.coreReady == false)
                    _Banner(text: tr('代理核心未就绪，订阅、节点与分流可先配置，连接功能待原生模块接入')),
                  if (controller.loadError.isNotEmpty)
                    _Banner(text: controller.loadError),
                  // 流量每秒推送只重绘状态卡，不整页重绘。
                  ValueListenableBuilder<VpnStatus>(
                    valueListenable: controller.trafficNotifier,
                    builder: (context, _, _) => _statusCard(context),
                  ),
                  _modulesCard(context),
                  _subscriptionCard(context),
                  if (controller.nodes.isNotEmpty)
                    _actionsCard(context, group, visibleNodes),
                  if (groups.isNotEmpty)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        spacing: 8,
                        children: [
                          for (final item in groups)
                            ChoiceChip(
                              label: Text(item.name),
                              selected: item.name == group?.name,
                              selectedColor: colors.primary,
                              labelStyle: TextStyle(
                                color: item.name == group?.name
                                    ? colors.onPrimary
                                    : colors.onSurface,
                                fontWeight: item.name == group?.name
                                    ? FontWeight.w600
                                    : FontWeight.normal,
                              ),
                              showCheckmark: false,
                              onSelected: (_) =>
                                  setState(() => _visibleGroup = item.name),
                            ),
                        ],
                      ),
                    ),
                  if (visibleNodes.isEmpty && !controller.loading)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Text(
                        controller.nodes.isEmpty
                            ? tr('暂无节点，添加订阅后在这里选择')
                            : (group?.usesProviders ?? false)
                            ? tr('该分组节点由订阅源提供，开启代理后显示')
                            : tr('该分组暂无节点'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: colors.onSurfaceVariant),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // 节点一排两个卡片（两列网格，懒加载，几百节点不卡）。
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            sliver: SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                mainAxisExtent: 92,
              ),
              itemCount: visibleNodes.length,
              itemBuilder: (context, index) => RepaintBoundary(
                child: _nodeCard(context, group, visibleNodes[index]),
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _statusCard(BuildContext context) {
    final controller = _controller;
    final status = controller.status;
    final colors = Theme.of(context).colorScheme;
    // 以用户保存的选择为准；核心 currentNode 在恢复完成前是默认
    // 成员（自动选择），不能让它盖住用户选择显示。
    final current = controller.selectedNode.isNotEmpty
        ? controller.selectedNode
        : status.currentNode;
    return GroupCard(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: Icon(
            Icons.lan_rounded,
            color: controller.running
                ? colors.primary
                : colors.onSurfaceVariant,
          ),
          title: Text(
            controller.running
                ? tr('已连接')
                : controller.desiredRunning
                ? tr('恢复中…')
                : tr('未连接'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          subtitle: Text(
            current.isEmpty
                ? tr('尚未选择节点')
                : controller.running && controller.port > 0
                ? tr('当前节点：{0} · 本地端口 {1}', [current, controller.port])
                : tr('当前节点：{0}', [current]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: SizedBox(
            width: 52,
            child: Align(
              alignment: Alignment.centerRight,
              child: controller.busy
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    )
                  : AppSwitch(
                      value: controller.running || controller.desiredRunning,
                      onChanged: _toggle,
                    ),
            ),
          ),
          onTap: controller.busy
              ? null
              : () =>
                    _toggle(!(controller.running || controller.desiredRunning)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(value: 'rule', label: Text(tr('规则'))),
                  ButtonSegment(value: 'global', label: Text(tr('全局'))),
                  ButtonSegment(value: 'direct', label: Text(tr('直连'))),
                ],
                selected: {controller.mode},
                onSelectionChanged: (selection) =>
                    controller.setMode(selection.first),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '↑ ${formatBytes(status.upSpeed)}/s · ${formatBytes(status.up)}',
                    style: TextStyle(color: colors.onSurfaceVariant),
                  ),
                  Text(
                    '↓ ${formatBytes(status.downSpeed)}/s · ${formatBytes(status.down)}',
                    style: TextStyle(color: colors.onSurfaceVariant),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  bool _modulesExpanded = false;

  /// 按模块勾选分流：默认折叠只占一行，展开后模块一排两个，
  /// 免得模块多了要一直往下翻才能找节点。勾选走代理、未勾选直连。
  Widget _modulesCard(BuildContext context) {
    final controller = _controller;
    final entries = proxyModuleEntries();
    final colors = Theme.of(context).colorScheme;
    return Column(
      spacing: 8,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(
              color: colors.outlineVariant.withValues(alpha: .35),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16),
            leading: const SizedBox(
              width: 36,
              child: Icon(Icons.alt_route_rounded),
            ),
            title: Text(tr('走代理的模块')),
            subtitle: Text(
              controller.checkedModules.isEmpty
                  ? tr('一个都没勾：开启代理前请至少勾选一个模块')
                  : tr('已勾 {0} 个，未勾选的模块直连', [controller.checkedModules.length]),
              style: controller.checkedModules.isEmpty
                  ? TextStyle(color: colors.error)
                  : null,
            ),
            trailing: AnimatedRotation(
              turns: _modulesExpanded ? 0.5 : 0,
              duration: const Duration(milliseconds: 220),
              child: const Icon(Icons.expand_more_rounded),
            ),
            onTap: () => setState(() => _modulesExpanded = !_modulesExpanded),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeInOut,
          alignment: Alignment.topCenter,
          child: !_modulesExpanded
              ? const SizedBox(width: double.infinity)
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: controller.toggleAllModulesChecked,
                        icon: Icon(
                          controller.allModulesChecked
                              ? Icons.deselect_rounded
                              : Icons.select_all_rounded,
                          size: 18,
                        ),
                        label: Text(
                          tr(controller.allModulesChecked ? '取消全选' : '全选'),
                        ),
                      ),
                    ),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 2,
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 8,
                            mainAxisExtent: 46,
                          ),
                      itemCount: entries.length,
                      itemBuilder: (context, index) {
                        final (id, name, _) = entries[index];
                        final checked = controller.isModuleChecked(id);
                        return Material(
                          color: checked
                              ? colors.primary.withValues(alpha: .14)
                              : colors.surfaceContainer.withValues(
                                  alpha: capsuleAlpha,
                                ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: BorderSide(
                              color: checked
                                  ? colors.primary
                                  : colors.outlineVariant.withValues(
                                      alpha: .35,
                                    ),
                              width: checked ? 1.4 : 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () =>
                                controller.setModuleChecked(id, !checked),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    checked
                                        ? Icons.check_box_rounded
                                        : Icons.check_box_outline_blank_rounded,
                                    size: 20,
                                    color: checked
                                        ? colors.primary
                                        : colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: checked
                                            ? FontWeight.w600
                                            : FontWeight.normal,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _subscriptionCard(BuildContext context) {
    final controller = _controller;
    final active = controller.activeSubscription;
    return GroupCard(
      children: [
        SettingsTile(
          icon: Icons.cloud_download_outlined,
          title: active?.name ?? tr('订阅管理'),
          subtitle: active == null
              ? tr('添加 Clash / Base64 / URI 订阅')
              : controller.nodesFromProviders
              ? tr('节点由订阅源提供，开启代理后显示{0}', [
                  active.lastError.isEmpty ? '' : ' · ${active.lastError}',
                ])
              : tr('{0} 个节点{1}', [
                  controller.nodes.length,
                  active.lastError.isEmpty ? '' : ' · ${active.lastError}',
                ]),
          onTap: () =>
              openPage<void>(context, (_) => const SubscriptionsPage()),
        ),
      ],
    );
  }

  Widget _actionsCard(
    BuildContext context,
    ProxyGroupInfo? group,
    List<ProxyNodeInfo> visibleNodes,
  ) {
    final controller = _controller;
    // 复用 build 已算好的可见节点，不再整表重算一遍。
    final names = [for (final node in visibleNodes) node.name];
    return GroupCard(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const SizedBox(width: 36, child: Icon(Icons.speed_rounded)),
          title: Text(
            controller.testingDelays
                ? tr('测速中 {0}/{1}', [
                    controller.delayDone,
                    controller.delayTotal,
                  ])
                : tr('测全部延迟'),
          ),
          subtitle: controller.testingDelays
              ? LinearProgressIndicator(
                  value: controller.delayTotal == 0
                      ? null
                      : controller.delayDone / controller.delayTotal,
                )
              : Text(tr('经节点真实请求测得')),
          trailing: controller.testingDelays
              ? TextButton(
                  onPressed: controller.cancelDelayTest,
                  child: Text(tr('取消')),
                )
              : const Icon(Icons.chevron_right_rounded),
          onTap: controller.testingDelays
              ? null
              : () => _testDelays(names, testUrl: group?.testUrl ?? ''),
        ),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const SizedBox(width: 36, child: Icon(Icons.sort_rounded)),
          title: Text(tr('按延迟排序')),
          trailing: SizedBox(
            width: 52,
            child: Align(
              alignment: Alignment.centerRight,
              child: AppSwitch(
                value: controller.sortByDelay,
                onChanged: controller.setSortByDelay,
              ),
            ),
          ),
          onTap: () => controller.setSortByDelay(!controller.sortByDelay),
        ),
      ],
    );
  }

  /// 节点卡片（一排两个）：上部节点名最多两行，左下类型、右下延迟，
  /// 选中卡右上角橙色圆形对勾徽标，点卡片选中，长按重测延迟。
  Widget _nodeCard(
    BuildContext context,
    ProxyGroupInfo? group,
    ProxyNodeInfo node,
  ) {
    final controller = _controller;
    final colors = Theme.of(context).colorScheme;
    // 选中标记以用户保存的选择为准，不用核心 group.now：核心刚
    // 启动时 now 是默认成员（自动选择），用它标记会让用户以为
    // 选择被换掉了（且 URLTest 组的 now 本就是自动挑的成员）。
    final selected =
        group != null &&
        controller.selectedGroup == group.name &&
        controller.selectedNode == node.name;
    final delay = _delayFor(node, group);
    return Material(
      color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: selected
              ? colors.primary
              : colors.outlineVariant.withValues(alpha: .35),
          width: selected ? 1.6 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          // 失败/超时且有核心日志原因时，点按先看原因；再点仍可选中
          // （弹窗关闭后长按重测、或选中其他节点）。
          if ((delay.kind == DelayStateKind.failed ||
                  delay.kind == DelayStateKind.timeout) &&
              delay.error.isNotEmpty) {
            _showDelayError(
              node.name,
              delay,
              onSelect: () => controller.selectNode(
                group?.name ?? selectGroupName,
                node.name,
              ),
            );
            return;
          }
          controller.selectNode(group?.name ?? selectGroupName, node.name);
        },
        onLongPress: () =>
            _testDelays([node.name], testUrl: group?.testUrl ?? ''),
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Text(
                      node.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          typeLabel(node.type),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (delay.kind == DelayStateKind.testing)
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else if (delay.kind == DelayStateKind.untested)
                        Icon(
                          Icons.bolt_rounded,
                          size: 17,
                          color: colors.onSurfaceVariant.withValues(alpha: .6),
                        )
                      else ...[
                        if (delay.pending) ...[
                          const SizedBox(
                            width: 11,
                            height: 11,
                            child: CircularProgressIndicator(strokeWidth: 1.6),
                          ),
                          const SizedBox(width: 4),
                        ],
                        Text(
                          delayLabel(delay),
                          style: TextStyle(
                            fontSize: 13,
                            color: delayColor(context, delay),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            if (selected)
              const Positioned(
                top: 8,
                right: 8,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFFFF9500),
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: EdgeInsets.all(3),
                    child: Icon(
                      Icons.check_rounded,
                      size: 14,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: colors.errorContainer.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        spacing: 10,
        children: [
          Icon(Icons.info_outline_rounded, color: colors.onErrorContainer),
          Expanded(
            child: Text(text, style: TextStyle(color: colors.onErrorContainer)),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 订阅管理页
// ---------------------------------------------------------------------------

class SubscriptionsPage extends StatefulWidget {
  const SubscriptionsPage({super.key});

  @override
  State<SubscriptionsPage> createState() => _SubscriptionsPageState();
}

class _SubscriptionsPageState extends State<SubscriptionsPage> {
  final _controller = VpnController.instance;

  @override
  void initState() {
    super.initState();
    _controller.ensureLoaded();
  }

  Future<void> _add() async {
    final result = await showDialog<({String name, String url})>(
      context: context,
      builder: (_) => const _AddSubscriptionDialog(),
    );
    if (result == null || !mounted) return;
    try {
      await _controller.addSubscription(result.url, name: result.name);
      final added = _controller.subscriptions.lastOrNull;
      if (added != null && added.lastError.isNotEmpty && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('已添加，但更新失败：{0}', [added.lastError]))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _update(Subscription sub) async {
    final ok = await _controller.updateSubscription(sub.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok ? tr('订阅已更新') : tr('更新失败，已保留旧节点：{0}', [sub.lastError]),
        ),
      ),
    );
  }

  Future<void> _remove(Subscription sub) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('删除订阅')),
        content: Text(tr('删除「{0}」及其节点？', [sub.name])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (confirmed == true) await _controller.removeSubscription(sub.id);
  }

  String _trafficLabel(Subscription sub) {
    final info = sub.userInfo;
    if (info == null) return '';
    final parts = <String>[
      if (info.total > 0)
        tr('已用 {0} / {1}', [formatBytes(info.used), formatBytes(info.total)])
      else if (info.used > 0)
        tr('已用 {0}', [formatBytes(info.used)]),
      if (info.expireDate != null)
        tr('到期 {0}', [
          '${info.expireDate!.year}-${info.expireDate!.month.toString().padLeft(2, '0')}-${info.expireDate!.day.toString().padLeft(2, '0')}',
        ]),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: GlassAppBar(
      frosted: false,
      title: Text(tr('订阅管理')),
      actions: [
        IconButton(
          icon: const Icon(Icons.add_rounded),
          tooltip: tr('添加订阅'),
          onPressed: _add,
        ),
      ],
    ),
    body: ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final controller = _controller;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            GroupCard(
              children: [
                SettingsTile(
                  icon: Icons.add_link_rounded,
                  title: tr('添加订阅'),
                  subtitle: tr('支持 Clash YAML / Base64 / URI 列表'),
                  onTap: _add,
                ),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  leading: const SizedBox(
                    width: 36,
                    child: Icon(Icons.schedule_rounded),
                  ),
                  title: Text(tr('自动更新')),
                  trailing: DropdownButton<int>(
                    value: controller.autoUpdateHours,
                    underline: const SizedBox.shrink(),
                    items: [
                      DropdownMenuItem(value: 0, child: Text(tr('关闭'))),
                      DropdownMenuItem(value: 6, child: Text(tr('每 6 小时'))),
                      DropdownMenuItem(value: 12, child: Text(tr('每 12 小时'))),
                      DropdownMenuItem(value: 24, child: Text(tr('每 24 小时'))),
                    ],
                    onChanged: (value) {
                      if (value != null) controller.setAutoUpdateHours(value);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (controller.subscriptions.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: Text(
                  tr('暂无订阅'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            for (final sub in controller.subscriptions)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: _subscriptionTile(context, sub),
              ),
          ],
        );
      },
    ),
  );

  Widget _subscriptionTile(BuildContext context, Subscription sub) {
    final controller = _controller;
    final active = controller.activeSubscriptionId == sub.id;
    final updating = controller.updatingIds.contains(sub.id);
    final colors = Theme.of(context).colorScheme;
    final info = sub.userInfo;
    final updated = sub.updatedAt;
    final subtitleParts = [
      if (sub.nodeCount > 0) tr('{0} 个节点', [sub.nodeCount]),
      if (sub.formatName.isNotEmpty) sub.formatName,
      if (updated != null)
        tr('更新于 {0}', [
          '${updated.month}-${updated.day} '
              '${updated.hour.toString().padLeft(2, '0')}:'
              '${updated.minute.toString().padLeft(2, '0')}',
        ]),
      if (_trafficLabel(sub).isNotEmpty) _trafficLabel(sub),
      if (sub.lastError.isNotEmpty) sub.lastError,
    ];
    // GroupCard 把每个 child 做成独立胶囊：ListTile 与流量进度条
    // 必须同属一个 child，否则进度条会变成卡片下方单独一条细
    // 胶囊、看起来溢出到圆角外（2.2.4 真机截图）。
    return GroupCard(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              contentPadding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
              leading: IconButton(
                icon: Icon(
                  active
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: active ? colors.primary : colors.onSurfaceVariant,
                ),
                tooltip: tr('设为当前订阅'),
                onPressed: () => controller.setActiveSubscription(sub.id),
              ),
              title: Text(
                sub.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                subtitleParts.join(' · '),
                style: sub.lastError.isEmpty
                    ? null
                    : TextStyle(color: colors.error),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (updating)
                    const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.5),
                    )
                  else
                    IconButton(
                      icon: const Icon(Icons.refresh_rounded),
                      tooltip: tr('更新'),
                      onPressed: () => _update(sub),
                    ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    tooltip: tr('删除'),
                    onPressed: () => _remove(sub),
                  ),
                ],
              ),
              onTap: () => controller.setActiveSubscription(sub.id),
            ),
            if (info != null && info.total > 0)
              Padding(
                // 与标题文字左对齐（leading 图标区之后），完整收在
                // 卡片圆角内；进度条自身圆角裁剪。
                padding: const EdgeInsets.fromLTRB(64, 0, 16, 14),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    minHeight: 6,
                    value: (info.used / info.total).clamp(0, 1).toDouble(),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _AddSubscriptionDialog extends StatefulWidget {
  const _AddSubscriptionDialog();

  @override
  State<_AddSubscriptionDialog> createState() => _AddSubscriptionDialogState();
}

class _AddSubscriptionDialogState extends State<_AddSubscriptionDialog> {
  final _nameController = TextEditingController();
  final _urlController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlController.text.trim();
    if (url.isEmpty) return;
    Navigator.pop(context, (name: _nameController.text.trim(), url: url));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('添加订阅')),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 12,
      children: [
        TextField(
          controller: _urlController,
          autofocus: true,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: tr('订阅链接'),
            hintText: 'https://…',
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => _submit(),
        ),
        TextField(
          controller: _nameController,
          decoration: InputDecoration(
            labelText: tr('名称（可选）'),
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => _submit(),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr('取消')),
      ),
      FilledButton(onPressed: _submit, child: Text(tr('添加并更新'))),
    ],
  );
}
