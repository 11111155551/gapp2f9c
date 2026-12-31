import 'package:flutter/widgets.dart';

import 'local_store.dart';
import 'module_updates.dart';
import 'source_modules.dart';
import 'ui/app_scope.dart';
import 'ui/modules/module_install.dart';

/// 在线仓库预置地址，与模块页「官方仓库」「xg-modules 个人仓库」
/// 「zhao-zg 公共仓库」保持一致。
const moduleAutoUpdateRepos = <String>[
  'https://raw.githubusercontent.com/guoapp-modules/index/main/index.json',
  'https://raw.githubusercontent.com/1021419217/xg-modules/main/index.json',
  'https://raw.githubusercontent.com/zhao-zg/index/main/index.json',
];

/// 已装模块的静默联网更新。
///
/// 启动后延迟执行，按 [interval] 节流：拉在线索引 → 比对本地已装版本 →
/// 有新版的直接下装覆盖，失败就保留旧版，不弹错、不打断使用。
abstract final class ModuleAutoUpdate {
  static const _lastRunKey = 'moduleAutoUpdate.lastRun.v1';
  static const _interval = Duration(hours: 6);
  static var _running = false;

  /// 返回本次更新的模块数，供调用方决定是否刷新界面。
  static Future<int> start(
    BuildContext context,
    LocalStore store, {
    bool force = false,
  }) async {
    if (_running) return 0;
    // 手动强制（force）不受"自动更新"开关限制；只有后台静默路径才看开关。
    if (!force && !store.moduleAutoUpdate) return 0;
    // 先取仓库再进 async：后面不能再跨异步间隙碰 context
    final repository = AppScope.of(context).repository;
    final preferences = store.preferences;
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = preferences.getInt(_lastRunKey) ?? 0;
    if (!force && now - last < _interval.inMilliseconds) return 0;
    // 先落时间戳：这一轮就算中途失败，也不会每次启动都重新打一遍网络。
    try {
      await preferences.setInt(_lastRunKey, now);
    } catch (_) {}
    _running = true;
    try {
      List<SourceModule> installed;
      try {
        installed = await repository.modules();
      } catch (_) {
        return 0;
      }
      if (installed.isEmpty) return 0;
      final ignored = ModuleUpdatePreferences(preferences).ignored;
      var updated = 0;
      for (final repo in moduleAutoUpdateRepos) {
        ModuleStore index;
        try {
          index = await repository.moduleIndex(url: repo);
        } catch (_) {
          continue;
        }
        if (index.entries.isEmpty) continue;
        final pending = availableModuleUpdates(
          installed,
          index.entries,
          ignored,
        );
        if (pending.isEmpty) continue;
        try {
          final result = await installIndexedModules(
            repository,
            store,
            [for (final update in pending) update.latest],
            indexUrl: repo,
          );
          updated += result.succeeded;
        } catch (_) {
          continue;
        }
        if (updated > 0) {
          try {
            installed = await repository.modules();
          } catch (_) {}
        }
      }
      return updated;
    } finally {
      _running = false;
    }
  }

  static DateTime? lastRun(LocalStore store) {
    final value = store.preferences.getInt(_lastRunKey);
    if (value == null || value <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(value);
  }
}