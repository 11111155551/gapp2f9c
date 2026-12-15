import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../module_bundle_update.dart';

/// 可更新模块清单页：把「云端一键更新」里一次装完的东西摊开，
/// 上面一张「可更新」表、下面一张「已是最新」表，勾哪条装哪条。
/// 另外可以挂别人的模块仓库：别人版本更高时，列表里会出现并从他那儿下载。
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
  final _picked = <String>{};

  List<ModuleBundlePending> get _updatable =>
      [for (final item in _items) if (item.hasUpdate) item];

  List<ModuleBundlePending> get _latest =>
      [for (final item in _items) if (!item.hasUpdate) item];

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
      final items = await ModuleBundleUpdate.pending(
        widget.repository,
        extras: _extras,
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
    final picked = [
      for (final item in _items)
        if (item.hasUpdate && _picked.contains(item.id)) item,
    ];
    if (picked.isEmpty) return;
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
                  tr('个人仓库一直在用。想收别人的更新，就把对方的仓库加进来，'
                      '同一个模块谁的版本高就用谁的。'),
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
                            onPressed: () => setDialogState(
                              () => texts.remove(text),
                            ),
                          ),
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
                          SnackBar(content: Text(tr('地址看不懂，填 owner/repo 或完整地址'))),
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
    final tail = item.sourceLabel == '个人仓库'
        ? ''
        : tr(' · 来自 {0}', [item.sourceLabel]);
    if (item.hasUpdate) {
      final base = item.isNew
          ? tr('新模块 · 云端 {0}', [item.remoteVersion])
          : tr('本地 {0} → 云端 {1}', [
              item.localVersion,
              item.remoteVersion,
            ]);
      return '$base$tail';
    }
    return tr('本地 {0} = 云端 {1}', [
      item.localVersion,
      item.remoteVersion,
    ]);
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
    final updatable = _updatable;
    final latest = _latest;
    final allPicked =
        updatable.isNotEmpty && _picked.length == updatable.length;
    return DefaultTabController(
      length: 2,
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: TabBar(
                  tabs: [
                    Tab(text: tr('可更新 {0}', ['${updatable.length}'])),
                    Tab(text: tr('已是最新 {0}', ['${latest.length}'])),
                  ],
                ),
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
                _updatableList(theme, updatable, allPicked),
                _latestList(theme, latest),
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
                  onPressed: _installing || _picked.isEmpty ? null : _install,
                  child: Text(
                    _installing
                        ? tr('更新中…')
                        : tr('更新选中的 {0} 个', ['${_picked.length}']),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _updatableList(
    ThemeData theme,
    List<ModuleBundlePending> items,
    bool allPicked,
  ) {
    if (items.isEmpty) {
      return Center(child: Text(tr('全部模块都是最新版，没有需要更新的')));
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr('共 {0} 条可更新，已选 {1} 条', [
                    '${items.length}',
                    '${_picked.length}',
                  ]),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              TextButton(
                onPressed: _installing
                    ? null
                    : () => setState(() {
                        if (allPicked) {
                          _picked.clear();
                        } else {
                          _picked
                            ..clear()
                            ..addAll(items.map((item) => item.id));
                        }
                      }),
                child: Text(allPicked ? tr('全不选') : tr('全选')),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            itemCount: items.length,
            separatorBuilder: (context, index) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final item = items[index];
              final checked = _picked.contains(item.id);
              return CheckboxListTile(
                value: checked,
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
                secondary: item.isNew
                    ? Chip(
                        label: Text(tr('新增'), style: theme.textTheme.labelSmall),
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                      )
                    : null,
                controlAffinity: ListTileControlAffinity.leading,
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _latestList(ThemeData theme, List<ModuleBundlePending> items) {
    if (items.isEmpty) {
      return Center(child: Text(tr('没有已是最新的模块')));
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr('这 {0} 个模块和云端一致，不用更新', ['${items.length}']),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            itemCount: items.length,
            separatorBuilder: (context, index) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final item = items[index];
              return ListTile(
                title: Text(item.name),
                subtitle: Text(_subtitle(item)),
                trailing: Icon(
                  Icons.check_circle_outline,
                  size: 20,
                  color: theme.colorScheme.outline,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
