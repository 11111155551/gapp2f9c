import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../lan_module_server.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../restricted_mode.dart';
import '../../source_account.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import 'lan_transfer_dialog.dart';
import 'module_install.dart';
import '../settings/source_account_view.dart';
import '../widgets/app_switch.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/notice_bar.dart';
import '../widgets/page_header.dart';
import '../theme/app_theme.dart';
import '../sections/section_switcher.dart';

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

// 只有仓库版本号严格高于已装版本才显示更新；相同或更低不显示，
// 已装模块仍留在在线仓库里显示，不用卸载。
ModuleIndexEntry? _updateFor(SourceModule module, ModuleIndexEntry? entry) =>
    entry != null &&
        module.error.isEmpty &&
        isNewerModuleVersion(entry.version, module.version)
    ? entry
    : null;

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

List<SourceModule> _arranged(List<SourceModule> modules, List<String> order) {
  final byId = {for (final module in modules) module.id: module};
  return [for (final id in order) ?byId.remove(id), ...byId.values];
}

List<String> get _tabLabels => [tr('已安装'), tr('在线仓库'), tr('内置'), tr('手动')];

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: _tabLabels.length, vsync: this)
    ..addListener(_tabChanged);
  // 已装模块列表进程内缓存：来回进出模块页直接复用，
  // 不再每次进入都调核心重拉+整页重建（进出卡顿主因）。
  static List<SourceModule>? _cachedModules;
  List<SourceModule>? _modules = _cachedModules;
  List<String>? _moving;
  String? _error;
  // 在线仓库索引缓存（原仓库+Mnyyds 共存）：首次进页面自动加载显示
  // 有哪些模块（不空白），之后进页面直接显示上次缓存的列表，
  // 点刷新才实时拉两边最新、只查有没有模块更新。
  static const _indexCacheKey = 'moduleIndexCacheV1';
  static ModuleStore? _cachedIndex;
  ModuleStore? _index = _cachedIndex;
  String? _indexError;
  bool _indexLoading = false;
  bool _bundledLoading = false;
  String? _bundledError;
  bool _modulesLoading = false;
  bool _busy = false;
  bool _selectingRepo = false;
  final _selectedRepo = <String>{};
  String _busyLabel = '';
  var _revision = 0;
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

  void _restrictedChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    restrictedEnabled.addListener(_restrictedChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refresh();
      _restoreIndex();
      // 缓存已有内置条目就不再种子合并/联网拉清单；
      // 此前每次进入都 bundledIndex+写缓存+重建，且与
      // _loadBundledIfMissing 竞态导致反复联网拉清单。
      if (!(_index?.entries.any((e) => e.bundled) ?? false)) {
        _seedBundled().then((_) {
          if (mounted && !(_index?.entries.any((e) => e.bundled) ?? false)) {
            _loadBundledIfMissing();
          }
        });
      }
    });
  }

  @override
  void dispose() {
    restrictedEnabled.removeListener(_restrictedChanged);
    _tabs.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    super.dispose();
  }

  void _tabChanged() {
    if (_tabs.indexIsChanging) return;
    setState(() {});
    // 点进在线仓库/内置就当场补加载：初始加载若因缓存缺条目或
    // 在线拉取失败没出内容，切到页签立刻补上，不用手动刷新。
    if ((_tabs.index == 1 || _tabs.index == 2) &&
        _index == null &&
        !_indexLoading) {
      _restoreIndex();
    }
    if (_tabs.index == 2 && !(_index?.entries.any((e) => e.bundled) ?? false)) {
      _seedBundled();
    }
  }

  // 内置模块清单在安装包里，本地直读不联网：进页面立刻合并进
  // 索引显示，缓存里缺内置条目、在线索引拉失败都不再让内置区
  // 空白。已有更新的内置条目（右上角刷新拉的上游版）不降级。
  Future<void> _seedBundled() async {
    try {
      final seeded = await _repository.bundledIndex();
      if (!mounted || seeded.isEmpty) return;
      final existing = _index?.entries ?? const <ModuleIndexEntry>[];
      final keep = <ModuleIndexEntry>[];
      final seededIds = <String>{};
      for (final entry in seeded) {
        final id = canonicalModuleId(entry.id);
        seededIds.add(id);
        final current = existing
            .where((e) => e.bundled && canonicalModuleId(e.id) == id)
            .firstOrNull;
        keep.add(
          current != null &&
                  isNewerModuleVersion(current.version, entry.version)
              ? current
              : entry,
        );
      }
      final entries = [
        for (final e in existing)
          if (!(e.bundled && seededIds.contains(canonicalModuleId(e.id)))) e,
        ...keep,
      ];
      final index = ModuleStore(entries, warning: _index?.warning ?? '');
      _cachedIndex = index;
      _store.preferences.setString(
        _indexCacheKey,
        jsonEncode([for (final e in entries) e.toJson()]),
      );
      if (mounted) setState(() => _index = index);
    } catch (_) {
      // 本地直读失败不打扰：在线索引/手动刷新仍可补上。
    }
  }

  // 内置区条目来源：安装包未内嵌模块时，清单只能实时拉上游
  // （红果 Triner/hg_module）。以前只有右上角手动刷新才拉，
  // 缓存里又没有内置条目，进内置区就是空白。改为进模块页/
  // 切到内置页签时缺条目就自动拉清单合并显示（只拉清单，
  // 不自动安装、不弹提示；手动刷新保留查更新+安装流程）。
  Future<void> _loadBundledIfMissing() async {
    if (_bundledLoading) return;
    if (_index?.entries.any((e) => e.bundled) ?? false) return;
    _bundledLoading = true;
    try {
      final fetched = await fetchBundledEntries();
      if (!mounted) return;
      final fetchedIds = {for (final e in fetched) e.id};
      final entries = [
        for (final e in _index?.entries ?? const <ModuleIndexEntry>[])
          if (!(e.bundled &&
              (fetchedIds.contains(e.id) ||
                  e.id == 'hanime1' ||
                  e.id == 'mh18')))
            e,
        ...fetched,
      ];
      final index = ModuleStore(entries, warning: _index?.warning ?? '');
      _cachedIndex = index;
      _store.preferences.setString(
        _indexCacheKey,
        jsonEncode([for (final e in entries) e.toJson()]),
      );
      setState(() {
        _index = index;
        _bundledError = null;
      });
    } catch (failure) {
      if (mounted) {
        setState(() => _bundledError = tr('内置模块清单加载失败：{0}', [failure]));
      }
    } finally {
      _bundledLoading = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _refresh({bool force = false}) async {
    if (_modulesLoading) return;
    if (!force && _cachedModules != null) return;
    _modulesLoading = true;
    try {
      final modules = await _repository.modules();
      _cachedModules = modules;
      if (mounted) {
        setState(() {
          _modules = modules;
          _error = null;
          _revision++;
        });
      }
    } catch (failure) {
      if (mounted && _modules == null) setState(() => _error = '$failure');
    } finally {
      _modulesLoading = false;
    }
  }

  // 首次进页面就要显示模块：先读上次存下的列表直接显示（冷启动也不空白），
  // 从没存过才自动加载一次；之后不再自动请求，点刷新才查更新。
  void _restoreIndex() {
    if (_index != null) return;
    try {
      final raw = _store.preferences.getString(_indexCacheKey);
      if (raw != null) {
        final entries = [
          for (final row in jsonDecode(raw) as List)
            ModuleIndexEntry.fromJson(Map<String, dynamic>.from(row as Map)),
        ];
        if (entries.isNotEmpty) {
          _cachedIndex = ModuleStore(entries);
          if (mounted) setState(() => _index = _cachedIndex);
          return;
        }
      }
    } catch (_) {
      // 缓存坏了就当首次，重新加载。
    }
    _loadIndex();
  }

  Future<void> _loadIndex() async {
    if (_indexLoading) return;
    _indexLoading = true;
    if (mounted) setState(() {});
    try {
      // 原仓库和我的仓库共存：两边同时实时拉，一边失败另一边照常显示。
      final results = await Future.wait<Object?>([
        _repository.moduleIndex().then<Object?>((v) => v, onError: (e) => e),
        fetchMnyydsModuleIndex().then<Object?>((v) => v, onError: (e) => e),
      ]);
      final warnings = <String>[];
      final entries = <ModuleIndexEntry>[];
      if (results[0] case final ModuleStore store) {
        entries.addAll(store.entries);
        if (store.warning.isNotEmpty) warnings.add(store.warning);
      } else {
        warnings.add(tr('原仓库刷新失败：{0}', [results[0]]));
      }
      if (results[1] case final List<ModuleIndexEntry> mine) {
        entries.addAll(mine);
      } else {
        warnings.add(tr('我的仓库刷新失败：{0}', [results[1]]));
      }
      if (entries.isEmpty && warnings.isNotEmpty) {
        throw Exception(warnings.join(tr('；')));
      }
      // 在线刷新不冲掉已有内置条目：拉回的集合里没有的内置条目
      // 原样保留并一起存缓存，免得下次进内置区又空白。
      final fetchedIds = {for (final e in entries) canonicalModuleId(e.id)};
      entries.addAll([
        for (final e in _index?.entries ?? const <ModuleIndexEntry>[])
          if (e.bundled && !fetchedIds.contains(canonicalModuleId(e.id))) e,
      ]);
      final index = ModuleStore(entries, warning: warnings.join(tr('；')));
      _cachedIndex = index;
      // 存下列表，下次进页面直接显示，不空白；刷新只负责查更新。
      _store.preferences.setString(
        _indexCacheKey,
        jsonEncode([for (final entry in entries) entry.toJson()]),
      );
      if (mounted) {
        setState(() {
          _index = index;
          _indexError = null;
        });
      }
    } catch (failure) {
      // 有旧列表就继续显示旧的，不因一次刷新失败变空白/报错页。
      if (mounted && _index == null) {
        setState(() => _indexError = '$failure');
      }
    } finally {
      _indexLoading = false;
      if (mounted) setState(() {});
    }
  }

  void _show(String message, {NoticeKind kind = NoticeKind.info}) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(noticeBar(message, kind: kind));
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (failure) {
      _show('$failure', kind: NoticeKind.error);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
      await _refresh(force: true);
    }
  }

  Future<void> _installIndexed(ModuleIndexEntry entry) =>
      _run(() async => _install(await prepareIndexEntry(_repository, entry)));

  // 内置区右上角刷新：实时拉上游红果最新版，比已装新才
  // 更新（手动确认），已是最新只提示不重装；漫画/动漫分区（内置分区，
  // 非模块）查上游 Breeze / Han1meViewer 最新版，有新版提示手动更新。
  Future<void> _refreshBundled() async {
    if (_indexLoading || _busy) return;
    _indexLoading = true;
    if (mounted) setState(() {});
    try {
      final fetched = await fetchBundledEntries();
      if (!mounted) return;
      final fetchedIds = {for (final e in fetched) e.id};
      final entries = [
        for (final e in _index?.entries ?? const <ModuleIndexEntry>[])
          // 旧版缓存里的 Hanime1 内置模块条目一并清掉：动漫是分区不是模块。
          if (!(e.bundled &&
              (fetchedIds.contains(e.id) ||
                  (e.id == 'hanime1' || e.id == 'mh18'))))
            e,
        ...fetched,
      ];
      final index = ModuleStore(entries, warning: _index?.warning ?? '');
      _cachedIndex = index;
      _store.preferences.setString(
        _indexCacheKey,
        jsonEncode([for (final e in entries) e.toJson()]),
      );
      setState(() => _index = index);
      final latest = <String>[];
      for (final entry in fetched) {
        final installed = (_modules ?? const <SourceModule>[])
            .where(
              (m) => canonicalModuleId(m.id) == canonicalModuleId(entry.id),
            )
            .firstOrNull;
        if (installed != null &&
            !isNewerModuleVersion(entry.version, installed.version)) {
          latest.add(tr('{0} 已是最新版 {1}', [entry.name, entry.version]));
          continue;
        }
        await _installIndexed(entry);
        if (!mounted) return;
      }
      // 漫画分区源检查更新：上游有新版只提示，手动更新随 APP。
      try {
        final mangaLatest = await fetchMangaSectionLatestVersion();
        if (!mounted) return;
        if (isNewerModuleVersion(mangaLatest, mangaSectionVersion)) {
          latest.add(
            tr('禁漫天堂上游有新版 {0}（当前 {1}），请手动更新', [
              mangaLatest,
              mangaSectionVersion,
            ]),
          );
        } else {
          latest.add(tr('禁漫天堂已是最新版 {0}', [mangaSectionVersion]));
        }
      } catch (_) {
        latest.add(tr('禁漫天堂检查更新失败'));
      }
      // 动漫分区源检查更新：上游有新版只提示，手动更新随 APP。
      try {
        final animeLatest = await fetchAnimeSectionLatestVersion();
        if (!mounted) return;
        if (isNewerModuleVersion(animeLatest, animeSectionVersion)) {
          latest.add(
            tr('Hanime1 上游有新版 {0}（当前 {1}），请手动更新', [
              animeLatest,
              animeSectionVersion,
            ]),
          );
        } else {
          latest.add(tr('Hanime1 已是最新版 {0}', [animeSectionVersion]));
        }
      } catch (_) {
        latest.add(tr('Hanime1 检查更新失败'));
      }
      if (latest.isNotEmpty) _show(latest.join('；'));
    } catch (failure) {
      _show(tr('刷新内置模块失败：{0}', [failure]), kind: NoticeKind.error);
    } finally {
      _indexLoading = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _install(SourceModule module) async {
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _ModuleDialog(module: module, install: true),
    );
    if (accepted != true) return;
    final warning = await _applyInstall(module);
    _show(
      warning ?? tr('{0} 已安装', [module.name]),
      kind: warning == null ? NoticeKind.success : NoticeKind.info,
    );
  }

  Future<String?> _applyInstall(SourceModule module) =>
      applyModuleInstall(_repository, _store, module);

  Future<void> _installAll(List<ModuleIndexEntry> entries) async {
    final chosen = await showDialog<List<ModuleIndexEntry>>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装 {0} 个站源？', [entries.length]),
        message: tr('这些站源会逐个安装并启用。'),
      ),
    );
    if (chosen == null || chosen.isEmpty) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          chosen,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  Future<void> _installSelected(List<ModuleIndexEntry> entries) async {
    if (entries.isEmpty) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
    if (mounted) {
      setState(() {
        _selectedRepo.clear();
        _selectingRepo = false;
      });
    }
  }

  Future<void> _installFile() => _run(() async {
    final List<PlatformFile> files;
    try {
      files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
    } on PlatformException catch (error) {
      if (error.code == 'explorer_not_found') {
        throw AppFailure(tr('当前设备没有系统文件管理器，请使用「局域网传输安装」或「输入下载地址」'));
      }
      rethrow;
    }
    if (files.isEmpty) return;
    final modules = <SourceModule>[];
    final failures = <String>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      if (mounted && files.length > 1) {
        setState(
          () => _busyLabel = tr('正在准备第 {0}/{1} 个：{2}', [
            i + 1,
            files.length,
            file.name,
          ]),
        );
      }
      try {
        var location = file.path;
        if (location == null) {
          final size = await file.length();
          // 批量包（几百个模块套娃）远超单模块 8MB，按展开端
          // 的 128MB 上限放行。
          if (size == null || size > 128 * 1024 * 1024) {
            throw AppFailure(tr('安装包过大或无法读取'));
          }
          location = path.join(
            (await getApplicationCacheDirectory()).path,
            'module-picked-$i.zip',
          );
          await File(location).writeAsBytes(await file.readAsBytes());
        }
        // 全部导出的 zip 内含多个模块 zip，先展开逐个准备。
        // 单个模块失败（冲突/损坏）只跳过它自己并记录，绝不
        // 中断后面几百个——之前第 5 个红果别名冲突就把其余
        // 240 个全挡住了。
        final expanded = await _repository.expandModuleArchive(location);
        failures.addAll(expanded.failures);
        for (var j = 0; j < expanded.packages.length; j++) {
          final package = expanded.packages[j];
          if (mounted && expanded.packages.length > 1) {
            setState(
              () => _busyLabel = tr('正在检查第 {0}/{1} 个：{2}', [
                j + 1,
                expanded.packages.length,
                package.name,
              ]),
            );
          }
          try {
            modules.add(await _repository.prepareModule(file: package.file));
          } catch (failure) {
            failures.add(tr('{0}：{1}', [package.name, failure]));
          }
        }
      } catch (failure) {
        failures.add(tr('{0}：{1}', [file.name, failure]));
      }
    }
    // 同一模块在包里出现多次（重复打包）只留最高版本，
    // 不重复安装互相覆盖。
    final deduped = <String, SourceModule>{};
    for (final module in modules) {
      final existing = deduped[module.id];
      if (existing == null ||
          isNewerModuleVersion(module.version, existing.version)) {
        deduped[module.id] = module;
      }
    }
    modules
      ..clear()
      ..addAll(deduped.values);
    if (modules.isEmpty) {
      throw AppFailure(failures.join(tr('；')));
    }
    if (modules.length == 1 && failures.isEmpty) {
      await _install(modules.single);
      return;
    }
    if (!mounted) return;
    final chosen = await showDialog<List<SourceModule>>(
      context: context,
      builder: (_) => _LocalModulesDialog(modules: modules, failures: failures),
    );
    if (chosen == null || chosen.isEmpty) return;
    final epoch = _store.profileEpoch;
    final batch = await installSequentially<SourceModule>(
      chosen,
      nameOf: (module) => module.name,
      install: _applyInstall,
      canContinue: () =>
          _store.profile.admin &&
          !_store.locked &&
          _store.profileEpoch == epoch,
      onProgress: (index, total, module) {
        if (mounted) {
          setState(
            () => _busyLabel = tr('正在安装第 {0}/{1} 个：{2}', [
              index + 1,
              total,
              module.name,
            ]),
          );
        }
      },
    );
    final succeeded = batch.succeeded;
    final warnings = batch.warnings;
    failures.addAll(batch.failures);
    _show(
      [
        tr('已{0} {1} 个站源', [tr('安装'), succeeded]),
        if (failures.isNotEmpty)
          tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
        ...warnings,
      ].join(tr('，')),
      kind: failures.isEmpty ? NoticeKind.success : NoticeKind.info,
    );
  });

  Future<void> _installAddress() async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => const _AddressDialog(),
    );
    if (address == null || address.isEmpty) return;
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _installLan() async {
    final payload = await showLanTransferDialog(context);
    if (payload == null || !mounted) return;
    await _run(() async {
      switch (payload) {
        case LanModuleUrl(:final url):
          await _install(await _repository.prepareModule(url: url));
        case LanModuleFile(:final path):
          try {
            await _install(await _repository.prepareModule(file: path));
          } finally {
            try {
              await File(path).delete();
            } catch (_) {}
          }
      }
    });
  }

  /// 导出单个模块或全部已装模块：核心打包成与导入格式一致的 zip，
  /// 走系统保存对话框存到用户选的位置；取消保存不报错。
  Future<void> _export([SourceModule? module]) => _run(() async {
    final exported = await _repository.exportModule(module?.id ?? '');
    try {
      final bytes = await File(exported.file).readAsBytes();
      final saved = await FilePicker.saveFile(
        fileName: exported.fileName,
        bytes: bytes,
        mimeType: 'application/zip',
        dialogTitle: tr('导出模块'),
      );
      if (saved == null) return;
      _show(
        [
          module == null
              ? tr('已导出 {0} 个模块：{1}', [exported.count, exported.fileName])
              : tr('已导出 {0}：{1}', [module.name, exported.fileName]),
          if (exported.skipped.isNotEmpty)
            tr('{0} 个模块文件不完整已跳过：{1}', [
              exported.skipped.length,
              exported.skipped.join(tr('、')),
            ]),
        ].join(tr('，')),
        kind: exported.skipped.isEmpty ? NoticeKind.success : NoticeKind.info,
      );
    } finally {
      try {
        await File(exported.file).delete();
      } catch (_) {}
    }
  });

  Future<void> _uninstall(SourceModule module) async {
    if (await _confirmUninstall(module)) await _remove(module);
  }

  Future<bool> _confirmUninstall(SourceModule module) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('卸载 {0}？', [module.name])),
        content: Text(tr('该站源的追剧、观看记录和已下载视频会保留，但在重新安装前不再显示，正在下载的集会暂停。')),
        actions: [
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
              child: Text(tr('卸载')),
            ),
          ),
        ],
      ),
    );
    return accepted == true;
  }

  Future<void> _remove(SourceModule module) => _run(() async {
    if (_repository.supportsDownloads && SourceSite.isAvailable(module.id)) {
      await _repository.controlDownloads('pauseSource', id: module.id);
    }
    await _repository.uninstallModule(module.id);
    _show(tr('{0} 已卸载', [module.name]), kind: NoticeKind.success);
  });

  Future<void> _toggle(SourceModule module, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(module.id, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: module.id);
      }
    });
  }

  ValueChanged<bool>? _toggleFor(SourceModule module) =>
      _store.profile.admin &&
          module.error.isEmpty &&
          SourceSite.isAvailable(module.id)
      ? (value) => _toggle(module, value)
      : null;

  Future<void> _details(SourceModule module) => showDialog<void>(
    context: context,
    builder: (_) => _ModuleDialog(
      module: module,
      install: false,
      onExport: _canInstall
          ? () {
              Navigator.pop(context);
              _export(module);
            }
          : null,
    ),
  );

  Future<void> _menu(SourceModule module, ModuleIndexEntry? update) =>
      showDialog<void>(
        context: context,
        builder: (menu) => ListenableBuilder(
          listenable: _store,
          builder: (menu, _) {
            final enabled = _canInstall;
            return _ModuleMenu(
              module: module,
              update: update,
              enabled: _store.sourceEnabled(module.id),
              onToggle: _toggleFor(module),
              admin: _store.profile.admin,
              onUpdate: update != null && enabled
                  ? () {
                      Navigator.pop(menu);
                      _installIndexed(update);
                    }
                  : null,
              onExport: enabled
                  ? () {
                      Navigator.pop(menu);
                      _export(module);
                    }
                  : null,
              onUninstall: enabled
                  ? () async {
                      if (!await _confirmUninstall(module) || !menu.mounted) {
                        return;
                      }
                      Navigator.pop(menu);
                      await _remove(module);
                    }
                  : null,
            );
          },
        ),
      );

  Widget _list(List<Widget> children) => ListView.separated(
    padding: AppScope.of(context).television
        ? const EdgeInsets.fromLTRB(24, 8, televisionInset, 27)
        : const EdgeInsets.fromLTRB(16, 8, 16, 24),
    // 与其他列表页一致的预构建范围：行懒构建后滚动不现建卡。
    scrollCacheExtent: const ScrollCacheExtent.pixels(800),
    itemCount: children.length,
    itemBuilder: (_, index) => children[index],
    // 卡行自带与下一项的间距（见 _rowItems），其余项固定 12，
    // 与改懒构建前 Column spacing + 列表 separator 完全一致。
    separatorBuilder: (_, index) => SizedBox(
      height: children[index] is _Spaced
          ? (children[index] as _Spaced).spacing
          : 12,
    ),
  );

  /// 模块卡横向一排 2/3 个（外观设置 moduleColumns），开关在卡右上对齐。
  /// 返回逐行列表项供 [_list] 真懒构建：此前整面卡墙是一个
  /// Column 塞进列表单项，全部卡片一次建完+排版，模块多时
  /// 进页与每次重建都全量付账。卡片本身、顺序、间距不变，
  /// 只是屏外行不再提前构建。[trailing] 是本组最后一行与
  /// 下一组之间的间距（默认行距；分组之间传 12 与原样一致）。
  List<Widget> _rowItems(
    int columns,
    List<Widget> header,
    List<Widget> cards, {
    double? trailing,
  }) {
    final spacing = columns == 3 ? 8.0 : 12.0;
    final rows = <Widget>[
      for (var i = 0; i < header.length; i++)
        _Spaced(
          // 本组无卡时组尾间距落在最后一个标题项上。
          cards.isEmpty && i == header.length - 1
              ? (trailing ?? spacing)
              : spacing,
          header[i],
        ),
    ];
    for (var i = 0; i < cards.length; i += columns) {
      final last = i + columns >= cards.length;
      rows.add(
        _Spaced(
          last ? (trailing ?? spacing) : spacing,
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              // 三格间距收窄，方框能大一点，按钮不被挤出框外。
              spacing: columns == 3 ? 6 : 10,
              children: [
                for (var j = 0; j < columns; j++)
                  Expanded(
                    // 每卡独立重绘层：滚动/按钮状态变化只重绘
                    // 本卡，不牵连整面模块卡墙。
                    child: i + j < cards.length
                        ? RepaintBoundary(child: cards[i + j])
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    return rows;
  }

  Widget _installedTab() {
    final modules = switch (_modules) {
      final loaded? => _arranged(
        // 限制级没开：模块页只显示红果。
        restrictedEnabled.value
            ? loaded
            : loaded.where((m) => m.id == hongguoSourceId).toList(),
        _moving ?? [for (final site in SourceSite.allValues) site.id],
      ),
      null => null,
    };
    final enabled = _canInstall;
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in _index?.entries ?? const <ModuleIndexEntry>[]) {
      final current = latest[canonicalModuleId(entry.id)];
      // 同 id 多来源取最高版本判定更新；同版本时我的仓库优先。
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version) ||
          (!isNewerModuleVersion(current.version, entry.version) &&
              entry.owner == 'Mnyyds' &&
              current.owner != 'Mnyyds')) {
        latest[canonicalModuleId(entry.id)] = entry;
      }
    }
    Widget card(SourceModule module) => _InstalledCard(
      key: ValueKey(module.id),
      module: module,
      update: _updateFor(module, latest[canonicalModuleId(module.id)]),
      enabled: _store.sourceEnabled(module.id),
      onToggle: _toggleFor(module),
      admin: _store.profile.admin,
      revision: _revision,
      onDetails: AppScope.of(context).television
          ? () => _menu(
              module,
              _updateFor(module, latest[canonicalModuleId(module.id)]),
            )
          : () => _details(module),
      onUpdate: enabled
          ? () => _installIndexed(latest[canonicalModuleId(module.id)]!)
          : null,
      onExport: enabled ? () => _export(module) : null,
      onUninstall: enabled ? () => _uninstall(module) : null,
    );
    final header = [
      if (_error case final error?) _Note(error),
      if (modules != null && modules.isNotEmpty)
        Row(
          children: [
            Expanded(
              child: Text(
                tr('共 {0} 个模块', [modules.length]),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            FocusRing(
              radius: 20,
              child: FilledButton.tonalIcon(
                onPressed: enabled ? () => _export() : null,
                icon: const Icon(Icons.ios_share_rounded),
                label: Text(tr('导出全部')),
              ),
            ),
          ],
        ),
    ];
    if (modules == null && _error == null) {
      return _list([...header, const _Loading()]);
    }
    if (modules != null && modules.isEmpty) {
      return _list([
        ...header,
        _Note(tr('还没有安装模块。站源以模块的形式提供，可以从在线仓库、内置或手动安装。')),
      ]);
    }
    // 长按拖动自定义顺序：拖到目标卡片上松手即插入该位置并保存，
    // 顺序存 sourceOrder，重启/切页回来保持。
    Widget draggable(SourceModule module) {
      if (!enabled || modules == null) return card(module);
      final columns = moduleColumns.value;
      final cardWidth =
          (MediaQuery.sizeOf(context).width - 32 - (columns - 1) * 10) /
          columns;
      return DragTarget<String>(
        onWillAcceptWithDetails: (d) => d.data != module.id,
        onAcceptWithDetails: (d) async {
          final ids = [for (final m in modules) m.id];
          final from = ids.indexOf(d.data);
          final to = ids.indexOf(module.id);
          if (from < 0 || to < 0 || from == to) return;
          ids.removeAt(from);
          ids.insert(to, d.data);
          setState(() => _moving = ids);
          try {
            await _store.setSourceOrder(ids);
          } catch (_) {
            // 保存失败不打扰，当前顺序仍在本页显示。
          }
        },
        builder: (context, candidates, _) => LongPressDraggable<String>(
          data: module.id,
          feedback: Material(
            color: Colors.transparent,
            child: SizedBox(
              width: cardWidth,
              child: Opacity(opacity: .92, child: card(module)),
            ),
          ),
          childWhenDragging: Opacity(opacity: .35, child: card(module)),
          child: candidates.isEmpty
              ? card(module)
              : Transform.scale(scale: 1.03, child: card(module)),
        ),
      );
    }

    return ValueListenableBuilder<int>(
      valueListenable: moduleColumns,
      builder: (context, columns, _) => _list(
        _rowItems(columns, header, [
          if (modules != null)
            for (final module in modules) draggable(module),
        ]),
      ),
    );
  }

  // 分组标题：标题与仓库名各自 Flexible 省略、基线对齐，底下垫
  // 一层半透明底色——滚动到页签栏下方时不与页签指示线/背景图
  // 文字叠影重叠（真机截图「我的仓库模块 Mnyyds」叠字）。
  Widget _sectionTitle(String title, String owner) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.72,
          ),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            spacing: 8,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Flexible(
                child: Text(
                  owner,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _catalogTab({required bool bundled}) {
    final enabled = _canInstall;
    final installed = {
      for (final module in _modules ?? const []) canonicalModuleId(module.id),
    };
    final installedVersions = {
      for (final module in _modules ?? const [])
        canonicalModuleId(module.id): module.version,
    };
    final missing = _missingSources(_store, _repository);
    final warning = bundled ? '' : _index?.warning ?? '';
    // 同一来源同 id 只留最高版本条目，避免低版本条目盖住更新。
    final byOwnerId = <String, ModuleIndexEntry>{};
    for (final entry in _index?.entries ?? const <ModuleIndexEntry>[]) {
      if (entry.bundled != bundled) continue;
      // 没开限制级：在线/内置里面只有红果，其他条目不可见。
      if (!restrictedEnabled.value &&
          canonicalModuleId(entry.id) != hongguoSourceId) {
        continue;
      }
      // mh18 / Hanime1 模块已撤出内置：漫画、动漫是内置分区，不是模块。
      if (bundled && (entry.id == 'hanime1' || entry.id == 'mh18')) continue;
      final key = '${entry.owner}|${entry.id}';
      final current = byOwnerId[key];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        byOwnerId[key] = entry;
      }
    }
    final listed = byOwnerId.values.toList();
    final uninstalled = [
      for (final entry in listed)
        if (!installed.contains(canonicalModuleId(entry.id))) entry,
    ];
    // 已装模块也留在在线仓库里显示更新入口，不用卸载才能下载最新版。
    // 自动排序三档（原仓库/我的仓库分组内各自生效，内置区同理）：
    // 有更新（已装但上游有新版）最前面，未安装其次，
    // 已安装且最新沉最后面。稳定分区保持同档原有相对顺序；
    // 缺失来源的未装模块在未安装档内仍靠前。
    // 安装/更新/卸载后 _modules 刷新重建本页，顺序自动重排，
    // 更新完的沉到已安装档，不用手动刷新。
    bool isInstalled(ModuleIndexEntry entry) =>
        installed.contains(canonicalModuleId(entry.id));
    bool hasUpdate(ModuleIndexEntry entry) {
      final version = installedVersions[canonicalModuleId(entry.id)];
      return version != null && isNewerModuleVersion(entry.version, version);
    }

    int rankOf(ModuleIndexEntry entry) =>
        hasUpdate(entry) ? 0 : (isInstalled(entry) ? 2 : 1);
    final entries = [
      for (final e in listed)
        if (rankOf(e) == 0) e,
      for (final e in listed)
        if (rankOf(e) == 1 && missing.containsKey(e.id)) e,
      for (final e in listed)
        if (rankOf(e) == 1 && !missing.containsKey(e.id)) e,
      for (final e in listed)
        if (rankOf(e) == 2) e,
    ];
    // 内置区卡片（模块条目 + 漫画/动漫分区卡）连同排序档位，
    // 供三档稳定分区排序。分区卡无更新概念：未装 1 档、已装 2 档。
    final bundledCards = <(int, Widget)>[
      if (bundled) ...[
        for (final entry in entries)
          (
            rankOf(entry),
            _IndexCard(
              entry: entry,
              records: missing[canonicalModuleId(entry.id)],
              installedVersion: installedVersions[canonicalModuleId(entry.id)],
              onInstall: enabled ? () => _installIndexed(entry) : null,
            ),
          ),
        if (restrictedEnabled.value)
          (
            _store.mangaSectionInstalled ? 2 : 1,
            _bundledSectionCard(
              name: tr('禁漫天堂'),
              version: mangaSectionVersion,
              id: 'manga-section',
              source: mangaSectionSource,
              installed: _store.mangaSectionInstalled,
              setInstalled: _store.setMangaSectionInstalled,
              enabled: enabled,
            ),
          ),
        if (restrictedEnabled.value)
          (
            _store.animeSectionInstalled ? 2 : 1,
            _bundledSectionCard(
              name: tr('Hanime1'),
              version: animeSectionVersion,
              id: 'anime-section',
              source: animeSectionSource,
              installed: _store.animeSectionInstalled,
              setInstalled: _store.setAnimeSectionInstalled,
              enabled: enabled,
            ),
          ),
      ],
    ];
    return ValueListenableBuilder<int>(
      valueListenable: moduleColumns,
      builder: (context, columns, _) => _list([
        if (warning.isNotEmpty) _Note(warning),
        if (!bundled && uninstalled.isNotEmpty)
          SettingsCard(
            children: [
              if (!_selectingRepo) ...[
                SettingsTile(
                  icon: Icons.download_rounded,
                  title: tr('安装全部站源'),
                  subtitle: tr('在线仓库里还有 {0} 个未安装', [uninstalled.length]),
                  enabled: enabled,
                  onTap: enabled ? () => _installAll(uninstalled) : null,
                ),
                SettingsTile(
                  icon: Icons.checklist_rounded,
                  title: tr('选择安装'),
                  subtitle: tr('勾选要装的模块，一键安装'),
                  enabled: enabled,
                  onTap: enabled
                      ? () => setState(() => _selectingRepo = true)
                      : null,
                ),
              ] else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: Row(
                    spacing: 8,
                    children: [
                      Text(tr('已选 {0} 个', [_selectedRepo.length])),
                      const Spacer(),
                      TextButton(
                        onPressed: () => setState(() {
                          if (_selectedRepo.length >= uninstalled.length) {
                            _selectedRepo.clear();
                          } else {
                            _selectedRepo
                              ..clear()
                              ..addAll([
                                for (final e in uninstalled)
                                  '${e.owner}/${e.id}',
                              ]);
                          }
                        }),
                        child: Text(
                          tr(
                            _selectedRepo.length >= uninstalled.length
                                ? '取消全选'
                                : '全选',
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          _selectingRepo = false;
                          _selectedRepo.clear();
                        }),
                        child: Text(tr('取消')),
                      ),
                      FilledButton(
                        onPressed: enabled && _selectedRepo.isNotEmpty
                            ? () => _installSelected([
                                for (final e in uninstalled)
                                  if (_selectedRepo.contains(
                                    '${e.owner}/${e.id}',
                                  ))
                                    e,
                              ])
                            : null,
                        child: Text(tr('安装选中')),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        // 报错只作提示条，不遮住已有内容：内置条目本地直读、在线
        // 条目有缓存时，首屏先显示内容，失败原因附在上面。
        if (_indexError ?? _error case final error?) _Note(error),
        if (bundled && _bundledError != null) _Note(_bundledError!),
        if (_modules == null ||
            (_index == null && _indexLoading) ||
            (bundled && _bundledLoading && listed.isEmpty))
          const _Loading()
        else if (_index == null)
          _Note(tr('点「在线仓库」右上角刷新获取最新模块。'))
        else if (!bundled && listed.isEmpty && warning.isEmpty)
          _Note(tr('在线仓库里还没有模块。'))
        else if (entries.isEmpty && listed.isNotEmpty && !bundled)
          _Note(bundled ? tr('内置模块都已安装。') : tr('在线仓库里的模块都已安装。'))
        else if (bundled)
          ..._rowItems(columns, const [], [
            // 内置区同样三档排序：有更新在前、未安装其次、
            // 已安装在后（含漫画/动漫分区卡），稳定分区保持
            // 原相对顺序；装/更新/卸后重建自动重排。
            for (final card in bundledCards)
              if (card.$1 == 0) card.$2,
            for (final card in bundledCards)
              if (card.$1 == 1) card.$2,
            for (final card in bundledCards)
              if (card.$1 == 2) card.$2,
          ])
        else ...[
          // 原仓库在上面，我的仓库在下面单独标注。
          ..._rowItems(
            columns,
            [_sectionTitle(tr('原仓库模块'), tr('guoapp-modules'))],
            [
              for (final entry in entries)
                if (entry.owner.isEmpty)
                  _IndexCard(
                    entry: entry,
                    records: missing[canonicalModuleId(entry.id)],
                    installedVersion:
                        installedVersions[canonicalModuleId(entry.id)],
                    onInstall: enabled ? () => _installIndexed(entry) : null,
                    selecting: _selectingRepo,
                    selected: _selectedRepo.contains(
                      '${entry.owner}/${entry.id}',
                    ),
                    onToggleSelect: () => setState(() {
                      final key = '${entry.owner}/${entry.id}';
                      if (!_selectedRepo.remove(key)) _selectedRepo.add(key);
                    }),
                  ),
            ],
            trailing: 12,
          ),
          ..._rowItems(
            columns,
            [_sectionTitle(tr('我的仓库模块'), tr('Mnyyds'))],
            [
              for (final entry in entries)
                if (entry.owner == 'Mnyyds')
                  _IndexCard(
                    entry: entry,
                    records: missing[canonicalModuleId(entry.id)],
                    installedVersion:
                        installedVersions[canonicalModuleId(entry.id)],
                    onInstall: enabled ? () => _installIndexed(entry) : null,
                    selecting: _selectingRepo,
                    selected: _selectedRepo.contains(
                      '${entry.owner}/${entry.id}',
                    ),
                    onToggleSelect: () => setState(() {
                      final key = '${entry.owner}/${entry.id}';
                      if (!_selectedRepo.remove(key)) _selectedRepo.add(key);
                    }),
                  ),
            ],
          ),
        ],
      ]),
    );
  }

  // 漫画/动漫分区卡：内置分区源（非模块），与红果并列，右上角
  // 刷新检查上游更新，有新版手动更新。
  Widget _bundledSectionCard({
    required String name,
    required String version,
    required String id,
    required String source,
    required bool installed,
    required Future<void> Function(bool) setInstalled,
    required bool enabled,
  }) => _ModuleCard(
    name: name,
    adult: true,
    version: version,
    id: id,
    body: [
      Text(
        tr('内置分区源 · {0}', [source]),
        style: TextStyle(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          fontSize: 12,
        ),
      ),
      Text(tr('短剧 / 漫画 / 动漫三分区之一，源已内置；点右上角刷新检查更新。')),
    ],
    actions: [
      FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(
            Theme.of(context).colorScheme,
            primary: !installed,
          ),
          onPressed: enabled
              ? () async {
                  await setInstalled(!installed);
                  if (mounted) setState(() {});
                }
              : null,
          icon: Icon(
            installed ? Icons.delete_outline_rounded : Icons.download_rounded,
          ),
          label: Text(tr(installed ? '卸载' : '安装')),
        ),
      ),
    ],
  );

  Widget _manualTab() {
    final enabled = _canInstall;
    return _list([
      GroupCard(
        children: [
          SettingsTile(
            icon: Icons.folder_open_rounded,
            title: tr('选择本地文件'),
            subtitle: tr('从手机里选 .zip 安装包，可多选，无数量上限'),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            icon: Icons.link_rounded,
            title: tr('输入下载地址'),
            subtitle: tr('粘贴 .zip 直链下载安装'),
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            icon: Icons.wifi_rounded,
            title: tr('局域网传输安装'),
            subtitle: tr('同一局域网下扫码发送地址或上传 .zip 安装包'),
            enabled: enabled,
            onTap: enabled ? _installLan : null,
          ),
        ],
      ),
    ]);
  }

  // 刷新在在线仓库与内置出现：无底色同色图标，淡入缩放显隐并预留位置，
  // 切页签时不突然冒出来、也不挤动标题。
  Widget _refreshButton() => AnimatedSwitcher(
    duration: const Duration(milliseconds: 150),
    switchInCurve: Curves.easeOut,
    switchOutCurve: Curves.easeIn,
    transitionBuilder: (child, animation) => FadeTransition(
      opacity: animation,
      child: ScaleTransition(
        scale: Tween(begin: 0.92, end: 1.0).animate(animation),
        child: child,
      ),
    ),
    child: _tabs.index == 1 || _tabs.index == 2
        ? BarButton(
            key: ValueKey('refresh-${_tabs.index}'),
            appearance: BarAppearance.plain,
            icon: Icons.refresh_rounded,
            tooltip: tr(_tabs.index == 2 ? '刷新内置模块' : '刷新'),
            onPressed: _indexLoading || _busy
                ? null
                : () => _tabs.index == 2 ? _refreshBundled() : _loadIndex(),
          )
        : SizedBox(
            key: const ValueKey('refresh-empty'),
            width: AppScope.of(context).television ? 40 : 48,
          ),
  );

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      dividerColor: Colors.transparent,
      labelPadding: const EdgeInsets.symmetric(horizontal: 14),
      indicator: UnderlineTabIndicator(
        borderSide: BorderSide(
          width: 3,
          color: Theme.of(context).colorScheme.primary,
        ),
        borderRadius: BorderRadius.circular(3),
        insets: const EdgeInsets.symmetric(horizontal: 14),
      ),
      labelStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      unselectedLabelStyle: const TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
      ),
      tabs: [for (final label in _tabLabels) Tab(text: label)],
    ),
  );

  Widget _body() => Column(
    children: [
      if (_busy || _indexLoading) const LinearProgressIndicator(),
      if (_busy && _busyLabel.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          child: Text(
            _busyLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      Expanded(
        child: TabBarView(
          controller: _tabs,
          children: [
            _installedTab(),
            _catalogTab(bundled: false),
            _catalogTab(bundled: true),
            _manualTab(),
          ],
        ),
      ),
    ],
  );

  Widget _content() => switch (_tabs.index) {
    0 => _installedTab(),
    1 => _catalogTab(bundled: false),
    2 => _catalogTab(bundled: true),
    _ => _manualTab(),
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
                  fontSize: 22,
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
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              _refreshButton(),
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
            appBar: GlassAppBar(
              title: Text(tr('模块')),
              actions: [_refreshButton(), const SizedBox(width: 8)],
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: _tabBar(),
              ),
            ),
            body: _body(),
          ),
  );
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.name,
    required this.adult,
    required this.version,
    required this.id,
    required this.body,
    this.trailing,
    this.leading = const [],
    this.actions = const [],
    this.onTap,
    this.active = false,
  });
  final String name;
  final bool adult;
  final String version;
  final String id;
  final List<Widget> body;
  final Widget? trailing;
  final List<Widget> leading;
  final List<Widget> actions;
  final VoidCallback? onTap;
  final bool active;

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
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.35,
    );
    if (!television) {
      // 三格走正方形紧凑卡，两格走原来的等高卡；卡自己监听列数变化。
      return ValueListenableBuilder<int>(
        valueListenable: moduleColumns,
        builder: (context, columns, _) =>
            columns == 3 ? _squareCard(context) : _phoneCard(context),
      );
    }
    final footer = leading.isNotEmpty || actions.isNotEmpty;
    final bottom = footer ? 10.0 : 14.0;
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DefaultTextStyle.merge(
          style: theme.textTheme.titleMedium?.copyWith(fontSize: 18),
          child: _ModuleTitle(name, adult: adult),
        ),
        const SizedBox(height: 2),
        Text(
          tr('版本：{0}', [version.isEmpty ? tr('未标注') : version]),
          style: meta,
        ),
        Text(tr('标识：{0}', [id]), style: meta),
        if (body.isNotEmpty) ...[const SizedBox(height: 6), ...body],
      ],
    );
    final header = television
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _televisionDetails(details, bottom)),
              if (trailing case final trailing?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 14, 12, 0),
                  child: trailing,
                ),
            ],
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: details),
                ?trailing,
              ],
            ),
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(
        children: [
          InkWell(
            onTap: television ? null : onTap,
            child: Column(
              children: [
                header,
                if (footer) ...[
                  Divider(
                    height: 1,
                    indent: 18,
                    endIndent: 18,
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.6,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                    child: Row(
                      spacing: 8,
                      children: [...leading, const Spacer(), ...actions],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 手机端两格：等高。层级靠字号/间距，少圆角少色块：
  /// 标题+开关一行，版本标识一行小字，简介两三行，按钮分主次。
  Widget _phoneCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final buttons = [...leading, ...actions];
    final meta = theme.textTheme.bodySmall?.copyWith(
      fontSize: 12,
      color: colors.onSurfaceVariant,
      height: 1.3,
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: Material(
        color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
        shape: smoothShape(
          14,
          side: BorderSide(color: colors.outlineVariant.withValues(alpha: .3)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 12, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 26,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              name,
                              maxLines: 1,
                              softWrap: false,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontSize: 17,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -.2,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    ?trailing,
                  ],
                ),
                const SizedBox(height: 3),
                SizedBox(
                  height: 17,
                  child: Row(
                    spacing: 6,
                    children: [
                      if (trailing != null)
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: active
                                ? colors.primary
                                : colors.outlineVariant,
                          ),
                        ),
                      if (adult)
                        Text(
                          tr('限制级'),
                          style: meta?.copyWith(
                            color: colors.error,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      Expanded(
                        child: Text(
                          'v${version.isEmpty ? tr('未标注') : version} · $id',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: meta,
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  height: 62,
                  child: ClipRect(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 8, right: 4),
                      child: DefaultTextStyle.merge(
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: colors.onSurfaceVariant,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: body,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // 两格卡宽约 159，登录/卸载并排会挤，上下整宽、靠底对齐。
                SizedBox(
                  height: 76,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8,
                    children: [
                      for (final button in buttons)
                        SizedBox(height: 34, child: button),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 手机端三格：正方形方框（高=宽），标题/开关/按钮都调小，
  /// 简介只留一行，标识和全文点卡进详情看。
  Widget _squareCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final buttons = [...leading, ...actions];
    // 卡高约 (屏宽-页边距32-格间距12)/3/0.9；太矮时藏简介行保按钮完整。
    final cardHeight = (MediaQuery.sizeOf(context).width - 44) / 3 / 0.9;
    final showBody = body.isNotEmpty && cardHeight >= 115;
    final smallButtons = theme.copyWith(
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 23),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          textStyle: const TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
          iconSize: 13,
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(23, 23),
          padding: EdgeInsets.zero,
          iconSize: 13,
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      child: AspectRatio(
        aspectRatio: 0.9,
        child: Material(
          color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
          shape: smoothShape(
            12,
            side: BorderSide(
              color: colors.outlineVariant.withValues(alpha: .35),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 17,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                name,
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (trailing case final trailing?)
                        SizedBox(
                          width: 34,
                          height: 20,
                          child: FittedBox(
                            fit: BoxFit.contain,
                            alignment: Alignment.centerRight,
                            child: trailing,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  SizedBox(
                    height: 13,
                    child: Row(
                      spacing: 4,
                      children: [
                        if (adult)
                          Text(
                            tr('限制级'),
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 9.5,
                              color: colors.error,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        Expanded(
                          child: Text(
                            'v${version.isEmpty ? tr('未标注') : version}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 10.5,
                              height: 1.2,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (showBody) ...[
                    const SizedBox(height: 2),
                    SizedBox(
                      height: buttons.length < 2 ? 28 : 14,
                      child: ClipRect(
                        child: DefaultTextStyle.merge(
                          style: const TextStyle(fontSize: 10.5, height: 1.25),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: body,
                          ),
                        ),
                      ),
                    ),
                  ],
                  const Spacer(),
                  Theme(
                    data: smallButtons,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 4,
                      children: [
                        for (final button in buttons)
                          SizedBox(height: 23, child: button),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _televisionDetails(Widget details, double bottom) {
    final padded = Padding(
      padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
      child: details,
    );
    final tap = onTap;
    if (tap == null) return padded;
    return TileFocus(
      builder: (focusNode) =>
          InkWell(focusNode: focusNode, onTap: tap, child: padded),
    );
  }
}

ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      // 三格卡按钮很窄，字号/图标/内边距都调小，避免「更新」
      // 被右边图标挤到换行挡住。
      padding: const EdgeInsets.symmetric(horizontal: 6),
      textStyle: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
      iconSize: 14,
      minimumSize: const Size(0, 0),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      backgroundColor: primary ? colors.primary : Colors.transparent,
      foregroundColor: primary ? colors.onPrimary : colors.onSurfaceVariant,
      side: primary
          ? null
          : BorderSide(color: colors.outlineVariant.withValues(alpha: .55)),
    );

/// 与卸载行右侧图标按钮等宽的隐形占位，让登录按钮和
/// 卸载/更新按钮左右边缘对齐。
class _ButtonRowSpacer extends StatelessWidget {
  const _ButtonRowSpacer();

  @override
  Widget build(BuildContext context) => const IgnorePointer(
    child: Opacity(
      opacity: 0,
      child: IconButton.filledTonal(
        visualDensity: VisualDensity.compact,
        onPressed: null,
        icon: Icon(Icons.ios_share_rounded),
      ),
    ),
  );
}

class _InstalledCard extends StatelessWidget {
  const _InstalledCard({
    super.key,
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.revision,
    required this.onDetails,
    required this.onUpdate,
    required this.onExport,
    required this.onUninstall,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final int revision;
  final VoidCallback onDetails;
  final VoidCallback? onUpdate;
  final VoidCallback? onExport;
  final VoidCallback? onUninstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final card = _ModuleCard(
      name: module.name,
      adult: module.adult,
      version: module.version,
      id: module.id,
      body: [
        if (module.error.isNotEmpty)
          Text(module.error, style: TextStyle(color: colors.error))
        else ...[
          if (module.description.isNotEmpty)
            Text(
              module.description,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ],
      active: enabled,
      trailing: television
          ? null
          : FocusRing(
              radius: 20,
              child: SizedBox(
                width: 64,
                height: 44,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: AppSwitch(value: enabled, onChanged: onToggle),
                ),
              ),
            ),
      onTap: onDetails,
      leading: [
        if (!television && sourceAccountAvailable(module.id))
          // 登录行右边留出和卸载行图标等宽的占位，两个按钮
          // 左右边缘对齐，不再一个整宽一个靠左错位。
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: SourceAccountButton(
                  key: ValueKey(module.id),
                  source: module.id,
                  sourceName: module.name,
                  admin: admin,
                  revision: revision,
                  style: _cardButton(colors),
                ),
              ),
              const _ButtonRowSpacer(),
              if (update != null) const _ButtonRowSpacer(),
            ],
          ),
      ],
      actions: television
          ? const []
          : [
              Row(
                spacing: 6,
                children: [
                  Expanded(
                    child: FocusRing(
                      radius: 20,
                      // 窄到放不下图标+文字时只留文字单行显示，
                      // 不让「更新」换行被挡住。
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final showIcon = constraints.maxWidth >= 62;
                          final label = Text(
                            update != null ? tr('更新') : tr('卸载'),
                            maxLines: 1,
                            softWrap: false,
                          );
                          final style = _cardButton(
                            colors,
                            primary: update != null,
                          );
                          final onPressed = update != null
                              ? onUpdate
                              : onUninstall;
                          // 窄到不显示图标时用无图标按钮：tonalIcon
                          // 配 SizedBox.shrink 仍留图标-文字间距，
                          // 文字被顶偏、左边空得多右边空得少。
                          return showIcon
                              ? FilledButton.tonalIcon(
                                  style: style,
                                  onPressed: onPressed,
                                  icon: Icon(
                                    update != null
                                        ? Icons.cloud_upload_outlined
                                        : Icons.delete_outline_rounded,
                                  ),
                                  label: label,
                                )
                              : FilledButton.tonal(
                                  style: style,
                                  onPressed: onPressed,
                                  child: label,
                                );
                        },
                      ),
                    ),
                  ),
                  FocusRing(
                    radius: 20,
                    child: IconButton.filledTonal(
                      visualDensity: VisualDensity.compact,
                      tooltip: tr('导出'),
                      onPressed: onExport,
                      icon: const Icon(Icons.ios_share_rounded),
                    ),
                  ),
                  if (update != null)
                    FocusRing(
                      radius: 20,
                      child: IconButton.filledTonal(
                        visualDensity: VisualDensity.compact,
                        tooltip: tr('卸载'),
                        onPressed: onUninstall,
                        icon: const Icon(Icons.delete_outline_rounded),
                      ),
                    ),
                ],
              ),
            ],
    );
    return television && !enabled ? Opacity(opacity: 0.4, child: card) : card;
  }
}

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
    this.installedVersion,
    this.selecting = false,
    this.selected = false,
    this.onToggleSelect,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final VoidCallback? onInstall;
  final String? installedVersion;
  final bool selecting;
  final bool selected;
  final VoidCallback? onToggleSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final installable = installedVersion == null;
    final card = _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      version: entry.version,
      id: entry.id,
      body: [
        Text(
          entry.owner == 'Mnyyds' ? tr('Mnyyds 的模块') : tr('原仓库的模块'),
          style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
        ),
        if (entry.description.isNotEmpty)
          Text(entry.description, maxLines: 3, overflow: TextOverflow.ellipsis),
        if (records != null)
          Text(
            tr('待恢复：{0}', [records]),
            style: TextStyle(color: colors.primary),
          ),
      ],
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            style: _cardButton(
              colors,
              primary:
                  installedVersion == null ||
                  isNewerModuleVersion(entry.version, installedVersion!),
            ),
            // 已装且仓库版本相同或更低：只显示已安装，不给更新按钮；
            // 仓库版本严格更高才显示更新，未装显示安装。
            onPressed:
                installedVersion != null &&
                    !isNewerModuleVersion(entry.version, installedVersion!)
                ? null
                : onInstall,
            icon: Icon(
              installedVersion != null &&
                      !isNewerModuleVersion(entry.version, installedVersion!)
                  ? Icons.check_circle_outline_rounded
                  : Icons.download_rounded,
            ),
            label: Text(
              installedVersion == null
                  ? tr('安装')
                  : isNewerModuleVersion(entry.version, installedVersion!)
                  ? tr('更新')
                  : tr('已安装'),
            ),
          ),
        ),
      ],
    );
    if (!selecting) return card;
    return Stack(
      children: [
        card,
        Positioned.fill(
          child: Material(
            color: selected
                ? colors.primary.withValues(alpha: .12)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(20),
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: installable ? onToggleSelect : null,
            ),
          ),
        ),
        Positioned(
          top: 6,
          right: 6,
          child: IgnorePointer(
            child: Icon(
              !installable
                  ? Icons.check_circle_rounded
                  : selected
                  ? Icons.check_circle_rounded
                  : Icons.radio_button_unchecked_rounded,
              color: selected || !installable
                  ? colors.primary
                  : colors.onSurfaceVariant,
              size: 26,
            ),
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
    if (!adult) return Text(text);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(child: Text(text)),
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
  const _ModuleDetails({
    required this.module,
    required this.install,
    this.notes = const [],
  });
  final SourceModule module;
  final bool install;
  final List<Widget> notes;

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
          ...notes,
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

class _LocalModulesDialog extends StatefulWidget {
  const _LocalModulesDialog({required this.modules, required this.failures});
  final List<SourceModule> modules;
  final List<String> failures;

  @override
  State<_LocalModulesDialog> createState() => _LocalModulesDialogState();
}

class _LocalModulesDialogState extends State<_LocalModulesDialog> {
  // 默认全选，取消勾选的就是不安装的。
  late final _selected = {for (final module in widget.modules) module.id};

  List<SourceModule> get _chosen => [
    for (final module in widget.modules)
      if (_selected.contains(module.id)) module,
  ];

  Widget _row(SourceModule module, ColorScheme colors, {bool bold = false}) {
    final checked = _selected.contains(module.id);
    return Row(
      spacing: 4,
      children: [
        Checkbox(
          value: checked,
          visualDensity: VisualDensity.compact,
          onChanged: (value) => setState(() {
            if (value == true) {
              _selected.add(module.id);
            } else {
              _selected.remove(module.id);
            }
          }),
        ),
        Expanded(
          child: InkWell(
            onTap: () => setState(() {
              if (checked) {
                _selected.remove(module.id);
              } else {
                _selected.add(module.id);
              }
            }),
            child: Text(
              '${module.name} · ${module.version}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: bold ? FontWeight.w700 : null,
                color: checked ? null : colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
        if (module.installed) Text(tr('更新')),
        if (module.adult)
          Text(tr('限制级'), style: TextStyle(color: colors.error)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final modules = widget.modules;
    final failures = widget.failures;
    final adult = _chosen.where((module) => module.adult).length;
    return AlertDialog(
      title: Text(tr('安装 {0} 个站源？', [_selected.length])),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text(tr('勾选的会逐个安装并启用，取消勾选的不安装。')),
            Row(
              spacing: 8,
              children: [
                Text(tr('已选 {0}/{1}', [_selected.length, modules.length])),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(
                    () => _selected.addAll(modules.map((m) => m.id)),
                  ),
                  child: Text(tr('全选')),
                ),
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: Text(tr('全不选')),
                ),
              ],
            ),
            // 大批量（几百个）只列名称一行一个，不铺每个的域名，
            // 否则确认框长到没法看；少量时保持域名明细。
            if (modules.length > 20)
              for (final module in modules) _row(module, colors)
            else
              for (final module in modules) ...[
                _row(module, colors, bold: true),
                Text(
                  module.hosts.isEmpty ? tr('无') : module.hosts.join('\n'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (describeDynamicHostPolicy(module) case final policy
                    when policy.isNotEmpty)
                  Text(policy, style: TextStyle(color: colors.error)),
              ],
            if (adult > 0)
              Text(
                tr('包含 {0} 个限制级站源。', [adult]),
                style: TextStyle(color: colors.error),
              ),
            if (failures.isNotEmpty)
              Text(
                tr('{0} 个失败：{1}', [
                  failures.length,
                  [
                    ...failures.take(20),
                    if (failures.length > 20) tr('…等 {0} 个', [failures.length]),
                  ].join(tr('；')),
                ]),
                style: TextStyle(color: colors.error),
              ),
            Text(tr('安装失败的会跳过，完成后提示结果。')),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.pop(context, _chosen),
            child: Text(
              _selected.length == modules.length
                  ? tr('全部安装')
                  : tr('安装所选 {0} 个', [_selected.length]),
            ),
          ),
        ),
      ],
    );
  }
}

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({
    required this.module,
    required this.install,
    this.onExport,
  });
  final SourceModule module;
  final bool install;
  final VoidCallback? onExport;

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
        if (onExport != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onExport,
              icon: const Icon(Icons.ios_share_rounded),
              label: Text(tr('导出')),
            ),
          ),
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

class _ModuleMenu extends StatelessWidget {
  const _ModuleMenu({
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.onUpdate,
    required this.onExport,
    required this.onUninstall,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final VoidCallback? onUpdate;
  final VoidCallback? onExport;
  final VoidCallback? onUninstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final toggle = onToggle;
    return AlertDialog(
      title: Text(module.name),
      content: _ModuleDetails(
        module: module,
        install: false,
        notes: [
          if (module.error.isNotEmpty)
            Text(module.error, style: TextStyle(color: colors.error)),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ),
      actions: [
        if (sourceAccountAvailable(module.id))
          SourceAccountButton(
            source: module.id,
            sourceName: module.name,
            admin: admin,
          ),
        if (update != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onUpdate,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: Text(tr('更新')),
            ),
          ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            onPressed: onExport,
            icon: const Icon(Icons.ios_share_rounded),
            label: Text(tr('导出')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: toggle == null,
            onPressed: onUninstall,
            icon: const Icon(Icons.delete_outline_rounded),
            label: Text(tr('卸载')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: true,
            onPressed: toggle == null ? null : () => toggle(!enabled),
            icon: Icon(
              enabled
                  ? Icons.block_rounded
                  : Icons.check_circle_outline_rounded,
            ),
            label: Text(enabled ? tr('禁用') : tr('启用')),
          ),
        ),
      ],
    );
  }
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

/// 列表项间距标记：[_ModulesPageState._list] 的 separator
/// 按此值取与下一项的间距，自身不改变子级布局。
class _Spaced extends StatelessWidget {
  const _Spaced(this.spacing, this.child);
  final double spacing;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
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
