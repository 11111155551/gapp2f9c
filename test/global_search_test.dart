import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/search/global_search.dart';
import 'package:flutter_test/flutter_test.dart';

Drama drama(String source, String id, String title) =>
    Drama(id: id, source: source, title: title);

void main() {
  group('全局搜索合并', () {
    test('同名不同源并列保留，同源同 id 去重，相关性排序', () {
      final merged = mergeGlobalResults(
        [drama('a', '1', '霸总归来'), drama('b', '9', '霸总归来')],
        [
          drama('a', '1', '霸总归来'), // 同源重复，去掉
          drama('c', '2', '霸总'),
          drama('d', '3', '其他剧'),
          drama('e', '4', '霸总归来大结局'),
        ],
        '霸总归来',
      );
      expect(merged.map((d) => '${d.source}/${d.id}'), [
        'a/1',
        'b/9',
        'e/4',
        'c/2',
        'd/3',
      ]);
    });

    test('单源失败/超时不中断其他源，进度陆续回调', () async {
      final sources = [
        const SourceSite('a', '源A', ''),
        const SourceSite('bad', '源B', ''),
        const SourceSite('slow', '源C', ''),
        const SourceSite('d', '源D', ''),
      ];
      final progress = <int>[];
      final outcome = await runGlobalSearch(
        sources: sources,
        query: '霸总',
        perSourceTimeout: const Duration(milliseconds: 50),
        search: (source) async {
          switch (source.id) {
            case 'bad':
              throw Exception('源挂了');
            case 'slow':
              await Future<void>.delayed(const Duration(seconds: 1));
              return [drama('slow', '1', '霸总')];
            default:
              return [drama(source.id, '1', '霸总')];
          }
        },
        onBatch: (results, done, total) => progress.add(done),
      );
      expect(outcome.results.map((d) => d.source), containsAll(['a', 'd']));
      expect(outcome.results, hasLength(2));
      expect(outcome.failedSources, 2);
      expect(progress.last, 4);
    });

    test('取消后丢弃后续结果', () async {
      var cancelled = false;
      final outcome = await runGlobalSearch(
        sources: const [SourceSite('a', '源A', '')],
        query: '霸总',
        search: (source) async {
          cancelled = true;
          return [drama('a', '1', '霸总')];
        },
        isCancelled: () => cancelled,
      );
      expect(outcome.results, isEmpty);
    });
  });
}
