import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'android_spiders.dart';
import 'catvod_configs.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'local_store.dart';
import 'smart_load.dart';
import 'ui/modules/module_install.dart';

/// 本地资源：影视配置的默认本地接口。
///
/// Candy 目录下分三个文件夹：`modules/` 放压缩模块包、
/// `py/` 放 Python 爬虫、`js/` 放 JS 爬虫（安卓
/// `/storage/emulated/0/Download/Candy/{modules,py,js}`），
/// 这里扫描两目录生成 FongMi 配置并落盘 `Candy/config.json`，
/// 内核直读该文件（file://），影视配置页点「本地资源」即重新
/// 扫描生成并载入（启动时同样），新放进去的爬虫热加载进来、
/// 删掉的随之消失。脚本 api 写本机 file:// 绝对路径，安装走
/// 与接口导入相同的 prepareCatvod 链，同目录依赖文件也在原地可达。
/// 本机回环服务（9979）仅作兜底保留，本地资源流程不再依赖它。
const localConfigUrl = 'http://127.0.0.1:9979/local/config.json';
const _localPort = 9979;

/// 本地资源清单落盘文件名（Candy/config.json）。
const localConfigFileName = 'config.json';

/// 本地清单落盘文件的 file:// 地址：内核直接读本地文件，
/// 不依赖本机回环服务（iOS 上回环服务可能未监听，连 9979 被拒）。
String localConfigFileUrl(String rootPath) =>
    Uri.file('$rootPath/$localConfigFileName').toString();

/// 判断「当前接口是本地资源」：认旧的回环地址，也认落盘的
/// file:// .../config.json（本地清单）。模块包场景的「智能接口.json」
/// 不是本地资源清单，不命中。
bool isLocalConfigUrl(String? address) {
  if (address == null) return false;
  final text = address.trim();
  if (RegExp(
    r'^http://127\.0\.0\.1:\d+/local/config\.json$',
  ).hasMatch(text)) {
    return true;
  }
  if (text.startsWith('file://')) {
    final path = Uri.tryParse(text)?.path ?? '';
    return path.endsWith('/$localConfigFileName');
  }
  return false;
}

String localConfigUrlForPort(int port) =>
    'http://127.0.0.1:$port/local/config.json';
const _androidCandyPath = '/storage/emulated/0/Download/Candy';

class LocalResourceScan {
  const LocalResourceScan({
    required this.rootPath,
    required this.sites,
    this.configUrl = '',
  });

  final String rootPath;
  final List<SmartLoadSite> sites;

  /// 本地清单地址（file://.../config.json），内核直读。
  final String configUrl;

  int get pythonCount => sites.where((site) => site.isPython).length;
  int get jsCount => sites.length - pythonCount;
}

/// Candy 根目录：安卓固定公共目录 Download/Candy，其它平台
/// 应用文档目录 Candy。下分 modules（压缩模块）/py/js 三文件夹。
Future<String> localResourceRootPath() async {
  if (Platform.isAndroid) return _androidCandyPath;
  final documents = await getApplicationDocumentsDirectory();
  return '${documents.path}/Candy';
}

/// 创建 Candy 三文件夹（modules/py/js），启动/刷新时调用，
/// 安装后首次启动即建好，方便用户直接放文件。
Future<void> ensureCandyDirectories(String rootPath) async {
  bool missing() => [
    'modules',
    'py',
    'js',
  ].any((name) => !Directory('$rootPath/$name').existsSync());
  for (final name in ['modules', 'py', 'js']) {
    try {
      await Directory('$rootPath/$name').create(recursive: true);
    } catch (_) {}
  }
  if (!missing()) return;
  // 安卓没给「全部文件访问」时直接建公共 Download/Candy 子目录
  // 会被系统拒（此前静默吞掉，py/js 文件夹一直没建出来）：
  // 走原生 MediaStore 在 Download/Candy/{modules,py,js} 落占位
  // 文件把目录建出来，不需要全部文件权限。
  if (Platform.isAndroid) {
    try {
      await const MethodChannel(
        'duanju/updater',
      ).invokeMethod<void>('ensureCandyDirectories');
    } catch (_) {}
  }
  if (missing()) {
    DiaryService.add(
      '[Local] Candy 三文件夹创建失败（$rootPath）：'
      '请在系统设置里给糖果开「全部文件访问」',
    );
  }
}

/// 旧版 py/js 在 modules/ 下，迁到 Candy/py、 Candy/js：
/// 逐文件移动、同名不覆盖，迁完删空旧目录。
void migrateLegacyLocalResourceDirs(String rootPath) {
  for (final name in ['py', 'js']) {
    final legacy = Directory('$rootPath/modules/$name');
    if (!legacy.existsSync()) continue;
    try {
      for (final entity in legacy.listSync(recursive: true)) {
        if (entity is! File) continue;
        final relative = entity.path.substring(legacy.path.length + 1);
        final target = File('$rootPath/$name/$relative');
        if (target.existsSync()) continue;
        target.parent.createSync(recursive: true);
        entity.renameSync(target.path);
      }
      if (legacy.listSync(recursive: true).whereType<File>().isEmpty) {
        legacy.deleteSync(recursive: true);
      }
    } catch (_) {}
  }
}

/// 只认 py/ 下的 .py 与 js/ 下的 .js（子目录递归），其余位置的
/// 脚本不算本地资源，避免模块包解压残留被误扫成站点。
List<SmartLoadSite> scanLocalResourceSites(Directory root) => [
  for (final site in scanSmartLoadDirectory(root))
    if ((site.isPython && site.relativePath.startsWith('py/')) ||
        (!site.isPython && site.relativePath.startsWith('js/')))
      site,
];

String localResourceConfigJson(List<SmartLoadSite> sites) =>
    const JsonEncoder.withIndent('  ').convert({
      'sites': [for (final site in sites) site.toConfigSite()],
    });

/// APP 内添加爬虫：把选中的文件写进 Candy/py 或 Candy/js，
/// 文件名只取 basename、扩展名必须与目录对应（.py/.js，大小写
/// 不敏感），同名覆盖由调用方先确认。返回落盘文件。
Future<File> writeLocalResourceFile({
  required String rootPath,
  required bool isPython,
  required String fileName,
  required List<int> bytes,
}) async {
  final name = fileName.split(RegExp(r'[/\\]')).last.trim();
  final extension = isPython ? '.py' : '.js';
  if (name.length <= extension.length ||
      !name.toLowerCase().endsWith(extension) ||
      name.startsWith('.')) {
    throw FormatException('不是 ${isPython ? 'Python' : 'JS'} 爬虫文件：$fileName');
  }
  final directory = Directory('$rootPath/${isPython ? 'py' : 'js'}');
  await directory.create(recursive: true);
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

/// 只扫描不生成：影视配置页本地资源列表展示用。
Future<LocalResourceScan> scanLocalResources() async {
  final rootPath = await localResourceRootPath();
  // 进影视配置页就把三文件夹建好，不等点「本地资源」。
  await ensureCandyDirectories(rootPath);
  return LocalResourceScan(
    configUrl: localConfigFileUrl(rootPath),
    rootPath: rootPath,
    sites: scanLocalResourceSites(Directory(rootPath)),
  );
}

/// 配置文件落 Candy 根目录 `config.json`，与 modules/py/js
/// 同级，不再建 local 文件夹；旧版 `modules/local/` 与
/// `modules/config.json`（自家生成的那份）顺手删掉。
/// 写不了不拦——内核直读落盘文件，读不到再按空清单处理。
Future<void> writeLocalResourceConfigFile(
  String rootPath,
  List<SmartLoadSite> sites,
) async {
  try {
    await Directory(rootPath).create(recursive: true);
    await File(
      '$rootPath/config.json',
    ).writeAsString(localResourceConfigJson(sites), flush: true);
  } catch (_) {}
  try {
    final legacyLocal = Directory('$rootPath/modules/local');
    if (await legacyLocal.exists()) {
      await legacyLocal.delete(recursive: true);
    }
  } catch (_) {}
  try {
    final legacyConfig = File('$rootPath/modules/config.json');
    if (await legacyConfig.exists()) {
      final decoded = jsonDecode(await legacyConfig.readAsString());
      if (decoded is Map && decoded['sites'] is List) {
        await legacyConfig.delete();
      }
    }
  } catch (_) {}
}

/// 扫描 py/js 两目录并生成配置：建好 Candy 三文件夹、迁移旧版
/// modules/py|js，配置落 `Candy/config.json`（与 py/js 同级，
/// 不再建 local 文件夹；写不了不拦）。返回扫描结果报数，
/// 清单地址为 file:// 供内核直读。
Future<LocalResourceScan> refreshLocalResources() async {
  final rootPath = await localResourceRootPath();
  await ensureCandyDirectories(rootPath);
  migrateLegacyLocalResourceDirs(rootPath);
  final sites = scanLocalResourceSites(Directory(rootPath));
  await writeLocalResourceConfigFile(rootPath, sites);
  // 清单落盘后由内核直读 file://，不再启动本机回环服务（iOS 上
  // 回环服务可能未监听，连 9979 被拒）。
  return LocalResourceScan(
    rootPath: rootPath,
    sites: sites,
    configUrl: localConfigFileUrl(rootPath),
  );
}

/// 回环配置服务：只绑 127.0.0.1:9979，只读。
/// `/local/config.json` 每次请求现扫现生成（放新文件不用重启
/// 也能被重新载入读到）；`/local/py/…`、`/local/js/…` 供脚本
/// 与同目录依赖文件，路径穿越一律拒绝。
class LocalResourceServer {
  static HttpServer? _server;
  static Future<int>? _starting;
  static String _rootPath = '';

  /// 实际监听端口（9979 被占顺延后为顺延端口）。
  static int port = _localPort;

  /// 串行启动：启动热加载与点「本地资源」并发时只绑一次，
  /// 此前两边同时 bind 9979，后到的一边直接报端口占用。
  static Future<int> ensureStarted(String rootPath) {
    _rootPath = rootPath;
    if (_server != null) return Future.value(port);
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  static Future<int> _start() async {
    // 优先 9979；被占时先探是不是自家服务（上个进程/并发残留），
    // 是就复用；是别的软件占的就顺延端口，不再整页报错。
    for (var candidate = _localPort; candidate < _localPort + 10; candidate++) {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidate,
        );
        _server = server;
        port = candidate;
        server.listen(_handle, onError: (_) {});
        if (candidate != _localPort) {
          DiaryService.add('[Local] 9979 被占用，本地资源服务改用 $candidate');
        }
        return port;
      } on SocketException {
        if (candidate == _localPort && await _probeOwnServer(candidate)) {
          port = candidate;
          return port;
        }
      }
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    port = server.port;
    server.listen(_handle, onError: (_) {});
    DiaryService.add('[Local] 本地资源服务改用随机端口 $port');
    return port;
  }

  /// 探 9979 上是不是自家本地资源服务（回配置 JSON）。
  static Future<bool> _probeOwnServer(int candidate) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(
        Uri.parse(localConfigUrlForPort(candidate)),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 2),
      );
      if (response.statusCode != HttpStatus.ok) return false;
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 2));
      final decoded = jsonDecode(body);
      return decoded is Map && decoded['sites'] is List;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      if (segments.length == 2 &&
          segments[0] == 'local' &&
          segments[1] == 'config.json') {
        final sites = scanLocalResourceSites(Directory(_rootPath));
        final body = utf8.encode(localResourceConfigJson(sites));
        response.headers.contentType = ContentType.json;
        response.headers.contentLength = body.length;
        if (request.method == 'GET') response.add(body);
        await response.close();
        return;
      }
      if (segments.length >= 3 &&
          segments[0] == 'local' &&
          (segments[1] == 'py' || segments[1] == 'js') &&
          !segments.contains('..')) {
        final relative = segments.sublist(1).join('/');
        final file = File('$_rootPath/$relative');
        final normalized = file.absolute.path;
        if (!normalized.startsWith('$_rootPath/${segments[1]}/') ||
            !await file.exists()) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        final length = await file.length();
        response.headers.contentType = ContentType(
          'text',
          'plain',
          charset: 'utf-8',
        );
        response.headers.contentLength = length;
        if (request.method == 'GET') {
          await response.addStream(file.openRead());
        }
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {}
    }
  }
}

var _syncing = false;

/// 启动热加载：重新扫描生成配置；当前接口正是本地资源时，
/// 把站点同步到最新（新装、更新、删掉消失），与影视配置页
/// 点按刷新载入同口径。当前接口是别的接口时只生成配置不动站点。
Future<void> refreshLocalResourcesOnStartup(
  AppRepository repository,
  LocalStore store,
) async {
  if (_syncing) return;
  _syncing = true;
  try {
    final scan = await refreshLocalResources();
    DiaryService.add(
      '[Local] 本地资源扫描：Python ${scan.pythonCount} 个，'
      'JS ${scan.jsCount} 个',
    );
    if (!isLocalConfigUrl(store.vodConfigAddress) ||
        !store.profile.admin ||
        store.locked ||
        scan.sites.isEmpty) {
      return;
    }
    final sites = await repository.catvodSites(url: scan.configUrl);
    final seenIds = <String>{};
    final supported = [
      for (final site in sites)
        if (site.supported && seenIds.add(androidSpiderSiteId(site.key))) site,
    ];
    if (supported.isEmpty) return;
    final installedBefore = await repository.modules();
    var succeeded = 0;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= supported.length) return;
        try {
          final module = await repository
              .prepareCatvod(supported[index])
              .timeout(const Duration(seconds: 90));
          await applyModuleInstall(repository, store, module);
          succeeded++;
        } catch (failure) {
          DiaryService.add(
            '[Local] 本地资源站点 ${supported[index].name} 载入失败：$failure',
          );
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 6 && i < supported.length; i++) worker(),
    ]);
    if (succeeded == 0) return;
    final keepIds = {
      for (final site in supported) androidSpiderSiteId(site.key),
    };
    for (final stale in replacedCatvodSites(
      installed: installedBefore,
      currentSiteIds: keepIds,
    )) {
      try {
        await repository.uninstallModule(stale.id);
      } catch (_) {}
    }
    try {
      await store.setSourceOrder([
        for (final site in supported) androidSpiderSiteId(site.key),
      ]);
    } catch (_) {}
    DiaryService.add('[Local] 本地资源热加载完成：$succeeded 个站点');
  } catch (failure) {
    DiaryService.add('[Local] 本地资源刷新失败：$failure');
  } finally {
    _syncing = false;
  }
}
