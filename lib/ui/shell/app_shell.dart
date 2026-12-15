import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../follow_notifications.dart';
import '../../follow_updater.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../explore/explore_page.dart';
import '../theme/glass_surface.dart';
import '../v3/squircle.dart';
import '../v3/v3_home.dart';
import '../v3/v3_tokens.dart';
import '../explore/source_actions.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../../live_page.dart';
import '../mine/mine_page.dart';
import '../ranking/ranking_page.dart';
import '../swipe/swipe_feed_page.dart';
import '../player/docked_playback_bar.dart';
import '../update_prompt.dart';
import '../../module_auto_update.dart';
import '../../module_auth.dart';
import '../../module_bundle_update.dart';
import '../modules/module_install.dart';
import '../widgets/bar_button.dart';
import '../theme/app_skin.dart';
import '../theme/motion.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';

enum AppTab {
  explore('首页', Icons.home_outlined, Icons.home_rounded),
  follow('追剧', Icons.bookmark_border_rounded, Icons.bookmark_rounded),
  live('直播', Icons.live_tv_outlined, Icons.live_tv_rounded),
  history('历史', Icons.history_rounded, Icons.history_rounded),
  mine('我的', Icons.person_outline_rounded, Icons.person_rounded);

  const AppTab(this._label, this.icon, this.selectedIcon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;
  final IconData selectedIcon;
}

DateTime? _lastPagePush;

/// 打开二级页。400ms 内的重复触发直接忽略：卡片连点/遥控连发确认键
/// 曾叠出两个详情页，返回要退两次，用户感觉「点一次进两层」。
Future<T?> openPage<T>(BuildContext context, WidgetBuilder builder) {
  final now = DateTime.now();
  final last = _lastPagePush;
  if (last != null &&
      now.difference(last) < const Duration(milliseconds: 400)) {
    return Future<T?>.value(null);
  }
  _lastPagePush = now;
  return Navigator.of(
    context,
    rootNavigator: switch (AppScope.formFactorOf(context)) {
      FormFactor.phone || FormFactor.television => true,
      FormFactor.pad || FormFactor.window => false,
    },
  ).push(MaterialPageRoute<T>(builder: builder));
}

class ShellForeground extends InheritedWidget {
  const ShellForeground({
    super.key,
    required this.foreground,
    required super.child,
  });
  final bool foreground;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ShellForeground>()
          ?.foreground ??
      true;

  @override
  bool updateShouldNotify(ShellForeground oldWidget) =>
      foreground != oldWidget.foreground;
}

class ShellBars extends InheritedNotifier<ValueNotifier<bool>> {
  const ShellBars({super.key, required super.notifier, required super.child});

  static bool shown(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ShellBars>()
          ?.notifier
          ?.value ??
      true;
}

class HideOnScroll extends StatelessWidget {
  const HideOnScroll({super.key, required this.alignment, required this.child});
  final Alignment alignment;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: AnimatedAlign(
      alignment: alignment,
      heightFactor: ShellBars.shown(context) ? 1 : 0,
      duration: Motion.of(context, Motion.medium),
      curve: Motion.standard,
      child: child,
    ),
  );
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.store});
  final LocalStore store;

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell> with WidgetsBindingObserver {
  static AppShellState? of(BuildContext context) =>
      context.findAncestorStateOfType<AppShellState>();

  /// 供首页板块标题/「全部」等入口切到追剧等 tab。
  /// 不可见的 tab（如关掉的历史）不切，免得 build 把它重置跳发现。
  void selectTab(AppTab tab) {
    if (_tabs.contains(tab)) _select(tab);
  }

  final _navigators = [
    for (final _ in AppTab.values) GlobalKey<NavigatorState>(),
  ];
  final _tabFocus = [for (final _ in AppTab.values) FocusNode()];
  final _tabScrolls = [for (final _ in AppTab.values) ScrollController()];
  final _followEntry = FocusNode();
  final _mineEntry = FocusNode();
  final _header = FocusNode();
  final _explore = GlobalKey<ExplorePageState>();
  final _v3Home = GlobalKey<V3HomeState>();
  static const _revealVelocity = 400.0;
  final _barsShown = ValueNotifier(true);
  final _scrollClock = Stopwatch()..start();
  var _scrollVelocity = VelocityTracker.withKind(PointerDeviceKind.touch);
  late var _tab = widget.store.canBrowse ? AppTab.explore : AppTab.follow;
  late final _visitedTabs = <AppTab>{_tab};
  var _headerFocused = false;
  FocusNode? _lastFocus;
  Timer? _exitWindow;
  Timer? _startupTimer;
  Timer? _moduleUpdateTimer;
  DownloadOverview? _downloads;
  DownloadConverter? _converter;
  MergeQueue? _merges;
  FollowUpdater? _followUpdater;

  NavigatorState? get _navigator => _navigators[_tab.index].currentState;

  bool get canPopCurrentTab => _navigator?.canPop() ?? false;

  Future<bool> popCurrentTab() async {
    final navigator = _navigator;
    if (navigator == null || !navigator.canPop()) return false;
    return navigator.maybePop();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_followFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      unawaited(_resetToStartSource());
      try {
        await offerRestoredModules(context, widget.store);
      } catch (_) {}
      if (!mounted) return;
      unawaited(_openPendingFollow());
      _startupTimer = Timer(const Duration(seconds: 2), () {
        if (!mounted) return;
        unawaited(runStartupChecks(context, widget.store));
        unawaited(_restoreModuleAuth());
      });
      // 静默更新已装模块：等启动的站源/封面请求跑完再连仓库，不抢带宽。
      _moduleUpdateTimer = Timer(const Duration(seconds: 20), () {
        if (!mounted) return;
        // 先跑整包更新：一次拉一个包，比逐个模块拉索引省一半往返。
        final repository = AppScope.of(context).repository;
        final store = widget.store;
        // 两路都要跑：整包管自己那 156 个，在线索引管别人仓库里的模块。
        // 整包这次真装过就顺便把索引那路强制跑一遍，别等 6 小时节流。
        unawaited(
          ModuleBundleUpdate.autoStart(repository, store).then((count) {
            if (!mounted) return;
            unawaited(
              ModuleAutoUpdate.start(context, store, force: count > 0),
            );
          }),
        );
      });
    });
  }

  /// 内核的 Cookie / UA 是内存态，App 一重启就没了。
  /// 不重新推一遍，验证过的站点在重启后又变成「未验证」。
  Future<void> _restoreModuleAuth() async {
    try {
      final store = await ModuleAuthStore.open();
      if (!mounted) return;
      final repository = AppScope.of(context).repository;
      if (store.cookies.isNotEmpty) {
        await repository.setModuleCookies(store.cookies);
      }
      if (store.userAgents.isNotEmpty) {
        await repository.setModuleUserAgents(store.userAgents);
      }
    } catch (_) {
      // 内核还没起来就等下次进验证页再推，不影响启动。
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_downloads == null) {
      final overview = DownloadOverview(
        AppScope.of(context).repository,
        widget.store,
      );
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
        overview.setForeground(false);
      }
      _downloads = overview;
    }
    _converter ??= DownloadConverter(
      AppScope.of(context).repository,
      _downloads!,
    );
    _merges ??= MergeQueue(AppScope.of(context).repository)
      ..onFinished = _mergeFinished;
    _followUpdater ??= FollowUpdater(
      AppScope.of(context).repository,
      widget.store,
    )..start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _downloads?.setForeground(true);
        _followUpdater?.trigger(delay: const Duration(seconds: 3));
        unawaited(_openPendingFollow());
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _downloads?.setForeground(false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(_followFocus);
    for (final node in _tabFocus) {
      node.dispose();
    }
    for (final scroll in _tabScrolls) {
      scroll.dispose();
    }
    _followEntry.dispose();
    _mineEntry.dispose();
    _header.dispose();
    _barsShown.dispose();
    _exitWindow?.cancel();
    _startupTimer?.cancel();
    _moduleUpdateTimer?.cancel();
    _converter?.dispose();
    _merges?.dispose();
    _downloads?.dispose();
    _followUpdater?.dispose();
    super.dispose();
  }

  List<AppTab> get _tabs => [
    for (final tab in AppTab.values)
      if (switch (tab) {
        AppTab.explore => widget.store.canBrowse,
        AppTab.history =>
          widget.store.historyTab && !AppScope.of(context).television,
        AppTab.follow || AppTab.live || AppTab.mine => true,
      })
        tab,
  ];

  /// 点击追剧更新通知进来：能找到剧就直达详情，新季等不在追剧列表里的
  /// 先落到追剧页看角标。
  Future<void> _openPendingFollow() async {
    final id = await FollowNotifier.takePendingDramaId();
    if (id == null || !mounted) return;
    final drama = widget.store.favorites
        .where((item) => item.id == id)
        .firstOrNull;
    if (drama == null) {
      _select(AppTab.follow);
      return;
    }
    await openPage<void>(
      context,
      (_) => DetailPage(store: widget.store, drama: drama),
    );
  }

  void _select(AppTab tab) {
    _barsShown.value = true;
    _visitedTabs.add(tab);
    setState(() => _tab = tab);
    if (tab == AppTab.follow) _followUpdater?.trigger();
  }

  bool _scrolled(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (metrics.axis != Axis.vertical) return false;
    if (notification is ScrollStartNotification) {
      _scrollVelocity = VelocityTracker.withKind(PointerDeviceKind.touch);
    }
    if (metrics.pixels <= metrics.minScrollExtent) {
      if (!_barsShown.value) _barsShown.value = true;
    } else if (notification is ScrollUpdateNotification &&
        !metrics.outOfRange) {
      final delta = notification.scrollDelta ?? 0;
      if (delta > 0) {
        if (_barsShown.value) _barsShown.value = false;
      } else if (delta < 0 && !_barsShown.value) {
        _scrollVelocity.addPosition(
          _scrollClock.elapsed,
          Offset(0, metrics.pixels),
        );
        final velocity =
            _scrollVelocity.getVelocityEstimate()?.pixelsPerSecond.dy ?? 0;
        if (-velocity >= _revealVelocity) _barsShown.value = true;
      }
    }
    return false;
  }

  bool get _v3Ui => widget.store.v3Ui;

  /// 启动默认落在红果短剧的预览流上（站源 id 固定为 hongguo）。
  static const String _startTab = hongguoSourceId;

  /// 冷启动把站源拉回红果。站源跟着上次的选择写进 settings，
  /// 不重置的话重开 App 还停在退出前那个模块的首页，像没退出去。
  Future<void> _resetToStartSource() async {
    final store = widget.store;
    if (store.source == _startTab) return;
    if (!SourceSite.isAvailable(_startTab)) return;
    if (!store.sourceEnabled(_startTab)) return;
    if (!store.allowsSource(_startTab)) return;
    try {
      await store.setSource(_startTab);
    } catch (_) {}
  }

  void _tap(AppTab tab) {
    if (tab != _tab) return _select(tab);
    final navigator = _navigator;
    if (navigator != null && navigator.canPop()) {
      return navigator.popUntil((route) => route.isFirst);
    }
    if (tab == AppTab.explore) {
      if (_v3Ui) return _v3Home.currentState?.reselect();
      return _explore.currentState?.reselect();
    }
    for (final position in _tabScrolls[tab.index].positions) {
      if (position.pixels <= position.minScrollExtent) continue;
      unawaited(
        position.animateTo(
          position.minScrollExtent,
          duration: Motion.of(context, Motion.long),
          curve: Motion.enter,
        ),
      );
    }
  }

  void _mergeFinished(MergeTask task) {
    if (task.state == MergeState.cancelled) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          task.state == MergeState.done
              ? '「${task.fileName}」${task.message}'
              : tr('「{0}」合并失败：{1}', [task.fileName, task.message]),
        ),
      ),
    );
  }

  void _followFocus() {
    final previous = _lastFocus;
    final focused = _lastFocus = FocusManager.instance.primaryFocus;
    final index = _tabFocus.indexWhere((node) => node == focused);
    if (index < 0) return;
    if (previous?.ancestors.contains(_header) ?? false) {
      _select(AppTab.values[index]);
    } else if (index != _tab.index) {
      _tabFocus[_tab.index].requestFocus();
    }
  }

  Future<void> _back() async {
    final navigator = _navigator;
    if (navigator != null && await navigator.maybePop()) return;
    if (!mounted) return;
    final television = AppScope.of(context).television;
    final home = _tabs.first;
    if (_tab == home && (!television || _headerFocused)) {
      _armExit();
      return;
    }
    if (_tab == AppTab.explore) {
      if (_v3Ui) {
        _v3Home.currentState?.refresh();
      } else {
        _explore.currentState?.refresh();
      }
    }
    _select(home);
    if (television) _tabFocus[home.index].requestFocus();
  }

  void _armExit() {
    const window = Duration(seconds: 2);
    setState(() {
      _exitWindow = Timer(window, () {
        if (mounted) setState(() => _exitWindow = null);
      });
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(tr('再按一次返回退出应用')), duration: window),
      );
  }

  Widget _root(AppTab tab) => switch (tab) {
    AppTab.explore =>
      _v3Ui
          ? V3Home(key: _v3Home, store: widget.store, initialTabId: _startTab)
          : ExplorePage(key: _explore, store: widget.store, initialTabId: _startTab),
    AppTab.follow => FollowPage(
      store: widget.store,
      updater: _followUpdater,
      entryFocus: _followEntry,
      onExitUp: _tabFocus[AppTab.follow.index].requestFocus,
    ),
    AppTab.live => LivePage(
      onOpenSite: (siteId) async {
        try {
          await widget.store.setSource(siteId);
        } catch (_) {
          return;
        }
        if (!mounted) return;
        setState(() => _tab = AppTab.explore);
      },
    ),
    AppTab.history => HistoryPage(store: widget.store, root: true),
    AppTab.mine => MinePage(
      store: widget.store,
      downloads: _downloads!,
      converter: _converter!,
      merges: _merges!,
      entryFocus: _mineEntry,
      onExitUp: _tabFocus[AppTab.mine.index].requestFocus,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final tabs = _tabs;
    final home = tabs.first;
    if (!tabs.contains(_tab)) _tab = home;
    _visitedTabs.add(_tab);
    final stack = NotificationListener<NavigationNotification>(
      onNotification: (_) {
        setState(() {});
        return false;
      },
      child: IndexedStack(
        index: _tab.index,
        children: [
          for (final tab in AppTab.values)
            if ((tab == AppTab.explore && !widget.store.canBrowse) ||
                !_visitedTabs.contains(tab))
              const SizedBox.shrink()
            else
              TickerMode(
                enabled: tab == _tab,
                child: _FreezeOffstage(
                  frozen: tab != _tab,
                  child: _TabFade(
                    selected: tab == _tab,
                    child: Navigator(
                      key: _navigators[tab.index],
                      routeTraversalEdgeBehavior:
                          TraversalEdgeBehavior.parentScope,
                      routeDirectionalTraversalEdgeBehavior:
                          TraversalEdgeBehavior.parentScope,
                      onGenerateInitialRoutes: (_, _) => [
                        MaterialPageRoute<void>(
                          builder: (_) => PrimaryScrollController(
                            controller: _tabScrolls[tab.index],
                            child: _root(tab),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
    final pages = ShellForeground(
      foreground: ModalRoute.of(context)?.isCurrent ?? true,
      child: stack,
    );
    final covered = _navigator?.canPop() ?? false;
    return PopScope(
      canPop:
          _exitWindow != null &&
          _tab == home &&
          !covered &&
          (!television || _headerFocused),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: switch (AppScope.formFactorOf(context)) {
        FormFactor.phone => ShellBars(
          notifier: _barsShown,
          child: Scaffold(
            // V3 内容滑到悬浮深色胶囊底栏下（各 tab 底部已留白）。
            extendBody: _v3Ui,
            body: NotificationListener<ScrollNotification>(
              onNotification: _scrolled,
              child: pages,
            ),
            bottomNavigationBar: ValueListenableBuilder<bool>(
              valueListenable: _barsShown,
              builder: (context, shown, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DockedPlaybackBar(
                    store: widget.store,
                    bottomInset: covered || !shown,
                  ),
                  if (!covered)
                    HideOnScroll(
                      alignment: Alignment.topCenter,
                      child: FloatingTabBar(
                        names: [for (final tab in tabs) tab.name],
                        // V3 手机底栏文案/图标对齐参考图：发现/追剧/最近观看/设置
                        // + 指南针/书签/时钟/齿轮；经典模式保持首页/历史/我的。
                        labels: [
                          for (final tab in tabs)
                            _v3Ui
                                ? switch (tab) {
                                    AppTab.explore => tr('发现'),
                                    AppTab.follow => tr('追剧'),
                                    AppTab.live => tr('直播'),
                                    AppTab.history => tr('最近观看'),
                                    AppTab.mine => tr('设置'),
                                  }
                                : tab.label,
                        ],
                        icons: [
                          for (final tab in tabs)
                            _badged(
                              tab,
                              Icon(
                                _v3Ui
                                    ? switch (tab) {
                                        AppTab.explore =>
                                          Icons.explore_outlined,
                                        AppTab.follow =>
                                          Icons.bookmark_border_rounded,
                                        AppTab.live =>
                                          Icons.live_tv_outlined,
                                        AppTab.history => Icons.history_rounded,
                                        AppTab.mine => Icons.settings_outlined,
                                      }
                                    : tab.icon,
                              ),
                            ),
                        ],
                        selectedIcons: [
                          for (final tab in tabs)
                            _badged(
                              tab,
                              Icon(
                                _v3Ui
                                    ? switch (tab) {
                                        AppTab.explore => Icons.explore_rounded,
                                        AppTab.follow => Icons.bookmark_rounded,
                                        AppTab.live => Icons.live_tv_rounded,
                                        AppTab.history => Icons.history_rounded,
                                        AppTab.mine => Icons.settings_rounded,
                                      }
                                    : tab.selectedIcon,
                              ),
                            ),
                        ],
                        selected: tabs.indexOf(_tab),
                        v3: _v3Ui,
                        // 搜索圆钮只在 V3 底栏出现；经典主题顶栏已有
                        // 搜索钮，底栏不再重复放一个。
                        onSearch:
                            _v3Ui &&
                                widget.store.canBrowse &&
                                widget.store.source.isNotEmpty
                            ? () => openSearch(
                                context,
                                widget.store,
                                SourceSite.byId(widget.store.source),
                              )
                            : null,
                        onTap: (index) => _tap(tabs[index]),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        FormFactor.pad || FormFactor.window => _wide(pages),
        // TV 左侧导航栏 + 右侧内容区。子页 covered 时整栏隐藏，
        // 内容全宽（与原顶栏 covered 时隐藏一致），左栏不可聚焦。
        FormFactor.television => Scaffold(
          body: Row(
            children: [
              if (!covered)
                Focus(
                  focusNode: _header,
                  canRequestFocus: false,
                  skipTraversal: true,
                  onFocusChange: (focused) =>
                      setState(() => _headerFocused = focused),
                  onKeyEvent: (_, event) {
                    // 左栏按右进入内容：追剧/我的有固定入口焦点，
                    // 其余页交给方向遍历找右侧最近的可聚焦项。
                    final entry = switch (_tab) {
                      AppTab.follow => _followEntry,
                      AppTab.mine => _mineEntry,
                      AppTab.explore || AppTab.history || AppTab.live =>
                        null,
                    };
                    if (event is KeyUpEvent ||
                        event.logicalKey != LogicalKeyboardKey.arrowRight ||
                        entry?.context == null) {
                      return KeyEventResult.ignored;
                    }
                    revealFocus(entry!);
                    return KeyEventResult.handled;
                  },
                  child: _televisionNav(),
                ),
              Expanded(
                child: SafeArea(left: covered, child: pages),
              ),
            ],
          ),
        ),
      },
    );
  }

  Widget _badged(AppTab tab, Widget icon) => tab == AppTab.mine
      ? _DownloadBadge(downloads: _downloads!, child: icon)
      : icon;

  /// TV 左侧图标导航栏（短剧之家暖黑窄栏，选中白胶囊黑字）：
  /// 图标 + 小字竖排，搜索/站源沉底，给内容区让出宽度。
  /// 整栏就是原顶栏的 _header 焦点作用域——栏内上下移动即切 tab
  /// （见 _followFocus），按右进内容，内容里按返回先回左栏
  /// （见 _back），语义与顶栏时代一致，只是方向从横排变竖排。
  Widget _televisionNav() {
    final visibleTabs = _tabs;
    final store = widget.store;
    final source = store.canBrowse && store.source.isNotEmpty
        ? SourceSite.byId(store.source)
        : null;
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: _v3Ui ? V3.bgPrimary : colors.surfaceContainer,
        border: Border(
          right: BorderSide(
            color: _v3Ui
                ? V3.glassCardBorder
                : colors.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
      ),
      child: SafeArea(
        right: false,
        child: SizedBox(
          width: _v3Ui ? 88 : 188,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              _v3Ui ? 10 : 16,
              28,
              _v3Ui ? 10 : 16,
              24,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(_v3Ui ? 0 : 14, 0, 0, 30),
                  child: Column(
                    crossAxisAlignment: _v3Ui
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('糖果TV'),
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: _v3Ui ? 17 : 26,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                          color: _v3Ui ? Colors.white : null,
                        ),
                      ),
                      if (!_v3Ui) ...[
                        const SizedBox(height: 4),
                        Text(
                          tr('好剧 · 好时光'),
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                for (final tab in visibleTabs) ...[
                  _TelevisionTab(
                    tab: tab,
                    selected: tab == _tab,
                    autofocus: tab == visibleTabs.first,
                    focusNode: _tabFocus[tab.index],
                    badged: _badged,
                    compact: _v3Ui,
                    onTap: () => _select(tab),
                  ),
                  const SizedBox(height: 8),
                ],
                const Spacer(),
                if (source != null) ...[
                  // TV 顶栏整行隐藏，排行榜/刷一刷原先在电视上无入口
                  // （刷一刷本身已支持遥控上下键）；沉到左栏底部补齐，
                  // 双主题一致。无站源时与搜索/切源一同隐藏，不进死页。
                  _TelevisionNavAction(
                    icon: Icons.leaderboard_rounded,
                    label: tr('排行榜'),
                    compact: _v3Ui,
                    onTap: () =>
                        openPage(context, (_) => RankingsPage(store: store)),
                  ),
                  const SizedBox(height: 8),
                  _TelevisionNavAction(
                    icon: Icons.shuffle_rounded,
                    label: tr('刷一刷'),
                    compact: _v3Ui,
                    onTap: () =>
                        openPage(context, (_) => SwipeFeedPage(store: store)),
                  ),
                  const SizedBox(height: 8),
                  _TelevisionNavAction(
                    icon: Icons.search_rounded,
                    label: tr('搜索'),
                    compact: _v3Ui,
                    onTap: () => openSearch(context, store, source),
                  ),
                  const SizedBox(height: 8),
                  Builder(
                    builder: (anchor) => _TelevisionNavAction(
                      icon: Icons.public_rounded,
                      label: source.name,
                      compact: _v3Ui,
                      onTap: () => pickSource(anchor, store),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _wide(Widget pages) {
    // 横屏矮屏强制收窄左栏，不占内容宽度。
    // V3 窗口（PC）参考短剧之家 PC 版：默认左侧窄图标栏，
    // 只有超宽屏（>=1560）才允许展开带文字的侧栏。
    // 判定走 WindowBreakpoints 离散断点，缩放时不逐像素重建（上游 09683df）。
    final v3Window =
        _v3Ui && AppScope.formFactorOf(context) == FormFactor.window;
    final roomy =
        AppScope.sidebarRoomyOf(context) &&
        (!v3Window || AppScope.ultraWideOf(context));
    final expanded = roomy && widget.store.sideBarExpanded;
    // PC 界面精简：侧栏三态（展开/图标栏/完全隐藏），空间留给
    // 内容。菜单钮或 Ctrl+B 循环切换；隐藏后鼠标移到左缘或
    // Ctrl+B 找回。窄窗不展开文字栏，但仍可隐藏。
    final hidden = widget.store.sideBarHidden;
    void cycleSidebar() {
      if (hidden) {
        widget.store.setSideBarHidden(false);
        widget.store.setSideBarExpanded(false);
      } else if (expanded) {
        widget.store.setSideBarExpanded(false);
      } else {
        widget.store.setSideBarHidden(true);
      }
    }

    final bodyContent = Column(
      children: [
        Expanded(child: pages),
        DockedPlaybackBar(store: widget.store, bottomInset: true),
      ],
    );
    final scaffold = Scaffold(
      body: Row(
        children: [
          if (!hidden)
            _SideBar(
              v3: _v3Ui,
              tabs: _tabs,
              selected: _tab,
              expanded: expanded,
              badged: _badged,
              onSelect: _tap,
              onToggle: cycleSidebar,
            ),
          Expanded(
            child: RepaintBoundary(
              child: Builder(
                builder: (body) => MediaQuery.paddingOf(body).left == 0
                    ? bodyContent
                    : MediaQuery.removePadding(
                        context: body,
                        removeLeft: true,
                        child: bodyContent,
                      ),
              ),
            ),
          ),
        ],
      ),
    );
    // PC 快捷键：Ctrl+B 侧栏三态、Ctrl+K/Ctrl+F 搜索、
    // Ctrl+1~4 切页。输入框里同样生效（组合键不抢打字）。
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB, control: true):
            cycleSidebar,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true):
            _openSearchShortcut,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _openSearchShortcut,
        for (final (index, tab) in _tabs.indexed)
          SingleActivator(
            [
              LogicalKeyboardKey.digit1,
              LogicalKeyboardKey.digit2,
              LogicalKeyboardKey.digit3,
              LogicalKeyboardKey.digit4,
            ][index],
            control: true,
          ): () =>
              _tap(tab),
      },
      child: Focus(
        autofocus: true,
        child: hidden
            ? Stack(
                children: [
                  scaffold,
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: 10,
                    child: MouseRegion(
                      onEnter: (_) => widget.store.setSideBarHidden(false),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ],
              )
            : scaffold,
      ),
    );
  }

  void _openSearchShortcut() {
    final store = widget.store;
    if (!store.canBrowse || store.source.isEmpty) return;
    openSearch(context, store, SourceSite.byId(store.source));
  }
}

typedef _SideMetrics = ({
  double width,
  double inset,
  double top,
  double menuGap,
  double spacing,
  double itemHeight,
  double iconSize,
  double labelSize,
  EdgeInsets labelPadding,
});

_SideMetrics _sideMetrics({
  required bool desktop,
  required bool expanded,
  bool compact = false,
}) => desktop
    ? (
        width: expanded
            ? 208
            : compact
            ? 64
            : 68,
        inset: compact ? 8 : 10,
        top: 12,
        menuGap: 8,
        spacing: 4,
        itemHeight: 48,
        iconSize: 22,
        labelSize: 14,
        // 收起时图标在窄栏内居中：栏宽 68、内边距 10、图标 22。
        labelPadding: EdgeInsets.fromLTRB(expanded ? 15 : 13, 0, 14, 0),
      )
    : (
        width: expanded
            ? 232
            : compact
            ? 64
            : 88,
        inset: compact ? 8 : 16,
        top: 8,
        menuGap: 12,
        spacing: 4,
        itemHeight: 56,
        iconSize: 24,
        labelSize: 15,
        labelPadding: const EdgeInsets.fromLTRB(16, 0, 20, 0),
      );

class _FreezeOffstage extends StatefulWidget {
  const _FreezeOffstage({required this.frozen, required this.child});
  final bool frozen;
  final Widget child;

  @override
  State<_FreezeOffstage> createState() => _FreezeOffstageState();
}

class _FreezeOffstageState extends State<_FreezeOffstage> {
  MediaQueryData? _mediaQuery;

  @override
  Widget build(BuildContext context) {
    final live = !widget.frozen || _mediaQuery == null;
    if (live) {
      _mediaQuery = MediaQuery.of(context);
    }
    return MediaQuery(
      data: _mediaQuery!,
      child: _FreezeLayoutOffstage(frozen: widget.frozen, child: widget.child),
    );
  }
}

class _FreezeLayoutOffstage extends SingleChildRenderObjectWidget {
  const _FreezeLayoutOffstage({required this.frozen, required super.child});
  final bool frozen;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderFreezeLayoutOffstage(frozen);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFreezeLayoutOffstage renderObject,
  ) {
    renderObject.frozen = frozen;
  }
}

class _RenderFreezeLayoutOffstage extends RenderProxyBox {
  _RenderFreezeLayoutOffstage(this._frozen);
  bool _frozen;
  bool _hasLaidOutChild = false;

  set frozen(bool value) {
    if (_frozen == value) return;
    _frozen = value;
    if (!_frozen) markNeedsLayout();
  }

  @override
  void adoptChild(RenderObject child) {
    _hasLaidOutChild = false;
    super.adoptChild(child);
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final bounded = constraints.hasBoundedWidth && constraints.hasBoundedHeight;
    if (_frozen && _hasLaidOutChild && bounded) {
      size = constraints.biggest;
      return;
    }
    if (bounded) {
      size = constraints.biggest;
      child.layout(BoxConstraints.tight(size), parentUsesSize: false);
    } else {
      child.layout(constraints, parentUsesSize: true);
      size = child.size;
    }
    _hasLaidOutChild = true;
  }
}

class _TabFade extends StatelessWidget {
  const _TabFade({required this.selected, required this.child});
  final bool selected;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedOpacity(
    opacity: selected ? 1 : 0,
    duration: selected ? Motion.of(context, Motion.medium) : Duration.zero,
    curve: Motion.enter,
    child: child,
  );
}

class _SideBar extends StatefulWidget {
  const _SideBar({
    required this.tabs,
    this.v3 = false,
    required this.selected,
    required this.expanded,
    required this.badged,
    required this.onSelect,
    this.onToggle,
  });
  final List<AppTab> tabs;
  final AppTab selected;
  final bool expanded;
  final Widget Function(AppTab tab, Widget icon) badged;
  final ValueChanged<AppTab> onSelect;
  final VoidCallback? onToggle;

  /// V3 侧栏：暖黑底 + 选中白色胶囊黑字（短剧之家风格）。
  final bool v3;

  @override
  State<_SideBar> createState() => _SideBarState();
}

class _SideBarState extends State<_SideBar> {
  bool? _desktop;
  bool _roomy = false;

  @override
  Widget build(BuildContext context) {
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    final roomy = widget.onToggle != null;
    final animate = _desktop == desktop && _roomy == roomy;
    _desktop = desktop;
    _roomy = roomy;
    final expanded = widget.expanded;
    final onToggle = widget.onToggle;
    final metrics = _sideMetrics(
      desktop: desktop,
      expanded: expanded,
      compact: MediaQuery.sizeOf(context).height < 540,
    );
    return Material(
      color: widget.v3
          ? V3.bgPrimary
          : Theme.of(context).colorScheme.surfaceContainer,
      child: SafeArea(
        right: false,
        child: AnimatedContainer(
          key: const ValueKey('side-bar'),
          duration: animate
              ? Motion.of(context, expanded ? Motion.long : Motion.medium)
              : Duration.zero,
          curve: expanded ? Motion.enter : Motion.exit,
          width: metrics.width,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              metrics.inset,
              metrics.top,
              metrics.inset,
              12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: metrics.spacing,
              children: [
                Padding(
                  padding: EdgeInsets.only(bottom: metrics.menuGap),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: SizedBox(
                      width: 56,
                      height: 48,
                      child: onToggle == null
                          ? null
                          : Center(
                              child: BarButton(
                                icon: Icons.menu_rounded,
                                tooltip: expanded
                                    ? tr('收起侧栏（Ctrl+B）')
                                    : tr('隐藏侧栏（Ctrl+B）'),
                                onPressed: onToggle,
                              ),
                            ),
                    ),
                  ),
                ),
                for (final tab in widget.tabs)
                  _SideItem(
                    v3: widget.v3,
                    tab: tab,
                    selected: tab == widget.selected,
                    expanded: expanded,
                    metrics: metrics,
                    badged: widget.badged,
                    onTap: () => widget.onSelect(tab),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SideItem extends StatelessWidget {
  const _SideItem({
    required this.tab,
    this.v3 = false,
    required this.selected,
    required this.expanded,
    required this.metrics,
    required this.badged,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final bool expanded;
  final bool v3;
  final _SideMetrics metrics;
  final Widget Function(AppTab tab, Widget icon) badged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = v3
        ? (selected ? V3.onPillWhite : V3.textTertiary)
        : selected
        ? colors.onSecondaryContainer
        : colors.onSurfaceVariant;
    final icon = badged(
      tab,
      ToggleIconSwitcher(
        child: Icon(
          selected ? tab.selectedIcon : tab.icon,
          key: ValueKey(selected),
          color: color,
          size: metrics.iconSize,
        ),
      ),
    );
    final duration = Motion.of(context, Motion.medium);
    final item = AnimatedContainer(
      duration: duration,
      curve: Motion.standard,
      clipBehavior: Clip.antiAlias,
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        color: selected && v3
            ? V3.pillWhite
            : selected
            ? colors.secondaryContainer
            : Colors.transparent,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: ValueKey('nav-${tab.name}'),
          onTap: onTap,
          child: SizedBox(
            height: metrics.itemHeight,
            child: Padding(
              padding: EdgeInsets.only(left: metrics.labelPadding.left),
              child: Row(
                children: [
                  icon,
                  const SizedBox(width: 12),
                  Expanded(
                    child: ExcludeSemantics(
                      excluding: !expanded,
                      child: AnimatedOpacity(
                        opacity: expanded ? 1 : 0,
                        alwaysIncludeSemantics: true,
                        duration: Motion.of(context, Motion.short),
                        curve: expanded
                            ? const Interval(0.4, 1, curve: Motion.enter)
                            : Motion.exit,
                        child: AnimatedDefaultTextStyle(
                          duration: duration,
                          curve: Motion.standard,
                          style: theme.textTheme.titleSmall!.copyWith(
                            fontSize: metrics.labelSize,
                            fontWeight: selected
                                ? FontWeight.w600
                                : FontWeight.w600,
                            color: color,
                          ),
                          child: Padding(
                            padding: EdgeInsets.only(
                              right: metrics.labelPadding.right,
                            ),
                            child: Text(
                              tab.label,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Semantics(
      selected: selected,
      child: FocusRing(
        radius: metrics.itemHeight / 2,
        child: expanded ? item : Tooltip(message: tab.label, child: item),
      ),
    );
  }
}

class _DownloadBadge extends StatelessWidget {
  const _DownloadBadge({required this.downloads, required this.child});
  final DownloadOverview downloads;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, child) {
      final count = downloads.active;
      return Badge(
        isLabelVisible: count > 0,
        label: ToggleIconSwitcher(
          child: Text(
            count > 99 ? '99+' : '$count',
            key: ValueKey(count > 99 ? 100 : count),
          ),
        ),
        child: child,
      );
    },
    child: child,
  );
}

/// TV 左栏导航项：图标 + 文字，V3 选中白色胶囊黑字；
/// 焦点态由 FocusRing 描边 + 放大表示（栏内移动即选中，见 _followFocus）。
class _TelevisionTab extends StatelessWidget {
  const _TelevisionTab({
    required this.tab,
    required this.selected,
    required this.autofocus,
    required this.focusNode,
    required this.badged,
    required this.onTap,
    this.compact = false,
  });
  final AppTab tab;
  final bool selected;
  final bool autofocus;
  final FocusNode focusNode;
  final Widget Function(AppTab tab, Widget icon) badged;
  final VoidCallback onTap;

  /// 窄图标栏：图标上、12 号小字下，选中白色圆角块黑字。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = selected
        ? (compact ? V3.onPillWhite : Colors.white)
        : compact
        ? V3.textTertiary
        : colors.onSurfaceVariant;
    return Semantics(
      selected: selected,
      child: FocusRing(
        radius: compact ? 16 : 26,
        child: AnimatedContainer(
          duration: Motion.of(context, Motion.medium),
          curve: Motion.standard,
          decoration: ShapeDecoration(
            shape: compact
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  )
                : const StadiumBorder(),
            color: selected
                ? (compact ? V3.pillWhite : V3.accentSolid)
                : Colors.transparent,
          ),
          child: Material(
            type: MaterialType.transparency,
            shape: compact
                ? RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  )
                : const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: ValueKey('nav-${tab.name}'),
              focusNode: focusNode,
              autofocus: autofocus,
              focusColor: Colors.transparent,
              onTap: onTap,
              child: SizedBox(
                height: compact ? 66 : 52,
                child: compact
                    ? Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          badged(
                            tab,
                            Icon(
                              selected ? tab.selectedIcon : tab.icon,
                              size: 24,
                              color: foreground,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            tab.label,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: selected
                                  ? FontWeight.w600
                                  : FontWeight.w600,
                              color: foreground,
                            ),
                          ),
                        ],
                      )
                    : Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: Row(
                          children: [
                            badged(
                              tab,
                              Icon(
                                selected ? tab.selectedIcon : tab.icon,
                                size: 22,
                                color: foreground,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Text(
                              tab.label,
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w600,
                                color: foreground,
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// TV 左栏底部动作项（搜索 / 切换站源）：与导航项同形，但永不选中。
class _TelevisionNavAction extends StatelessWidget {
  const _TelevisionNavAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.compact = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final foreground = compact
        ? V3.textTertiary
        : Theme.of(context).colorScheme.onSurfaceVariant;
    return FocusRing(
      radius: compact ? 16 : 26,
      child: Material(
        type: MaterialType.transparency,
        shape: compact
            ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))
            : const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusColor: Colors.transparent,
          onTap: onTap,
          child: SizedBox(
            height: compact ? 66 : 52,
            child: compact
                ? Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icon, size: 24, color: foreground),
                      const SizedBox(height: 4),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: foreground,
                          ),
                        ),
                      ),
                    ],
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    child: Row(
                      children: [
                        Icon(icon, size: 22, color: foreground),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: foreground,
                            ),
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
}

/// 手机端浮动胶囊导航：64 高、32 圆角、距底 12，选中态是白色药丸 + 反色文字。
/// 全站只保留这一种底部导航形态，读写逻辑仍走 AppShell 的 _tab / _tap。
///
/// 切换动画：选中胶囊不是原地淡入淡出，而是弹簧驱动滑到目标格——
/// 滑动中按速度横向拉伸、纵向压扁（破壳起泡的加速感），到站轻微
/// 过冲再回弹落定；图标/文字颜色随胶囊位置渐变，胶囊压到哪格哪格亮。
/// 两套主题（经典/V3）共用同一套滑动逻辑，只换胶囊颜色与内边距。
class FloatingTabBar extends StatefulWidget {
  const FloatingTabBar({
    super.key,
    required this.names,
    required this.labels,
    required this.icons,
    required this.selectedIcons,
    required this.selected,
    required this.onTap,
    this.v3 = false,
    this.onSearch,
  });

  /// V3 样式：悬浮深色胶囊栏 + 独立搜索圆钮（短剧之家风格）。
  final bool v3;

  /// V3 搜索圆钮动作（打开搜索页）；为空不显示圆钮。
  final VoidCallback? onSearch;
  final List<String> names;
  final List<String> labels;
  final List<Widget> icons;
  final List<Widget> selectedIcons;
  final int selected;
  final ValueChanged<int> onTap;

  @override
  State<FloatingTabBar> createState() => _FloatingTabBarState();
}

class _FloatingTabBarState extends State<FloatingTabBar>
    with SingleTickerProviderStateMixin {
  /// 胶囊位置，单位是「第几格」，可为小数（滑动中/过冲时越界）。
  late final AnimationController _pos = AnimationController.unbounded(
    vsync: this,
    value: widget.selected.toDouble(),
  );

  @override
  void didUpdateWidget(FloatingTabBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected != oldWidget.selected) _slide();
  }

  void _slide() {
    final target = widget.selected.toDouble();
    if (Motion.reduced(context) || (target - _pos.value).abs() < 0.001) {
      _pos.stop();
      _pos.value = target;
      return;
    }
    // 欠阻尼弹簧：起步加速、到站过冲约 4% 再回弹，连点换向时
    // 带上当前速度，不会急停重来。stiffness 300 落定约 0.4 秒。
    _pos.animateWith(
      SpringSimulation(
        SpringDescription.withDampingRatio(
          mass: 1,
          stiffness: 300,
          ratio: 0.72,
        ),
        _pos.value,
        target,
        _pos.velocity,
      ),
    );
  }

  @override
  void dispose() {
    _pos.dispose();
    super.dispose();
  }

  /// 某格被胶囊「压住」的程度 0..1（平滑阶梯），驱动颜色渐变。
  static double _focus(double pos, int index) {
    final f = (1 - (pos - index).abs()).clamp(0.0, 1.0);
    return f * f * (3 - 2 * f);
  }

  /// 胶囊轨道：底层滑动胶囊 + 上层等宽格子。
  /// [insetH]/[insetV] 是静止时胶囊距格子边缘的内边距。
  Widget _track({
    required Color capsuleColor,
    required ShapeBorder capsuleShape,
    required double insetH,
    required double insetV,
    required Widget Function(int index, double pos, double speed) item,
  }) {
    return SizedBox(
      height: 64,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final count = widget.labels.length;
          final slot = constraints.maxWidth / count;
          return AnimatedBuilder(
            animation: _pos,
            builder: (context, _) {
              final raw = _pos.value;
              // 首尾格过冲不许冲出栏外：位置钳住，多出的量转成
              // 撞墙挤压（更宽更扁），回弹感还在。
              final pos = raw.clamp(0.0, (count - 1).toDouble());
              final wall = (raw - pos).abs();
              // 速度归一化 0..1：滑一格峰值约 11 格/秒。
              final speed = (_pos.velocity.abs() / 13).clamp(0.0, 1.0);
              // 起泡拉伸：越快拉得越长、压得越扁；中心朝运动方向
              // 多探一点，像壳被顶破先冒头。静止时严格回到原尺寸。
              final stretch = (speed * 0.22 + wall * 0.45).clamp(0.0, 0.3);
              final width = slot - insetH * 2 + slot * stretch;
              final height =
                  (64 - insetV * 2) * (1 - speed * 0.09 - wall * 0.18);
              final direction = _pos.velocity.sign;
              var left =
                  slot * (pos + 0.5) +
                  direction * slot * stretch * 0.22 -
                  width / 2;
              final maxLeft = constraints.maxWidth - width - 2;
              left = maxLeft <= 2 ? 2 : left.clamp(2.0, maxLeft);
              return Stack(
                children: [
                  Positioned(
                    left: left,
                    top: (64 - height) / 2,
                    width: width,
                    height: height,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        color: capsuleColor,
                        shape: capsuleShape,
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      for (var index = 0; index < count; index++)
                        Expanded(child: item(index, pos, speed)),
                    ],
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.v3) return _v3Bar(context);
    final skin = appSkinOf(context);
    final colors = Theme.of(context).colorScheme;
    final viewPadding = MediaQuery.viewPaddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16 + viewPadding.left,
        6,
        16 + viewPadding.right,
        12 + viewPadding.bottom,
      ),
      // 经典底栏毛玻璃：半透明面 + 细描边 + 真背景模糊（单处）。
      child: GlassSurface(
        radius: 32,
        color: skin.card.withValues(
          alpha: Theme.of(context).brightness == Brightness.dark ? 0.72 : 0.62,
        ),
        borderColor: skin.border,
        child: _track(
          capsuleColor: colors.primaryContainer.withValues(alpha: 0.65),
          capsuleShape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(26),
          ),
          insetH: 6,
          insetV: 6,
          item: (index, pos, speed) => _item(context, skin, index, pos, speed),
        ),
      ),
    );
  }

  Widget _item(
    BuildContext context,
    AppSkin skin,
    int index,
    double pos,
    double speed,
  ) {
    final active = index == widget.selected;
    final focus = _focus(pos, index);
    final colors = Theme.of(context).colorScheme;
    final iconColor = Color.lerp(
      skin.tertiaryText,
      colors.onPrimaryContainer,
      focus,
    )!;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(26),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('nav-${widget.names[index]}'),
        onTap: () => widget.onTap(index),
        splashColor: colors.primaryContainer.withValues(alpha: 0.35),
        child: Center(
          child: Transform.scale(
            // 胶囊压到时图标轻轻鼓一下，速度越快鼓得越明显。
            scale: 1 + 0.08 * focus * speed,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconTheme(
                  data: IconThemeData(size: 22, color: iconColor),
                  child: focus > 0.5
                      ? widget.selectedIcons[index]
                      : widget.icons[index],
                ),
                // 标签随胶囊滑入展开，不在点按瞬间把图标顶偏。
                AnimatedSize(
                  duration: Motion.of(context, Motion.medium),
                  curve: Motion.enter,
                  child: active
                      ? Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: Text(
                            widget.labels[index],
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: Color.lerp(
                                skin.tertiaryText,
                                skin.background,
                                focus,
                              ),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _v3Bar(BuildContext context) {
    final viewPadding = MediaQuery.viewPaddingOf(context);
    return Padding(
      // 虚拟键/挖孔安全区：底栏不压系统手势条，横屏不压刘海侧。
      padding: EdgeInsets.fromLTRB(
        14 + viewPadding.left,
        6,
        14 + viewPadding.right,
        10 + viewPadding.bottom,
      ),
      child: Row(
        children: [
          Expanded(
            child: V3Glass(
              radius: 999,
              color: const Color(0xE61E1713),
              borderColor: V3.glassCardBorder,
              child: _track(
                // 参考图：选中白字压满高灰胶囊（上下各留 5）。
                capsuleColor: Colors.white.withValues(alpha: 0.20),
                capsuleShape: const SquircleBorder(radius: V3.radiusChip),
                insetH: 4,
                insetV: 5,
                item: _v3Item,
              ),
            ),
          ),
          if (widget.onSearch != null) ...[
            const SizedBox(width: 10),
            GlassBackdrop(
              radius: 32,
              child: Material(
                color: const Color(0xD11E1713),
                shape: const CircleBorder(
                  side: BorderSide(color: V3.glassCardBorder),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('nav-search'),
                  onTap: widget.onSearch,
                  splashColor: Colors.transparent,
                  highlightColor: Colors.white.withValues(alpha: 0.06),
                  child: SizedBox(
                    width: 64,
                    height: 64,
                    child: Tooltip(
                      message: tr('搜索'),
                      child: const Icon(
                        Icons.search_rounded,
                        size: 27,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _v3Item(int index, double pos, double speed) {
    final focus = _focus(pos, index);
    // 参考图：未选中图标/字为浅灰，选中白字；滑动中随胶囊渐变。
    final color = Color.lerp(const Color(0xFFB9B1A8), Colors.white, focus)!;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('nav-${widget.names[index]}'),
        onTap: () => widget.onTap(index),
        splashColor: Colors.transparent,
        highlightColor: Colors.white.withValues(alpha: 0.05),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Transform.scale(
              scale: 1 + 0.08 * focus * speed,
              child: IconTheme(
                data: IconThemeData(size: 25, color: color),
                child: focus > 0.5
                    ? widget.selectedIcons[index]
                    : widget.icons[index],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              widget.labels[index],
              maxLines: 1,
              style: TextStyle(
                fontSize: 12,
                height: 1.1,
                fontWeight: FontWeight.lerp(
                  FontWeight.w500,
                  FontWeight.w700,
                  focus,
                ),
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
