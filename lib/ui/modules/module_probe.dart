import 'dart:async';
import 'dart:io';

import '../../app_language.dart';
import '../../source_modules.dart';

/// 站源模块网络体检：对每个已装模块的主机分别用「直连」和「走代理」
/// 各打一次，判断它是直连就能用、必须挂代理才通，还是两条路都不行。
///
/// 代理列优先用应用内置的 mihomo 内核（mixed 端口）；内核没跑时退化成
/// 「系统当前网络」，界面上会写明，不假装测过代理。
enum ProbeRoute { direct, proxy }

class ModuleProbeResult {
  const ModuleProbeResult({
    required this.module,
    required this.url,
    required this.directStatus,
    required this.directMs,
    required this.directReason,
    required this.proxyStatus,
    required this.proxyMs,
    required this.proxyReason,
    required this.proxyVia,
  });

  final SourceModule module;
  final String url;
  final int directStatus;
  final int directMs;
  final String directReason;
  final int proxyStatus;
  final int proxyMs;
  final String proxyReason;

  /// 代理列实际走的是什么：`mihomo` 或 `system`。
  final String proxyVia;

  bool get directOk => _usable(directStatus);
  bool get proxyOk => _usable(proxyStatus);

  /// 能用 / 只能直连 / 只能代理 / 都不通。
  String get verdict {
    if (directOk && proxyOk) return tr('直连、代理都通');
    if (directOk) return tr('直连可用，绕代理反而不通');
    if (proxyOk) return tr('必须走代理');
    return tr('两条路都不通');
  }

  static bool _usable(int status) =>
      status == 200 ||
      status == 204 ||
      status == 206 ||
      (status >= 300 && status < 400);
}

/// 给模块挑一个能代表它连通性的地址：优先 manifest 里的 baseUrl
/// （走 configUrl 透传），否则用 hosts 里第一个非通配域名。
String moduleProbeUrl(SourceModule module) {
  final config = module.configUrl.trim();
  if (config.startsWith('http://') || config.startsWith('https://')) {
    return config;
  }
  for (final host in module.hosts) {
    var value = host.trim();
    if (value.isEmpty) continue;
    if (value.startsWith('*.')) value = value.substring(2);
    if (value.contains('/')) {
      final scheme = value.startsWith('http') ? '' : 'https://';
      return '$scheme$value';
    }
    return 'https://$value';
  }
  return '';
}

/// 单条线路测一次：拿到任意 HTTP 响应即算「连得上」，状态码照实回传，
/// 由上层判断可用性；异常统一折算成 status 0 + 原因。
Future<List<int>> _probeOnce(
  String url, {
  required String? proxy,
  required Duration timeout,
}) async {
  final watch = Stopwatch()..start();
  final client = HttpClient()..connectionTimeout = timeout;
  client.findProxy = (uri) => proxy == null ? 'DIRECT' : 'PROXY $proxy';
  client.userAgent = 'okhttp/4.12.0';
  try {
    final request = await client
        .getUrl(Uri.parse(url))
        .timeout(timeout);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-2047');
    final response = await request.close().timeout(timeout);
    await response.timeout(timeout).forEach((_) {});
    watch.stop();
    return [response.statusCode, watch.elapsedMilliseconds, 0];
  } on TimeoutException {
    return [0, watch.elapsedMilliseconds, 1];
  } on SocketException {
    return [0, watch.elapsedMilliseconds, 2];
  } on HandshakeException {
    return [0, watch.elapsedMilliseconds, 3];
  } catch (_) {
    return [0, watch.elapsedMilliseconds, 4];
  } finally {
    client.close(force: true);
  }
}

String _reasonOf(int status, int code) {
  if (status > 0) {
    return switch (status) {
      200 || 204 || 206 => '',
      401 || 403 => tr('需要登录/被拒绝（HTTP {0}）', ['$status']),
      404 => tr('地址不存在（HTTP 404）'),
      >= 500 => tr('服务器错误（HTTP {0}）', ['$status']),
      0 => '',
      _ => tr('HTTP {0}', ['$status']),
    };
  }
  return switch (code) {
    1 => tr('连接超时'),
    2 => tr('无法连接（DNS 或网络不通）'),
    3 => tr('TLS 握手失败（证书或被拦截）'),
    _ => tr('请求失败'),
  };
}

/// 跑完一批模块：限制并发，避免几十个模块一起打满网络。
Future<List<ModuleProbeResult>> probeModules(
  List<SourceModule> modules, {
  String? proxy,
  String proxyVia = 'system',
  Duration timeout = const Duration(seconds: 8),
  int concurrency = 5,
  void Function(int done, int total)? onProgress,
}) async {
  final targets = <MapEntry<SourceModule, String>>[
    for (final module in modules)
      if (moduleProbeUrl(module).isNotEmpty)
        MapEntry(module, moduleProbeUrl(module)),
  ];
  final results = List<ModuleProbeResult?>.filled(targets.length, null);
  var next = 0;
  var done = 0;

  Future<void> worker() async {
    while (true) {
      final index = next++;
      if (index >= targets.length) return;
      final entry = targets[index];
      final direct = await _probeOnce(
        entry.value,
        proxy: null,
        timeout: timeout,
      );
      final viaProxy = await _probeOnce(
        entry.value,
        proxy: proxy,
        timeout: timeout,
      );
      results[index] = ModuleProbeResult(
        module: entry.key,
        url: entry.value,
        directStatus: direct[0],
        directMs: direct[1],
        directReason: _reasonOf(direct[0], direct[2]),
        proxyStatus: viaProxy[0],
        proxyMs: viaProxy[1],
        proxyReason: _reasonOf(viaProxy[0], viaProxy[2]),
        proxyVia: proxyVia,
      );
      done++;
      onProgress?.call(done, targets.length);
    }
  }

  await Future.wait([
    for (var i = 0; i < concurrency && i < targets.length; i++) worker(),
  ]);
  return [
    for (final result in results)
      if (result != null) result,
  ];
}