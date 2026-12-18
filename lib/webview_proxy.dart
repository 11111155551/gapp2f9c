import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'diary_service.dart';

const MethodChannel _channel = MethodChannel('guoapp/webview_proxy');

String? _applied;

/// 内嵌浏览器当前实际挂上的代理地址，形如 `127.0.0.1:31601`；没挂上时为 null。
String? appliedWebViewProxyAddress;

/// 让内嵌浏览器（WKWebView）也走 App 内节点代理。
///
/// 内嵌浏览器用的是系统网络栈，Dart 的 HttpOverrides 管不到它，所以「登录与
/// 验证」里被墙的站点一直打不开。iOS 17 起 WKWebsiteDataStore 能设 HTTP
/// CONNECT 代理，内核在旁边另开了一个 CONNECT 端口（app_proxy_webview.go），
/// 这里把地址告诉原生侧，并把原生侧的诊断报告写进日记。
Future<void> applyWebViewProxy(String address) async {
  if (_applied == address) return;
  _applied = address;
  try {
    final report = await _channel.invokeMapMethod<String, dynamic>(
      'setProxy',
      {'address': address},
    );
    final applied = report?['applied'] == true;
    appliedWebViewProxyAddress = applied && address.isNotEmpty ? address : null;
    if (address.isEmpty) {
      DiaryService.add('[Proxy] 内嵌浏览器恢复系统网络');
      return;
    }
    if (applied) {
      DiaryService.add(
        '[Proxy] 内嵌浏览器走 $address（api=${report?['api']} os=${report?['os']}）',
      );
    } else {
      // 挂不上时把原生侧的探测结果留下来，方便判断是系统没有这个能力，
      // 还是代理配置构造失败。
      DiaryService.add(
        '[Proxy] 内嵌浏览器挂不上：api=${report?['api']} os=${report?['os']} '
        'endpoint=${report?['endpoint']} endpointClass=${report?['endpointClass']} '
        'config=${report?['configClass']}',
      );
    }
  } catch (_) {
    // 失败就不记住，下次状态刷新还会再试。
    _applied = null;
  }
}

/// 系统当前生效的代理（小火箭、Surge 这类工具留下的设置）。
///
/// 内嵌浏览器没有自己的代理开关，只能吃系统网络；所以系统里到底有没有这层
/// 代理，直接决定了验证页能不能打开。`http`/`https`/`socks` 形如
/// `127.0.0.1:1082`，都没有时 `available` 为 false。
Future<Map<String, String>> readSystemProxy() async {
  try {
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'readSystemProxy',
    );
    if (raw == null) return const {};
    return raw.map(
      (key, value) => MapEntry(key, value is bool ? '$value' : '${value ?? ''}'),
    );
  } catch (_) {
    return const {};
  }
}

/// 系统代理里最适合拿来当上游的那一条，优先 HTTP（我们只实现了 HTTP CONNECT）。
String? systemProxyUpstream(Map<String, String> proxy) {
  for (final key in ['http', 'https', 'socks']) {
    final value = proxy[key];
    if (value != null && value.isNotEmpty && value != 'null') return value;
  }
  return null;
}

/// 从 Dart 侧直连内核的 CONNECT 端口做一次自测。
///
/// 这一步不经过 WKWebView，只验证「本地 CONNECT 端口 + 节点隧道」这条路
/// 是否真的能拉回数据：能，说明问题出在浏览器挂代理那一步；不能，说明
/// 是端口或节点的问题。结果会写进日记。
Future<bool> probeWebViewProxy(int port) async {
  if (port <= 0) return false;
  Socket? socket;
  try {
    socket = await Socket.connect(
      '127.0.0.1',
      port,
      timeout: const Duration(seconds: 8),
    );
    socket.write('CONNECT cp.cloudflare.com:443 HTTP/1.1\r\n'
        'Host: cp.cloudflare.com:443\r\n\r\n');
    await socket.flush();
    final head = await socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .first
        .timeout(const Duration(seconds: 12), onTimeout: () => '');
    final ok = head.contains(' 200');
    DiaryService.add(
      ok ? '[Proxy] CONNECT 自测通过（127.0.0.1:$port）' : '[Proxy] CONNECT 自测失败：$head',
    );
    return ok;
  } catch (failure) {
    DiaryService.add('[Proxy] CONNECT 自测异常：$failure');
    return false;
  } finally {
    socket?.destroy();
  }
}