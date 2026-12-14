import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../app_language.dart';
import '../../diary_service.dart';
import '../../module_auth.dart';
import '../../webview_proxy.dart';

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
    this.userAgent = browserVerifyMobileUserAgent,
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
  // WKWebView 加载失败原来只是把转圈停掉，页面一片白，
  // 看起来就是「点了没反应」，这里把失败原因留在页面上。
  String _errorText = '';
  // 系统代理（小火箭之类）的地址；内嵌浏览器走系统网络时，这就是它唯一的出口。
  String _systemProxy = '';
  // 页面加载完成后的实况：标题、正文字数、最终地址。
  // 白屏时只有它能说明到底是「页面空着」还是「被跳到了验证页」。
  String _pageProbe = '';

  @override
  void initState() {
    super.initState();
    _address = widget.url;
    readSystemProxy().then((proxy) {
      if (!mounted) return;
      setState(() => _systemProxy = systemProxyUpstream(proxy) ?? '');
    });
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
                _errorText = '';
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
            _probePage(url);
          },
          onWebResourceError: (error) {
            if (!mounted) return;
            // -999 是 iOS 主动取消（比如换页），不算失败。
            final cancelled = error.errorCode == -999;
            setState(() {
              _loading = false;
              if (!cancelled) {
                _errorText = error.description.isEmpty
                    ? tr('加载失败（{0}）', ['${error.errorCode}'])
                    : tr('{0}（{1}）', [error.description, '${error.errorCode}']);
              }
            });
            if (!cancelled) {
              DiaryService.addThrottled(
                'verify-load-${widget.url}',
                '[Verify] 页面打不开：${widget.url} ${error.description}',
              );
            }
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.url));
  }

  /// 页面加载完后回读一次实际内容，白屏才有据可查。
  Future<void> _probePage(String url) async {
    try {
      // runJavaScript 只负责执行、拿不到返回值，要结果得用 ReturningResult。
      final raw = await _controller.runJavaScriptReturningResult(
        'JSON.stringify({t: document.title || "",'
        'n: (document.body ? document.body.innerText.length : 0),'
        'x: (document.body ? document.body.innerText.replace(/\\s+/g, " ").slice(0, 50) : "")})',
      );
      final text = '$raw';
      if (text.isEmpty || text == 'null') return;
      // runJavaScript 在部分版本会把结果再套一层 JSON 字符串。
      final decoded = jsonDecode(
        text.startsWith('"') ? jsonDecode(text) as String : text,
      );
      if (decoded is! Map) return;
      final title = '${decoded['t'] ?? ''}';
      final count = int.tryParse('${decoded['n'] ?? 0}') ?? 0;
      final sample = '${decoded['x'] ?? ''}';
      if (!mounted) return;
      setState(() {
        _pageProbe = count <= 0
            ? tr('页面：空白（一个字都没有）')
            : tr('页面：{0} · {1} 字{2}', [
                title.isEmpty ? '无标题' : title,
                '$count',
                sample.isEmpty ? '' : ' · $sample',
              ]);
      });
      DiaryService.addThrottled(
        'verify-probe-$url',
        '[Verify] 页面实况 $url 标题=$title 字数=$count 片段=$sample',
      );
    } catch (_) {
      // 读不到就当没有，不影响用户操作。
    }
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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('登录或过完验证后，点右上角「完成」把 Cookie 交给小果'),
                  style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 4),
                // 出口写清楚：走 App 内代理还是系统网络，一眼能看出页面
                // 打不开到底是代理没挂上，还是站点本身的问题。
                Text(
                  appliedWebViewProxyAddress != null
                      ? tr('出口：{0}', [appliedWebViewProxyAddress!])
                      : _systemProxy.isNotEmpty
                          ? tr('出口：系统代理 {0}', [_systemProxy])
                          : tr('出口：系统网络（没开代理，被墙站点会打不开）'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: appliedWebViewProxyAddress == null
                        ? colors.onSurfaceVariant
                        : colors.primary,
                  ),
                ),
                if (_pageProbe.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    _pageProbe,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                WebViewWidget(controller: _controller),
                if (_errorText.isNotEmpty)
                  Positioned.fill(child: _failure(context)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 加载失败时给一个能看懂的页面：原因 + 重试 + 复制网址。
  Widget _failure(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ColoredBox(
      color: colors.surface,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 44, color: colors.onSurfaceVariant),
              const SizedBox(height: 14),
              Text(
                tr('这个页面打不开'),
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Text(
                _errorText,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: colors.error),
              ),
              const SizedBox(height: 12),
              Text(
                tr('被墙的站点只认系统级代理：先在手机上打开你的梯子（小火箭之类），再回来点重试。'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton(
                    onPressed: () {
                      setState(() {
                        _errorText = '';
                        _loading = true;
                      });
                      _controller.loadRequest(Uri.parse(_address));
                    },
                    child: Text(tr('重试')),
                  ),
                  OutlinedButton(
                    onPressed: () {
                      // 内嵌浏览器不走 App 内节点代理，打不开时甩到系统浏览器：
                      // 用户开着系统级代理的话，那边能过验证，验证完 Cookie 仍是
                      // 同一个网站域，回来点重试就能读到。
                      launchUrl(Uri.parse(_address),
                          mode: LaunchMode.externalApplication);
                    },
                    child: Text(tr('用浏览器打开')),
                  ),
                  OutlinedButton(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: _address));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(tr('网址已复制'))),
                      );
                    },
                    child: Text(tr('复制网址')),
                  ),
                ],
              ),
            ],
          ),
        ),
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