import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import '../../core_bridge.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../source_modules.dart';
import 'module_bundle.dart';
import 'module_hotload.dart';
import 'module_install.dart';

bool _restoreRunning = false;
bool _restoreDone = false;

/// 重装/清数据后恢复热加载已安装：启动扫描固定目录里的 zip，
/// 已装模块只升不降（同版本/旧版本跳过，防降级与回前台反复
/// 覆盖）；同 id 多个包只装最高版本一个，不互相覆盖。
/// 未装过的新模块不静默自动执行：公共目录任何应用都能放 zip，
/// 必须经 [confirm] 用户确认后才装（重装恢复时一次确认即可）；
/// 无确认回调时只恢复已装模块的更新，新模块留热加载页手动装。
/// 安卓重装后 MediaStore 里旧安装写入的包看不见，必须有全部文件
/// 访问才能按路径读到；没权限时返回 false，授权回前台后重试。
Future<bool> restoreHotloadModules(
  AppRepository repository,
  LocalStore store, {
  Future<bool> Function(List<SourceModule> modules)? confirm,
}) async {
  if (!store.profile.admin || store.locked) return true;
  if (_restoreRunning || _restoreDone) return true;
  _restoreRunning = true;
  try {
    if (Platform.isAndroid && await moduleArchiveAccess() != 'path') {
      DiaryService.add('[Modules] 热加载恢复等待文件访问授权');
      return false;
    }
    final files = await listModuleArchives();
    if (files.isEmpty) {
      _restoreDone = true;
      return true;
    }
    // 收集全部候选包（整包逐个拆开），先 prepare 拿到 id/版本，
    // 再按 id 只保留最高版本，避免同 id 多包互相覆盖。
    final candidates = <String, SourceModule>{};
    for (final file in files) {
      try {
        final bytes = await readModuleArchiveBytes(file);
        final items = parseModuleBundle(bytes);
        final packages = items == null
            ? [(name: file.name, bytes: bytes)]
            : [for (final item in items) (name: item.name, bytes: item.bytes)];
        for (final package in packages) {
          try {
            final module = await _preparePackage(
              repository,
              package.name,
              package.bytes,
            );
            if (module == null) continue;
            final existing = candidates[module.id];
            if (existing == null ||
                isNewerModuleVersion(module.version, existing.version)) {
              candidates[module.id] = module;
            }
          } catch (failure) {
            DiaryService.add('[Modules] 热加载恢复跳过 ${package.name}：$failure');
          }
        }
      } catch (failure) {
        DiaryService.add('[Modules] 热加载恢复跳过 ${file.name}：$failure');
      }
    }
    if (candidates.isEmpty) {
      _restoreDone = true;
      return true;
    }
    final installed = {for (final m in await repository.modules()) m.id: m};
    final updates = <SourceModule>[];
    final fresh = <SourceModule>[];
    for (final module in candidates.values) {
      final current = installed[module.id];
      if (current == null) {
        fresh.add(module);
      } else if (isNewerModuleVersion(module.version, current.version)) {
        updates.add(module);
      }
    }
    var restored = 0;
    Future<void> installAll(List<SourceModule> modules) async {
      for (final module in modules) {
        try {
          await applyModuleInstall(repository, store, module);
          restored++;
        } catch (failure) {
          DiaryService.add('[Modules] 热加载恢复跳过 ${module.name}：$failure');
        }
      }
    }

    await installAll(updates);
    if (fresh.isNotEmpty) {
      final approved = confirm != null && await confirm(fresh);
      if (approved) {
        await installAll(fresh);
      } else {
        DiaryService.add('[Modules] 热加载有 ${fresh.length} 个未确认的新模块，未自动安装');
      }
    }
    if (restored > 0) {
      DiaryService.add('[Modules] 热加载自动恢复 $restored 个模块');
      store.sourcesChanged();
    }
    _restoreDone = true;
    return true;
  } catch (failure, stack) {
    // 一次失败不再每次回前台重试（会把同一条错误刷满日记），
    // 只记录一次，下次冷启动再试；调试信息保留一行堆栈首帧。
    _restoreDone = true;
    final frame = stack.toString().split('\n').skip(1).take(1).join();
    DiaryService.add('[Modules] 热加载恢复失败：$failure${frame.isEmpty ? '' : ' @$frame'}');
    return true;
  } finally {
    _restoreRunning = false;
  }
}

Future<SourceModule?> _preparePackage(
  AppRepository repository,
  String name,
  Uint8List bytes,
) async {
  if (bytes.length > 8 * 1024 * 1024) return null;
  final temp = File(
    path_lib.join(
      (await getApplicationCacheDirectory()).path,
      'hotload-restore-$name',
    ),
  );
  await temp.writeAsBytes(bytes, flush: true);
  try {
    return await repository.prepareModule(file: temp.path);
  } finally {
    try {
      await temp.delete();
    } catch (_) {}
  }
}
