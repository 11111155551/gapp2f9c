import 'dart:async';
import 'dart:io';

import 'diary_service.dart';
import 'proxy_agent.dart';
import 'webview_proxy.dart';

/// 内置代理的本地端口地址，形如 `127.0.0.1:31600`；代理没开时为 null。
///
/// Dart 侧原先只有 Go 内核的请求会走代理，界面层（站源列表、模块首页、
/// 搜索、封面）用的 HttpClient 全是直连，所以开了节点也「点进去没反应」。
/// 这里用 HttpOverrides 把 App 里所有新建的 HttpClient 统一接到本地端口，
/// 直连还是走节点仍由本地端口按「连接模式」决定。
String? appProxyAddress;

bool _installed = false;

Timer? _dropDebounce;

void syncAppProxy(ProxyAgentState state) {
  if (state.running && state.port > 0) {
    _dropDebounce?.cancel();
    _dropDebounce = null;
    _applyAppProxy('127.0.0.1:${state.port}');
    // 内嵌浏览器走另一个 CONNECT 端口（WKWebView 不认 SOCKS5）。
    unawaited(applyWebViewProxy(
      state.webPort > 0 ? '127.0.0.1:${state.webPort}' : '',
    ));
    return;
  }
  if (!state.enabled) {
    _dropDebounce?.cancel();
    _dropDebounce = null;
    _applyAppProxy(null);
    unawaited(applyWebViewProxy(''));
    return;
  }
  // 还开着但端口没起来：多半是内核那一侧刚重启，马上切回直连
  // 会让界面层闪断（日记里「恢复直连」紧跟着「接管」就是这事），
  // 等 4 秒还没回来再真的放弃。
  _dropDebounce ??= Timer(const Duration(seconds: 4), () {
    _dropDebounce = null;
    _applyAppProxy(null);
    unawaited(applyWebViewProxy(''));
  });
}

void _applyAppProxy(String? address) {
  if (address == appProxyAddress) return;
  appProxyAddress = address;
  DiaryService.add(
    address == null ? '[Proxy] 界面层恢复直连' : '[Proxy] 界面层接管 $address',
  );
}

/// 本地回环一律直连，否则代理端口自己会再套一层代理形成死循环。
String appProxyFor(Uri url) {
  final host = url.host;
  if (host.isEmpty ||
      host == '127.0.0.1' ||
      host == 'localhost' ||
      host == '::1' ||
      host == '0.0.0.0') {
    return 'DIRECT';
  }
  final address = appProxyAddress;
  if (address == null) return 'DIRECT';
  return 'PROXY $address';
}

class _AppProxyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = appProxyFor;
    return client;
  }
}

void installAppProxyOverrides() {
  if (_installed) return;
  _installed = true;
  HttpOverrides.global = _AppProxyHttpOverrides();
}

/// 启动时拉一次代理状态，避免重启后要先进设置页才接管。
///
/// 内核恢复上次的开启状态是异步的，刚启动可能还是 running=false，
/// 所以拿到「已开启但端口没起来」时多等几轮，别停在直连上。
Future<void> bootstrapAppProxy(
  Future<ProxyAgentState> Function() status,
) async {
  for (var attempt = 0; attempt < 10; attempt++) {
    try {
      final state = await status();
      syncAppProxy(state);
      if (!state.enabled || state.running) return;
    } catch (_) {
      // 内核没起来时保持直连，不影响启动。
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
  }
}