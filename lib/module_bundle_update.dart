import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'app_language.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'local_store.dart';
import 'module_category.dart';
import 'source_modules.dart';
import 'ui/modules/module_bundle.dart';
import 'ui/modules/module_install.dart';

/// 个人仓库里的模块整包清单（modules-latest.json）。
///
/// 形态：
/// ```json
/// {"format":"candy-module-pack","bundle":"guoapp-modules-optimized.zip",
///  "count":156,"modules":{"<id>":{"version":"1.0.0","name":"...","file":"..."}}}
/// ```
/// 清单只报版本，真正下载的是那一个整包 zip，装的时候复用既有的
/// 整包安装（bundle.json + modules/*.zip），一条路不分叉。
/// 一个模块来源。默认是用户自己的仓库，也可以额外挂别人的仓库：
/// 别人的版本更高时，「可更新」列表里就会出现它，并且从那个仓库下载。
class ModuleBundleSource {
  const ModuleBundleSource({
    required this.label,
    required this.hosts,
    this.indexUrl = '',
    this.kind = ModuleSourceKind.bundle,
  });

  /// 显示在列表上的来源名，例如「个人仓库」或「someone/guoapp」。
  final String label;

  /// 依次尝试的 base 地址，全部以 / 结尾。
  final List<String> hosts;

  /// 命中的逐模块索引地址（index 型）；bundle 型为空。
  final String indexUrl;

  /// 该来源识别到的清单形态。
  final ModuleSourceKind kind;

  ModuleBundleSource copyWith({
    String? label,
    List<String>? hosts,
    String? indexUrl,
    ModuleSourceKind? kind,
  }) =>
      ModuleBundleSource(
        label: label ?? this.label,
        hosts: hosts ?? this.hosts,
        indexUrl: indexUrl ?? this.indexUrl,
        kind: kind ?? this.kind,
      );

  /// 自己的仓库。仓库已经从 guoapp 改名成 gapp2f9c：一来名字里没有
  /// 「guoapp」，别人那套按仓库名搜索的自动发现就命中不了；二来 GitHub 对
  /// 改名后的旧地址会 301 跳转，所以旧地址留在最后当兜底，老版本 App 也不会断。
  static const own = ModuleBundleSource(
    label: '个人仓库',
    hosts: [
      'https://cdn.jsdelivr.net/gh/11111155551/gapp2f9c@main/',
      'https://raw.githubusercontent.com/11111155551/gapp2f9c/main/',
      'https://gh-proxy.com/https://raw.githubusercontent.com/11111155551/gapp2f9c/main/',
      'https://raw.githubusercontent.com/11111155551/guoapp/main/',
      'https://cdn.jsdelivr.net/gh/11111155551/guoapp@main/',
    ],
  );

  /// 把用户填的东西变成来源：支持 owner/repo、owner/repo/分支，
  /// 也支持直接贴一个以 / 结尾的仓库地址。
  static ModuleBundleSource? parse(String input) {
    var text = input.trim();
    if (text.isEmpty) return null;
    if (text.startsWith('http://') || text.startsWith('https://')) {
      final cut = text.indexOf('modules-latest.json');
      if (cut > 0) {
        text = text.substring(0, cut);
      }
      if (!text.endsWith('/')) text = '$text/';
      if (!text.endsWith('/modules/') && text.endsWith('/')) {
        // 原样使用
      }
      return ModuleBundleSource(
        label: text.replaceFirst(RegExp(r'^https?://'), '').split('/').first,
        hosts: [text],
      );
    }
    final parts = [
      for (final part in text.split('/'))
        if (part.trim().isNotEmpty) part.trim(),
    ];
    if (parts.length < 2) return null;
    final owner = parts[0];
    final repo = parts[1];
    final branch = parts.length > 2 ? parts[2] : 'main';
    return ModuleBundleSource(
      label: '$owner/$repo',
      hosts: [
        'https://cdn.jsdelivr.net/gh/$owner/$repo@$branch/',
        'https://raw.githubusercontent.com/$owner/$repo/$branch/',
        'https://gh-proxy.com/https://raw.githubusercontent.com/$owner/$repo/$branch/',
      ],
    );
  }
}

/// 模块清单形态：bundle 为整包清单（candy-module-pack），index 为逐模块索引。
enum ModuleSourceKind { bundle, indexed }

class ModuleBundleManifest {
  const ModuleBundleManifest({
    required this.bundle,
    required this.entries,
  });

  final String bundle;
  final Map<String, ModuleBundleEntry> entries;

  static ModuleBundleManifest? parse(Object? source) {
    if (source is! Map) return null;
    if (source['format'] != 'candy-module-pack') return null;
    final bundle = '${source['bundle'] ?? ''}'.trim();
    if (bundle.isEmpty) return null;
    final raw = source['modules'];
    if (raw is! Map) return null;
    final entries = <String, ModuleBundleEntry>{};
    for (final item in raw.entries) {
      final id = '${item.key}'.trim();
      if (id.isEmpty) continue;
      final value = item.value;
      if (value is! Map) continue;
      entries[id] = ModuleBundleEntry(
        name: '${value['name'] ?? id}',
        version: '${value['version'] ?? ''}',
        file: '${value['file'] ?? ''}',
        description: '${value['description'] ?? ''}',
        adult: value['adult'] == true,
        api: value['api'] is int ? value['api'] as int : 1,
        category: '${value['category'] ?? '其他'}',
      );
    }
    if (entries.isEmpty) return null;
    return ModuleBundleManifest(bundle: bundle, entries: entries);
  }
}

class ModuleBundleEntry {
  const ModuleBundleEntry({
    required this.name,
    required this.version,
    required this.file,
    this.description = '',
    this.adult = false,
    this.api = 1,
    this.category = '其他',
  });
  final String name;
  final String version;

  /// 整包里的文件名（modules/ 下面那个 zip 的名字）。
  final String file;
  final String description;
  final bool adult;
  final int api;
  final String category;
}

/// 一次比对的结论：报给界面的数字 + 真正要装的文件名。
class _ModuleBundlePlan {
  const _ModuleBundlePlan(this.report, this.files);
  final ModuleBundleReport report;
  final Set<String> files;
}

/// 一次同步的结果，直接喂给界面提示。
class ModuleBundleReport {
  const ModuleBundleReport({
    required this.total,
    required this.newModules,
    required this.updated,
    required this.installed,
    required this.skipped,
  });

  /// 清单里的模块总数。
  final int total;

  /// 本地没装、可以新增的个数。
  final int newModules;

  /// 本地已装但版本更旧、可以升级的个数。
  final int updated;

  /// 实际装成功的个数。
  final int installed;

  /// 失败或跳过的个数。
  final int skipped;

  int get pending => newModules + updated;

  String describe({required bool installedNow}) {
    if (total == 0) return tr('仓库清单是空的');
    if (pending == 0) return tr('已是最新：{0} 个模块都对得上仓库版本', [total]);
    if (!installedNow) {
      return tr('发现 {0} 个可更新（新增 {1}、升级 {2}），共 {3} 个', [
        pending,
        newModules,
        updated,
        total,
      ]);
    }
    final tail = skipped > 0 ? tr('，{0} 个失败', [skipped]) : '';
    return tr('已更新 {0} 个模块（新增 {1}、升级 {2}）{3}', [
      installed,
      newModules,
      updated,
      tail,
    ]);
  }
}

/// 模块整包联网更新：拉清单 → 比对版本 → 下整包 → 走整包安装。
///
/// 和 [ModuleAutoUpdate] 的区别：那个逐个模块从 index.json 拉，
/// 这里一次拉一个整包，适合把上百个模块放在同一个仓库根目录托管。
abstract final class ModuleBundleUpdate {
  /// 额外挂的模块源（用户自己加的别人仓库），存在偏好里，一行一个。
  static const extraSourcesKey = 'moduleBundle.extraSources.v1';

  /// 自动扫描别人的仓库。默认开：fork 了本仓库、并且放了模块清单的，
  /// 都会被自动拉进来比对版本，用户不用记地址。
  static const autoDiscoverKey = 'moduleBundle.autoDiscover.v1';

  static const _ownSlug = '11111155551/gapp2f9c';
  static var _discovered = const <ModuleBundleSource>[];
  static var _discoveredAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 上一次扫描到的别人的仓库，给界面展示用。
  static List<ModuleBundleSource> get discovered => _discovered;

  static const manifestPath = 'modules-latest.json';
  static const _indexPaths = [
    'module-store/index.json',
    'modules/index.json',
    'index.json',
  ];
  static const _lastRunKey = 'moduleBundleUpdate.lastRun.v1';
  static const _interval = Duration(hours: 6);
  static const _maxBytes = 64 * 1024 * 1024;

  static var _running = false;
  static var lastReport = const ModuleBundleReport(
    total: 0,
    newModules: 0,
    updated: 0,
    installed: 0,
    skipped: 0,
  );

  static bool get running => _running;

  /// 手动触发：检查并直接安装。
  static Future<ModuleBundleReport> sync(
    AppRepository repository,
    LocalStore store,
  ) async {
    if (_running) throw AppFailure(tr('正在同步，稍等'));
    if (store.locked) throw AppFailure(tr('设备已锁定'));
    _running = true;
    try {
      final manifest = await _loadManifestFrom(ModuleBundleSource.own.hosts);
      final plan = await _plan(repository, manifest);
      final report = plan.report;
      lastReport = report;
      if (report.pending == 0) return report;
      final installed = await _install(
        repository,
        store,
        plan.files,
        {
          for (final file in plan.files)
            file: ModuleBundleSource.own.hosts,
        },
        {
          for (final entry in manifest.entries.values)
            if (entry.file.isNotEmpty) entry.file: manifest.bundle,
        },
      );
      final done = ModuleBundleReport(
        total: report.total,
        newModules: report.newModules,
        updated: report.updated,
        installed: installed,
        skipped: report.pending - installed,
      );
      lastReport = done;
      DiaryService.add(
        '[Modules] 整包更新完成：装 ${done.installed}，跳过 ${done.skipped}',
      );
      return done;
    } finally {
      _running = false;
    }
  }

  /// 启动后的静默检查：按 6 小时节流，只装不打扰。
  static Future<int> autoStart(AppRepository repository, LocalStore store) async {
    if (_running) return 0;
    if (!store.moduleAutoUpdate || store.locked) return 0;
    final preferences = store.preferences;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = preferences.getInt(_lastRunKey) ?? 0;
    if (now - last < _interval.inMilliseconds) return 0;
    try {
      await preferences.setInt(_lastRunKey, now);
    } catch (_) {}
    try {
      final report = await sync(repository, store);
      return report.installed;
    } catch (_) {
      return 0;
    }
  }

  /// 三个镜像的 CDN 缓存不会同时过期（jsDelivr 边缘节点尤其），
  /// 先到先得会让 App 拿到旧清单、看着「已是最新」其实落后。
  /// 所以把能拉到的清单都拉一遍，取模块条目最多的那份。
  /// 只拉清单、不安装：把「哪几条能更新」摊开给用户自己挑。
  ///
  /// 与 [sync] 的区别是它一定会装、而且一次装完；这里只返回候选，
  /// 真正下载走 [installPicked]，用户可以只更新其中几条。
  static Future<List<ModuleBundlePending>> pending(
    AppRepository repository, {
    List<ModuleBundleSource> extras = const [],
    bool autoDiscover = false,
  }) async {
    final sources = <ModuleBundleSource>[
      ModuleBundleSource.own,
      ...extras,
      if (autoDiscover) ...await discover(repository),
    ];
    List<SourceModule> installed;
    try {
      installed = await repository.modules();
    } catch (_) {
      installed = const [];
    }
    final versions = {
      for (final module in installed)
        if (module.id.isNotEmpty) module.id: module.version,
    };
    // 所有来源一起拉，同一个模块取版本最高的那份（同版本时以先到的为准，
    // 也就是自己的仓库优先）。
    final best = <String, ModuleBundlePending>{};
    for (final source in sources) {
      // 逐模块索引来源：拉 index.json 条目，安装走索引那条路。
      if (source.kind == ModuleSourceKind.indexed && source.indexUrl.isNotEmpty) {
        ModuleStore index = const ModuleStore([]);
        try {
          index = await repository.moduleIndex(url: source.indexUrl);
        } catch (_) {
          continue;
        }
        for (final entry in index.entries) {
          final current = versions[entry.id];
          final candidate = ModuleBundlePending(
            id: entry.id,
            name: entry.name,
            file: '',
            bundle: source.indexUrl,
            localVersion: current ?? '',
            remoteVersion: entry.version,
            isNew: current == null,
            hasUpdate:
                current == null ||
                _compareVersion(entry.version, current) > 0,
            sourceLabel: source.label,
            hosts: source.hosts,
            entry: entry,
            indexUrl: source.indexUrl,
            category: moduleCategoryOf(
              name: entry.name,
              description: entry.description,
              adult: entry.adult,
            ),
            description: entry.description,
            adult: entry.adult,
          );
          final previous = best[entry.id];
          if (previous == null ||
              _compareVersion(candidate.remoteVersion, previous.remoteVersion) >
                  0) {
            best[entry.id] = candidate;
          }
        }
        continue;
      }
      // 整包清单来源（candy-module-pack）。
      final manifest = await _tryLoadManifest(source);
      if (manifest == null) continue;
      for (final entry in manifest.entries.entries) {
        if (entry.value.file.isEmpty) continue;
        final current = versions[entry.key];
        final candidate = ModuleBundlePending(
          id: entry.key,
          name: entry.value.name,
          file: entry.value.file,
          bundle: manifest.bundle,
          localVersion: current ?? '',
          remoteVersion: entry.value.version,
          isNew: current == null,
          hasUpdate:
              current == null ||
              _compareVersion(entry.value.version, current) > 0,
          sourceLabel: source.label,
          hosts: source.hosts,
          category: moduleCategoryOf(
            name: entry.value.name,
            description: entry.value.description,
            adult: entry.value.adult,
          ),
          description: entry.value.description,
          adult: entry.value.adult,
        );
        final previous = best[entry.key];
        if (previous == null ||
            _compareVersion(candidate.remoteVersion, previous.remoteVersion) >
                0) {
          best[entry.key] = candidate;
        }
      }
    }
    if (best.isEmpty) {
      throw AppFailure(tr('模块仓库连不上，一个源都没拉到清单'));
    }
    final out = best.values.toList();
    // 要更新的排最前面（新增的再靠前），已经是最新的沉到后面
    out.sort((a, b) {
      if (a.hasUpdate != b.hasUpdate) return a.hasUpdate ? -1 : 1;
      if (a.isNew != b.isNew) return a.isNew ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  /// 自动找别人的模块仓库，不需要用户记地址：
  /// ① 先列直接 fork 了本仓库的；
  /// ② 再全网搜一遍名字里带 guoapp、或 README 里提到 candy-module-pack 的仓库
  ///    （独立仓库不会出现在 fork 列表里，只能靠搜）；
  /// ③ 逐个探测根目录有没有 modules-latest.json，只留真有清单的。
  /// 未认证的 GitHub API 每小时 60 次（搜索 10 次/分钟），所以结果缓存半小时。
  static Future<List<ModuleBundleSource>> discover(
    AppRepository repository, {
    bool force = false,
  }) async {
    if (!force &&
        DateTime.now().difference(_discoveredAt) <
            const Duration(minutes: 30)) {
      return _discovered;
    }
    final candidates = <String>{};
    try {
      final decoded = jsonDecode(
        utf8.decode(
          await _get(
            'https://api.github.com/repos/$_ownSlug/forks'
            '?per_page=30&sort=newest',
          ),
        ),
      );
      if (decoded is List) {
        for (final item in decoded) {
          final slug = _repoSlug(item);
          if (slug != null) candidates.add(slug);
        }
      }
    } catch (_) {
      // 列 fork 失败不影响搜索那条路
    }
    for (final query in const [
      'guoapp in:name',
      '"candy-module-pack" in:readme',
      'module-store in:name',
      'candy in:name',
      'xg-modules in:readme',
    ]) {
      try {
        final decoded = jsonDecode(
          utf8.decode(
            await _get(
              'https://api.github.com/search/repositories'
              '?q=${Uri.encodeQueryComponent(query)}&per_page=20&sort=updated',
            ),
          ),
        );
        if (decoded is Map && decoded['items'] is List) {
          for (final item in decoded['items'] as List) {
            final slug = _repoSlug(item);
            if (slug != null) candidates.add(slug);
          }
        }
      } catch (_) {
        // 搜索被限流就跳过这一路，下次再试
      }
    }
    candidates.remove(_ownSlug);
    final found = <ModuleBundleSource>[];
    await Future.wait([
      for (final slug in candidates.take(12))
        () async {
          final probed = await _probeSource(repository, slug);
          if (probed != null) found.add(probed);
        }(),
    ]);
    found.sort((a, b) => a.label.compareTo(b.label));
    _discovered = found;
    _discoveredAt = DateTime.now();
    return found;
  }

  /// 探测一个候选仓库：先找逐模块索引（多个常见路径），再找整包清单。
  /// 命中任一即返回带来源标记的 source；都没有返回 null。
  static Future<ModuleBundleSource?> _probeSource(
    AppRepository repository,
    String slug,
  ) async {
    final source = ModuleBundleSource.parse(slug);
    if (source == null) return null;
    for (final host in source.hosts) {
      for (final path in _indexPaths) {
        final url = '$host$path';
        try {
          final index = await repository.moduleIndex(url: url);
          if (index.entries.isNotEmpty) {
            return source.copyWith(indexUrl: url, kind: ModuleSourceKind.indexed);
          }
        } catch (_) {
          // 该路径拉不到就试下一条
        }
      }
    }
    final manifest = await _tryLoadManifest(source);
    if (manifest != null && manifest.entries.isNotEmpty) return source;
    return null;
  }

  /// 从 GitHub 的仓库对象里取 owner/repo/默认分支。
  static String? _repoSlug(Object? item) {
    if (item is! Map) return null;
    final owner = item['owner'];
    final login = owner is Map ? '${owner['login'] ?? ''}' : '';
    final name = '${item['name'] ?? ''}';
    final branch = '${item['default_branch'] ?? 'main'}';
    final trimmed = login.trim();
    final repo = name.trim();
    if (trimmed.isEmpty || repo.isEmpty) return null;
    return '$trimmed/$repo/${branch.trim().isEmpty ? 'main' : branch.trim()}';
  }

  /// 只安装选中的那几条，其余模块一律不动。
  static Future<int> installPicked(
    AppRepository repository,
    LocalStore store,
    List<ModuleBundlePending> picked,
  ) async {
    if (picked.isEmpty) return 0;

    // 逐模块索引条目：按索引地址分组，走索引安装那条路。
    final indexedByUrl = <String, List<ModuleIndexEntry>>{};
    final bundlePicked = <ModuleBundlePending>[];
    for (final item in picked) {
      if (item.file.isEmpty && item.entry != null) {
        indexedByUrl.putIfAbsent(item.indexUrl, () => []).add(item.entry!);
      } else {
        bundlePicked.add(item);
      }
    }

    var installed = 0;
    for (final entry in indexedByUrl.entries) {
      final result = await installIndexedModules(
        repository,
        store,
        entry.value,
        indexUrl: entry.key,
      );
      installed += result.succeeded;
    }

    if (bundlePicked.isNotEmpty) {
      final files = <String>{
        for (final item in bundlePicked)
          if (item.file.isNotEmpty) item.file,
      };
      installed += await _install(
        repository,
        store,
        files,
        {
          for (final item in bundlePicked)
            if (item.file.isNotEmpty) item.file: item.hosts,
        },
        {
          for (final item in bundlePicked)
            if (item.file.isNotEmpty) item.file: item.bundle,
        },
      );
    }

    DiaryService.add('[Modules] 选择性更新：装 $installed / ${picked.length}');
    return installed;
  }

  /// 从指定来源拉清单；拉不到返回 null（多源合并时允许某个源掉线）。
  static Future<ModuleBundleManifest?> _tryLoadManifest(
    ModuleBundleSource source,
  ) async {
    try {
      return await _loadManifestFrom(source.hosts);
    } catch (_) {
      return null;
    }
  }

  static Future<ModuleBundleManifest> _loadManifestFrom(
    List<String> hosts,
  ) async {
    Object? last;
    ModuleBundleManifest? best;
    for (final host in hosts) {
      try {
        final bytes = await _get('$host$manifestPath');
        final decoded = jsonDecode(utf8.decode(bytes));
        final manifest = ModuleBundleManifest.parse(decoded);
        if (manifest == null) throw const FormatException('清单格式不认识');
        if (best == null || manifest.entries.length > best.entries.length) {
          best = manifest;
        }
      } catch (error) {
        last = error;
      }
    }
    if (best != null) return best;
    throw AppFailure(tr('模块仓库连不上：{0}', ['$last']));
  }

  static Future<_ModuleBundlePlan> _plan(
    AppRepository repository,
    ModuleBundleManifest manifest,
  ) async {
    List<SourceModule> installed;
    try {
      installed = await repository.modules();
    } catch (_) {
      installed = const [];
    }
    final versions = {
      for (final module in installed)
        if (module.id.isNotEmpty) module.id: module.version,
    };
    var fresh = 0;
    var stale = 0;
    final files = <String>{};
    for (final entry in manifest.entries.entries) {
      final current = versions[entry.key];
      final newer = current == null || _compareVersion(entry.value.version, current) > 0;
      if (!newer) continue;
      if (current == null) {
        fresh += 1;
      } else {
        stale += 1;
      }
      if (entry.value.file.isNotEmpty) files.add(entry.value.file);
    }
    return _ModuleBundlePlan(
      ModuleBundleReport(
        total: manifest.entries.length,
        newModules: fresh,
        updated: stale,
        installed: 0,
        skipped: 0,
      ),
      files,
    );
  }

  static Future<int> _install(
    AppRepository repository,
    LocalStore store,
    Set<String> files,
    Map<String, List<String>> hostsByFile,
    Map<String, String> bundleByFile,
  ) async {
    Object? last;
    // 先按单模块挨个下：一个模块也就几十 KB，比 2 MB 的整包快得多，
    // 而且一条失败只丢一条——以前整包一旦解析不出来，整批一起完蛋。
    var singleDone = 0;
    var attempted = 0;
    for (final file in files) {
      if (file.isEmpty) continue;
      attempted += 1;
      final hosts = hostsByFile[file] ?? ModuleBundleSource.own.hosts;
      for (final host in hosts) {
        try {
          final bytes = await _get('${host}modules/$file');
          singleDone += await installModuleArchiveBytes(
            repository,
            store,
            bytes,
            name: file,
          );
          break;
        } catch (error) {
          last = error;
        }
      }
    }
    if (singleDone > 0) return singleDone;
    if (attempted == 0) return 0;
    // 单模块一个都没装上，退回「下整包再挑」的老路
    for (final file in files) {
      final bundle = bundleByFile[file] ?? '';
      if (bundle.isEmpty) continue;
      final hosts = hostsByFile[file] ?? ModuleBundleSource.own.hosts;
      for (final host in hosts) {
        Uint8List bytes;
        try {
          bytes = await _get('$host$bundle');
        } catch (error) {
          last = error;
          continue;
        }
        // 只装清单里真正更新的那几个：整包全装会把别人更新到更高版本的
        // 同名模块盖回旧版，等于偷偷降级。
        final items = parseModuleBundle(bytes);
        if (items != null) {
          var done = 0;
          for (final item in items) {
            if (!files.contains(item.name)) continue;
            try {
              done += await installModuleArchiveBytes(
                repository,
                store,
                item.bytes,
                name: item.name,
              );
            } catch (error) {
              last = error;
            }
          }
          if (done > 0) return done;
        }
        try {
          return await installModuleArchiveBytes(
            repository,
            store,
            bytes,
            name: bundle,
          );
        } catch (error) {
          last = error;
        }
      }
    }
    throw AppFailure(tr('模块整包下载或安装失败：{0}', ['$last']));
  }

  static Future<Uint8List> _get(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.userAgentHeader, 'guoapp-module-update');
      final response = await request.close().timeout(const Duration(seconds: 25));
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw AppFailure(tr('HTTP {0}', [response.statusCode]));
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 25))) {
        builder.add(chunk);
        if (builder.length > _maxBytes) throw AppFailure(tr('文件过大，已中止'));
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) throw AppFailure(tr('拿到的是空文件'));
      return bytes;
    } finally {
      client.close(force: true);
    }
  }

  /// 版本比较：按 . 与 - 切段，数字段比数值，其余比字符串。
  static int _compareVersion(String left, String right) {
    final a = _segments(left);
    final b = _segments(right);
    final length = a.length > b.length ? a.length : b.length;
    for (var index = 0; index < length; index += 1) {
      final x = index < a.length ? a[index] : '';
      final y = index < b.length ? b[index] : '';
      final nx = int.tryParse(x);
      final ny = int.tryParse(y);
      if (nx != null && ny != null) {
        if (nx != ny) return nx.compareTo(ny);
        continue;
      }
      if (x == y) continue;
      if (x.isEmpty) return -1;
      if (y.isEmpty) return 1;
      return x.compareTo(y);
    }
    return 0;
  }

  static List<String> _segments(String version) => version
      .trim()
      .replaceAll(RegExp(r'^[vV]'), '')
      .split(RegExp(r'[.+-]'))
      .where((part) => part.isNotEmpty)
      .toList();
}
/// 清单里一条「可以更新」的模块：本地版本 → 云端版本。
class ModuleBundlePending {
  ModuleBundlePending({
    required this.id,
    required this.name,
    required this.file,
    required this.bundle,
    required this.localVersion,
    required this.remoteVersion,
    required this.isNew,
    this.hasUpdate = true,
    this.sourceLabel = '个人仓库',
    this.entry,
    this.indexUrl = '',
    this.category = '其他',
    this.description = '',
    this.adult = false,
    List<String>? hosts,
  }) : hosts = hosts ?? ModuleBundleSource.own.hosts;

  final String id;
  final String name;

  /// 整包里对应的文件名。
  final String file;

  /// 整包文件名（下载地址的末段）；index 型条目存索引地址。
  final String bundle;

  /// 本地已装版本；没装过时为空串。
  final String localVersion;
  final String remoteVersion;

  /// 本地还没有这个模块（属于新增，不是升级）。
  final bool isNew;

  /// 云端版本比本地新（false 表示已经是最新，只做展示）。
  final bool hasUpdate;

  /// 这个版本来自哪个源（个人仓库 / 别人仓库）。
  final String sourceLabel;

  /// 下载这个模块要用的镜像地址（以 / 结尾）。
  final List<String> hosts;

  /// 逐模块索引条目；bundle 型条目为 null。
  final ModuleIndexEntry? entry;

  /// 逐模块索引地址（index 型）。
  final String indexUrl;

  /// 内容分类（影视/AI/日系/...）。
  final String category;
  final String description;
  final bool adult;
}
