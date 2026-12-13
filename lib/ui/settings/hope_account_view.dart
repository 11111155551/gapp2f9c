import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../hope_account.dart';

/// 账号同步：登录 / 注册 / 兑换赞助码 / 查看赞助与试用状态。
///
/// 界面与文案照原版搬运（原版字符串表里的原文），状态数据来自
/// https://sync.happyav.eu.org，token 只存本机。
class HopeAccountView extends StatefulWidget {
  const HopeAccountView({super.key});

  @override
  State<HopeAccountView> createState() => _HopeAccountViewState();
}

class _HopeAccountViewState extends State<HopeAccountView> {
  final _client = HopeAccountClient();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();

  HopeAccountStore? _store;
  bool _busy = false;
  String _error = '';
  String _notice = '';
  bool _hidePassword = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final store = await HopeAccountStore.open();
    if (!mounted) return;
    setState(() => _store = store);
    if (store.signedIn) await _refresh();
  }

  Future<void> _refresh() async {
    final store = _store;
    if (store == null || !store.signedIn) return;
    try {
      final entitlements = await _client.entitlements(store.token);
      await store.saveEntitlements(entitlements);
      if (mounted) setState(() {});
    } on HopeAccountException catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } catch (_) {
      // 刷新失败不打断使用，界面保留上次结果。
    }
  }

  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
      _notice = '';
    });
    try {
      final notice = await action();
      if (mounted) setState(() => _notice = notice);
    } on HopeAccountException catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _login() async {
    final store = _store;
    if (store == null) return;
    final username = _username.text.trim();
    final password = _password.text;
    if (username.isEmpty) {
      setState(() => _error = tr('请输入用户名'));
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = tr('请输入密码'));
      return;
    }
    await _run(() async {
      final account = await _client.login(
        username: username,
        password: password,
      );
      await store.saveAccount(
        username: account.username,
        token: account.token,
        entitlements: account.entitlements,
      );
      _password.clear();
      return tr('登录成功');
    });
  }

  Future<void> _register() async {
    final username = _username.text.trim();
    final password = _password.text;
    if (username.isEmpty) {
      setState(() => _error = tr('请输入用户名'));
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = tr('请输入密码'));
      return;
    }
    if (password.length < 8) {
      setState(() => _error = tr('至少 8 位，包含大小写字母及数字'));
      return;
    }
    await _run(() async {
      await _client.register(username: username, password: password);
      return tr('注册成功');
    });
  }

  Future<void> _redeem() async {
    final store = _store;
    if (store == null) return;
    final code = _code.text.trim();
    if (code.isEmpty) {
      setState(() => _error = tr('请输入赞助码'));
      return;
    }
    await _run(() async {
      final entitlements = await _client.redeem(
        token: store.token,
        code: code,
      );
      await store.saveEntitlements(entitlements);
      _code.clear();
      return tr('兑换成功');
    });
  }

  Future<void> _signOut() async {
    await _store?.signOut();
    if (mounted) {
      setState(() {
        _notice = '';
        _error = '';
      });
    }
  }

  String get _trialText {
    final entitlements = _store?.entitlements ?? HopeEntitlements.empty;
    final days = entitlements.trialDaysLeft;
    if (days == null) {
      return entitlements.sponsored ? tr('已开通赞助') : tr('暂无试用记录');
    }
    if (days <= 0) return tr('试用／赞助已到期');
    return tr('试用期剩余 {0} 天', [days]);
  }

  String get _countsText {
    final counts = _store?.entitlements.syncCounts ?? const <String, int>{};
    int of(String key) => counts[key] ?? 0;
    return tr('追剧 {0} · 收藏 {1} · 历史 {2} · 设置 {3} · 模块 {4}', [
      of('follows'),
      of('favorites'),
      of('history'),
      of('settings'),
      of('modules'),
    ]);
  }

  String get _lastSyncText {
    final stamp = _store?.entitlements.lastSyncAt;
    if (stamp == null) return tr('还没有同步过');
    String two(int value) => value.toString().padLeft(2, '0');
    return '${stamp.year}-${two(stamp.month)}-${two(stamp.day)} '
        '${two(stamp.hour)}:${two(stamp.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    if (store == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        if (store.signedIn) ..._signedIn(store) else ..._signedOut(),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
            child: Text(
              _error,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 13,
              ),
            ),
          ),
        if (_notice.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
            child: Text(
              _notice,
              style: TextStyle(
                color: Theme.of(context).colorScheme.primary,
                fontSize: 13,
              ),
            ),
          ),
      ],
    );
  }

  List<Widget> _signedIn(HopeAccountStore store) {
    final entitlements = store.entitlements;
    return [
      _GroupCard(
        children: [
          _IconRow(
            icon: Icons.person_outline_rounded,
            title: store.username,
            subtitle: tr('赞助状态：{0}', [entitlements.sponsorLabel]),
          ),
          _IconRow(
            icon: Icons.schedule_rounded,
            title: tr('试用期'),
            subtitle: _trialText,
          ),
          _IconRow(
            icon: Icons.send_rounded,
            title: tr('Telegram 赞助/找回密码'),
            subtitle: tr('忘记密码可在 bot 使用 /reset 自助重设'),
            trailing: Icons.chevron_right_rounded,
          ),
        ],
      ),
      const SizedBox(height: 14),
      _GroupCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(tr('同步内容'), style: const TextStyle(fontSize: 15)),
                const SizedBox(height: 6),
                Text(
                  _countsText,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                Text(tr('上次同步'), style: const TextStyle(fontSize: 15)),
                const SizedBox(height: 6),
                Text(
                  _lastSyncText,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _GroupCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _code,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: tr('请输入赞助码'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: _busy ? null : _redeem,
                  child: Text(tr('兑换')),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _GroupCard(
        children: [
          InkWell(
            onTap: _busy ? null : _signOut,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr('登出'), style: const TextStyle(fontSize: 15)),
                  const SizedBox(height: 6),
                  Text(
                    tr('只清除登录状态，本机资料保留'),
                    style: TextStyle(
                      fontSize: 13,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _signedOut() {
    return [
      _GroupCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('登录同步账号'),
                  style: const TextStyle(fontSize: 16),
                ),
                const SizedBox(height: 6),
                Text(
                  tr('登录后可在所有装置上同步追剧、收藏、历史、设置与模块'),
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: tr('用户名'),
                    hintText: tr('请输入用户名'),
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _password,
                  obscureText: _hidePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: tr('密码'),
                    hintText: tr('请输入密码'),
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _hidePassword
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                      ),
                      onPressed: () =>
                          setState(() => _hidePassword = !_hidePassword),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  tr('至少 8 位，包含大小写字母及数字'),
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: _busy ? null : _login,
                        child: Text(_busy ? tr('处理中…') : tr('登录')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _busy ? null : _register,
                        child: Text(tr('注册')),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _GroupCard(
        children: [
          _IconRow(
            icon: Icons.send_rounded,
            title: tr('Telegram 赞助/找回密码'),
            subtitle: tr('忘记密码可在 bot 使用 /reset 自助重设'),
            trailing: Icons.chevron_right_rounded,
          ),
        ],
      ),
    ];
  }
}

/// 圆角卡片容器，视觉与原版账号同步页一致。
class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _IconRow extends StatelessWidget {
  const _IconRow({
    required this.icon,
    required this.title,
    this.subtitle = '',
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final IconData? trailing;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 19, color: colors.onPrimaryContainer),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 15)),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null)
            Icon(trailing, size: 20, color: colors.onSurfaceVariant),
        ],
      ),
    );
  }
}