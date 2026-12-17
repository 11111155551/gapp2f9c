import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../app_build.dart';
import '../app_device.dart';
import '../app_flavor.dart';
import '../app_language.dart';
import '../background_downloads.dart';
import '../background_playback.dart';
import '../content_translation.dart';
import '../core_bridge.dart';
import '../diary_service.dart';
import '../local_store.dart';
import '../models.dart';
import '../remote/remote_server.dart';
import '../theme_color.dart';
import 'app_scope.dart';
import 'cover_blur.dart';
import 'detail/detail_page.dart';
import 'device_registration.dart';
import 'player/player_input.dart';
import 'shell/app_shell.dart';
import 'terms_page.dart';
import 'theme/app_theme.dart';
import 'theme/motion.dart';
import 'theme/system_color.dart';
import 'v3/v3_tokens.dart';
import 'users/unlock_page.dart';
import 'widgets/focus_ring.dart';

class DuanjuApp extends StatefulWidget {
  const DuanjuApp({
    super.key,
    required this.repository,
    this.store,
    this.bootstrapError,
    this.onRetry,
    this.television = false,
    this.version = '',
  });
  final AppRepository repository;
  final LocalStore? store;
  final String? bootstrapError;
  final VoidCallback? onRetry;
  final bool television;
  final String version;

  @override
  State<DuanjuApp> createState() => _DuanjuAppState();
}

/// 根导航器。启动阶段的对话框在 MainApp 的 context 上调用，
/// 而 MainApp 在 MaterialApp 之上，没有 Navigator，showDialog 会
/// 直接空指针报错（日记里每次启动的「热加载恢复失败」就是它）。
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

class _DuanjuAppState extends State<DuanjuApp> with WidgetsBindingObserver {
  final _navigator = appNavigatorKey;
  final _diaryObserver = _DiaryRouteObserver();
  final _traversalPolicy = ReadingOrderTraversalPolicy(
    requestFocusCallback: revealFocus,
  );
  GlobalKey<AppShellState>? _shell;
  int? _shellEpoch;
  Color? _systemColor;
  int? _profileEpoch;
  var _television = false;
  var _phone = false;
  (Color, bool, bool, bool)? _themeKey;
  CoverBlur? _coverBlur;
  (bool, int)? _coverBlurKey;
  late (ThemeData, ThemeData) _themes;
  final _backgroundPlayback = BackgroundPlaybackController();
  String? _syncedLanguage;
  (String, int)? _syncedIncognito;
  bool? _syncedTranslating;
  bool? _syncedHighlightTelevision;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance
      ..addEarlyKeyEventHandler(_blockKeyboardFocus)
      ..addEarlyKeyEventHandler(_leaveTextField)
      ..addEarlyKeyEventHandler(_scrollPage)
      ..addLateKeyEventHandler(_escape);
    _loadSystemColor();
  }

  @override
  void dispose() {
    _backgroundPlayback.dispose();
    FocusManager.instance
      ..removeEarlyKeyEventHandler(_blockKeyboardFocus)
      ..removeEarlyKeyEventHandler(_leaveTextField)
      ..removeEarlyKeyEventHandler(_scrollPage)
      ..removeLateKeyEventHandler(_escape);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed || state == AppLifecycleState.paused) {
      DiaryService.add('[Life] ${state == AppLifecycleState.resumed ? '回到前台' : '进入后台'}');
    }
    _backgroundPlayback.syncAppLifecycle(state);
    if (state == AppLifecycleState.resumed) {
      _loadSystemColor();
    }
  }

  @override
  void didChangeLocales(List<Locale>? locales) => setState(() {});

  void _rebuildAll() {
    void rebuild(Element element) {
      element.markNeedsBuild();
      element.visitChildren(rebuild);
    }

    if (mounted) (context as Element).visitChildren(rebuild);
  }

  Future<void> _loadSystemColor() async {
    final color = await readSystemColor();
    if (mounted && color != _systemColor) {
      setState(() => _systemColor = color);
    }
  }

  static final _focusKeys = {
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.gameButtonA,
  };

  KeyEventResult _blockKeyboardFocus(KeyEvent event) {
    if (PlayerKeyClaim.isClaimed(event)) return KeyEventResult.handled;
    if (_television) return KeyEventResult.ignored;
    final key = event.logicalKey;
    return key == LogicalKeyboardKey.tab ||
            focusedTextField() == null &&
                !keyboardControlsFocused(event) &&
                _focusKeys.contains(key)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  KeyEventResult _leaveTextField(KeyEvent event) {
    if (!_television || event is KeyUpEvent) return KeyEventResult.ignored;
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null ||
        focusedTextField() == null ||
        textFieldKeepsKey(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
      LogicalKeyboardKey.arrowRight => TraversalDirection.right,
      _ => null,
    };
    return direction != null && focus.focusInDirection(direction)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  KeyEventResult _scrollPage(KeyEvent event) {
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    if (_television ||
        PlayerKeyClaim.isClaimed(event) ||
        event is KeyUpEvent ||
        (key != LogicalKeyboardKey.pageUp &&
            key != LogicalKeyboardKey.pageDown) ||
        keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed ||
        keyboardControlsFocused(event) ||
        (focusedTextField()?.widget.maxLines ?? 1) != 1) {
      return KeyEventResult.ignored;
    }
    final position = _centerScrollPosition();
    if (position == null) return KeyEventResult.ignored;
    final forward =
        (key == LogicalKeyboardKey.pageDown) !=
        (position.axisDirection == AxisDirection.up);
    final step = 0.8 * position.viewportDimension * (forward ? 1 : -1);
    position.moveTo(
      (position.pixels + step).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
      duration: Motion.short,
      curve: Motion.standard,
    );
    return KeyEventResult.handled;
  }

  static ScrollPosition? _centerScrollPosition() {
    final view = WidgetsBinding.instance.platformDispatcher.implicitView;
    if (view == null) return null;
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      view.physicalSize.center(Offset.zero) / view.devicePixelRatio,
      view.viewId,
    );
    for (final entry in result.path) {
      if (entry.target
          case RenderViewportBase(offset: final ScrollPosition position)
          when position.axis == Axis.vertical &&
              position.hasContentDimensions &&
              position.maxScrollExtent > position.minScrollExtent) {
        return position;
      }
    }
    return null;
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    return _navigateBack() ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  void _pointerDown(PointerDownEvent event) {
    if (!desktopPlatform ||
        event.buttons != kBackMouseButton ||
        PlayerPointerClaim.isClaimed(event)) {
      return;
    }
    _navigateBack();
  }

  bool _navigateBack() {
    final context =
        focusedTextField()?.context ??
        FocusManager.instance.primaryFocus?.context;
    if (context != null) {
      const intent = DismissIntent();
      final action = Actions.maybeFind<DismissIntent>(context, intent: intent);
      if (action != null &&
          Actions.of(
            context,
          ).invokeActionIfEnabled(action, intent, context).$1) {
        return true;
      }
      final navigator = Navigator.maybeOf(context);
      if (navigator != null && navigator.canPop()) {
        unawaited(navigator.maybePop());
        return true;
      }
    }
    final root = _navigator.currentState;
    if (root != null && root.canPop()) {
      unawaited(root.maybePop());
      return true;
    }
    final shell = _shell?.currentState;
    if (shell != null && shell.canPopCurrentTab) {
      unawaited(shell.popCurrentTab());
      return true;
    }
    return false;
  }

  static final _noListenable = Listenable.merge(const []);

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    return ListenableBuilder(
      listenable: store?.appConfig ?? _noListenable,
      builder: (_, _) => _application(store),
    );
  }

  GlobalKey<AppShellState> _shellKey(int epoch) {
    if (_shell == null || _shellEpoch != epoch) {
      _shellEpoch = epoch;
      _shell = GlobalKey<AppShellState>();
    }
    return _shell!;
  }

  void _resetRoutes(LocalStore? store) {
    final epoch = store?.profileEpoch;
    if (epoch == _profileEpoch) return;
    final previous = _profileEpoch;
    _profileEpoch = epoch;
    if (previous == null) return;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _navigator.currentState?.popUntil((route) => route.isFirst),
    );
  }

  Widget _application(LocalStore? store) {
    final language = store?.language ?? 'zh';
    if (applyLanguage(language)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _rebuildAll());
    }
    if (store != null && language != _syncedLanguage) {
      _syncedLanguage = language;
      unawaited(BackgroundDownloads.syncLanguage(language));
    }
    if (store != null) {
      final incognito = (
        store.locked ? 'off' : store.incognitoBrowse,
        store.profileEpoch,
      );
      if (incognito != _syncedIncognito) {
        final previous = _syncedIncognito;
        _syncedIncognito = incognito;
        final clear =
            previous != null &&
            (previous.$2 != incognito.$2 ||
                (previous.$1 != 'off' && previous.$1 != incognito.$1));
        unawaited(
          widget.repository
              .syncIncognito(incognito.$1, clear: clear)
              .catchError((Object _) {}),
        );
      }
    }
    final translating =
        englishActive &&
        ContentTranslation.supported &&
        (store?.translateContent ?? false);
    if (translating != _syncedTranslating) {
      _syncedTranslating = translating;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => contentTranslation.sync(
          translating,
          onMissingModel: store == null
              ? null
              : () {
                  // 模型被删/同步来的开关无模型：自动关掉要出声，
                  // 不能让用户对着自己没动过的开关猜。
                  unawaited(
                    store.setTranslateContent(false).catchError((_) {}),
                  );
                  final context = _navigator.currentContext;
                  if (context != null) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                        content: Text(tr('翻译模型不存在，已关闭「翻译站源内容」，可在设置中重新开启下载')),
                      ),
                    );
                  }
                },
        ),
      );
    }
    _resetRoutes(store);
    final formFactor = isTelevisionFlavor
        ? FormFactor.television
        : switch (store?.displayMode) {
            'television' => FormFactor.television,
            'phone' => FormFactor.phone,
            'pad' => FormFactor.pad,
            'window' => desktopPlatform ? FormFactor.window : FormFactor.pad,
            _ => widget.television ? FormFactor.television : null,
          };
    final television = formFactor == FormFactor.television;
    if (television != _television) {
      unawaited(AppDevice.setTelevisionMode(television));
    }
    _television = television;
    // 手机遥控接收：电视模式自动开启（遥控页可关），推剧走详情自动播放。
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(
        RemoteReceiver.instance.sync(
          store: store,
          television: television,
          openDrama: store == null
              ? null
              : (Drama drama) async {
                  final navigator = _navigator.currentState;
                  if (navigator == null || store.locked) return;
                  unawaited(
                    navigator.push(
                      MaterialPageRoute<void>(
                        builder: (_) => DetailPage(
                          store: store,
                          drama: drama,
                          autoplay: true,
                        ),
                      ),
                    ),
                  );
                },
        ),
      ),
    );
    if (_backgroundPlayback.active) {
      final locked =
          store == null || store.locked || store.acceptedTerms < termsVersion;
      final profileEpoch = store?.profileEpoch;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _backgroundPlayback.syncEnvironment(
          locked: locked,
          television: television,
          profileEpoch: profileEpoch,
        ),
      );
    }
    if (store != null) {
      // 关掉「显示模糊按钮」即清掉当前模糊态，重新打开按开屏设置
      // 起步；否则旧的手动模糊会在重开按钮时无声复活。换用户同理。
      final key = (store.blurCoversButton, store.profileEpoch);
      if (key != _coverBlurKey) {
        _coverBlurKey = key;
        _coverBlur = store.blurCoversButton
            ? CoverBlur.values.byName(store.blurCoversLaunch)
            : CoverBlur.off;
      }
    }
    final coverBlur = _coverBlur ?? CoverBlur.off;
    final systemColor = (store?.followSystemColor ?? true)
        ? _systemColor
        : null;
    final v3 = store?.v3Ui ?? false;
    final seed = v3
        ? V3.accentSolid
        : systemColor ?? Color((store?.themeColor ?? ThemeColor.orange).seed);
    final pureBlack = store?.pureBlack ?? false;
    if ((seed, television, pureBlack, v3) != _themeKey) {
      _themeKey = (seed, television, pureBlack, v3);
      _themes = (
        AppTheme.build(seed, Brightness.light, television: television),
        v3
            ? AppTheme.buildV3(television)
            : AppTheme.build(
                seed,
                Brightness.dark,
                television: television,
                pureBlack: pureBlack,
              ),
      );
    }
    if (television != _syncedHighlightTelevision) {
      _syncedHighlightTelevision = television;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => FocusManager.instance.highlightStrategy = television
            ? FocusHighlightStrategy.alwaysTraditional
            : FocusHighlightStrategy.alwaysTouch,
      );
    }
    return MaterialApp(
      navigatorKey: _navigator,
      navigatorObservers: [_diaryObserver],
      title: appName,
      debugShowCheckedModeBanner: false,
      scrollBehavior: const FocusOutlineScrollBehavior(),
      locale: appLocale,
      supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: _themes.$1,
      darkTheme: _themes.$2,
      themeMode: v3
          ? ThemeMode.dark
          : AppTheme.mode(store?.themeMode ?? 'system'),
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: AppTheme.systemBars(Theme.of(context).brightness),
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _pointerDown,
          child: Shortcuts(
            shortcuts: const {
              SingleActivator(LogicalKeyboardKey.select, includeRepeats: false):
                  ActivateIntent(),
              SingleActivator(
                LogicalKeyboardKey.gameButtonA,
                includeRepeats: false,
              ): ActivateIntent(),
            },
            child: AppScope(
              repository: widget.repository,
              backgroundPlayback: _backgroundPlayback,
              formFactor: formFactor,
              systemColorAvailable: _systemColor != null,
              version: widget.version,
              child: CoverBlurScope(
                mode: coverBlur,
                enabled: !television && (store?.blurCoversButton ?? false),
                everywhere: store?.blurAllCovers ?? false,
                onToggle: () => setState(
                  () => _coverBlur = coverBlur == CoverBlur.off
                      ? CoverBlur.all
                      : CoverBlur.off,
                ),
                child: WindowBreakpoints(
                  child: Builder(
                    builder: (context) {
                      final phone =
                          AppScope.formFactorOf(context) == FormFactor.phone;
                      if (phone != _phone) {
                        _phone = phone;
                        unawaited(AppDevice.setPhoneMode(phone));
                      }
                      return FocusOutlineMotion(
                        child: FocusOutlineLayer(
                          child: FocusTraversalGroup(
                            policy: _traversalPolicy,
                            child: child!,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      themeAnimationDuration: Motion.long,
      themeAnimationCurve: Motion.standard,
      home: switch (store) {
        null => _BootScreen(
          error: widget.bootstrapError,
          onRetry: widget.onRetry,
        ),
        LocalStore(acceptedTerms: < termsVersion) => TermsPage(store: store),
        LocalStore(locked: true) => UnlockPage(store: store),
        _ => DeviceRegistrationGate(
          store: store,
          child: AppShell(key: _shellKey(store.profileEpoch), store: store),
        ),
      },
    );
  }
}

/// 初始化等待占位：底色与原生启动主题 #0E1014 统一，避免闪烁；
/// 转圈 + 文案让慢启动时不像卡死。仅启动失败时显示错误与重试。
class _BootScreen extends StatelessWidget {
  const _BootScreen({this.error, this.onRetry});
  final String? error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    return ColoredBox(
      color: const Color(0xFF0E1014),
      child: error == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(color: V3.textSecondary),
                  const SizedBox(height: 16),
                  Text(
                    tr('正在加载'),
                    style: const TextStyle(
                      fontSize: 12,
                      color: V3.textSecondary,
                    ),
                  ),
                ],
              ),
            )
          : Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 14,
                        height: 1.5,
                        color: V3.textSecondary,
                      ),
                    ),
                    if (onRetry != null) ...[
                      const SizedBox(height: 16),
                      TextButton(onPressed: onRetry, child: Text(tr('重新打开'))),
                    ],
                  ],
                ),
              ),
            ),
    );
  }
}

/// 记录页面进出，落到全局日记，方便复现“点进哪个页面后卡死/报错”。
class _DiaryRouteObserver extends NavigatorObserver {
  String _name(Route<dynamic> route) {
    final name = route.settings.name;
    if (name != null && name.isNotEmpty) return name;
    return route.runtimeType.toString();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previous) {
    DiaryService.add('[Route] 打开 ${_name(route)}');
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previous) {
    DiaryService.add('[Route] 返回 ${_name(route)}');
  }
}
