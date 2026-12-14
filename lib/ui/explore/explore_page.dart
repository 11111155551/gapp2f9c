import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../content_translation.dart';
import '../../diary_service.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../shell/app_shell.dart';
import '../ranking/ranking_page.dart';
import '../swipe/swipe_feed_page.dart';
import '../theme/motion.dart';
import '../detail/detail_page.dart';
import '../settings/login_verify_view.dart';
import '../mine/vod_config_page.dart';
import '../widgets/bar_button.dart';
import '../widgets/category_tabs.dart';
import '../widgets/choice_panel.dart';
import '../widgets/drama_grid.dart';
import '../widgets/follow_button.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/page_header.dart';
import '../widgets/pull_refresh.dart';
import '../v3/v3_header.dart';
import '../v3/v3_tokens.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import '../widgets/pill_button.dart';
import '../widgets/source_bar.dart';
import '../widgets/status_view.dart';
import 'explore_hero.dart';
import 'source_actions.dart';

class ExplorePage extends StatefulWidget {
  const ExplorePage({super.key, required this.store, this.initialTabId});
  final LocalStore store;

  /// 打开时先选中的分类 tab（首页分类入口直达）；为空按默认推荐/全部。
  final String? initialTabId;

  @override
  State<ExplorePage> createState() => ExplorePageState();
}

class ExplorePageState extends State<ExplorePage> {
  ExploreFeed? _explore;
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _tabsKey = GlobalKey();
  final _refreshKey = GlobalKey<PullRefreshState>();
  final _pages = <String, _CategoryPageState>{};
  late final _translationListenable = Listenable.merge([
    contentTranslation.active,
    contentTranslation.revision,
  ]);
  PageController? _pager;
  String? _pagerSource;
  int? _pagerTarget;
  bool _paged = false;
  bool _dragging = false;
  String _shown = '';
  bool _initialTabApplied = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_explore == null) {
      _explore = ExploreFeed(AppScope.of(context).repository, widget.store);
      final initial = widget.initialTabId;
      if (initial != null) _explore!.select(initial);
    }
  }

  @override
  void dispose() {
    _explore?.dispose();
    _pager?.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  ScrollController? get _activeScroll =>
      _paged ? _pages[_explore?.tab.id]?.scroll : _scroll;

  GlobalKey<PullRefreshState>? get _activeRefresh =>
      _paged ? _pages[_explore?.tab.id]?.refresh : _refreshKey;

  Future<void> refresh() async {
    final scroll = _activeScroll;
    if (scroll != null && scroll.hasClients) scroll.jumpTo(0);
    await _explore?.refresh();
  }

  void reselect() {
    final scroll = _activeScroll;
    if (scroll == null || !scroll.hasClients) return;
    if (scroll.offset <= 0) {
      unawaited(_activeRefresh?.currentState?.show());
      return;
    }
    unawaited(
      scroll.animateTo(
        0,
        duration: Motion.of(context, Motion.long),
        curve: Motion.enter,
      ),
    );
  }

  void _selectTab(String id) {
    if (id != _explore!.tab.id) {
      _explore!.select(id);
      return;
    }
    final scroll = _activeScroll;
    if (scroll == null || !scroll.hasClients || scroll.offset <= 0) return;
    unawaited(
      scroll.animateTo(
        0,
        duration: Motion.of(context, Motion.long),
        curve: Motion.enter,
      ),
    );
  }

  void _open(Drama drama, {bool autoplay = false}) => openPage<void>(
    context,
    (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
  );

  String _tabName(CatalogCategory tab) =>
      tab.id == CatalogCategory.all.id || tab.id == recommendTab.id
      ? tr(tab.name)
      : tab.name;

  String? _tabTranslation(CatalogCategory tab) =>
      contentTranslation.active.value
      ? contentTranslation.lookup(_tabName(tab))
      : null;

  String _tabLabel(CatalogCategory tab) {
    final name = _tabName(tab);
    final english = _tabTranslation(tab);
    return english == null ? name : '$name · $english';
  }

  Future<void> _pickCategory(BuildContext anchor) async {
    final explore = _explore!;
    final value = await showChoicePanel<String>(
      context: anchor,
      title: tr('全部分类'),
      options: [
        for (final tab in explore.tabs)
          ChoiceOption(
            tab.id,
            _tabName(tab),
            translate: contentTranslation.active.value ? _tabName(tab) : null,
          ),
      ],
      selected: explore.tab.id,
      grid: ChoiceGrid.categories,
    );
    if (value != null) explore.select(value);
  }

  void _searchSubmitted(SourceSite source, String query) {
    if (query.trim().isEmpty) return;
    _search.clear();
    openSearch(context, widget.store, source, query: query);
  }

  void _resetScroll(ExploreFeed explore, {required bool deferred}) {
    final source = '${explore.source?.id}|';
    final shown = '$source${explore.tab.id}';
    if (shown == _shown) return;
    final switched = _shown.startsWith(source);
    _shown = shown;
    if (deferred && switched) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _toTop());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _explore!.structure,
    builder: (context, _) {
      final explore = _explore!;
      final source = explore.source;
      // 分类 tab 异步加载，首页直达的分类出现后再补选一次。
      final initialTab = widget.initialTabId;
      if (!_initialTabApplied && initialTab != null) {
        if (explore.tab.id == initialTab) {
          _initialTabApplied = true;
        } else if (explore.tabs.any((tab) => tab.id == initialTab)) {
          _initialTabApplied = true;
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => explore.select(initialTab),
          );
        }
      }
      final form = AppScope.formFactorOf(context);
      final television = form == FormFactor.television;
      final desktop = form == FormFactor.window;
      _paged = _swipes(form);
      if (!_paged) _resetScroll(explore, deferred: false);
      if (source == null) {
        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: Column(
              children: [
                if (!television) PageHeader(title: tr('发现')),
                Expanded(
                  child: SourceSite.values.isEmpty
                      ? StatusView(
                          title: tr('还没有安装站源'),
                          message: widget.store.profile.admin
                              ? tr('站源以模块的形式提供，请在 模块 › 影视配置 载入接口，或在模块页安装。')
                              : tr('请联系管理员安装站源模块。'),
                          icon: Icons.extension_off_rounded,
                          // 与 V3 首页空态一致：管理员可直接去管理站源，
                          // 不用自己摸去我的页。
                          action: widget.store.profile.admin
                              ? tr('管理站源')
                              : null,
                          autofocus: true,
                          onAction: widget.store.profile.admin
                              ? () => openPage(
                                  context,
                                  (_) => VodConfigPage(store: widget.store),
                                )
                              : null,
                        )
                      : StatusView(
                          title: tr('暂无可用站源'),
                          message: tr(
                            '请在 模块 › 影视配置 或 模块 › 已安装 中开启站点，或联系管理员开放权限。',
                          ),
                          icon: Icons.public_off_rounded,
                          action: widget.store.profile.admin
                              ? tr('管理站源')
                              : null,
                          autofocus: true,
                          onAction: widget.store.profile.admin
                              ? () => openPage(
                                  context,
                                  (_) => VodConfigPage(store: widget.store),
                                )
                              : null,
                        ),
                ),
              ],
            ),
          ),
        );
      }
      // 宽屏内容限宽约 1680 居中，超宽屏不把网格/筛选拉散。
      final inset =
          switch (form) {
            FormFactor.phone => 16.0,
            FormFactor.pad || FormFactor.window => 32.0,
            FormFactor.television => televisionInset,
          } +
          (form == FormFactor.window || form == FormFactor.pad
              ? math.max(0.0, (MediaQuery.sizeOf(context).width - 1680) / 2)
              : 0.0);
      final tabs = ListenableBuilder(
        listenable: _translationListenable,
        builder: (context, _) => Padding(
          padding: EdgeInsets.only(
            left: widget.store.v3Ui && form == FormFactor.phone
                ? inset - 4
                : form == FormFactor.phone
                ? 0
                : inset,
            right: form == FormFactor.phone ? 0 : inset,
          ),
          child: CategoryTabs<String>(
            key: _tabsKey,
            options: [
              for (final tab in explore.tabs)
                ChoiceOption(tab.id, _tabLabel(tab)),
            ],
            selected: explore.tab.id,
            v3: widget.store.v3Ui,
            pager: _paged ? _pagerFor(explore) : null,
            onSelected: _selectTab,
            onShowAll: _pickCategory,
          ),
        ),
      );
      return Scaffold(
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              if (!television)
                HideOnScroll(
                  alignment: Alignment.bottomCenter,
                  child: ListenableBuilder(
                    listenable: widget.store,
                    builder: (context, _) => widget.store.v3Ui
                        ? Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: V3SourceHeader(
                              inset: inset,
                              wideSearch:
                                  form == FormFactor.window ||
                                  form == FormFactor.pad,
                              sourceName: source.name,
                              onSwitchSource: (anchor) =>
                                  pickSource(anchor, widget.store),
                              onSearch: () =>
                                  openSearch(context, widget.store, source),
                              actions: [
                                if (widget.store.blurCoversButton)
                                  if (CoverBlurScope.of(context)
                                      case final blur?)
                                    BarButton(
                                      icon: blur.mode != CoverBlur.off
                                          ? Icons.visibility_off_rounded
                                          : Icons.visibility_rounded,
                                      tooltip: blur.mode != CoverBlur.off
                                          ? tr('显示封面')
                                          : tr('模糊封面'),
                                      onPressed: blur.onToggle,
                                    ),
                                const SizedBox(width: 5),
                                BarButton(
                                  icon: Icons.leaderboard_rounded,
                                  tooltip: tr('排行榜'),
                                  onPressed: () => openPage(
                                    context,
                                    (_) => RankingsPage(store: widget.store),
                                  ),
                                ),
                                const SizedBox(width: 5),
                                BarButton(
                                  icon: Icons.shuffle_rounded,
                                  tooltip: tr('刷一刷'),
                                  onPressed: () => openPage(
                                    context,
                                    (_) => SwipeFeedPage(
                                      store: widget.store,
                                      seed: [
                                        ...explore.featureds,
                                        ...explore.items,
                                      ],
                                    ),
                                  ),
                                ),
                                if (desktop)
                                  BarButton(
                                    icon: Icons.refresh_rounded,
                                    tooltip: tr('刷新'),
                                    onPressed: explore.refresh,
                                  ),
                              ],
                            ),
                          )
                        : SourceBar(
                            source: source.name,
                            searchController: _search,
                            recentSearches: widget.store.recentSearches,
                            onForgetSearch: (query) => widget.store
                                .forgetSearch(query)
                                .catchError((Object _) {}),
                            onSwitchSource: (anchor) =>
                                pickSource(anchor, widget.store),
                            onOpenSearch: () =>
                                openSearch(context, widget.store, source),
                            onSearchSubmitted: (query) =>
                                _searchSubmitted(source, query),
                            leading: [
                              if (widget.store.blurCoversButton)
                                if (CoverBlurScope.of(context) case final blur?)
                                  BarButton(
                                    icon: blur.mode != CoverBlur.off
                                        ? Icons.visibility_off_rounded
                                        : Icons.visibility_rounded,
                                    tooltip: blur.mode != CoverBlur.off
                                        ? tr('显示封面')
                                        : tr('模糊封面'),
                                    onPressed: blur.onToggle,
                                  ),
                            ],
                            actions: [
                              BarButton(
                                icon: Icons.leaderboard_rounded,
                                tooltip: tr('排行榜'),
                                onPressed: () => openPage(
                                  context,
                                  (_) => RankingsPage(store: widget.store),
                                ),
                              ),
                              BarButton(
                                icon: Icons.shuffle_rounded,
                                tooltip: tr('刷一刷'),
                                onPressed: () => openPage(
                                  context,
                                  (_) => SwipeFeedPage(
                                    store: widget.store,
                                    seed: [
                                      ...explore.featureds,
                                      ...explore.items,
                                    ],
                                  ),
                                ),
                              ),
                              if (desktop)
                                BarButton(
                                  icon: Icons.refresh_rounded,
                                  tooltip: tr('刷新'),
                                  onPressed: explore.refresh,
                                ),
                            ],
                          ),
                  ),
                ),
              if (!television) tabs,
              if (!television) _filterBar(explore, inset, television),
              if (television) _filterBar(explore, inset, television),
              if (television)
                ListenableBuilder(
                  listenable: explore.feed!,
                  builder: (context, _) => explore.feed!.items.isEmpty
                      ? tabs
                      : const SizedBox.shrink(),
                ),
              Expanded(
                child: _paged
                    ? _pagerView(explore, inset, tabs)
                    : ListenableBuilder(
                        listenable: explore.feed!,
                        builder: (context, _) => _content(
                          explore,
                          explore.tab,
                          explore.feed!,
                          inset,
                          television,
                          tabs,
                          _scroll,
                          _refreshKey,
                        ),
                      ),
              ),
            ],
          ),
        ),
      );
    },
  );

  /// catvod 筛选器：当前分类有 filters 时在分类行下。
  /// 窄屏横滑 chips；宽屏（PC/平板横屏）玻璃筛选面板：
  /// 左组名、右胶囊自动换行（参考短剧之家 PC 筛选面板），
  /// 点选切换该组筛选、再点已选取消，逻辑不变。
  Widget _filterBar(ExploreFeed explore, double inset, bool television) {
    final tab = explore.tab;
    if (tab.filters.isEmpty) return const SizedBox.shrink();
    final selection = explore.filterSelectionOf(tab);
    Widget chip(CategoryFilter group, CategoryFilterValue value) => FocusRing(
      radius: 999,
      child: GlassChip(
        label: value.name,
        selected: (selection[group.key] ?? '') == value.value,
        television: television,
        onTap: () => explore.selectFilter(
          tab,
          group.key,
          (selection[group.key] ?? '') == value.value ? '' : value.value,
        ),
      ),
    );
    Widget label(CategoryFilter group) => Text(
      group.name,
      style: Theme.of(context).textTheme.labelLarge?.copyWith(
        color: glassDarkOf(context) ? V3.textTertiary : null,
        fontWeight: FontWeight.w600,
      ),
    );
    final wide = !television && MediaQuery.sizeOf(context).width >= 840;
    if (wide) {
      return Padding(
        padding: EdgeInsets.fromLTRB(inset, 8, inset, 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: glassDarkOf(context) ? V3.glassCard : null,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: glassDarkOf(context)
                  ? V3.glassCardBorder
                  : Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10,
              children: [
                for (final group in tab.filters)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 64,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 7),
                          child: label(group),
                        ),
                      ),
                      Expanded(
                        child: Wrap(
                          spacing: 9,
                          runSpacing: 9,
                          children: [
                            for (final value in group.values)
                              chip(group, value),
                          ],
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.only(left: inset, top: 4, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final group in tab.filters)
            SizedBox(
              height: television ? V3.chipRowHeightTv : V3.chipRowHeight,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Center(child: label(group)),
                  ),
                  for (final value in group.values)
                    Padding(
                      padding: EdgeInsets.only(
                        right: television ? V3.chipGapTv : V3.chipGap,
                      ),
                      child: Center(child: chip(group, value)),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  bool _swipes(FormFactor form) =>
      form == FormFactor.phone || form == FormFactor.pad;

  PageController _pagerFor(ExploreFeed explore) {
    final source = explore.source?.id;
    final pager = _pager;
    if (pager != null && source == _pagerSource) return pager;
    if (pager != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pager.dispose());
    }
    _pagerSource = source;
    _pagerTarget = null;
    _dragging = false;
    final index = explore.tabs.indexWhere((tab) => tab.id == explore.tab.id);
    return _pager = PageController(initialPage: math.max(index, 0));
  }

  Widget _pagerView(ExploreFeed explore, double inset, Widget tabs) {
    final pager = _pagerFor(explore);
    final pages = explore.tabs;
    final index = pages.indexWhere((tab) => tab.id == explore.tab.id);
    if (index >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _follow(index));
    }
    return NotificationListener<ScrollNotification>(
      onNotification: _pageScrolled,
      child: PageView.builder(
        key: ValueKey(explore.source?.id),
        controller: pager,
        allowImplicitScrolling: true,
        itemCount: pages.length,
        itemBuilder: (context, index) {
          final tab = pages[index];
          return _CategoryPage(
            key: ValueKey(tab.id),
            id: tab.id,
            pages: _pages,
            builder: (context, page) {
              final feed = explore.feedOf(tab);
              return ListenableBuilder(
                listenable: feed,
                builder: (context, _) => _content(
                  explore,
                  tab,
                  feed,
                  inset,
                  false,
                  tabs,
                  page.scroll,
                  page.refresh,
                ),
              );
            },
          );
        },
      ),
    );
  }

  bool _pageScrolled(ScrollNotification notification) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _dragging = true;
      _pagerTarget = null;
    } else if (notification is ScrollEndNotification && _dragging) {
      _dragging = false;
      final explore = _explore!;
      final page = _pager?.page?.round();
      final pages = explore.tabs;
      if (page != null && page >= 0 && page < pages.length) {
        explore.select(pages[page].id);
      }
    }
    return false;
  }

  void _follow(int index) {
    final pager = _pager;
    if (!mounted || pager == null || !pager.hasClients || _dragging) return;
    final page = pager.page;
    if (page == null || _pagerTarget == index) return;
    if ((page - index).abs() < .01) return;
    final from = page.round();
    if ((index - from).abs() > 1) {
      pager.jumpToPage(index > from ? index - 1 : index + 1);
    }
    _pagerTarget = index;
    unawaited(
      pager
          .animateToPage(
            index,
            duration: Motion.of(context, Motion.long),
            curve: Motion.standard,
          )
          .whenComplete(() {
            if (_pagerTarget == index) _pagerTarget = null;
          }),
    );
  }

  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Widget _content(
    ExploreFeed explore,
    CatalogCategory tab,
    DramaFeed feed,
    double inset,
    bool television,
    Widget tabs,
    ScrollController scroll,
    GlobalKey<PullRefreshState> refreshKey,
  ) {
    final hero = _hero(explore, tab);
    final items = explore.itemsIn(tab);
    if (feed.items.isEmpty) {
      return _ExploreContent(status: _status(feed, inset));
    }
    final phone = AppScope.formFactorOf(context) == FormFactor.phone;
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    return _ExploreContent(
      grid: _grid(
        explore,
        tab,
        feed,
        hero,
        items,
        inset,
        television,
        tabs,
        phone,
        desktop,
        scroll,
        refreshKey,
      ),
    );
  }

  Widget _status(DramaFeed feed, double inset) {
    if (feed.loading) {
      final desktop = AppScope.formFactorOf(context) == FormFactor.window;
      return DramaGridSkeleton(
        key: const ValueKey('loading'),
        padding: EdgeInsets.fromLTRB(inset, desktop ? 20 : 16, inset, 0),
      );
    }
    if (feed.error.isNotEmpty) {
      DiaryService.addThrottled(
        'explore-error-${feed.error.hashCode}',
        '[Net] 发现页加载失败：${feed.error}',
      );
      final blocked = _needsBrowserVerify(feed.error);
      return StatusView(
        key: const ValueKey('error'),
        title: tr('暂时无法加载'),
        message: feed.error,
        icon: Icons.cloud_off_rounded,
        action: tr('重试'),
        onAction: () => feed.reload(force: true),
        secondaryAction: blocked ? tr('去验证') : null,
        onSecondaryAction: blocked
            ? () => openPage<void>(
                context,
                (_) => const LoginVerifyView(),
              )
            : null,
      );
    }
    return StatusView(
      key: const ValueKey('empty'),
      title: tr('这里还没有剧'),
      message: tr('换一个分类看看'),
      icon: Icons.inbox_outlined,
      action: tr('刷新'),
      onAction: () => feed.reload(force: true),
    );
  }

  /// 撞 Cloudflare 挑战时给一个直达浏览器验证的入口，光有「重试」等于死路。
  static bool _needsBrowserVerify(String error) {
    final text = error.toLowerCase();
    return text.contains('cloudflare') ||
        text.contains('人机验证') ||
        text.contains('cf_challenge') ||
        text.contains('cf_clearance');
  }

  Widget _grid(
    ExploreFeed explore,
    CatalogCategory tab,
    DramaFeed feed,
    Widget? hero,
    List<Drama> items,
    double inset,
    bool television,
    Widget tabs,
    bool phone,
    bool desktop,
    ScrollController controller,
    GlobalKey<PullRefreshState> refreshKey,
  ) {
    final heroSection = hero == null
        ? const SizedBox(key: ValueKey('none'), width: double.infinity)
        : Padding(
            key: hero.key,
            padding: phone
                ? EdgeInsets.zero
                : EdgeInsets.fromLTRB(inset, 16, inset, 0),
            child: hero,
          );
    final scroll = CustomScrollView(
      controller: controller,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (television)
          SliverPadding(
            padding: const EdgeInsets.only(top: 8),
            sliver: SliverToBoxAdapter(child: tabs),
          ),
        SliverToBoxAdapter(
          child: television
              ? heroSection
              : _HeroSlot(
                  key: ValueKey(tab.id),
                  hasHero: hero != null,
                  child: FadeSwitcher(
                    alignment: Alignment.topCenter,
                    child: heroSection,
                  ),
                ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(inset, desktop ? 20 : 16, inset, 0),
          sliver: DramaSliverGrid(
            items: items,
            rankOf: (drama) => explore.rankIn(tab, drama),
            watchedOf: (drama) => widget.store.watched(drama.id) != null,
            autofocus:
                television && hero == null && ShellForeground.of(context),
            showScore: tab.id != recommendTab.id,
            exploreBlur: true,
            onOpen: _open,
            onMore: (drama) => quickFollow(context, widget.store, drama),
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            inset,
            8,
            inset,
            television ? 27 : (phone ? 96 : 16),
          ),
          sliver: SliverToBoxAdapter(child: FeedFooter(feed: feed)),
        ),
      ],
    );
    return Stack(
      children: [
        AutoLoadMore(
          feed: feed,
          child: television
              ? scroll
              : PullRefresh(
                  key: refreshKey,
                  onRefresh: explore.refresh,
                  child: scroll,
                ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          child: IgnorePointer(
            child: ExcludeSemantics(
              excluding: !feed.loading,
              child: AnimatedOpacity(
                opacity: feed.loading ? 1 : 0,
                duration: Motion.of(context, Motion.medium),
                curve: Motion.standard,
                child: TickerMode(
                  enabled: feed.loading,
                  child: LinearProgressIndicator(
                    minHeight: 2,
                    color: glassDarkOf(context)
                        ? V3.textPrimary
                        : Theme.of(context).colorScheme.onSurface,
                    backgroundColor: Colors.transparent,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget? _hero(ExploreFeed explore, CatalogCategory tab) {
    if (explore.resumeIn(tab) case final entry?) {
      final drama = entry.drama;
      final total = drama.episodes;
      final next = entry.finished && entry.episode < total
          ? entry.episode + 1
          : entry.episode;
      return ExploreHero(
        key: ValueKey(('resume', drama.id)),
        drama: drama,
        kicker: tr('继续观看'),
        meta: total > 0
            ? tr('看到第 {0} 集 · 共 {1} 集', [entry.episode, total])
            : tr('看到第 {0} 集', [entry.episode]),
        progress: total > 0 ? entry.episode / total : null,
        action: tr('继续第 {0} 集', [next]),
        onPlay: () => _open(drama, autoplay: true),
        onDetail: () => _open(drama),
      );
    }
    if (explore.featuredsIn(tab) case final featureds
        when featureds.isNotEmpty) {
      void play(Drama drama) => _open(drama, autoplay: true);
      void detail(Drama drama) => _open(drama);
      if (AppScope.formFactorOf(context) == FormFactor.phone) {
        return _HeroCarousel(
          key: ValueKey(('carousel', tab.id)),
          dramas: featureds,
          onPlay: play,
          onDetail: detail,
        );
      }
      final drama = featureds.first;
      return ExploreHero(
        key: ValueKey(('featured', drama.id)),
        drama: drama,
        kicker: tr('今日推荐'),
        meta: [
          if (drama.category.isNotEmpty) drama.category,
          if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
        ].join(' · '),
        action: tr('立即观看'),
        onPlay: () => play(drama),
        onDetail: () => detail(drama),
      );
    }
    return null;
  }
}

/// 手机首页「今日推荐」：多张全幅海报定时轮播，背景与文案分开淡入淡出，
/// 按钮固定不动；只有一张时等价于原来的静态 hero。
class _HeroCarousel extends StatefulWidget {
  const _HeroCarousel({
    super.key,
    required this.dramas,
    required this.onPlay,
    required this.onDetail,
  });
  final List<Drama> dramas;
  final void Function(Drama drama) onPlay;
  final void Function(Drama drama) onDetail;

  /// 每张海报停留时长。
  static const interval = Duration(seconds: 5);

  @override
  State<_HeroCarousel> createState() => _HeroCarouselState();
}

class _HeroCarouselState extends State<_HeroCarousel> {
  int _index = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _restart();
  }

  @override
  void didUpdateWidget(covariant _HeroCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dramas.length != widget.dramas.length ||
        oldWidget.dramas.firstOrNull?.id != widget.dramas.firstOrNull?.id) {
      _index = 0;
      _restart();
    }
  }

  void _restart() {
    _timer?.cancel();
    _timer = null;
    if (widget.dramas.length < 2) return;
    _timer = Timer.periodic(_HeroCarousel.interval, (_) {
      if (!mounted) return;
      setState(() => _index = (_index + 1) % widget.dramas.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final drama = widget.dramas[math.min(_index, widget.dramas.length - 1)];
    return ExploreHero(
      drama: drama,
      kicker: tr('今日推荐'),
      meta: [
        if (drama.category.isNotEmpty) drama.category,
        if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
      ].join(' · '),
      action: tr('立即观看'),
      onPlay: () => widget.onPlay(drama),
      onDetail: () => widget.onDetail(drama),
    );
  }
}

class _HeroSlot extends StatefulWidget {
  const _HeroSlot({super.key, required this.hasHero, required this.child});
  final bool hasHero;
  final Widget child;

  @override
  State<_HeroSlot> createState() => _HeroSlotState();
}

class _HeroSlotState extends State<_HeroSlot>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    value: widget.hasHero ? 1 : 0,
  );
  late final _curve = CurvedAnimation(
    parent: _controller,
    curve: Motion.enter,
    reverseCurve: Motion.exit,
  );

  @override
  void didUpdateWidget(covariant _HeroSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hasHero == widget.hasHero) return;
    final duration = Motion.of(context, Motion.long);
    if (duration == Duration.zero) {
      _controller.value = widget.hasHero ? 1 : 0;
      return;
    }
    _controller.duration = duration;
    if (widget.hasHero) {
      unawaited(_controller.forward());
    } else {
      unawaited(_controller.reverse());
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _curve,
    child: widget.child,
    builder: (context, child) {
      final factor = _curve.value.clamp(0.0, 1.0);
      return ClipRect(
        clipBehavior: factor >= 1 ? Clip.none : Clip.hardEdge,
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: factor >= 1 ? null : factor,
          child: child,
        ),
      );
    },
  );
}

/// 骨架屏与内容网格交叉淡入，避免切换瞬间空白闪烁（上游 da987c0）。
/// 经典主题首页与 V3 分类页共用此页，版式本身不随主题变化。
class _ExploreContent extends StatefulWidget {
  const _ExploreContent({this.status, this.grid})
    : assert((status == null) != (grid == null));

  final Widget? status;
  final Widget? grid;

  @override
  State<_ExploreContent> createState() => _ExploreContentState();
}

class _ExploreContentState extends State<_ExploreContent>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  CurvedAnimation? _gridOpacity;
  CurvedAnimation? _statusCurve;
  Animation<double>? _statusOpacity;
  Widget? _leavingStatus;

  @override
  void didUpdateWidget(covariant _ExploreContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.status != null) {
      _clearReveal();
      return;
    }
    if (oldWidget.status != null && widget.grid != null) {
      _startReveal(oldWidget.status!);
    }
  }

  void _startReveal(Widget leaving) {
    _clearReveal();
    final duration = Motion.of(context, Motion.medium);
    if (duration == Duration.zero) return;
    _leavingStatus = leaving;
    final controller = _controller ??= (AnimationController(vsync: this)
      ..addStatusListener((status) {
        if (status != AnimationStatus.completed) return;
        _clearReveal();
        if (mounted) setState(() {});
      }));
    controller.duration = duration;
    _gridOpacity = CurvedAnimation(parent: controller, curve: Motion.enter);
    final statusCurve = _statusCurve = CurvedAnimation(
      parent: controller,
      curve: Motion.exit,
    );
    _statusOpacity = Tween(begin: 1.0, end: 0.0).animate(statusCurve);
    controller.forward(from: 0);
  }

  void _clearReveal() {
    _leavingStatus = null;
    _statusOpacity = null;
    _gridOpacity?.dispose();
    _gridOpacity = null;
    _statusCurve?.dispose();
    _statusCurve = null;
    _controller?.stop();
  }

  @override
  void dispose() {
    _clearReveal();
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeStatus = widget.status ?? _leavingStatus;
    final revealing = _leavingStatus != null && widget.grid != null;
    final grid = widget.grid;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (activeStatus != null)
          KeyedSubtree(
            key: const ValueKey('status'),
            child: ExcludeFocus(
              excluding: revealing,
              child: IgnorePointer(
                ignoring: revealing,
                child: ExcludeSemantics(
                  excluding: revealing,
                  child: FadeTransition(
                    opacity: _statusOpacity ?? kAlwaysCompleteAnimation,
                    child: FadeSwitcher(child: activeStatus),
                  ),
                ),
              ),
            ),
          ),
        if (grid != null)
          KeyedSubtree(
            key: const ValueKey('grid'),
            child: FadeTransition(
              opacity: _gridOpacity ?? kAlwaysCompleteAnimation,
              child: grid,
            ),
          ),
      ],
    );
  }
}

class _CategoryPage extends StatefulWidget {
  const _CategoryPage({
    super.key,
    required this.id,
    required this.pages,
    required this.builder,
  });
  final String id;
  final Map<String, _CategoryPageState> pages;
  final Widget Function(BuildContext context, _CategoryPageState page) builder;

  @override
  State<_CategoryPage> createState() => _CategoryPageState();
}

class _CategoryPageState extends State<_CategoryPage> {
  final scroll = ScrollController();
  final refresh = GlobalKey<PullRefreshState>();

  @override
  void initState() {
    super.initState();
    widget.pages[widget.id] = this;
  }

  @override
  void dispose() {
    if (identical(widget.pages[widget.id], this)) {
      widget.pages.remove(widget.id);
    }
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, this);
}
