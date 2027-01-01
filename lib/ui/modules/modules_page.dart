import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import '../../app_flavor.dart';
import '../../app_language.dart';
import '../../lan_share_server.dart';
import '../../app_permissions.dart';
import '../../app_updater.dart';
import '../../core_bridge.dart';
import '../../link_diagnostics.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../module_auto_update.dart';
import '../../module_bundle_update.dart';
import '../../module_category.dart';
import '../../python_spider_host.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../mine/vod_config_page.dart';
import '../settings/settings_rows.dart';
import 'link_diagnostics_view.dart';
import '../shell/app_shell.dart';
import 'module_auth.dart';
import 'module_export.dart';
import 'module_bundle.dart';
import 'module_bundle_pending_view.dart';
import 'category_filter_bar.dart';
import 'module_hotload.dart';
import 'module_install.dart';
import 'module_probe.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

Map<String, String> _missingSources(
  LocalStore store,
  AppRepository repository,
) {
  final records = store.missingSourceRecords();
  final downloads = repository.missingSourceDownloads();
  final sources = {
    ...records.follows.keys,
    ...records.history.keys,
    ...downloads.keys,
  }.toList()..sort();
  String describe(String source) => [
    if (records.follows[source] case final count?) tr('追剧 {0} 部', [count]),
    if (records.history[source] case final count?) tr('观看记录 {0} 条', [count]),
    if (downloads[source] case final count?) tr('下载 {0} 集', [count]),
  ].join(tr('，'));
  return {for (final source in sources) source: describe(source)};
}

/// 运行时页签 = 已内置的爬虫引擎（Python/JS 两个，只读展示，
/// 不再下载）；已安装页签集中管已装的
/// 站源模块（禁用/卸载）。播放引擎（MPV/ExoPlayer）随应用内置、
/// 不单独列；Node/QuickJS 与 JS 引擎重复，BD-J/Thunder 未集成，
/// 都不列占位行。FongMi 接口站点不在这里管：「模块 › 影视配置」
/// 输入接口、启禁站点，与这里的站源模块互不冲突。
List<String> get _tabLabels => [
  tr('运行时'),
  tr('已安装'),
  tr('在线仓库'),
  tr('内置'),
  tr('热加载'),
  tr('影视配置'),
];

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: _tabLabels.length, vsync: this)
    ..addListener(_tabChanged);
  List<SourceModule>? _modules;
  String? _error;
  ModuleStore? _index;
  String? _indexError;
  bool _busy = false;
  List<ModuleArchiveFile>? _archives;
  String? _archiveError;
  String _archiveAccess = 'media';
  ModuleDirectories? _directories;
  bool _scanningArchives = false;
  final _archiveSelected = <String>{};
  LanShareServer? _lanShare;

  /// 顶部共用搜索框：按名称 / 标识 / 描述实时过滤各模块列表。
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  /// 顶部分类横条当前选中；null 表示全部。
  String? _categoryFilter;

  /// 批量模式：已安装页多选卸载。
  bool _batchInstalled = false;
  final _installedPicked = <String>{};

  /// 在线仓库（index.json）：预置官方、个人与 zhao-zg 公共仓库，
  /// 另支持用户在弹窗里自行添加自定义 index.json 地址，持久化、可切换、可删除。
  static const _indexRepos = <String, String>{
    '官方仓库':
        'https://raw.githubusercontent.com/guoapp-modules/index/main/index.json',
    'xg-modules 个人仓库':
        'https://raw.githubusercontent.com/1021419217/xg-modules/main/index.json',
    'zhao-zg 公共仓库':
        'https://raw.githubusercontent.com/zhao-zg/index/main/index.json',
  };

  /// 自定义在线仓库偏好键：JSON 数组 [{"name","url"}, ...]。
  static const _customReposKey = 'moduleCustomIndexRepos';

  /// 已保存的自定义仓库列表（url 为空的脏项已过滤）。
  List<({String name, String url})> get _customRepos {
    final raw = _store.preferences.getString(_customReposKey);
    if (raw == null || raw.isEmpty) return <({String name, String url})>[];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      final out = <({String name, String url})>[];
      for (final e in list) {
        final name = (e['name'] ?? '').toString();
        final url = (e['url'] ?? '').toString();
        if (url.isNotEmpty) out.add((name: name, url: url));
      }
      return out;
    } catch (_) {
      return <({String name, String url})>[];
    }
  }

  Future<void> _saveCustomRepos(List<({String name, String url})> repos) async {
    await _store.preferences.setString(
      _customReposKey,
      jsonEncode([
        for (final r in repos) {'name': r.name, 'url': r.url},
      ]),
    );
  }

  String get _indexUrl {
    final saved = _store.preferences.getString('moduleIndexUrl');
    final known = [
      ..._indexRepos.values,
      for (final r in _customRepos) r.url,
    ];
    // 预置仓库、自定义仓库及其镜像派生地址（链接诊断一键切换写入）都认；
    // 无法识别的旧地址回落官方仓库。
    if (saved != null && known.any((repo) => saved == repo || saved.endsWith(repo))) {
      return saved;
    }
    return _indexRepos.values.first;
  }

  /// 需登录模块默认过滤隐藏（Jordan：需登录的不要了），
  /// 开关打开才显示，显示时标注「需登录 · 已下线」且不可安装。
  bool get _showLoginModules =>
      _store.preferences.getBool('showLoginModules') ?? false;

  Future<void> _setShowLoginModules(bool value) async {
    await _store.preferences.setBool('showLoginModules', value);
    if (mounted) setState(() {});
  }

  final _groupsScope = FocusScopeNode(
    debugLabel: 'modules-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'modules-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _groupFocus = [for (final _ in _tabLabels) FocusNode()];
  var _detailFocused = false;

  LocalStore get _store => widget.store;

  AppRepository get _repository => AppScope.of(context).repository;

  bool get _canInstall => _store.profile.admin && !_store.locked && !_busy;

  /// 顶部搜索过滤：名称 / 标识 / 描述任一包含查询词即命中；空查询不过滤。
  bool _moduleMatchesQuery({
    required String name,
    required String id,
    String description = '',
  }) {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) return true;
    return name.toLowerCase().contains(q) ||
        id.toLowerCase().contains(q) ||
        description.toLowerCase().contains(q);
  }

  /// 安装/更新模块前的独立模块密码门禁；通过才继续。
  Future<bool> _authModuleAction() => requireModuleAuth(context, _store);

  /// 启停 TV 局域网互传服务（仅安卓 TV 版可见）。
  Future<void> _toggleLanShare() async {
    final server = _lanShare;
    if (server != null && server.running) {
      await server.stop();
      setState(() {});
      return;
    }
    try {
      final next = LanShareServer(_repository, _store);
      await next.start();
      _lanShare = next;
      setState(() {});
    } catch (failure) {
      _show(failure is StateError ? failure.message : '$failure');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refresh();
      _loadIndex();
    });
  }

  @override
  void dispose() {
    _lanShare?.stop();
    _searchController.dispose();
    _tabs.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    super.dispose();
  }

  void _tabChanged() {
    if (!_tabs.indexIsChanging) setState(() {});
    // 热加载页签（影视配置之前）进页自动扫描 .zip 包。
    if (_tabs.index == _tabLabels.length - 2) _scanArchives();
  }

  Future<void> _scanArchives() async {
    if (_scanningArchives) return;
    setState(() => _scanningArchives = true);
    try {
      final access = await moduleArchiveAccess();
      final files = await listModuleArchives();
      ModuleDirectories? directories;
      try {
        directories = await moduleDirectories();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _archiveAccess = access;
        _archives = files;
        _archiveSelected.removeWhere(
          (location) => !files.any((file) => file.location == location),
        );
        _directories = directories ?? _directories;
        _archiveError = null;
      });
    } catch (failure) {
      if (mounted) setState(() => _archiveError = '$failure');
    } finally {
      if (mounted) setState(() => _scanningArchives = false);
    }
  }

  Future<void> _grantArchiveAccess() async {
    await openModuleArchiveAccess();
    // 去系统设置开了全部文件访问，回到软件自动重扫，不用再点一次。
    await AppPermissions.waitForResume();
    if (mounted) await _scanArchives();
  }

  Future<void> _refresh() async {
    try {
      final modules = await _repository.modules();
      if (mounted) {
        setState(() {
          _modules = modules;
          _error = null;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _loadIndex() async {
    setState(() {
      _index = null;
      _indexError = null;
    });
    try {
      final index = await _repository.moduleIndex(url: _indexUrl);
      if (mounted) setState(() => _index = index);
    } catch (failure) {
      if (mounted) setState(() => _indexError = '$failure');
    }
  }

  void _show(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _installIndexed(ModuleIndexEntry entry) => _run(
    () async {
      if (!await _authModuleAction()) return;
      await _install(
        await _repository.prepareModule(
          url: _indexUrl,
          indexed: entry.id,
          bundled: entry.bundled,
        ),
      );
    },
  );

  Future<void> _install(SourceModule module) async {
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _ModuleDialog(module: module, install: true),
    );
    if (accepted != true) return;
    final warning = await _applyInstall(module);
    if (!mounted) return;
    // 装完不再弹「立即切换」框打断操作：SnackBar 提示，
    // 想切点动作按钮即可（已是当前站源则不给动作）。
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            [
              warning ?? tr('{0} 已安装', [module.name]),
              if (module.bundled) tr('已替换内置站源，卸载后会恢复随包内置的版本。'),
            ].join('\n'),
          ),
          action: _store.source == module.id
              ? null
              : SnackBarAction(
                  label: tr('立即切换'),
                  onPressed: () async {
                    try {
                      await _store.setSource(module.id);
                      _show(tr('已切换到 {0}', [module.name]));
                    } catch (_) {
                      _show(tr('未能切换站源，请重试'));
                    }
                  },
                ),
        ),
      );
  }

  Future<String?> _applyInstall(SourceModule module) =>
      applyModuleInstall(_repository, _store, module);

  Future<void> _installAll(List<ModuleIndexEntry> entries) async {
    if (!await _authModuleAction()) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装 {0} 个站源？', [entries.length]),
        message: tr('这些站源会逐个安装并启用。'),
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          indexUrl: _indexUrl,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  /// 手动安装：可选一个或多个 .zip，多选时逐个装完再汇总结果。
  Future<void> _installFile() => _run(() async {
    if (!await _authModuleAction()) return;
    final List<PlatformFile> picked;
    try {
      picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
        dialogTitle: tr('选择 .zip 模块包（可多选）'),
      );
    } on PlatformException catch (error) {
      if (error.code == 'explorer_not_found') {
        throw AppFailure(tr('当前设备没有系统文件管理器，请使用「输入下载地址」'));
      }
      rethrow;
    }
    if (picked.isEmpty) return;
    if (picked.length == 1) {
      final location = await _pickedLocation(picked.single, 0);
      final bytes = await File(location).readAsBytes();
      if (parseModuleBundle(bytes) != null) {
        final count = await installModuleArchiveBytes(
          _repository,
          _store,
          bytes,
          name: path_lib.basename(location),
        );
        _show(tr('已安装 {0} 个模块', [count]));
        return;
      }
      await _install(await _repository.prepareModule(file: location));
      return;
    }
    // 多选：不走确认弹窗，装完一次性汇报成败，避免一个个点。
    var installed = 0;
    var modules = 0;
    final failed = <String>[];
    for (var i = 0; i < picked.length; i++) {
      final file = picked[i];
      try {
        final location = await _pickedLocation(file, i);
        final bytes = await File(location).readAsBytes();
        if (parseModuleBundle(bytes) != null) {
          modules += await installModuleArchiveBytes(
            _repository,
            _store,
            bytes,
            name: path_lib.basename(location),
          );
        } else {
          await _applyInstall(await _repository.prepareModule(file: location));
          modules += 1;
        }
        installed += 1;
      } catch (failure) {
        failed.add(tr('{0}：{1}', [file.name, '$failure']));
      }
    }
    if (!mounted) return;
    _show(
      failed.isEmpty
          ? tr('已安装 {0} 个包、共 {1} 个模块', ['$installed', '$modules'])
          : tr('成功 {0} 个、失败 {1} 个：{2}', [
              '$installed',
              '${failed.length}',
              failed.join('；'),
            ]),
    );
  });

  /// 把系统选择器给出的文件落到本地可读路径（部分平台只给字节）。
  Future<String> _pickedLocation(PlatformFile file, int index) async {
    final path = file.path;
    if (path != null) return path;
    final size = await file.length();
    if (size == null || size > 128 * 1024 * 1024) {
      throw AppFailure(tr('安装包过大或无法读取'));
    }
    final target = path_lib.join(
      (await getApplicationCacheDirectory()).path,
      'module-picked-$index.zip',
    );
    await File(target).writeAsBytes(await file.readAsBytes());
    return target;
  }

  Future<void> _installAddress() async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => const _AddressDialog(),
    );
    if (address == null || address.isEmpty) return;
    if (!await _authModuleAction()) return;
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _download(ModuleIndexEntry entry) => _run(() async {
    final path = await downloadModuleArchive(
      _repository,
      entry,
      indexUrl: _indexUrl,
    );
    if (!mounted) return;
    await _scanArchives();
    if (!mounted) return;
    await _showArchivePath(tr('已下载 {0}', [entry.name]), path);
  });

  Future<void> _openArchiveDirectory(String directory) async {
    try {
      if (AppUpdater.supported && directory == androidModuleArchivePath) {
        await AppUpdater.openArchiveDirectory();
      } else if (Platform.isWindows) {
        await Process.run('explorer', [directory]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [directory]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [directory]);
      } else if (Platform.isIOS) {
        // iOS 没有「打开目录」，走系统「文件」App 的共享目录。
        _show(
          tr('在「文件」App → 我的 iPhone → 小果 → Candy/modules 里能看到这些 zip'),
        );
        return;
      } else {
        throw StateError('unsupported');
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: directory));
      _show(tr('无法打开目录，请按上面路径在文件管理器里找'));
    }
  }

  Future<void> _showArchivePath(String title, String path, {String? note}) {
    final first = path.split('\n').first.trim();
    final directory = path_lib.dirname(first);
    return showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('保存目录'), style: Theme.of(dialog).textTheme.titleSmall),
              const SizedBox(height: 4),
              SelectableText(directory),
              const SizedBox(height: 12),
              Text(tr('文件完整路径'), style: Theme.of(dialog).textTheme.titleSmall),
              const SizedBox(height: 4),
              SelectableText(path),
              const SizedBox(height: 12),
              if (note != null && note.isNotEmpty) ...[
                SelectableText(note),
                const SizedBox(height: 12),
              ],
              Text(
                tr('这个目录就是「热加载」页签扫描的目录：回到热加载页签就能扫到并安装，也可以用「选择本地文件」安装。'),
                style: Theme.of(dialog).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: path));
                Navigator.pop(dialog);
                _show(tr('路径已复制'));
              },
              child: Text(tr('复制路径')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () {
                Navigator.pop(dialog);
                _openArchiveDirectory(directory);
              },
              child: Text(tr('打开目录')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(tr('好')),
            ),
          ),
        ],
      ),
    );
  }

  EdgeInsets _listPadding(double width) {
    if (AppScope.of(context).television) {
      final extra = width - 24 - televisionInset - 680;
      return EdgeInsets.fromLTRB(
        24,
        8,
        televisionInset + (extra > 0 ? extra : 0),
        27,
      );
    }
    final side = ((width - 640) / 2).clamp(16.0, double.infinity);
    return EdgeInsets.fromLTRB(side, 8, side, 24);
  }

  Widget _list(List<Widget> children) => LayoutBuilder(
    builder: (_, constraints) => ListView.separated(
      padding: _listPadding(constraints.maxWidth),
      itemCount: children.length,
      itemBuilder: (_, index) => children[index],
      separatorBuilder: (_, _) => const SizedBox(height: 8),
    ),
  );

  Future<void> _compare() async {
    setState(() => _busy = true);
    try {
      final index = await _repository.moduleIndex(url: _indexUrl);
      final modules = await _repository.modules();
      if (!mounted) return;
      setState(() {
        _index = index;
        _modules = modules;
        _indexError = null;
      });
      final latest = <String, ModuleIndexEntry>{};
      for (final entry in index.entries) {
        final current = latest[entry.id];
        if (current == null ||
            isNewerModuleVersion(entry.version, current.version)) {
          latest[entry.id] = entry;
        }
      }
      final local = {for (final module in modules) module.id: module};
      final added = [
        for (final entry in latest.values)
          if (!local.containsKey(entry.id)) entry,
      ];
      final removed = [
        for (final module in modules)
          if (!latest.containsKey(module.id)) module,
      ];
      // 本地内容哈希：和在线索引里的 sha256 对齐，才能看出“同版本但内容不同”。
      final digests = <String, ({String manifest, String code})>{};
      for (final module in modules) {
        final entry = latest[module.id];
        if (entry == null || entry.manifestHash.isEmpty) continue;
        try {
          final code = await _repository.moduleCode(module.id);
          digests[module.id] = (
            manifest: sha256.convert(utf8.encode(code.manifest)).toString(),
            code: sha256.convert(utf8.encode(code.code)).toString(),
          );
        } catch (_) {}
      }
      bool contentDiffers(ModuleIndexEntry entry, SourceModule module) {
        final digest = digests[module.id];
        if (digest == null) return false;
        return (entry.manifestHash.isNotEmpty &&
                digest.manifest != entry.manifestHash) ||
            (entry.codeHash.isNotEmpty && digest.code != entry.codeHash);
      }

      final conflicts = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (entry.version == module.version &&
                contentDiffers(entry, module))
              (local: module, online: entry),
      ];
      final onlineAhead = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (isNewerModuleVersion(entry.version, module.version))
              (local: module, online: entry),
      ];
      final localAhead = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (isNewerModuleVersion(module.version, entry.version))
              (local: module, online: entry),
      ];
      final same =
          modules.length -
          removed.length -
          conflicts.length -
          onlineAhead.length -
          localAhead.length;
      ModuleDirectories? directories;
      try {
        directories = await moduleDirectories();
      } catch (_) {}
      if (directories != null && mounted) {
        setState(() => _directories = directories);
      }
      if (!mounted) return;
      final selection = await showDialog<_CompareSelection>(
        context: context,
        builder: (dialog) => _CompareDialog(
          onlineCount: latest.length,
          localCount: modules.length,
          sameCount: same < 0 ? 0 : same,
          warning: index.warning,
          added: added,
          onlineAhead: onlineAhead,
          conflicts: conflicts,
          localAhead: localAhead,
          removed: removed,
          installedPath: directories?.installedPath ?? '',
          localDigests: {
            for (final entry in digests.entries) entry.key: entry.value.code,
          },
        ),
      );
      if (selection == null) return;
      if (selection.download.isNotEmpty) {
        await _downloadSelection(selection.download);
      }
      if (selection.install.isNotEmpty) {
        await _installMissing(selection.install);
      }
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installMissing(List<ModuleIndexEntry> entries) async {
    if (entries.isEmpty) {
      _show(tr('没有需要安装的模块'));
      return;
    }
    if (!await _authModuleAction()) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装选中的 {0} 个站源？', [entries.length]),
        message: tr('会逐个下载并安装，已安装过的同名站源会被在线版本覆盖。'),
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          indexUrl: _indexUrl,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  /// 勾选执行：在线模块下载成 zip，落到热加载扫描目录。
  Future<void> _downloadSelection(List<ModuleIndexEntry> online) async {
    if (online.isEmpty) {
      _show(tr('没有选中任何模块'));
      return;
    }
    setState(() => _busy = true);
    final saved = <String>[];
    try {
      for (final entry in online) {
        saved.add(
          await downloadModuleArchive(_repository, entry, indexUrl: _indexUrl),
        );
      }
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (saved.isEmpty || !mounted) return;
    await _scanArchives();
    if (!mounted) return;
    await _showArchivePath(
      tr('已下载 {0} 个模块包', [saved.length]),
      saved.join('\n'),
    );
  }

  /// 在线仓库一键下载打包：整仓模块打成一个整包 zip 落热加载目录，
  /// 热加载页签/启动恢复自动拆包安装，换机拷一个文件即可。
  Future<void> _packRepo(List<ModuleIndexEntry> entries) async {
    if (entries.isEmpty) {
      _show(tr('仓库里还没有站点。'));
      return;
    }
    await _run(() async {
      final packages = <String, Uint8List>{};
      final failures = <String>[];
      for (final entry in entries) {
        try {
          final prepared = await _repository.prepareModule(
            url: _indexUrl,
            indexed: entry.id,
            bundled: entry.bundled,
          );
          final bytes = await _repository.modulePackageBytes(prepared.token);
          if (bytes.isEmpty) throw AppFailure(tr('下载到的模块包为空'));
          packages['${prepared.id}-${prepared.version.isEmpty ? 'unknown' : prepared.version}.zip'] =
              Uint8List.fromList(bytes);
        } catch (failure) {
          failures.add('${entry.name}：$failure');
        }
      }
      if (packages.isEmpty) throw AppFailure(failures.join('；'));
      final stamp = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          'candy-modules-${stamp.year}${two(stamp.month)}${two(stamp.day)}-${packages.length}.zip';
      final path = await saveModuleArchive(
        buildModuleBundle(packages, source: _indexUrl),
        name,
      );
      await _scanArchives();
      if (!mounted) return;
      await _showArchivePath(
        tr('已打包 {0} 个模块', [packages.length]),
        path,
        note: failures.isEmpty
            ? tr('整包已落热加载目录，热加载页签可一键安装，换机拷此文件即可恢复。')
            : tr('{0} 个失败：{1}', [failures.length, failures.join('；')]),
      );
    });
  }

  /// 已安装一键导出整包：与仓库打包同格式，落热加载目录，
  /// 重装/换机后启动自动恢复或热加载页签手动安装。
  /// [toFiles] 为真时再弹系统保存面板，存到「文件」App 的任意文件夹。
  Future<void> _exportInstalled(
    List<SourceModule> modules, {
    bool toFiles = false,
  }) async {
    if (modules.isEmpty) {
      _show(tr('还没有已安装的站源模块，去在线仓库、内置或热加载里装。'));
      return;
    }
    await _run(() async {
      final packages = <String, Uint8List>{};
      final failures = <String>[];
      for (final module in modules) {
        try {
          final code = await _repository.moduleCode(module.id);
          packages['${module.id}-${module.version.isEmpty ? 'unknown' : module.version}.zip'] =
              buildStoreZip({
                'manifest.json': Uint8List.fromList(utf8.encode(code.manifest)),
                'main.js': Uint8List.fromList(utf8.encode(code.code)),
              });
        } catch (failure) {
          failures.add('${module.name}：$failure');
        }
      }
      if (packages.isEmpty) throw AppFailure(failures.join('；'));
      final stamp = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          'candy-installed-${stamp.year}${two(stamp.month)}${two(stamp.day)}-${packages.length}.zip';
      final bytes = buildModuleBundle(packages, source: 'installed');
      final path = await saveModuleArchive(bytes, name);
      await _scanArchives();
      if (!mounted) return;
      if (toFiles) {
        final saved = await _saveToFiles(bytes, name);
        if (!mounted) return;
        await _showArchivePath(
          saved == null
              ? tr('已导出 {0} 个模块到热加载目录', [packages.length])
              : tr('已导出 {0} 个模块到「文件」', [packages.length]),
          path,
          note: [
            if (saved == null)
              tr('存到「文件」App 时你取消了，文件仍在热加载目录，可以在「热加载」页签扫到。')
            else
              tr('已在「文件」App 里存好：{0}', [saved]),
            if (failures.isNotEmpty)
              tr('{0} 个失败：{1}', [failures.length, failures.join('；')]),
          ].join('\n'),
        );
      } else {
        await _showArchivePath(
          tr('已导出 {0} 个模块', [packages.length]),
          path,
          note: failures.isEmpty
              ? tr('整包已落热加载目录，重装或换机后自动恢复。')
              : tr('{0} 个失败：{1}', [failures.length, failures.join('；')]),
        );
      }
    });
  }

  /// 选中导出：打包勾选的模块并让用户自己挑「文件」App 里的存放文件夹。
  Future<void> _exportPicked(List<SourceModule> installed) async {
    final picked = [
      for (final module in installed)
        if (_installedPicked.contains(module.id)) module,
    ];
    if (picked.isEmpty) return;
    await _exportInstalled(picked, toFiles: true);
  }

  /// 系统「存储到文件」面板：返回用户选择的路径，取消返回 null。
  /// iOS 上就是「我的 iPhone / iCloud 云盘 → 选文件夹」，选完 zip 就在那里。
  Future<String?> _saveToFiles(Uint8List bytes, String name) async {
    if (!Platform.isIOS && !Platform.isAndroid) return null;
    try {
      final saved = await FilePicker.saveFile(
        fileName: name,
        bytes: bytes,
        mimeType: 'application/zip',
        dialogTitle: tr('选择保存位置，可以新建或挑一个文件夹'),
      );
      if (saved == null) return null;
      return saved.scheme == 'file' ? saved.toFilePath() : saved.toString();
    } catch (_) {
      return null;
    }
  }

  /// 一键体检：所有已装模块分别用直连 / 代理各测一次，结果按
  /// 「都通 / 只能直连 / 必须代理 / 都不通」分组展示，可整段复制。
  /// 一键测网络的结果，按模块 id 存下来，卡片上直接显示延迟。
  Map<String, ModuleProbeResult> _probeResults = const {};

  /// 卡片上的徽标只给结论：健康 / 偏慢 / 需代理 / 连不上。
  /// 细节（直连多少、代理多少、失败原因）在测速结果弹窗里看。
  String _probeLabel(ModuleProbeResult result) {
    final direct = result.directOk && result.directMs > 0;
    final viaProxy = result.proxyOk && result.proxyMs > 0;
    if (!result.directOk && !result.proxyOk) return tr('连不上');
    if (!direct && viaProxy) return tr('需代理 · {0} ms', ['${result.proxyMs}']);
    final best = direct && viaProxy
        ? (result.directMs <= result.proxyMs
              ? result.directMs
              : result.proxyMs)
        : result.directMs;
    if (best <= 0) return tr('能连上');
    if (best > 800) return tr('偏慢 · {0} ms', ['$best']);
    return tr('健康 · {0} ms', ['$best']);
  }

  Future<void> _probeAll(List<SourceModule> installed) async {
    if (_busy) return;
    final targets = [
      for (final module in installed)
        if (moduleProbeUrl(module).isNotEmpty) module,
    ];
    if (targets.isEmpty) {
      _show(tr('这些模块里没有可测试的地址'));
      return;
    }
    setState(() => _busy = true);
    var proxyVia = 'system';
    String? proxy;
    // 先看 App 内代理：它开着，测出来的就是「当前节点到这个站」的真实延迟。
    try {
      final agent = await _repository.proxyAgentStatus();
      if (agent.running && agent.port > 0) {
        proxy = '127.0.0.1:${agent.port}';
        proxyVia = 'agent';
      }
    } catch (_) {}
    if (proxy == null) {
      try {
        final status = await _repository.mihomoStatus();
        if (status.running) {
          proxy = '127.0.0.1:${status.mixedPort}';
          proxyVia = 'mihomo';
        }
      } catch (_) {}
    }
    final progress = ValueNotifier<(int, int)>((0, targets.length));
    if (mounted) {
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: Text(tr('正在测网络')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ValueListenableBuilder<(int, int)>(
                valueListenable: progress,
                builder: (_, value, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(
                      value: value.$2 == 0 ? null : value.$1 / value.$2,
                    ),
                    const SizedBox(height: 12),
                    Text(tr('已测 {0}/{1}', ['${value.$1}', '${value.$2}'])),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                tr('每个模块都要打两次（直连、代理），几十个模块要等一会儿。'),
                style: Theme.of(dialog).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    }
    List<ModuleProbeResult> results;
    try {
      results = await probeModules(
        targets,
        proxy: proxy,
        proxyVia: proxyVia,
        onProgress: (done, total) => progress.value = (done, total),
      );
    } finally {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        setState(() => _busy = false);
      }
      // 等弹窗退场动画走完再销毁，避免退场期间读到已释放的 notifier
      Future<void>.delayed(const Duration(milliseconds: 400), progress.dispose);
    }
    if (!mounted) return;
    setState(() {
      _probeResults = {
        for (final result in results) result.module.id: result,
      };
    });
    await _showProbeResults(results, proxyVia: proxyVia);
  }

  Future<void> _showProbeResults(
    List<ModuleProbeResult> results, {
    required String proxyVia,
  }) {
    final directOnly = results.where((r) => r.directOk && !r.proxyOk).toList();
    final proxyOnly = results.where((r) => !r.directOk && r.proxyOk).toList();
    final both = results.where((r) => r.directOk && r.proxyOk).toList();
    final none = results.where((r) => !r.directOk && !r.proxyOk).toList();
    String ms(int value) => value <= 0 ? '-' : '${value}ms';
    final lines = <String>[
      tr('共测 {0} 个模块', ['${results.length}']),
      tr('直连、代理都通：{0}', ['${both.length}']),
      tr('只能直连：{0}', ['${directOnly.length}']),
      tr('必须走代理：{0}', ['${proxyOnly.length}']),
      tr('两条路都不通：{0}', ['${none.length}']),
      if (proxyVia == 'agent')
        tr('代理列走的是 App 内节点（127.0.0.1 本地端口）。'),
      if (proxyVia == 'system')
        tr('代理列走的是系统当前网络（App 内代理没开），开着小火箭的结果就是走小火箭。'),
      '',
      for (final result in results)
        [
          result.module.name,
          result.verdict,
          '${tr('直连')} ${result.directOk ? '✓' : '✗'}${ms(result.directMs)}${result.directReason.isEmpty ? '' : ' ${result.directReason}'}',
          '${tr('代理')} ${result.proxyOk ? '✓' : '✗'}${ms(result.proxyMs)}${result.proxyReason.isEmpty ? '' : ' ${result.proxyReason}'}',
        ].join(' · '),
    ];
    return showDialog<void>(
      context: context,
      builder: (dialog) {
        final theme = Theme.of(dialog);
        Widget section(String title, List<ModuleProbeResult> group) => group.isEmpty
            ? const SizedBox.shrink()
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 12, bottom: 4),
                    child: Text(
                      '$title（${group.length}）',
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  for (final result in group)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${result.module.name} · ${tr('直连')}${result.directOk ? '✓${ms(result.directMs)}' : '✗'}'
                        ' · ${tr('代理')}${result.proxyOk ? '✓${ms(result.proxyMs)}' : '✗'}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                ],
              );
        return AlertDialog(
          title: Text(tr('模块网络体检')),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    proxyVia == 'mihomo'
                        ? tr('代理列走的是内置 mihomo 内核。')
                        : tr('代理列走的是系统当前网络；想看内核线路，先在设置里启动 mihomo。'),
                    style: theme.textTheme.bodySmall,
                  ),
                  section(tr('直连、代理都通'), both),
                  section(tr('只能直连（挂代理反而失败）'), directOnly),
                  section(tr('必须走代理'), proxyOnly),
                  section(tr('两条路都不通（可能站点挂了）'), none),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: lines.join('\n')));
                _show(tr('体检结果已复制'));
              },
              child: Text(tr('复制结果')),
            ),
            FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog),
              child: Text(tr('好')),
            ),
          ],
        );
      },
    );
  }

  /// 运行时：Python/JS 两个爬虫引擎已写死内置进壳子，只读展示，
  /// 不再下载/更新/卸载；本平台没有的如实标明，不做假按钮。
  /// 每行附带当前有多少已装站点在用这个引擎。
  Widget _runtimeTab() {
    final modules = _modules;
    int count(bool Function(SourceModule) test) =>
        modules?.where(test).length ?? 0;
    // PC 探活随包 Python 运行时（macOS 按架构目录）是否真在，缺包如实标缺失，
    // 不按平台写死「已内置」。
    final pythonStatus = Platform.isAndroid || Platform.isIOS
        ? _RuntimeStatus.bundled
        : isDesktopPlatform
        ? (locatePythonRuntime() != null
              ? _RuntimeStatus.bundled
              : _RuntimeStatus.missing)
        : _RuntimeStatus.notOnPlatform;
    final runtimes = <_RuntimeInfo>[
      _RuntimeInfo(
        name: tr('Python 爬虫引擎'),
        icon: Icons.terminal_rounded,
        color: const Color(0xFF0A84FF),
        purpose: tr('运行配置里的 .py 爬虫，新旧版脚本同一引擎'),
        status: pythonStatus,
        sites: count((m) => m.runtime == 'catvod-python'),
      ),
      _RuntimeInfo(
        name: tr('JS 爬虫引擎'),
        icon: Icons.javascript_rounded,
        color: const Color(0xFFFFD60A),
        purpose: tr('运行 JS 爬虫与 type4 接口站，全平台内置'),
        status: _RuntimeStatus.bundled,
        sites: count((m) => m.runtime == 'catvod-js'),
      ),
    ];
    return _list([
      _Note(
        tr(
          '爬虫引擎已随应用内置（Python、JS 两个），不用单独下载，装上接口即可用。Java jar（csp_）站点已不支持。接口与站点在「模块 › 影视配置」里管。',
        ),
      ),
      if (_error case final error?) _Note(error),
      GroupCard(
        children: [
          for (final runtime in runtimes)
            SettingsTile(
              title: runtime.name,
              subtitle: modules != null && runtime.sites != null
                  ? tr('已装 {0} 个站点在用', [runtime.sites])
                  : runtime.purpose,
              icon: runtime.icon,
              iconColor: runtime.color,
              trailing: _runtimeStatusBadge(runtime.status),
              onTap: () => _runtimeDetails(runtime),
            ),
        ],
      ),
    ]);
  }

  Widget _runtimeStatusBadge(_RuntimeStatus status) => switch (status) {
    _RuntimeStatus.bundled => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.check_rounded, size: 20),
        const SizedBox(width: 4),
        Text(tr('已内置')),
      ],
    ),
    _RuntimeStatus.notOnPlatform => Text(tr('本平台未包含')),
    _RuntimeStatus.missing => Text(tr('运行时缺失，请重装应用')),
  };

  Future<void> _runtimeDetails(_RuntimeInfo runtime) => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(runtime.name),
      content: Text(
        [
          runtime.purpose,
          switch (runtime.status) {
            _RuntimeStatus.bundled => tr(
              '已随应用内置，随应用版本一起更新，不能单独下载或卸载。不用的站点请在「模块 › 影视配置」里禁止。',
            ),
            _RuntimeStatus.notOnPlatform => tr(
              '本平台未内置 Python 引擎，Python 站点会标注跳过；请用 JS 爬虫与 type4 接口站。',
            ),
            _RuntimeStatus.missing => tr(
              '随应用内置的 Python 运行时不在包里，Python 站点无法运行；请重装应用恢复，JS 爬虫与 type4 接口站不受影响。',
            ),
          },
        ].join('\n\n'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(tr('知道了')),
        ),
      ],
    ),
  );

  /// 已安装：集中列已装站源模块，可禁用/卸载。
  /// FongMi 接口站点（catvod 爬虫）不在这里列，仍在影视配置里管，
  /// 避免单接口模型下两处改同一批站点。
  Widget _installedTab() {
    final modules = _modules;
    final installed = [
      for (final module in modules ?? const <SourceModule>[])
        if (!module.isCatvod) module,
    ].where((module) => _moduleMatchesQuery(
      name: module.name,
      id: module.id,
      description: module.description,
    )).toList();
    final canManage = _store.profile.admin && !_store.locked && !_busy;
    return _list([
      _Note(
        tr(
          '这里集中管理已安装的站源模块：开关禁用后站源从列表隐藏（记录保留），卸载后需重新安装才能用。FongMi 接口的站点在「模块 › 影视配置」里管，不在这里。',
        ),
      ),
      if (installed.isNotEmpty)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.cloud_download_rounded,
              title: tr('云端一键更新'),
              subtitle: tr(
                '从个人仓库拉模块清单，比对版本后整包更新；仅在手动点击时拉取',
              ),
              enabled: canManage,
              onTap: canManage
                  ? () => _run(() async {
                      if (!await _authModuleAction()) return;
                      final report = await ModuleBundleUpdate.sync(
                        _repository,
                        _store,
                      );
                      // 整包只管自己托管的那批；别人公开索引仓库里的新版
                      // 也顺手拉一遍，点一次两边一起收，不用等 6 小时节流。
                      var extra = 0;
                      if (mounted) {
                        extra = await ModuleAutoUpdate.start(
                          context,
                          _store,
                          force: true,
                        );
                      }
                      _show(
                        extra > 0
                            ? tr('{0}；另有 {1} 个来自在线仓库', [
                                report.describe(installedNow: true),
                                '$extra',
                              ])
                            : report.describe(installedNow: true),
                      );
                    })
                  : null,
            ),
            SettingsTile(
              icon: Icons.checklist_rounded,
              title: tr('逐条挑选更新'),
              subtitle: tr('先列出哪些需要更新、哪些已经是新版，勾哪条装哪条，不再一次全装'),
              enabled: canManage,
              onTap: canManage
                  ? () async {
                      if (!await _authModuleAction()) return;
                      openPage<void>(
                        context,
                        (_) => ModuleBundlePendingPage(
                          store: _store,
                          repository: _repository,
                        ),
                      );
                    }
                  : null,
            ),
            SettingsTile(
              icon: Icons.archive_rounded,
              title: tr('一键导出全部'),
              subtitle: tr('已安装 {0} 个模块打成一个整包，落热加载目录，重装换机自动恢复', [
                installed.length,
              ]),
              enabled: canManage,
              onTap: canManage ? () => _exportInstalled(installed) : null,
            ),
            SettingsTile(
              icon: Icons.checklist_rounded,
              title: _batchInstalled ? tr('退出批量选择') : tr('批量选择'),
              subtitle: _batchInstalled
                  ? tr('已选 {0} 个，下面可以一起卸载或一起导出', [
                      '${_installedPicked.length}',
                    ])
                  : tr('一次勾选多个模块，一起卸载、一起导出 zip'),
              enabled: canManage,
              onTap: canManage
                  ? () => setState(() {
                      _batchInstalled = !_batchInstalled;
                      _installedPicked.clear();
                    })
                  : null,
            ),
            SettingsTile(
              icon: Icons.save_alt_rounded,
              title: tr('批量导出 zip 到「文件」'),
              subtitle: tr(
                '勾选的模块打成一个 zip，存到 iPhone 的「文件」App，换机或重装时导回来',
              ),
              enabled: canManage,
              onTap: canManage
                  ? () async {
                      setState(() {
                        _batchInstalled = true;
                        if (_installedPicked.isEmpty) {
                          _installedPicked.addAll([
                            for (final module in installed) module.id,
                          ]);
                        }
                      });
                      _show(tr('已默认全选，取消不想要的，再点下面「导出所选」'));
                    }
                  : null,
            ),
            SettingsTile(
              icon: Icons.network_check_rounded,
              title: tr('一键测网络（直连 / 代理）'),
              subtitle: tr('逐个测已装模块：哪些直连就能用，哪些必须挂代理'),
              enabled: canManage,
              onTap: canManage ? () => _probeAll(installed) : null,
            ),
            if (isTelevisionFlavor)
              SettingsTile(
                icon: Icons.wifi_rounded,
                title: tr('局域网传输'),
                subtitle: _lanShare?.running == true
                    ? _lanShare!.addresses
                        .map((ip) =>
                            'http://$ip:${_lanShare!.port}/?token=${_lanShare!.token}')
                        .join('  ')
                    : tr('手机和盒子连同一局域网，浏览器上传模块包、保存订阅和接口'),
                enabled: canManage,
                onTap: canManage ? _toggleLanShare : null,
              ),
            if (isTelevisionFlavor)
              SettingsTile(
                icon: Icons.lock_rounded,
                title: tr('模块密码'),
                subtitle: _store.modulePasswordProtected
                    ? tr('已开启：安装/更新模块需输入模块密码')
                    : tr('未开启：设置后安装/更新模块需输入模块密码'),
                enabled: canManage,
                onTap: canManage
                    ? () => openModulePasswordDialog(context, _store)
                    : null,
              ),
          ],
        ),
      if (_batchInstalled && installed.isNotEmpty && canManage)
        _installedBatchBar(installed),
      if (_error case final error?)
        _Note(error)
      else if (modules == null)
        const _Loading()
      else if (installed.isEmpty)
        _Note(tr('还没有已安装的站源模块，去在线仓库、内置或热加载里装。'))
      else
        for (var i = 0; i < installed.length; i++)
          _installedCard(
            installed[i],
            canManage: canManage,
            index: i,
            count: installed.length,
          ),
    ]);
  }

  /// 批量卸载工具条：全选 / 已选计数 / 卸载所选。
  Widget _installedBatchBar(List<SourceModule> installed) {
    final picked = installed
        .where((module) => _installedPicked.contains(module.id))
        .length;
    final all = picked == installed.length;
    Widget button(IconData icon, String label, VoidCallback? onPressed) =>
        FocusRing(
          radius: 20,
          child: OutlinedButton.icon(
            onPressed: onPressed,
            icon: Icon(icon, size: 18),
            label: Text(label),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        spacing: 9,
        runSpacing: 9,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          button(
            all ? Icons.deselect_rounded : Icons.select_all_rounded,
            all ? tr('取消全选') : tr('全选'),
            () => setState(() {
              _installedPicked.clear();
              if (!all) {
                _installedPicked.addAll([for (final module in installed) module.id]);
              }
            }),
          ),
          Text(tr('已选 {0} 个', ['$picked'])),
          button(
            Icons.save_alt_rounded,
            tr('导出所选'),
            picked > 0 ? () => _exportPicked(installed) : null,
          ),
          button(
            Icons.delete_outline_rounded,
            tr('卸载所选'),
            picked > 0 ? _uninstallPicked : null,
          ),
        ],
      ),
    );
  }

  /// 一次卸载勾选的多个模块，逐个卸载后汇总结果。
  Future<void> _uninstallPicked() async {
    final picked = [
      for (final module in _modules ?? const <SourceModule>[])
        if (!module.isCatvod && _installedPicked.contains(module.id)) module,
    ];
    if (picked.isEmpty) return;
    final names = [for (final module in picked) module.name];
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('卸载 {0} 个模块？', ['${names.length}'])),
        content: Text(
          [
            names.length > 10
                ? tr('{0} 等 {1} 个', [
                    names.take(10).join('、'),
                    '${names.length}',
                  ])
                : names.join('、'),
            tr('卸载后这些站源就不能用了，追剧、观看记录和已下载视频保留，重新安装后恢复显示。'),
            if (picked.any((module) => module.bundled))
              tr('其中含内置站源，卸载后会恢复随包内置的版本。'),
          ].join('\n\n'),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('全部卸载')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _run(() async {
      var done = 0;
      final failed = <String>[];
      for (final module in picked) {
        try {
          await _repository.uninstallModule(module.id);
          done += 1;
        } catch (failure) {
          failed.add(tr('{0}：{1}', [module.name, '$failure']));
        }
      }
      if (!mounted) return;
      setState(() {
        _batchInstalled = false;
        _installedPicked.clear();
      });
      _show(
        failed.isEmpty
            ? tr('已卸载 {0} 个模块', ['$done'])
            : tr('已卸载 {0} 个，失败 {1} 个：{2}', [
                '$done',
                '${failed.length}',
                failed.join('；'),
              ]),
      );
    });
  }

  Widget _installedCard(
    SourceModule module, {
    required bool canManage,
    int index = 0,
    int count = 0,
  }) {
    final (icon, iconColor) = _moduleIcon(module.runtime, module.name);
    final enabled = _store.sourceEnabled(module.id);
    return _ModuleCard(
      leading: _batchInstalled
          ? Checkbox(
              value: _installedPicked.contains(module.id),
              onChanged: canManage
                  ? (value) => setState(() {
                      if (value == true) {
                        _installedPicked.add(module.id);
                      } else {
                        _installedPicked.remove(module.id);
                      }
                    })
                  : null,
            )
          : null,
      name: module.name,
      adult: module.adult,
      icon: icon,
      iconColor: iconColor,
      subtitle: module.error.isNotEmpty
          ? tr('校验失败：{0}', [module.error])
          : [
              if (module.version.isNotEmpty) module.version,
              if (module.loginRequired) tr('需登录 · 已下线'),
              if (module.bundled) tr('内置站源'),
              if (_store.source == module.id) tr('当前站源'),
              if (!enabled) tr('已禁用'),
              if (module.description.isNotEmpty) module.description,
              if (_probeResults[module.id] case final probe?) _probeLabel(probe),
            ].join(' · '),
      actions: [
        if (!_batchInstalled) ...[
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('调整位置'),
              onPressed: canManage && count > 1
                  ? () => _promptMove(module, index, count)
                  : null,
              icon: const Icon(Icons.swap_vert_rounded, size: 18),
            ),
          ),
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('卸载'),
              onPressed: canManage ? () => _uninstallInstalled(module) : null,
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
            ),
          ),
        ],
      ],
      trailing: Switch(
        value: enabled,
        onChanged: canManage && SourceSite.isAvailable(module.id)
            ? (value) => _toggleInstalled(module, value)
            : null,
      ),
    );
  }

  /// 一次性调整到任意位次：长列表上一个一个点箭头太费事，
  /// 直接把目标位次列出来，点一下就挪过去。
  Future<void> _promptMove(SourceModule module, int index, int count) async {
    final picked = await showDialog<int>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: Text(tr('「{0}」移到第几位？', [module.name])),
        children: [
          SizedBox(
            width: 300,
            height: 360,
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: count,
              itemBuilder: (item, i) {
                final here = i == index;
                return ListTile(
                  dense: true,
                  enabled: !here,
                  selected: here,
                  leading: Text('${i + 1}'),
                  title: Text(
                    here ? tr('当前位置') : tr('移到第 {0} 位', ['${i + 1}']),
                  ),
                  trailing: here
                      ? const Icon(Icons.check_rounded, size: 18)
                      : null,
                  onTap: here ? null : () => Navigator.of(dialog).pop(i),
                );
              },
            ),
          ),
        ],
      ),
    );
    if (picked == null || picked == index) return;
    await _moveInstalledTo(index, picked);
  }

  /// 从 from 直接挪到 to（一次写入，不逐格点）。
  Future<void> _moveInstalledTo(int from, int to) async {
    final modules = _modules;
    if (modules == null) return;
    final installed = [
      for (final module in modules)
        if (!module.isCatvod) module,
    ];
    if (from < 0 || from >= installed.length) return;
    if (to < 0 || to >= installed.length || to == from) return;
    final ids = [for (final module in installed) module.id];
    ids.insert(to, ids.removeAt(from));
    try {
      await _store.setSourceOrder(ids);
      SourceSite.arrange(ids);
      final refreshed = await _repository.modules();
      if (!mounted) return;
      setState(() => _modules = refreshed);
    } catch (failure) {
      if (mounted) _show(tr('调整顺序失败：{0}', ['$failure']));
    }
  }

  Future<void> _toggleInstalled(SourceModule module, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(module.id, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: module.id);
      }
      if (mounted) setState(() {});
    });
  }

  Future<void> _uninstallInstalled(SourceModule module) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('卸载 {0}？', [module.name])),
        content: Text(
          [
            tr('卸载后这个站源就不能用了，追剧、观看记录和已下载视频保留，重新安装后恢复显示。'),
            if (module.bundled) tr('这是内置站源，卸载后会恢复随包内置的版本。'),
          ].join('\n'),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('卸载')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _run(() async {
      await _repository.uninstallModule(module.id);
      _show(tr('{0} 已卸载', [module.name]));
    });
  }

  /// 在预置仓库与自定义仓库间切换；自定义项可删除，另可添加新的 index.json 地址。
  Future<void> _switchIndexRepo() async {
    final picked = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, setDialog) {
          final custom = _customRepos;
          final options = <Widget>[
            for (final entry in _indexRepos.entries)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(dialog, entry.value),
                child: Text(
                  entry.value == _indexUrl
                      ? '${entry.key} · ${tr('当前')}'
                      : entry.key,
                ),
              ),
            for (final repo in custom)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(dialog, repo.url),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        repo.url == _indexUrl
                            ? '${repo.name.isEmpty ? repo.url : repo.name} · ${tr('当前')}'
                            : repo.name.isEmpty ? repo.url : repo.name,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: tr('删除该仓库'),
                      icon: const Icon(Icons.delete_outline_rounded, size: 20),
                      onPressed: () async {
                        final remaining =
                            custom.where((r) => r.url != repo.url).toList();
                        await _saveCustomRepos(remaining);
                        if (repo.url == _indexUrl) {
                          await _store.preferences.setString(
                            'moduleIndexUrl',
                            _indexRepos.values.first,
                          );
                        }
                        setDialog(() {});
                      },
                    ),
                  ],
                ),
              ),
            const Divider(height: 1),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialog, '__add__'),
              child: Row(
                children: [
                  const Icon(Icons.add_rounded, size: 20),
                  const SizedBox(width: 8),
                  Text(tr('添加在线仓库')),
                ],
              ),
            ),
          ];
          return SimpleDialog(title: Text(tr('选择在线仓库')), children: options);
        },
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '__add__') {
      await _addCustomRepo();
      return;
    }
    await _store.preferences.setString('moduleIndexUrl', picked);
    if (mounted) setState(() {});
    await _loadIndex();
  }

  /// 弹窗里新增一个自定义在线仓库（index.json 地址）；名称可留空，默认取地址兜底。
  Future<void> _addCustomRepo() async {
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    final formKey = GlobalKey<FormState>();
    final submitted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('添加在线仓库')),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FormTextField(
                controller: nameCtrl,
                decoration: InputDecoration(
                  labelText: tr('名称（可选）'),
                  hintText: tr('例如：我的仓库'),
                ),
                autofocus: true,
              ),
              const SizedBox(height: 12),
              FormTextField(
                controller: urlCtrl,
                url: true,
                decoration: InputDecoration(
                  labelText: tr('index.json 地址'),
                  hintText: 'https://…/index.json',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(tr('取消')),
          ),
          TextButton(
            onPressed: () {
              if (formKey.currentState?.validate() ?? false) {
                Navigator.pop(dialog, true);
              }
            },
            child: Text(tr('添加')),
          ),
        ],
      ),
    );
    if (submitted != true || !mounted) return;

    final url = urlCtrl.text.trim();
    final uri = Uri.tryParse(url);
    final valid = uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
    if (!valid) {
      _show(tr('地址无效，请填写 http(s) 开头的完整链接'));
      return;
    }
    final known = [
      ..._indexRepos.values,
      for (final r in _customRepos) r.url,
    ];
    if (known.contains(url)) {
      _show(tr('该仓库已存在'));
      return;
    }
    var name = nameCtrl.text.trim();
    if (name.isEmpty) name = uri.host + (uri.path.isEmpty ? '' : uri.path);
    final repos = [..._customRepos, (name: name, url: url)];
    await _saveCustomRepos(repos);
    await _store.preferences.setString('moduleIndexUrl', url);
    if (mounted) setState(() {});
    await _loadIndex();
  }

  List<Widget> _diagnosticsSection() {
    return [
      ValueListenableBuilder<int>(
        valueListenable: LinkDiagnostics.brokenCount,
        builder: (context, broken, _) => SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.link_rounded,
              title: tr('链接诊断'),
              subtitle: broken > 0
                  ? tr('{0} 条链接已失效，点开看原因与可用镜像', [broken])
                  : tr('检测仓库、模块与影视接口链接，坏链自动试镜像与备用地址'),
              trailing: broken > 0
                  ? Badge(label: Text('$broken'))
                  : const Icon(Icons.chevron_right_rounded),
              onTap: () => openPage<void>(
                context,
                (_) => LinkDiagnosticsPage(
                  store: _store,
                  installed: _modules ?? const [],
                  index: _index?.entries ?? const [],
                ),
              ),
            ),
          ],
        ),
      ),
    ];
  }

  Widget _catalogTab({required bool bundled}) {
    final enabled = _canInstall;
    final installed = {for (final module in _modules ?? const []) module.id};
    final missing = _missingSources(_store, _repository);
    final warning = bundled ? '' : _index?.warning ?? '';
    final listed = [
      for (final entry in _index?.entries ?? const <ModuleIndexEntry>[])
        if (entry.bundled == bundled) entry,
    ];
    final installedVersions = {
      for (final module in _modules ?? const <SourceModule>[])
        module.id: module.version,
    };
    final loginHidden = listed.where((e) => e.loginRequired).length;
    final visible = _showLoginModules
        ? listed
        : listed.where((e) => !e.loginRequired).toList();
    final entries = [
      for (final entry in [...visible]
        ..sort(
          (a, b) => (missing.containsKey(a.id) ? 0 : 1).compareTo(
            missing.containsKey(b.id) ? 0 : 1,
          ),
        ))
        if (_moduleMatchesQuery(
          name: entry.name,
          id: entry.id,
          description: entry.description,
        ))
          entry,
    ];
    // 按内容细分分组：在线仓库与内置页都按这套类目归并展示。
    final byCategory = <String, List<ModuleIndexEntry>>{};
    for (final entry in entries) {
      byCategory.putIfAbsent(
        moduleCategoryOf(
          name: entry.name,
          description: entry.description,
          adult: entry.adult,
        ),
        () => [],
      ).add(entry);
    }
    final categoryCounts = <String, int>{
      for (final e in byCategory.entries) e.key: e.value.length,
    };
    return _list([
      CategoryFilterBar(
        selected: _categoryFilter,
        counts: categoryCounts,
        onSelect: (category) => setState(() => _categoryFilter = category),
      ),
      if (!bundled) ...[
        GroupCard(
          children: [
            SettingsTile(
              icon: Icons.storefront_rounded,
              title: tr('当前在线仓库'),
              subtitle: _indexUrl,
              enabled: enabled,
              onTap: enabled ? _switchIndexRepo : null,
              trailing: Text(tr('切换')),
            ),
          ],
        ),
        ..._diagnosticsSection(),
      ],
      if (loginHidden > 0)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.lock_outline_rounded,
              title: tr('显示需登录模块'),
              subtitle: _showLoginModules
                  ? tr('{0} 个需登录模块已显示，标注已下线、不可安装', [loginHidden])
                  : tr('{0} 个需登录模块已隐藏', [loginHidden]),
              onTap: () => _setShowLoginModules(!_showLoginModules),
              trailing: Switch(
                value: _showLoginModules,
                onChanged: _setShowLoginModules,
              ),
            ),
          ],
        ),
      if (warning.isNotEmpty) _Note(warning),
      // 批量安装/打包不带需登录模块：单卡标了不可安装，
      // 打开显示开关后也不能从批量入口绕过去装上。
      if (!bundled && entries.any((e) => !e.loginRequired))
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.download_rounded,
              title: tr('安装全部站源'),
              subtitle: tr('在线仓库共 {0} 个，已装 {1} 个', [
                entries.where((e) => !e.loginRequired).length,
                entries
                    .where((e) => !e.loginRequired && installed.contains(e.id))
                    .length,
              ]),
              enabled: enabled,
              onTap: enabled
                  ? () => _installAll([
                      for (final e in entries)
                        if (!e.loginRequired) e,
                    ])
                  : null,
            ),
            SettingsTile(
              icon: Icons.archive_rounded,
              title: tr('一键下载打包'),
              subtitle: tr('整仓 {0} 个模块打成一个整包落热加载目录，换机拷一个文件恢复', [
                entries.where((e) => !e.loginRequired).length,
              ]),
              enabled: enabled,
              onTap: enabled
                  ? () => _packRepo([
                      for (final e in entries)
                        if (!e.loginRequired) e,
                    ])
                  : null,
            ),
          ],
        ),
      if (_indexError ?? _error case final error?)
        _Note(error)
      else if (_index == null || _modules == null)
        const _Loading()
      else if (listed.isEmpty && warning.isEmpty)
        _Note(bundled ? tr('这个安装包没有内置站点。') : tr('仓库里还没有站点。'))
      else if (entries.isEmpty && listed.isNotEmpty)
        _Note(tr('这里的模块都需登录，已隐藏；打开上面的开关可查看。'))
      else
        for (final category in moduleCategories)
          if (_categoryFilter == null || category == _categoryFilter) ...[
          if ((byCategory[category] ?? const []).isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Text(
                tr('{0}（{1}）', [category, byCategory[category]!.length]),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          for (final entry in byCategory[category] ?? const [])
            _IndexCard(
              entry: entry,
              records: missing[entry.id],
              installedVersion: installedVersions[entry.id],
              onInstall: enabled ? () => _installIndexed(entry) : null,
              onDownload: enabled ? () => _download(entry) : null,
            ),
        ],
    ]);
  }

  /// 热加载：.zip 站源包扫描安装，本地文件/下载地址也在此。
  Widget _hotLoadTab() {
    final enabled = _canInstall;
    final files = _archives;
    final installed = {for (final module in _modules ?? const []) module.id};
    final directories = _directories;
    final installedCount = _modules?.length;
    return _list([
      _Note(
        tr(
          '这里只扫描下面这一个目录里的 .zip 模块包，进这个页签会自动扫描。Python/JS 爬虫放进同目录的 py、js 文件夹，在「模块 › 影视配置」点「本地资源」载入。已安装的站点在应用内部目录里，不会出现在这里。',
        ),
      ),
      GroupCard(
        children: [
          SettingsTile(
            icon: Icons.folder_open_rounded,
            title: tr('选择本地文件'),
            subtitle: tr('安装 .zip 站源包'),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
          SettingsTile(
            icon: Icons.link_rounded,
            title: tr('输入下载地址'),
            subtitle: tr('从地址下载 .zip 站源包安装'),
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
      if (Platform.isAndroid && _archiveAccess != 'path')
        GroupCard(
          children: [
            SettingsTile(
              icon: Icons.folder_open_rounded,
              title: tr('开启文件访问'),
              subtitle: _archiveAccess == 'unsupported'
                  ? tr('当前系统读不到外部放入的文件，请用「手动 - 选择本地文件」安装')
                  : tr('要读取自己放进下载目录的模块包，需要授予「所有文件访问」，仅用于这个目录'),
              enabled: _archiveAccess != 'unsupported',
              onTap: _archiveAccess == 'unsupported'
                  ? null
                  : _grantArchiveAccess,
            ),
          ],
        ),
      SettingsCard(
        children: [
          SettingsTile(
            icon: Icons.refresh_rounded,
            title: tr('扫描目录'),
            subtitle: _scanningArchives
                ? tr('正在读取…')
                : files == null
                ? tr('还没扫描')
                : tr('发现 {0} 个模块包', [files.length]),
            onTap: _scanningArchives ? null : _scanArchives,
          ),
          SettingsTile(
            icon: Icons.folder_open_rounded,
            title: Platform.isAndroid
                ? tr('默认扫描目录（点按复制完整路径）')
                : tr('热加载扫描目录（点按复制完整路径）'),
            // 只保留这一个地址，完整显示、整行点按即复制。
            subtitle:
                directories?.archivePath ??
                (Platform.isAndroid ? androidModuleArchivePath : tr('正在读取…')),
            onTap: directories == null && !Platform.isAndroid
                ? null
                : () => _copyPath(
                    directories?.archivePath ?? androidModuleArchivePath,
                  ),
          ),
        ],
      ),
      if (_archiveError case final error?) _Note(error),
      if (files != null && files.isEmpty)
        _Note(
          installedCount == null || installedCount == 0
              ? tr('扫描目录里还没有 .zip 模块包。')
              : tr('扫描目录里还没有 .zip 模块包。已安装的 {0} 个站点在应用内部目录，不在这里，所以扫不到。', [
                  installedCount,
                ]),
        )
      else if (files != null) ...[
        _archiveToolbar(files, enabled),
        SettingsCard(
          children: [
            for (final file in files)
              SettingsTile(
                title: file.name,
                subtitle: [
                  file.sizeLabel,
                  if (file.modifiedLabel.isNotEmpty) file.modifiedLabel,
                  if (installed.contains(_archiveId(file))) tr('已安装，会覆盖更新'),
                ].join(' · '),
                enabled: enabled,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.system_update_alt_rounded),
                      tooltip: tr('安装'),
                      onPressed: enabled ? () => _installArchive(file) : null,
                    ),
                    Checkbox(
                      value: _archiveSelected.contains(file.location),
                      onChanged: enabled
                          ? (value) => setState(() {
                              if (value == true) {
                                _archiveSelected.add(file.location);
                              } else {
                                _archiveSelected.remove(file.location);
                              }
                            })
                          : null,
                    ),
                  ],
                ),
                onTap: enabled
                    ? () => setState(() {
                        if (!_archiveSelected.remove(file.location)) {
                          _archiveSelected.add(file.location);
                        }
                      })
                    : null,
              ),
          ],
        ),
      ],
    ]);
  }

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
    _show(tr('路径已复制：{0}', [path]));
  }

  List<ModuleArchiveFile> _selectedArchives(List<ModuleArchiveFile> files) => [
    for (final file in files)
      if (_archiveSelected.contains(file.location)) file,
  ];

  Widget _archiveToolbar(List<ModuleArchiveFile> files, bool enabled) {
    final selected = _selectedArchives(files);
    final allSelected = files.isNotEmpty && selected.length == files.length;
    Widget button(IconData icon, String label, VoidCallback? onPressed) =>
        FocusRing(
          radius: 20,
          child: OutlinedButton.icon(
            onPressed: onPressed,
            icon: Icon(icon, size: 18),
            label: Text(label),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        spacing: 9,
        runSpacing: 9,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          button(
            allSelected ? Icons.deselect_rounded : Icons.select_all_rounded,
            allSelected ? tr('取消全选') : tr('全选'),
            enabled
                ? () => setState(() {
                    if (allSelected) {
                      _archiveSelected.clear();
                    } else {
                      _archiveSelected.addAll(files.map((f) => f.location));
                    }
                  })
                : null,
          ),
          Text(tr('已选 {0} 个', [selected.length])),
          button(
            Icons.system_update_alt_rounded,
            tr('安装所选'),
            enabled && selected.isNotEmpty
                ? () => _installArchives(selected)
                : null,
          ),
          button(
            Icons.delete_outline_rounded,
            tr('删除所选'),
            enabled && selected.isNotEmpty
                ? () => _deleteArchives(selected)
                : null,
          ),
        ],
      ),
    );
  }

  Future<void> _deleteArchives(List<ModuleArchiveFile> files) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('删除这 {0} 个模块包？', [files.length])),
        content: Text(
          tr('只删除目录里的 .zip 文件，已安装的模块不受影响。\n{0}', [
            files.map((file) => file.name).join('\n'),
          ]),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    await _run(() async {
      var deleted = 0;
      final failures = <String>[];
      for (final file in files) {
        try {
          await deleteModuleArchive(file);
          deleted++;
          _archiveSelected.remove(file.location);
        } catch (failure) {
          failures.add(tr('{0}：{1}', [file.name, failure]));
        }
      }
      _show(
        [
          tr('已删除 {0} 个模块包', [deleted]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
        ].join(tr('，')),
      );
      await _scanArchives();
    });
  }

  String _archiveId(ModuleArchiveFile file) {
    final base = file.name.toLowerCase().endsWith('.zip')
        ? file.name.substring(0, file.name.length - 4)
        : file.name;
    final dash = base.lastIndexOf('-');
    return dash > 0 ? base.substring(0, dash) : base;
  }

  Future<void> _installArchive(ModuleArchiveFile file) => _run(() async {
    if (!await _authModuleAction()) return;
    final bytes = await readModuleArchiveBytes(file);
    if (parseModuleBundle(bytes) != null) {
      final count = await installModuleArchiveBytes(
        _repository,
        _store,
        bytes,
        name: file.name,
      );
      _show(tr('已安装 {0} 个模块', [count]));
      await _scanArchives();
      return;
    }
    final module = await _prepareArchive(file);
    await _install(module);
  });

  Future<SourceModule> _prepareArchive(ModuleArchiveFile file) async {
    final bytes = await readModuleArchiveBytes(file);
    if (bytes.length > 8 * 1024 * 1024) {
      throw AppFailure(tr('模块包超过 8MB，已跳过'));
    }
    final temp = File(
      path_lib.join(
        (await getApplicationCacheDirectory()).path,
        'hotload-${file.name}',
      ),
    );
    await temp.writeAsBytes(bytes, flush: true);
    try {
      return await _repository.prepareModule(file: temp.path);
    } finally {
      try {
        await temp.delete();
      } catch (_) {}
    }
  }

  Future<void> _installArchives(List<ModuleArchiveFile> files) async {
    if (!await _authModuleAction()) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('安装这 {0} 个模块包？', [files.length])),
        content: Text(tr('会逐个校验并安装，同名模块被覆盖；装完自动启用。')),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('安装')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(() async {
      var succeeded = 0;
      final failures = <String>[];
      final notices = <String>[];
      for (final file in files) {
        if (_store.locked || _store.profileEpoch != epoch) break;
        try {
          final bytes = await readModuleArchiveBytes(file);
          if (parseModuleBundle(bytes) != null) {
            succeeded += await installModuleArchiveBytes(
              _repository,
              _store,
              bytes,
              name: file.name,
              canContinue: () => !_store.locked && _store.profileEpoch == epoch,
            );
            continue;
          }
          final warning = await applyModuleInstall(
            _repository,
            _store,
            await _prepareArchive(file),
          );
          succeeded++;
          if (warning != null) notices.add(warning);
        } catch (failure) {
          failures.add(tr('{0}：{1}', [file.name, failure]));
        }
      }
      _show(
        [
          tr('已安装 {0} 个模块', [succeeded]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
          ...notices,
        ].join(tr('，')),
      );
      await _scanArchives();
    });
  }

  Widget _compareButton() => BarButton(
    icon: Icons.compare_arrows_rounded,
    tooltip: tr('对比在线与本地'),
    onPressed: _busy ? null : _compare,
  );

  // 热加载页签内已有「扫描目录」行（同为重新扫描），顶部只给在线仓库刷新。
  Widget? _refreshButton() => switch (_tabs.index) {
    2 => BarButton(
      icon: Icons.refresh_rounded,
      tooltip: tr('刷新'),
      onPressed: _index == null && _indexError == null ? null : _loadIndex,
    ),
    _ => null,
  };

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w500,
      ),
      tabs: [for (final label in _tabLabels) Tab(text: label)],
    ),
  );

  Widget _body() => Column(
    children: [
      if (_busy) const LinearProgressIndicator(),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: FormTextField(
          controller: _searchController,
          onChanged: (text) => setState(() => _searchQuery = text),
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search_rounded, size: 20),
            hintText: tr('搜尋模組名稱或標識'),
            isDense: true,
          ),
        ),
      ),
      Expanded(
        child: TabBarView(
          controller: _tabs,
          children: [
            _runtimeTab(),
            _installedTab(),
            _catalogTab(bundled: false),
            _catalogTab(bundled: true),
            _hotLoadTab(),
            VodConfigPage(store: _store, embedded: true),
          ],
        ),
      ),
    ],
  );

  Widget _content() => switch (_tabs.index) {
    0 => _runtimeTab(),
    1 => _installedTab(),
    2 => _catalogTab(bundled: false),
    3 => _catalogTab(bundled: true),
    4 => _hotLoadTab(),
    _ => VodConfigPage(store: _store, embedded: true),
  };

  void _select(int index) => _tabs.index = index;

  FocusNode? _detailTarget({required bool resume}) {
    final last = _detailScope.focusedChild;
    if (resume && last != null && last.canRequestFocus) return last;
    final first = FocusTraversalGroup.of(
      context,
    ).findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope ? null : first;
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    final target = _detailTarget(resume: true);
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target);
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    if (focus != null && focus.focusInDirection(TraversalDirection.left)) {
      return KeyEventResult.handled;
    }
    revealFocus(_groupFocus[_tabs.index]);
    return KeyEventResult.handled;
  }

  Widget _groupList() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(televisionInset, 27, 12, 0),
        child: SizedBox(
          height: 48,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                tr('模块'),
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
        ),
      ),
      Expanded(
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(televisionInset, 4, 16, 27),
            children: [
              for (final (index, label) in _tabLabels.indexed)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: SettingsGroupItem(
                    label: label,
                    selected: index == _tabs.index,
                    focusNode: _groupFocus[index],
                    autofocus: index == _tabs.index,
                    onTap: () => _select(index),
                    onFocus: () => _select(index),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _detail() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 27, televisionInset, 0),
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    _tabLabels[_tabs.index],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              _compareButton(),
              ?_refreshButton(),
            ],
          ),
        ),
      ),
      if (_busy) const LinearProgressIndicator(),
      Expanded(
        child: KeyedSubtree(key: ValueKey(_tabs.index), child: _content()),
      ),
    ],
  );

  Widget _television() => PopScope(
    canPop: !_detailFocused,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) revealFocus(_groupFocus[_tabs.index]);
    },
    child: Scaffold(
      body: SafeArea(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 280,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, event) => _onGroupsKey(event),
                child: FocusScope(node: _groupsScope, child: _groupList()),
              ),
            ),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) =>
                    setState(() => _detailFocused = focused),
                onKeyEvent: (_, event) => _onDetailKey(event),
                child: FocusScope(node: _detailScope, child: _detail()),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _store,
    builder: (context, _) => AppScope.of(context).television
        ? _television()
        : Scaffold(
            appBar: AppBar(
              title: Text(tr('模块')),
              actions: [
                _compareButton(),
                ?_refreshButton(),
                const SizedBox(width: 8),
              ],
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: _tabBar(),
              ),
            ),
            body: _body(),
          ),
  );
}

enum _RuntimeStatus { bundled, notOnPlatform, missing }

class _RuntimeInfo {
  const _RuntimeInfo({
    required this.name,
    required this.icon,
    required this.color,
    required this.purpose,
    required this.status,
    this.sites,
  });
  final String name;
  final IconData icon;
  final Color color;
  final String purpose;
  final _RuntimeStatus status;

  /// 当前有多少已装站点在用这个引擎；与站点无关的引擎为 null。
  final int? sites;
}

/// 模块窄行：一行一条——左侧图标、名称（+一行小字状态），
/// 右侧状态/操作。版本、标识、完整描述在点开的详情里，不占行高。
class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.name,
    required this.adult,
    required this.icon,
    required this.iconColor,
    this.subtitle,
    this.subtitleColor,
    this.subtitle2,
    this.trailing,
    this.leading,
    this.actions = const [],
  });
  final String name;
  final bool adult;
  final IconData icon;
  final Color iconColor;
  final String? subtitle;
  final Color? subtitleColor;
  final String? subtitle2;
  final Widget? trailing;

  /// 左侧附加控件（批量选择时的勾选框），排在图标之前。
  final Widget? leading;

  /// 右侧紧凑操作（图标按钮等），排在状态控件之前。
  final List<Widget> actions;

  void _reveal(BuildContext context) {
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final television = AppScope.of(context).television;
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      child: Row(
        children: [
          ?leading,
          SettingsIconBadge(icon: icon, color: iconColor),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                DefaultTextStyle.merge(
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                  child: _ModuleTitle(name, adult: adult),
                ),
                if (subtitle case final subtitle? when subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color:
                          subtitleColor ?? theme.colorScheme.onSurfaceVariant,
                      height: 1.3,
                    ),
                  ),
                if (subtitle2 case final subtitle2? when subtitle2.isNotEmpty)
                  Text(
                    subtitle2,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.3,
                    ),
                  ),
              ],
            ),
          ),
          ...actions,
          ?trailing,
        ],
      ),
    );
    final content = row;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(children: [content]),
    );
  }
}

/// 按运行时给模块行配图标/色，与运行时页签同一口径。
(IconData, Color) _moduleIcon(String runtime, String name) => switch (runtime) {
  'catvod-python' => (Icons.terminal_rounded, const Color(0xFF0A84FF)),
  'catvod-js' => (Icons.javascript_rounded, const Color(0xFFFFD60A)),
  _ => (settingsIconFor(name), settingsIconColor(name)),
};


ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      backgroundColor: primary ? colors.primaryContainer : null,
      foregroundColor: primary ? colors.onPrimaryContainer : null,
    );

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
    this.onDownload,
    this.installedVersion,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final String? installedVersion;
  final VoidCallback? onInstall;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (icon, iconColor) = _moduleIcon('', entry.name);
    final locked = entry.loginRequired;
    final metaLine = [
      if (entry.version.isNotEmpty) tr('版本：{0}', [entry.version]),
      tr('标识：{0}', [entry.id]),
    ].join(' · ');
    return _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      icon: icon,
      iconColor: iconColor,
      subtitle: locked
          ? tr('需登录 · 已下线')
          : records != null
          ? tr('待恢复：{0}', [records])
          : metaLine,
      subtitle2: locked || records != null ? '' : entry.description,
      subtitleColor: locked
          ? colors.error
          : records != null
          ? colors.primary
          : null,
      trailing: FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(colors, primary: true),
          onPressed: entry.loginRequired ? null : onInstall,
          icon: const Icon(Icons.download_rounded),
          label: Text(
            entry.loginRequired
                ? tr('需登录')
                : installedVersion == null
                ? tr('安装')
                : isNewerModuleVersion(entry.version, installedVersion!)
                ? tr('更新')
                : tr('重装'),
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: IconButton.outlined(
            visualDensity: VisualDensity.compact,
            tooltip: tr('下载到本地'),
            onPressed: entry.loginRequired ? null : onDownload,
            icon: const Icon(Icons.save_alt_rounded, size: 18),
          ),
        ),
      ],
    );
  }
}

class _ModuleTitle extends StatelessWidget {
  const _ModuleTitle(this.text, {required this.adult});
  final String text;
  final bool adult;

  @override
  Widget build(BuildContext context) {
    if (!adult) {
      return Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.errorContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            tr('限制级'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

List<(String, String, int, bool, bool)> _moduleFacts(
  SourceModule module, {
  required bool install,
}) {
  final version = module.version.isEmpty ? tr('未标注') : module.version;
  final dynamicHosts = module.dynamicHosts;
  return [
    (
      tr('版本'),
      install && module.installed
          ? '${module.previous.isEmpty ? tr('未标注') : module.previous} → $version'
          : version,
      1,
      false,
      false,
    ),
    (tr('标识'), module.id, 1, false, false),
    (tr('内容分级'), module.adult ? tr('限制级') : tr('非限制级'), 1, false, false),
    (
      tr('可访问的域名'),
      module.hosts.isEmpty ? tr('无') : module.hosts.join('\n'),
      1,
      false,
      true,
    ),
    if (dynamicHosts != null)
      (
        tr('动态域名'),
        describeDynamicHostPolicy(module),
        3,
        isDynamicHostWarning(module),
        false,
      ),
    if (!install && dynamicHosts != null)
      (
        tr('当前动态域名'),
        dynamicHosts.active.isEmpty
            ? tr('尚未获取')
            : dynamicHosts.active.join('\n'),
        1,
        false,
        true,
      ),
    (
      tr('提供的功能'),
      [
        tr('目录、详情和播放'),
        for (final name in module.capabilities)
          moduleCapabilityNames[name] ?? name,
      ].join(tr('、')),
      2,
      false,
      false,
    ),
  ];
}

class _ModuleFact extends StatelessWidget {
  const _ModuleFact(this.title, this.body, {this.warning = false});
  final String title;
  final String body;
  final bool warning;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        Text(
          body,
          style: warning
              ? TextStyle(color: Theme.of(context).colorScheme.error)
              : null,
        ),
      ],
    ),
  );
}

class _ModuleDetails extends StatelessWidget {
  const _ModuleDetails({required this.module, required this.install});
  final SourceModule module;
  final bool install;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final theme = Theme.of(context);
    final label = theme.textTheme.labelLarge;
    final facts = _moduleFacts(module, install: install);
    final content = SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: television ? 4 : 0,
        children: [
          if (install && module.bundled)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                tr('这是内置站源的新版本：安装会替换内置版本，卸载后会恢复随包内置的那一份。'),
                style: TextStyle(color: theme.colorScheme.primary),
              ),
            ),
          if (module.isCatvod)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                module.isAndroidSpider
                    ? tr('这是 FongMi Python 爬虫（内置引擎）：第三方代码可访问网络与本机文件，仅装信任来源。')
                    : tr('这是 FongMi JS 爬虫：它可访问任意公网网站（内网与本地地址已禁止），请只安装你信任的来源。'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          if (module.description.isNotEmpty)
            television
                ? _FoldedText(module.description, maxLines: 3)
                : Text(module.description),
          if (television)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Table(
                columnWidths: const {0: IntrinsicColumnWidth()},
                defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  for (final (title, body, lines, warning, list) in facts)
                    TableRow(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 24, bottom: 12),
                          child: Text(title, style: label),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: DefaultTextStyle.merge(
                            style: warning
                                ? TextStyle(color: theme.colorScheme.error)
                                : null,
                            child: _FoldedText(
                              body,
                              maxLines: lines,
                              list: list && body.contains('\n'),
                            ),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            )
          else
            for (final (title, body, _, warning, _) in facts)
              _ModuleFact(title, body, warning: warning),
        ],
      ),
    );
    return television ? SizedBox(width: 600, child: content) : content;
  }
}

class _FoldedText extends StatelessWidget {
  const _FoldedText(this.text, {required this.maxLines, this.list = false});
  final String text;
  final int maxLines;
  final bool list;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final items = list ? text.split('\n') : [text];
      final shown = items.first;
      final suffix = items.length > 1 ? ' +${items.length - 1}' : null;
      final painter = TextPainter(
        text: TextSpan(text: shown, style: DefaultTextStyle.of(context).style),
        maxLines: maxLines,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: constraints.maxWidth);
      final folded = suffix != null || painter.didExceedMaxLines;
      painter.dispose();
      final label = Text(
        shown,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      );
      final content = suffix == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: label),
                Text(suffix),
              ],
            );
      if (!folded) return content;
      return FocusRing(
        radius: 8,
        scale: 1,
        child: InkWell(
          focusColor: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          onTap: () => showDialog<void>(
            context: context,
            builder: (_) => _FullTextDialog(text),
          ),
          child: content,
        ),
      );
    },
  );
}

class _FullTextDialog extends StatefulWidget {
  const _FullTextDialog(this.text);
  final String text;

  @override
  State<_FullTextDialog> createState() => _FullTextDialogState();
}

class _FullTextDialogState extends State<_FullTextDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: SizedBox(
      width: 600,
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) => _onKey(event),
        child: SingleChildScrollView(
          controller: _scroll,
          child: Text(widget.text),
        ),
      ),
    ),
  );
}

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({required this.module, required this.install});
  final SourceModule module;
  final bool install;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      !install
          ? module.name
          : module.installed
          ? tr('更新 {0}？', [module.name])
          : tr('安装 {0}？', [module.name]),
    ),
    content: _ModuleDetails(module: module, install: install),
    actions: [
      if (install) ...[
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(module.installed ? tr('更新') : tr('安装')),
          ),
        ),
      ] else ...[
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    ],
  );
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog();

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('从地址安装')),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      url: true,
      decoration: const InputDecoration(hintText: 'https://…/module.zip'),
      onSubmitted: (_) => _submit(),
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
        child: FilledButton(onPressed: _submit, child: Text(tr('下一步'))),
      ),
    ],
  );
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.all(24),
    child: Center(child: CircularProgressIndicator()),
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        height: 1.6,
      ),
    ),
  );
}

class _CompareSelection {
  const _CompareSelection({this.install = const [], this.download = const []});
  final List<ModuleIndexEntry> install;
  final List<ModuleIndexEntry> download;
}

/// 对比结果对话框：逐项勾选，默认只勾「本地没有」的模块，
/// 已安装的默认不勾，做到差异化安装。
class _CompareDialog extends StatefulWidget {
  const _CompareDialog({
    required this.onlineCount,
    required this.localCount,
    required this.sameCount,
    required this.warning,
    required this.added,
    required this.onlineAhead,
    required this.conflicts,
    required this.localAhead,
    required this.removed,
    required this.localDigests,
    this.installedPath = '',
  });
  final int onlineCount;
  final int localCount;
  final int sameCount;
  final String warning;
  final List<ModuleIndexEntry> added;
  final List<({SourceModule local, ModuleIndexEntry online})> onlineAhead;
  final List<({SourceModule local, ModuleIndexEntry online})> conflicts;
  final List<({SourceModule local, ModuleIndexEntry online})> localAhead;
  final List<SourceModule> removed;
  final Map<String, String> localDigests;

  /// 已安装模块的应用内部目录，只用于界面说明（不是热加载扫描目录）。
  final String installedPath;

  @override
  State<_CompareDialog> createState() => _CompareDialogState();
}

class _CompareDialogState extends State<_CompareDialog> {
  final _selectedOnline = <String>{};

  @override
  void initState() {
    super.initState();
    // 默认全部不勾，由用户自己逐条打钩；需要批量时再用「只勾未安装」。
  }

  List<ModuleIndexEntry> _online(
    List<({SourceModule local, ModuleIndexEntry online})> pairs,
  ) => [
    for (final pair in pairs)
      if (_selectedOnline.contains(pair.online.id)) pair.online,
  ];

  List<ModuleIndexEntry> get _installEntries => [
    for (final entry in widget.added)
      if (_selectedOnline.contains(entry.id)) entry,
    ..._online(widget.onlineAhead),
    ..._online(widget.conflicts),
  ];

  List<ModuleIndexEntry> get _downloadEntries => _installEntries;

  void _toggle(String key, bool value) => setState(() {
    final id = key.substring(7);
    value ? _selectedOnline.add(id) : _selectedOnline.remove(id);
  });

  bool _on(String key) => _selectedOnline.contains(key.substring(7));

  void _selectAllMissing() => setState(() {
    _selectedOnline
      ..clear()
      ..addAll([for (final entry in widget.added) entry.id]);
  });

  void _clear() => setState(_selectedOnline.clear);

  Widget _row({
    required String key,
    required String title,
    String? subtitle,
    bool danger = false,
  }) => CheckboxListTile(
    value: _on(key),
    onChanged: (value) => _toggle(key, value ?? false),
    dense: true,
    controlAffinity: ListTileControlAffinity.leading,
    contentPadding: EdgeInsets.zero,
    title: Text(title, style: const TextStyle(fontSize: 14)),
    subtitle: subtitle == null
        ? null
        : Text(
            subtitle,
            style: TextStyle(
              fontSize: 12,
              color: danger ? Theme.of(context).colorScheme.error : null,
            ),
          ),
  );

  Widget _group(String title, Widget child) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        child,
      ],
    ),
  );

  Widget _info(String text) => Padding(
    padding: const EdgeInsets.only(top: 2),
    child: Text(text, style: Theme.of(context).textTheme.bodySmall),
  );

  @override
  Widget build(BuildContext context) {
    final installCount = _installEntries.length;
    final downloadCount = _downloadEntries.length;
    return AlertDialog(
      title: Text(tr('在线与本地模块对比')),
      content: SizedBox(
        width: 520,
        height: MediaQuery.sizeOf(context).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('在线 {0} 个，已安装 {1} 个，版本一致 {2} 个', [
                widget.onlineCount,
                widget.localCount,
                widget.sameCount,
              ]),
            ),
            if (widget.warning.isNotEmpty)
              Text(
                widget.warning,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            Text(
              tr('默认全部不勾，自行勾选要安装/下载的模块；冲突和「在线已移除」不会自动处理，勾选后才写盘。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Text(
              widget.installedPath.isEmpty
                  ? tr('已安装站点在应用内部目录里，不是 .zip 包，热加载页签扫不到它们。')
                  : tr('已安装站点在应用内部目录 {0} 里，不是 .zip 包，热加载页签扫不到它们。', [
                      widget.installedPath,
                    ]),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Row(
              children: [
                TextButton(
                  onPressed: _selectAllMissing,
                  child: Text(tr('只勾未安装')),
                ),
                TextButton(onPressed: _clear, child: Text(tr('全部取消'))),
                const Spacer(),
                Text(tr('已选 {0} 项', [installCount])),
              ],
            ),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _group(
                      tr('在线新增（还没安装）'),
                      widget.added.isEmpty
                          ? _info(tr('没有新增模块'))
                          : Column(
                              children: [
                                for (final entry in widget.added)
                                  _row(
                                    key: 'online:${entry.id}',
                                    title:
                                        '${entry.name} · ${entry.version} · ${entry.id}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('在线更新（在线版本更高）'),
                      widget.onlineAhead.isEmpty
                          ? _info(tr('没有可更新的模块'))
                          : Column(
                              children: [
                                for (final pair in widget.onlineAhead)
                                  _row(
                                    key: 'online:${pair.online.id}',
                                    title:
                                        '${pair.local.name} · 已安装 ${pair.local.version} → 在线 ${pair.online.version}',
                                    subtitle: tr('勾选后会用在线版本覆盖已安装的'),
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('冲突（同版本但内容不同）'),
                      widget.conflicts.isEmpty
                          ? _info(tr('没有冲突'))
                          : Column(
                              children: [
                                for (final pair in widget.conflicts)
                                  _row(
                                    key: 'online:${pair.online.id}',
                                    title:
                                        '${pair.local.name} · ${pair.local.version}',
                                    subtitle:
                                        tr('已安装 {0} / 在线 {1}，勾选会覆盖已安装的改动', [
                                          widget.localDigests[pair.local.id]
                                                  ?.substring(0, 8) ??
                                              tr('未知'),
                                          pair.online.codeHash.substring(0, 8),
                                        ]),
                                    danger: true,
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('已安装更新（已安装版本更高）'),
                      widget.localAhead.isEmpty
                          ? _info(tr('没有本地更新的模块'))
                          : Column(
                              children: [
                                for (final pair in widget.localAhead)
                                  _info(
                                    '${pair.local.name} · 已安装 ${pair.local.version} 高于在线 ${pair.online.version}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('在线已移除（已安装保留）'),
                      widget.removed.isEmpty
                          ? _info(tr('在线仓库里的模块都在'))
                          : Column(
                              children: [
                                for (final module in widget.removed)
                                  _info(
                                    '${module.name} · ${module.version} · ${module.id}',
                                  ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: downloadCount == 0
                ? null
                : () => Navigator.pop(
                    context,
                    _CompareSelection(download: _downloadEntries),
                  ),
            child: Text(tr('下载选中（{0}）', [downloadCount])),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: installCount == 0
                ? null
                : () => Navigator.pop(
                    context,
                    _CompareSelection(install: _installEntries),
                  ),
            child: Text(tr('安装选中（{0}）', [installCount])),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    );
  }
}
