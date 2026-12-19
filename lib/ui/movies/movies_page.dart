import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../mine/vod_config_page.dart';
import '../widgets/bar_button.dart';
import '../widgets/page_header.dart';
import '../settings/settings_rows.dart';
import '../widgets/group_card.dart';
import '../widgets/status_view.dart';

/// 「影视」页：集中列出全部可用影视站源（Python 爬虫 / JS 爬虫 /
/// 接口站 / 模块站），分组与「全部站源」弹窗同口径。点选即切换站源，
/// 随后到发现页浏览；导入/管理爬虫在右上角「影视配置」。
class MoviesPage extends StatefulWidget {
  const MoviesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<MoviesPage> createState() => _MoviesPageState();
}

class _MoviesPageState extends State<MoviesPage> {
  Map<String, SourceModule> _byId = const {};
  bool _loading = true;

  bool get _canManage => widget.store.profile.admin && !widget.store.locked;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (!_canManage) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final modules = await AppScope.of(context).repository.modules();
      if (!mounted) return;
      setState(() {
        _byId = {for (final module in modules) module.id: module};
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _groupOf(SourceSite site) {
    final module = _byId[site.id];
    if (module == null) return tr('模块');
    return sourceFolderGroup(module);
  }

  String _labelOf(SourceSite site) {
    final module = _byId[site.id];
    if (module == null) {
      return site.description.isEmpty ? tr('模块站源') : site.description;
    }
    return sourceModuleTypeLabel(module);
  }

  Future<void> _pick(SourceSite site) async {
    if (site.id == widget.store.source) return;
    try {
      await widget.store.setSource(site.id);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text(tr('未能切换站源，请重试'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final sources = widget.store.sources;
        final groups = <String, List<SourceSite>>{
          for (final group in sourceFolderGroups) group: [],
        };
        for (final source in sources) {
          groups.putIfAbsent(_groupOf(source), () => []).add(source);
        }
        final canManage = _canManage;

        return SafeArea(
          bottom: false,
          child: Column(
            children: [
              PageHeader(
                title: tr('影视'),
                actions: [
                  if (canManage)
                    BarButton(
                      icon: Icons.tune_rounded,
                      tooltip: tr('影视配置'),
                      onPressed: () => openVodConfig(),
                    ),
                ],
              ),
              Expanded(
                child: _loading
                    ? StatusView.loading(title: tr('正在加载影视站源'))
                    : sources.isEmpty
                    ? StatusView(
                        title: tr('还没有影视站源'),
                        message: canManage
                            ? tr('请在 模块 › 影视配置 载入 Python / JS 爬虫或接口站，或在模块页安装。')
                            : tr('请联系管理员安装影视站源。'),
                        icon: Icons.movie_filter_outlined,
                        action: canManage ? tr('影视配置') : null,
                        onAction: canManage ? () => openVodConfig() : null,
                      )
                    : RefreshIndicator(
                        onRefresh: _refresh,
                        child: ListView(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                          children: [
                            for (final group in sourceFolderGroups)
                              if ((groups[group] ?? const []).isNotEmpty) ...[
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
                                  child: Text(
                                    group,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w700,
                                        ),
                                  ),
                                ),
                                SettingsCard(
                                  children: [
                                    for (final source in groups[group]!)
                                      SettingsTile(
                                        title: source.name,
                                        subtitle: _labelOf(source),
                                        icon: _groupIcon(group),
                                        trailing: source.id == widget.store.source
                                            ? const Icon(
                                                Icons.check_circle_rounded,
                                                color: Colors.green,
                                              )
                                            : const Icon(
                                                Icons.chevron_right_rounded,
                                              ),
                                        onTap: () => _pick(source),
                                      ),
                                  ],
                                ),
                              ],
                          ],
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  IconData _groupIcon(String group) => switch (group) {
    'Python' => Icons.code_rounded,
    'JS' => Icons.web_rounded,
    _ => Icons.extension_rounded,
  };

  void openVodConfig() => Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => VodConfigPage(store: widget.store)),
  );
}
