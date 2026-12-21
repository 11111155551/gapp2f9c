import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../module_bundle_update.dart';
import '../../module_category.dart';
import 'category_filter_bar.dart';
import 'module_auth.dart';

/// 模块更新页：分「可更新」「新增」「已是最新」三栏。
/// 可更新和新增默认全勾；已是最新那一栏也能勾，勾上就是强制重装
/// （站点换域名、模块自己坏了，用它重新拉一遍）。
class ModuleBundlePendingPage extends StatelessWidget {
  const ModuleBundlePendingPage({
    super.key,
    required this.store,
    required this.repository,
  });

  final LocalStore store;
  final AppRepository repository;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr('模块更新'))),
    body: ModuleBundlePendingView(store: store, repository: repository),
  );
}

class ModuleBundlePendingView extends StatefulWidget {
  const ModuleBundlePendingView({
    super.key,
    required this.store,
    required this.repository,
  });

  final LocalStore store;
  final AppRepository repository;

  @override
  State<ModuleBundlePendingView> createState() =>
      _ModuleBundlePendingViewState();
}

class _ModuleBundlePendingViewState extends State<ModuleBundlePendingView> {
  bool _loading = true;
  bool _installing = false;
  String? _error;
  List<ModuleBundlePending> _items = const [];
  List<String> _extraTexts = const [];
  bool _auto = true;
  final _picked = <String>{};

  /// 顶部分类横条当前选中；null 表示全部。
  String? _categoryFilter;

  /// 本地有旧版、云端更新。
  List<ModuleBundlePending> get _upgradable => [
    for (final item in _items)
      if (item.hasUpdate && !item.isNew) item,
  ];

  /// 本地根本没有这个模块。
  List<ModuleBundlePending> get _fresh => [
    for (final item in _items)
      if (item.hasUpdate && item.isNew) item,
  ];

  /// 已经和云端一致。
  List<ModuleBundlePending> get _latest => [
    for (final item in _items)
      if (!item.hasUpdate) item,
  ];

  List<ModuleBundlePending> get _pickedItems => [
    for (final item in _items)
      if (_picked.contains(item.id)) item,
  ];

  /// 勾了「已是最新」里的东西，说明是强制重装。
  bool get _hasForce => _pickedItems.any((item) => !item.hasUpdate);

  List<ModuleBundleSource> get _extras {
    final out = <ModuleBundleSource>[];
    for (final text in _extraTexts) {
      final source = ModuleBundleSource.parse(text);
      if (source != null) out.add(source);
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final saved = widget.store.preferences.getStringList(
        ModuleBundleUpdate.extraSourcesKey,
      );
      _extraTexts = saved ?? const [];
      _auto = widget.store.preferences.getBool(
            ModuleBundleUpdate.autoDiscoverKey,
          ) ??
          true;
      final items = await ModuleBundleUpdate.pending(
        widget.repository,
        extras: _extras,
        autoDiscover: _auto,
      );
      if (!mounted) return;
      setState(() {
        _items = items;
        _picked
          ..clear()
          ..addAll([
            for (final item in items)
              if (item.hasUpdate) item.id,
          ]);
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  Future<void> _install() async {
    if (_installing) return;
    final picked = _pickedItems;
    if (picked.isEmpty) return;
    if (!await requireModuleAuth(context, widget.store)) return;
    setState(() => _installing = true);
    try {
      final done = await ModuleBundleUpdate.installPicked(
        widget.repository,
        widget.store,
        picked,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('已更新 {0} 个模块', ['$done']))),
      );
      await _load();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('更新失败：{0}', ['$error']))));
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _toggleAuto() async {
    final next = !_auto;
    await widget.store.preferences.setBool(
      ModuleBundleUpdate.autoDiscoverKey,
      next,
    );
    if (!mounted) return;
    setState(() => _auto = next);
    await _load();
    if (!mounted || !next) return;
    final found = ModuleBundleUpdate.discovered.length;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          found == 0
              ? tr('自动搜索已开，暂时没搜到别人的模块仓库')
              : tr('自动搜索已开，找到 {0} 个别人的模块仓库', ['$found']),
        ),
      ),
    );
  }

  Future<void> _manageSources() async {
    final controller = TextEditingController();
    final texts = [..._extraTexts];
    final saved = await showDialog<List<String>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(tr('模块源')),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr(
                      '个人仓库一直在用。想收别人的更新，就把对方的仓库加进来，'
                      '同一个模块谁的版本高就用谁的。',
                    ),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  if (texts.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        tr('还没有添加别的源'),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  else
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final text in texts)
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              ModuleBundleSource.parse(text)?.label ?? text,
                            ),
                            subtitle: Text(text),
                            trailing: IconButton(
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: () =>
                                  setDialogState(() => texts.remove(text)),
                            ),
                          ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          ModuleBundleUpdate.discovered.isEmpty
                              ? tr('自动搜索：暂时没搜到别人的模块仓库')
                              : tr('自动搜索到 {0} 个别人的模块仓库（已并入比对）', [
                                  '${ModuleBundleUpdate.discovered.length}',
                                ]),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      TextButton(
                        onPressed: () async {
                          final found = await ModuleBundleUpdate.discover(
                            widget.repository,
                            force: true,
                          );
                          if (!mounted) return;
                          setDialogState(() {});
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                found.isEmpty
                                    ? tr('还是没搜到')
                                    : tr('搜到 {0} 个', ['${found.length}']),
                              ),
                            ),
                          );
                        },
                        child: Text(tr('重新扫描')),
                      ),
                    ],
                  ),
                  if (ModuleBundleUpdate.discovered.isNotEmpty)
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final source in ModuleBundleUpdate.discovered)
                          Chip(
                            label: Text(
                              source.label,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                          ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: controller,
                    decoration: InputDecoration(
                      labelText: tr('别人的仓库，如 someone/guoapp'),
                      hintText: 'owner/repo',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () {
                        final text = controller.text.trim();
                        if (text.isEmpty) return;
                        if (ModuleBundleSource.parse(text) == null) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(tr('地址看不懂，填 owner/repo 或完整地址')),
                            ),
                          );
                          return;
                        }
                        setDialogState(() {
                          texts.add(text);
                          controller.clear();
                        });
                      },
                      child: Text(tr('添加')),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(texts),
              child: Text(tr('保存')),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
    if (saved == null) return;
    await widget.store.preferences.setStringList(
      ModuleBundleUpdate.extraSourcesKey,
      saved,
    );
    if (!mounted) return;
    await _load();
  }

  String _subtitle(ModuleBundlePending item) {
    if (!item.hasUpdate) {
      return tr('本地 {0} = 云端 {1}', [
        item.localVersion,
        item.remoteVersion,
      ]);
    }
    final order = item.isNew
        ? tr('可安装 {0}', [item.remoteVersion])
        : tr('本地 {0} → 云端 {1}', [
            item.localVersion,
            item.remoteVersion,
          ]);
    if (item.sourceLabel == '个人仓库') return order;
    return '$order · ${item.sourceLabel}';
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(tr('拉不到模块清单：{0}', [_error!]), textAlign: TextAlign.center),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton(onPressed: _load, child: Text(tr('重试'))),
                  const SizedBox(width: 12),
                  OutlinedButton(
                    onPressed: _manageSources,
                    child: Text(tr('模块源')),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    final theme = Theme.of(context);
    final upgradable = _upgradable;
    final fresh = _fresh;
    final latest = _latest;
    final pickedCount = _pickedItems.length;
    return DefaultTabController(
      length: 3,
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TabBar(
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  tabs: [
                    Tab(text: tr('可更新 {0}', ['${upgradable.length}'])),
                    Tab(text: tr('新增 {0}', ['${fresh.length}'])),
                    Tab(text: tr('已是最新 {0}', ['${latest.length}'])),
                  ],
                ),
              ),
              IconButton(
                tooltip: _auto ? tr('自动搜索别人的仓库：开') : tr('自动搜索别人的仓库：关'),
                icon: Icon(
                  _auto ? Icons.travel_explore : Icons.travel_explore_outlined,
                  size: 20,
                  color: _auto
                      ? theme.colorScheme.primary
                      : theme.colorScheme.outline,
                ),
                onPressed: _toggleAuto,
              ),
              IconButton(
                tooltip: tr('模块源'),
                icon: const Icon(Icons.dns_outlined, size: 20),
                onPressed: _manageSources,
              ),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: [
                _checkList(
                  theme,
                  upgradable,
                  tr('没有需要升级的模块'),
                  badge: false,
                ),
                _checkList(
                  theme,
                  fresh,
                  tr('没有可以新增的模块'),
                  badge: true,
                ),
                _checkList(
                  theme,
                  latest,
                  tr('没有已是最新的模块'),
                  badge: false,
                  forceHint: true,
                ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _installing || pickedCount == 0 ? null : _install,
                  child: Text(
                    _installing
                        ? tr('更新中…')
                        : _hasForce
                        ? tr('重新安装选中的 {0} 个', ['$pickedCount'])
                        : tr('更新选中的 {0} 个', ['$pickedCount']),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _checkList(
    ThemeData theme,
    List<ModuleBundlePending> items,
    String emptyText, {
    required bool badge,
    bool forceHint = false,
  }) {
    final counts = <String, int>{};
    for (final item in items) {
      counts[item.category] = (counts[item.category] ?? 0) + 1;
    }
    final filtered = _categoryFilter == null
        ? items
        : [
            for (final item in items)
              if (item.category == _categoryFilter) item,
          ];
    final selected = [
      for (final item in filtered)
        if (_picked.contains(item.id)) item.id,
    ];
    final allPicked = filtered.isNotEmpty && selected.length == filtered.length;
    if (items.isEmpty) {
      return Center(child: Text(emptyText));
    }
    return Column(
      children: [
        CategoryFilterBar(
          selected: _categoryFilter,
          counts: counts,
          onSelect: (category) => setState(() => _categoryFilter = category),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  forceHint
                      ? tr('共 {0} 条，已选 {1} 条 · 勾上就是强制重装', [
                          '${filtered.length}',
                          '${selected.length}',
                        ])
                      : tr('共 {0} 条，已选 {1} 条', [
                          '${filtered.length}',
                          '${selected.length}',
                        ]),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              TextButton(
                onPressed: _installing
                    ? null
                    : () => setState(() {
                        if (allPicked) {
                          _picked.removeAll(filtered.map((item) => item.id));
                        } else {
                          _picked.addAll(filtered.map((item) => item.id));
                        }
                      }),
                child: Text(allPicked ? tr('全不选') : tr('全选')),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView(children: _groupedTiles(theme, filtered, badge)),
        ),
      ],
    );
  }

  /// 按固定分类顺序把条目分组：每组先一个小标题，再列该组模块。
  List<Widget> _groupedTiles(
    ThemeData theme,
    List<ModuleBundlePending> items,
    bool badge,
  ) {
    final groups = <String, List<ModuleBundlePending>>{};
    for (final item in items) {
      groups.putIfAbsent(item.category, () => []).add(item);
    }
    final children = <Widget>[];
    for (final category in moduleCategories) {
      final group = groups[category];
      if (group == null || group.isEmpty) continue;
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Text(
            tr('{0}（{1}）', [category, group.length]),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      );
      for (final item in group) {
        children.add(_tile(theme, item, badge));
      }
    }
    // 兜底：清单里出现不在固定类目内的分类，单独归到最后一组。
    final extra = [
      for (final entry in groups.entries)
        if (!moduleCategories.contains(entry.key)) ...entry.value,
    ];
    if (extra.isNotEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Text(
            tr('{0}（{1}）', ['其他', extra.length]),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      );
      for (final item in extra) {
        children.add(_tile(theme, item, badge));
      }
    }
    return children;
  }

  Widget _tile(ThemeData theme, ModuleBundlePending item, bool badge) {
    return CheckboxListTile(
      value: _picked.contains(item.id),
      onChanged: _installing
          ? null
          : (value) => setState(() {
              if (value == true) {
                _picked.add(item.id);
              } else {
                _picked.remove(item.id);
              }
            }),
      title: Text(item.name),
      subtitle: Text(_subtitle(item)),
      secondary: badge && item.isNew
          ? Chip(
              label: Text(
                tr('新增'),
                style: theme.textTheme.labelSmall,
              ),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
            )
          : null,
      controlAffinity: ListTileControlAffinity.leading,
    );
  }
}