import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app_language.dart';
import '../../content_translation.dart';
import '../../core_bridge.dart';
import '../../drama_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../theme/motion.dart';
import '../widgets/app_switch.dart';
import '../widgets/category_tabs.dart';
import '../widgets/choice_panel.dart';
import '../widgets/drama_grid.dart';
import '../widgets/follow_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/search_field.dart';
import '../widgets/status_view.dart';
import '../widgets/page_header.dart';
import 'global_search.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.store,
    required this.source,
    this.query = '',
  });
  final LocalStore store;
  final SourceSite source;
  final String query;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final _controller = TextEditingController(text: widget.query);
  final _focus = FocusNode();
  late final _translationListenable = Listenable.merge([
    contentTranslation.active,
    contentTranslation.revision,
  ]);
  late final List<CatalogCategory> _categories =
      widget.source.searchCategories.isEmpty
      ? const []
      : [CatalogCategory.all, ...widget.source.searchCategories];
  late AppRepository _repository;
  late SourceCatalog _catalog;
  DramaFeed? _results;
  // 搜索结果缓存：同词/同分类再搜直接显示，不重新等加载。
  final _resultCache = <String, DramaFeed>{};
  String _submitted = '';
  String _category = CatalogCategory.all.id;
  List<String> _suggestions = const [];
  Timer? _debounce;
  int _suggestion = 0;
  final _shownSuggestions = <Object>{};
  bool _ready = false;

  /// 全局搜索开关：打开后一次查全部短剧站源，状态持久化，默认关。
  bool _globalSearch = false;
  List<Drama> _globalResults = const [];
  int _globalDone = 0;
  int _globalTotal = 0;
  int _globalFailed = 0;
  bool _globalSearching = false;
  int _globalGeneration = 0;
  // 全局搜索批次合并上屏：多源几乎同时返回时合并 setState，
  // 避免整页结果网格连环重建；首批立即上屏，最终结果立即上屏。
  Timer? _globalFlush;
  (List<Drama>, int, int)? _globalPending;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    _catalog = SourceCatalog(_repository, widget.source);
    unawaited(
      SharedPreferences.getInstance().then((prefs) {
        final saved = prefs.getBool('search.global') ?? false;
        if (mounted && saved != _globalSearch) {
          setState(() => _globalSearch = saved);
          if (saved && _submitted.isNotEmpty) _runGlobalSearch(_submitted);
        }
      }),
    );
    if (widget.query.trim().isNotEmpty) _submit(widget.query);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _globalFlush?.cancel();
    _globalGeneration++;
    _suggestion++;
    unawaited(_repository.cancelSuggestions());
    for (final feed in _resultCache.values) {
      feed.dispose();
    }
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _forget(String query) {
    unawaited(HapticFeedback.selectionClick());
    unawaited(widget.store.forgetSearch(query).catchError((Object _) {}));
  }

  void _loadResults(String query, String category) {
    final key = '$query\u0000$category';
    final cached = _resultCache[key];
    if (cached != null) {
      _results = cached;
      if (cached.items.isEmpty && !cached.loading) {
        unawaited(cached.reload());
      }
      return;
    }
    final results = _results =
        DramaFeed(
          load: (page, _) =>
              _catalog.search(query, page: page, category: category),
        )..addListener(() {
          if (mounted) setState(() {});
        });
    _resultCache[key] = results;
    unawaited(results.reload());
  }

  void _submit(String text) {
    final query = text.trim();
    if (query.isEmpty) return;
    _controller.text = query;
    _focus.unfocus();
    _debounce?.cancel();
    _suggestion++;
    unawaited(
      widget.store
          .rememberSearch(query, source: widget.source.id)
          .catchError((Object _) {}),
    );
    if (_globalSearch) {
      _runGlobalSearch(query);
    } else {
      _loadResults(query, _category);
    }
    setState(() {
      _submitted = query;
      _suggestions = const [];
    });
  }

  void _toggleGlobalSearch(bool value) {
    setState(() => _globalSearch = value);
    unawaited(
      SharedPreferences.getInstance().then(
        (prefs) => prefs.setBool('search.global', value),
      ),
    );
    if (_submitted.isEmpty) return;
    if (value) {
      _runGlobalSearch(_submitted);
    } else {
      _globalGeneration++;
      _globalSearching = false;
      _loadResults(_submitted, _category);
      setState(() {});
    }
  }

  /// 全局搜索：并发查全部可用站源（各站源请求走 Go 核心按源分流，
  /// 遵守节点代理模块勾选），结果陆续上屏，新搜索取消旧搜索。
  void _runGlobalSearch(String query) {
    _globalFlush?.cancel();
    _globalFlush = null;
    _globalPending = null;
    final generation = ++_globalGeneration;
    final sources = SourceSite.values;
    setState(() {
      _globalResults = const [];
      _globalDone = 0;
      _globalTotal = sources.length;
      _globalFailed = 0;
      _globalSearching = true;
    });
    unawaited(() async {
      final outcome = await runGlobalSearch(
        sources: sources,
        query: query,
        search: (source) async {
          final page = await SourceCatalog(_repository, source).search(query);
          return page.items;
        },
        isCancelled: () => generation != _globalGeneration || !mounted,
        onBatch: (results, done, total) {
          if (!mounted || generation != _globalGeneration) return;
          if (_globalDone == 0) {
            setState(() {
              _globalResults = results;
              _globalDone = done;
              _globalTotal = total;
            });
            return;
          }
          _globalPending = (results, done, total);
          _globalFlush ??= Timer(const Duration(milliseconds: 150), () {
            _globalFlush = null;
            final pending = _globalPending;
            _globalPending = null;
            if (!mounted ||
                generation != _globalGeneration ||
                pending == null) {
              return;
            }
            setState(() {
              _globalResults = pending.$1;
              _globalDone = pending.$2;
              _globalTotal = pending.$3;
            });
          });
        },
      );
      _globalFlush?.cancel();
      _globalFlush = null;
      _globalPending = null;
      if (!mounted || generation != _globalGeneration) return;
      setState(() {
        _globalResults = outcome.results;
        _globalFailed = outcome.failedSources;
        _globalSearching = false;
      });
    }());
  }

  Widget _globalSearchBar(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 2),
      child: Row(
        children: [
          Icon(
            Icons.travel_explore_rounded,
            size: 20,
            color: _globalSearch
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('全局搜索'),
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (_globalSearch && _submitted.isNotEmpty)
            Text(
              _globalSearching
                  ? tr('已查 {0}/{1} 源', [_globalDone, _globalTotal])
                  : tr('共 {0} 条', [_globalResults.length]),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          AppSwitch(value: _globalSearch, onChanged: _toggleGlobalSearch),
        ],
      ),
    );
  }

  void _selectCategory(String id) {
    if (id == _category) return;
    _category = id;
    if (_submitted.isNotEmpty) {
      _loadResults(_submitted, id);
    }
    setState(() {});
  }

  String _categoryName(CatalogCategory tab) =>
      tab.id == CatalogCategory.all.id ? tr(tab.name) : tab.name;

  String _categoryLabel(CatalogCategory tab) {
    final name = _categoryName(tab);
    final english = contentTranslation.active.value
        ? contentTranslation.lookup(name)
        : null;
    return english == null ? name : '$name · $english';
  }

  Future<void> _pickCategory(BuildContext anchor) async {
    final value = await showChoicePanel<String>(
      context: anchor,
      title: tr('全部分类'),
      options: [
        for (final tab in _categories)
          ChoiceOption(
            tab.id,
            _categoryName(tab),
            translate: contentTranslation.active.value
                ? _categoryName(tab)
                : null,
          ),
      ],
      selected: _category,
      grid: ChoiceGrid.categories,
    );
    if (value != null) _selectCategory(value);
  }

  Widget? _categoryTabs(BuildContext context) {
    if (_categories.isEmpty) return null;
    final form = AppScope.formFactorOf(context);
    final inset = switch (form) {
      FormFactor.phone => 0.0,
      FormFactor.pad || FormFactor.window => 24.0,
      FormFactor.television => televisionInset,
    };
    return ListenableBuilder(
      listenable: _translationListenable,
      builder: (context, _) => Padding(
        padding: EdgeInsets.symmetric(horizontal: inset),
        child: CategoryTabs<String>(
          options: [
            for (final tab in _categories)
              ChoiceOption(tab.id, _categoryLabel(tab)),
          ],
          selected: _category,
          onSelected: _selectCategory,
          onShowAll: _pickCategory,
        ),
      ),
    );
  }

  void _changed(String text) {
    _debounce?.cancel();
    final query = text.trim();
    final generation = ++_suggestion;
    if (!widget.source.searchSuggestions || query.isEmpty) {
      setState(() => _suggestions = const []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      try {
        final items = await _repository.suggestions(widget.source.id, query);
        if (mounted && generation == _suggestion) {
          setState(() => _suggestions = items);
        }
      } catch (_) {}
    });
  }

  void _open(Drama drama) => openDramaDetail(context, widget.store, drama);

  @override
  Widget build(BuildContext context) {
    final field = SearchField(
      hint: _globalSearch
          ? tr('全局搜索全部站源')
          : tr('在 {0} 中搜索', [widget.source.name]),
      controller: _controller,
      focusNode: _focus,
      autofocus: widget.query.isEmpty,
      onChanged: _changed,
      onSubmitted: _submit,
      letterKeyboard: widget.store.televisionKeyboard,
      matches: widget.source.searchSuggestions
          ? (query) => _repository.suggestions(widget.source.id, query)
          : null,
    );
    final tabs = _categoryTabs(context);
    if (AppScope.of(context).television) {
      return Scaffold(
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                televisionInset,
                27,
                televisionInset,
                0,
              ),
              child: field,
            ),
            _globalSearchBar(context),
            if (tabs != null && !_globalSearch) ...[
              const SizedBox(height: 8),
              tabs,
            ],
            Expanded(child: FadeSwitcher(child: _body(context))),
          ],
        ),
      );
    }
    return Scaffold(
      appBar: GlassAppBar(
        titleSpacing: 0,
        title: Padding(padding: const EdgeInsets.only(right: 16), child: field),
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            _globalSearchBar(context),
            if (tabs != null && !_globalSearch) tabs,
            Expanded(child: FadeSwitcher(child: _body(context))),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final television = AppScope.of(context).television;
    if (_suggestions.isNotEmpty && _controller.text.trim() != _submitted) {
      return ListView(
        dragStartBehavior: AppScope.dragStartOf(context),
        key: const ValueKey('suggest'),
        padding: television
            ? const EdgeInsets.fromLTRB(televisionInset, 8, televisionInset, 27)
            : const EdgeInsets.symmetric(vertical: 8),
        children: [
          for (final (index, item) in _suggestions.indexed)
            EnterOnce(
              key: ValueKey(index),
              id: item,
              played: _shownSuggestions,
              index: index,
              child: TileFocus(
                builder: (focusNode) => ListTile(
                  focusNode: focusNode,
                  leading: const Icon(Icons.search_rounded),
                  title: Text(item),
                  onTap: () => _submit(item),
                ),
              ),
            ),
        ],
      );
    }
    if (_globalSearch && _submitted.isNotEmpty) {
      return _globalBody(context);
    }
    final results = _results;
    if (results == null) {
      return KeyedSubtree(
        key: const ValueKey('recent'),
        child: _recent(context),
      );
    }
    if (results.items.isEmpty) {
      if (results.loading) {
        return StatusView.loading(key: ValueKey('loading'), title: tr('正在搜索'));
      }
      if (results.error.isNotEmpty) {
        return StatusView(
          key: const ValueKey('error'),
          title: tr('搜索失败'),
          message: results.error,
          icon: Icons.cloud_off_rounded,
          action: tr('重试'),
          onAction: () => results.reload(),
        );
      }
      return StatusView(
        key: const ValueKey('empty'),
        title: tr('没有找到「{0}」', [_submitted]),
        message: tr('换个关键词试试'),
        icon: Icons.search_off_rounded,
      );
    }
    final inset = television
        ? televisionInset
        : AppScope.formFactorOf(context) == FormFactor.phone
        ? 16.0
        : 24.0;
    return ListenableBuilder(
      key: ValueKey(('results', _submitted, _category)),
      listenable: widget.store,
      builder: (context, _) => AutoLoadMore(
        feed: results,
        child: CustomScrollView(
          scrollCacheExtent: const ScrollCacheExtent.pixels(1000),
          dragStartBehavior: AppScope.dragStartOf(context),
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                inset,
                television ? 16 : 8,
                inset,
                0,
              ),
              sliver: DramaSliverGrid(
                moduleKey: widget.source.id,
                items: results.items,
                watchedOf: (drama) => widget.store.watched(drama.id) != null,
                autofocus: television,
                onOpen: _open,
                onMore: (tile, drama) => quickFollow(tile, widget.store, drama),
              ),
            ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                inset,
                8,
                inset,
                television ? 27 : 16,
              ),
              sliver: SliverToBoxAdapter(child: FeedFooter(feed: results)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _globalBody(BuildContext context) {
    final television = AppScope.of(context).television;
    if (_globalResults.isEmpty) {
      if (_globalSearching) {
        return StatusView.loading(
          key: const ValueKey('global-loading'),
          title: tr('正在全局搜索（已查 {0}/{1} 源）', [_globalDone, _globalTotal]),
        );
      }
      return StatusView(
        key: const ValueKey('global-empty'),
        title: tr('没有找到「{0}」', [_submitted]),
        message: _globalFailed > 0
            ? tr('{0} 个站源搜索失败，换个关键词或稍后再试', [_globalFailed])
            : tr('换个关键词试试'),
        icon: Icons.search_off_rounded,
      );
    }
    final inset = television
        ? televisionInset
        : AppScope.formFactorOf(context) == FormFactor.phone
        ? 16.0
        : 24.0;
    return ListenableBuilder(
      key: ValueKey(('global-results', _submitted)),
      listenable: widget.store,
      builder: (context, _) => CustomScrollView(
        scrollCacheExtent: const ScrollCacheExtent.pixels(1000),
        dragStartBehavior: AppScope.dragStartOf(context),
        slivers: [
          if (_globalSearching || _globalFailed > 0)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, 4, inset, 0),
              sliver: SliverToBoxAdapter(
                child: Text(
                  _globalSearching
                      ? tr('已查 {0}/{1} 源，结果陆续更新…', [_globalDone, _globalTotal])
                      : tr('{0} 个站源搜索失败，其余结果如下', [_globalFailed]),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          SliverPadding(
            padding: EdgeInsets.fromLTRB(inset, television ? 16 : 8, inset, 16),
            sliver: DramaSliverGrid(
              moduleKey: widget.source.id,
              items: _globalResults,
              watchedOf: (drama) => widget.store.watched(drama.id) != null,
              subtitleOf: (drama) => SourceSite.byId(drama.source).name,
              autofocus: television,
              onOpen: _open,
              onMore: (tile, drama) => quickFollow(tile, widget.store, drama),
            ),
          ),
        ],
      ),
    );
  }

  Widget _recent(BuildContext context) => ListenableBuilder(
    listenable: widget.store,
    builder: (context, _) {
      final recent = widget.store.recentSearches;
      return FadeSwitcher(child: _recentContent(context, recent));
    },
  );

  Widget _recentContent(BuildContext context, List<String> recent) {
    if (recent.isEmpty) {
      return StatusView(
        key: const ValueKey('empty'),
        title: tr('在 {0} 中搜索', [widget.source.name]),
        message: tr('输入剧名或关键词'),
        icon: Icons.search_rounded,
      );
    }
    final theme = Theme.of(context);
    return ListView(
      dragStartBehavior: AppScope.dragStartOf(context),
      key: const ValueKey('recent'),
      padding: AppScope.of(context).television
          ? const EdgeInsets.fromLTRB(televisionInset, 8, televisionInset, 27)
          : const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                tr('最近搜索'),
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            FocusRing(
              radius: 999,
              child: TextButton(
                onPressed: () => widget.store.clearRecentSearches().catchError(
                  (Object _) {},
                ),
                child: Text(tr('清空')),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        AnimatedSize(
          duration: Motion.of(context, Motion.medium),
          curve: Motion.enter,
          alignment: Alignment.topLeft,
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final query in recent)
                FocusRing(
                  radius: 8,
                  child: GestureDetector(
                    onLongPress: () => _forget(query),
                    onSecondaryTap: () => _forget(query),
                    child: ActionChip(
                      avatar: const Icon(Icons.history_rounded, size: 16),
                      label: Text(query),
                      onPressed: () => _submit(query),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
