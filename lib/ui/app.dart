import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../app_build.dart';
import '../app_device.dart';
import '../app_language.dart';
import '../background_downloads.dart';
import '../background_playback.dart';
import '../content_translation.dart';
import '../core_bridge.dart';
import '../local_store.dart';
import '../page_animation.dart';
import 'shell/page_transition.dart';
import '../theme_color.dart';
import '../webdav_sync.dart';
import 'app_scope.dart';
import 'cover_blur.dart';
import 'device_registration.dart';
import 'player/player_input.dart';
import 'sections/section_switcher.dart';
import 'shell/app_shell.dart';
import 'terms_page.dart';
import 'theme/app_theme.dart';
import 'theme/motion.dart';
import 'theme/system_color.dart';
import 'users/unlock_page.dart';
import 'widgets/focus_ring.dart';

class DuanjuApp extends StatefulWidget {
  const DuanjuApp({
    super.key,
    required this.repository,
    this.store,
    this.bootstrapError,
    this.onRetry,
    this.booting = false,
    this.television = false,
    this.version = '',
  });
  final AppRepository repository;
  final LocalStore? store;
  final String? bootstrapError;
  final VoidCallback? onRetry;
  // 冷启动动画进行中：主页在遮罩下提前建好，动画结束淡出遮罩。
  final bool booting;
  final bool television;
  final String version;

  @override
  State<DuanjuApp> createState() => _DuanjuAppState();
}

class _DuanjuAppState extends State<DuanjuApp> with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();
  final _traversalPolicy = ReadingOrderTraversalPolicy(
    requestFocusCallback: revealFocus,
  );
  GlobalKey<AppShellState>? _shell;
  int? _shellEpoch;
  Color? _systemColor;
  int? _profileEpoch;
  var _television = false;
  late var _bootOverlayGone = !widget.booting;
  var _phone = false;
  (Color, bool, bool)? _themeKey;
  CoverBlur? _coverBlur;
  late (ThemeData, ThemeData) _themes;
  WebDavSyncController? _webDavSync;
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
    if (widget.store case final store?) {
      _webDavSync = WebDavSyncController(store);
    }
    _loadSystemColor();
  }

  @override
  void didUpdateWidget(DuanjuApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      _webDavSync?.dispose();
      _webDavSync = widget.store == null
          ? null
          : WebDavSyncController(widget.store!);
    }
  }

  @override
  void dispose() {
    _backgroundPlayback.dispose();
    _webDavSync?.dispose();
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
    _backgroundPlayback.syncAppLifecycle(state);
    if (state == AppLifecycleState.resumed) {
      _loadSystemColor();
      _webDavSync?.onResumed();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _webDavSync?.onPaused();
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
              : () => unawaited(
                  store.setTranslateContent(false).catchError((_) {}),
                ),
        ),
      );
    }
    _resetRoutes(store);
    final formFactor = switch (store?.displayMode) {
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
      _coverBlur ??= store.blurCoversButton
          ? CoverBlur.values.byName(store.blurCoversLaunch)
          : CoverBlur.off;
    }
    final coverBlur = _coverBlur ?? CoverBlur.off;
    final systemColor = (store?.followSystemColor ?? true)
        ? _systemColor
        : null;
    final seed =
        systemColor ?? Color((store?.themeColor ?? ThemeColor.orange).seed);
    final pureBlack = store?.pureBlack ?? false;
    final paletteChanged = _themeKey?.$1 != seed;
    if ((seed, television, pureBlack) != _themeKey) {
      _themeKey = (seed, television, pureBlack);
      _themes = (
        AppTheme.build(seed, Brightness.light, television: television),
        AppTheme.build(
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
    final themeMode = AppTheme.mode(store?.themeMode ?? 'system');
    final effectiveBrightness = switch (themeMode) {
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
      ThemeMode.system => MediaQuery.platformBrightnessOf(context),
    };
    return MaterialApp(
      // v3: uncovered transition/launch edges show theme ground, never black.
      color: effectiveBrightness == Brightness.dark
          ? _themes.$2.scaffoldBackgroundColor
          : _themes.$1.scaffoldBackgroundColor,
      navigatorKey: _navigator,
      title: appName,
      debugShowCheckedModeBanner: false,
      scrollBehavior: const FocusOutlineScrollBehavior(),
      locale: appLocale,
      supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: _themes.$1,
      darkTheme: _themes.$2,
      themeMode: themeMode,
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
              webDavSync: _webDavSync,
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
                      return PageAnimationScope(
                        animation: Motion.reduced(context)
                            ? PageAnimation.none
                            : store?.pageAnimation ?? PageAnimation.defaultMode,
                        child: FocusOutlineMotion(
                          child: FocusOutlineLayer(
                            child: FocusTraversalGroup(
                              policy: _traversalPolicy,
                              child: _CustomBackground(child: child!),
                            ),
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
      themeAnimationDuration: paletteChanged ? Duration.zero : Motion.long,
      themeAnimationCurve: Motion.standard,
      // 主页在启动遮罩下提前建好（首帧卡顿藏在动画期间），
      // 动画结束遮罩淡出，主页丝滑露出，不硬切、不闪白、
      // 无四角黑边（只淡出不缩放）。
      home: Stack(
        fit: StackFit.expand,
        children: [
          switch (store) {
            null => const SizedBox.expand(),
            LocalStore(acceptedTerms: < termsVersion) => TermsPage(
              store: store,
            ),
            LocalStore(locked: true) => UnlockPage(store: store),
            _ => DeviceRegistrationGate(
              store: store,
              child: AppShell(key: _shellKey(store.profileEpoch), store: store),
            ),
          },
          if (!_bootOverlayGone)
            AnimatedOpacity(
              opacity: widget.booting || widget.bootstrapError != null ? 1 : 0,
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeOutCubic,
              onEnd: () {
                if (!widget.booting && mounted) {
                  setState(() => _bootOverlayGone = true);
                }
              },
              child: IgnorePointer(
                ignoring: !widget.booting,
                child: _BootScreen(
                  error: widget.bootstrapError,
                  onRetry: widget.onRetry,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 自定义背景：全屏图 + 蒙版，页面底色透明透出背景。
/// 蒙版清晰度越大蒙版越淡、背景越清晰。
class _CustomBackground extends StatelessWidget {
  const _CustomBackground({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([customBackgroundPath, backgroundMaskClarity]),
    builder: (context, _) {
      final path = customBackgroundPath.value;
      if (path == null) return child;
      final theme = Theme.of(context);
      return Theme(
        data: theme.copyWith(scaffoldBackgroundColor: Colors.transparent),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 解码间隙垫页面底色，不透出安卓白窗口。
            ColoredBox(color: theme.scaffoldBackgroundColor),
            Image.file(
              File(path),
              key: ValueKey(path),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              // 与 PageBackground 同解码宽，共用缓存不重复解码。
              cacheWidth:
                  (MediaQuery.sizeOf(context).width *
                          MediaQuery.devicePixelRatioOf(context))
                      .clamp(720.0, 1600.0)
                      .round(),
              errorBuilder: (_, _, _) =>
                  ColoredBox(color: theme.scaffoldBackgroundColor),
            ),
            ColoredBox(
              color: theme.scaffoldBackgroundColor.withValues(
                alpha: (1 - backgroundMaskClarity.value).clamp(0.0, 1.0),
              ),
            ),
            child,
          ],
        ),
      );
    },
  );
}

class _BootScreen extends StatefulWidget {
  const _BootScreen({this.error, this.onRetry});
  final String? error;
  final VoidCallback? onRetry;

  @override
  State<_BootScreen> createState() => _BootScreenState();
}

class _BootScreenState extends State<_BootScreen>
    with TickerProviderStateMixin {
  // B 方案「卡片飞入」1.2 秒：三张卡从三边飞入叠好，
  // 播放三角弹出、光泽扫过，整体放大淡出进主页。
  // 动画期间内容在后台预加载（见 main.dart）。
  late final _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..forward();
  // 内容加载比动画慢时图标呼吸等待，不消失、不空白。
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _anim.dispose();
    _pulse.dispose();
    super.dispose();
  }

  double _phase(
    double t,
    double start,
    double end, [
    Curve curve = Curves.easeOut,
  ]) => curve.transform(((t - start) / (end - start)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: colors.surface,
      body: AnimatedBuilder(
        animation: Listenable.merge([_anim, _pulse]),
        builder: (context, _) {
          final t = _anim.value;
          // 不做淡出：内容加载完直接切主页，等待期间图标呼吸。
          const exit = 0.0;
          final breathe = t >= 1 ? 1 + .025 * _pulse.value : 1.0;
          final nameIn = _phase(t, .42, .68);
          return Container(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(0, -.55),
                radius: 1.15,
                colors: dark
                    ? [const Color(0xFF16263A), colors.surface]
                    : [const Color(0xFFEAF4FC), colors.surface],
              ),
            ),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Opacity(
                      opacity: (1 - exit).clamp(0.0, 1.0),
                      child: Transform.scale(
                        scale: breathe,
                        child: _AnimatedAppIcon(t: t),
                      ),
                    ),
                    const SizedBox(height: 34),
                    Opacity(
                      opacity: (nameIn * (1 - exit)).clamp(0.0, 1.0),
                      child: Transform.translate(
                        offset: Offset(0, 14 * (1 - nameIn)),
                        child: Text(
                          widget.error ?? appName,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: 6,
                              ),
                        ),
                      ),
                    ),
                    if (widget.error != null && widget.onRetry != null) ...[
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: widget.onRetry,
                        child: Text(tr('重新打开')),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 图标内容动画（B 卡片飞入）：后卡左上飞入、中卡右上飞入、
/// 前卡下方飞入，浅蓝底框随后浮现，播放三角弹性弹出，
/// 光泽斜扫。t 为启动总进度 0–1（1.2 秒）。
class _AnimatedAppIcon extends StatelessWidget {
  const _AnimatedAppIcon({required this.t});
  final double t;

  double _phase(double start, double end, [Curve curve = Curves.easeOut]) =>
      curve.transform(((t - start) / (end - start)).clamp(0.0, 1.0));

  Widget _flyCard({
    required Color color,
    required double p,
    required Offset from,
    required Offset to,
    required double fromAngle,
    required double toAngle,
    Widget? child,
  }) {
    final offset = Offset.lerp(from, to, p)!;
    return Opacity(
      opacity: (p * 3).clamp(0.0, 1.0),
      child: Transform.translate(
        offset: offset,
        child: Transform.rotate(
          angle: fromAngle + (toAngle - fromAngle) * p,
          child: Container(
            width: 58,
            height: 78,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(13),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x332E3B4E),
                  blurRadius: 18,
                  offset: Offset(0, 8),
                ),
              ],
            ),
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final back = _phase(0, .36, Curves.easeOutBack);
    final mid = _phase(.06, .42, Curves.easeOutBack);
    final front = _phase(.13, .5, Curves.easeOutBack);
    final bg = _phase(.3, .55);
    final play = _phase(.46, .72, Curves.elasticOut);
    final shine = _phase(.62, .92, Curves.easeInOut);
    return SizedBox(
      width: 132,
      height: 132,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          // 浅蓝底框：卡片落位后浮现承托。
          Opacity(
            opacity: bg,
            child: Transform.scale(
              scale: .72 + .28 * bg,
              child: Container(
                width: 118,
                height: 118,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFFE2F1FC), Color(0xFFCFE7F8)],
                  ),
                  borderRadius: BorderRadius.circular(30),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x402E5078),
                      blurRadius: 36,
                      offset: Offset(0, 16),
                    ),
                  ],
                ),
              ),
            ),
          ),
          _flyCard(
            color: const Color(0xFFA9BCCB),
            p: back,
            from: const Offset(-105, -76),
            to: const Offset(-17, -5),
            fromAngle: -.73,
            toAngle: -.16,
          ),
          _flyCard(
            color: const Color(0xFF7D90A4),
            p: mid,
            from: const Offset(104, -82),
            to: const Offset(-8, -3),
            fromAngle: .66,
            toAngle: -.08,
          ),
          _flyCard(
            color: const Color(0xFF2E3B4E),
            p: front,
            from: const Offset(0, 112),
            to: const Offset(9, 4),
            fromAngle: .21,
            toAngle: 0,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(13),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Transform.scale(
                    scale: play.clamp(0.0, 1.3),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 36,
                    ),
                  ),
                  if (shine > 0 && shine < 1)
                    Positioned(
                      left: -42 + 118 * shine,
                      top: -18,
                      child: Transform.rotate(
                        angle: .32,
                        child: Container(
                          width: 24,
                          height: 118,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [
                                Colors.white.withValues(alpha: 0),
                                Colors.white.withValues(alpha: .38),
                                Colors.white.withValues(alpha: 0),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
