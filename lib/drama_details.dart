import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'follow_state.dart';
import 'scroll_activity.dart';
import 'local_store.dart';
import 'models.dart';

const episodeGroupSize = 30;

class _DetailCacheEntry {
  _DetailCacheEntry(
    this.drama,
    this.episodes,
    this.warning,
    this.seasons,
    this.seasonsKnown,
    this.at,
  );
  Drama drama;
  List<Episode> episodes;
  String warning;
  List<DramaSeason> seasons;
  bool seasonsKnown;
  DateTime at;
}

class DramaDetails extends ChangeNotifier {
  DramaDetails(this.repository, this.store, Drama drama)
    : _drama = repository.catalogUpdates.current(drama),
      _epoch = store.profileEpoch {
    store.addListener(_onStoreChanged);
    // 同一部剧再次点进：先用内存缓存直接显示选集，不转圈；
    // 缓存新鲜（10 分钟内）连请求都不发，过期则后台刷新不灰按钮。
    final seeded = allowed && _seedFromCache();
    if (allowed && !seeded) {
      // 内存未命中：先读落盘缓存，命中立即出选集/起播，
      // 网络刷新照常在后台跑（load 内 SWR）。
      unawaited(
        _ensureDiskLoaded(store).then((_) {
          if (_disposed || _episodes.isNotEmpty || !allowed) return;
          if (_seedFromCache()) {
            _loading = false;
            _notify();
          }
        }),
      );
    }
    load(fromCache: seeded);
  }

  /// 详情内存缓存：详情+选集+系列，10 分钟时效，最多 24 部。
  static final _cache = <String, _DetailCacheEntry>{};

  @visibleForTesting
  static void clearCacheForTesting() => _cache.clear();
  static const _cacheTtl = Duration(minutes: 10);
  // 落盘缓存：进程被杀/划掉后台后内存缓存全失，点继续观看要
  // 等完整详情往返。详情+选集落盘（每用户一份、最多 24 部、
  // 7 天内可先行渲染），点进去立即用缓存出选集并起播，后台
  // 刷新无感替换（stale-while-revalidate）。
  static const _diskTtl = Duration(days: 7);
  static String? _diskLoadedFor;
  static Future<void>? _diskLoading;
  static Timer? _diskWriteTimer;

  static String _diskName(LocalStore store) =>
      'users/${store.profile.id}/detail-cache.json';

  static Future<void> _ensureDiskLoaded(LocalStore store) {
    final name = _diskName(store);
    if (_diskLoadedFor == name) return Future.value();
    return _diskLoading ??= () async {
      try {
        final raw = await store.files.read(name);
        if (raw is Map) {
          final now = DateTime.now();
          for (final value in raw.values) {
            if (value is! Map) continue;
            try {
              final map = Map<String, dynamic>.from(value);
              final at = DateTime.fromMillisecondsSinceEpoch(
                (map['at'] as num?)?.toInt() ?? 0,
              );
              if (now.difference(at) > _diskTtl) continue;
              final detail = DramaDetail.fromJson(map);
              if (detail.episodes.isEmpty) continue;
              final seasons = <DramaSeason>[
                for (final row in map['seasons'] as List? ?? const [])
                  if (row is Map)
                    DramaSeason.fromJson(Map<String, dynamic>.from(row)),
              ];
              _cache.putIfAbsent(
                detail.drama.id,
                () => _DetailCacheEntry(
                  detail.drama,
                  detail.episodes,
                  detail.warning,
                  seasons,
                  seasons.isNotEmpty,
                  at,
                ),
              );
            } catch (_) {
              // 单条坏缓存跳过，不影响其余。
            }
          }
          while (_cache.length > 24) {
            _cache.remove(_cache.keys.first);
          }
        }
      } catch (_) {
        // 落盘缓存读失败静默：走正常网络详情。
      } finally {
        _diskLoadedFor = name;
        _diskLoading = null;
      }
    }();
  }

  static void _scheduleDiskWrite(LocalStore store) {
    _diskWriteTimer?.cancel();
    _diskWriteTimer = Timer(const Duration(seconds: 2), () {
      unawaited(() async {
        try {
          final payload = <String, dynamic>{};
          for (final entry in _cache.values) {
            if (entry.episodes.isEmpty) continue;
            payload[entry.drama.id] = {
              'drama': entry.drama.toJson(),
              'chapters': [for (final e in entry.episodes) e.raw],
              'warning': entry.warning,
              'seasons': [
                for (final season in entry.seasons)
                  {'number': season.number, 'drama': season.drama.toJson()},
              ],
              'at': entry.at.millisecondsSinceEpoch,
            };
          }
          // 先验证可编码（模块 raw 理论上是 JSON，防万一）。
          jsonEncode(payload);
          await store.files.write(_diskName(store), payload);
        } catch (_) {
          // 写失败静默：内存缓存仍在。
        }
      }());
    });
  }

  // 红果等模块内部系列预算 25 秒，app 只等 6 秒会把慢网络下
  // 的系列请求误杀，骨架一直空白；桥接等 35 秒，这里等 40 秒。
  static const _seasonsTimeout = Duration(seconds: 40);
  // 详情单次等待上限：桥接层 40 秒超时太长，用户盯着转圈以为
  // 卡死。15 秒未回就放弃本次、自动重试一次（新 isolate+新
  // 连接，绕开进程内僵死连接/脚本运行时卡住——「划掉后台重进
  // 能好」的那类问题）；两次都超时才报错并给重试按钮。
  static const _detailTimeout = Duration(seconds: 15);
  static const _supplementTimeout = Duration(seconds: 4);

  bool _seedFromCache() {
    final entry = _cache[_drama.id];
    if (entry == null || entry.episodes.isEmpty) return false;
    _drama = _drama.merge(entry.drama);
    _episodes = entry.episodes;
    _warning = entry.warning;
    if (entry.seasonsKnown) {
      _seasons = entry.seasons;
      _seasonsLoaded = true;
    }
    _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
    return true;
  }

  void _saveCache() {
    if (_episodes.isEmpty) return;
    _cache.remove(_drama.id);
    _cache[_drama.id] = _DetailCacheEntry(
      _drama,
      _episodes,
      _warning,
      _seasons,
      _seasonsLoaded,
      DateTime.now(),
    );
    while (_cache.length > 24) {
      _cache.remove(_cache.keys.first);
    }
    _scheduleDiskWrite(store);
  }

  static final _prefetching = <String>{};
  static final _prefetchQueue = <(AppRepository, LocalStore, Drama)>[];
  static var _prefetchActive = 0;

  /// 主页可见卡片后台预取详情（并发 2 + FIFO 队列、缓存新鲜
  /// 跳过）：点进详情直接完整显示。继续观看大卡片排队首。
  /// [viaProxy] 为真表示该模块当前走订阅代理：按「不播放不耗
  /// 订阅流量」规则跳过预取，只靠落盘缓存+点击后并行。
  static void prefetch(
    AppRepository repository,
    LocalStore store,
    Drama drama, {
    bool viaProxy = false,
    bool priority = false,
  }) {
    if (viaProxy) return;
    final entry = _cache[drama.id];
    if (entry != null &&
        entry.episodes.isNotEmpty &&
        DateTime.now().difference(entry.at) < _cacheTtl) {
      return;
    }
    if (!_prefetching.add(drama.id)) return;
    if (priority) {
      _prefetchQueue.insert(0, (repository, store, drama));
    } else {
      _prefetchQueue.add((repository, store, drama));
    }
    _pumpPrefetch();
  }

  static void _pumpPrefetch() {
    // 滚动中不开新预取（已在跑的不打断），停下自动续泵，
    // 不与可见封面抢带宽。点进详情的正常请求不受影响。
    if (ScrollPauseGate.isScrolling) {
      ScrollPauseGate.runWhenIdle(_pumpPrefetch, _pumpPrefetch);
      return;
    }
    while (_prefetchActive < 2 && _prefetchQueue.isNotEmpty) {
      final (repository, store, drama) = _prefetchQueue.removeAt(0);
      _prefetchActive++;
      unawaited(() async {
        try {
          await _ensureDiskLoaded(store);
          final entry = _cache[drama.id];
          if (entry != null &&
              entry.episodes.isNotEmpty &&
              DateTime.now().difference(entry.at) < _cacheTtl) {
            return;
          }
          final detail = await repository.detail(drama);
          if (detail.episodes.isEmpty) return;
          _cache.remove(drama.id);
          _cache[drama.id] = _DetailCacheEntry(
            drama.merge(detail.drama),
            detail.episodes,
            detail.warning,
            entry?.seasons ?? const [],
            entry?.seasonsKnown ?? false,
            DateTime.now(),
          );
          while (_cache.length > 24) {
            _cache.remove(_cache.keys.first);
          }
          _scheduleDiskWrite(store);
        } catch (_) {
          // 预取失败静默：点进详情时正常请求+重试。
        } finally {
          _prefetchActive--;
          _prefetching.remove(drama.id);
          _pumpPrefetch();
        }
      }());
    }
  }

  final AppRepository repository;
  final LocalStore store;
  final int _epoch;
  Drama _drama;
  List<Episode> _episodes = const [];
  List<DramaSeason> _seasons = const [];
  String _warning = '';
  String? _error;
  String _errorCode = '';
  bool _loading = false;
  bool _seasonsLoaded = false;
  bool _seasonsPending = false;
  int _group = 0;
  int _generation = 0;
  bool _disposed = false;

  Drama get drama => _drama;
  List<Episode> get episodes => _episodes;
  List<DramaSeason> get seasons => _seasons;
  String get warning => _warning;
  String? get error => _error;
  String get errorCode => _errorCode;
  bool get loading => _loading;
  bool get seasonsPending => _seasonsPending;
  bool get allowed =>
      store.profileEpoch == _epoch && store.allowsSource(_drama.source);
  WatchEntry? get watch => allowed ? store.watched(_drama.id) : null;
  int get resumeIndex => resumeEpisodeIndex(_episodes, watch);
  int? get currentIndex {
    final number = watch?.episode;
    final index = _episodes.indexWhere((episode) => episode.number == number);
    return index < 0 ? null : index;
  }

  int get groupCount => (_episodes.length / episodeGroupSize).ceil();
  int get group => _group;
  List<Episode> get groupEpisodes => episodesIn(_group);

  List<Episode> episodesIn(int group) =>
      _episodes.skip(group * episodeGroupSize).take(episodeGroupSize).toList();

  String groupLabel(int group) {
    final start = group * episodeGroupSize;
    final end = (start + episodeGroupSize).clamp(0, _episodes.length) - 1;
    return '${_episodes[start].number}-${_episodes[end].number}';
  }

  void selectGroup(int group) {
    if (group == _group || group < 0 || group >= groupCount) return;
    _group = group;
    _notify();
  }

  /// 详情+选集一回来立即显示、按钮立即变亮，不等系列多季/补充
  /// 元数据（2.0.85 三路等齐会让慢接口拖住整个详情）。
  /// 系列/补充后到时填入预留高度区域，不顶动选集和按钮；
  /// 两者各有超时，超时放弃本次填充，不拖详情、不报错。
  /// 已有选集时刷新保留旧内容且不进 loading 态，底部按钮不灰不跳；
  /// 切季传 [blockPlayback] 保留旧选集占位但禁用播放。
  Future<void> load({
    bool blockPlayback = false,
    bool fromCache = false,
    bool refreshSeasons = false,
  }) async {
    if (!allowed) return;
    if (fromCache) {
      final entry = _cache[_drama.id];
      if (entry != null && DateTime.now().difference(entry.at) < _cacheTtl) {
        _seedFollowSeasons();
        // 构造后监听者才挂上：微任务里补发通知，否则新鲜缓存
        // +autoplay 永不起播、幕布转满 8 秒（2.2.7 遗留 bug）。
        scheduleMicrotask(_notify);
        // 不直接返回：缓存先行显示，后台照常刷新详情集数和
        // 系列多季。之前新鲜缓存直接返回，集数 10 分钟不更新、
        // 系列没加载时骨架永远空白。
      }
    }
    final generation = ++_generation;
    // SWR：已有缓存选集（内存/落盘）立即通知出选集并允许起播，
    // 不等网络刷新回来；刷新成功无感替换，失败保留缓存。
    _loading = _episodes.isEmpty || blockPlayback;
    _error = null;
    _errorCode = '';
    _notify();
    final needSeasons =
        refreshSeasons ||
        !_seasons.any((season) => season.drama.id == _drama.id);
    if (needSeasons) {
      _seasonsLoaded = false;
      _seasonsPending = true;
    }
    // 系列/补充元数据等详情回来再发：三路并发会抢占核心的
    // HTTP 并发名额（默认 3）和模块脚本实例，详情本身被
    // 排队拖慢（继续观看转圈久的成因之一）。详情优先。
    DramaDetail? detail;
    Object? failure;
    try {
      detail = await _detailWithRetry();
    } catch (error) {
      failure = error;
    }
    if (!_current(generation)) return;
    if (detail != null) {
      _drama = repository.catalogUpdates.current(_drama).merge(detail.drama);
      _episodes = detail.episodes;
      _warning = detail.warning;
      _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
      _saveCache();
    } else if (failure != null && _episodes.isEmpty) {
      _error = failure is AppFailure ? failure.message : failure.toString();
      _errorCode = failure is AppFailure ? failure.code : '';
    }
    _loading = false;
    _notify();
    // 系列详情回来立即发：延后会让骨架空白好几秒，用户以为
    // 坏了；补充元数据延后 1 秒，避开 resolve 起播段抢名额。
    if (needSeasons) unawaited(_loadSeasons(generation));
    unawaited(
      Future<void>.delayed(const Duration(seconds: 1), () {
        if (!_current(generation)) return;
        unawaited(_loadSupplement(generation));
      }),
    );
    repository.catalogUpdates.publish(_drama, retryCover: true);
    if (detail != null) {
      unawaited(store.refreshDrama(_drama).catchError((Object _) {}));
    }
  }

  Future<DramaDetail> _detailWithRetry() async {
    try {
      return await repository.detail(_drama).timeout(_detailTimeout);
    } on TimeoutException {
      // 第一次超时：旧请求可能堵在僵死连接/卡住的脚本运行时里，
      // 不等它，直接发新请求（新 worker isolate）。旧请求回来
      // 也无人接收，不影响状态。
      return repository.detail(_drama).timeout(_detailTimeout);
    }
  }

  Future<void> _loadSeasons(int generation, {bool retry = true}) async {
    List<DramaSeason>? seasons;
    try {
      seasons = await repository.seasons(_drama).timeout(_seasonsTimeout);
    } catch (_) {
      seasons = null;
    }
    if (!_current(generation)) return;
    // 请求失败自动重试一次：模块系列接口偶发超时不该让
    // 系列多季一直空白到下次进详情。空结果是模块明确答复，
    // 不重试，单季剧不白等。
    if (retry && seasons == null) {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!_current(generation)) return;
      return _loadSeasons(generation, retry: false);
    }
    _seasonsPending = false;
    if (seasons != null) {
      _seasons = seasons;
      _seasonsLoaded = true;
      _saveCache();
      _seedFollowSeasons();
    }
    _notify();
  }

  Future<void> _loadSupplement(int generation) async {
    Drama? supplement;
    try {
      supplement = await repository
          .supplementMetadata(_drama)
          .timeout(_supplementTimeout);
    } catch (_) {
      supplement = null;
    }
    if (!_current(generation) || supplement == null) return;
    _drama = _drama.merge(supplement);
    _saveCache();
    _notify();
    repository.catalogUpdates.publish(_drama, retryCover: true);
  }

  void _seedFollowSeasons() {
    if (!_seasonsLoaded || !allowed) return;
    if (_seasons.isEmpty) {
      if (!SourceSite.byId(_drama.source).seasons ||
          !store.isFavorite(_drama.id)) {
        return;
      }
      final state = store.following(_drama.id);
      if (state == null ||
          (state.seasonsSeeded &&
              state.seasonsCataloged &&
              state.seriesCatalog.isEmpty)) {
        return;
      }
      unawaited(
        store
            .observeFollowSeasons(_drama.id, const [], baseline: true)
            .catchError((Object _) {}),
      );
      return;
    }
    final catalog = catalogFromDramaSeasons(_seasons);
    final targets = <String, List<DramaSeason>>{};
    for (final season in _seasons) {
      final id = season.drama.id;
      if (!store.isFavorite(id)) continue;
      final state = store.following(id);
      if (state == null) continue;
      if (!state.seasonsSeeded ||
          !state.seasonsCataloged ||
          !sameSeriesCatalog(state.seriesCatalog, catalog)) {
        targets[id] = _seasons;
      }
    }
    if (targets.isEmpty) return;
    unawaited(
      store
          .observeFollowSeasonsBatch(targets, baseline: true)
          .catchError((Object _) {}),
    );
  }

  void _onStoreChanged() {
    _seedFollowSeasons();
    _notify();
  }

  Future<void> selectSeason(DramaSeason season) async {
    if (!allowed || season.drama.id == _drama.id) return;
    _drama = repository.catalogUpdates.current(season.drama);
    _warning = '';
    _group = 0;
    // 切到的季若在缓存里直接换上选集不转圈；否则不清空旧选集：
    // 保留占位防布局跳动，禁用播放防播错季，新详情回来立即换上。
    final seeded = _seedFromCache();
    await load(blockPlayback: !seeded, fromCache: seeded);
  }

  bool _current(int generation) =>
      !_disposed && generation == _generation && allowed;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_onStoreChanged);
    super.dispose();
  }
}
