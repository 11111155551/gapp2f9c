import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../tmdb.dart';
import '../app_scope.dart';
import '../cover_blur.dart';
import '../detail/detail_page.dart';
import '../explore/explore_page.dart';
import '../explore/source_actions.dart';
import '../history/history_page.dart';
import '../mine/vod_config_page.dart';
import '../ranking/ranking_page.dart';
import '../shell/app_shell.dart';
import '../swipe/swipe_feed_page.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../widgets/status_view.dart';
import 'focus_memory.dart';
import 'squircle.dart';
import 'v3_header.dart';
import 'v3_tokens.dart';

/// V3 首页（短剧之家风格，Jordan 定版）：暖黑底 #17120F。
///
/// 全幅 Hero 贴顶（站源胶囊 + 刷一刷/排行榜圆形钮
/// 叠在封面上，搜索在底栏独立圆钮，
/// 居中大标题 + 题材·集数 + 简介两行 + 白色指示器，点按进详情）→
/// 热门剧 → 分类板块 → 分类胶囊 → 为你推荐 → 继续观看 → 追剧速递；
/// 板块标题粗体带 >，海报卡圆角 16。
/// 电视端左侧导航在 shell，Hero 同样居中、板块横版卡、焦点白描边放大。
/// 小玻璃件一律无实时模糊，只用半透明底，滚动与转场不掉帧。
class V3Home extends StatefulWidget {
  const V3Home({super.key, required this.store, this.initialTabId});
  final LocalStore store;
  final String? initialTabId;

  @override
  State<V3Home> createState() => V3HomeState();
}

class V3HomeState extends State<V3Home> {
  late final ExploreFeed _explore = ExploreFeed(
    AppScope.of(context).repository,
    widget.store,
  );
  final _scroll = ScrollController();
  final _pager = PageController();
  CatalogCategory? _rankTab;
  DramaFeed? _rankFeed;

  /// TMDB 每周趋势（填了 key 才有；空=降级现有榜单，不显示假数据）。
  final _tmdbService = TmdbService();
  List<TmdbTrend> _tmdbTrends = const [];
  String? _tmdbKeyLoaded;

  /// 分类板块的 feed 与待加载队列：首屏后分批串行加载，不抢首屏请求。
  final _sectionFeeds = <String, DramaFeed>{};
  final _sectionQueue = <CatalogCategory>[];
  String? _sectionSourceId;
  bool _sectionPumping = false;
  int _sectionEpoch = 0;
  Timer? _heroTimer;
  int _heroIndex = 0;
  int _heroCount = 0;
  int _recommendOffset = 0;
  int _recommendFillAt = -1;
  int _heroFocusCount = 0;

  /// TV 背景联动：焦点停在哪张卡，页面背景就渐变成哪部剧的剧照
  /// （ArcaneTV Backdrop 思路）；只重建背景层，不重建整页。
  final _backdrop = ValueNotifier<Drama?>(null);
  Timer? _backdropTimer;

  /// 最近聚焦的行（焦点记忆还焦用）。
  String? _lastRailScope;

  /// build 时记录的可见状态：切到其他 tab、详情页盖住首页时
  /// 暂停轮播，回来再继续，不在后台空转换页。
  bool _heroTabActive = true;
  bool _heroForeground = true;
  double _screenHeight = 0;

  /// 海报停留 5 秒一换（与原版主题一致）：够看清标题简介，
  /// 又不至于久等；手动滑动/点圆点后重新计时满 5 秒。
  static const _heroInterval = Duration(seconds: 5);

  @override
  void initState() {
    super.initState();
    _scheduleHero();
    final initial = widget.initialTabId;
    if (initial != null && initial.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _explore.select(initial);
      });
    }
  }

  void _scheduleHero([Duration delay = _heroInterval]) {
    _heroTimer?.cancel();
    _heroTimer = Timer(delay, _advanceHero);
  }

  @override
  void dispose() {
    _sectionEpoch++;
    _sectionQueue.clear();
    _heroTimer?.cancel();
    _backdropTimer?.cancel();
    _backdrop.dispose();
    _pager.dispose();
    _scroll.dispose();
    _explore.dispose();
    super.dispose();
  }

  /// 底栏重复点「首页」：回到顶部。
  void reselect() {
    if (_scroll.hasClients) {
      _scroll.animateTo(0, duration: V3.long, curve: V3.ease);
    }
  }

  /// 返回键回到首页时刷新。
  void refresh() => _refreshAll();

  Future<void> _refreshAll() async {
    unawaited(_loadTmdb(widget.store.tmdbApiKey, force: true));
    for (final feed in _sectionFeeds.values) {
      if (!feed.loading) unawaited(feed.reload(force: true));
    }
    await _explore.refresh();
  }

  /// key 变化/下拉刷新时拉趋势；失败或无 key 清空板块，
  /// 首页只剩现有榜单（今日热门）降级呈现。
  Future<void> _loadTmdb(String key, {bool force = false}) async {
    _tmdbKeyLoaded = key;
    if (key.isEmpty) {
      if (mounted && _tmdbTrends.isNotEmpty) {
        setState(() => _tmdbTrends = const []);
      }
      return;
    }
    try {
      final trends = await _tmdbService.trendingWeek(key, force: force);
      if (!mounted || _tmdbKeyLoaded != key) return;
      setState(() => _tmdbTrends = trends);
    } catch (_) {
      if (!mounted || _tmdbKeyLoaded != key) return;
      setState(() => _tmdbTrends = const []);
    }
  }

  String? _tmdbScoreOf(Drama drama) =>
      TmdbService.matchedScore(_tmdbTrends, drama.title);

  void _advanceHero() {
    if (!mounted) return;
    // 不可见（其他 tab/被详情盖住/已滚过海报）或遥控焦点停在
    // Hero 按钮上时不换页，稍后再查；焦点在时勤查一点，
    // 焦点移开后尽快恢复轮播。
    final scrolledPast =
        _scroll.hasClients &&
        _screenHeight > 0 &&
        _scroll.offset > _screenHeight * 0.45;
    if (_heroCount <= 1 ||
        !_pager.hasClients ||
        !_heroTabActive ||
        !_heroForeground ||
        scrolledPast) {
      _scheduleHero();
      return;
    }
    if (_heroFocusCount > 0) {
      _scheduleHero(const Duration(seconds: 1));
      return;
    }
    final next = (_heroIndex + 1) % _heroCount;
    _pager.animateToPage(next, duration: V3.long, curve: V3.ease);
    // onPageChanged 会重新计时；兜底再排一次防动画被打断后停转。
    _scheduleHero();
  }

  void _open(Drama drama, {bool autoplay = false}) {
    _heroFocusCount = 0;
    final scope = _lastRailScope;
    final future = openPage(
      context,
      (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
    );
    // 焦点记忆：从详情返回后还焦到打开它的那张卡，不回首页顶部。
    if (scope != null &&
        AppScope.formFactorOf(context) == FormFactor.television) {
      unawaited(
        future.then((_) {
          if (!mounted) return;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) TvFocusMemory.restore(scope);
          });
        }),
      );
    }
  }

  /// 卡片获焦：记焦点记忆（行+条目），TV 端防抖联动背景剧照。
  void _cardFocused(String scope, Drama drama) {
    _lastRailScope = scope;
    TvFocusMemory.record(scope, drama.id);
    if (AppScope.formFactorOf(context) != FormFactor.television) return;
    if (_backdrop.value?.id == drama.id) return;
    _backdropTimer?.cancel();
    _backdropTimer = Timer(const Duration(milliseconds: 140), () {
      if (mounted) _backdrop.value = drama;
    });
  }

  void _toggleFavorite(Drama drama) {
    unawaited(
      widget.store.toggleFavorite(drama).catchError((Object failure) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$failure')));
        }
      }),
    );
  }

  void _heroFocusChanged(bool focused) {
    _heroFocusCount = math.max(0, _heroFocusCount + (focused ? 1 : -1));
  }

  void _ensureRank(ExploreFeed explore) {
    final rank = explore.tabs.where((tab) => tab.id.startsWith('app:rank:'));
    final tab = rank.firstOrNull;
    if (tab == null) {
      _rankTab = null;
      _rankFeed = null;
      return;
    }
    if (_rankTab?.id != tab.id) {
      _rankTab = tab;
      _rankFeed = explore.feedOf(tab);
    }
  }

  /// 首页分类入口：全部 + 榜单 + 题材（推荐已在首页呈现）。
  List<CatalogCategory> get _categoryTabs =>
      _explore.tabs.where((tab) => tab.id != recommendTab.id).toList();

  /// 分类板块：热门（无榜单时）→ 漫剧 → 真人剧 → AI 剧等大分类，
  /// 只显示站源实际存在的；大分类不足时用靠前的题材分类补齐到 3 个。
  List<_HomeSection> _homeSections({required bool hasRank}) {
    final tabs = _explore.tabs;
    final used = <String>{recommendTab.id, CatalogCategory.all.id};
    if (_rankTab != null) used.add(_rankTab!.id);
    String norm(String name) => name.replaceAll(' ', '');
    CatalogCategory? pick(bool Function(CatalogCategory tab) test) {
      for (final tab in tabs) {
        if (used.contains(tab.id) || tab.id.startsWith('app:rank:')) continue;
        if (test(tab)) {
          used.add(tab.id);
          return tab;
        }
      }
      return null;
    }

    final sections = <_HomeSection>[];
    if (!hasRank) {
      final hot = pick(
        (tab) => tab.name.contains('热门') || tab.name.contains('热播'),
      );
      if (hot != null) {
        sections.add(_HomeSection(hot, tr('热门剧'), isHot: true));
      }
    }
    for (final name in const ['漫剧', '真人剧', 'AI剧', 'AI漫剧', 'AI短剧', '短剧']) {
      if (sections.length >= 4) break;
      final tab = pick((tab) => norm(tab.name) == name);
      if (tab != null) sections.add(_HomeSection(tab, tab.name));
    }
    while (sections.length < 3) {
      final tab = pick((_) => true);
      if (tab == null) break;
      sections.add(_HomeSection(tab, _categoryLabel(tab)));
    }
    return sections;
  }

  /// 板块懒加载：首屏渲染后延迟启动，逐个串行拉取（等上一个结束
  /// 或超时 5 秒再下一个），避免多个分类请求同时挤占首屏带宽。
  /// 失败/为空的普通板块在 build 里不渲染；热门剧留空态+重试。
  void _scheduleSections(String sourceId, List<_HomeSection> sections) {
    if (_sectionSourceId != sourceId) {
      _sectionSourceId = sourceId;
      _sectionEpoch++;
      _sectionFeeds.clear();
      _sectionQueue.clear();
    }
    for (final section in sections) {
      final tab = section.tab;
      if (_sectionFeeds.containsKey(tab.id)) continue;
      if (_sectionQueue.any((queued) => queued.id == tab.id)) continue;
      _sectionQueue.add(tab);
    }
    if (_sectionQueue.isNotEmpty && !_sectionPumping) {
      unawaited(_pumpSections(_sectionEpoch));
    }
  }

  Future<void> _pumpSections(int epoch) async {
    _sectionPumping = true;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      while (mounted && epoch == _sectionEpoch && _sectionQueue.isNotEmpty) {
        final tab = _sectionQueue.removeAt(0);
        if (_sectionFeeds.containsKey(tab.id)) continue;
        final feed = _explore.feedOf(tab);
        _sectionFeeds[tab.id] = feed;
        var waited = Duration.zero;
        while (mounted &&
            epoch == _sectionEpoch &&
            feed.loading &&
            waited < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          waited += const Duration(milliseconds: 200);
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } finally {
      _sectionPumping = false;
      if (mounted && _sectionQueue.isNotEmpty) {
        unawaited(_pumpSections(_sectionEpoch));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    _heroTabActive = TickerMode.of(context);
    _heroForeground = ShellForeground.of(context);
    _screenHeight = MediaQuery.sizeOf(context).height;
    final form = AppScope.formFactorOf(context);
    final screenWidth = MediaQuery.sizeOf(context).width;
    // 参考图手机左右边距约 16（令牌 pageInset 手机档 24 偏大，见汇报令牌建议）。
    // 宽屏内容限宽约 1680 居中：超宽屏边距随之增大，板块/卡片不被拉散。
    final inset = form == FormFactor.phone
        ? 16.0
        : V3.pageInset(form) +
              (form == FormFactor.window || form == FormFactor.pad
                  ? math.max(0.0, (screenWidth - 1680) / 2)
                  : 0.0);
    final cardWidth = switch (form) {
      // 手机按屏宽算：一屏约 3 张露边可滑（inset 两侧 + 2 个间距）。
      FormFactor.phone =>
        ((MediaQuery.sizeOf(context).width - inset * 2 - 11 * 2) / 3.25).clamp(
          98.0,
          110.0,
        ),
      // 平板/窗口卡宽随屏宽收放，窄窗口不挤、宽屏不稀。
      FormFactor.pad => (screenWidth / 7.2).clamp(132.0, 152.0),
      FormFactor.television => 300.0,
      FormFactor.window => (screenWidth / 9.6).clamp(138.0, 164.0),
    };
    return ListenableBuilder(
      listenable: Listenable.merge([_explore, widget.store]),
      builder: (context, _) {
        final source = _explore.source;
        if (source == null) {
          return Scaffold(
            backgroundColor: V3.bgPrimary,
            body: StatusView(
              title: tr('还没有站源'),
              message: SourceSite.values.isEmpty
                  ? tr('先添加一个站源模块，再回来发现好剧')
                  : tr('站源都关掉了，在 模块 › 影视配置 或 模块 › 已安装 开启一个再回来'),
              icon: Icons.extension_outlined,
              action: widget.store.profile.admin ? tr('管理站源') : null,
              autofocus: true,
              onAction: widget.store.profile.admin
                  ? () => openPage(
                      context,
                      (_) => VodConfigPage(store: widget.store),
                    )
                  : null,
            ),
          );
        }
        if (_tmdbKeyLoaded != widget.store.tmdbApiKey) {
          final key = widget.store.tmdbApiKey;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _tmdbKeyLoaded != key) {
              unawaited(_loadTmdb(key));
            }
          });
        }
        _ensureRank(_explore);
        final recommendTab = _explore.tabs.contains(recommendTabConst)
            ? recommendTabConst
            : _explore.tabs.firstOrNull;
        final feed = recommendTab == null
            ? null
            : _explore.feedOf(recommendTab);
        final favorites = widget.store.favorites.take(12).toList();
        final history = widget.store.history.take(12).toList();
        final rankItems = (_rankFeed?.items ?? const <Drama>[])
            .take(12)
            .toList();
        final sections = _homeSections(hasRank: _rankTab != null);
        _scheduleSections(source.id, sections);
        // 同一剧在榜单与多个板块重复出现时 Hero 只留一页，
        // 轮播不重复翻同一张封面（推荐 feed 同样去重）。
        final heroSeen = <String>{};
        bool heroFresh(Drama drama) =>
            drama.cover.isNotEmpty &&
            heroSeen.add('${drama.source}|${drama.id}');
        var hero = (feed?.items ?? const <Drama>[])
            .where(heroFresh)
            .take(ExploreFeed.featuredCount)
            .toList();
        final heroFromFeed = hero.isNotEmpty;
        if (hero.isEmpty) {
          // 推荐为空/失败但分类板块已有内容（如贝乐虎 home 只给
          // 分类）：用同站榜单/板块条目兜底 Hero，不让上半屏
          // 空白转圈，下方板块却已经出内容。
          hero =
              [
                    ...rankItems,
                    for (final section in sections)
                      ...(_sectionFeeds[section.tab.id]?.items ??
                          const <Drama>[]),
                  ]
                  .where(
                    (drama) => drama.source == source.id && heroFresh(drama),
                  )
                  .take(ExploreFeed.featuredCount)
                  .toList();
        }
        // 板块/榜单还在路上时 Hero 空着是「加载中」不是「没有剧」，
        // 不先闪一帧空状态+重试再被兜底内容顶掉。
        final heroPending =
            _sectionQueue.isNotEmpty ||
            (_rankFeed?.loading ?? false) ||
            sections.any(
              (section) => _sectionFeeds[section.tab.id]?.loading ?? false,
            );
        _heroCount = hero.length;
        if (_heroIndex >= hero.length) _heroIndex = 0;
        final heroIds = hero.map((drama) => drama.id).toSet();
        var recommendAll = (feed?.items ?? const <Drama>[])
            .where((drama) => !heroIds.contains(drama.id))
            .toList();
        // 首屏 feed 常只有 6 条、Hero 占 5 条，推荐只剩 1 张：
        // 不够一排就补拉下一页（cumulative feed 会返回全量）。
        if (feed != null &&
            recommendAll.length < 12 &&
            feed.canLoadMore &&
            _recommendFillAt != feed.items.length) {
          _recommendFillAt = feed.items.length;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && feed.canLoadMore) unawaited(feed.loadMore());
          });
        }
        // 拉不到更多时用 Hero 条目补齐，避免推荐排大片空白。
        // 兜底 Hero 来自板块时不补，避免与板块整排重复。
        if (heroFromFeed &&
            recommendAll.length < 6 &&
            feed != null &&
            !feed.loading &&
            !feed.canLoadMore) {
          recommendAll = [
            ...recommendAll,
            ...hero.where((drama) => !recommendAll.contains(drama)),
          ];
        }
        final recommend = _rotated(
          recommendAll,
          _recommendOffset,
        ).take(12).toList();

        return Scaffold(
          backgroundColor: V3.bgPrimary,
          body: Stack(
            fit: StackFit.expand,
            children: [
              if (form == FormFactor.television)
                _FocusBackdrop(backdrop: _backdrop),
              RefreshIndicator(
                color: Colors.white,
                backgroundColor: V3.bgCard,
                onRefresh: _refreshAll,
                child: CustomScrollView(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverToBoxAdapter(
                      child: Stack(
                        children: [
                          Padding(
                            // 整幅 Hero 贴顶：手机/平板/窗口顶部叠站源与
                            // 圆形图标组，电视端分类行在 Hero 上方。
                            padding: EdgeInsets.only(
                              top: form == FormFactor.television ? 14 : 0,
                            ),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxHeight: switch (form) {
                                  FormFactor.television =>
                                    MediaQuery.sizeOf(context).height * 0.56,
                                  FormFactor.window =>
                                    (MediaQuery.sizeOf(context).height * 0.58)
                                        .clamp(440.0, 640.0),
                                  _ => double.infinity,
                                },
                              ),
                              child: _HeroCard(
                                form: form,
                                items: hero,
                                loading:
                                    (feed?.loading ?? false) || heroPending,
                                error: feed?.error ?? '',
                                onRetry: feed == null
                                    ? null
                                    : () => unawaited(feed.reload(force: true)),
                                pager: _pager,
                                index: _heroIndex,
                                inset: inset,
                                isFavorite: (drama) =>
                                    widget.store.isFavorite(drama.id),
                                onPageChanged: (i) {
                                  setState(() => _heroIndex = i);
                                  // 自动/手动换页后都停留满 5 秒再换。
                                  _scheduleHero();
                                  if (form == FormFactor.television &&
                                      i < hero.length) {
                                    _backdrop.value = hero[i];
                                  }
                                },
                                // 手动滑动先停表；换页成功由
                                // onPageChanged 重新计时，没换页
                                // （滑回去）则 8 秒后恢复轮播。
                                onUserDrag: () =>
                                    _scheduleHero(const Duration(seconds: 8)),
                                onPlay: (drama) => _open(drama, autoplay: true),
                                onDetail: _open,
                                onToggleFavorite: _toggleFavorite,
                                onFocusChanged: _heroFocusChanged,
                                tmdbScoreOf: _tmdbScoreOf,
                              ),
                            ),
                          ),
                          if (form != FormFactor.television)
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              child: SafeArea(
                                bottom: false,
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    V3SourceHeader(
                                      inset: form == FormFactor.phone
                                          ? 16
                                          : inset,
                                      showSearch: false,
                                      wideSearch:
                                          form == FormFactor.window ||
                                          form == FormFactor.pad,
                                      onSearch: () => openSearch(
                                        context,
                                        widget.store,
                                        source,
                                      ),
                                      sourceName: source.name,
                                      onSwitchSource: (anchor) =>
                                          pickSource(anchor, widget.store),
                                      // 顶部圆形图标组逐个接真实功能：
                                      // 刷一刷=上下滑随机看、排行榜常驻。
                                      actions: [
                                        // 模糊封面钮不能只在发现页有：
                                        // V3 首页封面同样会被模糊，首页
                                        // 必须能当场恢复（与原版顶栏一致）。
                                        // 极窄屏六钮挤不下时让位，发现页仍有。
                                        if (widget.store.blurCoversButton &&
                                            MediaQuery.sizeOf(context).width >=
                                                360)
                                          if (CoverBlurScope.of(context)
                                              case final blur?) ...[
                                            V3CircleButton(
                                              icon: blur.mode != CoverBlur.off
                                                  ? Icons.visibility_off_rounded
                                                  : Icons.visibility_rounded,
                                              tooltip:
                                                  blur.mode != CoverBlur.off
                                                  ? tr('显示封面')
                                                  : tr('模糊封面'),
                                              onTap: blur.onToggle,
                                            ),
                                            const SizedBox(width: 5),
                                          ],
                                        V3CircleButton(
                                          icon: Icons.shuffle_rounded,
                                          tooltip: tr('刷一刷'),
                                          onTap: () => openPage(
                                            context,
                                            (_) => SwipeFeedPage(
                                              store: widget.store,
                                              seed: [...hero, ...recommendAll],
                                            ),
                                          ),
                                        ),
                                        // 排行榜常驻：原先只靠「热门剧」板块
                                        // 标题进，榜单为空/加载失败时整页
                                        // 无入口，与原版不一致。
                                        const SizedBox(width: 5),
                                        V3CircleButton(
                                          icon: Icons.leaderboard_rounded,
                                          tooltip: tr('排行榜'),
                                          onTap: () => openPage(
                                            context,
                                            (_) => RankingsPage(
                                              store: widget.store,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    // 分类胶囊紧跟 Hero 首屏可见，不再沉到板块下方。
                    if (form != FormFactor.television &&
                        _categoryTabs.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 14, 0, 0),
                          child: _CategoryRow(
                            tabs: _categoryTabs,
                            inset: inset,
                            onTap: (tab) => openPage(
                              context,
                              (_) => ExplorePage(
                                store: widget.store,
                                initialTabId: tab.id,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (form == FormFactor.television &&
                        _categoryTabs.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 18, 0, 0),
                          child: _CategoryRow(
                            tabs: _categoryTabs,
                            inset: inset,
                            television: true,
                            onTap: (tab) => openPage(
                              context,
                              (_) => ExplorePage(
                                store: widget.store,
                                initialTabId: tab.id,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (form != FormFactor.television && history.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 18, 0, 0),
                          child: _ContinueRail(
                            entries: history,
                            width: cardWidth,
                            inset: inset,
                            onTitleTap: () => openPage(
                              context,
                              (_) => HistoryPage(store: widget.store),
                            ),
                            onOpen: (entry) =>
                                _open(entry.drama, autoplay: true),
                            onCardFocus: (drama) =>
                                _cardFocused(tr('继续观看'), drama),
                          ),
                        ),
                      ),
                    if (rankItems.isNotEmpty && _rankTab != null)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 18, 0, 0),
                          child: _Rail(
                            title: tr('热门剧'),
                            onTitleTap: () => openPage(
                              context,
                              (_) => RankingsPage(store: widget.store),
                            ),
                            items: rankItems,
                            width: cardWidth,
                            inset: inset,
                            landscape: form == FormFactor.television,
                            onCardFocus: (drama) =>
                                _cardFocused(tr('热门剧'), drama),
                            onOpen: _open,
                            scoreOf: _tmdbScoreOf,
                          ),
                        ),
                      ),
                    for (final section in sections)
                      // 热门剧固定板块：加载中/为空/失败都留空态行，
                      // 不整排消失让人以为功能没了；其余板块为空隐藏。
                      if (section.isHot &&
                          (_sectionFeeds[section.tab.id]?.items ??
                                  const <Drama>[])
                              .isEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                            child: _EmptyRail(
                              title: section.title,
                              inset: inset,
                              television: form == FormFactor.television,
                              loading:
                                  _sectionFeeds[section.tab.id] == null ||
                                  _sectionFeeds[section.tab.id]!.loading,
                              error: _sectionFeeds[section.tab.id]?.error ?? '',
                              onTitleTap: () => openPage(
                                context,
                                (_) => ExplorePage(
                                  store: widget.store,
                                  initialTabId: section.tab.id,
                                ),
                              ),
                              onRetry: () {
                                final feed = _explore.feedOf(section.tab);
                                _sectionFeeds[section.tab.id] = feed;
                                unawaited(feed.reload(force: true));
                              },
                            ),
                          ),
                        )
                      else if ((_sectionFeeds[section.tab.id]?.items ??
                              const <Drama>[])
                          .isNotEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                            child: _Rail(
                              title: section.title,
                              onTitleTap: () => openPage(
                                context,
                                (_) => ExplorePage(
                                  store: widget.store,
                                  initialTabId: section.tab.id,
                                ),
                              ),
                              items: _unique(
                                _sectionFeeds[section.tab.id]!.items,
                              ).take(12).toList(),
                              width: cardWidth,
                              inset: inset,
                              landscape: form == FormFactor.television,
                              onCardFocus: (drama) =>
                                  _cardFocused(section.title, drama),
                              onOpen: _open,
                              scoreOf: _tmdbScoreOf,
                            ),
                          ),
                        ),
                    if (recommend.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                          child: _Rail(
                            title: tr('为你推荐'),
                            actionLabel: tr('换一换'),
                            actionIcon: Icons.refresh_rounded,
                            onAction: recommendAll.length > recommend.length
                                ? () => setState(
                                    () => _recommendOffset =
                                        (_recommendOffset + 6) %
                                        recommendAll.length,
                                  )
                                : null,
                            items: recommend,
                            width: cardWidth,
                            inset: inset,
                            landscape: form == FormFactor.television,
                            onCardFocus: (drama) =>
                                _cardFocused(tr('为你推荐'), drama),
                            onOpen: _open,
                            scoreOf: _tmdbScoreOf,
                          ),
                        ),
                      ),
                    if (form == FormFactor.television && history.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                          child: _ContinueRail(
                            entries: history,
                            width: cardWidth,
                            inset: inset,
                            landscape: form == FormFactor.television,
                            onTitleTap: () => openPage(
                              context,
                              (_) => HistoryPage(store: widget.store),
                            ),
                            onOpen: (entry) =>
                                _open(entry.drama, autoplay: true),
                            onCardFocus: (drama) =>
                                _cardFocused(tr('继续观看'), drama),
                          ),
                        ),
                      ),
                    if (_tmdbTrends.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                          child: _Rail(
                            title: tr('TMDB 每周趋势'),
                            items: [
                              for (final trend in _tmdbTrends) trend.toDrama(),
                            ],
                            width: cardWidth,
                            inset: inset,
                            landscape: form == FormFactor.television,
                            onCardFocus: (drama) =>
                                _cardFocused(tr('TMDB 每周趋势'), drama),
                            scoreOf: (drama) =>
                                drama.score.isEmpty ? null : drama.score,
                            // 趋势不是站源内容：点开去当前站源搜片名。
                            onOpen: (drama) => openSearch(
                              context,
                              widget.store,
                              source,
                              query: drama.title,
                            ),
                          ),
                        ),
                      ),
                    if (favorites.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(inset, 24, 0, 0),
                          child: _Rail(
                            title: tr('追剧速递'),
                            // 只保留标题 > 进追剧 tab，右侧不再重复放「全部」。
                            onTitleTap: () => AppShellState.of(
                              context,
                            )?.selectTab(AppTab.follow),
                            items: favorites,
                            width: cardWidth,
                            inset: inset,
                            landscape: form == FormFactor.television,
                            onCardFocus: (drama) =>
                                _cardFocused(tr('追剧速递'), drama),
                            onOpen: _open,
                            scoreOf: _tmdbScoreOf,
                          ),
                        ),
                      ),
                    SliverToBoxAdapter(
                      child: SizedBox(
                        // 悬浮底栏高 64 + 上下 padding 20，再加安全区与间距，
                        // 最后一排卡片副标题不被底栏遮住。
                        height: form == FormFactor.phone
                            ? 64 +
                                  10 +
                                  MediaQuery.viewPaddingOf(context).bottom +
                                  36
                            : form == FormFactor.television
                            ? 48
                            : 40,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  List<Drama> _unique(List<Drama> items) {
    final seen = <String>{};
    return [
      for (final drama in items)
        if (seen.add(drama.id)) drama,
    ];
  }

  List<Drama> _rotated(List<Drama> items, int offset) {
    if (items.isEmpty || offset % items.length == 0) return items;
    final at = offset % items.length;
    return [...items.sublist(at), ...items.sublist(0, at)];
  }
}

/// TV 焦点联动背景：焦点卡剧照全幅铺底 + 渐变压暗，
/// 切换时交叉淡入。只监听 backdrop notifier，不拖整页重建；
/// 解码宽度封顶，低端盒子不爆内存。
class _FocusBackdrop extends StatelessWidget {
  const _FocusBackdrop({required this.backdrop});
  final ValueNotifier<Drama?> backdrop;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Drama?>(
    valueListenable: backdrop,
    builder: (context, drama, _) => AnimatedSwitcher(
      duration: V3.backdropFade,
      switchInCurve: V3.ease,
      switchOutCurve: V3.ease,
      child: drama == null || drama.cover.isEmpty
          ? const SizedBox.expand(key: ValueKey('backdrop-empty'))
          : Stack(
              key: ValueKey('backdrop-${drama.id}'),
              fit: StackFit.expand,
              children: [
                CoverImage(
                  drama: drama,
                  repository: AppScope.of(context).repository,
                  placeholder: const ColoredBox(color: V3.bgPrimary),
                  alignment: const Alignment(0, -0.45),
                  decodeWidth: 960,
                ),
                ColoredBox(
                  color: V3.bgPrimary.withValues(alpha: V3.backdropScrimAlpha),
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0x6617120F), V3.bgPrimary],
                      stops: [0.3, 1],
                    ),
                  ),
                ),
              ],
            ),
    ),
  );
}

/// 首页分类板块：一个分类 tab + 板块标题。
class _HomeSection {
  const _HomeSection(this.tab, this.title, {this.isHot = false});
  final CatalogCategory tab;
  final String title;

  /// 热门剧是首页固定板块：为空/失败时显示空态+重试，
  /// 不整排消失（其余分类板块为空仍隐藏，避免空排占屏）。
  final bool isHot;
}

/// 推荐 tab 常量别名，避免与局部变量重名。
const recommendTabConst = recommendTab;

/// 分类名本地化：「全部」走语言表，其余为站源原名。
String _categoryLabel(CatalogCategory tab) =>
    tab.id == CatalogCategory.all.id ? tr(tab.name) : tab.name;

/// 分类入口行：全部/榜单/题材 chips 横滑，点击进发现页对应分类。
class _CategoryRow extends StatelessWidget {
  const _CategoryRow({
    required this.tabs,
    required this.inset,
    required this.onTap,
    this.television = false,
  });
  final List<CatalogCategory> tabs;
  final double inset;
  final void Function(CatalogCategory tab) onTap;
  final bool television;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: television ? V3.chipRowHeightTv : V3.chipRowHeight,
    child: ListView.separated(
      scrollDirection: Axis.horizontal,
      // 电视焦点放大与光晕不被横滑视口裁掉。
      clipBehavior: television ? Clip.none : Clip.hardEdge,
      padding: EdgeInsets.only(right: inset),
      itemCount: tabs.length,
      separatorBuilder: (_, _) =>
          SizedBox(width: television ? V3.chipGapTv : V3.chipGap),
      itemBuilder: (context, i) {
        final tab = tabs[i];
        return V3Pressable(
          onTap: () => onTap(tab),
          focusRadius: V3.radiusChip,
          child: Center(
            // 深色玻璃胶囊：叠在 Hero 封面或暖黑底上都可读。
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: V3.circleButton,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: V3.glassCardBorder),
              ),
              child: Container(
                height: television ? V3.chipHeightTv : V3.chipHeight,
                alignment: Alignment.center,
                padding: EdgeInsets.symmetric(
                  horizontal: television ? V3.chipPaddingHTv : V3.chipPaddingH,
                ),
                child: Text(
                  _categoryLabel(tab),
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: television ? V3.fontChipTv : V3.fontChip,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// Hero 长标题平衡断行：Flutter 贪心排版会把第一行塞满，
/// 14 字标题常剩单字孤行。按字宽估算（汉字 1、ASCII 约 0.55）
/// 在总宽中点附近手动断行，两行长度接近；断点避开标点行首，
/// 优先落在逗号/冒号之后。短标题原样返回。
String _balancedHeroTitle(String title, {int threshold = 11}) {
  final runes = title.runes.toList();
  if (runes.length <= threshold) return title;
  double unit(int r) => r < 0x1100 ? 0.55 : 1.0;
  final total = runes.fold<double>(0, (sum, r) => sum + unit(r));
  const noStart = '，。！？、：；）》】」』…·,.!?:;)';
  const preferAfter = '，、：；,;:';
  var best = -1;
  var bestScore = double.infinity;
  var acc = 0.0;
  for (var i = 0; i < runes.length - 1; i++) {
    acc += unit(runes[i]);
    final next = String.fromCharCode(runes[i + 1]);
    if (noStart.contains(next)) continue;
    // 两侧至少各留约 3 个汉字宽，避免断出短行。
    if (acc < 3 || total - acc < 3) continue;
    var score = (acc - total / 2).abs();
    if (preferAfter.contains(String.fromCharCode(runes[i]))) score -= 1.2;
    if (score < bestScore) {
      bestScore = score;
      best = i + 1;
    }
  }
  if (best <= 0) return title;
  return '${String.fromCharCodes(runes.take(best))}\n'
      '${String.fromCharCodes(runes.skip(best))}';
}

/// Hero 轮播：非电视端为内嵌圆角卡，电视端为全幅大图。
class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.form,
    required this.items,
    this.loading = false,
    this.error = '',
    this.onRetry,
    required this.pager,
    required this.index,
    required this.inset,
    required this.isFavorite,
    required this.onPageChanged,
    required this.onUserDrag,
    required this.onPlay,
    required this.onDetail,
    required this.onToggleFavorite,
    required this.onFocusChanged,
    this.tmdbScoreOf,
  });
  final FormFactor form;
  final List<Drama> items;

  /// 推荐 feed 状态：加载中才转圈；加载完仍为空/失败显示
  /// 空状态+重试，不无限转圈占上半屏。
  final bool loading;
  final String error;
  final VoidCallback? onRetry;
  final PageController pager;
  final int index;
  final double inset;
  final bool Function(Drama drama) isFavorite;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onUserDrag;
  final void Function(Drama drama) onPlay;
  final void Function(Drama drama) onDetail;
  final void Function(Drama drama) onToggleFavorite;
  final ValueChanged<bool> onFocusChanged;

  /// 按片名匹配到的 TMDB 评分（无匹配返回 null，元信息不显示）。
  final String? Function(Drama drama)? tmdbScoreOf;

  @override
  Widget build(BuildContext context) {
    final television = form == FormFactor.television;
    // 整幅 Hero：手机约六成屏高（竖版封面裁切焦点上移保脸），
    // 平板略矮，窗口固定高，电视 56% 屏高全幅。
    final card = ClipRRect(
      borderRadius: BorderRadius.zero,
      child: items.isEmpty
          ? DecoratedBox(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [V3.ambientWarm, V3.bgSecondary],
                ),
              ),
              child: loading
                  ? const Center(
                      child: CircularProgressIndicator(color: Colors.white),
                    )
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(28, 72, 28, 28),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              error.isEmpty
                                  ? Icons.movie_filter_outlined
                                  : Icons.cloud_off_rounded,
                              size: 44,
                              color: Colors.white.withValues(alpha: 0.72),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              error.isEmpty ? tr('这里还没有剧') : tr('暂时无法加载'),
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              error.isEmpty ? tr('换一个分类看看') : error,
                              textAlign: TextAlign.center,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                height: 1.45,
                                color: Colors.white.withValues(alpha: 0.78),
                              ),
                            ),
                            if (onRetry != null) ...[
                              const SizedBox(height: 20),
                              FilledButton(
                                onPressed: onRetry,
                                child: Text(tr('重试')),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                NotificationListener<ScrollStartNotification>(
                  onNotification: (notification) {
                    if (notification.dragDetails != null) onUserDrag();
                    return false;
                  },
                  child: PageView.builder(
                    controller: pager,
                    itemCount: items.length,
                    onPageChanged: onPageChanged,
                    itemBuilder: (context, i) => ExcludeFocus(
                      // 电视端只让当前页按钮进焦点序，左右键不会跳到屏外页。
                      excluding: television && i != index,
                      child: _HeroPage(
                        drama: items[i],
                        television: television,
                        inset: inset,
                        favorite: isFavorite(items[i]),
                        autofocusPlay:
                            television &&
                            i == index &&
                            ShellForeground.of(context),
                        onPlay: () => onPlay(items[i]),
                        onDetail: () => onDetail(items[i]),
                        onToggleFavorite: () => onToggleFavorite(items[i]),
                        onFocusChanged: onFocusChanged,
                        tmdbScore: tmdbScoreOf?.call(items[i]),
                      ),
                    ),
                  ),
                ),
                if (items.length > 1)
                  Positioned(
                    // 宽屏 Hero 左文右图，指示器跟文案左对齐；其余居中。
                    left: form == FormFactor.window ? inset : 0,
                    right: form == FormFactor.window ? null : 0,
                    bottom: television ? 16 : 13,
                    child: Row(
                      mainAxisSize: form == FormFactor.window
                          ? MainAxisSize.min
                          : MainAxisSize.max,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (var i = 0; i < items.length; i++) ...[
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => pager.animateToPage(
                              i,
                              duration: V3.long,
                              curve: V3.ease,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4.5,
                                vertical: 6,
                              ),
                              child: AnimatedContainer(
                                duration: V3.medium,
                                curve: V3.ease,
                                width: i == index ? 16 : 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: i == index
                                      ? Colors.white
                                      : Colors.white.withValues(alpha: 0.38),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
    );
    final screenHeight = MediaQuery.sizeOf(context).height;
    return switch (form) {
      FormFactor.phone => SizedBox(
        height: (screenHeight * 0.62).clamp(460.0, 600.0),
        child: card,
      ),
      FormFactor.pad => SizedBox(
        height: (screenHeight * 0.52).clamp(420.0, 600.0),
        child: card,
      ),
      FormFactor.television => SizedBox(
        height: screenHeight * 0.56,
        child: card,
      ),
      FormFactor.window => SizedBox(
        height: (screenHeight * 0.58).clamp(440.0, 640.0),
        child: card,
      ),
    };
  }
}

class _HeroPage extends StatelessWidget {
  const _HeroPage({
    required this.drama,
    required this.onPlay,
    required this.onDetail,
    this.television = false,
    this.inset = 18,
    this.favorite = false,
    this.autofocusPlay = false,
    this.onToggleFavorite,
    this.onFocusChanged,
    this.tmdbScore,
  });
  final Drama drama;
  final VoidCallback onPlay;
  final VoidCallback onDetail;
  final bool television;
  final double inset;
  final bool favorite;
  final bool autofocusPlay;
  final VoidCallback? onToggleFavorite;
  final ValueChanged<bool>? onFocusChanged;

  /// TMDB 评分（趋势匹配命中才有），进 Hero 元信息行。
  final String? tmdbScore;

  @override
  Widget build(BuildContext context) {
    if (television) return _televisionPage(context);
    // 宽屏（PC/平板横屏）右图左文，窄屏保持手机居中版式。
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth >= 840
          ? _widePage(context, constraints.maxWidth)
          : _cardPage(context),
    );
  }

  /// 宽屏 Hero（参考短剧之家 PC 版，合理化而非照搬）：
  /// 右侧约 46% 清晰竖版封面、左侧封面模糊氛围压暗，
  /// 标题/题材胶囊/简介/立即播放+收藏左对齐，封面不变形。
  Widget _widePage(BuildContext context, double width) {
    final titleSize = width >= 1280 ? 40.0 : 34.0;
    return Stack(
      fit: StackFit.expand,
      children: [
        CoverBackdrop(
          drama: drama,
          sigma: 36,
          opacity: 0.6,
          overlay: const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Color(0xE617120F), Color(0x9917120F), Color(0x3317120F)],
            stops: [0, 0.55, 1],
          ),
        ),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: width * 0.46,
          child: CoverImage(
            drama: drama,
            repository: AppScope.of(context).repository,
            placeholder: const ColoredBox(color: V3.bgSecondary),
            alignment: const Alignment(0, -0.35),
            decodeWidth: 1080,
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [V3.bgPrimary, Color(0x0017120F)],
              stops: [0.42, 0.72],
            ),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0x4017120F),
                Color(0x0017120F),
                Color(0x6617120F),
                V3.bgPrimary,
              ],
              stops: [0, 0.3, 0.78, 1],
            ),
          ),
        ),
        Positioned.fill(
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onDetail,
              canRequestFocus: false,
              excludeFromSemantics: true,
              splashColor: Colors.transparent,
              highlightColor: Colors.white.withValues(alpha: 0.03),
            ),
          ),
        ),
        Positioned(
          left: inset,
          bottom: 56,
          width: math.min(width * 0.52, 620),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _balancedHeroTitle(drama.title, threshold: 15),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: drama.title.length > 22
                      ? titleSize - 10
                      : drama.title.length > 16
                      ? titleSize - 6
                      : titleSize,
                  height: 1.15,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                  color: Colors.white,
                  shadows: const [
                    Shadow(color: Color(0x99000000), blurRadius: 18),
                  ],
                ),
              ),
              if (_meta.isNotEmpty) ...[
                const SizedBox(height: 12),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: V3.circleButton,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: V3.glassCardBorder),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    child: Text(
                      _meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
              if (drama.description.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  drama.description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.5,
                    color: Colors.white.withValues(alpha: 0.88),
                    shadows: const [
                      Shadow(color: Color(0x80000000), blurRadius: 12),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _GradientPill(
                    icon: Icons.play_arrow_rounded,
                    label: tr('立即播放'),
                    onTap: onPlay,
                    height: V3.buttonHeight,
                    fontSize: V3.fontButton,
                    iconSize: 20,
                    focusRadius: V3.radiusButton,
                    revealOnly: true,
                  ),
                  const SizedBox(width: 12),
                  _GlassPill(
                    icon: favorite
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    label: favorite ? tr('已收藏') : tr('加入收藏'),
                    onTap: onToggleFavorite,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _televisionPage(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final decodeWidth = (size.width * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(720, 1600);
    final titleSize = size.height < 650 ? 42.0 : 48.0;
    final meta = _televisionMeta;
    return Stack(
      fit: StackFit.expand,
      children: [
        CoverImage(
          drama: drama,
          repository: AppScope.of(context).repository,
          placeholder: const ColoredBox(color: V3.bgSecondary),
          // 竖版封面裁进全幅横图时焦点上移，保住人脸不被切。
          alignment: const Alignment(0, -0.45),
          decodeWidth: decodeWidth,
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0x4017120F),
                Color(0x0017120F),
                Color(0x9917120F),
                V3.bgPrimary,
              ],
              stops: [0, 0.35, 0.72, 1],
            ),
          ),
        ),
        Positioned.fill(
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onDetail,
              // 背景只响应鼠标点击，不进遥控焦点序。
              canRequestFocus: false,
              excludeFromSemantics: true,
              splashColor: Colors.transparent,
              highlightColor: Colors.white.withValues(alpha: 0.03),
            ),
          ),
        ),
        Positioned(
          left: inset,
          right: inset,
          bottom: size.height < 650 ? 40 : 48,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (meta.isNotEmpty)
                Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.4,
                    color: Colors.white.withValues(alpha: 0.85),
                    shadows: const [
                      Shadow(color: Color(0x80000000), blurRadius: 12),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Text(
                _balancedHeroTitle(drama.title, threshold: 18),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: drama.title.length > 18 ? titleSize - 8 : titleSize,
                  height: 1.12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.8,
                  color: Colors.white,
                  shadows: const [
                    Shadow(color: Color(0x99000000), blurRadius: 18),
                  ],
                ),
              ),
              if (drama.description.isNotEmpty) ...[
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: Text(
                    drama.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 16,
                      height: 1.35,
                      color: Colors.white.withValues(alpha: 0.88),
                      shadows: const [
                        Shadow(color: Color(0x80000000), blurRadius: 12),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _GradientPill(
                    icon: Icons.play_arrow_rounded,
                    label: tr('立即播放'),
                    onTap: onPlay,
                    height: V3.buttonHeight,
                    fontSize: V3.fontButton,
                    iconSize: 20,
                    autofocus: autofocusPlay,
                    onFocusChanged: onFocusChanged,
                    focusRadius: V3.radiusButton,
                    revealOnly: true,
                  ),
                  const SizedBox(width: 14),
                  _GlassPill(
                    icon: favorite
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    label: favorite ? tr('已收藏') : tr('加入收藏'),
                    onTap: onToggleFavorite,
                    onFocusChanged: onFocusChanged,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  String get _televisionMeta {
    final year = drama.onlineDate.length >= 4
        ? drama.onlineDate.substring(0, 4)
        : '';
    final parts = <String>[
      if (drama.category.isNotEmpty) drama.category,
      ...drama.tags.where((tag) => tag != drama.category).take(3),
      if (tmdbScore case final score?) 'TMDB $score',
      if (drama.score.isNotEmpty) '★ ${drama.score}',
      if (year.isNotEmpty && int.tryParse(year) != null) year,
      if (drama.heat.isNotEmpty)
        drama.heat
      else if (drama.views.isNotEmpty)
        drama.views,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
      if (drama.releaseStatus == 'finished' ||
          drama.releaseStatus == 'completed' ||
          drama.releaseStatus == 'ongoing')
        drama.releaseLabel,
    ];
    return parts.take(7).join('  ·  ');
  }

  /// 手机/平板/窗口整幅 Hero（参考图）：居中大标题 → 题材·集数粗体 →
  /// 简介两行 → 白色指示器（在 _HeroCard）；无播放/收藏按钮行，
  /// 点按封面进详情（收藏在详情页）。
  Widget _cardPage(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      CoverImage(
        drama: drama,
        repository: AppScope.of(context).repository,
        placeholder: const ColoredBox(color: V3.bgSecondary),
        // 竖版封面裁进整幅图时焦点上移，保住人脸不被切。
        alignment: const Alignment(0, -0.45),
        decodeWidth: 900,
      ),
      const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0x5917120F),
              Color(0x0017120F),
              Color(0xA617120F),
              V3.bgPrimary,
            ],
            stops: [0, 0.34, 0.7, 1],
          ),
        ),
      ),
      Positioned.fill(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onDetail,
            splashColor: Colors.transparent,
            highlightColor: Colors.white.withValues(alpha: 0.03),
          ),
        ),
      ),
      Positioned(
        left: 28,
        right: 28,
        bottom: 42,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              // 平衡断行根治孤字：14 字标题两行各约 7 字，
              // 再配合降一档字号（24/21/19），不再单字收尾。
              _balancedHeroTitle(drama.title),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: drama.title.length > 22
                    ? 19
                    : drama.title.length > 16
                    ? 21
                    : drama.title.length > 11
                    ? 24
                    : 29,
                height: 1.18,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.3,
                color: Colors.white,
                shadows: const [
                  Shadow(color: Color(0x99000000), blurRadius: 18),
                ],
              ),
            ),
            if (_meta.isNotEmpty) ...[
              const SizedBox(height: 7),
              Text(
                _meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                  color: Colors.white,
                  shadows: [Shadow(color: Color(0x80000000), blurRadius: 12)],
                ),
              ),
            ],
            if (drama.description.isNotEmpty) ...[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  drama.description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.45,
                    color: Colors.white.withValues(alpha: 0.92),
                    shadows: const [
                      Shadow(color: Color(0x80000000), blurRadius: 12),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ],
  );

  /// 题材 · 集数（参考图「年代 · 130 集」）；评分命中时附在题材后。
  String get _meta => [
    if (drama.category.isNotEmpty)
      drama.category
    else if (drama.tags.isNotEmpty)
      drama.tags.first,
    if (tmdbScore case final score?)
      'TMDB $score'
    else if (drama.score.isNotEmpty)
      '★ ${drama.score}',
    if (drama.episodes > 0) tr('{0} 集', [drama.episodes]),
  ].join('  ·  ');
}

class _RailHeader extends StatelessWidget {
  const _RailHeader({
    required this.title,
    required this.inset,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.onTitleTap,
    this.television = false,
  });
  final String title;
  final double inset;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;

  /// 分类板块：标题带 > 箭头，点标题进发现页对应分类。
  final VoidCallback? onTitleTap;
  final bool television;

  @override
  Widget build(BuildContext context) {
    final titleText = Text(
      title,
      style: TextStyle(
        fontSize: television ? V3.fontRailTitleTv : V3.fontRailTitle,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.3,
        color: V3.textPrimary,
      ),
    );
    return Padding(
      padding: EdgeInsets.only(right: inset),
      child: Row(
        children: [
          if (onTitleTap != null)
            V3Pressable(
              onTap: onTitleTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    titleText,
                    const SizedBox(width: 2),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: television ? 26 : 20,
                      color: V3.textTertiary,
                    ),
                  ],
                ),
              ),
            )
          else
            titleText,
          const Spacer(),
          if (onAction != null && actionLabel != null)
            V3Pressable(
              onTap: onAction,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      actionLabel!,
                      style: television
                          ? const TextStyle(
                              fontSize: 14,
                              color: V3.textTertiary,
                            )
                          : V3.caption(context),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      actionIcon ?? Icons.chevron_right_rounded,
                      size: television ? 19 : 16,
                      color: V3.textTertiary,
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

/// 热门剧空态：标题照常（可点进分类），下方一行说明+重试，
/// 加载中转小圈。板块不消失，用户知道是没内容/加载失败。
class _EmptyRail extends StatelessWidget {
  const _EmptyRail({
    required this.title,
    required this.inset,
    required this.loading,
    required this.error,
    required this.onRetry,
    this.onTitleTap,
    this.television = false,
  });
  final String title;
  final double inset;
  final bool loading;
  final String error;
  final VoidCallback onRetry;
  final VoidCallback? onTitleTap;
  final bool television;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _RailHeader(
        title: title,
        inset: inset,
        onTitleTap: onTitleTap,
        television: television,
      ),
      Padding(
        padding: EdgeInsets.only(right: inset, top: 10),
        child: Row(
          children: [
            if (loading) ...[
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Text(
                loading
                    ? tr('正在加载热门剧…')
                    : error.isNotEmpty
                    ? tr('热门剧加载失败，点重试再试一次')
                    : tr('这个站源暂时没有热门剧，换个站源或稍后再试'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: television ? 16 : 14,
                  color: V3.textTertiary,
                ),
              ),
            ),
            if (!loading)
              V3Pressable(
                onTap: onRetry,
                focusRadius: 999,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: V3.circleButton,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: V3.glassCardBorder),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    child: Text(
                      tr('重试'),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ],
  );
}

/// 海报横滑带；卡片点击进详情。
/// 电视端 [landscape] 时改 16:9 横版卡，其余形态保持竖版海报卡。
class _Rail extends StatefulWidget {
  const _Rail({
    required this.title,
    required this.items,
    required this.width,
    required this.inset,
    required this.onOpen,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.onTitleTap,
    this.scoreOf,
    this.landscape = false,
    this.onCardFocus,
  });
  final String title;
  final List<Drama> items;
  final double width;
  final double inset;
  final void Function(Drama drama) onOpen;
  final void Function(Drama drama)? onCardFocus;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;
  final VoidCallback? onTitleTap;

  /// TMDB 评分徽章来源（按片名匹配趋势，命中才显示）。
  final String? Function(Drama drama)? scoreOf;
  final bool landscape;

  @override
  State<_Rail> createState() => _RailState();
}

class _RailState extends State<_Rail> {
  late final _scroll = ScrollController(
    initialScrollOffset: TvFocusMemory.offsetOf(widget.title),
  );

  @override
  void initState() {
    super.initState();
    _scroll.addListener(
      () => TvFocusMemory.recordOffset(widget.title, _scroll.offset),
    );
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.title;
    final items = widget.items;
    final width = widget.width;
    final inset = widget.inset;
    final landscape = widget.landscape;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _RailHeader(
          title: title,
          inset: inset,
          actionLabel: widget.actionLabel,
          actionIcon: widget.actionIcon,
          onAction: widget.onAction,
          onTitleTap: widget.onTitleTap,
          television: landscape,
        ),
        const SizedBox(height: V3.railGap),
        SizedBox(
          height: landscape ? width * 9 / 16 : width * 1.5 + 66,
          child: ListView.separated(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            // 电视焦点放大与光晕不被横滑视口裁掉。
            clipBehavior: landscape ? Clip.none : Clip.hardEdge,
            padding: EdgeInsets.only(right: inset),
            itemCount: items.length,
            separatorBuilder: (_, _) =>
                SizedBox(width: landscape ? V3.cardGapTv : V3.cardGap),
            itemBuilder: (context, i) => landscape
                ? _LandscapeCard(
                    drama: items[i],
                    width: width,
                    tmdbScore: widget.scoreOf?.call(items[i]),
                    onTap: () => widget.onOpen(items[i]),
                    focusNode: TvFocusMemory.nodeFor(title, items[i].id),
                    onFocusChanged: (focused) {
                      if (focused) widget.onCardFocus?.call(items[i]);
                    },
                  )
                : _PosterCard(
                    drama: items[i],
                    width: width,
                    tmdbScore: widget.scoreOf?.call(items[i]),
                    onTap: () => widget.onOpen(items[i]),
                  ),
          ),
        ),
      ],
    );
  }
}

/// 继续观看横滑带（全端）：数据来自 store.history，点击按进度续播，
/// 卡片带进度条与「看到第N集」。电视横版卡，其余竖版海报卡。
class _ContinueRail extends StatefulWidget {
  const _ContinueRail({
    required this.entries,
    required this.width,
    required this.inset,
    required this.onOpen,
    this.onTitleTap,
    this.landscape = false,
    this.onCardFocus,
  });
  final List<WatchEntry> entries;
  final VoidCallback? onTitleTap;
  final double width;
  final double inset;
  final void Function(WatchEntry entry) onOpen;
  final bool landscape;
  final void Function(Drama drama)? onCardFocus;

  @override
  State<_ContinueRail> createState() => _ContinueRailState();
}

class _ContinueRailState extends State<_ContinueRail> {
  late final _scroll = ScrollController(
    initialScrollOffset: TvFocusMemory.offsetOf(tr('继续观看')),
  );

  @override
  void initState() {
    super.initState();
    _scroll.addListener(
      () => TvFocusMemory.recordOffset(tr('继续观看'), _scroll.offset),
    );
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    final width = widget.width;
    final inset = widget.inset;
    final landscape = widget.landscape;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _RailHeader(
          title: tr('继续观看'),
          inset: inset,
          onTitleTap: widget.onTitleTap,
          television: landscape,
        ),
        const SizedBox(height: V3.railGap),
        SizedBox(
          height: landscape ? width * 9 / 16 : width * 1.5 + 66,
          child: ListView.separated(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            clipBehavior: landscape ? Clip.none : Clip.hardEdge,
            padding: EdgeInsets.only(right: inset),
            itemCount: entries.length,
            separatorBuilder: (_, _) =>
                SizedBox(width: landscape ? V3.cardGapTv : V3.cardGap),
            itemBuilder: (context, i) {
              final entry = entries[i];
              final total = entry.drama.episodes;
              final progress = total > 0
                  ? entry.episode / total
                  : entry.duration > 0
                  ? entry.position / entry.duration
                  : 0.0;
              final subtitle =
                  total > 0 && entry.episode >= total && entry.finished
                  ? tr('已看完')
                  : total > 0
                  ? tr('看到第 {0} 集 · 共 {1} 集', [entry.episode, total])
                  : tr('看到第 {0} 集', [entry.episode]);
              return landscape
                  ? _LandscapeCard(
                      drama: entry.drama,
                      width: width,
                      subtitle: subtitle,
                      progress: progress.clamp(0.0, 1.0),
                      onTap: () => widget.onOpen(entry),
                      focusNode: TvFocusMemory.nodeFor(
                        tr('继续观看'),
                        entry.drama.id,
                      ),
                      onFocusChanged: (focused) {
                        if (focused) widget.onCardFocus?.call(entry.drama);
                      },
                    )
                  : _PosterCard(
                      drama: entry.drama,
                      width: width,
                      subtitle: subtitle,
                      progress: progress.clamp(0.0, 1.0),
                      onTap: () => widget.onOpen(entry),
                    );
            },
          ),
        ),
      ],
    );
  }
}

/// 电视端 16:9 横版卡：封面铺满，标题与副信息压在底部渐变上；
/// 继续观看时另带播放角标与底部进度条。
class _LandscapeCard extends StatelessWidget {
  const _LandscapeCard({
    required this.drama,
    required this.width,
    required this.onTap,
    this.subtitle,
    this.progress,
    this.focusNode,
    this.onFocusChanged,
    this.tmdbScore,
  });
  final Drama drama;
  final double width;
  final VoidCallback onTap;
  final String? subtitle;
  final double? progress;
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChanged;

  /// TMDB 评分徽章（命中趋势才有，优先于站源评分显示）。
  final String? tmdbScore;

  String get _sub {
    if (subtitle case final subtitle?) return subtitle;
    if (drama.description.isNotEmpty) return drama.description;
    return [
      if (drama.category.isNotEmpty) drama.category,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) => V3Pressable(
    onTap: onTap,
    focusRadius: V3.radiusPoster,
    focusNode: focusNode,
    onFocusChanged: onFocusChanged,
    child: SizedBox(
      width: width,
      height: width * 9 / 16,
      child: SquircleClip(
        radius: V3.radiusPoster,
        child: Stack(
          fit: StackFit.expand,
          children: [
            DramaCover(
              drama: drama,
              radius: V3.radiusPoster,
              details: false,
              exploreBlur: true,
              decodeWidth: 640,
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0xD917120F)],
                  stops: [0.38, 1],
                ),
              ),
            ),
            if (progress != null)
              Positioned(
                right: 10,
                top: 10,
                child: V3Glass(
                  radius: 999,
                  color: V3.circleButton,
                  blur: 0,
                  child: const Padding(
                    padding: EdgeInsets.all(7),
                    child: Icon(
                      Icons.play_arrow_rounded,
                      size: 18,
                      color: Colors.white,
                    ),
                  ),
                ),
              )
            else if (tmdbScore != null || drama.score.isNotEmpty)
              Positioned(
                right: 10,
                top: 10,
                child: V3Glass(
                  radius: 999,
                  color: V3.circleButton,
                  blur: 0,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (tmdbScore == null) ...[
                          const Icon(
                            Icons.star_rounded,
                            size: 13,
                            color: V3.rating,
                          ),
                          const SizedBox(width: 3),
                        ],
                        Text(
                          tmdbScore != null ? 'TMDB $tmdbScore' : drama.score,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Positioned(
              left: 14,
              right: 14,
              bottom: progress != null ? 14 : 12,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    drama.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 18,
                      height: 1.2,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                      shadows: [
                        Shadow(color: Color(0x80000000), blurRadius: 10),
                      ],
                    ),
                  ),
                  if (_sub.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      _sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.white.withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (progress case final progress?)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 4,
                  color: Colors.white,
                  backgroundColor: Colors.white.withValues(alpha: 0.24),
                  stopIndicatorColor: Colors.transparent,
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

class _PosterCard extends StatelessWidget {
  const _PosterCard({
    required this.drama,
    required this.width,
    required this.onTap,
    this.subtitle,
    this.progress,
    this.tmdbScore,
  });
  final Drama drama;
  final double width;
  final VoidCallback onTap;
  final String? subtitle;
  final double? progress;

  /// TMDB 评分徽章（命中趋势才有，优先于站源评分显示）。
  final String? tmdbScore;

  String get _sub {
    if (subtitle case final subtitle?) return subtitle;
    final meta = [
      if (drama.category.isNotEmpty) drama.category,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
    ].join(' · ');
    return meta.isNotEmpty ? meta : drama.description;
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    // 整卡可点（含标题/副标题），此前只有封面能点，点字没反应。
    child: V3Pressable(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: width,
            height: width * 1.5,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: 0,
                  top: 0,
                  width: width,
                  height: width * 1.5,
                  child: DramaCover(
                    drama: drama,
                    radius: V3.radiusPoster,
                    details: false,
                    exploreBlur: true,
                  ),
                ),
                if (progress != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 3.5,
                      color: Colors.white,
                      backgroundColor: Colors.white.withValues(alpha: 0.24),
                      stopIndicatorColor: Colors.transparent,
                    ),
                  ),
                if (tmdbScore != null || drama.score.isNotEmpty)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: V3Glass(
                      radius: 999,
                      color: V3.circleButton,
                      blur: 0,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (tmdbScore == null) ...[
                              const Icon(
                                Icons.star_rounded,
                                size: 12,
                                color: V3.rating,
                              ),
                              const SizedBox(width: 3),
                            ],
                            Text(
                              tmdbScore != null
                                  ? 'TMDB $tmdbScore'
                                  : drama.score,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: V3.coverCaptionGap),
          Padding(
            padding: EdgeInsets.zero,
            child: Text(
              drama.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: V3.fontCardTitle,
                fontWeight: FontWeight.w600,
                height: V3.cardTitleLineHeight,
                color: V3.textPrimary,
              ),
            ),
          ),
          if (_sub.isNotEmpty) ...[
            const SizedBox(height: V3.cardTitleSubGap),
            Padding(
              padding: EdgeInsets.zero,
              child: Text(
                _sub,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: V3.fontCardSub,
                  height: V3.cardSubLineHeight,
                  color: V3.textTertiary,
                ),
              ),
            ),
          ],
        ],
      ),
    ),
  );
}

class _GradientPill extends StatelessWidget {
  const _GradientPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.height = V3.buttonHeight,
    this.fontSize = V3.fontButton,
    this.iconSize = 20,
    this.autofocus = false,
    this.onFocusChanged,
    this.focusRadius = 18,
    this.revealOnly = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final double height;
  final double fontSize;
  final double iconSize;
  final bool autofocus;
  final ValueChanged<bool>? onFocusChanged;
  final double focusRadius;
  final bool revealOnly;

  @override
  Widget build(BuildContext context) => V3Pressable(
    onTap: onTap,
    focusRadius: focusRadius,
    autofocus: autofocus,
    onFocusChanged: onFocusChanged,
    revealOnly: revealOnly,
    child: DecoratedBox(
      decoration: const ShapeDecoration(
        color: V3.pillWhite,
        shape: SquircleBorder(radius: V3.radiusButton),
      ),
      child: SizedBox(
        height: height,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: V3.buttonPaddingH),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: iconSize, color: V3.onPillWhite),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w700,
                  color: V3.onPillWhite,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 电视 Hero 次按钮：玻璃胶囊（加入收藏）。
class _GlassPill extends StatelessWidget {
  const _GlassPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.onFocusChanged,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final ValueChanged<bool>? onFocusChanged;

  @override
  Widget build(BuildContext context) => V3Pressable(
    onTap: onTap,
    focusRadius: V3.radiusButton,
    onFocusChanged: onFocusChanged,
    revealOnly: true,
    child: V3Glass(
      radius: V3.radiusButton,
      color: V3.circleButton,
      borderColor: V3.glassCardBorder,
      blur: 0,
      child: SizedBox(
        height: V3.buttonHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: V3.buttonPaddingH),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 19, color: Colors.white),
              const SizedBox(width: 7),
              Text(
                label,
                style: const TextStyle(
                  fontSize: V3.fontButton,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
