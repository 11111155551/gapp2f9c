/// 短剧全局搜索纯逻辑：并发查全部站源、单源失败/超时不影响其他源、
/// 结果陆续合并上屏。同名剧不同源并列保留（各自标注来源、点开走
/// 各自站源链路），只去掉同源同 id 的重复。
library;

import 'dart:async';

import '../../models.dart';

/// 合并一批新结果到已有结果：按 (source, id) 去重，标题与关键词
/// 越接近排越前（完全相等 > 开头匹配 > 包含 > 其他），同级保持
/// 到达顺序稳定。
List<Drama> mergeGlobalResults(
  List<Drama> existing,
  List<Drama> incoming,
  String query,
) {
  final seen = {
    for (final drama in existing) '${drama.source}\u0000${drama.id}',
  };
  final merged = [
    ...existing,
    for (final drama in incoming)
      if (seen.add('${drama.source}\u0000${drama.id}')) drama,
  ];
  final indexed = [for (var i = 0; i < merged.length; i++) (i, merged[i])];
  int rank(Drama drama) {
    final title = drama.title.trim();
    if (title == query) return 0;
    if (title.startsWith(query)) return 1;
    if (title.contains(query)) return 2;
    return 3;
  }

  indexed.sort((a, b) {
    final byRank = rank(a.$2).compareTo(rank(b.$2));
    return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
  });
  return [for (final entry in indexed) entry.$2];
}

/// 并发搜索全部站源。每源独立超时，失败/超时记入 failures 不中断；
/// [onBatch] 在每源返回时回调当前合并结果与进度（已查/共），
/// 结果陆续上屏。[isCancelled] 为真时丢弃后续结果（新搜索取消旧的）。
Future<({List<Drama> results, int failedSources})> runGlobalSearch({
  required List<SourceSite> sources,
  required String query,
  required Future<List<Drama>> Function(SourceSite source) search,
  Duration perSourceTimeout = const Duration(seconds: 15),
  bool Function()? isCancelled,
  void Function(List<Drama> results, int done, int total)? onBatch,
}) async {
  var results = <Drama>[];
  var done = 0;
  var failed = 0;
  await Future.wait([
    for (final source in sources)
      () async {
        try {
          final items = await search(source).timeout(perSourceTimeout);
          if (isCancelled?.call() ?? false) return;
          results = mergeGlobalResults(results, items, query);
        } catch (_) {
          failed++;
        } finally {
          done++;
          if (!(isCancelled?.call() ?? false)) {
            onBatch?.call(results, done, sources.length);
          }
        }
      }(),
  ]);
  return (results: results, failedSources: failed);
}
