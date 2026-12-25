import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../app_proxy_http.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../proxy_agent.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'settings_rows.dart';

/// 网络设置里的「节点订阅」卡片：填小火箭订阅、选节点、一键测速、开关。
/// 代理内核跑在 App 进程内，开启后 App 内的站源/模块/播放请求都从节点出去，
/// 不接管系统流量（iOS 侧载包拿不到 Network Extension 权限）。
class ProxyAgentCard extends StatefulWidget {
  const ProxyAgentCard({
    super.key,
    required this.editable,
    required this.note,
    required this.store,
  });

  final bool editable;
  final String note;
  final LocalStore store;

  @override
  State<ProxyAgentCard> createState() => _ProxyAgentCardState();
}

class _ProxyAgentCardState extends State<ProxyAgentCard> {
  ProxyAgentState _state = const ProxyAgentState.empty();
  String _error = '';
  bool _busy = false;
  String _busyLabel = '';
  bool _expanded = false;
  bool _autoExpanded = false;
  bool _logsExpanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reload());
  }

  AppRepository get _repository => AppScope.of(context).repository;

  Future<void> _reload() async {
    if (!mounted) return;
    try {
      final state = await _repository.proxyAgentStatus();
      syncAppProxy(state);
      if (!mounted) return;
      setState(() {
        _state = state;
        // 有节点就默认展开：导入完看不到列表，会以为没导入成功。
        if (!_autoExpanded && state.nodes.isNotEmpty) {
          _autoExpanded = true;
          _expanded = true;
        }
      });
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _run(
    Future<ProxyAgentState> Function(AppRepository repository) action, {
    String label = '',
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = label;
      _error = '';
    });
    try {
      final state = await action(_repository);
      syncAppProxy(state);
      if (mounted) setState(() => _state = state);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
      // 异常/超时后后端真实状态可能和界面残留不一致，强制回刷一次，
      // 避免卡片一直停在忙碌或旧的开关态导致整页点不动。
      if (mounted) _reload();
    }
  }

  Future<void> _editSubscription() async {
    final address = await showDialog<String>(
      context: context,
      builder: (context) => _SubscriptionDialog(initial: _state.subscriptionUrl),
    );
    if (address == null || address.isEmpty || !mounted) return;
    await _run(
      (repository) => repository.proxyAgentImport(address),
      label: tr('正在导入订阅…'),
    );
    if (mounted && _state.nodes.isNotEmpty) {
      setState(() => _expanded = true);
    }
  }

  Future<void> _refreshSubscription() async {
    if (_state.subscriptionUrl.isEmpty) return;
    await _run(
      (repository) => repository.proxyAgentRefresh(),
      label: tr('正在更新订阅…'),
    );
    if (mounted && _state.nodes.isNotEmpty) {
      setState(() => _expanded = true);
    }
  }

  Future<void> _applySubscription(String url) async {
    if (url == _state.activeSubscription) return;
    await _run(
      (repository) => repository.proxyAgentApplySubscription(url),
      label: tr('正在切换订阅…'),
    );
    if (mounted && _state.nodes.isNotEmpty) {
      setState(() => _expanded = true);
    }
  }

  List<Widget> _subscriptionTiles(ThemeData theme) {
    final subs = _state.subscriptions;
    if (subs.isEmpty) return const [];
    final scheme = theme.colorScheme;
    final enabled = widget.editable && !_busy;
    return [
      for (final sub in subs)
        InkWell(
          onTap: enabled ? () => _applySubscription(sub.url) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                Icon(Icons.link_rounded, size: 20, color: scheme.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        sub.name.isNotEmpty
                            ? sub.name
                            : (Uri.tryParse(sub.url)?.host ?? sub.url),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: scheme.onSurface),
                      ),
                      Text(
                        sub.url,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (sub.url == _state.activeSubscription)
                  Icon(Icons.check_rounded, size: 20, color: scheme.primary)
                else
                  IconButton(
                    tooltip: tr('切换到这条订阅'),
                    onPressed: enabled
                        ? () => _applySubscription(sub.url)
                        : null,
                    icon: const Icon(Icons.swap_horiz_rounded, size: 20),
                    color: scheme.primary,
                  ),
                IconButton(
                  tooltip: tr('删除订阅'),
                  onPressed: enabled
                      ? () => _deleteSubscription(sub.url)
                      : null,
                  icon: const Icon(Icons.delete_outline_rounded, size: 20),
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
    ];
  }

  Future<void> _deleteSubscription(String url) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('删除订阅')),
        content: Text(tr('确定删除这条订阅链接吗？当前已导入的节点不会被清空。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _run(
      (repository) => repository.proxyAgentDeleteSubscription(url),
    );
  }

  Future<void> _toggle(bool enabled) async {
    await _run(
      (repository) => repository.proxyAgentEnable(enabled),
      label: enabled ? tr('正在启动代理…') : '',
    );
  }

  Map<String, String> get _modeOptions => {
    'rule': tr('配置 · 按规则分流'),
    'global': tr('代理 · 全部走节点'),
    'direct': tr('直连 · 全部不走'),
  };

  Future<void> _setMode(String? mode) async {
    if (mode == null || mode == _state.mode) return;
    await _run((repository) => repository.proxyAgentMode(mode));
  }

  Map<String, String> get _measureOptions => {
    'connect': tr('混合 · 握手RTT+隧道校验'),
    'tcp': tr('TCP · 直连节点握手'),
    'icmp': tr('ICMP · Ping 节点'),
  };

  Future<void> _setMeasureMethod(String method) async {
    if (method == _state.measureMethod) return;
    await _run((repository) => repository.proxyAgentMeasure(method, ''));
  }

  Future<void> _editMeasureURL() async {
    final address = await showDialog<String>(
      context: context,
      builder: (context) => _MeasureURLDialog(initial: _state.measureURL),
    );
    if (address == null || !mounted) return;
    await _run((repository) => repository.proxyAgentMeasure('', address));
  }

  Future<void> _setAutoSwitch(bool on) async {
    await _run(
      (repository) => repository.proxyAgentSetAutoSwitch(on),
      label: on ? tr('正在开启自动优选…') : '',
    );
  }

  Future<void> _setColdStartSpeedTest(bool on) async {
    await widget.store.setColdStartSpeedTest(on);
    if (mounted) setState(() {});
  }

  Future<void> _setProxyLogOn(bool on) async {
    await _run(
      (repository) => repository.proxyAgentProxyLogOn(on),
      label: '',
    );
  }

  Future<void> _copyLogs() async {
    final lines = List<String>.from(_state.logs);
    if (lines.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('代理日志已复制（{0} 条）', [lines.length]))),
      );
    }
  }

  Future<void> _editRules({required bool direct}) async {
    final values = await showDialog<List<String>>(
      context: context,
      builder: (context) => _RulesDialog(
        title: direct ? tr('直连规则') : tr('强制代理规则'),
        hint: direct ? 'example.cn' : 'example.com',
        helper: direct
            ? tr('每行一个域名后缀，命中的直接连，不走节点')
            : tr('每行一个域名后缀，命中的强制走节点，优先于直连规则'),
        initial: direct ? _state.directRules : _state.proxyRules,
      ),
    );
    if (values == null || !mounted) return;
    await _run(
      (repository) => repository.proxyAgentRules(
        direct: direct ? values : _state.directRules,
        proxy: direct ? _state.proxyRules : values,
      ),
    );
  }

  Future<void> _openScenes() async {
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => _SceneDialog(
        title: tr('场景'),
        scenes: _state.scenes,
        modeLabel: (mode) => _modeOptions[mode] ?? mode,
        canSave: _state.nodes.isNotEmpty,
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'save') {
      final name = await showDialog<String>(
        context: context,
        builder: (context) => _NameDialog(
          title: tr('保存为场景'),
          hint: tr('例如：家里 WiFi、出门 4G'),
        ),
      );
      if (name == null || name.isEmpty || !mounted) return;
      await _run((repository) => repository.proxyAgentSaveScene(name));
      return;
    }
    if (choice.startsWith('apply:')) {
      await _run(
        (repository) => repository.proxyAgentApplyScene(choice.substring(6)),
      );
      return;
    }
    if (choice.startsWith('delete:')) {
      await _run(
        (repository) => repository.proxyAgentDeleteScene(choice.substring(7)),
      );
    }
  }

  /// 一键测速：后端异步遍历全部可测节点、内部并发控制；命令立刻返回，前端
  /// 定时轮询状态渐进刷新，直到后端 `testing` 结束。[onlyFailed] 为真时只
  /// 重测上一轮失败的节点（机场偶发限流时很有用）。
  Future<void> _speedTest({bool onlyFailed = false}) async {
    if (_busy) return;
    final ids = [
      for (final node in _state.nodes)
        if (node.supported && (!onlyFailed || (node.delay <= 0 && node.nodeError.isNotEmpty)))
          node.id,
    ];
    if (ids.isEmpty) return;
    setState(() {
      _busy = true;
      _busyLabel = tr('正在测速…');
      _error = '';
      _expanded = true;
    });
    Timer? poll;
    final done = Completer<void>();
    var sawTesting = false;
    try {
      // 后端异步跑测速，这里不阻塞等待，靠轮询 status 的 testing 标志收尾。
      unawaited(_repository.proxyAgentSpeedTest(onlyFailed ? ids : const []));
      poll = Timer.periodic(const Duration(milliseconds: 1200), (_) async {
        if (!mounted) return;
        final s = await _repository.proxyAgentStatus();
        if (!mounted) return;
        setState(() => _state = s);
        if (s.testing) {
          sawTesting = true;
        } else if (sawTesting && !done.isCompleted) {
          done.complete();
        }
      });
      // 兜底：后端标志位异常时最多等 180 秒，避免一直转圈。
      await done.future.timeout(const Duration(seconds: 180), onTimeout: () {});
      poll?.cancel();
      if (!mounted) return;
      setState(() => _busyLabel = tr('测速完成 {0}', [ids.length]));
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      poll?.cancel();
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
      if (mounted) _reload();
    }
  }

  Future<void> _select(ProxyAgentNode node) async {
    if (node.selected || !node.supported) return;
    // 切主用节点不抢占测速的忙碌态：测速是后台探测，切换节点是独立操作，
    // 测速进行中也允许选，避免整列表被 busy 锁住点不动。
    try {
      final state = await _repository.proxyAgentSelect(node.id);
      syncAppProxy(state);
      if (mounted) setState(() => _state = state);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  String get _statusText {
    if (_busy && _busyLabel.isNotEmpty) return _busyLabel;
    if (_state.running) {
      final name = _state.selectedName.isEmpty ? tr('未选择节点') : _state.selectedName;
      var traffic = '';
      for (final node in _state.nodes) {
        if (node.selected && node.trafficTotal > 0) {
          traffic =
              ' · ↑${_trafficText(node.trafficUp)} ↓${_trafficText(node.trafficDown)}';
          break;
        }
      }
      return '${tr('已开启')} · 127.0.0.1:${_state.port} · $name$traffic';
    }
    if (_state.nodes.isEmpty) return tr('还没有导入订阅');
    return tr('已关闭，开启后 App 内请求走节点');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final nodes = _sortedNodes(_state.nodes);
    return SettingsCard(
      children: [
        SwitchTile(
          title: tr('代理节点（App 内）'),
          subtitle: _statusText,
          value: _state.enabled,
          onChanged: widget.editable && !_busy ? _toggle : null,
        ),
        SettingsTile(
          title: tr('订阅地址'),
          subtitle: _state.summary.isEmpty
              ? tr('支持小火箭 / Clash 分享链接订阅，仅存本机')
              : '${_state.summary} · ${tr('更新于')} ${_formatTime(_state.updatedAt)}',
          enabled: widget.editable && !_busy,
          onTap: widget.editable && !_busy ? _editSubscription : null,
          trailing: widget.editable
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    Text(
                      _state.subscriptionUrl.isEmpty ? tr('未设置') : tr('已导入'),
                      style: TextStyle(
                          fontSize: 14,
                          color: theme.colorScheme.onSurfaceVariant),
                    ),
                    IconButton(
                      tooltip: tr('更新订阅'),
                      onPressed: !_busy && _state.subscriptionUrl.isNotEmpty
                          ? _refreshSubscription
                          : null,
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                )
              : null,
        ),
        ..._subscriptionTiles(theme),
        ValueTile<String>(
          title: tr('连接模式'),
          subtitle: switch (_state.mode) {
            'global' => tr('所有请求都从节点出去'),
            'direct' => tr('所有请求都直连，相当于停用代理'),
            _ => tr('局域网和常见国内站点直连，其余走节点'),
          },
          options: _modeOptions,
          value: _state.mode,
          onChanged: widget.editable && !_busy && _state.nodes.isNotEmpty
              ? _setMode
              : null,
        ),
        ValueTile<String>(
          title: tr('延迟测试方法'),
          subtitle: switch (_state.measureMethod) {
            'tcp' => tr('只测到节点服务器的 TCP 握手，不经过代理隧道'),
            'icmp' => tr('Ping 节点服务器；iOS 沙盒可能不支持'),
            _ => tr('先测节点握手 RTT，再经隧道校验能否真转发'),
          },
          options: _measureOptions,
          value: _state.measureMethod,
          onChanged: widget.editable && !_busy ? _setMeasureMethod : null,
        ),
        SettingsTile(
          title: tr('URL 测试设置'),
          subtitle: _state.measureURL.isEmpty
              ? tr('默认探测站 cp.cloudflare.com/generate_204')
              : _state.measureURL,
          value: tr('已设置'),
          enabled: widget.editable && !_busy,
          onTap: widget.editable && !_busy ? _editMeasureURL : null,
        ),
        if (_state.nodes.isNotEmpty)
          SwitchTile(
            title: tr('自动优选节点'),
            subtitle: tr('测速后自动选最快可用节点；当前节点掉线自动补位，手动点选的节点优先保留'),
            value: _state.autoSwitch,
            onChanged: widget.editable && !_busy ? _setAutoSwitch : null,
          ),
        SwitchTile(
          title: tr('冷启动静默测速'),
          subtitle: tr('App 启动后后台自动测一遍节点延迟，不弹界面；是否切节点跟随自动优选开关'),
          value: widget.store.coldStartSpeedTest,
          onChanged: widget.editable && !_busy ? _setColdStartSpeedTest : null,
        ),
        if (_state.mode == 'rule')
          SettingsTile(
            title: tr('直连规则'),
            subtitle: _state.directRules.isEmpty
                ? tr('补充要走直连的域名后缀')
                : _state.directRules.join('、'),
            value: '${_state.directRules.length}',
            enabled: widget.editable && !_busy,
            onTap: widget.editable && !_busy
                ? () => _editRules(direct: true)
                : null,
          ),
        if (_state.mode == 'rule')
          SettingsTile(
            title: tr('强制代理规则'),
            subtitle: _state.proxyRules.isEmpty
                ? tr('补充必须走节点的域名后缀')
                : _state.proxyRules.join('、'),
            value: '${_state.proxyRules.length}',
            enabled: widget.editable && !_busy,
            onTap: widget.editable && !_busy
                ? () => _editRules(direct: false)
                : null,
          ),
        SettingsTile(
          title: tr('场景'),
          subtitle: _state.scenes.isEmpty
              ? tr('把常用的节点和模式存成一套，一键切换')
              : _state.scenes.map((scene) => scene.name).join('、'),
          value: '${_state.scenes.length}',
          enabled: widget.editable && !_busy,
          onTap: widget.editable && !_busy ? _openScenes : null,
        ),
        SettingsTile(
          title: tr('流量统计'),
          subtitle:
              '${tr('节点')} ↑${_trafficText(_state.proxyUp)} ↓${_trafficText(_state.proxyDown)}'
              ' · ${tr('直连')} ↑${_trafficText(_state.directUp)} ↓${_trafficText(_state.directDown)}',
          value: _trafficText(_state.proxyTotal + _state.directTotal),
          onTap: _showTraffic,
        ),
        if (nodes.isNotEmpty)
          SettingsTile(
            title: tr('节点'),
            subtitle: _state.supportedCount == 0
                ? tr('订阅里的协议暂不支持，换一个节点组试试')
                : tr('测速后点一下即可切换，开启时立即生效'),
            value:
                '${_state.usableCount}/${_state.supportedCount} ${tr('可用')}',
            onTap: () => setState(() => _expanded = !_expanded),
            trailing: Icon(
              _expanded
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        if (_expanded && nodes.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: nodes.length,
              itemBuilder: (context, index) => _nodeRow(nodes[index]),
            ),
          ),
        if (nodes.isNotEmpty)
          SettingsTile(
            title: tr('一键测速'),
            subtitle: tr('逐个真实连通一次，显示毫秒数'),
            value: _busy ? _busyLabel : null,
            enabled: widget.editable && !_busy,
            onTap: widget.editable && !_busy ? () => _speedTest() : null,
          ),
        if (!_busy && _failedCount > 0)
          SettingsTile(
            title: tr('重测失败节点'),
            subtitle: tr('{0} 个没连上，单独再来一遍', [_failedCount]),
            enabled: widget.editable,
            onTap: widget.editable ? () => _speedTest(onlyFailed: true) : null,
          ),
        if (nodes.isNotEmpty)
          SettingsTile(
            title: tr('清空节点与订阅'),
            enabled: widget.editable && !_busy,
            onTap: widget.editable && !_busy
                ? () => _run((repository) => repository.proxyAgentClear())
                : null,
          ),
        SwitchTile(
          title: tr('记录代理日志'),
          subtitle: tr('关闭后不再记录，已存日志仍可复制'),
          value: _state.proxyLogOn,
          onChanged: widget.editable && !_busy ? _setProxyLogOn : null,
        ),
        if (_state.logs.isNotEmpty)
          SettingsTile(
            title: tr('代理日志'),
            subtitle: _state.logs.last,
            value: '${_state.logs.length}',
            onTap: () {
              setState(() => _logsExpanded = !_logsExpanded);
              if (_logsExpanded) _reload();
            },
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: tr('复制全部日志'),
                  onPressed: _copyLogs,
                  icon: const Icon(Icons.copy_rounded),
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                Icon(
                  _logsExpanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        if (_logsExpanded && _state.logs.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: _state.logs.length,
              itemBuilder: (context, index) {
                final line = _state.logs[_state.logs.length - 1 - index];
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 2,
                  ),
                  child: Text(
                    line,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                );
              },
            ),
          ),
        if (_error.isNotEmpty || _state.error.isNotEmpty)
          SettingsTile(
            title: tr('提示'),
            subtitle: _error.isNotEmpty ? _error : _state.error,
          ),
        SettingsTile(title: tr('说明'), subtitle: widget.note),
      ],
    );
  }

  Widget _nodeRow(ProxyAgentNode node) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final selected = node.id == _state.selectedId;
    return InkWell(
      onTap: node.supported && widget.editable
          ? () => _select(node)
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_off_rounded,
              size: 20,
              color: node.supported
                  ? colors.primary
                  : colors.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                node.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: node.supported
                      ? colors.onSurface
                      : colors.onSurfaceVariant.withValues(alpha: 0.6),
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (node.trafficTotal > 0) ...[
              Text(
                _trafficText(node.trafficTotal),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant.withValues(alpha: 0.8),
                ),
              ),
              const SizedBox(width: 8),
            ],
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 132),
              child: Text(
                _delayText(node),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: node.ok
                      ? colors.primary
                      : colors.onSurfaceVariant.withValues(alpha: 0.7),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _trafficText(int bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var index = 0;
    while (value >= 1024 && index < units.length - 1) {
      value /= 1024;
      index++;
    }
    final text = value >= 100 || index == 0
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    return '$text ${units[index]}';
  }

  /// 上一轮测速里连不上的节点数，用于「重测失败节点」。
  int get _failedCount => _state.nodes
      .where((node) => node.supported && node.delay <= 0 && node.nodeError.isNotEmpty)
      .length;

  String _delayText(ProxyAgentNode node) {
    if (!node.supported) return node.unsupported;
    if (node.delay > 0) return '${node.delay} ms';
    if (node.nodeError.isNotEmpty) return node.nodeError;
    return tr('未测');
  }

  /// 测速过的可用节点排前面，失败的沉底，未测的居中。
  List<ProxyAgentNode> _sortedNodes(List<ProxyAgentNode> nodes) {
    final list = [...nodes];
    int rank(ProxyAgentNode node) {
      if (!node.supported) return 3;
      if (node.delay > 0) return 0;
      if (node.nodeError.isNotEmpty) return 2;
      return 1;
    }

    list.sort((a, b) {
      final byRank = rank(a).compareTo(rank(b));
      if (byRank != 0) return byRank;
      return a.delay.compareTo(b.delay);
    });
    return list;
  }

  // 流量明细：节点合计 / 直连合计 / 各节点排行，可一键清零。
  Future<void> _showTraffic() async {
    final state = _state;
    final nodes = [...state.nodes]
      ..sort((a, b) => b.trafficTotal.compareTo(a.trafficTotal));
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('流量统计')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${tr('走节点')}：↑${_trafficText(state.proxyUp)} ↓${_trafficText(state.proxyDown)}'
                '（${_trafficText(state.proxyTotal)}）',
              ),
              const SizedBox(height: 4),
              Text(
                '${tr('直连（本机网络）')}：↑${_trafficText(state.directUp)} ↓${_trafficText(state.directDown)}'
                '（${_trafficText(state.directTotal)}）',
              ),
              const SizedBox(height: 12),
              for (final node in nodes)
                if (node.trafficTotal > 0)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '${node.name} · ${_trafficText(node.trafficTotal)}',
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                  ),
              const SizedBox(height: 8),
              Text(
                tr('仅统计经本机代理端口的连接；模块直连与 CDN 分片不计入'),
                style: Theme.of(dialogContext).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              _run((repository) => repository.proxyAgentTrafficReset());
            },
            child: Text(tr('清零')),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(tr('关闭')),
          ),
        ],
      ),
    );
  }

  String _formatTime(int seconds) {
    if (seconds <= 0) return tr('未更新');
    final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.month}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
  }
}

class _SubscriptionDialog extends StatefulWidget {
  const _SubscriptionDialog({required this.initial});

  final String initial;

  @override
  State<_SubscriptionDialog> createState() => _SubscriptionDialogState();
}

class _SubscriptionDialogState extends State<_SubscriptionDialog> {
  late final _address = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _address.text.trim();
    if (address.isNotEmpty) Navigator.pop(context, address);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('订阅地址')),
    content: SizedBox(
      width: 460,
      child: FormTextField(
        controller: _address,
        autofocus: true,
        url: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'https://example.com/api/v1/client/subscribe?token=…',
          helperText: tr('把小火箭里那条订阅链接整条粘进来'),
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('导入'))),
      ),
    ],
  );
}

class _MeasureURLDialog extends StatefulWidget {
  const _MeasureURLDialog({required this.initial});

  final String initial;

  @override
  State<_MeasureURLDialog> createState() => _MeasureURLDialogState();
}

class _MeasureURLDialogState extends State<_MeasureURLDialog> {
  late final _address = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _address.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('URL 测试设置')),
    content: SizedBox(
      width: 460,
      child: FormTextField(
        controller: _address,
        autofocus: true,
        url: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'http://cp.cloudflare.com/generate_204',
          helperText: tr('留空则使用默认探测站；仅 CONNECT 方式生效'),
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}
class _RulesDialog extends StatefulWidget {
  const _RulesDialog({
    required this.title,
    required this.hint,
    required this.helper,
    required this.initial,
  });

  final String title;
  final String hint;
  final String helper;
  final List<String> initial;

  @override
  State<_RulesDialog> createState() => _RulesDialogState();
}

class _RulesDialogState extends State<_RulesDialog> {
  late final _controller = TextEditingController(
    text: widget.initial.join('\n'),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final values = [
      for (final line in _controller.text.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    Navigator.pop(context, values);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Text(
            widget.helper,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          TextField(
            controller: _controller,
            minLines: 6,
            maxLines: 12,
            keyboardType: TextInputType.multiline,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              hintText: widget.hint,
              alignLabelWithHint: true,
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr('取消')),
      ),
      FilledButton(onPressed: _submit, child: Text(tr('保存'))),
    ],
  );
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.hint});

  final String title;
  final String hint;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isNotEmpty) Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 360,
      child: TextField(
        controller: _controller,
        autofocus: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(hintText: widget.hint),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr('取消')),
      ),
      FilledButton(onPressed: _submit, child: Text(tr('保存'))),
    ],
  );
}

class _SceneDialog extends StatelessWidget {
  const _SceneDialog({
    required this.title,
    required this.scenes,
    required this.modeLabel,
    required this.canSave,
  });

  final String title;
  final List<ProxyScene> scenes;
  final String Function(String mode) modeLabel;
  final bool canSave;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          if (scenes.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                tr('还没有场景。调好节点和模式后存一套，下次一点就回来。'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          for (final scene in scenes)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(scene.name),
              subtitle: Text(modeLabel(scene.mode)),
              onTap: () => Navigator.pop(context, 'apply:${scene.name}'),
              trailing: IconButton(
                tooltip: tr('删除'),
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: () => Navigator.pop(context, 'delete:${scene.name}'),
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(tr('关闭')),
      ),
      FilledButton(
        onPressed: canSave ? () => Navigator.pop(context, 'save') : null,
        child: Text(tr('保存当前为场景')),
      ),
    ],
  );
}
