import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/local_resources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('local resources only scan Candy/py and Candy/js', () async {
    final root = await Directory.systemTemp.createTemp('local-resources');
    addTearDown(() => root.delete(recursive: true));
    void write(String relative, String content) {
      final file = File('${root.path}/$relative');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('py/甲站.py', 'class Spider:\n    def homeContent(self, f): pass\n');
    write('py/helper.py', 'def decrypt(data): return data\n');
    write('js/乙站.js', 'export default class Spider { async homeContent() {} }');
    // 放错目录/根目录散放的不算本地资源。
    write('js/丙站.py', 'class Spider:\n    def homeContent(self, f): pass\n');
    write('py/丁站.js', 'export default class Spider { async homeContent() {} }');
    write('戊站.py', 'class Spider:\n    def homeContent(self, f): pass\n');
    // modules/ 是压缩模块目录，里面的脚本不算本地资源。
    write('modules/己站.py', 'class Spider:\n    def homeContent(self, f): pass\n');

    final sites = scanLocalResourceSites(root);
    expect(sites.map((site) => site.name), ['甲站', '乙站']);
    final scan = LocalResourceScan(rootPath: root.path, sites: sites);
    expect(scan.pythonCount, 1);
    expect(scan.jsCount, 1);

    final config =
        jsonDecode(localResourceConfigJson(sites)) as Map<String, dynamic>;
    final entries = config['sites'] as List<dynamic>;
    expect(entries, hasLength(2));
    expect((entries[0] as Map)['api'], './py/甲站.py');
    expect((entries[1] as Map)['api'], './js/乙站.js');
    final fileUrl = localConfigFileUrl(root.path);
    expect(fileUrl, startsWith('file://'));
    expect(fileUrl, endsWith('/config.json'));
    expect(isLocalConfigUrl(fileUrl), isTrue);
  });

  test(
    'writeLocalResourceFile imports into Candy/py and Candy/js',
    () async {
      final root = await Directory.systemTemp.createTemp('local-import');
      addTearDown(() => root.delete(recursive: true));
      final py = await writeLocalResourceFile(
        rootPath: root.path,
        isPython: true,
        fileName: '下载/甲站.py',
        bytes: 'class Spider: pass'.codeUnits,
      );
      expect(py.path, '${root.path}/py/甲站.py');
      final js = await writeLocalResourceFile(
        rootPath: root.path,
        isPython: false,
        fileName: '乙站.JS',
        bytes: 'export default {}'.codeUnits,
      );
      expect(js.path, '${root.path}/js/乙站.JS');
      expect(scanLocalResourceSites(root).map((site) => site.name), [
        '甲站',
        '乙站',
      ]);
      await expectLater(
        writeLocalResourceFile(
          rootPath: root.path,
          isPython: true,
          fileName: '丙站.js',
          bytes: const [],
        ),
        throwsFormatException,
      );
    },
  );

  test('legacy modules/py|js migrate to Candy/py|js', () async {
    final root = await Directory.systemTemp.createTemp('local-migrate');
    addTearDown(() => root.delete(recursive: true));
    void write(String relative, String content) {
      final file = File('${root.path}/$relative');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('modules/py/甲站.py', 'class Spider: pass');
    write('modules/js/乙站.js', 'export default {}');
    write('py/甲站.py', 'class Spider: pass  # 已有不覆盖');
    await ensureCandyDirectories(root.path);
    migrateLegacyLocalResourceDirs(root.path);
    expect(Directory('${root.path}/modules').existsSync(), isTrue);
    expect(File('${root.path}/py/甲站.py').readAsStringSync(), contains('已有'));
    expect(File('${root.path}/js/乙站.js').existsSync(), isTrue);
    expect(Directory('${root.path}/modules/js').existsSync(), isFalse);
  });

  test('config.json sits beside py/js, legacy local folder removed', () async {
    final root = await Directory.systemTemp.createTemp('local-config');
    addTearDown(() => root.delete(recursive: true));
    void write(String relative, String content) {
      final file = File('${root.path}/$relative');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('py/甲站.py', 'class Spider: pass');
    write('modules/local/config.json', '{"sites":[]}');
    write('modules/config.json', '{"sites":[]}');
    final sites = scanLocalResourceSites(root);
    await writeLocalResourceConfigFile(root.path, sites);
    expect(File('${root.path}/config.json').existsSync(), isTrue);
    final config =
        jsonDecode(File('${root.path}/config.json').readAsStringSync())
            as Map<String, dynamic>;
    expect(config['sites'], hasLength(1));
    expect(Directory('${root.path}/modules/local').existsSync(), isFalse);
    expect(File('${root.path}/modules/config.json').existsSync(), isFalse);
  });

  test('isLocalConfigUrl recognizes loopback and file:// manifest', () {
    expect(isLocalConfigUrl(localConfigUrl), isTrue);
    expect(
      isLocalConfigUrl('http://127.0.0.1:9983/local/config.json'),
      isTrue,
    );
    expect(isLocalConfigUrl('http://127.0.0.1:9979/other.json'), isFalse);
    expect(isLocalConfigUrl('https://example.com/local/config.json'), isFalse);
    // 落盘清单 file://.../config.json 命中；模块包「智能接口.json」不命中。
    expect(
      isLocalConfigUrl('file:///var/mobile/Containers/Data/App/Candy/config.json'),
      isTrue,
    );
    expect(
      isLocalConfigUrl('file:///data/Candy/智能接口.json'),
      isFalse,
    );
    expect(isLocalConfigUrl(''), isFalse);
    expect(isLocalConfigUrl(null), isFalse);
  });

  test(
    'server start is serialized and falls back when 9979 is taken',
    () async {
      final root = await Directory.systemTemp.createTemp('local-server');
      addTearDown(() => root.delete(recursive: true));
      HttpServer? blocker;
      try {
        blocker = await HttpServer.bind(InternetAddress.loopbackIPv4, 9979);
      } on SocketException {
        // 本机 9979 已被占，同样验证顺延。
      }
      addTearDown(() => blocker?.close(force: true));
      final ports = await Future.wait([
        LocalResourceServer.ensureStarted(root.path),
        LocalResourceServer.ensureStarted(root.path),
      ]);
      expect(ports[0], ports[1]);
      expect(ports[0], isNot(9979));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        Uri.parse(localConfigUrlForPort(ports[0])),
      );
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      final body = await response.transform(utf8.decoder).join();
      expect((jsonDecode(body) as Map)['sites'], isList);
    },
  );
}
