import 'dart:async';

import 'core_bridge.dart';
import 'local_store.dart';
import 'models.dart';

/// 聚合搜索 / 换源（对齐 FongMi 聚搜思路，自写实现）：
/// 全部可搜站源限并发逐源搜索，结果流式到达即展示，单源失败/
/// 超时不拖垮整批；同名剧保留各站源备选（换源靠它），不去重
/// 只留一份。quickSearch 站源与当前站源优先排前。
typedef AggregateSourceSearch = Future<List<Drama>> Function(
  SourceSite site,
  String query,
);

class AggregateGroup {
  const AggregateGroup(this.title, this.variants);
  final String title;

  /// 同名剧在各站源的备选，已按当前源/quickSearch/集数排序。
  final List<Drama> variants;
  Drama get first => variants.first;
}

class AggregateProgress {
  const AggregateProgress({
    required this.groups,
    required this.done,
    required this.total,
    required this.failed,
  });
  final List<AggregateGroup> groups;

  /// 已完成（含失败）的站源数 / 参与站源总数 / 失败数。
  final int done;
  final int total;
  final int failed;
  bool get finished => done >= total;
  int get variantCount =>
      groups.fold(0, (sum, group) => sum + group.variants.length);
}

class AggregateSearch {
  AggregateSearch(
    this.repository,
    this.store, {
    AggregateSourceSearch? search,
    // 同时出站搜索的站源数：收紧到 4，配合隧道槽限流，避免一次搜索
    // 上百条握手把节点并发打满。
    this.concurrency = 4,
    this.perSourceTimeout = const Duration(seconds: 12),
  }) : _search = search;

  final AppRepository repository;
  final LocalStore store;
  final AggregateSourceSearch? _search;
  final int concurrency;
  final Duration perSourceTimeout;

  /// 参与聚合的站源：可搜、已启用、当前用户可用；当前源与
  /// quickSearch 优先。excludeSource 用于换源时排除当前站。
  List<SourceSite> participating({String excludeSource = ''}) {
    final sites = [
      for (final site in store.sources)
        if (site.pagedSearch && site.id != excludeSource) site,
    ];
    int rank(SourceSite site) =>
        site.id == store.source ? 0 : (site.quickSearch ? 1 : 2);
    // 稳定排序：同档保持站源原顺序。
    final indexed = sites.indexed.toList()
      ..sort((a, b) {
        final byRank = rank(a.$2).compareTo(rank(b.$2));
        return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
      });
    return [for (final entry in indexed) entry.$2];
  }

  /// 流式聚合搜索。[exactTitle] 非空时只保留归一化标题完全一致
  /// 的结果（换源用，避免换到同名不同剧/续集）。
  Stream<AggregateProgress> search(
    String query, {
    String excludeSource = '',
    String exactTitle = '',
  }) {
    final keyword = query.trim();
    final sites = keyword.isEmpty
        ? const <SourceSite>[]
        : participating(excludeSource: excludeSource);
    final controller = StreamController<AggregateProgress>();
    if (sites.isEmpty) {
      controller.add(
        const AggregateProgress(groups: [], done: 0, total: 0, failed: 0),
      );
      unawaited(controller.close());
      return controller.stream;
    }
    final bySource = <String, List<Drama>>{};
    var done = 0;
    var failed = 0;
    var next = 0;
    var cancelled = false;
    controller.onCancel = () => cancelled = true;

    void emit() {
      if (cancelled || controller.isClosed) return;
      controller.add(
        AggregateProgress(
          groups: groupResults(
            bySource,
            sites,
            currentSource: store.source,
            exactTitle: exactTitle,
          ),
          done: done,
          total: sites.length,
          failed: failed,
        ),
      );
    }

    Future<void> worker() async {
      while (!cancelled && next < sites.length) {
        final site = sites[next++];
        try {
          final items = await _run(site, keyword).timeout(perSourceTimeout);
          if (items.isNotEmpty) bySource[site.id] = items;
        } catch (_) {
          failed++;
        }
        done++;
        emit();
      }
    }

    unawaited(() async {
      await Future.wait([
        for (var i = 0; i < concurrency && i < sites.length; i++) worker(),
      ]);
      if (!controller.isClosed) await controller.close();
    }());
    return controller.stream;
  }

  Future<List<Drama>> _run(SourceSite site, String query) async {
    final search = _search;
    if (search != null) return search(site, query);
    final page = await repository.catalog(site.id, query: query);
    return page.items;
  }

  /// 标题归一化：去空白/书名号/括号与常见季数后缀差异保留，
  /// 只做保守归一，避免把不同季误并。
  static String titleKey(String title) => title
      .replaceAll(RegExp(r'[\s《》\[\]（）()·:：,，.。!！?？\-—_]'), '')
      .toLowerCase();

  /// 分组排序：精确同名组优先，其次备选多的组；组内当前源、
  /// quickSearch、集数多者优先。同站同 id 去重。
  static List<AggregateGroup> groupResults(
    Map<String, List<Drama>> bySource,
    List<SourceSite> sites, {
    required String currentSource,
    String exactTitle = '',
  }) {
    final siteRank = {for (final (i, site) in sites.indexed) site.id: i};
    final quick = {for (final site in sites) site.id: site.quickSearch};
    final exactKey = exactTitle.isEmpty ? '' : titleKey(exactTitle);
    final groups = <String, List<Drama>>{};
    final seen = <String>{};
    for (final site in sites) {
      for (final drama in bySource[site.id] ?? const <Drama>[]) {
        final key = titleKey(drama.title);
        if (key.isEmpty) continue;
        if (exactKey.isNotEmpty && key != exactKey) continue;
        if (!seen.add('${drama.source}|${drama.id}')) continue;
        (groups[key] ??= []).add(drama);
      }
    }
    int variantRank(Drama drama) => drama.source == currentSource
        ? 0
        : (quick[drama.source] == true ? 1 : 2);
    final result = <AggregateGroup>[];
    for (final entry in groups.entries) {
      final variants = entry.value
        ..sort((a, b) {
          final byRank = variantRank(a).compareTo(variantRank(b));
          if (byRank != 0) return byRank;
          final byEpisodes = b.episodes.compareTo(a.episodes);
          if (byEpisodes != 0) return byEpisodes;
          return (siteRank[a.source] ?? 1 << 30).compareTo(
            siteRank[b.source] ?? 1 << 30,
          );
        });
      result.add(AggregateGroup(variants.first.title, variants));
    }
    result.sort((a, b) {
      final aExact = exactKey.isNotEmpty && titleKey(a.title) == exactKey;
      final bExact = exactKey.isNotEmpty && titleKey(b.title) == exactKey;
      if (aExact != bExact) return aExact ? -1 : 1;
      final byVariants = b.variants.length.compareTo(a.variants.length);
      if (byVariants != 0) return byVariants;
      return b.first.episodes.compareTo(a.first.episodes);
    });
    return result;
  }
}
