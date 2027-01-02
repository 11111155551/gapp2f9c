import 'package:flutter/foundation.dart';

import 'models.dart';

typedef PageLoader = Future<CatalogPage> Function(int page, bool force);

class DramaFeed extends ChangeNotifier {
  DramaFeed({required this.load, this.cached, this.cumulative = false});
  final PageLoader load;
  final Future<CatalogPage> Function()? cached;
  final bool cumulative;

  List<Drama> _items = const [];
  bool _loading = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  String _error = '';
  bool _refreshError = false;
  int _next = 1;
  int _generation = 0;
  bool _disposed = false;

  List<Drama> get items => _items;
  bool get loading => _loading;
  bool get loadingMore => _loadingMore;
  bool get hasMore => _hasMore;
  String get error => _error;

  /// 错误来自下拉刷新（旧内容还在）：重试应重新刷新，
  /// 且滚动加载更多不受影响。
  bool get errorIsRefresh => _refreshError;
  bool get canLoadMore =>
      _hasMore &&
      !_loading &&
      !_loadingMore &&
      (_error.isEmpty || _refreshError);

  Future<void> reload({bool force = false}) async {
    final generation = ++_generation;
    _loading = true;
    _loadingMore = false;
    _error = '';
    _refreshError = false;
    _notify();
    if (!force && cached != null) {
      try {
        final page = await cached!();
        if (generation != _generation) return;
        if (page.items.isNotEmpty) {
          _accept(page, more: false, requested: page.page);
          if (page.fresh && page.warning.isEmpty) {
            _loading = false;
            _notify();
            return;
          }
          _notify();
        }
      } catch (_) {}
    }
    // force 且已有内容 = 下拉刷新：只拉第一页，
    // 回来后与已加载内容合并，不清空、不丢分页。
    await _fetch(
      generation,
      page: 1,
      force: force,
      more: false,
      refresh: force && _items.isNotEmpty,
    );
  }

  Future<void> loadMore() async {
    if (_loading || _loadingMore || !_hasMore) return;
    final generation = ++_generation;
    _loadingMore = true;
    _error = '';
    _refreshError = false;
    _notify();
    await _fetch(generation, page: _next, force: false, more: true);
  }

  void update(Drama drama) {
    if (!_items.any((item) => item.id == drama.id)) return;
    _items = [
      for (final item in _items) item.id == drama.id ? item.merge(drama) : item,
    ];
    _notify();
  }

  Future<void> _fetch(
    int generation, {
    required int page,
    required bool force,
    required bool more,
    bool refresh = false,
  }) async {
    try {
      final result = await load(page, force);
      if (generation != _generation) return;
      _accept(result, more: more, requested: page, refresh: refresh);
    } catch (error) {
      if (generation != _generation) return;
      // 刷新失败保留旧内容，只提示；_next/_hasMore 不动，
      // 已加载分页和滚动位置都不受影响。
      _error = error.toString();
      _refreshError = refresh;
    }
    _loading = _loadingMore = false;
    _notify();
  }

  void _accept(
    CatalogPage page, {
    required bool more,
    required int requested,
    bool refresh = false,
  }) {
    final failed = page.warning.isNotEmpty;
    if (refresh && _items.isNotEmpty) {
      // 下拉刷新合并：新第一页在前（新内容插入、已有条目
      // 更新元数据且保留旧封面地址走缓存），已加载的后续
      // 分页原样保留在后面，不重排、不闪烁、不重下封面。
      final oldById = {for (final item in _items) item.id: item};
      final freshIds = {for (final item in page.items) item.id};
      _items = [
        for (final item in page.items) oldById[item.id]?.merge(item) ?? item,
        for (final item in _items)
          if (!freshIds.contains(item.id)) item,
      ];
      // 分页进度不回退：下次加载更多接着已加载的页往后拉，
      // 不重复拉已加载页。
      if (!failed && page.page + 1 > _next) _next = page.page + 1;
      _hasMore = _hasMore || page.hasMore || failed;
      _error = page.warning;
      _refreshError = failed;
      return;
    }
    if (cumulative || !more) {
      _items = page.items;
    } else {
      final known = {for (final item in _items) item.id};
      _items = [
        ..._items,
        for (final item in page.items)
          if (known.add(item.id)) item,
      ];
    }
    _next = failed ? requested : page.page + 1;
    _hasMore = page.hasMore || failed;
    _error = page.warning;
    _refreshError = false;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}
