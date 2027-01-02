import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app_device.dart';
import 'app_language.dart';
import 'app_proxy_http.dart';
import 'app_permissions.dart';
import 'boss_key.dart';
import 'crash_reporter.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'explore_feed.dart';
import 'local_files.dart';
import 'local_resources.dart';
import 'link_diagnostics.dart';
import 'local_store.dart';
import 'media_proxy.dart';
import 'mini_edge_snap.dart';
import 'picture_in_picture.dart';
import 'playback_session.dart';
import 'portable_data.dart';
import 'proxy_agent.dart';
import 'source_modules.dart';
import 'ui/app.dart';
import 'ui/modules/module_restore.dart';
import 'ui/player/playback_handle.dart';
import 'ui/sections/section_page.dart' show initSectionCoverCache;
import 'ui/sections/section_switcher.dart' show preloadCustomBackground;
import 'ui/theme/app_theme.dart';
import 'vpn/subscription_manager.dart' show VpnController;
import 'window_frame.dart';
import 'window_on_top.dart';
import 'windows_data_migration.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 界面层的 HttpClient 也要走内置代理，否则开了节点站源还是直连。
  installAppProxyOverrides();
  MediaProxy.start();
  CrashReporter.install();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 128 << 20;
  if (Platform.isMacOS || Platform.isLinux) {
    AppLifecycleListener(
      onExitRequested: () async {
        await PlaybackSession.disposeForAppExit();
        return AppExitResponse.exit;
      },
    );
  }
  final Future<void>? edgeToEdge = Platform.isAndroid
      ? SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)
      : null;
  if (Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(AppTheme.systemBars(Brightness.dark));
  }
  if (Platform.isWindows) {
    enablePortableData();
    if (portableDataPath == null) await migrateWindowsData();
    await windowManager.ensureInitialized();
    await rememberWindowFrame(rememberMaximized: true);
  }
  if (Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();
    try {
      await windowManager.waitUntilReadyToShow(
        const WindowOptions(
          size: Size(1280, 800),
          minimumSize: desktopMinimumSize,
          center: true,
        ),
        () async {
          if (Platform.isMacOS) await rememberWindowFrame();
          await windowManager.show();
        },
      );
    } catch (_) {}
    if (Platform.isLinux) {
      await _installLinuxExitGuard();
    }
  }
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    await restoreWindowOnTop();
    if (Platform.isWindows || Platform.isMacOS) await restoreBossKey();
    if (Platform.isWindows) await restoreMiniEdgeSnap();
  }
  if (!Platform.isAndroid) {
    ensureMediaKitInitialized();
  }
  final deviceFuture = AppDevice.detect();
  if (edgeToEdge != null) await edgeToEdge;
  final device = await deviceFuture;
  final rendering = Platform.isAndroid
      ? ', 渲染: ${device.usesCompatibleRendering ? 'skia' : 'impeller'}'
      : '';
  CrashReporter.version = device.version;
  DiaryService.add(
    '[App] 应用启动，版本: ${device.version}, '
    '平台: ${Platform.operatingSystem}$rendering',
  );
  await Future.wait([
    initSectionCoverCache(),
    preloadCustomBackground(),
  ]).timeout(const Duration(milliseconds: 250), onTimeout: () => []);
  runApp(AppBootstrap(device: device));
}

Future<void> _installLinuxExitGuard() async {
  try {
    await windowManager.setPreventClose(true);
    windowManager.addListener(_LinuxExitGuard());
  } catch (_) {}
}

class _LinuxExitGuard with WindowListener {
  bool _closing = false;

  @override
  Future<void> onWindowClose() async {
    if (_closing) return;
    _closing = true;
    try {
      await PlaybackSession.disposeForAppExit();
    } finally {
      windowManager.removeListener(this);
      await windowManager.destroy();
    }
  }
}

class AppBootstrap extends StatefulWidget {
  const AppBootstrap({super.key, this.device = const AppDevice()});
  final AppDevice device;
  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap>
    with WidgetsBindingObserver {
  final repository = NativeRepository();
  LocalStore? store;
  Object? error;
  late AppDevice device = widget.device;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    store?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 生命周期原来每条都写日记，切一次后台就刷一屏，把真正有用的
    // 网络/播放记录全盖住了；这里不再记。
    if (state == AppLifecycleState.resumed) {
      if (Platform.isAndroid) {
        unawaited(_refreshDevice());
        // 授权文件访问回前台后，热加载恢复自动继续。
        final current = store;
        if (current != null) {
          unawaited(
            restoreHotloadModules(
              repository,
              current,
              confirm: _confirmHotloadRestore,
            ),
          );
        }
      }
      if (Platform.isAndroid || Platform.isIOS) {
        unawaited(
          repository.resetNetwork().catchError((Object _) {}).then((_) {
            // 回前台自检：代理本该开着但本地端口已不监听时，自动重连恢复。
            unawaited(
              repository.proxyAgentRecover().catchError((Object _) {}),
            );
          }),
        );
        unawaited(bootstrapAppProxy(repository.proxyAgentStatus));
      }
    }
    if (!Platform.isIOS) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        NativeRepository(
          background: true,
        ).controlDownloads('pauseAll').catchError((Object _) {}),
      );
    }
  }

  /// 热加载目录里的新模块恢复前确认：公共目录任何应用都能放
  /// zip，不确认不自动安装执行；重装恢复时点一次即可。
  Future<bool> _confirmHotloadRestore(List<SourceModule> modules) async {
    if (!mounted) return false;
    // 这个 State 在 MaterialApp 之上，自己的 context 里没有 Navigator；
    // 必须用根导航器的 context，否则 showDialog 直接空指针。
    final navContext = appNavigatorKey.currentContext;
    if (navContext == null) return false;
    final names = modules.map((m) => '${m.name} ${m.version}').join('\n');
    final approved = await showDialog<bool>(
      context: navContext,
      builder: (context) => AlertDialog(
        title: Text(tr('恢复热加载模块？')),
        content: Text(
          tr('热加载目录里有 {0} 个未安装的模块，确认后才会安装：\n{1}', [modules.length, names]),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('恢复')),
          ),
        ],
      ),
    );
    return approved ?? false;
  }

  /// 冷启动后后台静默测速：不弹界面、不转圈；后端异步跑，测完按自动优选开关选优落盘。
  /// 仅代理已开启且在运行、有可测节点、后端没在测速时才发起；回前台不重复触发。
  Future<void> _scheduleColdStartSpeedTest() async {
    final local = store;
    if (local == null || !local.coldStartSpeedTest) return;
    await Future<void>.delayed(const Duration(seconds: 8));
    if (!mounted) return;
    final ProxyAgentState state;
    try {
      state = await repository.proxyAgentStatus();
    } catch (_) {
      return;
    }
    if (!state.enabled || !state.running || state.testing) return;
    if (!state.nodes.any((node) => node.supported)) return;
    try {
      await repository.proxyAgentSpeedTest(const []);
    } catch (_) {}
  }

  Future<void> _refreshDevice() async {
    final detected = await AppDevice.detect(fallback: device);
    if (!mounted ||
        (device.television == detected.television &&
            device.version == detected.version)) {
      return;
    }
    setState(() => device = detected);
  }

  Future<void> _initialize() async {
    setState(() => error = null);
    try {
      final (preferences, support, cache, external) = await (
        SharedPreferences.getInstance(),
        getApplicationSupportDirectory(),
        getApplicationCacheDirectory(),
        Platform.isAndroid
            ? getExternalStorageDirectory()
            : Future<Directory?>.value(null),
      ).wait;
      final (_, local) = await (
        repository.initialize(
          supportDirectory: support,
          cacheDirectory: cache,
          externalDirectory: external,
        ),
        LocalStore.open(
          preferences,
          LocalFiles(Directory(path.join(support.path, 'store'))),
        ),
      ).wait;
      local.sourcesChanged();
      ExploreFeed.shared(repository, local);
      unawaited(CrashReporter.flush(userEnabled: local.crashReports));
      if (!mounted) return;
      setState(() {
        store = local;
        repository.access = local;
      });
      VpnController.instance.bindSettingsGateway(
        load: repository.resourceSettings,
        save: repository.saveResourceSettings,
      );
      unawaited(VpnController.instance.ensureLoaded());
      unawaited(bootstrapAppProxy(repository.proxyAgentStatus));
      // 首次启动把通知/存储权限一次申请齐；没给的之后去系统设置开。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(
          AppPermissions.requestOnStartupOnce(television: device.television),
        );
        // 重装后热加载目录里的包自动装回，不用手动导入。
        // 本地资源热加载：启动建 Candy 三文件夹并扫描 py、js 生成
        // 配置，当前接口是本地资源时站点同步到最新。
        unawaited(refreshLocalResourcesOnStartup(repository, local));
        unawaited(
          restoreHotloadModules(
            repository,
            local,
            confirm: _confirmHotloadRestore,
          ),
        );
        // 链接轻量检查：延迟 8 秒、6 小时内不重复，不拖慢启动。
        LinkDiagnostics.scheduleLightCheck(local);
        // 冷启动后后台静默测速：不弹界面，后端异步跑、按自动优选开关选优。
        unawaited(_scheduleColdStartSpeedTest());
      });
    } catch (failure) {
      if (mounted) setState(() => error = failure);
    }
  }

  @override
  Widget build(BuildContext context) => DuanjuApp(
    repository: repository,
    store: store,
    bootstrapError: error?.toString(),
    onRetry: _initialize,
    television: device.television,
    version: device.version,
  );
}
