import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'drama_feed.dart';
import 'local_store.dart';
import 'models.dart';
import 'ranking_models.dart';
import 'source_catalog.dart';

const recommendTab = CatalogCategory('app:recommend', '推荐');

CatalogCategory rankingTab(RankingBoard board) =>
    CatalogCategory('app:rank:${board.id}', board.name);

class _ExploreSignal extends ChangeNotifier {
  void emit() => notifyListeners();
}

class ExploreFeed extends ChangeNotifier {
  static ExploreFeed? _shared;
  static ExploreFeed shared(AppRepository repository, LocalStore store) {
    final existing = _shared;
    if (existing != null && identical(existing.store, store)) {
      return existing;
    }
    return _shared = ExploreFeed(repository, store);
  }

  ExploreFeed(this.repository, this.store) {
    store.addListener(_storeChanged);
    repository.catalogUpdates.addListener(_metadataChanged);
    _open();
    _storeSignature = _captureStoreSignature();
  }
  final AppRepository repository;
  final LocalStore store;
  final _structure = _ExploreSignal();
  SourceCatalog? _catalog;
  CatalogCategory _tab = CatalogCategory.all;
  DramaFeed? _feed;
  final _feeds = <String, DramaFeed>{};
  final _filterSelection = <String, Map<String, String>>{};
  final _rankings = <String, Map<String, int>>{};
  Object? _storeSignature;
  List<CatalogCategory>? _tabsCache;
  int _tabsRevision = -1;
  String? _resumeSource;
  String? _resumeTab;
  int _resumeRevision = -1;
  WatchEntry? _resumeEntry;
  bool _disposed = false;

  Listenable get structure => _structure;
  SourceSite? get source => _catalog?.source;
  DramaFeed? get feed => _feed;
  CatalogCategory get tab => _tab;
  bool get recommending => _tab.id == recommendTab.id;

  Object _captureStoreSignature() {
    final currentSource = store.source;
    final banner = store.exploreBanner;
    WatchEntry? resume;
    if (banner && currentSource.isNotEmpty) {
      for (final entry in store.history) {
        if (entry.drama.source == currentSource) {
          resume = entry;
          break;
        }
      }
    }
    return (
      currentSource,
      banner,
      store.libraryRevision,
      resume?.drama.id,
      resume?.episode,
      resume?.finished,
      resume?.drama.episodes,
      resume?.drama.title,
      resume?.drama.cover,
      SourceSite.values,
    );
  }

  List<CatalogCategory> get tabs {
    final catalog = _catalog;
    if (catalog == null) return const [];
    final cached = _tabsCache;
    if (cached != null && _tabsRevision == catalog.revision) return cached;
    final [all, ...genres] = catalog.categories;
    _tabsRevision = catalog.revision;
    return _tabsCache = [
      if (catalog.recommends) recommendTab,
      all,
      for (final board in catalog.boards) rankingTab(board),
      ...genres,
    ];
  }

  int? rankOf(Drama drama) => rankIn(_tab, drama);
  WatchEntry? get resume => resumeIn(_tab);
  Drama? get featured => featuredIn(_tab);
  List<Drama> get featureds => featuredsIn(_tab);
  List<Drama> get items => itemsIn(_tab);

  /// 「今日推荐」轮播位最多几张大海报。
  static const featuredCount = 5;

  Map<String, String> filterSelectionOf(CatalogCategory tab) =>
      _filterSelection[tab.id] ?? const {};

  /// 筛选选择编码进分类 id 透传 Go/shim（基础分类~f~base64url(JSON)）。
  String _feedKey(CatalogCategory tab) {
    final selection = _filterSelection[tab.id];
    if (selection == null || selection.isEmpty) return tab.id;
    final encoded = base64Url
        .encode(utf8.encode(jsonEncode(selection)))
        .replaceAll('=', '');
    return '${tab.id}~f~$encoded';
  }

  void selectFilter(CatalogCategory tab, String key, String value) {
    final selection = {...?_filterSelection[tab.id]};
    if (value.isEmpty) {
      selection.remove(key);
    } else {
      selection[key] = value;
    }
    if (selection.isEmpty) {
      _filterSelection.remove(tab.id);
    } else {
      _filterSelection[tab.id] = selection;
    }
    if (tab.id == _tab.id) {
      final feedKey = _feedKey(tab);
      final feed = _feed = _feeds[feedKey] ?? _create(tab);
      if (feed.items.isEmpty && !feed.loading) unawaited(feed.reload());
    }
    _notify(structural: true);
  }

  DramaFeed feedOf(CatalogCategory tab) =>
      _feeds[_feedKey(tab)] ?? _create(tab);

  int? rankIn(CatalogCategory tab, Drama drama) => _rankings[tab.id]?[drama.id];

  WatchEntry? resumeIn(CatalogCategory tab) {
    if (!store.exploreBanner) return null;
    final source = this.source;
    if (source == null || tab.id != tabs.first.id) return null;
    final revision = store.libraryRevision;
    if (_resumeSource == source.id &&
        _resumeTab == tab.id &&
        _resumeRevision == revision) {
      return _resumeEntry;
    }
    _resumeSource = source.id;
    _resumeTab = tab.id;
    _resumeRevision = revision;
    return _resumeEntry = store.history
        .where((entry) => entry.drama.source == source.id)
        .firstOrNull;
  }

  Drama? featuredIn(CatalogCategory tab) => featuredsIn(tab).firstOrNull;

  /// 推荐首页顶部轮播的大海报（最多 [featuredCount] 张），继续观看位优先。
  List<Drama> featuredsIn(CatalogCategory tab) {
    if (!store.exploreBanner ||
        tab.id != recommendTab.id ||
        resumeIn(tab) != null) {
      return const [];
    }
    final items = _feeds[_feedKey(tab)]?.items ?? const <Drama>[];
    return items.take(featuredCount).toList();
  }

  List<Drama> itemsIn(CatalogCategory tab) {
    final items = _feeds[_feedKey(tab)]?.items ?? const <Drama>[];
    final featured = featuredsIn(tab).length;
    return featured == 0 ? items : items.skip(featured).toList();
  }

  void select(String id) {
    if (id == _tab.id) return;
    final tab = tabs.where((tab) => tab.id == id).firstOrNull;
    if (tab != null) _select(tab);
  }

  Future<void> refresh() async {
    final catalog = _catalog;
    if (catalog == null) return;
    unawaited(_loadCategories(catalog, force: true));
    await _feed?.reload(force: true);
  }

  void _open() {
    final id = store.source;
    if (id == _catalog?.source.id) return;
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelRecommendations());
    _dropFeeds();
    _tabsCache = null;
    _tabsRevision = -1;
    _resumeSource = null;
    _resumeTab = null;
    _resumeRevision = -1;
    _resumeEntry = null;
    if (id.isEmpty) {
      _catalog = null;
      return;
    }
    final catalog = _catalog = SourceCatalog(repository, SourceSite.byId(id));
    _select(catalog.recommends ? recommendTab : CatalogCategory.all);
    unawaited(_loadCategories(catalog));
  }

  Future<void> _loadCategories(
    SourceCatalog catalog, {
    bool force = false,
  }) async {
    try {
      await catalog.loadCategories(force: force);
    } catch (_) {}
    if (_disposed || catalog != _catalog) return;
    _tabsCache = null;
    _prefetch();
    _notify(structural: true);
  }

  void _select(CatalogCategory tab) {
    if (recommending) unawaited(repository.cancelRecommendations());
    _tab = tab;
    final kept = _feeds[_feedKey(tab)];
    final feed = _feed = kept ?? _create(tab);
    if (feed.items.isEmpty && !feed.loading) unawaited(feed.reload());
    _prefetch();
    _notify(structural: true);
  }

  DramaFeed _create(CatalogCategory tab) {
    final catalog = _catalog!;
    final board = catalog.boards
        .where((board) => rankingTab(board).id == tab.id)
        .firstOrNull;
    final ranks = _rankings[tab.id] = <String, int>{};
    final feedKey = _feedKey(tab);
    final feed = _feeds[feedKey] = tab.id == recommendTab.id
        ? DramaFeed(
            cumulative: true,
            load: (page, force) =>
                _saved(catalog.recommendations(more: page > 1, force: force)),
          )
        : board != null
        ? DramaFeed(
            load: (page, force) =>
                _saved(_ranking(catalog, board, ranks, page, force)),
          )
        : DramaFeed(
            cached: () => catalog.cached(
              CatalogCategory(feedKey, tab.name, local: tab.local),
            ),
            load: (page, force) => _saved(
              catalog.fetch(
                CatalogCategory(feedKey, tab.name, local: tab.local),
                page: page,
                lane: _lane(tab),
                force: force,
              ),
            ),
          );
    unawaited(feed.reload());
    feed.addListener(() => _feedChanged(feed));
    return feed;
  }

  String _lane(CatalogCategory tab) {
    if (tab.id == _tab.id) return '';
    final tabs = this.tabs;
    final index = tabs.indexWhere((item) => item.id == tab.id);
    final current = tabs.indexWhere((item) => item.id == _tab.id);
    return index < current ? 'behind' : 'ahead';
  }

  void _feedChanged(DramaFeed changed) {
    if (identical(changed, _feed)) _prefetch();
    _notify();
  }

  void _prefetch() {
    final feed = _feed;
    if (feed == null ||
        feed.loading ||
        feed.loadingMore ||
        feed.items.isEmpty ||
        feed.error.isNotEmpty) {
      return;
    }
    final tabs = this.tabs;
    final index = tabs.indexWhere((tab) => tab.id == _tab.id);
    if (index < 0) return;
    for (final neighbor in [index - 1, index + 1]) {
      if (neighbor < 0 || neighbor >= tabs.length) continue;
      final tab = tabs[neighbor];
      if (_feeds.containsKey(_feedKey(tab))) continue;
      _create(tab);
    }
  }

  Future<CatalogPage> _ranking(
    SourceCatalog catalog,
    RankingBoard board,
    Map<String, int> ranks,
    int page,
    bool force,
  ) async {
    final result = await catalog.ranking(board, page: page, force: force);
    for (final item in result.items) {
      ranks[item.drama.id] = item.rank;
    }
    return CatalogPage(
      [for (final item in result.items) item.drama],
      hasMore: result.hasMore,
      warning: result.warning,
      page: result.page,
    );
  }

  Future<CatalogPage> _saved(Future<CatalogPage> request) async {
    final page = await request;
    unawaited(store.refreshDramas(page.items).catchError((Object _) {}));
    return page;
  }

  void _storeChanged() {
    final beforeSource = _catalog?.source.id;
    _open();
    final nextSignature = _captureStoreSignature();
    if (_catalog?.source.id != beforeSource ||
        nextSignature != _storeSignature) {
      _storeSignature = nextSignature;
      _notify(structural: true);
    }
  }

  void _metadataChanged() {
    final drama = repository.catalogUpdates.latest;
    if (drama == null || drama.source != source?.id) return;
    _catalog?.remember([drama]);
    for (final feed in _feeds.values) {
      feed.update(drama);
    }
    unawaited(store.refreshDrama(drama).catchError((Object _) {}));
  }

  void _dropFeeds() {
    for (final feed in _feeds.values) {
      feed.dispose();
    }
    _feeds.clear();
    _filterSelection.clear();
    _rankings.clear();
    _feed = null;
  }

  void _notify({bool structural = false}) {
    if (_disposed) return;
    notifyListeners();
    if (structural) _structure.emit();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_storeChanged);
    repository.catalogUpdates.removeListener(_metadataChanged);
    _dropFeeds();
    _structure.dispose();
    unawaited(repository.cancelCatalog());
    unawaited(repository.cancelRecommendations());
    super.dispose();
  }
}
