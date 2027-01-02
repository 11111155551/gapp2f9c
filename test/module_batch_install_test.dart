import 'package:duanju_app/ui/modules/module_install.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('本地文件批量安装', () {
    test('单个失败不中断其余，汇总成功/失败/警告与进度', () async {
      final progress = <String>[];
      final result = await installSequentially<String>(
        ['a.zip', 'bad.zip', 'c.zip', 'd.zip'],
        nameOf: (name) => name,
        install: (name) async {
          if (name == 'bad.zip') throw Exception('包损坏');
          if (name == 'c.zip') return 'c 已安装，但需手动登录';
          return null;
        },
        onProgress: (index, total, name) =>
            progress.add('${index + 1}/$total $name'),
      );
      expect(result.succeeded, 3);
      expect(result.failures, hasLength(1));
      expect(result.failures.single, contains('bad.zip'));
      expect(result.warnings, ['c 已安装，但需手动登录']);
      expect(progress, ['1/4 a.zip', '2/4 bad.zip', '3/4 c.zip', '4/4 d.zip']);
    });

    test('canContinue 为假时停止后续安装', () async {
      var calls = 0;
      final result = await installSequentially<String>(
        ['a.zip', 'b.zip', 'c.zip'],
        nameOf: (name) => name,
        install: (name) async {
          calls++;
          return null;
        },
        canContinue: () => calls < 1,
      );
      expect(result.succeeded, 1);
      expect(calls, 1);
    });
  });
}
