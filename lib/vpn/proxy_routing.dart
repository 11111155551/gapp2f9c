/// 按模块分流的纯逻辑（可单测）。
///
/// 复用现有按源代理基础设施：ResourceSettings.sourceProxies
/// （`map[group]{mode,url}`，Go 侧 proxyRouter 按 withProxySource 上下文
/// 的 proxyGroup(source) 查表）。
///
/// - 勾选组 → manual + `socks5h://127.0.0.1:port`（远程 DNS，域名交核心解析）
/// - 未勾选组 → 显式 direct（覆盖全局 auto/系统代理，保证真直连）
/// - 开启前备份用户原有连接设置（快照），关闭时整体恢复，零残留。
library;

import '../models.dart';
import '../resource_settings.dart';

/// 可勾选条目：动漫、漫画 + 每个已装站源模块
/// （与设置页 _SourceChecklistTile 条目一致，随已装模块增减）。
/// 返回 (条目 id, 显示名, 分流组 id)。站源条目 id 为 site.id，
/// 分流组为 site.groupId（Go 侧 proxyGroup 的粒度）。
List<(String, String, String)> proxyModuleEntries() => [
  ('anime', '动漫', 'anime'),
  ('manga', '漫画', 'manga'),
  for (final site in SourceSite.allValues) (site.id, site.name, site.groupId),
];

/// 期望状态恢复决策（保活）：用户手动打开后一直保持开启，只有手动
/// 关闭才停。app 启动/核心异常后据此决定动作。
enum RestoreAction {
  /// 不做任何事（期望关闭，或无可用配置/未勾模块）。
  none,

  /// 核心已在运行（保活服务未死），只需按当前端口重写分流。
  applyRoutingOnly,

  /// 核心未运行，重新拉起核心并应用分流。
  startCore,
}

RestoreAction decideRestore({
  required bool desiredRunning,
  required bool coreRunning,
  required bool hasUsableConfig,
  required bool hasCheckedModules,
}) {
  if (!desiredRunning) return RestoreAction.none;
  if (coreRunning) return RestoreAction.applyRoutingOnly;
  if (!hasUsableConfig || !hasCheckedModules) return RestoreAction.none;
  return RestoreAction.startCore;
}

/// 分组视图（选择恢复纯逻辑用）：名字、成员、核心当前成员。
typedef GroupView = ({String name, List<String> members, String now});

/// 选择恢复决策结果。
class SelectionRestore {
  const SelectionRestore({
    required this.group,
    required this.node,
    this.fallbackFrom = '',
  });

  /// 要恢复到的分组与节点（节点可为嵌套分组名，如自动选择）。
  final String group;
  final String node;

  /// 非空表示用户原选节点已消失、已回退，原节点名在此（供提示）。
  final String fallbackFrom;

  bool get isFallback => fallbackFrom.isNotEmpty;
}

/// 决定恢复时选哪个节点：用户手动选择优先，核心分组的默认 now
/// （如「自动选择」）绝不覆盖用户选择。2.2.2 及以前的 bug 正是
/// 同步核心分组时用 group.now 覆盖并持久化了用户选择，退出重进
/// 后选中就变成自动选择。
///
/// - 保存的节点还在保存的分组里 → 原样恢复。
/// - 保存的分组没了/成员变了，但节点还在别的分组 → 恢复到那个分组。
/// - 节点只在节点名单里、分组信息缺失（provider 成员未同步等）
///   → 仍按保存的分组尝试恢复，不回退。
/// - 节点彻底消失 → 回退到保存分组的 now/第一个成员（无此分组则
///   第一个非 GLOBAL 分组），并标记 fallbackFrom 供 UI 提示。
/// - 从未选过（savedNode 空）→ 返回 null，保持核心默认。
SelectionRestore? resolveSelection({
  required String savedGroup,
  required String savedNode,
  required List<GroupView> groups,
  required Set<String> nodeNames,
}) {
  if (savedNode.isEmpty) return null;
  GroupView? saved;
  for (final group in groups) {
    if (group.name == savedGroup) saved = group;
  }
  if (saved != null && saved.members.contains(savedNode)) {
    return SelectionRestore(group: savedGroup, node: savedNode);
  }
  for (final group in groups) {
    if (group.name != 'GLOBAL' && group.members.contains(savedNode)) {
      return SelectionRestore(group: group.name, node: savedNode);
    }
  }
  if (nodeNames.contains(savedNode)) {
    return SelectionRestore(group: savedGroup, node: savedNode);
  }
  // 节点消失：回退。优先保存分组，其次第一个非 GLOBAL 分组。
  GroupView? fallbackGroup = saved;
  if (fallbackGroup == null || fallbackGroup.members.isEmpty) {
    for (final group in groups) {
      if (group.name != 'GLOBAL' && group.members.isNotEmpty) {
        fallbackGroup = group;
        break;
      }
    }
  }
  if (fallbackGroup == null || fallbackGroup.members.isEmpty) {
    // 无任何可用分组信息：不回退、不覆盖保存的选择，等下次同步。
    return SelectionRestore(group: savedGroup, node: savedNode);
  }
  final node = fallbackGroup.members.contains(fallbackGroup.now)
      ? fallbackGroup.now
      : fallbackGroup.members.first;
  return SelectionRestore(
    group: fallbackGroup.name,
    node: node,
    fallbackFrom: savedNode,
  );
}

/// 把用户选择真正应用到核心所需的 proxy.select 步骤（根分组在前）。
///
/// 规则入口通常是根分组（如漏网之鱼 → 节点选择 → 美国节点 → 节点）：
/// 只在子分组里选节点、父分组仍指向自动选择时，流量根本不走用户
/// 选的节点。所以从根分组到目标分组逐级 select；GLOBAL 含目标
/// 节点时一并指向它（全局模式下流量走 GLOBAL）。
List<(String, String)> selectionApplySteps({
  required List<GroupView> groups,
  required String group,
  required String node,
}) {
  final byName = {for (final g in groups) g.name: g};
  final steps = <(String, String)>[];
  final global = byName['GLOBAL'];
  if (global != null && global.members.contains(node)) {
    steps.add(('GLOBAL', node));
  }
  if (!byName.containsKey(group)) {
    steps.add((group, node));
    return steps;
  }
  // 根分组：不被任何其他分组当作成员的分组（GLOBAL 除外，单独处理）。
  final memberNames = {
    for (final g in groups)
      if (g.name != 'GLOBAL') ...g.members,
  };
  final roots = [
    for (final g in groups)
      if (g.name != 'GLOBAL' && !memberNames.contains(g.name)) g.name,
  ];
  // BFS 找根 → 目标分组的路径。
  final parent = <String, String?>{};
  final queue = <String>[];
  for (final root in roots) {
    parent[root] = null;
    queue.add(root);
  }
  var found = parent.containsKey(group);
  for (var i = 0; i < queue.length && !found; i++) {
    final current = queue[i];
    for (final member in byName[current]?.members ?? const <String>[]) {
      if (byName.containsKey(member) && !parent.containsKey(member)) {
        parent[member] = current;
        if (member == group) {
          found = true;
          break;
        }
        queue.add(member);
      }
    }
  }
  if (!found) {
    steps.add((group, node));
    return steps;
  }
  final path = <String>[];
  String? cursor = group;
  while (cursor != null) {
    path.add(cursor);
    cursor = parent[cursor];
  }
  final ordered = path.reversed.toList();
  for (var i = 0; i < ordered.length; i++) {
    steps.add((ordered[i], i + 1 < ordered.length ? ordered[i + 1] : node));
  }
  return steps;
}

/// 全部可勾选条目 id。
Set<String> allModuleEntryIds() => {
  for (final entry in proxyModuleEntries()) entry.$1,
};

/// 全选/取消全选：未全选时返回全部条目 id，已全选时返回空集。
Set<String> toggledAllChecked(Set<String> checkedEntryIds) {
  final all = allModuleEntryIds();
  return checkedEntryIds.containsAll(all) ? <String>{} : all;
}

/// 全部可分流组 id（去重）。
Set<String> allProxyGroups() => {
  for (final entry in proxyModuleEntries()) entry.$3,
};

/// 由勾选条目 id 推导勾选组 id。
Set<String> checkedGroupsOf(Set<String> checkedEntryIds) => {
  for (final entry in proxyModuleEntries())
    if (checkedEntryIds.contains(entry.$1)) entry.$3,
};

/// 生成开启代理后的连接设置：以用户原设置为基底，只覆盖已知分流组。
/// 未知组（已卸载模块的旧设置等）原样保留。
ResourceSettings routedSettings(
  ResourceSettings original, {
  required Set<String> checkedGroups,
  required Set<String> allGroups,
  required int port,
}) {
  final sourceProxies = Map<String, SourceProxy>.of(original.sourceProxies);
  for (final group in allGroups) {
    sourceProxies[group] = checkedGroups.contains(group)
        ? SourceProxy('manual', 'socks5h://127.0.0.1:$port')
        : const SourceProxy('direct');
  }
  return original.copyWith(sourceProxies: sourceProxies);
}
