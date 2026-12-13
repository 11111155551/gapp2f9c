import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../app_language.dart';
import '../../module_auth.dart';

/// 浏览器里登录/过验证后回收的结果。
class BrowserAuthResult {
  const BrowserAuthResult({
    required this.host,
    required this.cookie,
    required this.userAgent,
    required this.cookieCount,
  });

  final String host;
  final String cookie;
  final String userAgent;
  final int cookieCount;

  bool get hasCookie => cookie.isNotEmpty;
}

/// 内嵌浏览器：让用户在真实页面里自己登录、自己过 Cloudflare 人机验证，
/// 点「完成」后把整站 Cookie（含 httpOnly）收回来。
///
/// 为什么要真浏览器：人机验证必须由人可以点的真页面完成，脚本无法代过；
/// 过完的 cf_clearance / 登录会话必须带回去，否则内核请求照样被挡。
class BrowserVerifyView extends StatefulWidget {
  const BrowserVerifyView({
    super.key,
    required this.title,
    required this.url,
    this.userAgent = browserVerifyUserAgent,
  });

  final String title;
  final String url;
  final String userAgent;

  @override
  State<BrowserVerifyView> createState() => _BrowserVerifyViewState();
}

class _BrowserVerifyViewState extends State<BrowserVerifyView> {
  static const _channel = MethodChannel('guoapp/weblogin');

  late final WebViewController _controller;
  var _loading = true;
  var _progress = 0;
  var _collecting = false;
  String _address = '';

  @override
  void initState() {
    super.initState();
    _address = widget.url;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(widget.userAgent)
      ..setBackgroundColor(const Color(0xFFFFFFFF))
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (value) {
            if (mounted) setState(() => _progress = value);
          },
          onPageStarted: (url) {
            if (mounted) {
              setState(() {
                _loading = true;
                _address = url;
              });
            }
          },
          onPageFinished: (url) {
            if (mounted) {
              setState(() {
                _loading = false;
                _address = url;
              });
            }
          },
          onWebResourceError: (error) {
            if (mounted) setState(() => _loading = false);
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.url));
  }

  /// 读取整站 Cookie：先问原生（WKHTTPCookieStore，含 httpOnly），
  /// 原生不可用时退回 JS 的 document.cookie。
  Future<List<Map<String, String>>> _rawCookies() async {
    try {
      final raw = await _channel.invokeMethod<List<Object?>>('cookies');
      if (raw != null) {
        return [
          for (final item in raw)
            if (item is Map)
              {
                for (final entry in item.entries)
                  '${entry.key}': '${entry.value}',
              },
        ];
      }
    } on PlatformException {
      // 原生通道不可用，走 JS 兜底。
    } on MissingPluginException {
      // 同上。
    }
    try {
      final value = await _controller.runJavaScriptReturningResult(
        'document.cookie',
      );
      final text = '$value'.replaceAll('"', '');
      if (text.isEmpty || text == 'null') return const [];
      return [
        for (final part in text.split(';'))
          if (part.contains('='))
            {'name': part.split('=').first.trim(), 'value': part.split('=').skip(1).join('=').trim()},
      ];
    } catch (_) {
      return const [];
    }
  }

  String _hostOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return '';
    return ModuleAuthStore.normalizeHost(uri.host);
  }

  Future<void> _finish() async {
    if (_collecting) return;
    setState(() => _collecting = true);
    var host = _hostOf(_address);
    try {
      final raw = await _rawCookies();
      // 只取属于当前站点的 Cookie，别把别的站点会话带出去。
      final pairs = <String>[];
      for (final item in raw) {
        final name = (item['name'] ?? '').trim();
        final value = (item['value'] ?? '').trim();
        if (name.isEmpty) continue;
        final domain = ModuleAuthStore.normalizeHost(item['domain'] ?? '');
        if (domain.isNotEmpty && host.isNotEmpty && !host.endsWith(domain) && !domain.endsWith(host)) {
          continue;
        }
        if (domain.isNotEmpty && host.isEmpty) host = domain;
        pairs.add('$name=$value');
      }
      final cookie = pairs.join('; ');
      if (!mounted) return;
      Navigator.of(context).pop(
        BrowserAuthResult(
          host: host,
          cookie: cookie,
          userAgent: widget.userAgent,
          cookieCount: pairs.length,
        ),
      );
    } finally {
      if (mounted) setState(() => _collecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            tooltip: tr('刷新'),
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => _controller.reload(),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton(
              onPressed: _collecting ? null : _finish,
              child: Text(_collecting ? tr('收取中…') : tr('完成')),
            ),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(2),
          child: _loading
              ? LinearProgressIndicator(
                  value: _progress <= 0 || _progress >= 100 ? null : _progress / 100,
                  minHeight: 2,
                )
              : const SizedBox(height: 2),
        ),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: colors.surfaceContainerLow,
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
            child: Text(
              tr('登录或过完验证后，点右上角「完成」把 Cookie 交给小果'),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}

/// 把 Cookie 头拆成 name=value 列表，便于按域名合并。
List<String> splitCookieHeader(String cookie) => [
  for (final part in cookie.split(';'))
    if (part.trim().contains('=')) part.trim(),
];

/// 调试用：把回收结果整理成可读文本。
String describeBrowserAuthResult(BrowserAuthResult result) =>
    jsonEncode({'host': result.host, 'count': result.cookieCount});