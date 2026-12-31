import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../webview_proxy.dart';
import '../../core_bridge.dart';
import '../../module_auth.dart';
import '../../source_account.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import 'browser_verify_view.dart';

/// 登录与验证：一页看完所有「需要登录」和「需要过人机验证」的模块。
///
/// 登录走内嵌浏览器：用户在真实站点里登，登完把 Cookie 交回模块
/// （模块的 account 协议就是 setCookies，存 Cookie 不存密码）。
/// 验证同理，把 cf_clearance 之类交给内核，按域名随请求带上。
class LoginVerifyView extends StatefulWidget {
  const LoginVerifyView({super.key});

  @override
  State<LoginVerifyView> createState() => _LoginVerifyViewState();
}

class _LoginVerifyViewState extends State<LoginVerifyView> {
  final _auth = <String, SourceAccount>{};
  ModuleAuthStore? _store;
  List<SourceModule> _modules = const [];
  bool _showAllModules = false;
  bool _loading = true;
  bool _busy = false;
  String _error = '';
  String _tunnelNote = '';

  AppRepository get _repository => AppScope.of(context).repository;

  @override
  void initState() {
    super.initState();
    // 用到 AppScope 的仓库，等第一帧之后再取。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  Future<void> _load() async {
    try {
      final store = await ModuleAuthStore.open();
      final modules = await _repository.modules();
      // 内核返回的就是磁盘上已装的模块；installed 标记只作参考，
      // 老旧包里的标记可能不全，不能因为它把整页筛成 0 个。
      final installed = modules
          .where((module) => module.installed)
          .toList(growable: false);
      final listed = installed.isNotEmpty ? installed : modules;
      final runtimeVerify = await ModuleAuthStore.verifyNeededSources();
      if (!mounted) return;
      setState(() {
        _store = store;
        _modules = listed;
        _runtimeVerify = runtimeVerify;
        _loading = false;
      });
      await _refreshAccounts();
      await _pushCookies(store);
      await _refreshTunnelNote();
      if (store.backgroundAutoVerify) {
        // 开关真起作用：进本页就自动开始验证第一个还没验证的模块，
        // 而不是只把状态存下来、点了什么都不发生。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_busy) _verifyAll();
        });
      }
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$failure';
      });
    }
  }

  /// 把内嵌浏览器当前的出口写清楚，并顺手自测一次 CONNECT 通路。
  ///
  /// 内嵌浏览器只有两个可能的出口：App 内代理的本地 CONNECT 端口，或者
  /// 系统网络。系统网络这条路在 iOS 上不存在「WebView 单独的代理」，
  /// 它实际吃的是系统级代理（小火箭这类），所以这里要把系统代理读出来，
  /// 否则用户看到的只有一片白屏和一句「没收到 Cookie」。
  Future<void> _refreshTunnelNote() async {
    final address = appliedWebViewProxyAddress;
    if (address == null) {
      final systemProxy = await readSystemProxy();
      final upstream = systemProxyUpstream(systemProxy);
      if (!mounted) return;
      setState(() {
        _tunnelNote = upstream == null
            ? tr('内嵌浏览器走系统网络，系统里没开代理：被墙的站点会白屏，先去小火箭里打开全局代理')
            : tr('内嵌浏览器走系统网络，系统代理 {0}：被墙的站点靠它出去', [upstream]);
      });
      return;
    }
    final port = int.tryParse(address.split(':').last) ?? 0;
    final ok = await probeWebViewProxy(port);
    if (!mounted) return;
    setState(() {
      _tunnelNote = ok
          ? tr('内嵌浏览器出口 {0}，通路正常', [address])
          : tr('内嵌浏览器出口 {0} 连不通：节点或本地端口没起来', [address]);
    });
  }

  /// 把本机存着的验证 Cookie 交给内核，供模块请求自动带上。
  Future<void> _pushCookies(ModuleAuthStore store) async {
    if (store.cookies.isEmpty && store.userAgents.isEmpty) return;
    try {
      if (store.cookies.isNotEmpty) {
        await _repository.setModuleCookies(store.cookies);
      }
      final agents = store.userAgents;
      if (agents.isNotEmpty) {
        await _repository.setModuleUserAgents(agents);
      }
    } catch (_) {
      // 内核未就绪时忽略，下次进入会再推一次。
    }
  }

  /// 问每个模块「登录了没有」，以模块自己的答案为准。
  Future<void> _refreshAccounts() async {
    for (final module in _loginModules) {
      try {
        final account = await _repository.sourceAccount(module.id);
        if (!mounted) return;
        setState(() => _auth[module.id] = account);
      } catch (_) {
        // 单模块失败不影响其它模块显示。
      }
    }
  }

  List<SourceModule> get _loginModules => [
    for (final module in _modules)
      if (module.capabilities.contains('account') || module.loginRequired) module,
  ];

  /// manifest 里写了这些能力的模块，装进来就自动出现在验证列表：
  /// 不必等 App 端白名单跟着更新，作者声明了就能自己冒出来。
  static bool _needsBrowserVerify(String capability) {
    final lower = capability.toLowerCase();
    return lower == 'browser' ||
        lower.contains('verify') ||
        lower.contains('cloudflare') ||
        lower.contains('challenge');
  }

  /// 运行时判定过「需要验证」的模块 id，播放页点了「去验证」都记在这里。
  List<String> _runtimeVerify = const [];

  List<SourceModule> get _verifyModules {
    if (_showAllModules) {
      // 兜底：有些模块的 manifest 什么也没声明，但站点确实要过验证，
      // 这里给出全部已装模块，用户点哪个就去哪个站验证。
      return [
        for (final module in _modules)
          if (!module.isCatvod && module.hosts.isNotEmpty) module,
      ];
    }
    final matched = [
      for (final module in _modules)
        if (cloudflareVerifySources.contains(module.id) ||
            module.capabilities.any(_needsBrowserVerify))
          module,
    ];
    // 播放页/详情页亲口说要验证的模块，不管 manifest 有没有声明，都得出现，
    // 而且排在最前面——否则用户只能自己去「显示全部已装模块」里翻。
    final known = {for (final module in matched) module.id};
    final runtime = [
      for (final id in _runtimeVerify)
        if (!known.contains(id))
          for (final module in _modules)
            if (module.id == id && module.hosts.isNotEmpty) module,
    ];
    return [...runtime, ...matched];
  }

  String _urlOf(SourceModule module) {
    final host = module.hosts.isEmpty ? '' : module.hosts.first.trim();
    if (host.isEmpty) return '';
    if (host.contains('://')) return host;
    return 'https://$host';
  }

  bool _verified(SourceModule module) {
    final store = _store;
    if (store == null) return false;
    for (final host in module.hosts) {
      final normalized = ModuleAuthStore.normalizeHost(host);
      if (normalized.isEmpty) continue;
      final cookie = store.cookieFor(normalized);
      // 必须真的拿到 cf_clearance 才算过了人机验证；只剩普通会话 Cookie
      // 或只有一条验证时间戳时，不能显示「已验证」，避免假阳性。
      if (ModuleAuthStore.hasCfClearance(cookie)) return true;
    }
    return false;
  }

  String _statusText(SourceModule module, ModuleAuthKind kind) {
    final store = _store;
    if (kind == ModuleAuthKind.login) {
      final account = _auth[module.id];
      if (account != null && account.loggedIn) {
        final at = store?.latest(module.id, ModuleAuthKind.login);
        return at == null
            ? tr('浏览器登录 · 已登录')
            : tr('浏览器登录 · 已保存登录状态 · {0}', [
                relativeTimeText(at),
              ]);
      }
      final at = store?.latest(module.id, ModuleAuthKind.login);
      if (at != null) {
        return tr('浏览器登录 · 待确认 · {0}', [relativeTimeText(at)]);
      }
      return tr('浏览器登录 · 未登录');
    }
    final at = store?.latest(module.id, ModuleAuthKind.verify);
    if (_verified(module)) {
      return at == null ? tr('已验证') : tr('已验证 · {0}', [relativeTimeText(at)]);
    }
    if (at != null) {
      return tr('待验证 · {0}', [relativeTimeText(at)]);
    }
    return tr('未验证');
  }

  Future<void> _open(SourceModule module, ModuleAuthKind kind) async {
    final store = _store;
    if (store == null || _busy) return;
    final url = _urlOf(module);
    if (url.isEmpty) {
      setState(() => _error = tr('该模块没有可访问的站点地址'));
      // 原来只在页面底部挂一行小字，点下去像没反应，这里直接弹一下。
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('该模块没有可访问的站点地址'))),
      );
      return;
    }
    final result = await Navigator.of(context).push<BrowserAuthResult>(
      MaterialPageRoute(
        builder: (_) => BrowserVerifyView(
          title: kind == ModuleAuthKind.login
              ? tr('{0} 登录', [module.name])
              : tr('{0} 验证', [module.name]),
          url: url,
        ),
      ),
    );
    if (result == null || !mounted) return;
    if (!result.hasCookie) {
      setState(() => _error = tr('没有收到 Cookie：请确认页面已完全打开并登录/通过验证'));
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      if (kind == ModuleAuthKind.login) {
        final account = await _repository.sourceAccountLogin(module.id, {
          'cookie': result.cookie,
          'ua': result.userAgent,
        });
        // 登录拿到的会话 Cookie 同样跟 UA 绑定，一并记住。
        final loginHost = result.host.isNotEmpty
            ? result.host
            : ModuleAuthStore.normalizeHost(
                module.hosts.isEmpty ? '' : module.hosts.first,
              );
        if (loginHost.isNotEmpty && result.userAgent.trim().isNotEmpty) {
          final bareHost = loginHost.startsWith('www.')
              ? loginHost.substring(4)
              : loginHost;
          await store.saveUserAgents({
            loginHost: result.userAgent,
            bareHost: result.userAgent,
          });
        }
        await store.mark(module.id, ModuleAuthKind.login);
        if (mounted) setState(() => _auth[module.id] = account);
      } else {
        // 人机验证必须真的拿到 cf_clearance：只剩普通会话 Cookie 时，模块请求
        // 照样被挡，界面标「已验证」就是假阳性。
        if (!ModuleAuthStore.hasCfClearance(result.cookie)) {
          setState(() => _error = tr(
            '未拿到人机验证凭证（cf_clearance）：请在页面上等到挑战完全通过后再点完成',
          ));
          return;
        }
        // 把 Cookie / UA 写到模块 manifest 列出的全部候选域名：模块实际请求
        // 可能走 .ws/.live/.fans 等候选域，只存验证落地域会匹配不到，凭证就
        // 带不上。父域（去 www.）也一并存，内核按 www.x → x 逐级回退查找。
        final hosts = <String>{};
        final landed = ModuleAuthStore.normalizeHost(result.host);
        if (landed.isNotEmpty) hosts.add(landed);
        for (final h in module.hosts) {
          final n = ModuleAuthStore.normalizeHost(h);
          if (n.isNotEmpty) hosts.add(n);
        }
        final cookieMap = <String, String>{};
        final uaMap = <String, String>{};
        for (final h in hosts) {
          cookieMap[h] = result.cookie;
          if (h.startsWith('www.')) cookieMap[h.substring(4)] = result.cookie;
          if (result.userAgent.trim().isNotEmpty) {
            uaMap[h] = result.userAgent;
            if (h.startsWith('www.')) uaMap[h.substring(4)] = result.userAgent;
          }
        }
        await store.saveCookies(cookieMap);
        if (uaMap.isNotEmpty) await store.saveUserAgents(uaMap);
        // 双轨模块自己存一份本地会话（account("setCookies") 写入）：只存内核
        // 兜底 jar，模块本地会话仍是空的，它自己的状态判定和自带 UA 都对不上，
        // 表现就是「验证过了还让去验证」。这里按登录分支同一套协议把凭证回写
        // 一份给模块；模块不支持账号协议时静默跳过，退回纯内核 jar 兜底，
        // 不影响本次验证标记。
        try {
          await _repository.sourceAccountLogin(module.id, {
            'cookie': result.cookie,
            'ua': result.userAgent,
          });
        } catch (_) {
          // 纯内核 jar 兜底模块没有 account 协议，忽略。
        }
        await store.mark(module.id, ModuleAuthKind.verify);
        await _pushCookies(store);
      }
    } on AppFailure catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verifyAll() async {
    final pending = [
      for (final module in _verifyModules)
        if (!_verified(module)) module,
    ];
    if (pending.isEmpty) {
      setState(() => _error = '');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('全部都验证过了'))),
        );
      }
      return;
    }
    for (final module in pending) {
      if (!mounted) return;
      await _open(module, ModuleAuthKind.verify);
    }
  }

  Future<void> _toggleAuto(bool value) async {
    final store = _store;
    if (store == null) return;
    await store.setBackgroundAutoVerify(value);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final store = _store;
    if (store == null) {
      return Center(child: Text(_error.isEmpty ? tr('读取失败') : _error));
    }
    final loginModules = _loginModules;
    final verifyModules = _verifyModules;
    final pendingVerify = verifyModules.where((m) => !_verified(m)).length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        if (_tunnelNote.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(
              _tunnelNote,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        _SectionTitle(
          title: tr('模块登录'),
          trailing: tr('{0} 个支持登录的模块', [loginModules.length]),
        ),
        if (loginModules.isEmpty)
          _EmptyCard(text: tr('还没装支持登录的模块'))
        else
          for (final module in loginModules)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _AuthRow(
                icon: Icons.login_rounded,
                title: tr('{0} 登录', [module.name]),
                subtitle: _statusText(module, ModuleAuthKind.login),
                actionLabel: _auth[module.id]?.loggedIn == true
                    ? tr('重新登录')
                    : tr('登录'),
                onTap: _busy ? null : () => _open(module, ModuleAuthKind.login),
              ),
            ),
        const SizedBox(height: 18),
        _SectionTitle(
          title: tr('浏览器验证'),
          trailing: tr('{0} 个需要验证的模块', [verifyModules.length]),
          action: verifyModules.isEmpty
              ? null
              : _SectionAction(
                  label: pendingVerify == 0
                      ? tr('一键验证')
                      : tr('一键验证（{0}）', [pendingVerify]),
                  enabled: !_busy,
                  onTap: _verifyAll,
                ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: () => setState(() => _showAllModules = !_showAllModules),
            child: Text(
              _showAllModules ? tr('只看需要验证的') : tr('显示全部已装模块'),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  store.backgroundAutoVerify
                      ? tr('背景自动验证已打开，进本页自动开始验证')
                      : tr('背景自动验证已关闭'),
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Switch(value: store.backgroundAutoVerify, onChanged: _toggleAuto),
            ],
          ),
        ),
        if (verifyModules.isEmpty)
          _EmptyCard(text: tr('当前模块都不需要人机验证'))
        else
          for (final module in verifyModules)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _AuthRow(
                icon: Icons.public_rounded,
                title: tr('{0} 验证', [module.name]),
                subtitle: _statusText(module, ModuleAuthKind.verify),
                actionLabel: _verified(module) ? tr('重新验证') : tr('去验证'),
                onTap: _busy ? null : () => _open(module, ModuleAuthKind.verify),
              ),
            ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
            child: Text(
              _error,
              style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, this.trailing = '', this.action});

  final String title;
  final String trailing;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 10),
      child: Row(
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              trailing,
              style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant),
            ),
          ),
          if (action != null) action!,
        ],
      ),
    );
  }
}

class _SectionAction extends StatelessWidget {
  const _SectionAction({
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: colors.primaryContainer,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.playlist_add_check_rounded,
              size: 16,
              color: colors.onPrimaryContainer,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(fontSize: 12.5, color: colors.onPrimaryContainer),
            ),
          ],
        ),
      ),
    );
  }
}

class _AuthRow extends StatelessWidget {
  const _AuthRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 19, color: colors.onPrimaryContainer),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonal(
            onPressed: onTap,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.public_rounded, size: 15),
                const SizedBox(width: 5),
                Text(actionLabel, style: const TextStyle(fontSize: 12.5)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyCard extends StatelessWidget {
  const _EmptyCard({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
      ),
    );
  }
}