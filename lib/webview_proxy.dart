import 'dart:async';

import 'package:flutter/services.dart';

import 'diary_service.dart';

const MethodChannel _channel = MethodChannel('guoapp/webview_proxy');

String? _applied;

/// 让内嵌浏览器（WKWebView）也走 App 内节点代理。
///
/// 内嵌浏览器用的是系统网络栈，Dart 的 HttpOverrides 管不到它，所以「登录与
/// 验证」里被墙的站点一直打不开。iOS 17 起 WKWebsiteDataStore 能设 HTTP
/// CONNECT 代理，内核在旁边另开了一个 CONNECT 端口（app_proxy_webview.go），
/// 这里把地址告诉原生侧。老系统上没有这个能力，调用会被静默忽略。
Future<void> applyWebViewProxy(String address) async {
  if (_applied == address) return;
  _applied = address;
  try {
    await _channel.invokeMethod<void>('setProxy', {'address': address});
    DiaryService.add(
      address.isEmpty
          ? '[Proxy] 内嵌浏览器恢复系统网络'
          : '[Proxy] 内嵌浏览器走 $address',
    );
  } catch (_) {
    // 失败就不记住，下次状态刷新还会再试。
    _applied = null;
  }
}