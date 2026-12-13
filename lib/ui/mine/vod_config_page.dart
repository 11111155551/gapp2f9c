import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../android_spiders.dart';
import '../../app_language.dart';
import '../../catvod_configs.dart';
import '../../core_bridge.dart';
import '../../local_resources.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../smart_load.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../modules/module_install.dart';
import '../settings/settings_rows.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 影视配置（参考 FongMi 设置里的点播接口）：只有一个当前接口。
/// 输入 FongMi 影视接口地址（或粘贴配置 JSON）载入，接口里的站点
/// 由内置 Python / JS 引擎运行；下面是这个接口对应的站点，
/// 只能启用/禁止。换接口后旧接口的站点消失、不保留。
class VodConfigPage extends StatefulWidget {
  const VodConfigPage({super.key, required this.store, this.embedded = false});
  final LocalStore store;

  /// 内嵌在模块页「影视配置」页签时为 true：不套第二层
  /// AppBar（页签标题已标明），刷新接口按钮挪进按钮行。
  final bool embedded;

  @override
  State<VodConfigPage> createState() => _VodConfigPageState();
}

class _VodConfigPageState extends State<VodConfigPage> {
  final _controller = TextEditingController();
  List<SourceModule>? _sites;
  // 模块测速结果：id -> 毫秒；-1 测速中，-2 连不上。
  final Map<String, int> _speeds = <String, int>{};
  bool _speeding = false;
  List<CatvodSite> _unsupported = const [];
  List<String> _history = const [];
  LocalResourceScan? _localScan;
  String _error = '';
  var _busy = false;
  var _installing = false;
  var _cancelRequested = false;
  var _done = 0;
  var _total = 0;
  var _current = '';

  LocalStore get _store => widget.store;
  AppRepository get _repository => AppScope.of(context).repository;
  bool get _canManage => _store.profile.admin && !_store.locked && !_busy;

  /// 历史接口不列本地资源默认地址：它由「本地资源」按钮载入，
  /// 配置输入框保持空白、不显示这个地址。
  List<String> get _visibleHistory => [
    for (final address in _store.catvodImportHistory)
      if (!isLocalConfigUrl(address)) address,
  ];

  @override
  void initState() {
    super.initState();
    _history = _visibleHistory;
    // 当前接口是本地资源时输入框保持空白，不显示本机默认地址。
    _controller.text = isLocalConfigUrl(_store.vodConfigAddress)
        ? ''
        : _store.vodConfigAddress.isNotEmpty
        ? _store.vodConfigAddress
        : (_history.isEmpty ? '' : _history.first);
    _controller.addListener(_onInputChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _reloadLocalScan();
      await _reload();
      // 订阅站点静默刷新（Go 侧 24 小时节流），有更新再刷列表。
      if (_store.profile.admin && !_store.locked) {
        try {
          final items = await _repository.catvodRefresh(force: false);
          if (items.any((item) => item['updated'] == true)) await _reload();
        } catch (_) {}
      }
    });
  }

  void _onInputChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onInputChanged);
    _controller.dispose();
    super.dispose();
  }

  /// 当前接口的站点 = 已装爬虫站点，按配置顺序排。
  Future<void> _reload() async {
    try {
      final modules = await _repository.modules();
      final order = _store.sourceOrder;
      final sites =
          [
            for (final module in modules)
              if (module.isCatvod) module,
          ]..sort((a, b) {
            final ai = order.indexOf(a.id);
            final bi = order.indexOf(b.id);
            if (ai != bi) {
              if (ai < 0) return 1;
              if (bi < 0) return -1;
              return ai.compareTo(bi);
            }
            return a.name.compareTo(b.name);
          });
      if (mounted) setState(() => _sites = sites);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _reloadLocalScan() async {
    try {
      final scan = await scanLocalResources();
      if (mounted) setState(() => _localScan = scan);
    } catch (_) {}
  }

  void _show(String message) {
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggle(String siteId, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(siteId, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: siteId);
      }
      if (mounted) setState(() {});
    });
  }

  /// 载入接口：装新接口全部可运行站点，移除旧接口的站点。
  Future<void> _apply({LocalResourceScan? local, String? inputOverride}) async {
    final input = (inputOverride ?? _controller.text).trim();
    if (input.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final isUrl = input.startsWith('http://') || input.startsWith('https://');
      // 本地文件路径（选文件填入或手输）：相对 api/ext 以配置文件
      // 所在目录为基准，由核心解析；粘贴 JSON 无基准，相对路径
      // 站点会标注不支持。
      final isLocalFile =
          !isUrl &&
          (input.startsWith('/') ||
              input.startsWith('file://') ||
              input.startsWith('./') ||
              input.startsWith('../') ||
              RegExp(r'^[A-Za-z]:[\\/]').hasMatch(input));
      final sites = await _repository.catvodSites(
        url: isUrl || isLocalFile ? input : '',
        text: isUrl || isLocalFile ? '' : input,
      );
      if (!mounted) return;
      if (sites.isEmpty) {
        setState(() => _error = tr('这个接口没有站点，已保留当前接口'));
        return;
      }
      // 配置里 key 重复的站点只装第一份：同 id 并发安装会互相覆盖，
      // 计数/顺序也会重复。
      final seenIds = <String>{};
      final supported = [
        for (final site in sites)
          if (site.supported && seenIds.add(androidSpiderSiteId(site.key)))
            site,
      ];
      if (supported.isEmpty) {
        setState(() {
          _unsupported = sites;
          _error = tr('这个接口没有本机可运行的站点，已保留当前接口');
        });
        return;
      }
      final installedBefore = await _repository.modules();
      if (!mounted) return;
      setState(() {
        _installing = true;
        _cancelRequested = false;
        _done = 0;
        _total = supported.length;
        _current = '';
      });
      var succeeded = 0;
      final failures = <String>[];
      final marked = <String>[];
      var next = 0;
      // 6 路并发安装（同旧导入）：单站 90 秒超时跳过，失败不中断整批。
      Future<void> worker() async {
        while (!_cancelRequested) {
          final index = next++;
          if (index >= supported.length) return;
          final site = supported[index];
          if (mounted) setState(() => _current = site.name);
          try {
            final module = await _repository
                .prepareCatvod(site)
                .timeout(const Duration(seconds: 90));
            await applyModuleInstall(_repository, _store, module);
            succeeded++;
            if (module.error.isNotEmpty) {
              marked.add('${site.name}：${module.error}');
            }
          } on TimeoutException {
            failures.add('${site.name}：${tr('安装超时，已跳过')}');
          } catch (failure) {
            failures.add('${site.name}：$failure');
          }
          if (mounted) setState(() => _done++);
        }
      }

      await Future.wait([
        for (var i = 0; i < 6 && i < supported.length; i++) worker(),
      ]);
      if (!mounted) return;
      final cancelled = _cancelRequested && _done < supported.length;
      if (succeeded == 0) {
        // 全部失败不换接口：旧站点保留，免得一次坏接口清空。
        setState(
          () => _error = tr('接口载入失败，已保留当前接口：{0}', [
            failures.take(3).join(tr('；')),
          ]),
        );
        return;
      }
      // 换接口旧站消失：不在新接口可运行集合里的爬虫站点全部移除。
      var removed = 0;
      final removeFailures = <String>[];
      if (!cancelled) {
        final keepIds = {
          for (final site in supported) androidSpiderSiteId(site.key),
        };
        for (final stale in replacedCatvodSites(
          installed: installedBefore,
          currentSiteIds: keepIds,
        )) {
          try {
            await _repository.uninstallModule(stale.id);
            removed++;
          } catch (failure) {
            removeFailures.add('${stale.name}：$failure');
          }
        }
        await _store.setVodConfigAddress(isUrl || isLocalFile ? input : '');
        try {
          await _store.setSourceOrder([
            for (final site in supported) androidSpiderSiteId(site.key),
          ]);
        } catch (_) {}
      }
      // 取消时不切换当前接口（旧站保留、地址不变），只记历史方便重试。
      if ((isUrl || isLocalFile) && !isLocalConfigUrl(input)) {
        await _store.addCatvodImportHistory(input);
      }
      if (!mounted) return;
      setState(() {
        _history = _visibleHistory;
        _unsupported = [
          for (final site in sites)
            if (!site.supported) site,
        ];
      });
      await _reload();
      _show(
        [
          if (local != null)
            tr('本地资源：Python 爬虫 {0} 个，JS 爬虫 {1} 个', [
              local.pythonCount,
              local.jsCount,
            ]),
          tr('已载入 {0} 个站点', [succeeded]),
          if (removed > 0) tr('旧接口 {0} 个站点已消失', [removed]),
          if (cancelled)
            tr('已取消，当前接口未切换，剩余 {0} 个未安装', [supported.length - _done]),
          if (removeFailures.isNotEmpty)
            tr('{0} 个旧站移除失败：{1}', [
              removeFailures.length,
              removeFailures.take(5).join(tr('；')),
            ]),
          if (marked.isNotEmpty)
            tr('{0} 个校验失败已保留标注：{1}', [
              marked.length,
              marked.take(5).join(tr('；')),
            ]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [
              failures.length,
              failures.take(5).join(tr('；')),
            ]),
        ].join(tr('，')),
      );
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _installing = false;
          _current = '';
        });
      }
    }
  }

  /// 本地资源：点按重新扫描 Candy/py 与 Candy/js 两目录
  /// 生成配置再载入（刷新+载入一步，热加载：新放的爬虫
  /// 进来、删掉的消失），不再另设长按/刷新按钮。载入提示
  /// 报 Python/JS 个数，与载入 FongMi 接口同口径。
  /// 刷新已保存的当前接口（不是输入框里未载入的改动）；
  /// 本地资源不把默认地址填进输入框，保持空白。
  void _refreshInterface() {
    if (isLocalConfigUrl(_store.vodConfigAddress)) {
      _loadLocalResources();
    } else {
      _controller.text = _store.vodConfigAddress;
      _apply();
    }
  }

  Future<void> _loadLocalResources() async {
    if (!_canManage) return;
    // 默认地址只用于载入，不填进配置输入框，输入框保持空白。
    _controller.clear();
    setState(() {
      _busy = true;
      _error = '';
    });
    LocalResourceScan scan;
    try {
      scan = await refreshLocalResources();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = tr('本地资源服务启动失败：{0}', [failure]);
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _localScan = scan;
    });
    if (scan.sites.isEmpty) {
      _show(
        tr('本地资源为空：还没有 Python/JS 爬虫文件。点「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把文件放进 {0}/py 与 {0}/js 后点「本地资源」刷新载入。', [
          scan.rootPath,
        ]),
      );
      return;
    }
    await _apply(local: scan, inputOverride: scan.configUrl);
  }

  /// 本地资源列表管理：删掉爬虫文件后重新扫描；当前接口是
  /// 本地资源时同步站点（删掉的站消失），删空则卸载对应站点。
  Future<void> _deleteLocalSite(SmartLoadSite site) async {
    if (!_canManage) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('删除本地爬虫？')),
        content: Text(tr('文件 {0} 会被删除，对应站点随之消失。', [site.relativePath])),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    try {
      await File(site.path).delete();
    } catch (failure) {
      _show(tr('删除失败：{0}', [failure]));
      return;
    }
    await _reloadLocalScan();
    if (!isLocalConfigUrl(_store.vodConfigAddress)) {
      _show(tr('已删除 {0}', [site.name]));
      return;
    }
    final scan = _localScan;
    if (scan != null && scan.sites.isNotEmpty) {
      await _loadLocalResources();
      return;
    }
    try {
      await _repository.uninstallModule(androidSpiderSiteId(site.key));
    } catch (_) {}
    await _reload();
    _show(
      tr('本地资源为空：还没有 Python/JS 爬虫文件。点「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把文件放进 {0}/py 与 {0}/js 后点「本地资源」刷新载入。', [
        scan?.rootPath ?? '',
      ]),
    );
  }

  /// APP 内管理 py/js：选文件导入到 Candy/py 或 Candy/js，
  /// 可多选；不按扩展名过滤选择器——部分安卓文件管理器按
  /// MIME 过滤会把 .py/.js 藏掉大半（整夹只剩几个），改为
  /// 全文件可选、回来按扩展名筛，非对应扩展名报失败跳过。
  /// 同名先确认覆盖；导入后自动载入本地资源（新爬虫立即
  /// 成为站点，不再停在「未载入」等手动点）。
  Future<void> _addLocalFiles({required bool isPython}) async {
    if (!_canManage) return;
    final extension = isPython ? 'py' : 'js';
    // 安卓优先用应用内文件浏览器：系统选择器会停在上次子目录、
    // 按 MIME 藏文件，整夹五十多个只显示几个；应用内浏览直接
    // 列目录全部 .py/.js，可多选、可全选本夹。读不了存储
    // （没给全部文件访问）时回退系统选择器。
    var picked = <({String name, Future<List<int>> Function() read})>[];
    if (Platform.isAndroid) {
      final browsed = await showDialog<List<File>>(
        context: context,
        builder: (_) => _LocalFileBrowser(extension: extension),
      );
      if (!mounted) return;
      if (browsed != null) {
        if (browsed.isEmpty) return;
        picked = [
          for (final file in browsed)
            (
              name: file.path.split('/').last,
              read: () => file.readAsBytes(),
            ),
        ];
      }
    }
    try {
      if (picked.isEmpty) {
        final systemPicked = await FilePicker.pickFiles(
          dialogTitle: tr(
            isPython ? '选择 Python 爬虫文件（可多选）' : '选择 JS 爬虫文件（可多选）',
          ),
        );
        picked = [
          for (final file in systemPicked)
            (name: file.name, read: file.readAsBytes),
        ];
      }
    } on PlatformException catch (error) {
      _show(
        error.code == 'explorer_not_found'
            ? tr('当前设备没有系统文件管理器')
            : tr('添加失败：{0}', [error]),
      );
      return;
    } catch (failure) {
      _show(tr('添加失败：{0}', [failure]));
      return;
    }
    if (picked.isEmpty || !mounted) return;
    final matching = [
      for (final file in picked)
        if (file.name.toLowerCase().endsWith('.$extension')) file,
    ];
    final skipped = picked.length - matching.length;
    if (matching.isEmpty) {
      _show(
        tr('所选文件里没有 .{0} 爬虫文件，已跳过 {1} 个', [extension, skipped]),
      );
      return;
    }
    final rootPath = await localResourceRootPath();
    final existing = [
      for (final file in matching)
        if (File('$rootPath/$extension/${file.name}').existsSync()) file.name,
    ];
    if (existing.isNotEmpty && mounted) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('覆盖已有爬虫？')),
          content: Text(tr('{0} 已存在，继续会覆盖原文件。', [existing.join(tr('、'))])),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('覆盖')),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
    }
    var added = 0;
    final failures = <String>[];
    for (final file in matching) {
      try {
        await writeLocalResourceFile(
          rootPath: rootPath,
          isPython: isPython,
          fileName: file.name,
          bytes: await file.read(),
        );
        added++;
      } catch (failure) {
        failures.add('${file.name}：$failure');
      }
    }
    await _reloadLocalScan();
    if (added > 0) {
      // 自动载入：不管当前接口是不是本地资源，添加完直接
      // 切换载入，站点立刻可用，不停在「未载入」。
      if (skipped > 0 || failures.isNotEmpty) {
        _show(
          [
            if (skipped > 0)
              tr('已跳过 {0} 个非 .{1} 文件', [skipped, extension]),
            if (failures.isNotEmpty)
              tr('{0} 个失败：{1}', [
                failures.length,
                failures.take(3).join(tr('；')),
              ]),
          ].join(tr('，')),
        );
      }
      await _loadLocalResources();
      return;
    }
    _show(
      [
        if (skipped > 0) tr('已跳过 {0} 个非 .{1} 文件', [skipped, extension]),
        if (failures.isNotEmpty)
          tr('{0} 个失败：{1}', [failures.length, failures.take(3).join(tr('；'))]),
      ].join(tr('，')),
    );
  }

  /// 本地爬虫行与模块管理行同形：删除（描边图标钮）+ 启用开关
  /// 并排在一行，不再本地列表只删、下面站点区再重复列一遍开关。
  Widget _localSiteRow(SmartLoadSite site) {
    final siteId = androidSpiderSiteId(site.key);
    SourceModule? installed;
    for (final module in _sites ?? const <SourceModule>[]) {
      if (module.id == siteId) {
        installed = module;
        break;
      }
    }
    final enabled = _store.sourceEnabled(siteId);
    return SettingsTile(
      icon: site.isPython ? Icons.terminal_rounded : Icons.javascript_rounded,
      iconColor: site.isPython
          ? const Color(0xFF0A84FF)
          : const Color(0xFFFFD60A),
      title: site.name,
      subtitle: [
        site.relativePath,
        if (installed == null)
          tr('未载入')
        else if (installed.error.isNotEmpty)
          tr('校验失败：{0}', [installed.error])
        else if (!enabled)
          tr('已禁用'),
      ].join(' · '),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('删除'),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              onPressed: _canManage ? () => _deleteLocalSite(site) : null,
            ),
          ),
          Switch(
            value: enabled,
            onChanged: _canManage && SourceSite.isAvailable(siteId)
                ? (value) => _toggle(siteId, value)
                : null,
          ),
        ],
      ),
    );
  }
  Future<void> _clear() async {
    final sites = _sites ?? const <SourceModule>[];
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('清除影视配置？')),
        content: Text(
          tr('当前接口和它的 {0} 个站点都会消失，追剧、观看记录和已下载视频保留。', [sites.length]),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('清除')),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() => _busy = true);
    try {
      var failures = 0;
      for (final site in sites) {
        try {
          await _repository.uninstallModule(site.id);
        } catch (_) {
          failures++;
        }
      }
      if (failures > 0) {
        // 没清干净就保留当前接口地址，别报已清除却留着站点。
        if (mounted) {
          setState(() => _error = tr('{0} 个站点清除失败，已保留当前接口', [failures]));
        }
        await _reload();
        return;
      }
      await _store.setVodConfigAddress('');
      _controller.clear();
      if (!mounted) return;
      setState(() => _unsupported = const []);
      await _reload();
      _show(tr('影视配置已清除'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  (IconData, Color) _siteIcon(SourceModule site) => switch (site.runtime) {
    'catvod-python' => (Icons.terminal_rounded, const Color(0xFF0A84FF)),
    _ => (Icons.javascript_rounded, const Color(0xFFFFD60A)),
  };

  String _siteKind(SourceModule site) => switch (site.runtime) {
    'catvod-python' => tr('Python 爬虫'),
    _ => tr('JS 爬虫 / 接口站'),
  };

  Future<int> _pingHost(String host) async {
    final raw = host.trim();
    if (raw.isEmpty) return -2;
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    if (uri == null || uri.host.isEmpty) return -2;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = 'GuoApp';
    final watch = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri.replace(path: '/'));
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close().timeout(const Duration(seconds: 8));
      await response.drain<void>();
      watch.stop();
      return watch.elapsedMilliseconds;
    } catch (_) {
      return -2;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _speedTestAll() async {
    if (_speeding) return;
    final targets = [
      for (final site in _sites ?? const <SourceModule>[])
        if (site.hosts.isNotEmpty) site,
    ];
    if (targets.isEmpty) {
      _show(tr('没有可以测速的模块'));
      return;
    }
    setState(() {
      _speeding = true;
      for (final site in targets) {
        _speeds[site.id] = -1;
      }
    });
    await Future.wait([
      for (final site in targets)
        () async {
          final ms = await _pingHost(site.hosts.first);
          if (!mounted) return;
          setState(() => _speeds[site.id] = ms);
        }(),
    ]);
    if (mounted) setState(() => _speeding = false);
  }

  Widget _siteRow(SourceModule site) {
    final (icon, color) = _siteIcon(site);
    final enabled = _store.sourceEnabled(site.id);
    // 整行可点/可聚焦（TV 遥控与触控都一样），不只开关一小块；
    // 校验失败的站点更要能禁止，不能把开关灰掉。
    return SwitchTile(
      icon: icon,
      iconColor: color,
      title: site.name,
      subtitle: [
        site.error.isNotEmpty ? tr('校验失败：{0}', [site.error]) : _siteKind(site),
        switch (_speeds[site.id]) {
          null => '',
          -1 => tr('测速中…'),
          -2 => tr('连不上'),
          final ms => '$ms ms',
        },
      ].where((part) => part.isNotEmpty).join(' · '),
      value: enabled,
      onChanged: _canManage && SourceSite.isAvailable(site.id)
          ? (value) => _toggle(site.id, value)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sites = _sites;
    // 当前接口是本地资源时，站点已在上方本地资源列表里带删除+
    // 开关列全，下面站点区不再重复列同一批；只留本地列表没有的
    // 站点与不支持站点（如残留/异常），全重复则整区隐藏。
    final localActive = isLocalConfigUrl(_store.vodConfigAddress);
    final localSiteIds = {
      for (final site in _localScan?.sites ?? const <SmartLoadSite>[])
        androidSpiderSiteId(site.key),
    };
    final localSiteKeys = {
      for (final site in _localScan?.sites ?? const <SmartLoadSite>[])
        site.key,
    };
    final visibleSites = sites == null || !localActive
        ? sites
        : [
            for (final site in sites)
              if (!localSiteIds.contains(site.id)) site,
          ];
    final visibleUnsupported = !localActive
        ? _unsupported
        : [
            for (final site in _unsupported)
              if (!localSiteKeys.contains(site.key)) site,
          ];
    final showSitesSection =
        sites == null ||
        sites.isEmpty ||
        (visibleSites?.isNotEmpty ?? false) ||
        visibleUnsupported.isNotEmpty;
    // 载入中拦截返回：中途离开会让安装在后台继续、结果无处提示；
    // 要停先点「停止载入」。
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _show(
            _installing
                ? tr('正在载入 {0}/{1}{2}', [_done, _total, ''])
                : tr('读取中…'),
          );
        }
      },
      child: ListenableBuilder(
        listenable: _store,
        builder: (context, _) => Scaffold(
          appBar: widget.embedded
              ? null
              : AppBar(
                  title: Text(tr('影视配置')),
                  actions: [
                    if (_store.vodConfigAddress.isNotEmpty)
                      IconButton(
                        tooltip: tr('刷新接口'),
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: _canManage ? _refreshInterface : null,
                      ),
                    const SizedBox(width: 8),
                  ],
                ),
          body: LayoutBuilder(
            builder: (_, constraints) {
              final side = ((constraints.maxWidth - 720) / 2).clamp(
                16.0,
                double.infinity,
              );
              return ListView(
                padding: EdgeInsets.fromLTRB(side, 12, side, 32),
                children: [
                  Text(
                    Platform.isIOS
                        ? tr(
                            '输入 FongMi 影视接口，站点由内置 JS 引擎运行（iOS 不支持 Python 爬虫，Java jar 站点已不支持）。换接口后旧接口的站点消失、不保留；下面只能启用或禁止站点。仅载入信任的接口。',
                          )
                        : tr(
                            '输入 FongMi 影视接口，站点由内置 Python / JS 引擎运行（Java jar 站点已不支持）。换接口后旧接口的站点消失、不保留；下面只能启用或禁止站点。爬虫是第三方代码，可访问网络与本机文件，仅载入信任的接口。',
                          ),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  FormTextField(
                    controller: _controller,
                    multiline: true,
                    decoration: InputDecoration(
                      labelText: tr('点播接口'),
                      hintText: tr('https://…/config.json、本地文件路径或粘贴 JSON'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: [
                      FocusRing(
                        radius: 20,
                        child: FilledButton.icon(
                          onPressed: _installing
                              ? () => setState(() => _cancelRequested = true)
                              : _canManage && _controller.text.trim().isNotEmpty
                              ? _apply
                              : null,
                          icon: Icon(
                            _installing
                                ? Icons.stop_rounded
                                : Icons.download_rounded,
                            size: 18,
                          ),
                          label: Text(
                            _installing
                                ? tr('停止载入')
                                : _busy
                                ? tr('读取中…')
                                : tr('载入接口'),
                          ),
                        ),
                      ),
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          onPressed: _canManage ? _loadLocalResources : null,
                          icon: const Icon(Icons.folder_open_rounded, size: 18),
                          label: Text(tr('本地资源')),
                        ),
                      ),
                      if (widget.embedded &&
                          _store.vodConfigAddress.isNotEmpty)
                        FocusRing(
                          radius: 20,
                          child: OutlinedButton.icon(
                            onPressed: _canManage ? _refreshInterface : null,
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(tr('刷新接口')),
                          ),
                        ),
                      if (sites != null && sites.isNotEmpty)
                        FocusRing(
                          radius: 20,
                          child: OutlinedButton.icon(
                            onPressed: _canManage ? _clear : null,
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                            ),
                            label: Text(tr('清除接口')),
                          ),
                        ),
                    ],
                  ),
                  if (_installing) ...[
                    const SizedBox(height: 12),
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tr('正在载入 {0}/{1}{2}', [
                        _done,
                        _total,
                        _current.isEmpty ? '' : ' · $_current',
                      ]),
                      style: theme.textTheme.labelLarge,
                    ),
                  ],
                  if (_error.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 20),
                  Text(
                    _localScan == null
                        ? tr('本地资源')
                        : tr('本地资源（Python {0} · JS {1}）', [
                            _localScan!.pythonCount,
                            _localScan!.jsCount,
                          ]),
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: [
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          onPressed: _canManage
                              ? () => _addLocalFiles(isPython: true)
                              : null,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(tr('添加 Python 爬虫')),
                        ),
                      ),
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          onPressed: _canManage
                              ? () => _addLocalFiles(isPython: false)
                              : null,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(tr('添加 JS 爬虫')),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (_localScan == null || _localScan!.sites.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        tr(
                          '还没有爬虫文件：点上方「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把 Python 爬虫放进 Candy/py、JS 爬虫放进 Candy/js，点「本地资源」刷新载入。',
                        ),
                      ),
                    )
                  else
                    GroupCard(
                      children: [
                        for (final site in _localScan!.sites)
                          _localSiteRow(site),
                      ],
                    ),
                  if (_history.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    Text(tr('历史接口'), style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    GroupCard(
                      children: [
                        for (final address in _history)
                          SettingsTile(
                            icon: Icons.history_rounded,
                            title: address,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (address == _store.vodConfigAddress)
                                  const Icon(Icons.check_rounded, size: 20),
                                IconButton(
                                  tooltip: tr('删除'),
                                  icon: const Icon(Icons.delete_outline),
                                  onPressed: !_canManage
                                      ? null
                                      : () async {
                                          await _store
                                              .removeCatvodImportHistory(
                                                address,
                                              );
                                          if (mounted) {
                                            setState(
                                              () => _history = _visibleHistory,
                                            );
                                          }
                                        },
                                ),
                              ],
                            ),
                            // 点选只填入输入框，确认后点「载入接口」才换接口，
                            // 避免误触直接把当前站点全换掉。
                            onTap: _busy
                                ? null
                                : () {
                                    _controller.value = TextEditingValue(
                                      text: address,
                                      selection: TextSelection.collapsed(
                                        offset: address.length,
                                      ),
                                    );
                                  },
                          ),
                      ],
                    ),
                  ],
                  if (showSitesSection) ...[
                    const SizedBox(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            visibleSites == null
                                ? tr('站点')
                                : tr('站点（{0} 个）', [visibleSites.length]),
                            style: theme.textTheme.titleSmall,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: _speeding ? null : _speedTestAll,
                          icon: _speeding
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.speed_rounded, size: 18),
                          label: Text(tr('测网速')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (visibleSites == null)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(child: CircularProgressIndicator()),
                      )
                    else if (visibleSites.isEmpty &&
                        visibleUnsupported.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(tr('还没有站点，输入接口后点「载入接口」。')),
                      )
                    else
                      GroupCard(
                        children: [
                          for (final site in visibleSites) _siteRow(site),
                          for (final site in visibleUnsupported)
                            SettingsTile(
                              icon: Icons.block_rounded,
                              title: site.name,
                              subtitle: site.reason,
                            ),
                        ],
                      ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 应用内文件浏览器（安卓）：直接列目录，全部 .py/.js 都显示、
/// 可多选、可全选本夹，不受系统选择器子目录记忆与 MIME
/// 过滤影响。返回选中文件；取消返回空表；读不了存储或点
/// 「系统选择器」返回 null，调用方回退系统选择器。
class _LocalFileBrowser extends StatefulWidget {
  const _LocalFileBrowser({required this.extension});
  final String extension;

  @override
  State<_LocalFileBrowser> createState() => _LocalFileBrowserState();
}

class _LocalFileBrowserState extends State<_LocalFileBrowser> {
  static const _root = '/storage/emulated/0';
  String _path = _root;
  List<Directory> _dirs = const [];
  List<File> _files = const [];
  final _selected = <String>{};
  String _error = '';
  var _loading = true;

  @override
  void initState() {
    super.initState();
    _load(_path);
  }

  Future<void> _load(String path) async {
    setState(() => _loading = true);
    try {
      final entities = await Directory(path).list().toList();
      final dirs = <Directory>[];
      final files = <File>[];
      for (final entity in entities) {
        final name = entity.path.split('/').last;
        if (name.startsWith('.')) continue;
        if (entity is Directory) {
          dirs.add(entity);
        } else if (entity is File &&
            name.toLowerCase().endsWith('.${widget.extension}')) {
          files.add(entity);
        }
      }
      int byName(FileSystemEntity a, FileSystemEntity b) => a.path
          .split('/')
          .last
          .toLowerCase()
          .compareTo(b.path.split('/').last.toLowerCase());
      dirs.sort(byName);
      files.sort(byName);
      if (!mounted) return;
      setState(() {
        _path = path;
        _dirs = dirs;
        _files = files;
        _error = '';
        _loading = false;
      });
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _error = '$failure';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(
        tr(
          widget.extension == 'py'
              ? '选择 Python 爬虫文件（可多选）'
              : '选择 JS 爬虫文件（可多选）',
        ),
      ),
      content: SizedBox(
        width: double.maxFinite,
        height: MediaQuery.sizeOf(context).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _path,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
            Row(
              children: [
                TextButton.icon(
                  onPressed: _path == _root
                      ? null
                      : () => _load(Directory(_path).parent.path),
                  icon: const Icon(Icons.arrow_upward_rounded),
                  label: Text(tr('上级目录')),
                ),
                TextButton(
                  onPressed: _files.isEmpty
                      ? null
                      : () => setState(
                          () => _selected.addAll(
                            _files.map((file) => file.path),
                          ),
                        ),
                  child: Text(tr('全选本夹 {0} 个', [_files.length])),
                ),
              ],
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error.isNotEmpty
                  ? Center(
                      child: Text(
                        tr('读不了这个目录：{0}。请给糖果开「全部文件访问」，或用系统选择器。', [
                          _error,
                        ]),
                      ),
                    )
                  : _dirs.isEmpty && _files.isEmpty
                  ? Center(
                      child: Text(
                        tr('这个文件夹里没有 .{0} 文件', [widget.extension]),
                      ),
                    )
                  : ListView(
                      children: [
                        for (final dir in _dirs)
                          ListTile(
                            leading: const Icon(Icons.folder_rounded),
                            title: Text(dir.path.split('/').last),
                            trailing: const Icon(
                              Icons.chevron_right_rounded,
                            ),
                            onTap: () => _load(dir.path),
                          ),
                        for (final file in _files)
                          CheckboxListTile(
                            value: _selected.contains(file.path),
                            title: Text(file.path.split('/').last),
                            secondary: Icon(
                              widget.extension == 'py'
                                  ? Icons.terminal_rounded
                                  : Icons.javascript_rounded,
                            ),
                            onChanged: (checked) => setState(() {
                              if (checked ?? false) {
                                _selected.add(file.path);
                              } else {
                                _selected.remove(file.path);
                              }
                            }),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('系统选择器')),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, <File>[]),
          child: Text(tr('取消')),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, [
                  for (final path in _selected) File(path),
                ]),
          child: Text(tr('添加 {0} 个', [_selected.length])),
        ),
      ],
    );
  }
}
