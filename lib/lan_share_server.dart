import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'app_language.dart';
import 'core_bridge.dart';
import 'lan_util.dart';
import 'local_store.dart';
import 'source_modules.dart';
import 'android_spiders.dart';
import 'ui/modules/module_install.dart';

/// 电视盒子端的局域网互传服务：手机浏览器访问盒子地址，上传模块包、
/// 粘贴代理订阅 / 点播接口链接。仅在安卓 TV 版开启。
///
/// 上传协议刻意不用 multipart：手机端把文件读成原始字节 POST 到
/// `/api/module`，文件名走 query/header，服务端直接读整段 body，
/// 免引入 multipart 解析依赖。
class LanShareServer {
  LanShareServer(this.repository, this.store);

  final AppRepository repository;
  final LocalStore store;

  HttpServer? _server;
  String? _token;
  List<String> _addresses = const [];

  bool get running => _server != null;
  String? get token => _token;
  int get port => _server?.port ?? 0;
  List<String> get addresses => List.unmodifiable(_addresses);

  Future<List<String>> _refreshAddresses() => localLanAddresses();

  Future<LanShareStatus> start() async {
    if (_server != null) return _status();
    _token = _randomToken();
    HttpServer? server;
    for (var port = 8899; port <= 8919; port++) {
      try {
        server = await HttpServer.bind(
          InternetAddress.anyIPv4,
          port,
          shared: false,
        );
        break;
      } on SocketException {
        continue;
      }
    }
    if (server == null) {
      throw AppFailure(tr('局域网服务启动失败，请换个网络再试'));
    }
    _server = server;
    _addresses = await _refreshAddresses();
    _server!.listen(_handle, onError: (_) {
      unawaited(stop());
    });
    return _status();
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _token = null;
    _addresses = const [];
  }

  LanShareStatus _status() => LanShareStatus(
        running: running,
        token: _token ?? '',
        addresses: _addresses,
        port: _server?.port ?? 0,
      );

  bool _authorized(HttpRequest req) {
    final expected = _token;
    if (expected == null || expected.isEmpty) return false;
    final submitted =
        req.uri.queryParameters['token'] ?? req.headers['x-lan-token']?.first ?? '';
    return lanTokenMatches(submitted, expected);
  }

  /// 模块安装/导入的第二道门禁：已设模块密码则校验，未设直接放行。
  Future<bool> _checkModulePin(String pin) async {
    if (!store.modulePasswordProtected) return true;
    return store.verifyModulePassword(pin);
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      if (!_authorized(req)) {
        req.response.statusCode = HttpStatus.forbidden;
        await _writeJson(req.response, false, tr('访问令牌无效'));
        return;
      }
      final path = req.uri.path;
      if (req.method == 'GET' && path == '/') {
        await _servePage(req);
        return;
      }
      if (req.method != 'POST') {
        req.response.statusCode = HttpStatus.methodNotAllowed;
        await _writeJson(req.response, false, tr('仅支持 POST'));
        return;
      }
      switch (path) {
        case '/api/module':
          await _installModule(req);
        case '/api/proxy-subscription':
          await _saveProxySubscription(req);
        case '/api/vod-config':
          await _installVodConfig(req);
        default:
          req.response.statusCode = HttpStatus.notFound;
          await _writeJson(req.response, false, tr('接口不存在'));
      }
    } catch (error) {
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await _writeJson(req.response, false, '$error');
      } catch (_) {}
    }
  }

  Future<void> _installModule(HttpRequest req) async {
    final name = req.uri.queryParameters['name'] ?? 'module.zip';
    final pin = req.uri.queryParameters['pin'] ?? '';
    if (!await _checkModulePin(pin)) {
      await _writeJson(req.response, false, tr('模块密码不正确'));
      return;
    }
    final bytes = await _readBody(req);
    if (bytes.isEmpty) {
      await _writeJson(req.response, false, tr('没有读到文件内容'));
      return;
    }
    final count = await installModuleArchiveBytes(
      repository,
      store,
      bytes,
      name: name,
    );
    await _writeJson(
      req.response,
      true,
      tr('已安装 {0} 个模块', ['$count']),
    );
  }

  Future<void> _saveProxySubscription(HttpRequest req) async {
    final body = await _readJsonBody(req);
    final url = (body['url'] ?? '').toString().trim();
    if (url.isEmpty) {
      await _writeJson(req.response, false, tr('订阅链接为空'));
      return;
    }
    await repository.mihomoAction(
      'mihomoSaveSettings',
      input: {
        'mihomo': {'subscriptionUrl': url},
      },
    );
    await _writeJson(
      req.response,
      true,
      tr('订阅地址已保存，可在代理页更新订阅'),
    );
  }

  Future<void> _installVodConfig(HttpRequest req) async {
    final body = await _readJsonBody(req);
    final url = (body['url'] ?? '').toString().trim();
    final text = (body['text'] ?? '').toString().trim();
    final pin = (body['pin'] ?? '').toString();
    if (!await _checkModulePin(pin)) {
      await _writeJson(req.response, false, tr('模块密码不正确'));
      return;
    }
    if (url.isEmpty && text.isEmpty) {
      await _writeJson(req.response, false, tr('接口地址或配置为空'));
      return;
    }
    final sites = await repository.catvodSites(url: url, text: text);
    final supported = <CatvodSite>[];
    final seen = <String>{};
    for (final site in sites) {
      if (site.supported && seen.add(androidSpiderSiteId(site.key))) {
        supported.add(site);
      }
    }
    if (supported.isEmpty) {
      await _writeJson(req.response, false, tr('这个接口没有本机可运行的站点'));
      return;
    }
    var succeeded = 0;
    final failures = <String>[];
    for (final site in supported) {
      try {
        final module = await repository.prepareCatvod(site);
        await applyModuleInstall(repository, store, module);
        succeeded++;
      } catch (failure) {
        failures.add('${site.name}：$failure');
      }
    }
    if (succeeded == 0) {
      await _writeJson(
        req.response,
        false,
        tr('导入失败：{0}', [failures.join('；')]),
      );
      return;
    }
    final message = failures.isEmpty
        ? tr('已导入 {0} 个站点', ['$succeeded'])
        : tr('已导入 {0} 个站点，{1} 个失败：{2}', [
            '$succeeded',
            '${failures.length}',
            failures.join('；'),
          ]);
    await _writeJson(req.response, true, message);
  }

  Future<Uint8List> _readBody(HttpRequest req) async {
    final chunks = <int>[];
    await for (final chunk in req) {
      chunks.addAll(chunk);
    }
    return Uint8List.fromList(chunks);
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest req) async {
    final bytes = await _readBody(req);
    if (bytes.isEmpty) return const {};
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return const {};
  }

  Future<void> _servePage(HttpRequest req) async {
    final token = _token ?? '';
    final addresses = _addresses.map((ip) => 'http://$ip:${_server?.port}/?token=$token').join('\n');
    req.response.headers.contentType = ContentType.html;
    req.response.write(_pageHtml(addresses, token, store.modulePasswordProtected));
    await req.response.close();
  }

  Future<void> _writeJson(
    HttpResponse response,
    bool ok,
    String message,
  ) async {
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode({'ok': ok, 'message': message}));
    await response.close();
  }

  String _randomToken() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

class LanShareStatus {
  const LanShareStatus({
    required this.running,
    required this.token,
    required this.addresses,
    required this.port,
  });

  final bool running;
  final String token;
  final List<String> addresses;
  final int port;
}

String _pageHtml(String addresses, String token, bool moduleProtected) => '''
<!doctype html>
<html lang="zh">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>糖果TV 局域网传输</title>
<style>
  :root { color-scheme: light dark; }
  body { margin:0; padding:20px; font-family:-apple-system,system-ui,sans-serif; max-width:560px; margin:0 auto; }
  h1 { font-size:20px; }
  .card { border:1px solid #8883; border-radius:14px; padding:16px; margin:14px 0; }
  label { display:block; font-weight:600; margin-bottom:8px; }
  input[type=text],textarea { width:100%; box-sizing:border-box; padding:10px; border-radius:10px; border:1px solid #8885; background:transparent; }
  button { margin-top:10px; padding:10px 18px; border-radius:10px; border:0; background:#2f6fed; color:#fff; font-size:15px; }
  .addr { font-size:13px; opacity:.8; white-space:pre-wrap; }
  #result { margin-top:12px; font-size:14px; white-space:pre-wrap; }
  .ok { color:#1a9e57; } .err { color:#e0453a; }
</style>
</head>
<body>
  <h1>糖果TV 局域网传输</h1>
  <div class="card">
    <label>盒子地址（本机）</label>
    <div class="addr">$addresses</div>
  </div>
  <div class="card">
    <label>① 上传模块包（.zip）</label>
    <input type="file" id="moduleFile" accept=".zip">
    <input type="password" id="modulePin" placeholder="模块密码（已设置时必填）" style="margin-top:10px">
    <button onclick="uploadModule()">上传安装</button>
  </div>
  <div class="card">
    <label>② 代理订阅链接（mihomo / Clash）</label>
    <input type="text" id="proxyUrl" placeholder="https://… 订阅地址">
    <button onclick="saveProxy()">保存订阅</button>
  </div>
  <div class="card">
    <label>③ 点播接口地址（TVBox / CatVod）</label>
    <input type="text" id="vodUrl" placeholder="https://… 接口地址">
    <input type="password" id="vodPin" placeholder="模块密码（已设置时必填）" style="margin-top:10px">
    <button onclick="installVod()">导入接口</button>
  </div>
  <div id="result"></div>
<script>
  const token = "$token";
  const pinEnabled = $moduleProtected;
  const q = new URLSearchParams(location.search);
  const t = q.get("token") || token;
  const result = document.getElementById("result");
  function show(ok, msg) {
    result.className = ok ? "ok" : "err";
    result.textContent = msg;
  }
  async function postJson(url, data) {
    const r = await fetch(url, { method:"POST", headers:{"content-type":"application/json"}, body: JSON.stringify(data) });
    const j = await r.json();
    show(j.ok, j.message);
  }
  async function uploadModule() {
    const f = document.getElementById("moduleFile").files[0];
    if (!f) { show(false, "先选择模块包"); return; }
    const pin = document.getElementById("modulePin").value;
    if (pinEnabled && !pin) { show(false, "请输入模块密码"); return; }
    const url = "/api/module?token=" + encodeURIComponent(t) + "&name=" + encodeURIComponent(f.name) + "&pin=" + encodeURIComponent(pin);
    const r = await fetch(url, { method:"POST", body: await f.arrayBuffer() });
    const j = await r.json();
    show(j.ok, j.message);
  }
  function saveProxy() {
    const url = document.getElementById("proxyUrl").value.trim();
    postJson("/api/proxy-subscription?token=" + encodeURIComponent(t), { url });
  }
  function installVod() {
    const url = document.getElementById("vodUrl").value.trim();
    const pin = document.getElementById("vodPin").value;
    if (pinEnabled && !pin) { show(false, "请输入模块密码"); return; }
    postJson("/api/vod-config?token=" + encodeURIComponent(t), { url, pin });
  }
</script>
</body>
</html>
''';
