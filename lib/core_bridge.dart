import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'app_language.dart';
import 'models.dart';
import 'danmaku_models.dart';
import 'background_downloads.dart';
import 'local_store.dart';
import 'ranking_models.dart';
import 'cover_decoder.dart';
import 'catalog_updates.dart';
import 'download_collections.dart';
import 'mihomo.dart';
import 'proxy_agent.dart';
import 'resource_settings.dart';
import 'diary_service.dart';
import 'android_spiders.dart';
import 'app_update.dart';
import 'source_account.dart';
import 'slider_captcha_solver.dart';
import 'source_modules.dart';
import 'tmdb.dart';

typedef _NativeRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _DartRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NativeFree = Void Function(Pointer<Utf8>);
typedef _DartFree = void Function(Pointer<Utf8>);
typedef _NativeSymbols = ({
  DynamicLibrary library,
  _DartRequest request,
  _DartFree free,
});

final _hex32Pattern = RegExp(r'^[0-9a-f]{32}$');

_NativeSymbols? _nativeSymbols;

DynamicLibrary _openNativeLibrary() {
  if (Platform.isAndroid) {
    return DynamicLibrary.open('libduanju_core.so');
  }
  if (Platform.isLinux) {
    final bundled = path.join(
      path.dirname(Platform.resolvedExecutable),
      'lib',
      'libduanju_core.so',
    );
    return DynamicLibrary.open(
      File(bundled).existsSync() ? bundled : 'libduanju_core.so',
    );
  }
  if (Platform.isWindows) {
    return DynamicLibrary.open(
      path.join(path.dirname(Platform.resolvedExecutable), 'duanju_core.dll'),
    );
  }
  if (Platform.isIOS || Platform.isMacOS) {
    return DynamicLibrary.process();
  }
  throw UnsupportedError(tr('当前支持 Android、iOS、Windows、macOS 和 Linux'));
}

_NativeSymbols _resolveNativeSymbols() {
  final cached = _nativeSymbols;
  if (cached != null) return cached;
  final library = _openNativeLibrary();
  final request = library.lookupFunction<_NativeRequest, _DartRequest>(
    'DuanjuRequest',
  );
  final free = library.lookupFunction<_NativeFree, _DartFree>(
    'DuanjuFree',
    isLeaf: true,
  );
  return _nativeSymbols = (library: library, request: request, free: free);
}

String _nativeRequest(String body) {
  final symbols = _resolveNativeSymbols();
  final input = body.toNativeUtf8();
  Pointer<Utf8> output = nullptr;
  try {
    output = symbols.request(input);
    if (output == nullptr) {
      throw StateError(tr('本地核心没有返回结果'));
    }
    return output.toDartString();
  } finally {
    malloc.free(input);
    if (output != nullptr) {
      symbols.free(output);
    }
  }
}

Map<String, dynamic> _stringMap(Object? value) => value is Map<String, dynamic>
    ? value
    : Map<String, dynamic>.from(value as Map);

abstract final class _NativeWorkers {
  static const _maxIdle = 8;
  static final _idle = <SendPort>[];
  static final _pending = <int, (Completer<Map<String, dynamic>>, SendPort)>{};
  static ReceivePort? _inbox;
  static var _nextId = 0;

  static SendPort _ensureInbox() {
    final existing = _inbox;
    if (existing != null) return existing.sendPort;
    final port = _inbox = ReceivePort();
    port.listen((message) {
      final (id, result, error, stack) =
          message as (int, Map<String, dynamic>?, Object?, StackTrace?);
      final entry = _pending.remove(id);
      if (entry == null) return;
      final (completer, worker) = entry;
      if (_idle.length < _maxIdle) {
        _idle.add(worker);
      } else {
        worker.send(null);
      }
      if (error != null) {
        completer.completeError(error, stack);
      } else {
        completer.complete(result!);
      }
    });
    return port.sendPort;
  }

  static Future<Map<String, dynamic>> request(String body) async {
    final inbox = _ensureInbox();
    final worker = _idle.isNotEmpty ? _idle.removeLast() : await _spawn();
    final id = ++_nextId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = (completer, worker);
    worker.send((id, body, inbox));
    return completer.future;
  }

  static Future<SendPort> _spawn() async {
    final ready = ReceivePort();
    await Isolate.spawn(_serve, ready.sendPort);
    return await ready.first as SendPort;
  }

  static void _serve(SendPort ready) {
    final requests = ReceivePort();
    ready.send(requests.sendPort);
    requests.listen((message) {
      if (message == null) return requests.close();
      final (id, body, reply) = message as (int, String, SendPort);
      try {
        reply.send((
          id,
          jsonDecode(_nativeRequest(body)) as Map<String, dynamic>,
          null,
          null,
        ));
      } catch (error, stack) {
        try {
          reply.send((id, null, error, stack));
        } catch (_) {
          reply.send((id, null, RemoteError('$error', '$stack'), stack));
        }
      }
    });
  }
}

class AppFailure implements Exception {
  AppFailure(this.message, {this.code = '', this.retryAt});

  factory AppFailure.fromNative(Map<String, dynamic> response) {
    final retryAt = response['retryAt'];
    return AppFailure(
      response['error'] as String? ?? tr('读取失败，请重试'),
      code: response['code'] as String? ?? '',
      retryAt: retryAt is String ? DateTime.tryParse(retryAt) : null,
    );
  }

  final DateTime? retryAt;
  final String message;
  final String code;
  @override
  String toString() => message;
}

class CoverAsset {
  const CoverAsset.file(this.path) : bytes = null;
  const CoverAsset.memory(this.bytes) : path = null;
  final String? path;
  final Uint8List? bytes;
}

abstract class AppRepository {
  /// 最近一次 DLNA 发现的环节统计（供投屏弹层回显，定位设备列表为空的原因）。
  Map<String, Object?>? lastCastDiag;

  Future<void> syncIncognito(String mode, {bool clear = false}) async {}
  Future<void> resetNetwork() async {}

  Future<void> recordVideoDiagnostic(
    String message, {
    String source = '',
  }) async {
    DiaryService.add('[Video] $message');
  }

  Future<ResourceSettings> resourceSettings() async => const ResourceSettings();

  /// 播放器停滞/报错时回读 Python 爬虫站点自带诊断（红果等 action("diag")）。
  Future<void> attachSpiderDiag(String source) async {}

  Future<ProxyAgentState> proxyAgentStatus() async =>
      const ProxyAgentState.empty();
  Future<ProxyAgentState> proxyAgentImport(String url) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentRefresh() async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentApplySubscription(String url) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentDeleteSubscription(String url) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentSelect(String id) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentEnable(bool enabled) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentRecover() async =>
      const ProxyAgentState.empty();
  Future<ProxyAgentState> proxyAgentSpeedTest(List<String> ids) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentClear() async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentTrafficReset() async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentMode(String mode) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentMeasure(String method, String url) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentProxyLogOn(bool on) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentSetAutoSwitch(bool on) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentRules({
    required List<String> direct,
    required List<String> proxy,
  }) async => throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentSaveScene(String name) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentApplyScene(String name) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ProxyAgentState> proxyAgentDeleteScene(String name) async =>
      throw AppFailure(tr('当前环境不支持 App 内代理'));
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async => throw AppFailure(tr('当前环境不支持资源设置'));

  Future<MihomoStatus> mihomoStatus() async => const MihomoStatus();
  Future<MihomoStatus> mihomoAction(
    String action, {
    Map<String, dynamic> input = const {},
  }) async => throw AppFailure(tr('当前环境不支持代理内核'));
  Future<List<MihomoGroup>> mihomoGroups() async => const [];
  Future<Map<String, int>> mihomoDelay(String group) async => const {};
  Future<String> mihomoLocalConfig() async => '';
  final catalogUpdates = CatalogUpdates();
  final _downloadListeners = <VoidCallback>[];
  void addDownloadListener(VoidCallback listener) =>
      _downloadListeners.add(listener);
  void removeDownloadListener(VoidCallback listener) =>
      _downloadListeners.remove(listener);
  void notifyDownloadsChanged() {
    for (final listener in List.of(_downloadListeners)) {
      listener();
    }
  }

  Future<void> cancelPreload() async {}
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) async => null;
  Future<List<CastDevice>> castDevices() async =>
      throw AppFailure(tr('当前环境不支持投屏'));
  Future<void> castPlay(
    CastDevice device,
    Drama drama,
    Episode episode, {
    int quality = 0,
    double position = 0,
  }) async => throw AppFailure(tr('当前环境不支持投屏'));
  Future<CastStatus> castStatus() async => throw AppFailure(tr('当前环境不支持投屏'));
  Future<void> castControl(String command, {double position = 0}) async {}
  Future<void> cancelDanmaku() async {}
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async => throw AppFailure(tr('当前环境不支持弹幕'));
  Future<void> cancelCatalog() async {}
  Future<void> cancelSuggestions() async {}
  Future<void> cancelRecommendations() async {}
  Future<Drama?> supplementMetadata(Drama drama) async => null;
  Future<List<DramaSeason>> seasons(Drama drama) async => const [];
  Future<Drama> followCheck(Drama drama, {bool force = false}) async =>
      (await detail(drama)).drama;
  Future<List<DramaSeason>> followSeasons(
    Drama drama, {
    bool force = false,
  }) async => seasons(drama);
  Future<CatalogPage> recommendations(
    String source,
    String genre, {
    bool more = false,
    bool force = false,
  }) async => throw AppFailure(tr('当前环境不支持推荐'));
  Future<List<RankingBoard>> rankingBoards() async => const [];
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async => throw AppFailure(tr('当前环境不支持榜单'));
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => [CatalogCategory.all];
  bool get supportsSourceManagement => false;
  Future<List<SourceModule>> modules() async => const [];
  Future<ModuleStore> moduleIndex({String url = ''}) async =>
      throw AppFailure(tr('当前环境不支持模块商店'));
  Future<SourceModule> prepareModule({
    String file = '',
    String url = '',
    String indexed = '',
    bool bundled = false,
  }) async => throw AppFailure(tr('当前环境不支持安装模块'));
  Future<List<CatvodSite>> catvodSites({
    String url = '',
    String text = '',
  }) async => throw AppFailure(tr('当前环境不支持载入影视接口'));
  Future<SourceModule> prepareCatvod(CatvodSite site) async =>
      throw AppFailure(tr('当前环境不支持载入影视接口'));

  /// 检查已装爬虫更新（订阅配置+代码哈希）；force 跳过 24 小时节流。
  Future<List<Map<String, dynamic>>> catvodRefresh({
    String id = '',
    bool force = false,
  }) async => const [];

  /// 落雪音源脚本：初始化并返回 {id, info, sources}。
  Future<Map<String, dynamic>> lxInit(String script) async =>
      throw AppFailure(tr('当前环境不支持落雪音源'));

  /// 调用音源脚本解析 musicUrl/lyric/pic，返回脚本原始结果。
  Future<Object?> lxRequest({
    required String scriptId,
    String script = '',
    required String source,
    required String action,
    required Map<String, Object?> info,
  }) async => throw AppFailure(tr('当前环境不支持落雪音源'));
  Future<String> installModule(String token) async =>
      throw AppFailure(tr('当前环境不支持安装模块'));
  Future<void> uninstallModule(String id) async =>
      throw AppFailure(tr('当前环境不支持卸载模块'));
  Future<List<ModuleIndexEntry>> bundledIndex() async =>
      throw AppFailure(tr('当前环境不支持模块索引'));
  Future<({String file, String fileName, int count, List<String> skipped})>
      exportModule([String id = '']) async =>
      throw AppFailure(tr('当前环境不支持导出模块'));
  Future<({List<({String file, String name})> packages, List<String> failures})>
      expandModuleArchive(String file) async =>
      throw AppFailure(tr('当前环境不支持导入模块包'));
  Future<String> exportCompatRules() async =>
      '{"version":1,"rules":[]}';
  Future<String> updateBundledModules() async => '';
  Future<ModuleCode> moduleCode(String id) async =>
      throw AppFailure(tr('当前环境不支持导出模块'));
  Future<List<int>> modulePackageBytes(String token) async =>
      throw AppFailure(tr('当前环境不支持下载模块'));
  Map<String, int> missingSourceDownloads() => const {};
  Future<List<String>> suggestions(String source, String query) async =>
      const [];
  Future<Map<String, dynamic>> storage() async => {};
  Future<String> downloadDirectory() async =>
      (await storage())['directory'] as String? ?? '';
  Future<({String path, String reason})> moveDownloads(
    String directory,
  ) async => throw AppFailure(tr('当前环境不支持迁移'));
  Future<int> workLease(String id, String command) async => 0;
  Future<int> cacheBytes() async => 0;
  Future<void> clearCache() async => throw AppFailure(tr('当前环境不支持清理缓存'));
  Future<List<String>> deleteAllData() async =>
      throw AppFailure(tr('当前环境不支持删除数据'));
  bool get supportsDownloads => false;
  Future<List<DownloadJob>> downloads() async => [];
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async => throw AppFailure(tr('当前环境不支持下载'));
  Future<void> controlDownloads(String command, {String id = ''}) async {}
  Future<DownloadConversion> beginConversion(String id) async =>
      throw AppFailure(tr('当前环境不支持处理下载'));
  Future<void> finishConversion(
    String id,
    String result, {
    int durationMs = 0,
  }) async {}
  Future<int> cacheDownloadDanmaku(String id, {int durationMs = 0}) async =>
      throw AppFailure(tr('当前环境不支持缓存弹幕'));
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids,
  ) async {
    final completed = <String>[], failures = <String, String>{};
    for (final id in ids.toSet()) {
      try {
        await controlDownloads(command, id: id);
        completed.add(id);
      } catch (error) {
        failures[id] = error.toString();
      }
    }
    return DownloadBatchResult(completed: completed, failures: failures);
  }

  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) => enqueueDownloads(detail, episodes, quality: quality);
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async =>
      null;
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => resolve(drama, episode, quality: quality);
  Future<AppUpdate?> checkUpdate(String version) async => null;
  Future<String> resolveUpdateDownload(String url) async => url;
  Future<void> reportUsage(String version) async {}
  Future<bool> sourceDevices(String source, {bool register = false}) async =>
      true;
  Future<SourceAccount> sourceAccount(String source) async =>
      const SourceAccount();
  Future<SliderCaptcha> sourceAccountCaptcha(String source) async =>
      throw AppFailure(tr('当前版本不支持登录此站源'));
  Future<SourceAccount> sourceAccountLogin(
    String source,
    Map<String, Object?> payload,
  ) async => throw AppFailure(tr('当前版本不支持登录此站源'));
  Future<SourceAccount> sourceAccountLogout(String source) async =>
      const SourceAccount();

  /// 把浏览器里过验证拿到的 Cookie 交给原生内核，模块请求时按域名自动带上。
  Future<void> setModuleCookies(Map<String, String> cookies) async {}

  /// 把过验证时用的 UA 交给内核：cf_clearance 跟 UA 绑定，必须一致才生效。
  Future<void> setModuleUserAgents(Map<String, String> agents) async {}

  Future<String> installId() async => '';
  Future<SourceAccount> ensureGuestSourceAccount(String source) async =>
      sourceAccount(source);
  Future<void> initialize();
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    String lane = '',
    bool force = false,
  });
  Future<CatalogPage> cached(String source, {String category = ''});
  Future<CoverAsset> cover(Drama drama, {bool force = false});
  bool coverCached(Drama drama) => false;
  String? knownCover(Drama drama) => null;
  CoverAsset? cachedCover(Drama drama) => null;
  void forgetCover(Drama drama) {}
  Future<DramaDetail> detail(Drama drama);
  Future<PlaybackPlan> resolve(Drama drama, Episode episode, {int quality = 0});
  Future<PlaybackPlan> fallback(PlaybackPlan current);
  Future<void> cancelPlayback();
  Future<void> release(String session);
}

class NativeRepository extends AppRepository {
  static final _coverDecoder = CoverDecoder();
  static final _coverPaths = <String, String>{};
  static final _memoryCovers = <String, Uint8List>{};
  static final _coverInflight = <String, Future<CoverAsset>>{};
  NativeRepository({this.background = false, this.nativeRequest});
  final bool background;
  @visibleForTesting
  final Future<Map<String, dynamic>> Function(String body)? nativeRequest;
  LocalStore? access;

  /// Python 爬虫站点（安卓/PC 内置引擎，iOS 明确报错跳过）。
  final _androidSpiders = AndroidSpiderService();

  List<SourceSite> _nativeSources = const [];
  List<SourceSite> _moduleSources = const [];
  final _readOwner = DateTime.now().microsecondsSinceEpoch.toString();
  int _readSequence = 0;
  final _activeReads = <String, int>{};
  bool _initialized = false;

  void _adminPermission() {
    if (access != null && (access!.locked || !access!.profile.admin)) {
      throw AppFailure(tr('仅管理员可修改本机资源设置'));
    }
  }

  Future<ProxyAgentState> _proxyAgent(Map<String, dynamic> input) async {
    _adminPermission();
    return ProxyAgentState.fromJson(
      await _call({'action': 'proxyAgent', ...input}),
    );
  }

  @override
  Future<ProxyAgentState> proxyAgentStatus() =>
      _proxyAgent({'command': 'status'});

  @override
  Future<ProxyAgentState> proxyAgentImport(String url) =>
      _proxyAgent({'command': 'import', 'url': url});

  @override
  Future<ProxyAgentState> proxyAgentRefresh() =>
      _proxyAgent({'command': 'refresh'});

  @override
  Future<ProxyAgentState> proxyAgentApplySubscription(String url) =>
      _proxyAgent({'command': 'applySubscription', 'source': url});

  @override
  Future<ProxyAgentState> proxyAgentDeleteSubscription(String url) =>
      _proxyAgent({'command': 'deleteSubscription', 'source': url});

  @override
  Future<ProxyAgentState> proxyAgentSelect(String id) =>
      _proxyAgent({'command': 'select', 'source': id});

  @override
  Future<ProxyAgentState> proxyAgentEnable(bool enabled) =>
      _proxyAgent({'command': enabled ? 'enable' : 'disable'});

  @override
  Future<ProxyAgentState> proxyAgentRecover() =>
      _proxyAgent({'command': 'recover'});

  @override
  Future<ProxyAgentState> proxyAgentSpeedTest(List<String> ids) =>
      _proxyAgent({'command': 'speedtest', 'jobIds': ids});

  @override
  Future<ProxyAgentState> proxyAgentClear() =>
      _proxyAgent({'command': 'clear'});

  @override
  Future<ProxyAgentState> proxyAgentTrafficReset() =>
      _proxyAgent({'command': 'trafficReset'});

  @override
  Future<ProxyAgentState> proxyAgentMode(String mode) =>
      _proxyAgent({'command': 'mode', 'source': mode});

  @override
  Future<ProxyAgentState> proxyAgentMeasure(String method, String url) =>
      _proxyAgent({
        'command': method != '' && url == ''
            ? 'measureMethod'
            : method == '' && url != ''
                ? 'measureUrl'
                : 'measure',
        'source': method,
        'url': url,
      });

  Future<ProxyAgentState> proxyAgentProxyLogOn(bool on) =>
      _proxyAgent({'command': 'proxyLogOn', 'source': on ? 'on' : 'off'});

  Future<ProxyAgentState> proxyAgentSetAutoSwitch(bool on) =>
      _proxyAgent({'command': 'autoSwitch', 'source': on ? 'on' : 'off'});

  @override
  Future<ProxyAgentState> proxyAgentRules({
    required List<String> direct,
    required List<String> proxy,
  }) => _proxyAgent({
    'command': 'rules',
    'proxyDirect': direct,
    'proxyProxy': proxy,
  });

  @override
  Future<ProxyAgentState> proxyAgentSaveScene(String name) =>
      _proxyAgent({'command': 'sceneSave', 'proxyScene': name});

  @override
  Future<ProxyAgentState> proxyAgentApplyScene(String name) =>
      _proxyAgent({'command': 'sceneApply', 'proxyScene': name});

  @override
  Future<ProxyAgentState> proxyAgentDeleteScene(String name) =>
      _proxyAgent({'command': 'sceneDelete', 'proxyScene': name});

  @override
  Future<ResourceSettings> resourceSettings() async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({'action': 'resourceSettings'}),
    );
  }

  @override
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({
        'action': 'saveResourceSettings',
        'settings': settings.toJson(),
      }),
    );
  }

  @override
  Future<MihomoStatus> mihomoStatus() async {
    _adminPermission();
    return MihomoStatus.fromJson(await _call({'action': 'mihomoStatus'}));
  }

  @override
  Future<MihomoStatus> mihomoAction(
    String action, {
    Map<String, dynamic> input = const {},
  }) async {
    _adminPermission();
    return MihomoStatus.fromJson(await _call({'action': action, ...input}));
  }

  @override
  Future<List<MihomoGroup>> mihomoGroups() async {
    _adminPermission();
    final data = await _call({'action': 'mihomoGroups'});
    return [
      for (final item in data['items'] as List? ?? const [])
        if (item is Map)
          MihomoGroup.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  @override
  Future<Map<String, int>> mihomoDelay(String group) async {
    _adminPermission();
    final data = await _call({'action': 'mihomoDelay', 'source': group});
    return {
      for (final entry in (data['delays'] as Map? ?? const {}).entries)
        if (entry.key is String) entry.key as String: intValue(entry.value),
    };
  }

  @override
  Future<String> mihomoLocalConfig() async {
    _adminPermission();
    final data = await _call({'action': 'mihomoLocalConfig'});
    return data['text'] as String? ?? '';
  }

  Future<Map<String, dynamic>> _read(
    String scope,
    Map<String, dynamic> input,
  ) async {
    final sequence = ++_readSequence;
    _activeReads[scope] = sequence;
    try {
      return await _call({
        ...input,
        'session': '$_readOwner:$scope',
        'sequence': sequence,
      });
    } finally {
      if (_activeReads[scope] == sequence) _activeReads.remove(scope);
    }
  }

  Future<void> _cancelReads(String prefix) async {
    final reads = _activeReads.entries
        .where((entry) => entry.key.startsWith(prefix))
        .toList();
    await Future.wait(
      reads.map((entry) async {
        try {
          await _call({
            'action': 'cancelRead',
            'session': '$_readOwner:${entry.key}',
            'sequence': entry.value,
          });
        } catch (_) {}
      }),
    );
  }

  @override
  Future<void> cancelDanmaku() => _cancelReads('danmaku');

  @override
  Future<void> cancelPreload() => _cancelReads('preload');

  /// Python/JS 爬虫给出的上游直链 + sample 级 CENC 密钥，交壳原生 Go 代理
  /// 起本地代理分段解密；返回带本地代理 URL / session 的 PlaybackPlan。
  Future<PlaybackPlan> _openExternalCenc({
    required String source,
    required String url,
    required String cencKey,
    Map<String, String> headers = const {},
    String referer = '',
    String userAgent = '',
    int quality = 0,
  }) async {
    final data = await _call({
      'action': 'openExternalCenc',
      'source': source,
      'quality': quality,
      'url': url,
      'external': {
        'url': url,
        'cencKey': cencKey,
        'referer': referer,
        'userAgent': userAgent,
        'headers': headers,
      },
    });
    return PlaybackPlan.fromJson(data);
  }

  @override
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
  }) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return _androidSpiders.resolve(drama, episode);
    }
    return PlaybackPlan.fromJson(
      await _read('preload', {
        'action': 'preload',
        'drama': drama.toJson(),
        'chapter': episode.raw,
        'index': episode.number,
        'quality': quality,
        'force': online || access?.canDownload == false,
      }),
    );
  }

  @override
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async {
    if (!plan.hasDanmaku) {
      throw AppFailure(tr('本集暂不支持弹幕'));
    }
    return DanmakuPage.fromJson(
      await _read('danmaku', {
        'action': 'danmaku',
        'playbackSession': plan.session,
        'startMs': startMs,
        'durationMs': durationMs,
      }),
      episodeId: plan.danmakuId,
      startMs: startMs,
      durationMs: durationMs,
    );
  }

  @override
  Future<List<CastDevice>> castDevices() async {
    final result = await _call({'action': 'cast', 'command': 'discover'});
    lastCastDiag = switch (result['diag']) {
      final Map<Object?, Object?> m => Map<String, Object?>.from(m),
      _ => null,
    };
    return [
      for (final row in (result['items'] as List? ?? []).whereType<Map>())
        (id: row['id'] as String? ?? '', name: row['name'] as String? ?? ''),
    ];
  }

  @override
  Future<void> castPlay(
    CastDevice device,
    Drama drama,
    Episode episode, {
    int quality = 0,
    double position = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持投屏'));
    }
    await _call({
      'action': 'cast',
      'command': 'play',
      'device': device.id,
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'startMs': (position * 1000).round(),
    });
  }

  @override
  Future<CastStatus> castStatus() async {
    final result = await _call({'action': 'cast', 'command': 'status'});
    final push = result['push'];
    if (push is String && push.isNotEmpty) {
      lastCastDiag = Map<String, Object?>.from(lastCastDiag ?? const {})
        ..['push'] = push;
    }
    return (
      state: result['state'] as String? ?? 'stopped',
      position: intValue(result['positionMs']) / 1000,
      duration: intValue(result['durationMs']) / 1000,
    );
  }

  @override
  Future<void> castControl(String command, {double position = 0}) async {
    await _call({
      'action': 'cast',
      'command': command,
      'startMs': (position * 1000).round(),
    });
  }

  @override
  Future<void> cancelCatalog() => _cancelReads('catalog-');
  @override
  Future<void> cancelSuggestions() => _cancelReads('suggestions');
  @override
  Future<void> cancelRecommendations() => _cancelReads('recommendations-');

  @override
  Future<CatalogPage> recommendations(
    String source,
    String genre, {
    bool more = false,
    bool force = false,
  }) async {
    _authorize(source, browse: true);
    if (_androidSpiders.isAndroidSource(source)) {
      return _androidSpiders.recommendations(source, more: more, force: force);
    }
    final result = await _read('recommendations-$source-$genre', {
      'action': 'recommendations',
      'source': source,
      'category': genre,
      'command': more ? 'more' : '',
      'force': force,
    });
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  @override
  Future<Drama?> supplementMetadata(Drama drama) async {
    if (!SourceSite.byId(drama.source).metadata) return null;
    final result = await _read('metadata', {
      'action': 'metadata',
      'drama': drama.toJson(),
    });
    return Drama.fromJson(Map<String, dynamic>.from(result['drama'] as Map));
  }

  @override
  Future<Drama> followCheck(Drama drama, {bool force = false}) async {
    _authorize(drama.source);
    if (_androidSpiders.isAndroidSource(drama.source)) {
      return (await _androidSpiders.detail(drama)).drama;
    }
    final result = await _call({
      'action': 'followCheck',
      'drama': drama.toJson(),
      if (force) 'force': true,
    });
    return Drama.fromJson(Map<String, dynamic>.from(result['drama'] as Map));
  }

  @override
  Future<List<DramaSeason>> followSeasons(
    Drama drama, {
    bool force = false,
  }) async {
    _authorize(drama.source);
    if (_androidSpiders.isAndroidSource(drama.source)) return const [];
    final result = await _call({
      'action': 'followSeasons',
      'drama': drama.toJson(),
      if (force) 'force': true,
    });
    return [
      for (final row in result['items'] as List? ?? const [])
        DramaSeason.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  bool get supportsSourceManagement => true;

  @override
  Future<List<RankingBoard>> rankingBoards() async {
    if (access != null && !access!.locked && !access!.canBrowse) {
      return const [];
    }
    final result = await _call({'action': 'rankingBoards'});
    return [
          for (final row in result['items'] as List? ?? [])
            RankingBoard.fromJson(Map<String, dynamic>.from(row as Map)),
        ]
        .where(
          (board) =>
              SourceSite.isAvailable(board.source) &&
              (access?.allowsSource(board.source) ?? true),
        )
        .toList();
  }

  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async {
    _authorize(board.source, browse: true);
    final result = await _call({
      'action': 'rankings',
      'board': board.id,
      'page': page,
      'force': force,
    });
    _ingestCoverPaths(result['coverPaths']);
    return RankingPage.fromJson(result);
  }

  void _authorize(String source, {bool download = false, bool browse = false}) {
    if (!SourceSite.isAvailable(source)) {
      throw AppFailure(tr('当前版本不包含此站源'));
    }
    if (access == null) return;
    if (access!.locked ||
        !access!.allowsSource(source) ||
        download && !access!.canDownload ||
        browse && !access!.canBrowse) {
      throw AppFailure(tr('当前用户没有此操作权限'));
    }
  }

  void _downloadPermission() {
    if (access != null && (access!.locked || !access!.canDownload)) {
      throw AppFailure(tr('当前用户仅支持在线观看'));
    }
  }

  @override
  Future<List<String>> suggestions(String source, String query) async {
    _authorize(source, browse: true);
    if (_androidSpiders.isAndroidSource(source)) {
      return _androidSpiders.suggestions(source, query);
    }
    final result = await _read('suggestions', {
      'action': 'suggestions',
      'source': source,
      'query': query,
    });
    return (result['items'] as List? ?? []).whereType<String>().toList();
  }

  @override
  Future<String> downloadDirectory() async {
    _downloadPermission();
    return (await _call({'action': 'downloadDirectory'}))['directory']
            as String? ??
        '';
  }

  @override
  Future<Map<String, dynamic>> storage() async {
    _downloadPermission();
    return _call({'action': 'storage'});
  }

  @override
  Future<({String path, String reason})> moveDownloads(String directory) async {
    _downloadPermission();
    if (access != null && !access!.profile.admin) {
      throw AppFailure(tr('仅管理员可更改下载目录'));
    }
    await BackgroundDownloads.ensureStarted();
    await workLease('storage', 'start');
    try {
      final result = await _call({
        'action': 'moveDownloads',
        'directory': directory,
      });
      notifyDownloadsChanged();
      return (
        path: result['leftover'] as String? ?? '',
        reason: result['leftoverReason'] as String? ?? '',
      );
    } finally {
      await workLease('storage', 'end');
    }
  }

  @override
  Future<int> workLease(String id, String command) async => intValue(
    (await _call({
      'action': 'workLease',
      'jobId': id,
      'command': command,
    }))['count'],
  );

  @override
  Future<int> cacheBytes() async =>
      intValue((await _call({'action': 'cache'}))['bytes']);

  @override
  Future<void> clearCache() async {
    await _call({'action': 'clearCache'});
    _coverPaths.clear();
    _memoryCovers.clear();
  }

  @override
  Future<void> syncIncognito(String mode, {bool clear = false}) async {
    if (clear) _memoryCovers.clear();
    await _call({'action': 'setIncognito', 'incognito': mode, 'clear': clear});
  }

  @override
  Future<void> resetNetwork() async {
    if (!_initialized) return;
    await _call({'action': 'resetNetwork'});
  }

  @override
  Future<List<String>> deleteAllData() async {
    if (access != null && !access!.profile.admin) {
      throw AppFailure(tr('仅管理员可删除全部数据'));
    }
    await workLease('storage', 'start');
    try {
      final result = await _call({'action': 'deleteAllData'});
      await _androidSpiders.clear();
      _publishSources();
      notifyDownloadsChanged();
      return [
        for (final item in result['leftover'] as List? ?? const []) '$item',
      ];
    } catch (_) {
      await workLease('storage', 'end');
      rethrow;
    }
  }

  int _playbackSequence = DateTime.now().microsecondsSinceEpoch;
  (String, List<DownloadJob>) _downloadCache = ('', const []);
  List<DownloadJob> _visibleDownloads = const [];

  @override
  Future<AppUpdate?> checkUpdate(String version) async {
    final result = await _call({'action': 'checkUpdate', 'version': version});
    return result['available'] == true
        ? AppUpdate(
            version: result['version'] as String,
            url: result['url'] as String,
            downloadUrl: result['downloadUrl'] as String? ?? '',
            size: (result['size'] as num? ?? 0).toInt(),
            sha256: result['sha256'] as String? ?? '',
          )
        : null;
  }

  @override
  Future<String> resolveUpdateDownload(String url) async {
    final result = await _call({'action': 'resolveUpdateDownload', 'url': url});
    return result['url'] as String;
  }

  @override
  Future<void> reportUsage(String version) async {
    await _call({'action': 'reportUsage', 'version': version});
  }

  @override
  Future<bool> sourceDevices(String source, {bool register = false}) async =>
      (await _call({
        'action': 'sourceDevices',
        'source': source,
        if (register) 'command': 'register',
      }))['ready'] ==
      true;

  void _sourceAccountPermission() {
    if (access != null && (access!.locked || !access!.profile.admin)) {
      throw AppFailure(tr('仅管理员可登录或退出站源账号'));
    }
  }

  @override
  Future<SourceAccount> sourceAccount(String source) async =>
      SourceAccount.fromJson(
        await _call({'action': 'sourceAccount', 'source': source}),
      );

  @override
  Future<SliderCaptcha> sourceAccountCaptcha(String source) async {
    _sourceAccountPermission();
    return SliderCaptcha.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'captcha',
      }),
    );
  }

  @override
  Future<SourceAccount> sourceAccountLogin(
    String source,
    Map<String, Object?> payload,
  ) async {
    _sourceAccountPermission();
    return SourceAccount.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'login',
        'account': payload,
      }),
    );
  }

  @override
  Future<SourceAccount> sourceAccountLogout(String source) async {
    _sourceAccountPermission();
    return SourceAccount.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'logout',
      }),
    );
  }

  @override
  Future<void> setModuleCookies(Map<String, String> cookies) async {
    await _call({'action': 'moduleCookies', 'account': cookies});
  }

  @override
  Future<void> setModuleUserAgents(Map<String, String> agents) async {
    await _call({'action': 'moduleUserAgents', 'account': agents});
  }

  @override
  Future<String> installId() async =>
      (await _call({'action': 'installId'}))['id'] as String? ?? '';

  final _guestLogins = <String, Future<SourceAccount>>{};

  @override
  Future<SourceAccount> ensureGuestSourceAccount(String source) async {
    _sourceAccountPermission();
    final pending = _guestLogins[source];
    if (pending != null) return pending;
    late final Future<SourceAccount> future;
    future = _ensureGuestSourceAccount(source).whenComplete(() {
      if (identical(_guestLogins[source], future)) {
        _guestLogins.remove(source);
      }
    });
    _guestLogins[source] = future;
    return future;
  }

  Future<SourceAccount> _ensureGuestSourceAccount(String source) async {
    final current = await sourceAccount(source);
    if (current.loggedIn || !current.guest) return current;
    final id = (await installId()).trim();
    if (!_hex32Pattern.hasMatch(id)) {
      throw AppFailure(tr('设备号无效'));
    }
    final sliderCaptcha = current.usesSliderCaptcha;
    try {
      final registered = await _guestAccount(
        source,
        'register',
        id,
        sliderCaptcha: sliderCaptcha,
      );
      if (registered.loggedIn) return registered;
    } catch (failure) {
      if (!_guestAccountExists(failure)) rethrow;
    }
    return _guestAccount(source, 'login', id, sliderCaptcha: sliderCaptcha);
  }

  Future<SourceAccount> _guestAccount(
    String source,
    String command,
    String id, {
    required bool sliderCaptcha,
  }) async {
    if (!sliderCaptcha) {
      return SourceAccount.fromJson(
        await _call({
          'action': 'sourceAccount',
          'source': source,
          'command': command,
          'account': {'identifier': id, 'password': id},
        }),
      );
    }
    final scene = command == 'register' ? 'register' : 'login';
    for (var attempt = 0; attempt < 3; attempt++) {
      final captcha = await _guestCaptcha(source, scene);
      final track = await solveSliderCaptcha(captcha);
      try {
        return SourceAccount.fromJson(
          await _call({
            'action': 'sourceAccount',
            'source': source,
            'command': command,
            'account': {
              'identifier': id,
              'password': id,
              'captchaId': captcha.id,
              'track': track.toJson(),
            },
          }),
        );
      } catch (failure) {
        if (attempt == 2 || !_guestCaptchaFailure(failure)) rethrow;
      }
    }
    throw AppFailure(tr('安全验证失败'));
  }

  Future<SliderCaptcha> _guestCaptcha(String source, String scene) async =>
      SliderCaptcha.fromJson(
        await _call({
          'action': 'sourceAccount',
          'source': source,
          'command': 'captcha',
          'account': {'scene': scene},
        }),
      );

  bool _guestCaptchaFailure(Object failure) {
    final message = '$failure';
    return message.contains('安全验证') || message.contains('验证码');
  }

  bool _guestAccountExists(Object failure) {
    final message = '$failure';
    return message.contains('已存在') ||
        message.contains('已注册') ||
        message.contains('重复') ||
        message.contains('占用');
  }

  bool _inputIncognito(Map<String, dynamic> input) {
    final store = access;
    if (store == null || store.locked) return false;
    if (store.incognitoBrowse == 'all') return true;
    final direct = input['source'];
    if (direct is String && direct.isNotEmpty) return store.isIncognito(direct);
    final drama = input['drama'];
    if (drama is Map && drama['source'] is String) {
      return store.isIncognito(drama['source'] as String);
    }
    return false;
  }

  static const _unrestrictedActions = {
    'initialize',
    'release',
    'cancelPlayback',
    'cancelRead',
    'updateSystemProxy',
    'resetNetwork',
    'recordVideoDiagnostic',
    'setIncognito',
    'openExternalCenc',
  };
  static const _unrestrictedCastCommands = {'stop', 'active'};
  static const _unrestrictedLanCommands = {
    'stop',
    'respond',
    'cancel',
    'disconnect',
  };
  static const _browseActions = {
    'catalog',
    'cached',
    'categories',
    'recommendations',
    'cachedRecommendations',
    'suggestions',
  };
  static const _dramaActions = {
    'cover',
    'prepareCover',
    'detail',
    'seasons',
    'metadata',
    'resolve',
    'preload',
    'enqueueDownloads',
    'localPlayback',
  };
  static const _downloadActions = {
    'downloads',
    'controlDownloads',
    'controlDownloadBatch',
    'beginConversion',
    'cacheDownloadDanmaku',
    'storage',
    'downloadDirectory',
    'moveDownloads',
    'workLease',
  };
  static const _cancellableReadActions = {
    'catalog',
    'categories',
    'suggestions',
    'recommendations',
    'metadata',
    'danmaku',
    'preload',
  };
  static const _sourceTimeoutActions = {
    'catalog',
    'categories',
    'suggestions',
    'recommendations',
    'rankings',
    'rankingBoards',
    'metadata',
    'danmaku',
    'preload',
    'detail',
    'seasons',
    'followCheck',
    'followSeasons',
    'resolve',
    'fallback',
  };

  void _ingestCoverPaths(Object? raw) {
    if (raw is! Map || raw.isEmpty) return;
    for (final entry in raw.entries) {
      final key = entry.key;
      final file = entry.value;
      if (key is String && file is String && file.isNotEmpty) {
        _rememberCover(key, file);
      }
    }
  }

  Future<Map<String, dynamic>> _call(Map<String, dynamic> input) async {
    final stopwatch = Stopwatch()..start();
    final action = input['action'] as String;
    // 子命令（proxyAgent 的 enable/import/speedtest/select…）记进超时/异常日志，
    // 否则只看到 action=proxyAgent，定位不到具体挂在哪条命令。
    final subCommand = input['command'] ?? input['source'] ?? '';
    try {
      final unrestricted =
          _unrestrictedActions.contains(action) ||
          action == 'workLease' && input['command'] == 'end' ||
          action == 'finishConversion' ||
          action == 'cast' &&
              _unrestrictedCastCommands.contains(input['command']) ||
          action == 'lan' &&
              _unrestrictedLanCommands.contains(input['command']);
      final epoch = access?.profileEpoch;
      if (!unrestricted && access?.locked == true) {
        throw AppFailure(tr('请先解锁当前用户'));
      }
      if (_browseActions.contains(action)) {
        _authorize(input['source'] as String, browse: true);
      }
      if (_dramaActions.contains(action) ||
          action == 'cast' && input['command'] == 'play') {
        _authorize(
          (input['drama'] as Map)['source'] as String,
          download: action == 'enqueueDownloads' || action == 'localPlayback',
        );
      }
      if (!unrestricted && _downloadActions.contains(action)) {
        _downloadPermission();
      }
      if (action == 'resolve' && access != null && !access!.canDownload) {
        input['force'] = true;
      }
      if (!input.containsKey('incognito') && access != null) {
        input['incognito'] = access!.locked ? 'off' : access!.incognitoBrowse;
      }
      if (access != null) {
        input['logging'] = access!.playbackPreferences.diagnosticLogging;
      }
      final body = jsonEncode(input);
      final response = await (nativeRequest ?? _NativeWorkers.request)(body).timeout(
        Duration(
          seconds: action == 'moveDownloads' || action == 'deleteAllData'
              ? 620
              : action == 'cacheDownloadDanmaku'
              ? 130
              : action == 'danmaku'
              ? 15
              : action == 'preload'
              ? 20
              : 70,
        ),
      );
      if (response['ok'] != true) {
        throw AppFailure.fromNative(response);
      }
      final data = response['data'];
      if (!unrestricted && epoch != access?.profileEpoch) {
        if (data is Map && data['session'] is String) {
          await release(data['session'] as String);
        }
        if (action == 'workLease' && input['command'] == 'start') {
          await workLease(input['jobId'] as String, 'end');
        }
        throw AppFailure(tr('用户已切换，请重新操作'));
      }
      return data is Map ? _stringMap(data) : {};
    } on AppFailure {
      rethrow;
    } on TimeoutException {
      if (input['session'] is String &&
          input['sequence'] is int &&
          _cancellableReadActions.contains(input['action'])) {
        unawaited(
          _call({
            'action': 'cancelRead',
            'session': input['session'],
            'sequence': input['sequence'],
          }).catchError((Object _) => <String, dynamic>{}),
        );
      }
      if (!_inputIncognito(input)) {
        final tag = subCommand == '' ? action : '$action($subCommand)';
        DiaryService.add('[Core] $tag 超时（耗时 ${stopwatch.elapsed.inSeconds}s）');
      }
      throw AppFailure(
        _sourceTimeoutActions.contains(input['action'])
            ? tr('站源响应超时，请重试')
            : tr('操作超时，请重试'),
      );
    } catch (error) {
      if (!_inputIncognito(input)) {
        final tag = subCommand == '' ? action : '$action($subCommand)';
        DiaryService.add('[Core] $tag 调用异常（耗时 ${stopwatch.elapsed.inSeconds}s）：$error');
      }
      final text = '$error';
      throw AppFailure(
        error is UnsupportedError ||
                text.contains('Failed to load dynamic library') ||
                text.contains('Failed to lookup symbol')
            ? tr('本地核心加载失败，请使用完整安装包重新安装')
            : tr('应用内部出错，请重试；反复出现时请带上日记反馈'),
      );
    }
  }

  void _installSources(Object? rows) {
    _nativeSources = [
      for (final row in rows as List? ?? const [])
        SourceSite.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
    _publishSources();
  }

  void _publishSources() {
    // 合并去重：同 id 时 Dart 侧站源（安卓爬虫）优先，
    // 避免与 Go 同名模块（如站点形态切换残留）重复出现。
    final byId = <String, SourceSite>{};
    for (final site in [
      ..._moduleSources,
      ..._nativeSources,
      ..._androidSpiders.sites,
    ]) {
      byId[site.id] = site;
    }
    SourceSite.install(byId.values);
    access?.sourcesChanged();
  }

  /// 统一站源列表：影视配置的接口站点也进全部站源。
  /// 原生源表/安卓爬虫表漏掉的已装接口站（JS/type4/Python）
  /// 从模块列表补发布，同 id 时完整站源优先覆盖此兜底。
  void _publishModuleSources(List<SourceModule> modules) {
    final sites = [
      for (final module in modules) ?catvodModuleSourceSite(module),
    ];
    // 每次都发布：此前「未变化就跳过」会让站源表在被其它路径
    // 覆盖/过期后一直缺接口站（本地 py 不进全部站源弹窗），
    // 发布本身只是合并小列表，代价可忽略。
    _moduleSources = sites;
    _publishSources();
  }

  @override
  Future<List<SourceModule>> modules() async {
    _adminPermission();
    final result = await _call({'action': 'modules'});
    final native = [
      for (final row in result['items'] as List? ?? const [])
        SourceModule.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
    final androidIds = {
      for (final module in _androidSpiders.modules) module.id,
    };
    final merged = [
      for (final module in native)
        if (!androidIds.contains(module.id)) module,
      ..._androidSpiders.modules,
    ];
    // 模块列表与站源同序：配置导入时已把站序写进 sourceOrder，
    // JS（Go）与 Python（安卓）两路合并后按它排，
    // 未在顺序表里的保持原相对顺序排在其后（带下标保证稳定）。
    final orderIndex = <String, int>{
      for (var i = 0; i < SourceSite.order.length; i++) SourceSite.order[i]: i,
    };
    _publishModuleSources(merged);
    if (orderIndex.isEmpty) return merged;
    final indexed = [for (var i = 0; i < merged.length; i++) (i, merged[i])]
      ..sort((a, b) {
        final rankA = orderIndex[a.$2.id] ?? orderIndex.length + a.$1;
        final rankB = orderIndex[b.$2.id] ?? orderIndex.length + b.$1;
        return rankA.compareTo(rankB);
      });
    return [for (final entry in indexed) entry.$2];
  }

  @override
  Future<ModuleStore> moduleIndex({String url = ''}) async {
    _adminPermission();
    final result = await _call({'action': 'moduleIndex', 'url': url});
    return ModuleStore(
      [
        for (final row in result['items'] as List? ?? const [])
          ModuleIndexEntry.fromJson(Map<String, dynamic>.from(row as Map)),
      ],
      warning: result['warning'] as String? ?? '',
      indexSignature: result['indexSignature'] as String? ?? '',
    );
  }

  @override
  Future<SourceModule> prepareModule({
    String file = '',
    String url = '',
    String indexed = '',
    bool bundled = false,
  }) async {
    _adminPermission();
    return SourceModule.fromJson(
      await _call({
        'action': 'prepareModule',
        'file': file,
        'url': url,
        'source': indexed,
        'bundled': bundled,
      }),
    );
  }

  @override
  Future<List<CatvodSite>> catvodSites({
    String url = '',
    String text = '',
  }) async {
    _adminPermission();
    final result = await _call({
      'action': 'catvodSites',
      'url': url,
      'message': text,
    });
    return [
      for (final row in result['sites'] as List? ?? const [])
        CatvodSite.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<SourceModule> prepareCatvod(CatvodSite site) async {
    _adminPermission();
    // Python 爬虫走内置引擎通道（安卓 Chaquopy / PC 离线包，
    // iOS 在服务内明确报错）；Java（csp_）已不支持，同样分流
    // 到服务内明确报错。JS/type4 走 Go 核心内置引擎，全端不变。
    if (isAndroidSpiderSite(site.raw)) {
      return _androidSpiders.prepare(site.raw);
    }
    return SourceModule.fromJson(
      await _call({'action': 'prepareCatvod', 'account': site.raw}),
    );
  }

  @override
  Future<List<Map<String, dynamic>>> catvodRefresh({
    String id = '',
    bool force = false,
  }) async {
    _adminPermission();
    // 指定单个安卓爬虫时只刷它；全量刷新合并 Go 与安卓两路结果。
    if (id.isNotEmpty && _androidSpiders.isAndroidSource(id)) {
      final items = await _androidSpiders.refresh(force: force);
      _publishSources();
      return [
        for (final item in items)
          if (item['id'] == id) item,
      ];
    }
    final result = await _call({
      'action': 'catvodRefresh',
      'source': id,
      'force': force,
    });
    _installSources(result['sources']);
    final items = [
      for (final row in result['items'] as List? ?? const [])
        if (row is Map) Map<String, dynamic>.from(row),
    ];
    if (id.isEmpty) {
      items.addAll(await _androidSpiders.refresh(force: force));
      _publishSources();
    }
    return items;
  }

  @override
  Future<Map<String, dynamic>> lxInit(String script) async {
    _adminPermission();
    return _call({
      'action': 'lxInit',
      'music': {'script': script},
    });
  }

  @override
  Future<Object?> lxRequest({
    required String scriptId,
    String script = '',
    required String source,
    required String action,
    required Map<String, Object?> info,
  }) async {
    final result = await _call({
      'action': 'lxRequest',
      'music': {
        'scriptId': scriptId,
        'script': script,
        'source': source,
        'action': action,
        'info': info,
      },
    });
    return result['result'];
  }

  @override
  Future<String> installModule(String token) async {
    _adminPermission();
    if (token.startsWith(androidSpiderTokenPrefix)) {
      final id = await _androidSpiders.install(token);
      _publishSources();
      return id;
    }
    final result = await _call({'action': 'installModule', 'token': token});
    _installSources(result['sources']);
    return result['source'] as String;
  }

  @override
  Future<void> uninstallModule(String id) async {
    _adminPermission();
    if (_androidSpiders.isAndroidSource(id)) {
      await _androidSpiders.uninstall(id);
      _publishSources();
      return;
    }
    final result = await _call({'action': 'uninstallModule', 'source': id});
    _installSources(result['sources']);
  }

  @override
  Future<List<ModuleIndexEntry>> bundledIndex() async {
    _adminPermission();
    final result = await _call({'action': 'bundledIndex'});
    return [
      for (final row in result['items'] as List? ?? const [])
        ModuleIndexEntry.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<({String file, String fileName, int count, List<String> skipped})>
      exportModule([String id = '']) async {
    _adminPermission();
    final result = await _call({'action': 'exportModule', 'source': id});
    return (
      file: result['file'] as String,
      fileName: result['fileName'] as String,
      count: result['count'] as int? ?? 0,
      skipped: [
        for (final row in result['skipped'] as List? ?? const []) '$row',
      ],
    );
  }

  @override
  Future<({List<({String file, String name})> packages, List<String> failures})>
      expandModuleArchive(String file) async {
    _adminPermission();
    final result = await _call({'action': 'expandModuleArchive', 'file': file});
    final files = [
      for (final row in result['files'] as List? ?? const []) '$row',
    ];
    final names = [
      for (final row in result['names'] as List? ?? const []) '$row',
    ];
    return (
      packages: [
        for (var i = 0; i < files.length; i++)
          (file: files[i], name: i < names.length ? names[i] : files[i]),
      ],
      failures: [
        for (final row in result['failures'] as List? ?? const []) '$row',
      ],
    );
  }

  @override
  Future<String> exportCompatRules() async {
    final data = await _call({'action': 'exportCompatRules'});
    return data['rules'] as String? ?? '{"version":1,"rules":[]}';
  }

  @override
  Future<ModuleCode> moduleCode(String id) async {
    _adminPermission();
    if (_androidSpiders.isAndroidSource(id)) {
      throw AppFailure(tr('安卓爬虫站源不支持导出，请在新设备重新导入配置'));
    }
    return ModuleCode.fromJson(
      await _call({'action': 'exportModule', 'source': id}),
    );
  }

  @override
  Future<List<int>> modulePackageBytes(String token) async {
    _adminPermission();
    final result = await _call({
      'action': 'exportModulePackage',
      'token': token,
    });
    return base64Decode(result['name'] as String? ?? '');
  }

  @override
  /// 检查内置模块（红果）远程新版并热更新，返回更新到的版本号，
  /// 无新版或失败返回空串（保留旧版）。
  Future<String> updateBundledModules() async {
    final result = await _call({'action': 'updateBundledModules'});
    if (result['updated'] == true) {
      _installSources(result['sources']);
      return result['version'] as String? ?? '';
    }
    return '';
  }

  @override
  Map<String, int> missingSourceDownloads() {
    final counts = <String, int>{};
    for (final job in _downloadCache.$2) {
      final source = job.drama.source;
      if (!SourceSite.isAvailable(source)) {
        counts[source] = (counts[source] ?? 0) + 1;
      }
    }
    return counts;
  }

  @override
  Future<void> recordVideoDiagnostic(
    String message, {
    String source = '',
  }) async {
    final store = access;
    if (store != null &&
        !store.locked &&
        (source.isNotEmpty
            ? store.isIncognito(source)
            : store.incognitoBrowse == 'all')) {
      return;
    }
    debugPrint('[Diary] [Video] $message');
    try {
      await _call({
        'action': 'recordVideoDiagnostic',
        'message': message,
        if (source.isNotEmpty) 'source': source,
      });
    } catch (_) {
      DiaryService.add('[Video] $message');
      DiaryService.add('[Video] 写入诊断文件失败');
    }
  }

  @override
  Future<void> initialize({
    Directory? supportDirectory,
    Directory? cacheDirectory,
    Directory? externalDirectory,
  }) async {
    final (directory, cache, external) = await (
      supportDirectory != null
          ? Future.value(supportDirectory)
          : getApplicationSupportDirectory(),
      cacheDirectory != null
          ? Future.value(cacheDirectory)
          : getApplicationCacheDirectory(),
      externalDirectory != null || !Platform.isAndroid
          ? Future<Directory?>.value(externalDirectory)
          : getExternalStorageDirectory(),
    ).wait;
    if (!background) {
      DiaryService.nativeLogPath = path.join(directory.path, 'logs', 'app.log');
    }
    final build = await _call({
      'action': 'initialize',
      'directory': directory.path,
      'cache': cache.path,
      if (external != null) 'downloads': path.join(external.path, 'downloads'),
    });
    _initialized = true;
    // 已移除的媒体库站源存量配置（含登录令牌）不再读取，启动时清掉；
    // 其历史/追剧记录按未安装站源安全忽略，不崩。
    try {
      await for (final entry in directory.list()) {
        final name = path.basename(entry.path);
        if (entry is File &&
            (name.endsWith('-servers.json') ||
                name.endsWith('-servers.json.tmp'))) {
          await entry.delete();
        }
      }
    } catch (_) {}
    _androidSpiders.externalCencOpener = _openExternalCenc;
    await _androidSpiders.load(directory);
    _installSources(build['sources']);
    if (!background) {
      unawaited(BackgroundDownloads.prepare());
      SystemProxyMonitor.start((value) async {
        await _call({'action': 'updateSystemProxy', 'systemProxy': value});
      });
    }
  }

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async {
    if (_androidSpiders.isAndroidSource(source)) {
      _authorize(source, browse: true);
      return _androidSpiders.categories(source);
    }
    final result = await _read('categories-$source', {
      'action': 'categories',
      'source': source,
      'force': force,
    });
    return [
      for (final row in result['items'] as List? ?? const [])
        CatalogCategory.fromJson(_stringMap(row)),
    ];
  }

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    String lane = '',
    bool force = false,
  }) async {
    if (_androidSpiders.isAndroidSource(source)) {
      _authorize(source, browse: true);
      return _androidSpiders.catalog(
        source,
        page: page,
        query: query,
        category: category,
      );
    }
    final result = await _read(
      switch ((query.isEmpty, lane.isEmpty)) {
        (false, _) => 'catalog-$source-search',
        (true, true) => 'catalog-$source',
        (true, false) => 'catalog-$source-$lane',
      },
      {
        'action': 'catalog',
        'source': source,
        'page': page,
        'query': query,
        'category': category,
        'force': force,
      },
    );
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  @override
  Future<CatalogPage> cached(String source, {String category = ''}) async {
    if (_androidSpiders.isAndroidSource(source)) {
      return CatalogPage(const []);
    }
    final result = await _call({
      'action': 'cached',
      'source': source,
      'category': category,
    });
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  bool _isCoverIncognito(Drama drama) =>
      access != null && !access!.locked && access!.isIncognito(drama.source);

  @override
  bool coverCached(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    return _isCoverIncognito(drama)
        ? _memoryCovers.containsKey(key)
        : _coverPaths.containsKey(key);
  }

  @override
  String? knownCover(Drama drama) => _isCoverIncognito(drama)
      ? null
      : _coverPaths['${drama.id}\u0000${drama.cover}'];

  @override
  CoverAsset? cachedCover(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    if (_isCoverIncognito(drama)) {
      return switch (_memoryCovers[key]) {
        final bytes? => CoverAsset.memory(bytes),
        null => null,
      };
    }
    return switch (_coverPaths[key]) {
      final file? => CoverAsset.file(file),
      null => null,
    };
  }

  @override
  void forgetCover(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    if (_isCoverIncognito(drama)) {
      _memoryCovers.remove(key);
    } else {
      _coverPaths.remove(key);
    }
  }

  @override
  Future<CoverAsset> cover(Drama drama, {bool force = false}) {
    final key = '${drama.id}\u0000${drama.cover}';
    if (force) return _loadCover(drama, key, force: true);
    final pending = _coverInflight[key];
    if (pending != null) return pending;
    final future = _loadCover(drama, key);
    _coverInflight[key] = future;
    future.whenComplete(() => _coverInflight.remove(key)).ignore();
    return future;
  }

  Future<CoverAsset> _loadCover(
    Drama drama,
    String key, {
    bool force = false,
  }) async {
    final incognito = _isCoverIncognito(drama);
    if (incognito) {
      final known = force ? null : _memoryCovers[key];
      if (known != null) {
        _authorize(drama.source);
        return CoverAsset.memory(known);
      }
    } else {
      final known = force ? null : _coverPaths[key];
      if (known != null) {
        _authorize(drama.source);
        return CoverAsset.file(known);
      }
    }
    final epoch = access?.profileEpoch;
    if (drama.source == tmdbSourceId) {
      // TMDB 趋势海报是公开直链，不经站源校验；只放行官方图片域名。
      final uri = Uri.tryParse(drama.cover);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host != 'image.tmdb.org') {
        throw AppFailure(tr('海报暂不可用'));
      }
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        final request = await client.getUrl(uri);
        final response = await request.close().timeout(
          const Duration(seconds: 15),
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw AppFailure(tr('海报暂不可用'));
        }
        final bytes = await response.fold<List<int>>(
          [],
          (all, chunk) => all..addAll(chunk),
        );
        if (epoch != access?.profileEpoch) {
          throw AppFailure(tr('用户已切换，请重新操作'));
        }
        return CoverAsset.memory(
          _rememberMemoryCover(key, Uint8List.fromList(bytes)),
        );
      } finally {
        client.close(force: true);
      }
    }
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      final bytes = await _androidSpiders.coverBytes(drama);
      if (epoch != access?.profileEpoch) {
        throw AppFailure(tr('用户已切换，请重新操作'));
      }
      return CoverAsset.memory(
        _rememberMemoryCover(key, Uint8List.fromList(bytes)),
      );
    }
    Map<String, dynamic> result;
    try {
      result = await _call({
        'action': 'cover',
        'drama': drama.toJson(),
        'force': force,
      });
    } catch (error) {
      // core 侧取图失败（源站防盗链、UA 被拒、跨域 302 等）时，
      // 用 Dart 侧再试一次：换浏览器 UA + 同域 Referer，很多站的封面能救回来。
      final fallback = await _fetchCoverDirect(drama.cover);
      if (fallback != null) {
        _authorize(drama.source);
        if (epoch != access?.profileEpoch) {
          throw AppFailure(tr('用户已切换，请重新操作'));
        }
        return CoverAsset.memory(_rememberMemoryCover(key, fallback));
      }
      throw AppFailure(tr('海报暂不可用'));
    }
    if (result['bytes'] case final String encoded when encoded.isNotEmpty) {
      return CoverAsset.memory(
        _rememberMemoryCover(key, base64Decode(encoded)),
      );
    }
    if (result['memory'] == true && result['heic'] == true) {
      final bytes = await _coverDecoder.convertToBytes(
        () => _call({'action': 'prepareCover', 'drama': drama.toJson()}),
      );
      _authorize(drama.source);
      if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
      return CoverAsset.memory(_rememberMemoryCover(key, bytes));
    }
    final file = result['path'] as String? ?? '';
    if (file.isEmpty) {
      final fallback = await _fetchCoverDirect(drama.cover);
      if (fallback != null) {
        _authorize(drama.source);
        return CoverAsset.memory(_rememberMemoryCover(key, fallback));
      }
      throw AppFailure(tr('海报暂不可用'));
    }
    // core 有时把源站的错误页（几百字节的 text/plain）当成图片存下来了，
    // 界面就显示成一片空白。这种小文件也走一次直连。
    if (result['heic'] != true) {
      var healthy = false;
      try {
        final raf = await File(file).open();
        try {
          final head = await raf.read(12);
          healthy = _looksLikeImage(head);
        } finally {
          await raf.close();
        }
      } catch (_) {
        healthy = false;
      }
      // 文件不是图片（源站错误页）时直接用内存兜底，别再显示一片空白
      if (!healthy) {
        final fallback = await _fetchCoverDirect(drama.cover);
        if (fallback != null) {
          _authorize(drama.source);
          return CoverAsset.memory(_rememberMemoryCover(key, fallback));
        }
      }
    }
    if (result['heic'] != true) {
      return CoverAsset.file(_rememberCover(key, file));
    }
    final converted = await _coverDecoder.convert(
      file,
      () => _call({'action': 'prepareCover', 'drama': drama.toJson()}),
      force: force,
    );
    _authorize(drama.source);
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    return CoverAsset.file(_rememberCover(key, converted));
  }

  String _rememberCover(String key, String path) {
    _coverPaths.remove(key);
    _coverPaths[key] = path;
    if (_coverPaths.length > 2000) _coverPaths.remove(_coverPaths.keys.first);
    return path;
  }

  Uint8List _rememberMemoryCover(String key, Uint8List bytes) {
    _memoryCovers.remove(key);
    _memoryCovers[key] = bytes;
    if (_memoryCovers.length > 200) {
      _memoryCovers.remove(_memoryCovers.keys.first);
    }
    return bytes;
  }

  /// 直连抓封面：core 走的是自带 UA，很多站（尤其看图床和秀场站）会直接
  /// 403 或回一张错误图。这里换成手机浏览器 UA + 同域 Referer 再取一次，
  /// 只接受像样的图片字节，避免把错误页当封面缓存下来。
  Future<Uint8List?> _fetchCoverDirect(String raw) async {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    final origin = '${uri.scheme}://${uri.host}/';
    final dir = uri.path.contains('/')
        ? '${uri.scheme}://${uri.host}${uri.path.substring(0, uri.path.lastIndexOf('/') + 1)}'
        : origin;
    // 有的 CDN 认 Referer、有的只放行空 Referer，几种都试一遍再放弃。
    final referers = <String>[origin, '', dir, raw.trim()];
    final seen = <String>{};
    for (final referer in referers) {
      if (!seen.add(referer)) continue;
      final bytes = await _tryCoverFetch(uri, referer);
      if (bytes != null) return bytes;
    }
    return null;
  }

  bool _looksLikeImage(List<int> head) {
    if (head.length < 4) return false;
    final isJpeg = head[0] == 0xFF && head[1] == 0xD8;
    final isPng = head.length > 8 && head[0] == 0x89 && head[1] == 0x50;
    final isGif = head[0] == 0x47 && head[1] == 0x49;
    final isWebp =
        head.length > 12 &&
        head[0] == 0x52 &&
        head[1] == 0x49 &&
        head[8] == 0x57 &&
        head[9] == 0x45;
    final isHeic =
        head.length > 12 &&
        head[4] == 0x66 &&
        head[5] == 0x74 &&
        head[6] == 0x79 &&
        head[7] == 0x70;
    final isBmp = head[0] == 0x42 && head[1] == 0x4D;
    final isAvif = head.length > 12 && head[4] == 0x66 && head[5] == 0x74;
    return isJpeg || isPng || isGif || isWebp || isHeic || isBmp || isAvif;
  }

  Future<Uint8List?> _tryCoverFetch(Uri uri, String referer) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..autoUncompress = true;
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
        'Mobile/15E148 Safari/604.1',
      );
      request.headers.set(HttpHeaders.acceptHeader, 'image/*,*/*;q=0.8');
      if (referer.isNotEmpty) {
        request.headers.set(HttpHeaders.refererHeader, referer);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return null;
      }
      final bytes = await response
          .fold<List<int>>([], (all, chunk) => all..addAll(chunk))
          .timeout(const Duration(seconds: 20));
      // 小于 1KB 基本是“图片不存在/防盗链”的占位返回
      if (bytes.length < 1024) return null;
      // 认一下文件头，别把 HTML 当图
      final head = bytes.length >= 12 ? bytes.sublist(0, 12) : bytes;
      if (!_looksLikeImage(head)) return null;
      return Uint8List.fromList(bytes);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<DramaDetail> detail(Drama drama) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return _androidSpiders.detail(drama);
    }
    return DramaDetail.fromJson(
      await _call({'action': 'detail', 'drama': drama.toJson()}),
    );
  }

  @override
  Future<List<DramaSeason>> seasons(Drama drama) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return const [];
    }
    final result = await _call({'action': 'seasons', 'drama': drama.toJson()});
    return [
      for (final row in result['items'] as List? ?? const [])
        DramaSeason.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<void> attachSpiderDiag(String source) async {
    if (_androidSpiders.isAndroidSource(source)) {
      await _androidSpiders.attachDiag(source);
    }
  }

  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    try {
      if (_androidSpiders.isAndroidSource(drama.source)) {
        _authorize(drama.source);
        return await _androidSpiders.resolve(drama, episode);
      }
      return PlaybackPlan.fromJson(
        await _call({
          'action': 'resolve',
          'drama': drama.toJson(),
          'chapter': episode.raw,
          'index': episode.number,
          'quality': quality,
          'sequence': ++_playbackSequence,
        }),
      );
    } catch (_) {
      // 已安装的需登录模块已下线：失败别静默成普通播放失败。
      if (await _isLoginSource(drama.source)) {
        throw AppFailure(loginModuleOfflineHint);
      }
      rethrow;
    }
  }

  Future<bool> _isLoginSource(String source) async {
    if (isLoginModuleId(source)) return true;
    try {
      return (await modules()).any(
        (module) => module.id == source && module.loginRequired,
      );
    } catch (_) {
      return false;
    }
  }

  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) async {
    if (current.session.isEmpty) {
      throw AppFailure(tr('播放失败，请重试或切换线路'));
    }
    return PlaybackPlan.fromJson(
      await _call({
        'action': 'fallback',
        'session': current.session,
        'sequence': ++_playbackSequence,
      }),
    );
  }

  @override
  Future<void> cancelPlayback() async {
    await _call({'action': 'cancelPlayback', 'sequence': ++_playbackSequence});
  }

  @override
  bool get supportsDownloads => access?.canDownload ?? true;

  @override
  Future<List<DownloadJob>> downloads() async {
    final result = await _call({
      'action': 'downloads',
      'since': _downloadCache.$1,
    });
    if (result['jobs'] case final List jobs) {
      _downloadCache = (
        result['fingerprint'] as String? ?? '',
        jobs
            .whereType<Map>()
            .map(
              (value) => DownloadJob.fromJson(Map<String, dynamic>.from(value)),
            )
            .toList(),
      );
    }
    final visible = _downloadCache.$2
        .where(
          (job) =>
              SourceSite.isAvailable(job.drama.source) &&
              (access == null || access!.allowsSource(job.drama.source)),
        )
        .toList();
    final previous = _visibleDownloads;
    if (visible.length == previous.length &&
        visible.indexed.every(
          (entry) => identical(entry.$2, previous[entry.$1]),
        )) {
      return previous;
    }
    return _visibleDownloads = List.unmodifiable(visible);
  }

  @override
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(detail.drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持下载'));
    }
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = await _call({
      'action': 'enqueueDownloads',
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    notifyDownloadsChanged();
    return intValue(result['added']);
  }

  @override
  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(detail.drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持下载'));
    }
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = await _call({
      'action': 'enqueueDownloads',
      'force': true,
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    notifyDownloadsChanged();
    return intValue(result['added']);
  }

  @override
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids,
  ) async {
    _downloadPermission();
    final epoch = access?.profileEpoch;
    if (ids.isEmpty || ids.length > 500) {
      throw AppFailure(tr('每批请选择 1 至 500 个任务'));
    }
    final visible = (await downloads()).map((job) => job.id).toSet();
    if (ids.any((id) => !visible.contains(id))) {
      throw AppFailure(tr('部分任务已删除或当前用户无权操作，请刷新'));
    }
    if (command == 'resume') await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = DownloadBatchResult.fromJson(
      await _call({
        'action': 'controlDownloadBatch',
        'command': command,
        'jobIds': ids,
      }),
    );
    notifyDownloadsChanged();
    return result;
  }

  @override
  Future<void> controlDownloads(String command, {String id = ''}) async {
    _downloadPermission();
    if (command == 'resume' || command == 'resumeAll') {
      await BackgroundDownloads.ensureStarted();
    }
    if (access != null && !access!.profile.admin) {
      final visible = await downloads();
      if (command == 'pauseAll' || command == 'resumeAll') {
        var changed = false;
        try {
          for (final job in visible.where(
            (job) => command == 'pauseAll' ? job.active : job.resumable,
          )) {
            await _call({
              'action': 'controlDownloads',
              'command': command == 'pauseAll' ? 'pause' : 'resume',
              'jobId': job.id,
            });
            changed = true;
          }
        } finally {
          if (changed) notifyDownloadsChanged();
        }
        return;
      }
      if (!visible.any((job) => job.id == id)) {
        throw AppFailure(tr('当前用户没有此下载任务权限'));
      }
    }
    await _call({
      'action': 'controlDownloads',
      'command': command,
      'jobId': id,
    });
    notifyDownloadsChanged();
  }

  @override
  Future<DownloadConversion> beginConversion(String id) async {
    final result = await _call({'action': 'beginConversion', 'jobId': id});
    return (
      input: result['input'] as String? ?? '',
      key: result['key'] as String? ?? '',
      output: result['output'] as String? ?? '',
    );
  }

  @override
  Future<void> finishConversion(
    String id,
    String result, {
    int durationMs = 0,
  }) async {
    await _call({
      'action': 'finishConversion',
      'jobId': id,
      'command': result,
      if (durationMs > 0) 'durationMs': durationMs,
    });
    notifyDownloadsChanged();
  }

  @override
  Future<int> cacheDownloadDanmaku(String id, {int durationMs = 0}) async {
    final result = await _call({
      'action': 'cacheDownloadDanmaku',
      'jobId': id,
      if (durationMs > 0) 'durationMs': durationMs,
    });
    notifyDownloadsChanged();
    return intValue(result['count']);
  }

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    if (_androidSpiders.isAndroidSource(drama.source)) return null;
    final result = await _call({
      'action': 'localPlayback',
      'drama': drama.toJson(),
      'index': episode.number,
    });
    if ((result['url'] as String? ?? '').isEmpty) return null;
    return PlaybackPlan.fromJson(result);
  }

  @override
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    try {
      if (_androidSpiders.isAndroidSource(drama.source)) {
        _authorize(drama.source);
        return await _androidSpiders.resolve(drama, episode);
      }
      return PlaybackPlan.fromJson(
        await _call({
          'action': 'resolve',
          'drama': drama.toJson(),
          'chapter': episode.raw,
          'index': episode.number,
          'quality': quality,
          'force': true,
          'sequence': ++_playbackSequence,
        }),
      );
    } catch (_) {
      if (await _isLoginSource(drama.source)) {
        throw AppFailure(loginModuleOfflineHint);
      }
      rethrow;
    }
  }

  @override
  Future<void> release(String session) async {
    if (session.isEmpty) {
      return;
    }
    try {
      await _call({'action': 'release', 'session': session});
    } catch (_) {}
  }
}
