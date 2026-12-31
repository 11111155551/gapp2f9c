import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../link_diagnostics.dart';
import '../../local_store.dart';
import '../../source_modules.dart';
import '../settings/settings_rows.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';

/// 链接诊断页：在线仓库/已安装模块/影视接口逐个检测，坏链标注
/// 原因，找到可用镜像/备用地址可一键切换，结果可导出复制。
/// 模块中心与设置「诊断」共用同一页，双主题同规格，TV 焦点可达。
class LinkDiagnosticsPage extends StatelessWidget {
  const LinkDiagnosticsPage({
    super.key,
    required this.store,
    this.installed = const [],
    this.index = const [],
  });

  final LocalStore store;
  final List<SourceModule> installed;
  final List<ModuleIndexEntry> index;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr('链接诊断'))),
    body: LinkDiagnosticsView(store: store, installed: installed, index: index),
  );
}

class LinkDiagnosticsView extends StatefulWidget {
  const LinkDiagnosticsView({
    super.key,
    required this.store,
    this.installed = const [],
    this.index = const [],
  });

  final LocalStore store;
  final List<SourceModule> installed;
  final List<ModuleIndexEntry> index;

  @override
  State<LinkDiagnosticsView> createState() => _LinkDiagnosticsViewState();
}

class _LinkDiagnosticsViewState extends State<LinkDiagnosticsView> {
  bool _running = false;
  List<LinkCheckResult> _results = LinkDiagnostics.lastResults;

  Future<void> _run() async {
    if (_running) return;
    setState(() => _running = true);
    try {
      final results = await LinkDiagnostics.runAll(
        widget.store,
        installed: widget.installed,
        index: widget.index,
      );
      if (mounted) setState(() => _results = results);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  /// 一键切换到可用地址：仓库写回 moduleIndexUrl（预置
  /// 仓库的镜像地址），影视接口写回当前接口地址；模块只提示
  /// 更新，不擅自改记录。
  Future<void> _switchTo(LinkCheckResult result) async {
    final store = widget.store;
    switch (result.target.kind) {
      case LinkKind.repo:
        await store.preferences.setString(
          'moduleIndexUrl',
          result.workingUrl,
        );
      case LinkKind.config:
        await store.setVodConfigAddress(result.workingUrl);
        await store.addCatvodImportHistory(result.workingUrl);
      case LinkKind.module:
        break;
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(tr('已切换到可用地址'))));
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final broken = _results.where((result) => !result.ok).length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.link_rounded,
              title: tr('链接诊断'),
              subtitle: _results.isEmpty
                  ? tr('检测在线仓库、已安装模块与影视接口是否还活着，坏链自动试镜像与备用地址')
                  : tr('共 {0} 条，{1} 条坏链', [_results.length, broken]),
              trailing: _running
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : null,
              onTap: _running ? null : _run,
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          spacing: 8,
          children: [
            FocusRing(
              radius: 999,
              child: TextButton.icon(
                onPressed: _running ? null : _run,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(tr('重新检测')),
              ),
            ),
            FocusRing(
              radius: 999,
              child: TextButton.icon(
                onPressed: _results.isEmpty
                    ? null
                    : () async {
                        await Clipboard.setData(
                          ClipboardData(
                            text: LinkDiagnostics.exportText(_results),
                          ),
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(tr('诊断结果已复制'))),
                          );
                        }
                      },
                icon: const Icon(Icons.copy_rounded),
                label: Text(tr('导出诊断（复制）')),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (final result in _results)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SettingsCard(
              children: [
                SettingsTile(
                  icon: result.ok
                      ? Icons.check_circle_rounded
                      : Icons.error_rounded,
                  title: '${result.target.kindLabel} · ${result.target.name}',
                  subtitle: [
                    result.target.url,
                    tr('状态 {0} · {1}ms · {2}', [
                      result.statusCode,
                      result.elapsedMs,
                      result.contentKind,
                    ]),
                    if (result.reason.isNotEmpty) result.reason,
                    if (result.suggestion.isNotEmpty) result.suggestion,
                    if (result.switched) tr('可用地址：{0}', [result.workingUrl]),
                  ].join('\n'),
                  trailing:
                      result.switched &&
                          result.target.kind != LinkKind.module
                      ? TextButton(
                          onPressed: () => _switchTo(result),
                          child: Text(tr('一键切换')),
                        )
                      : null,
                ),
              ],
            ),
          ),
      ],
    );
  }
}
