import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../restricted_mode.dart';
import '../../page_animation.dart';
import '../../scroll_activity.dart';
import '../theme/app_theme.dart';
import 'page_transition.dart';
import '../../app_language.dart';
import '../settings/settings_page.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../follow_updater.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../explore/explore_page.dart';
import '../explore/source_actions.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../mine/mine_page.dart';
import '../sections/section_page.dart';
import '../sections/section_switcher.dart';
import '../player/docked_playback_bar.dart';
import '../modules/module_update_prompt.dart';
import '../widgets/page_header.dart';
import '../modules/module_install.dart';
import 'navigation_dock.dart';
import '../theme/motion.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/notice_bar.dart';
import '../widgets/source_bar.dart';

enum AppTab {
  explore('首页', Icons.home_outlined, Icons.home_rounded),
  anime('动漫', Icons.animation_outlined, Icons.animation_rounded),
  manga('漫画', Icons.menu_book_outlined, Icons.menu_book_rounded),
  hongguo(
    '红果',
    Icons.local_fire_department_outlined,
    Icons.local_fire_department_rounded,
  ),
  follow('收藏', Icons.bookmark_border_rounded, Icons.bookmark_rounded),
  history('历史', Icons.history_rounded, Icons.history_rounded),
  mine('我的', Icons.person_outline_rounded, Icons.person_rounded);

  const AppTab(this._label, this.icon, this.selectedIcon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;
  final IconData selectedIcon;
}

Future<T?> openPage<T>(BuildContext context, WidgetBuilder builder) =>
    Navigator.of(
      context,
      rootNavigator: switch (AppScope.formFactorOf(context)) {
        FormFactor.phone || FormFactor.television => true,
        FormFactor.pad || FormFactor.window => false,
      },
    ).push(MaterialPageRoute<T>(builder: builder));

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

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.store});
  final LocalStore store;

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final _navigators = [
    for (final _ in AppTab.values) GlobalKey<NavigatorState>(),
  ];
  final _tabFocus = [for (final _ in AppTab.values) FocusNode()];
  final _tabScrolls = [for (final _ in AppTab.values) ScrollController()];
  final _followEntry = FocusNode();
  final _mineEntry = FocusNode();
  final _header = FocusNode();
  final _televisionTabs = GlobalKey();
  final _pagesKey = GlobalKey();
  final _explore = GlobalKey<ExplorePageState>();
  late final _bars = AnimationController(vsync: this);
  late var _tab = widget.store.canBrowse ? AppTab.explore : AppTab.follow;
  late final _visitedTabs = <AppTab>{_tab};
  bool _lastCovered = false;
  var _headerFocused = false;
  var _mangaSub = 0;
  var _animeSub = 0;
  AppTab? _lastSection;
  FocusNode? _lastFocus;
  Timer? _exitWindow;
  Timer? _startupTimer;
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
    loadNavPrefs();
    mergeFavorites.addListener(_mergeChanged);
    restrictedEnabled.addListener(_restrictedChanged);
    _sectionsInstalled = (
      widget.store.mangaSectionInstalled,
      widget.store.animeSectionInstalled,
    );
    widget.store.addListener(_sectionsChanged);
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_followFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        await offerRestoredModules(context, widget.store);
      } catch (_) {}
      if (!mounted) return;
      // 动漫/漫画不预加载：没进不耗流量，进分区当场加载。
      _startupTimer = Timer(const Duration(seconds: 2), () {
        if (!mounted) return;
        unawaited(checkModuleUpdatesAtStartup(context, widget.store));
      });
    });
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
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _downloads?.setForeground(false);
    }
  }

  void _restrictedChanged() {
    if (!mounted) return;
    // 关掉限制级时若正停在漫画/动漫，切回首页（红果）。
    if (!restrictedEnabled.value &&
        (_tab == AppTab.manga || _tab == AppTab.anime)) {
      _tab = AppTab.explore;
      _visitedTabs.add(_tab);
    }
    setState(() {});
  }

  (bool, bool)? _sectionsInstalled;

  void _sectionsChanged() {
    if (!mounted) return;
    final now = (
      widget.store.mangaSectionInstalled,
      widget.store.animeSectionInstalled,
    );
    if (now == _sectionsInstalled) return;
    _sectionsInstalled = now;
    // 当前分区被卸载：切回短剧首页。
    if ((_tab == AppTab.manga && !now.$1) ||
        (_tab == AppTab.anime && !now.$2)) {
      _tab = AppTab.explore;
      _visitedTabs.add(_tab);
    }
    setState(() {});
  }

  void _mergeChanged() {
    if (!mounted) return;
    // 勾选合并时红果消失，若正停在红果就切到收藏。
    if (mergeFavorites.value && _tab == AppTab.hongguo) {
      _tab = AppTab.follow;
      _visitedTabs.add(_tab);
    }
    setState(() {});
  }

  @override
  void dispose() {
    mergeFavorites.removeListener(_mergeChanged);
    restrictedEnabled.removeListener(_restrictedChanged);
    widget.store.removeListener(_sectionsChanged);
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
    _bars.dispose();
    _exitWindow?.cancel();
    _startupTimer?.cancel();
    _converter?.dispose();
    _merges?.dispose();
    _downloads?.dispose();
    _followUpdater?.dispose();
    super.dispose();
  }

  /// 底部/侧边导航只放 首页/追剧/历史/我的；
  /// 短剧/漫画/动漫三个分区靠左上角模块名旁的箭头下拉切换，不进导航栏。
  List<AppTab> get _tabs => [
    for (final tab in AppTab.values)
      if (switch (tab) {
        AppTab.explore => widget.store.canBrowse,
        AppTab.hongguo => widget.store.canBrowse && !mergeFavorites.value,
        AppTab.anime => !widget.store.canBrowse,
        AppTab.manga => false,
        AppTab.history =>
          widget.store.historyTab && !AppScope.of(context).television,
        AppTab.follow || AppTab.mine => true,
      })
        tab,
  ];

  /// 分区顺序：短剧 / 漫画 / 动漫。
  static const _sectionTabs = [AppTab.explore, AppTab.manga, AppTab.anime];

  bool get _inSection => _sectionTabs.contains(_tab);

  /// 导航栏里代表当前分区的入口（首页）。
  AppTab get _navTab => _inSection
      ? (widget.store.canBrowse ? AppTab.explore : AppTab.anime)
      : _tab;

  void _select(AppTab tab) {
    if (_sectionTabs.contains(tab)) _lastSection = tab;
    _settleBars(0);
    _visitedTabs.add(tab);
    setState(() => _tab = tab);
    if (tab == AppTab.follow) _followUpdater?.trigger();
  }

  /// 上滑多少距离头顶+导航完全隐藏：接近头顶整块高度，
  /// 头顶跟手上滑不窜，导航同一条动画同步滑出。
  static const _barHideExtent = 140.0;

  bool _scrolled(ScrollNotification notification) {
    if (!widget.store.dockPreferences.autoHide) {
      if (_bars.value != 0) _settleBars(0);
      return false;
    }
    final metrics = notification.metrics;
    if (metrics.axis != Axis.vertical) {
      if (notification is ScrollStartNotification && metrics is PageMetrics) {
        _settleBars(0);
      }
      return false;
    }
    if (notification is ScrollStartNotification) {
      _bars.stop();
    } else if (notification is ScrollUpdateNotification) {
      final delta = notification.scrollDelta ?? 0;
      final before = metrics.extentBefore;
      final next = (_bars.value + delta / _barHideExtent).clamp(
        0.0,
        (before / _barHideExtent).clamp(0.0, 1.0),
      );
      if (next != _bars.value) _bars.value = next;
    } else if (notification is ScrollEndNotification) {
      final hide = _bars.value >= .5 && metrics.extentBefore >= _barHideExtent;
      _settleBars(hide ? 1 : 0);
    }
    return false;
  }

  void _settleBars(double target) {
    if (_bars.value == target) {
      _bars.stop();
      return;
    }
    _bars.animateTo(
      target,
      duration: PageAnimationScope.of(context) == PageAnimation.none
          ? Duration.zero
          : Motion.of(context, Motion.short),
      curve: Curves.easeOutCubic,
    );
  }

  void _tap(AppTab tab) {
    if (tab != _tab) {
      // 已在某个分区时点「首页」不跳走，留在当前分区（左上角箭头切换分区）。
      if (_inSection && _sectionTabs.contains(tab)) return;
      return _select(tab);
    }
    final navigator = _navigator;
    if (navigator != null && navigator.canPop()) {
      return navigator.popUntil((route) => route.isFirst);
    }
    if (tab == AppTab.explore) return _explore.currentState?.reselect();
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
    // 漫画/动漫分区右滑/返回不切分区，留在当前分区。
    if (_tab == AppTab.manga || _tab == AppTab.anime) return;
    if (_tab == AppTab.explore) _explore.currentState?.refresh();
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
      ..showSnackBar(noticeBar(tr('再按一次返回退出应用'), duration: window));
  }

  Widget _root(AppTab tab) => switch (tab) {
    AppTab.explore => ExplorePage(key: _explore, store: widget.store),
    AppTab.anime => SectionPage(
      store: widget.store,
      anime: true,
      subTab: _animeSub,
      onSubTabChanged: (i) => setState(() => _animeSub = i),
      onBackExit: () =>
          _select(widget.store.canBrowse ? AppTab.explore : AppTab.follow),
    ),
    AppTab.manga => SectionPage(
      store: widget.store,
      anime: false,
      subTab: _mangaSub,
      onSubTabChanged: (i) => setState(() => _mangaSub = i),
      onBackExit: () =>
          _select(widget.store.canBrowse ? AppTab.explore : AppTab.follow),
    ),
    AppTab.hongguo => FollowPage(
      store: widget.store,
      updater: _followUpdater,
      entryFocus: _followEntry,
      hongguoOnly: true,
      onExitUp: _tabFocus[AppTab.hongguo.index].requestFocus,
    ),
    AppTab.follow => FollowPage(
      store: widget.store,
      updater: _followUpdater,
      entryFocus: _followEntry,
      onExitUp: _tabFocus[AppTab.follow.index].requestFocus,
    ),
    AppTab.history => HistoryPage(store: widget.store, root: true),
    AppTab.mine => MinePage(
      store: widget.store,
      downloads: _downloads!,
      converter: _converter!,
      merges: _merges!,
      entryFocus: _mineEntry,
      section: _lastSection == AppTab.manga
          ? 1
          : _lastSection == AppTab.anime
          ? 2
          : 0,
      onExitUp: _tabFocus[AppTab.mine.index].requestFocus,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final tabs = _tabs;
    final home = tabs.first;
    // 漫画/动漫分区不在底部导航 tabs 里（靠左上角箭头切换），
    // 不能因为不在 tabs 中就把当前分区重置回首页，否则点菜单没反应。
    if (!_inSection && !tabs.contains(_tab)) _tab = home;
    if (_tab == AppTab.explore && !widget.store.canBrowse) _tab = home;
    _visitedTabs.add(_tab);
    final stack = NotificationListener<NavigationNotification>(
      onNotification: (_) {
        // 只在覆盖状态真变化时重建壳层：以前任何导航通知都
        // setState 整壳（重建全部 tab 子树+底栏玻璃），正赶在
        // 转场首帧，是进入卡顿的一份。
        final coveredNow = _navigator?.canPop() ?? false;
        if (coveredNow != _lastCovered) {
          _lastCovered = coveredNow;
          setState(() {});
        }
        return false;
      },
      child: AnimatedPageStack(
        key: _pagesKey,
        fullWidthSlide: AppScope.formFactorOf(context) == FormFactor.window,
        animation: television
            ? PageAnimation.none
            : PageAnimationScope.of(context),
        fadeLeadingEdge: switch (AppScope.formFactorOf(context)) {
          FormFactor.window || FormFactor.pad => true,
          _ => false,
        },
        index: _tab.index,
        // 方向按分区次序短剧<漫画<动漫，不按枚举顺序（动漫在漫画前）。
        directionOrder: [
          for (final tab in AppTab.values)
            _sectionTabs.contains(tab)
                ? _sectionTabs.indexOf(tab)
                : 3 + tab.index,
        ],
        children: [
          for (final tab in AppTab.values)
            if ((tab == AppTab.explore && !widget.store.canBrowse) ||
                !_visitedTabs.contains(tab))
              const SizedBox.shrink()
            else
              _FreezeOffstage(
                frozen: tab != _tab,
                child: Navigator(
                  key: _navigators[tab.index],
                  routeTraversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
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
        ],
      ),
    );
    final foreground = ModalRoute.isCurrentOf(context) ?? true;
    final covered = _navigator?.canPop() ?? false;
    // 进出详情不改 _bars：导航与头顶位置固定保持原样，
    // 返回时不自动回位动画，否则页面上下窜、导航跳。
    // 全形态共用：把页面滚动喂给 ScrollPauseGate，后台封面
    // 预热/详情预取在滚动中暂停开新任务、停下恢复，不抢
    // 可见封面的带宽与主线程。只观察不吞通知。
    final pages = NotificationListener<ScrollNotification>(
      onNotification: ScrollPauseGate.handle,
      child: ShellForeground(
        foreground: foreground,
        child: SectionScope(
          current: _sectionTabs.indexOf(_tab).clamp(0, 2),
          canBrowse: widget.store.canBrowse,
          // 分区按已下载动态生成：短剧恒有，漫画/动漫下载了才有；
          // 只有一个时左上角不显示切换按钮。
          available: [
            0,
            if (widget.store.mangaSectionInstalled) 1,
            if (widget.store.animeSectionInstalled) 2,
          ],
          onSelected: (index) {
            final tab = _sectionTabs[index];
            if (!restrictedEnabled.value && tab != AppTab.explore) return;
            if (tab == AppTab.manga && !widget.store.mangaSectionInstalled) {
              return;
            }
            if (tab == AppTab.anime && !widget.store.animeSectionInstalled) {
              return;
            }
            if (tab == AppTab.explore && !widget.store.canBrowse) return;
            _select(tab);
          },
          child: stack,
        ),
      ),
    );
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
          hidden: _bars,
          child: Scaffold(
            extendBody: true,
            // 头顶只留页面自己一整块顶栏罩住状态栏+标题（主页
            // 半透明整块、详情整页同色不透明），壳层不再在状态栏
            // 另罩一层不同颜色的玻璃条、也不再把页面裁剪在状态栏
            // 下方——双层叠加正是头顶两种颜色+一条分界线的来源，
            // 裁剪又让页面自己的顶栏罩不到状态栏。
            body: NotificationListener<ScrollNotification>(
              // 详情页也监听滚动：上滑隐藏头顶+导航、下滑
              // 显现；进出详情本身不改隐藏值，所以不跳动。
              onNotification: foreground ? _scrolled : null,
              child: pages,
            ),
            bottomNavigationBar: _PhoneBottomBar(
              foreground: foreground,
              hidden: _bars,
              store: widget.store,
              dock: _sectionDock(tabs),
            ),
          ),
        ),
        FormFactor.window when !widget.store.desktopSidebar => _desktop(pages),
        FormFactor.pad || FormFactor.window => _wide(pages),
        FormFactor.television => Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                if (!covered)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      televisionInset,
                      27,
                      televisionInset,
                      8,
                    ),
                    child: Focus(
                      focusNode: _header,
                      canRequestFocus: false,
                      skipTraversal: true,
                      onFocusChange: (focused) =>
                          setState(() => _headerFocused = focused),
                      onKeyEvent: (_, event) {
                        final entry = switch (_tab) {
                          AppTab.follow || AppTab.hongguo => _followEntry,
                          AppTab.mine => _mineEntry,
                          AppTab.explore ||
                          AppTab.anime ||
                          AppTab.manga ||
                          AppTab.history => null,
                        };
                        if (event is KeyUpEvent ||
                            event.logicalKey != LogicalKeyboardKey.arrowDown ||
                            entry?.context == null) {
                          return KeyEventResult.ignored;
                        }
                        revealFocus(entry!);
                        return KeyEventResult.handled;
                      },
                      child: _televisionHeader(),
                    ),
                  ),
                Expanded(child: pages),
              ],
            ),
          ),
        ),
      },
    );
  }

  /// 全应用共用一个底部导航；内容随分区变，各分区底层逻辑不同：
  /// 短剧 首页/追剧/历史/我的；漫画 发现/云收藏/收藏/我的；
  /// 动漫 发现/收藏/我的。
  NavigationDock _sectionDock(List<AppTab> tabs) {
    final inManga =
        _tab == AppTab.manga ||
        (_tab == AppTab.mine && _lastSection == AppTab.manga);
    final inAnime =
        _tab == AppTab.anime ||
        (_tab == AppTab.mine && _lastSection == AppTab.anime);
    NavigationDestination dest(
      String key,
      IconData icon,
      IconData selected,
      String label,
    ) => NavigationDestination(
      key: ValueKey(key),
      icon: Icon(icon),
      selectedIcon: Icon(selected),
      label: tr(label),
    );
    if (inManga) {
      return NavigationDock(
        // 隐藏/显现动画传给底栏：平移回来时底栏随之重建，
        // 液态玻璃/磨砂的背景采样层重新生效，不再完全透明
        // 到点一下才回来（2.0.18 修复）。
        translation: _bars,
        preferences: widget.store.dockPreferences,
        selectedIndex: _tab == AppTab.mine ? 3 : _mangaSub,
        onSelected: (index) {
          if (index == 3) return _tap(AppTab.mine);
          setState(() => _mangaSub = index);
          if (_tab != AppTab.manga) _select(AppTab.manga);
        },
        destinations: [
          dest(
            'nav-manga-discover',
            Icons.explore_outlined,
            Icons.explore_rounded,
            '发现',
          ),
          dest(
            'nav-manga-cloud',
            Icons.cloud_outlined,
            Icons.cloud_rounded,
            '云收藏',
          ),
          dest(
            'nav-manga-shelf',
            Icons.bookmark_border_rounded,
            Icons.bookmark_rounded,
            '收藏',
          ),
          dest(
            'nav-mine',
            Icons.person_outline_rounded,
            Icons.person_rounded,
            '我的',
          ),
        ],
      );
    }
    if (inAnime) {
      return NavigationDock(
        // 隐藏/显现动画传给底栏：平移回来时底栏随之重建，
        // 液态玻璃/磨砂的背景采样层重新生效，不再完全透明
        // 到点一下才回来（2.0.18 修复）。
        translation: _bars,
        preferences: widget.store.dockPreferences,
        selectedIndex: _tab == AppTab.mine ? 2 : _animeSub.clamp(0, 1),
        onSelected: (index) {
          if (index == 2) return _tap(AppTab.mine);
          setState(() => _animeSub = index);
          if (_tab != AppTab.anime) _select(AppTab.anime);
        },
        destinations: [
          dest(
            'nav-anime-discover',
            Icons.explore_outlined,
            Icons.explore_rounded,
            '发现',
          ),
          dest(
            'nav-anime-fav',
            Icons.bookmark_border_rounded,
            Icons.bookmark_rounded,
            '收藏',
          ),
          dest(
            'nav-mine',
            Icons.person_outline_rounded,
            Icons.person_rounded,
            '我的',
          ),
        ],
      );
    }
    return NavigationDock(
      translation: _bars,
      preferences: widget.store.dockPreferences,
      selectedIndex: tabs.indexOf(_navTab),
      onSelected: (index) => _tap(tabs[index]),
      destinations: [
        for (final tab in tabs)
          NavigationDestination(
            key: ValueKey('nav-${tab.name}'),
            icon: _badged(tab, Icon(tab.icon)),
            selectedIcon: _badged(tab, Icon(tab.selectedIcon)),
            label: tab.label,
          ),
      ],
    );
  }

  Widget _badged(AppTab tab, Widget icon) => tab == AppTab.mine
      ? _DownloadBadge(downloads: _downloads!, child: icon)
      : icon;

  Widget _televisionHeader() {
    final visibleTabs = _tabs;
    final tabs = Row(
      key: _televisionTabs,
      spacing: 6,
      children: [
        for (final tab in visibleTabs)
          _TelevisionTab(
            tab: tab,
            selected: tab == _navTab,
            autofocus: tab == visibleTabs.first,
            focusNode: _tabFocus[tab.index],
            onTap: () => _select(tab),
          ),
      ],
    );
    final store = widget.store;
    if (!store.canBrowse || store.source.isEmpty) {
      return SizedBox(height: 48, child: tabs);
    }
    final source = SourceSite.byId(store.source);
    return SourceBar(
      source: source.name,
      televisionLeading: tabs,
      onSwitchSource: (anchor) => pickSource(anchor, store),
      onOpenSearch: () => openSearch(context, store, source),
      onSearchSubmitted: (query) =>
          openSearch(context, store, source, query: query),
    );
  }

  Widget _desktop(Widget pages) {
    final line = Theme.of(context).colorScheme.onSurface;
    final edge = line.withValues(alpha: 0);
    final middle = line.withValues(alpha: .16);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Material(
              key: const ValueKey('desktop-navigation'),
              type: MaterialType.transparency,
              child: LayoutBuilder(
                builder: (context, box) {
                  final roomy = box.maxWidth >= 840;
                  final tabs = _tabs;
                  return Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: roomy ? 32 : 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        const Spacer(),
                        for (final tab in tabs)
                          SizedBox(
                            width: roomy
                                ? (box.maxWidth * .09).clamp(112.0, 156.0)
                                : ((box.maxWidth - 112) / tabs.length).clamp(
                                    44.0,
                                    96.0,
                                  ),
                            child: _DesktopTab(
                              tab: tab,
                              selected: tab == _navTab,
                              icon: _badged(
                                tab,
                                Icon(
                                  tab == _navTab ? tab.selectedIcon : tab.icon,
                                  size: 21,
                                ),
                              ),
                              onTap: () => _tap(tab),
                              showIcon: box.maxWidth >= 540,
                            ),
                          ),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: IconButton(
                              key: const ValueKey('desktop-settings'),
                              tooltip: tr('设置'),
                              icon: const Icon(Icons.settings_outlined),
                              onPressed: () =>
                                  openSettings(context, widget.store),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            FractionallySizedBox(
              widthFactor: .56,
              child: Container(
                height: 1,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [edge, middle, middle, edge],
                    stops: const [0, .18, .82, 1],
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: RepaintBoundary(
                  key: const ValueKey('wide-layout'),
                  child: pages,
                ),
              ),
            ),
            DockedPlaybackBar(store: widget.store, bottomInset: true),
          ],
        ),
      ),
    );
  }

  Widget _wide(Widget pages) {
    final roomy = AppScope.roomyOf(context);
    final expanded = roomy && widget.store.sideBarExpanded;
    final bodyContent = Column(
      children: [
        Expanded(child: pages),
        DockedPlaybackBar(store: widget.store, bottomInset: true),
      ],
    );
    final inset = MediaQuery.paddingOf(context).left;
    final animate =
        roomy && PageAnimationScope.of(context) != PageAnimation.none;
    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) {
          final targetWidth = math.max(
            0.0,
            constraints.maxWidth -
                inset -
                _RailMetrics.compactWidth -
                (expanded ? _RailMetrics.labelWidth : 0),
          );
          return TweenAnimationBuilder<double>(
            tween: Tween(end: expanded ? 1 : 0),
            duration: animate ? Motion.of(context, Motion.long) : Duration.zero,
            curve: PageMotion.nonlinearCurve,
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: targetWidth,
              maxWidth: targetWidth,
              child: RepaintBoundary(
                key: const ValueKey('wide-layout'),
                child: Builder(
                  builder: (body) => MediaQuery.removePadding(
                    context: body,
                    removeLeft: true,
                    child: bodyContent,
                  ),
                ),
              ),
            ),
            builder: (context, progress, content) {
              final edge =
                  inset +
                  _RailMetrics.compactWidth +
                  _RailMetrics.labelWidth * progress;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    left: edge,
                    child: _SlidingContent(
                      key: const ValueKey('wide-content'),
                      expanded: expanded,
                      progress: progress,
                      child: content!,
                    ),
                  ),
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: edge,
                    child: _SideBar(
                      tabs: _tabs,
                      selected: _navTab,
                      expanded: expanded,
                      progress: progress,
                      badged: _badged,
                      onSelect: _tap,
                      onToggle: roomy
                          ? () => widget.store.setSideBarExpanded(!expanded)
                          : null,
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _DesktopTab extends StatelessWidget {
  const _DesktopTab({
    required this.tab,
    required this.selected,
    required this.icon,
    required this.showIcon,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final Widget icon;
  final bool showIcon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ink = selected ? colors.onPrimary : colors.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: selected ? colors.primary : Colors.transparent,
          animationDuration: Duration.zero,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey('nav-${tab.name}'),
            overlayColor: AppTheme.overlay(ink),
            onTap: onTap,
            child: SizedBox(
              height: 44,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 7,
                children: [
                  if (showIcon)
                    IconTheme.merge(
                      data: IconThemeData(color: ink),
                      child: icon,
                    ),
                  Flexible(
                    child: Text(
                      tab.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(
                        context,
                      ).textTheme.titleSmall?.copyWith(color: ink),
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

class _PhoneBottomBar extends StatelessWidget {
  const _PhoneBottomBar({
    required this.foreground,
    required this.hidden,
    required this.store,
    required this.dock,
  });

  final bool foreground;

  /// 与头顶共用的滚动隐藏动画：上滑 0→1 导航滑出底部隐藏，
  /// 下滑回 0 显现。进出详情不改这个值（回主页时壳层
  /// 平滑 settle 回 0），来回切换不跳动。
  final Animation<double> hidden;
  final LocalStore store;
  final NavigationDock dock;

  @override
  Widget build(BuildContext context) {
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    // 键盘打开时仅禁用焦点/点击，位置与占位高度不变。
    final active = foreground && !keyboardOpen;
    // 平移量 = 导航自身高度 + 底部安全区：ClipRect 在 SafeArea
    // 外侧，只平移自身高度会在手势区留一条玻璃上沿。
    final dockExtent =
        NavigationDock.extentOf(context, style: store.dockPreferences.style) +
        MediaQuery.paddingOf(context).bottom * 2;
    return ClipRect(
      child: SafeArea(
        top: false,
        left: false,
        right: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DockedPlaybackBar(store: store),
            AnimatedBuilder(
              animation: hidden,
              child: dock,
              builder: (context, child) {
                final value = hidden.value.clamp(0.0, 1.0);
                final gone = value >= 1;
                return Transform.translate(
                  offset: Offset(0, value * dockExtent),
                  child: ExcludeFocus(
                    excluding: !active || gone,
                    child: IgnorePointer(
                      ignoring: !active || gone,
                      child: child,
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _SlidingContent extends StatefulWidget {
  const _SlidingContent({
    super.key,
    required this.expanded,
    required this.progress,
    required this.child,
  });

  final bool expanded;
  final double progress;
  final Widget child;

  @override
  State<_SlidingContent> createState() => _SlidingContentState();
}

class _SlidingContentState extends State<_SlidingContent> {
  final _viewport = GlobalKey();
  ui.Image? _previous;
  double _width = 0;
  double _start = 0;

  double get _remaining =>
      widget.expanded ? 1 - widget.progress : widget.progress;

  @override
  void didUpdateWidget(_SlidingContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_remaining == 0) {
      _previous?.dispose();
      _previous = null;
    } else if (oldWidget.expanded != widget.expanded) {
      final surface = _viewport.currentContext?.findRenderObject();
      if (surface is RenderRepaintBoundary &&
          surface.attached &&
          surface.hasSize &&
          !surface.size.isEmpty &&
          !surface.debugNeedsPaint) {
        try {
          final frame = surface.toImageSync(
            pixelRatio: View.of(context).devicePixelRatio,
          );
          _previous?.dispose();
          _previous = frame;
          _width = surface.size.width;
          _start = _remaining;
        } catch (_) {
          _previous?.dispose();
          _previous = null;
        }
      }
    }
  }

  @override
  void dispose() {
    _previous?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    key: _viewport,
    child: ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_previous case final image?)
            IgnorePointer(
              child: Opacity(
                opacity: const Interval(
                  .15,
                  .85,
                ).transform((_remaining / _start).clamp(0.0, 1.0)),
                child: ColoredBox(
                  color: Theme.of(context).scaffoldBackgroundColor,
                  child: OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: _width,
                    maxWidth: _width,
                    child: RawImage(
                      key: const ValueKey('rail-previous-frame'),
                      image: image,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.low,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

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

// Adapted from LimbusCalc's lib/shell/navigation.dart (GPL-3.0).
class _SideBar extends StatelessWidget {
  const _SideBar({
    required this.tabs,
    required this.badged,
    required this.selected,
    required this.onSelect,
    required this.expanded,
    required this.progress,
    this.onToggle,
  });

  final double progress;

  final List<AppTab> tabs;
  final Widget Function(AppTab tab, Widget icon) badged;
  final AppTab selected;
  final ValueChanged<AppTab> onSelect;
  final bool expanded;

  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: ColoredBox(
        key: const ValueKey('side-bar'),
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          right: false,
          child: FocusTraversalGroup(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (onToggle != null)
                  _RailHeader(expanded: expanded, onToggle: onToggle!)
                else
                  const SizedBox(height: 12),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Stack(
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final d in tabs)
                              _RailItem(
                                destination: d,
                                progress: progress,
                                badged: badged,
                                selected: d == selected,
                                onTap: () => onSelect(d),
                              ),
                          ],
                        ),
                        _RailIndicator(
                          index: tabs.indexOf(selected),
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RailHeader extends StatelessWidget {
  const _RailHeader({required this.expanded, required this.onToggle});

  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: _RailMetrics.compactWidth,
          child: Center(
            child: FocusRing(
              radius: AppRadius.control,
              child: IconButton(
                key: const ValueKey('nav-rail-toggle'),
                tooltip: expanded ? tr('收起侧栏') : tr('展开侧栏'),
                onPressed: onToggle,
                icon: const Icon(Icons.menu),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

abstract final class _RailMetrics {
  static const double compactWidth = 80;
  static const double labelWidth = 232 - compactWidth;
  static const double iconWidth = compactWidth - 2 * horizontalPadding;
  static const double itemHeight = 52;
  static const double itemGap = 3;
  static const double horizontalPadding = 12;
  static const double indicatorHeight = 20;
  static const double indicatorWidth = 3;

  static const double extent = itemHeight + itemGap * 2;

  static (double, double) indicatorSpan(int index) {
    final center = index * extent + itemGap + itemHeight / 2;
    return (center - indicatorHeight / 2, center + indicatorHeight / 2);
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.destination,
    required this.progress,
    required this.badged,
    required this.selected,
    required this.onTap,
  });

  final AppTab destination;
  final double progress;
  final Widget Function(AppTab tab, Widget icon) badged;
  final bool selected;
  final VoidCallback onTap;

  static const _fade = Duration(milliseconds: 220);

  @override
  Widget build(BuildContext context) {
    final palette = Theme.of(context).colorScheme;
    final color = selected ? palette.primary : palette.onSurfaceVariant;
    final shape = smoothShape(AppRadius.item);
    final selectedColor = palette.accentOn(palette.surface);
    final duration = Motion.of(context, _fade);
    final labelOpacity = const Interval(
      .18,
      .90,
      curve: Curves.easeOut,
    ).transform(progress);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: _RailMetrics.horizontalPadding,
        vertical: _RailMetrics.itemGap,
      ),
      child: Semantics(
        button: true,
        selected: selected,
        label: destination.label,
        onTap: onTap,
        excludeSemantics: true,
        child: FocusRing(
          radius: AppRadius.item,
          child: AnimatedContainer(
            duration: duration,
            curve: Curves.easeOut,
            height: _RailMetrics.itemHeight,
            decoration: ShapeDecoration(
              color: selected ? selectedColor : selectedColor.withAlpha(0),
              shape: shape,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: ValueKey('nav-${destination.name}'),
                onTap: onTap,
                customBorder: shape,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.iconWidth,
                      child: TooltipVisibility(
                        visible: progress == 0,
                        child: Tooltip(
                          message: destination.label,
                          excludeFromSemantics: true,
                          child: Center(
                            child: TweenAnimationBuilder<Color?>(
                              tween: ColorTween(end: color),
                              duration: duration,
                              builder: (context, c, _) => badged(
                                destination,
                                Icon(
                                  selected
                                      ? destination.selectedIcon
                                      : destination.icon,
                                  color: c,
                                  size: 24,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: _RailMetrics.iconWidth,
                      top: 0,
                      bottom: 0,
                      width: _RailMetrics.labelWidth - 12,
                      child: Offstage(
                        offstage: labelOpacity == 0,
                        child: Opacity(
                          opacity: labelOpacity,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: AnimatedDefaultTextStyle(
                              duration: duration,
                              style: Theme.of(context).textTheme.labelLarge!
                                  .copyWith(
                                    color: selected
                                        ? palette.primary
                                        : palette.onSurface,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                  ),
                              child: Text(
                                destination.label,
                                maxLines: 1,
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
      ),
    );
  }
}

class _RailIndicator extends StatefulWidget {
  const _RailIndicator({required this.index, required this.color});

  final int index;
  final Color color;

  @override
  State<_RailIndicator> createState() => _RailIndicatorState();
}

class _RailIndicatorState extends State<_RailIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PageMotion.railIndicatorDuration,
    value: 1,
  );

  late (double, double) _from = _RailMetrics.indicatorSpan(widget.index);
  late (double, double) _to = _from;

  static const _lead = Interval(0, 0.62);
  static const _trail = Interval(0.32, 1);

  (double, double) get _span {
    final t = _controller.value;
    double lerp(double a, double b, Interval interval) =>
        a +
        (b - a) *
            PageMotion.railIndicatorCurve.transform(interval.transform(t));
    final down = _to.$1 > _from.$1;
    return (
      lerp(_from.$1, _to.$1, down ? _trail : _lead),
      lerp(_from.$2, _to.$2, down ? _lead : _trail),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (PageAnimationScope.of(context) == PageAnimation.none) {
      _controller.value = 1;
    }
  }

  @override
  void didUpdateWidget(_RailIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    final target = _RailMetrics.indicatorSpan(widget.index);
    if (PageAnimationScope.of(context) == PageAnimation.none) {
      _from = _to = target;
      _controller.value = 1;
      return;
    }
    _from = _span;
    _to = target;
    _controller.forward(from: 0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final (top, bottom) = _span;
        return Positioned(
          left: _RailMetrics.horizontalPadding,
          top: top,
          width: _RailMetrics.indicatorWidth,
          height: bottom - top,
          child: IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey('nav-rail-indicator'),
              decoration: ShapeDecoration(
                color: widget.color,
                shape: smoothShape(2),
              ),
            ),
          ),
        );
      },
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

class _TelevisionTab extends StatelessWidget {
  const _TelevisionTab({
    required this.tab,
    required this.selected,
    required this.autofocus,
    required this.focusNode,
    required this.onTap,
  });
  final AppTab tab;
  final bool selected;
  final bool autofocus;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      selected: selected,
      child: FocusPill(
        focusNode: focusNode,
        selected: selected,
        textStyle: theme.textTheme.titleMedium?.copyWith(
          fontSize: 16,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        child: InkWell(
          key: ValueKey('nav-${tab.name}'),
          focusNode: focusNode,
          autofocus: autofocus,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            alignment: Alignment.center,
            child: Text(tab.label),
          ),
        ),
      ),
    );
  }
}
