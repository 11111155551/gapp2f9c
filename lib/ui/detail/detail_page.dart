import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../background_playback.dart';
import '../../drama_details.dart';
import '../../follow_notifications.dart';
import '../../local_profiles.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../reserve/reservation_book.dart';
import '../app_scope.dart';
import '../../module_auth.dart';
import '../settings/login_verify_view.dart';
import '../search/search_page.dart';
import '../theme/app_skin.dart';
import '../downloads/download_picker_page.dart';
import '../player/docked_playback_bar.dart';
import '../player/mini_player.dart' show playerVisible;
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../player/player_video.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_backdrop.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/pill_button.dart';
import '../widgets/play_line_chips.dart';
import '../widgets/follow_button.dart';
import '../theme/motion.dart';
import '../widgets/motion/motion_widgets.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/source_switch_sheet.dart';
import '../widgets/status_view.dart';
import '../v3/squircle.dart';
import '../v3/v3_tokens.dart';
import '../widgets/translated_text.dart';
import 'season_strip.dart';
import 'television_detail.dart';

class _Metrics {
  const _Metrics({
    required this.cover,
    required this.coverRadius,
    required this.title,
    required this.meta,
    required this.tag,
    required this.note,
    required this.body,
    required this.bodyHeight,
    required this.button,
    required this.buttonText,
    required this.buttonIcon,
    required this.section,
    required this.summary,
    required this.chip,
    required this.chipRadius,
    required this.chipText,
    required this.chipPadding,
    required this.cell,
    required this.cellRadius,
    required this.cellText,
    required this.cellGap,
    this.columns = 0,
    this.cellWidth = 0,
    this.follow = 40,
  });
  final Size cover;
  final double coverRadius;
  final double title;
  final double meta;
  final double tag;
  final double note;
  final double body;
  final double bodyHeight;
  final double button;
  final double buttonText;
  final double buttonIcon;
  final double section;
  final double summary;
  final double chip;
  final double chipRadius;
  final double chipText;
  final double chipPadding;
  final double cell;
  final double cellRadius;
  final double cellText;
  final double cellGap;
  final int columns;
  final double cellWidth;
  final double follow;

  int columnsFor(double width) => columns > 0
      ? columns
      : math.max(4, ((width + cellGap) / (cellWidth + cellGap)).floor());
}

const _phone = _Metrics(
  cover: Size(120, 180),
  coverRadius: 12,
  title: 22,
  meta: 13,
  tag: 12,
  note: 12,
  body: 14,
  bodyHeight: 1.6,
  button: 46,
  buttonText: 15,
  buttonIcon: 20,
  section: 20,
  summary: 14,
  chip: 30,
  chipRadius: 999,
  chipText: 12,
  chipPadding: 13,
  cell: 48,
  cellRadius: 14,
  cellText: 15,
  cellGap: 8,
  columns: 6,
);

const _desktop = _Metrics(
  cover: Size(160, 240),
  coverRadius: 14,
  title: 28,
  meta: 14,
  tag: 12,
  note: 13,
  body: 14,
  bodyHeight: 1.7,
  button: 44,
  buttonText: 14,
  buttonIcon: 20,
  section: 20,
  summary: 13,
  chip: 30,
  chipRadius: 999,
  chipText: 12,
  chipPadding: 13,
  cell: 52,
  cellRadius: 12,
  cellText: 16,
  cellGap: 10,
  cellWidth: 72,
);

const _pad = _Metrics(
  cover: Size(150, 225),
  coverRadius: 14,
  title: 24,
  meta: 14,
  tag: 13,
  note: 13,
  body: 15,
  bodyHeight: 1.6,
  button: 48,
  buttonText: 15,
  buttonIcon: 20,
  section: 20,
  summary: 13,
  chip: 34,
  chipRadius: 999,
  chipText: 13,
  chipPadding: 14,
  cell: 56,
  cellRadius: 12,
  cellText: 17,
  cellGap: 12,
  cellWidth: 76,
  follow: 40,
);

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.store,
    required this.drama,
    this.autoplay = false,
    this.initialEpisode,
  });
  final LocalStore store;
  final Drama drama;
  final bool autoplay;

  /// autoplay 时直接播指定集（集号，从 1 开始）；为空按观看进度续播。
  final int? initialEpisode;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> with WidgetsBindingObserver {
  DramaDetails? _details;
  PlaybackHandle? _handle;
  bool _watching = false;
  var _currentEpisode = GlobalKey();
  String _keyedDrama = '';
  bool _expanded = false;
  final _played = <Object>{};
  final _groupKeys = <GlobalKey>[];
  PageController? _groupPager;
  String? _groupPagerDrama;
  int? _groupTarget;
  bool _groupDragging = false;
  final _groupScroll = ScrollController();
  final _televisionDetail = GlobalKey<TelevisionDetailState>();
  bool _entered = false;
  bool _preopenScheduled = false;
  bool _playWhenReady = false;
  Object? _exceedsKey;
  bool _exceedsCached = false;
  PlaybackHandle? _watched;

  /// 悬浮窗播放句柄：点集数/播放按钮弹窗播放，不跳播放页。
  PlaybackHandle? _float;
  Offset? _floatOffset;
  Timer? _floatTapTimer;

  /// 打开播放的同步闸：VIP 确认等 await 期间连点不能压两个播放页/
  /// 开两个会话。_watching 只在压页后才置位，挡不住 await 窗口。
  bool _opening = false;
  BackgroundPlaybackController? _backgroundPlayback;
  bool _television = false;
  bool _vipPromptOpen = false;
  bool _followBusy = false;

  /// VIP 确认按剧记忆（进程内）：同剧只问一次，重启应用后重新问。
  static final _vipConfirmed = <String>{};
  late final bool _direct =
      !AppScope.of(context).television &&
      widget.store.playbackPreferences.directPlay;
  late bool _autoplayPending = widget.autoplay || _direct;
  late bool _curtain = widget.autoplay || _direct;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 悬浮窗没有播放页的生命周期接管：切后台按后台播放设置
    // 暂停/续播，不能绕过设置一直出声。
    _float?.session.setForeground(playerVisible(state));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _backgroundPlayback = AppScope.of(context).backgroundPlayback;
    _television = AppScope.of(context).television;
    _details ??= DramaDetails(
      AppScope.of(context).repository,
      widget.store,
      widget.drama,
    )..addListener(_detailsChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _floatTapTimer?.cancel();
    final floating = _float;
    _float = null;
    floating?.session.removeListener(_floatChanged);
    if (floating != null) {
      final session = floating.session;
      final canDock =
          !_television &&
          session.keepPlayingOnExit &&
          session.usable &&
          !widget.store.locked &&
          !session.paused &&
          session.error == null &&
          _backgroundPlayback != null;
      if (canDock) {
        _backgroundPlayback!.dock(floating, deferNotify: true);
      } else {
        floating.dispose();
      }
    }
    _handle?.dispose();
    _details?.dispose();
    _groupPager?.dispose();
    _groupScroll.dispose();
    super.dispose();
  }

  bool get _v3 => widget.store.v3Ui;

  bool get _canDownload =>
      AppScope.of(context).repository.supportsDownloads &&
      widget.store.canDownload;

  bool get _ready => !_details!.loading && _details!.episodes.isNotEmpty;

  Future<void> _refresh() async {
    final details = _details!;
    await details.load();
    if (!mounted || details.error == null || details.episodes.isEmpty) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(details.error!)));
  }

  double _startAt(int index, {required bool resume}) {
    final watch = _details!.watch;
    return resume &&
            watch?.episode == _details!.episodes[index].number &&
            !watch!.finished
        ? watch.position
        : 0.0;
  }

  DramaDetail get _detail {
    final details = _details!;
    return DramaDetail(
      details.drama,
      details.episodes,
      warning: details.warning,
      seasons: details.seasons,
      playLines: details.playLines,
      lineId: details.lineId,
    );
  }

  PlaybackHandle _open(
    int index, {
    required double position,
    bool autoplay = true,
  }) => PlaybackHandle(
    repository: AppScope.of(context).repository,
    store: widget.store,
    detail: _detail,
    index: index,
    position: position,
    autoplay: autoplay,
    preopen: widget.store.playbackPreferences.preopens(
      television: AppScope.of(context).television,
    ),
    television: AppScope.of(context).television,
  );

  /// 取预开句柄前核对它绑的还是当前详情：下拉刷新后集数/
  /// 线路可能已变，旧句柄 start(index) 会按旧选集播错集
  /// （悬浮窗已有同款过期检查，预开句柄此前漏了）。
  PlaybackHandle? _takePreopen() {
    final handle = _handle;
    _handle = null;
    if (handle == null) return null;
    final details = _details!;
    final session = handle.session;
    if (session.detail.drama.id != details.drama.id ||
        session.detail.episodes.length != details.episodes.length ||
        session.detail.lineId != details.lineId ||
        // 集数相同但集号已变（刷新换了分集表）同样过期。
        session.detail.episodes.indexed.any(
          (entry) => entry.$2.number != details.episodes[entry.$1].number,
        )) {
      handle.dispose();
      return null;
    }
    return handle;
  }

  void _detailsChanged() {
    if (!mounted) return;
    final seasons = _details!.seasons;
    _handle?.session.syncSeasons(seasons);
    _watched?.session.syncSeasons(seasons);
    _float?.session.syncSeasons(seasons);
    _preopen();
    if (_playWhenReady && !_details!.loading) {
      _playWhenReady = false;
      _autoplayPending = false;
      if (_ready && _details!.allowed) {
        // TV 没有悬浮窗层，加载中点的播放意图仍走跳页，
        // 不能开一个看不见的悬浮会话。
        unawaited(
          _television || Platform.isIOS
              ? _play(_initialIndex, resume: widget.initialEpisode == null)
              : _playFloating(
                  _initialIndex,
                  resume: widget.initialEpisode == null,
                ),
        );
        return;
      }
    }
    unawaited(_autoplay());
  }

  int get _initialIndex {
    final target = widget.initialEpisode;
    if (target != null) {
      final index = _details!.episodes.indexWhere(
        (episode) => episode.number == target,
      );
      if (index >= 0) return index;
    }
    return _details!.resumeIndex;
  }

  Future<void> _autoplay() async {
    final details = _details!;
    if (!_autoplayPending || !mounted || details.loading) return;
    _autoplayPending = false;
    if (_ready && details.allowed) {
      if (_direct) await _awaitVideoSize();
      if (!mounted) return;
      // 入口统一：历史/继续播放/首页播放键等 autoplay 入口与手动
      // 点集数同落点——手机/宽屏进悬浮窗，TV 无悬浮层跳播放页，
      // directPlay 按设置跳页并退出详情。此前 autoplay 一律跳页，
      // 同一部剧从历史进和从详情点集数是两个播放面、两套返回层级。
      if (!_direct && !_television && !Platform.isIOS) {
        await _playFloating(
          _initialIndex,
          resume: widget.initialEpisode == null,
        );
        if (!mounted) return;
        if (_curtain) setState(() => _curtain = false);
        return;
      }
      final watched = await _play(
        _initialIndex,
        resume: widget.initialEpisode == null,
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (_direct && watched) {
        Navigator.pop(context);
        return;
      }
    }
    if (_curtain) {
      setState(() => _curtain = false);
    } else if (AppScope.of(context).television &&
        details.currentIndex == null) {
      _televisionDetail.currentState?.focusPlay();
    }
  }

  Future<void> _awaitVideoSize() async {
    final session = _handle?.session;
    if (session == null) return;
    final known = Completer<void>();
    void check() {
      if ((session.aspectKnown || session.audio || session.error != null) &&
          !known.isCompleted) {
        known.complete();
      }
    }

    session.addListener(check);
    check();
    try {
      await known.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    } finally {
      session.removeListener(check);
    }
  }

  void _liftCurtainAfter(Animation<double> entering) {
    void lift(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      entering.removeStatusListener(lift);
      if (!mounted || !_curtain) return;
      _entered = true;
      setState(() => _curtain = false);
    }

    entering.addStatusListener(lift);
    lift(entering.status);
  }

  void _preopen() {
    final details = _details!;
    if (_handle != null ||
        _float != null ||
        _watching ||
        !mounted ||
        !_ready ||
        !details.allowed ||
        // 已有停靠会话在播时不再预开第二个会话：单会话原则，
        // 点播放时由 _playFloating/_play 决定取停靠还是停掉它。
        (AppScope.of(context).backgroundPlayback?.active ?? false)) {
      return;
    }
    final routeAnimation = ModalRoute.of(context)?.animation;
    if (!_autoplayPending &&
        routeAnimation != null &&
        !routeAnimation.isCompleted) {
      if (_preopenScheduled) return;
      _preopenScheduled = true;
      void onStatus(AnimationStatus status) {
        if (status != AnimationStatus.completed) return;
        routeAnimation.removeStatusListener(onStatus);
        _preopenScheduled = false;
        if (mounted) _preopen();
      }

      routeAnimation.addStatusListener(onStatus);
      return;
    }
    final index = _initialIndex;
    _handle = _open(
      index,
      position: _startAt(index, resume: widget.initialEpisode == null),
      autoplay: false,
    );
  }

  Future<bool> _confirmVip(int index) async {
    final details = _details!;
    if (index < 0 || index >= details.episodes.length) return false;
    final episode = details.episodes[index];
    if (!episode.vip || !SourceSite.byId(details.drama.source).vipPrompt) {
      return true;
    }
    if (_vipConfirmed.contains(details.drama.id)) return true;
    if (_vipPromptOpen) return false;
    _vipPromptOpen = true;
    try {
      final confirmed =
          await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(tr('这是一集 VIP 内容')),
              content: Text(tr('站源可能只提供试看或限制播放。')),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(tr('取消')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(tr('尝试播放')),
                ),
              ],
            ),
          ) ==
          true;
      if (confirmed) _vipConfirmed.add(details.drama.id);
      return confirmed;
    } finally {
      _vipPromptOpen = false;
    }
  }

  /// 悬浮窗当前集在详情列表中的下标：详情高亮/播放按钮跟随
  /// 正在播的会话，不等历史记录落盘（切集后 30 秒内旧集高亮、
  /// 点「继续播放」把窗拽回旧集，就是这么乱的）。
  int? get _floatIndex {
    final session = _float?.session;
    final details = _details;
    if (session == null || details == null) return null;
    if (session.detail.drama.id != details.drama.id) return null;
    final index = session.index;
    if (index < 0 || index >= details.episodes.length) return null;
    if (index >= session.detail.episodes.length ||
        session.detail.episodes[index].number !=
            details.episodes[index].number) {
      return null;
    }
    return index;
  }

  int? _currentIndex(DramaDetails details) =>
      _floatIndex ?? details.currentIndex;

  /// 悬浮窗句柄统一出入口：监听会话变化刷新详情（集号/高亮），
  /// 会话内换季时详情跟随切季，窗不关、播不停。
  void _setFloat(PlaybackHandle? handle) {
    final previous = _float;
    if (identical(previous, handle)) return;
    previous?.session.removeListener(_floatChanged);
    _float = handle;
    handle?.session.addListener(_floatChanged);
  }

  int? _floatShownIndex;
  bool? _floatShownPaused;
  bool? _floatShownWide;

  void _floatChanged() {
    if (!mounted) return;
    // 会话通知很频繁（缓冲/进度），只在集号/暂停态/横竖变化时刷详情
    // （横竖决定悬浮窗尺寸，尺寸在外层算，不刷窗不变形）。
    final index = _floatIndex;
    final paused = _float?.session.paused;
    final session0 = _float?.session;
    final wide = session0 != null && session0.aspectKnown
        ? session0.aspectRatio >= 1
        : null;
    final seasonMismatch =
        _float != null &&
        _details != null &&
        _float!.session.detail.drama.id != _details!.drama.id;
    if (!seasonMismatch &&
        index == _floatShownIndex &&
        paused == _floatShownPaused &&
        wide == _floatShownWide) {
      return;
    }
    _floatShownIndex = index;
    _floatShownPaused = paused;
    _floatShownWide = wide;
    final session = _float?.session;
    final details = _details;
    if (session != null &&
        details != null &&
        session.detail.drama.id != details.drama.id) {
      final season = details.seasons
          .where((season) => season.drama.id == session.detail.drama.id)
          .firstOrNull;
      if (season != null) {
        // 只切详情浏览内容，不走 _selectSeason（那会关窗）。
        unawaited(details.selectSeason(season));
      }
    }
    setState(() {});
  }

  /// 点集数弹悬浮窗播放，不跳页；窗已开时直接在窗内换集，
  /// 点正在播的那一集只续播、不从头重播。
  /// 这是手机/宽屏详情唯一的播放落点；全屏从窗进、返回回窗。
  /// iOS 例外：不提供悬浮窗，点了直接进播放页（默认播放器）。
  Future<void> _playFloating(int index, {bool resume = false}) async {
    final details = _details!;
    if (_watching || _opening || !details.allowed) return;
    if (Platform.isIOS) {
      await _play(index, resume: resume);
      return;
    }
    _opening = true;
    try {
      if (!await _confirmVip(index)) return;
      if (!mounted ||
          _watching ||
          !details.allowed ||
          index < 0 ||
          index >= details.episodes.length) {
        return;
      }
      final episode = details.episodes[index];
      final position = _startAt(index, resume: resume);
      var existing = _float;
      if (existing != null &&
          (existing.session.detail.drama.id != details.drama.id ||
              existing.session.detail.episodes.length !=
                  details.episodes.length ||
              existing.session.detail.lineId != details.lineId)) {
        // 刷新后集数/线路已变：旧会话的选集对不上新列表，
        // start 越界会静默无-op，关掉按新列表重开。
        _closeFloating();
        existing = null;
      }
      if (existing != null) {
        // 新播放意图优先：停靠会话与悬浮窗不能同时出声。
        AppScope.of(context).backgroundPlayback?.stop();
        existing.session.syncSeasons(details.seasons);
        if (index == existing.session.index) {
          // 报错态点当前集要能重试：paused 在报错时可能为假，
          // 此前点了没任何反应，只能去窗内找重试钮。
          if (existing.session.error != null) {
            unawaited(existing.session.retry());
          } else if (existing.session.paused) {
            existing.session.setPlaying(true);
          }
        } else {
          existing.session.start(index, position: position);
        }
        details.selectGroup(index ~/ episodeGroupSize);
        return;
      }
      final background = AppScope.of(context).backgroundPlayback;
      final docked = background?.takeMatching(
        details.drama.id,
        episodeCount: details.episodes.length,
        index: index,
        episodeNumber: episode.number,
      );
      final PlaybackHandle handle;
      if (docked != null) {
        _handle?.dispose();
        _handle = null;
        handle = docked;
        handle.session.syncSeasons(details.seasons);
        if (index != handle.session.index || !resume) {
          handle.session.start(index, position: position);
        } else if (handle.session.error != null) {
          unawaited(handle.session.retry());
        } else if (handle.session.paused) {
          handle.session.setPlaying(true);
        }
      } else {
        background?.stop();
        handle = _takePreopen() ?? _open(index, position: position);
        handle.session.syncSeasons(details.seasons);
        handle.session.start(index, position: position);
      }
      handle.session.setDocked(false);
      handle.session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
      setState(() {
        _setFloat(handle);
        _floatOffset = null;
      });
      details.selectGroup(index ~/ episodeGroupSize);
    } finally {
      _opening = false;
    }
  }

  void _closeFloating() {
    _floatTapTimer?.cancel();
    _floatTapTimer = null;
    final floating = _float;
    if (floating == null) return;
    setState(() {
      _setFloat(null);
      _floatOffset = null;
    });
    floating.dispose();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _preopen();
    });
  }

  /// 悬浮窗点按：单击暂停/续播，双击进全屏（与小屏播放页一致）。
  /// 手动判双击而不用 onDoubleTap，避免顶/底栏按钮被双击手势拖慢；
  /// 顶/底栏区域的点按不参与双击判定，立即暂停/续播。
  void _floatTap(TapUpDetails details, double height) {
    final session = _float?.session;
    if (session == null) return;
    final y = details.localPosition.dy;
    if (y < 48 || y > height - 48) {
      _floatTapTimer?.cancel();
      _floatTapTimer = null;
      session.togglePlayback();
      return;
    }
    if (_floatTapTimer?.isActive ?? false) {
      _floatTapTimer!.cancel();
      _floatTapTimer = null;
      unawaited(_floatToFullscreen());
      return;
    }
    _floatTapTimer = Timer(const Duration(milliseconds: 300), () {
      _floatTapTimer = null;
      if (mounted) _float?.session.togglePlayback();
    });
  }

  /// 悬浮窗进全屏：同一句柄压播放页；返回时若播放页把句柄停靠了
  /// （退出继续播放），取回来继续在悬浮窗里播。
  Future<void> _floatToFullscreen() async {
    _floatTapTimer?.cancel();
    _floatTapTimer = null;
    final handle = _float;
    if (handle == null) return;
    final details = _details!;
    setState(() {
      _setFloat(null);
      _floatOffset = null;
    });
    _watching = true;
    _watched = handle;
    final route = MaterialPageRoute<void>(
      // 双击/点全屏一次直达横屏全屏，不先落竖屏小窗再手动切；
      // 退出时句柄交回本页，继续在悬浮窗里播（下方 takeMatching 取回）。
      builder: (_) => PlaybackPage(
        store: widget.store,
        handle: handle,
        startFullscreen: true,
        returnHandleOnExit: true,
      ),
    );
    await Navigator.of(context, rootNavigator: true).push(route);
    _watching = false;
    _watched = null;
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    await _syncDetailsToSession(handle);
    if (!mounted) return;
    final background = AppScope.of(context).backgroundPlayback;
    var docked = background?.takeMatching(
      details.drama.id,
      episodeCount: details.episodes.length,
      index: handle.session.index,
      episodeNumber: details.episodes.isEmpty
          ? null
          : details
                .episodes[handle.session.index.clamp(
                  0,
                  details.episodes.length - 1,
                )]
                .number,
    );
    // 全屏里换过线路/季时集数对不上 takeMatching，但停靠的就是
    // 刚退出的同一句柄：无条件取回悬浮窗，别让它停靠着、
    // 详情再预开第二个会话两边各播各的。
    docked ??= background?.take();
    if (docked != null) {
      docked.session.setDocked(false);
      docked.session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
      setState(() => _setFloat(docked));
      final index = _floatIndex;
      if (index != null) details.selectGroup(index ~/ episodeGroupSize);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _preopen();
      });
    }
  }

  Future<bool> _play(int index, {bool resume = false}) async {
    if (_watching || _opening) return false;
    _opening = true;
    try {
      return await _playGated(index, resume: resume);
    } finally {
      _opening = false;
    }
  }

  Future<bool> _playGated(int index, {bool resume = false}) async {
    final details = _details!;
    if (!await _confirmVip(index)) return false;
    if (!mounted ||
        _watching ||
        !details.allowed ||
        index < 0 ||
        index >= details.episodes.length) {
      return false;
    }
    final episode = details.episodes[index];
    // 跳页播放（自动播放/直达/TV）与悬浮窗不能同时占两个会话。
    _closeFloating();
    final position = _startAt(index, resume: resume);
    final background = AppScope.of(context).backgroundPlayback;
    final docked = background?.takeMatching(
      details.drama.id,
      episodeCount: details.episodes.length,
      index: index,
      episodeNumber: episode.number,
    );
    final PlaybackHandle handle;
    if (docked != null) {
      _handle?.dispose();
      _handle = null;
      handle = docked;
      handle.session.syncSeasons(details.seasons);
      if (index != handle.session.index || !resume) {
        handle.session.start(index, position: position);
      } else if (handle.session.error != null) {
        unawaited(handle.session.retry());
      } else if (handle.session.paused) {
        handle.session.setPlaying(true);
      }
    } else {
      background?.stop();
      handle = _takePreopen() ?? _open(index, position: position);
      handle.session.syncSeasons(details.seasons);
      handle.session.start(index, position: position);
    }
    _watching = true;
    _watched = handle;
    final route = MaterialPageRoute<void>(
      builder: (_) => PlaybackPage(store: widget.store, handle: handle),
    );
    final closed = Navigator.of(context, rootNavigator: true).push(route);
    if (_curtain && !_direct) _liftCurtainAfter(route.animation!);
    await closed;
    _watching = false;
    _watched = null;
    if (!mounted || _curtain || ModalRoute.of(context)?.isCurrent != true) {
      return true;
    }
    await _syncDetailsToSession(handle);
    if (!mounted) return true;
    if (AppScope.of(context).television) _focusWatched(details);
    // 返回详情后重新预开下一集句柄，下一次点播放不用从零解析。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _preopen();
    });
    return true;
  }

  /// 播放页返回后详情跟随会话：季和线都同步（此前只同步季，
  /// 播放页换线后详情仍是旧线路，下次点集数判过期关窗重播）。
  Future<void> _syncDetailsToSession(PlaybackHandle handle) async {
    final details = _details!;
    final session = handle.session;
    if (session.detail.drama.id != details.drama.id) {
      final season = details.seasons
          .where((season) => season.drama.id == session.detail.drama.id)
          .firstOrNull;
      if (season != null) await details.selectSeason(season);
      if (!mounted) return;
    }
    if (session.detail.drama.id == details.drama.id &&
        session.detail.lineId.isNotEmpty &&
        session.detail.lineId != details.lineId &&
        details.playLines.any((line) => line.id == session.detail.lineId)) {
      details.selectLine(session.detail.lineId);
    }
  }

  void _focusWatched(DramaDetails details) {
    final index = details.currentIndex;
    if (index == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _televisionDetail.currentState?.focusEpisode(index);
    });
  }

  /// 压新页面时先暂停悬浮窗、返回再续播：悬浮会话留在栈底
  /// 继续出声会与新页面播放双会话。用户自己暂停的不续播。
  Future<T?> _coveredByPage<T>(Future<T?> Function() push) async {
    final floating = _float;
    final resume = floating != null && !floating.session.paused;
    if (resume) floating.session.setPlaying(false);
    try {
      return await push();
    } finally {
      if (mounted && identical(_float, floating)) {
        if (AppScope.of(context).backgroundPlayback?.active ?? false) {
          // 覆盖页里播了别的并停靠：新会话优先，旧悬浮窗关闭，
          // 不能回来续播与停靠条双出声。
          _closeFloating();
        } else if (resume && floating.session.paused) {
          floating.session.setPlaying(true);
        }
      }
    }
  }

  void _download() => unawaited(
    _coveredByPage(
      () => openPage<void>(
        context,
        (_) => DownloadPickerPage(store: widget.store, detail: _detail),
      ),
    ),
  );

  /// 换源播放：其他站源聚搜同名剧，选中后同集自动续播；
  /// 新详情页压栈，返回可回原站源。
  Future<void> _switchSource(Drama drama) async {
    final details = _details;
    final episode =
        widget.store.watched(drama.id)?.episode ??
        (details != null && details.episodes.isNotEmpty
            ? details.episodes[details.resumeIndex].number
            : null);
    final picked = await showSourceSwitchSheet(
      context,
      store: widget.store,
      current: drama,
    );
    if (picked == null || !mounted) return;
    await _coveredByPage(
      () => openPage<void>(
        context,
        (_) => DetailPage(
          store: widget.store,
          drama: picked,
          autoplay: true,
          initialEpisode: episode,
        ),
      ),
    );
  }

  void _manageOtherFollows(Drama drama) => showDialog<void>(
    context: context,
    builder: (_) => _OtherFollowsDialog(store: widget.store, drama: drama),
  );

  void _locate(int index) {
    final group = index ~/ episodeGroupSize;
    _details!.selectGroup(group);
    final pager = _groupPager;
    if (pager != null && pager.hasClients) {
      _groupTarget = null;
      pager.jumpToPage(group);
    }
    _revealGroupChip(group);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _currentEpisode.currentContext;
      if (target == null || !target.mounted) return;
      final box = target.findRenderObject();
      final position = Scrollable.maybeOf(
        target,
        axis: Axis.vertical,
      )?.position;
      if (box == null || position == null) return;
      unawaited(
        position.ensureVisible(
          box,
          alignment: 0.3,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _details!,
    builder: (context, _) {
      final details = _details!;
      _renewKeys(details.drama.id);
      if (!details.allowed) {
        return Scaffold(
          appBar: AppBar(),
          body: StatusView(
            title: tr('当前用户无权访问'),
            message: tr('请返回剧库后重新选择。'),
            icon: Icons.lock_outline_rounded,
          ),
        );
      }
      if (_curtain) return _transition(widget.drama);
      final form = AppScope.formFactorOf(context);
      if (form == FormFactor.television) return _televisionPage(details);
      if (form == FormFactor.phone || !AppScope.roomyOf(context)) {
        return _withFloating(details, _phonePage(details));
      }
      return _withFloating(
        details,
        _widePage(details, desktop: form == FormFactor.window),
      );
    },
  );

  PreferredSizeWidget _appBar(DramaDetails details, double height) {
    final theme = Theme.of(context);
    // 顶栏永不铺实心色：剧照从下面的渐变接上来，滚动态只叠一层很淡的深色薄雾，
    // 保证返回/刷新图标有对比度，又不出现「贴一张白纸」的硬边。
    return AppBar(
      toolbarHeight: height,
      leading: _v3
          ? Padding(
              padding: EdgeInsets.only(
                left: 12 + MediaQuery.viewPaddingOf(context).left,
              ),
              child: IconButton(
                tooltip: tr('返回'),
                onPressed: () => Navigator.maybePop(context),
                // 参考图左上是「‹」圆钮，不是箭头。
                icon: const Icon(
                  Icons.chevron_left_rounded,
                  color: Colors.white,
                  size: 26,
                ),
                style: IconButton.styleFrom(
                  backgroundColor: V3.circleButton,
                  shape: const CircleBorder(
                    side: BorderSide(color: V3.glassCardBorder),
                  ),
                  fixedSize: const Size.square(40),
                ),
              ),
            )
          : null,
      leadingWidth: _v3 ? 64 + MediaQuery.viewPaddingOf(context).left : null,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      flexibleSpace: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0, 1],
              colors: [
                Colors.black.withValues(
                  alpha: theme.brightness == Brightness.dark ? 0.28 : 0.16,
                ),
                Colors.black.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (_v3)
          // 参考图右上是「…」圆钮：更新剧集信息/为其他用户追剧收进菜单，
          // 入口行因此能保持追剧/评分/相关（查全季按季数出现）。
          PopupMenuButton<String>(
            tooltip: tr('更多'),
            color: V3.bgCard,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            onSelected: (value) {
              if (value == 'refresh') unawaited(_refresh());
              if (value == 'other') _manageOtherFollows(details.drama);
              if (value == 'switch') unawaited(_switchSource(details.drama));
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'refresh',
                enabled: !details.loading,
                child: Row(
                  spacing: 10,
                  children: [
                    const Icon(Icons.refresh_rounded, size: 19),
                    Text(tr('更新剧集信息')),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'switch',
                child: Row(
                  spacing: 10,
                  children: [
                    const Icon(Icons.swap_horiz_rounded, size: 19),
                    Text(tr('换源播放')),
                  ],
                ),
              ),
              // 下载选集只留播放行右侧圆钮，菜单里不再重复。
              if (widget.store.canManageOtherFollows)
                PopupMenuItem(
                  value: 'other',
                  child: Row(
                    spacing: 10,
                    children: [
                      const Icon(Icons.group_add_outlined, size: 19),
                      Text(tr('为其他用户追剧')),
                    ],
                  ),
                ),
            ],
            child: Container(
              width: 40,
              height: 40,
              decoration: const BoxDecoration(
                color: V3.circleButton,
                shape: BoxShape.circle,
                border: Border.fromBorderSide(
                  BorderSide(color: V3.glassCardBorder),
                ),
              ),
              child: const Icon(
                Icons.more_horiz_rounded,
                color: Colors.white,
                size: 22,
              ),
            ),
          )
        else ...[
          IconButton(
            tooltip: tr('换源播放'),
            onPressed: () => unawaited(_switchSource(details.drama)),
            icon: const Icon(Icons.swap_horiz_rounded),
          ),
          IconButton(
            tooltip: tr('更新剧集信息'),
            onPressed: details.loading ? null : _refresh,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        SizedBox(
          width: (_v3 ? 12 : 4) + MediaQuery.viewPaddingOf(context).right,
        ),
      ],
    );
  }

  Widget _withBackdrop(Drama drama, double height, Widget child) {
    // 悬浮窗播放时删掉后面的详情背景图：视频画面与整幅剧照叠在一起
    // 是重复画面。只留页面底色，布局高度不变；关窗后剧照恢复。
    if (_float != null) return child;
    final theme = Theme.of(context);
    final surface = _v3 ? V3.bgPrimary : theme.colorScheme.surface;
    return Stack(
      children: [
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          height: height,
          child: CoverBackdrop(
            drama: drama,
            // V3 深色柔美：剧照整幅清晰展示、渐隐到底色 #111318；
            // 经典模式保留弱化模糊背景。
            sigma: _v3 ? 0 : 36,
            opacity: _v3
                ? 1
                : theme.brightness == Brightness.dark
                ? 0.55
                : 0.45,
            decodeWidth: _v3
                ? (MediaQuery.sizeOf(context).width >= 840 ? 1440 : 900)
                : 96,
            alignment: const Alignment(0, -0.45),
            overlay: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: _v3 ? const [0, 0.38, 0.72, 1] : const [0, 0.92],
              colors: _v3
                  ? [
                      Colors.black.withValues(alpha: 0.3),
                      Colors.black.withValues(alpha: 0.3),
                      Colors.black.withValues(alpha: 0.72),
                      surface,
                    ]
                  : [surface.withValues(alpha: 0), surface],
            ),
          ),
        ),
        child,
      ],
    );
  }

  /// V3 详情信息层：直接压在剧照渐变/底色上，不再套玻璃面板，
  /// 少一层合成、转场更顺，信息层级靠字号与留白。
  Widget _glassWrap(Widget child) => child;

  Widget _enter(int index, Widget child) => EnterOnce(
    id: 'section-$index',
    played: _played,
    index: index,
    child: child,
  );

  /// 悬浮窗覆盖在详情页上：点集数弹出播放，可拖动、全屏、关闭，
  /// 详情内容照常滚动，不跳播放页（参考图圆角悬浮窗版式）。
  Widget _withFloating(DramaDetails details, Widget page) {
    final handle = _float;
    if (handle == null) return page;
    // 返回键层级：先关悬浮窗，再退详情页（顶栏返回同走 maybePop）。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeFloating();
      },
      child: LayoutBuilder(
        builder: (context, constraints) => Stack(
          fit: StackFit.expand,
          children: [
            page,
            _floatingWindow(
              details,
              handle,
              Size(constraints.maxWidth, constraints.maxHeight),
            ),
          ],
        ),
      ),
    );
  }

  Widget _floatingWindow(
    DramaDetails details,
    PlaybackHandle handle,
    Size size,
  ) {
    final media = MediaQuery.of(context);
    // 窗口尺寸同时受可用宽高限制：横屏矮屏时只按宽度算会高过屏幕，
    // 拖到边就拖出去了。16:9 整窗必须完整落在安全区内。
    final availableWidth =
        size.width - media.padding.left - media.padding.right - 16;
    final availableHeight =
        size.height - media.padding.top - media.padding.bottom - 16;
    // 窗随视频宽高比：竖屏剧竖窗、横屏剧横窗。此前写死 16:9，
    // 竖屏剧在窗里只占中间一条，与播放页竖屏面不一致。
    // 尺寸未测出先按 16:9，测出后 ListenableBuilder 重建自动改窗。
    final session0 = handle.session;
    final double aspect = session0.aspectKnown
        ? session0.aspectRatio.clamp(9 / 16, 21 / 9).toDouble()
        : 16 / 9;
    final maxWidth = math.min(availableWidth, aspect < 1 ? 320.0 : 560.0);
    final maxHeight = math.min(
      math.max(0.0, availableHeight),
      aspect < 1 ? size.height * 0.62 : availableHeight,
    );
    var width = math.max(0.0, math.min(maxWidth, maxHeight * aspect));
    var height = width / aspect;
    if (height > maxHeight) {
      height = math.max(0.0, maxHeight);
      width = height * aspect;
    }
    // 横屏挖孔/刘海在左右：拖动范围避开安全区，不钻到孔下。
    final minX = media.padding.left + 8;
    Offset clampOffset(Offset offset) => Offset(
      offset.dx.clamp(
        minX,
        math.max(minX, size.width - width - media.padding.right - 8),
      ),
      offset.dy.clamp(
        media.padding.top + 8,
        math.max(
          media.padding.top + 8,
          size.height - height - media.padding.bottom - 8,
        ),
      ),
    );
    final offset = clampOffset(
      _floatOffset ??
          Offset(
            (size.width - width) / 2,
            media.padding.top + kToolbarHeight + 8,
          ),
    );
    final session = handle.session;
    return Positioned(
      left: offset.dx,
      top: offset.dy,
      width: width,
      height: height,
      child: TweenAnimationBuilder<double>(
        key: ValueKey(handle),
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        builder: (context, value, child) => Opacity(
          opacity: value,
          child: Transform.translate(
            offset: Offset(0, -14 * (1 - value)),
            child: Transform.scale(scale: 0.94 + 0.06 * value, child: child),
          ),
        ),
        // 拖拽/点按手势只挂视频层，顶/底栏按钮在手势层之外：
        // 点全屏/关闭时手指稍有滑动也不会被拖拽手势抢走切不回去。
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.black,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
            boxShadow: const [
              BoxShadow(
                color: Color(0x73000000),
                blurRadius: 28,
                offset: Offset(0, 12),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: ListenableBuilder(
              listenable: session,
              builder: (context, _) => Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) => _floatTap(details, height),
                      onPanStart: (_) {
                        _floatTapTimer?.cancel();
                        _floatTapTimer = null;
                      },
                      onPanUpdate: (drag) => setState(
                        () => _floatOffset = clampOffset(
                          (_floatOffset ?? offset) + drag.delta,
                        ),
                      ),
                      onPanEnd: (_) => setState(
                        () =>
                            _floatOffset = clampOffset(_floatOffset ?? offset),
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          PlayerVideo(
                            key: ValueKey(session.player),
                            handle: handle,
                            player: session.player,
                          ),
                          if (session.loading ||
                              session.ready && session.stalled)
                            const Center(
                              child: SizedBox.square(
                                dimension: 30,
                                child: CircularProgressIndicator(
                                  strokeWidth: 3,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          if (session.error == null &&
                              session.paused &&
                              !session.loading)
                            const Center(
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Color(0x66000000),
                                  shape: BoxShape.circle,
                                ),
                                child: Padding(
                                  padding: EdgeInsets.all(12),
                                  child: Icon(
                                    Icons.play_arrow_rounded,
                                    color: Colors.white,
                                    size: 34,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (session.error != null)
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            tr('暂时无法播放'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                            ),
                          ),
                          TextButton(
                            onPressed: () => unawaited(session.retry()),
                            child: Text(tr('重试')),
                          ),
                        ],
                      ),
                    ),
                  // 顶栏：集号 + 全屏/关闭。
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0x99000000), Colors.transparent],
                        ),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(width: 14),
                          Expanded(
                            child: Text(
                              tr('第 {0} 集', [session.episode.number]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          _floatIcon(
                            Icons.fullscreen_rounded,
                            tr('全屏'),
                            () => unawaited(_floatToFullscreen()),
                          ),
                          _floatIcon(
                            Icons.close_rounded,
                            tr('关闭悬浮窗'),
                            _closeFloating,
                          ),
                          const SizedBox(width: 4),
                        ],
                      ),
                    ),
                  ),
                  // 底栏：播放/暂停 + 进度。
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [Color(0x99000000), Colors.transparent],
                        ),
                      ),
                      child: Row(
                        children: [
                          _floatIcon(
                            session.paused
                                ? Icons.play_arrow_rounded
                                : Icons.pause_rounded,
                            session.paused ? tr('播放') : tr('暂停'),
                            session.togglePlayback,
                          ),
                          Expanded(child: _floatProgress(handle)),
                          const SizedBox(width: 12),
                        ],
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

  Widget _floatIcon(IconData icon, String label, VoidCallback onPressed) =>
      IconButton(
        onPressed: onPressed,
        icon: Icon(icon),
        iconSize: 21,
        tooltip: label,
        color: Colors.white,
        style: IconButton.styleFrom(
          fixedSize: const Size.square(44),
          padding: EdgeInsets.zero,
        ),
      );

  Widget _floatProgress(PlaybackHandle handle) {
    final player = handle.session.player;
    String clock(Duration value) {
      final seconds = value.inSeconds;
      final minutes = seconds ~/ 60;
      final rest = (seconds % 60).toString().padLeft(2, '0');
      return minutes >= 60
          ? '${minutes ~/ 60}:${(minutes % 60).toString().padLeft(2, '0')}:$rest'
          : '$minutes:$rest';
    }

    return StreamBuilder<Duration>(
      stream: player.stream.position,
      initialData: player.state.position,
      builder: (context, snapshot) {
        final position = snapshot.data ?? Duration.zero;
        final duration = player.state.duration;
        final value = duration > Duration.zero
            ? (position.inMilliseconds / duration.inMilliseconds).clamp(
                0.0,
                1.0,
              )
            : 0.0;
        return Row(
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: value,
                  minHeight: 3,
                  color: Colors.white,
                  backgroundColor: Colors.white.withValues(alpha: 0.28),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '${clock(position)} / ${clock(duration)}',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        );
      },
    );
  }

  Widget _phonePage(DramaDetails details) {
    const m = _phone;
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + kToolbarHeight;
    final left = padding.left;
    final right = padding.right;
    final drama = details.drama;
    return Scaffold(
      backgroundColor: _v3 ? V3.bgPrimary : null,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, kToolbarHeight),
      body: PullRefresh(
        edgeOffset: top,
        onRefresh: _refresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(
              child: _withBackdrop(
                drama,
                top + (_v3 ? 510 : 250),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    (_v3 ? 16 : 20) + left,
                    top + 4,
                    (_v3 ? 16 : 20) + right,
                    0,
                  ),
                  child: _glassWrap(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_v3) ...[
                          // 全幅封面压标题：留出剧照展示区，标题/元信息压在
                          // 底部渐变上（短剧之家详情页版式）。
                          SizedBox(
                            height: (MediaQuery.sizeOf(context).height * 0.16)
                                .clamp(72.0, 150.0),
                          ),
                          _enter(
                            0,
                            _headline(details, m, spacing: 7, titleSize: 29),
                          ),
                        ] else
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 16,
                            children: [
                              _cover(drama, m),
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: _enter(
                                    0,
                                    _followingHeadline(details, m, 6),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        // 参考图顺序：标题→元信息→简介两行→立即播放。
                        // 评分/标签在 V3 挪到简介之后，不打断这条主线。
                        if (_v3 && drama.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: _enter(3, _description(drama, m)),
                          ),
                        if (_stats(drama, m) case final stats?)
                          Padding(
                            padding: EdgeInsets.only(top: _v3 ? 12 : 14),
                            child: _enter(1, stats),
                          ),
                        if (_tags(drama, m) case final tags?)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _enter(2, tags),
                          ),
                        if (!_v3 && drama.description.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _enter(3, _description(drama, m)),
                          ),
                        if (details.warning.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: _warning(details.warning, m),
                          ),
                        if (_v3) ...[
                          Padding(
                            padding: const EdgeInsets.only(top: 14),
                            child: _playRow(details, m),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _circleEntries(details),
                          ),
                          if (_nextSeasonCard(details) case final card?)
                            Padding(
                              padding: const EdgeInsets.only(top: 18),
                              child: card,
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // V3 手机参考图没有「系列多季」条带：换季走查全季面板，
            // 下一季走上方预约玻璃卡。经典模式保留条带。
            if (!_v3 && details.seasons.isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16 + left, 14, 16 + right, 4),
                  child: _seasonRow(details, m),
                ),
              ),
            if (details.episodes.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _episodeStatus(details),
              )
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    (_v3 ? 16 : 20) + left,
                    _v3 ? 20 : 8,
                    (_v3 ? 16 : 8) + right,
                    0,
                  ),
                  child: _episodeHeader(details, m),
                ),
              ),
              if (details.playLines.length > 1)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      (_v3 ? 16 : 20) + left,
                      10,
                      (_v3 ? 16 : 20) + right,
                      0,
                    ),
                    child: _lineChips(details),
                  ),
                ),
              if (details.groupCount > 1)
                SliverToBoxAdapter(
                  child: SizedBox(
                    height: m.chip + 12,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.fromLTRB(
                        (_v3 ? 16 : 20) + left,
                        10,
                        (_v3 ? 16 : 20) + right,
                        0,
                      ),
                      itemCount: details.groupCount,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (context, group) =>
                          _groupChip(details, m, group),
                    ),
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  left,
                  10,
                  right,
                  24 + padding.bottom,
                ),
                sliver: SliverToBoxAdapter(
                  child: _swipeGroups(details, m, gutter: _v3 ? 16 : 20),
                ),
              ),
            ],
          ],
        ),
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DockedPlaybackBar(store: widget.store),
          if (!_v3)
            Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                  child: Row(
                    spacing: 12,
                    children: [
                      if (_canDownload)
                        Semantics(
                          button: true,
                          label: tr('下载选集'),
                          child: CircleAction(
                            icon: Icons.download_rounded,
                            onTap: _ready ? _download : null,
                          ),
                        ),
                      Expanded(child: _playButton(details, m)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _widePage(DramaDetails details, {required bool desktop}) {
    final m = desktop ? _desktop : _pad;
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + 64;
    final left = padding.left;
    final right = padding.right;
    final bottom = padding.bottom;
    // 横屏矮屏（手机横放/模拟器）左栏收窄，给选集区让宽度。
    final short = MediaQuery.sizeOf(context).height < 540;
    // 超宽屏内容限宽约 1680 居中，信息栏与选集区不被拉散。
    final inset =
        (short
            ? 20.0
            : desktop
            ? 32.0
            : 24.0) +
        math.max(0.0, (MediaQuery.sizeOf(context).width - 1680) / 2);
    final gap = short
        ? 24.0
        : desktop
        ? 40.0
        : 32.0;
    final side = short
        ? 300.0
        : desktop
        ? 420.0
        : 380.0;
    final drama = details.drama;
    final info = _glassWrap(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: desktop ? 20 : 18,
            children: [
              _cover(drama, m),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: _enter(0, _followingHeadline(details, m, 4)),
                ),
              ),
            ],
          ),
          if (_stats(drama, m) case final stats?)
            Padding(
              padding: EdgeInsets.only(top: desktop ? 18 : 16),
              child: _enter(1, stats),
            ),
          if (_tags(drama, m) case final tags?)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _enter(2, tags),
            ),
          Padding(
            padding: EdgeInsets.only(top: desktop ? 22 : 20),
            child: _v3
                ? _playRow(details, m)
                : Row(
                    spacing: 12,
                    children: [
                      Expanded(child: _playButton(details, m)),
                      if (_canDownload) _downloadButton(m),
                    ],
                  ),
          ),
          if (_v3) ...[
            Padding(
              padding: const EdgeInsets.only(top: 18),
              child: _circleEntries(details),
            ),
            if (_nextSeasonCard(details) case final card?)
              Padding(padding: const EdgeInsets.only(top: 14), child: card),
          ],
          if (drama.description.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: desktop ? 22 : 20),
              child: _enter(3, _description(drama, m)),
            ),
          if (details.warning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: _warning(details.warning, m),
            ),
        ],
      ),
    );
    final episodeList = details.episodes.isEmpty
        ? SizedBox(
            key: const ValueKey('status'),
            height: 320,
            child: _episodeStatus(details),
          )
        : Column(
            key: const ValueKey('episodes'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: desktop ? 44 : 48,
                child: _episodeHeader(details, m),
              ),
              if (details.playLines.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _lineChips(details),
                ),
              if (details.groupCount > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _wideGroupBar(details, m),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: desktop ? _grid(details, m) : _swipeGroups(details, m),
              ),
            ],
          );
    final episodes = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // V3 宽屏换季走信息栏「查全季」面板，不再同时摆系列多季条带
        // （与手机 V3 一致）；经典模式无四圆入口，保留条带。
        if (!_v3 && details.seasons.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _seasonRow(details, m),
          ),
        FadeSwitcher(alignment: Alignment.topCenter, child: episodeList),
      ],
    );
    final body = Builder(
      builder: (context) {
        if (!_DetailSplitScope.of(context)) {
          return SingleChildScrollView(
            child: _withBackdrop(
              drama,
              top + (_v3 ? 440 : 336),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  inset + left,
                  top + 4,
                  inset + right,
                  40 + bottom,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [info, episodes],
                ),
              ),
            ),
          );
        }
        return _withBackdrop(
          drama,
          top + (_v3 ? 440 : 336),
          Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: side + inset + left,
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    inset + left,
                    top + 4,
                    0,
                    40 + bottom,
                  ),
                  child: info,
                ),
              ),
              SizedBox(width: gap),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    0,
                    top + 4,
                    inset + right,
                    40 + bottom,
                  ),
                  child: episodes,
                ),
              ),
            ],
          ),
        );
      },
    );
    return Scaffold(
      backgroundColor: _v3 ? V3.bgPrimary : null,
      extendBodyBehindAppBar: true,
      appBar: _appBar(details, 64),
      body: LayoutBuilder(
        builder: (context, constraints) => _DetailSplitScope(
          split:
              constraints.maxWidth - left - right - inset * 2 >=
              side + gap + 480,
          child: body,
        ),
      ),
    );
  }

  Widget _televisionPage(DramaDetails details) {
    if (_ready && !_entered) {
      _entered = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _televisionDetail.currentState?.focusPlay();
      });
    }
    return Scaffold(
      body: TelevisionDetail(
        key: _televisionDetail,
        details: details,
        store: widget.store,
        status: _episodeStatus(details, autofocus: true),
        onResume: _ready
            ? () => _play(details.resumeIndex, resume: true)
            : null,
        onEpisode: _play,
        onSeason: (season) => unawaited(_selectSeason(season)),
        onLine: _selectLine,
        onDescription: () => showDialog<void>(
          context: context,
          builder: (_) => _DescriptionDialog(drama: details.drama),
        ),
        onOtherFollows: widget.store.canManageOtherFollows
            ? () => _manageOtherFollows(details.drama)
            : null,
      ),
    );
  }

  /// 播放准备幕布。
  ///
  /// 与播放页的 `PlaybackLoading` 使用同一套暗底与剧照，避免「灰幕 → 黑屏」
  /// 两次等待之间出现颜色闪现；幕布本身不再做全屏实时模糊，低端机省一次每帧重绘。
  Widget _transition(Drama drama) {
    const shade = Color(0xFF05070A);
    return Scaffold(
      backgroundColor: shade,
      extendBodyBehindAppBar: true,
      appBar: AppBar(backgroundColor: Colors.transparent),
      body: Stack(
        fit: StackFit.expand,
        children: [
          CoverBackdrop(
            drama: drama,
            sigma: 18,
            opacity: 0.9,
            overlay: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, 0.55, 1],
              colors: [Color(0x8C05070A), Color(0xD905070A), Color(0xFF05070A)],
            ),
          ),
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _cover(drama, _phone),
                  const SizedBox(height: 20),
                  Text(
                    drama.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    tr('正在准备播放…'),
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.55),
                    ),
                  ),
                  const SizedBox(height: 20),
                  const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: Colors.white,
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

  Widget _cover(Drama drama, _Metrics m) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(
        _v3 ? V3.radiusPoster : m.coverRadius,
      ),
      boxShadow: const [
        BoxShadow(
          color: Color(0x4D000000),
          blurRadius: 26,
          offset: Offset(0, 10),
        ),
      ],
    ),
    child: SizedBox.fromSize(
      size: m.cover,
      child: DramaCover(
        drama: drama,
        radius: _v3 ? V3.radiusPoster : m.coverRadius,
      ),
    ),
  );

  Widget _headline(
    DramaDetails details,
    _Metrics m, {
    double spacing = 8,
    double? titleSize,
    List<Widget> trailing = const [],
  }) {
    final drama = details.drama;
    TextStyle sub(double size) => TextStyle(
      fontSize: size,
      height: 1.5,
      color: _v3
          ? V3.textSecondary
          : Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final count = details.episodes.isNotEmpty
        ? details.episodes.length
        : drama.episodes;
    final meta = _v3
        ? [
            if (drama.category.isNotEmpty) drama.category,
            if (count > 0) tr('全 {0} 集', [count]),
            if (drama.releaseStatus.isNotEmpty &&
                drama.releaseStatus != 'unknown')
              drama.releaseLabel,
            SourceSite.byId(drama.source).name,
          ]
        : [
            SourceSite.byId(drama.source).name,
            if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
            if (drama.releaseStatus.isNotEmpty &&
                drama.releaseStatus != 'unknown')
              drama.releaseLabel,
          ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: spacing,
      children: [
        Text(
          drama.title,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: titleSize ?? m.title,
            fontWeight: _v3 ? FontWeight.w800 : FontWeight.w700,
            letterSpacing: -0.4,
            height: _v3 ? 1.22 : 1.26,
            color: _v3 ? V3.textPrimary : null,
            shadows: _v3
                ? const [Shadow(color: Color(0x66000000), blurRadius: 12)]
                : null,
          ),
        ),
        TranslatedText(drama.title, maxLines: 3, style: sub(m.meta)),
        Text(
          meta.join(' · '),
          // 参考图元信息是近白半粗小字（题材·全N集·已完结·红果）。
          style: _v3
              ? sub(m.meta).copyWith(
                  fontWeight: FontWeight.w600,
                  color: Colors.white.withValues(alpha: .92),
                )
              : sub(m.meta),
        ),
        if (!_v3 && drama.score.isNotEmpty)
          Text(tr('评分 {0}', [drama.score]), style: sub(m.meta)),
        if (!_v3 && drama.category.isNotEmpty)
          Text(drama.category, style: sub(m.meta)),
        if (drama.source == 'huangdou')
          Text(
            drama.vipStatus == null
                ? tr('VIP 状态待补齐')
                : drama.vip
                ? tr('VIP 内容')
                : tr('免费内容'),
            style: sub(m.tag),
          ),
        ...trailing,
      ],
    );
  }

  Widget _followingHeadline(DramaDetails details, _Metrics m, double top) => _v3
      ? _headline(details, m)
      : ConstrainedBox(
          constraints: BoxConstraints(minHeight: m.cover.height - top),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _headline(details, m),
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Wrap(
                  spacing: 9,
                  runSpacing: 9,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FollowPill(
                      store: widget.store,
                      drama: details.drama,
                      height: m.follow,
                    ),
                    if (widget.store.canManageOtherFollows)
                      FocusRing(
                        radius: m.follow / 2,
                        child: IconButton.filledTonal(
                          tooltip: tr('为其他用户追剧'),
                          onPressed: () => _manageOtherFollows(details.drama),
                          style: IconButton.styleFrom(
                            minimumSize: Size.square(m.follow),
                            fixedSize: Size.square(m.follow),
                          ),
                          icon: Icon(
                            Icons.group_add_outlined,
                            size: m.follow * 0.48,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );

  /// 播放量格式化：12345678 → 1234.6万，1.2亿同理；非数字原样。
  String _formatViews(String raw) {
    final value = int.tryParse(raw.replaceAll(',', ''));
    if (value == null) return raw;
    String trim(double v) =>
        v.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
    if (value >= 100000000) return '${trim(value / 100000000)}亿';
    if (value >= 10000) return '${trim(value / 10000)}万';
    return '$value';
  }

  Widget? _stats(Drama drama, _Metrics m) {
    if (_v3 && drama.score.isNotEmpty) {
      final rest = [
        if (drama.onlineDate.isNotEmpty) tr('{0} 上线', [drama.onlineDate]),
        if (drama.views.isNotEmpty && drama.views != '0')
          tr('播放 {0}', [_formatViews(drama.views)]),
      ].join(' · ');
      return Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: V3.glassCard,
              border: Border.all(color: V3.glassCardBorder),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.star_rounded, size: 14, color: V3.rating),
                  const SizedBox(width: 4),
                  Text(
                    drama.score,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (rest.isNotEmpty) ...[
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                rest,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: m.note,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      );
    }
    final stats = [
      if (drama.onlineDate.isNotEmpty) tr('{0} 上线', [drama.onlineDate]),
      if (drama.views.isNotEmpty && drama.views != '0')
        tr('播放 {0}', [_formatViews(drama.views)]),
    ];
    if (stats.isEmpty) return null;
    return Text(
      stats.join(' · '),
      style: TextStyle(
        fontSize: m.note,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget? _tags(Drama drama, _Metrics m) {
    // 题材已在标题元信息里，标签行不再重复同一词。
    final tags = [
      for (final tag in drama.tags)
        if (tag != drama.category) tag,
    ];
    if (tags.isEmpty) return null;
    // 标签限一行横滑（最多 8 个），不再多行撑高把四圆入口挤出首屏。
    return SizedBox(
      height: 30,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: tags.take(8).length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final tag = tags[i];
          return DecoratedBox(
            decoration: BoxDecoration(
              color: _v3 ? V3.glassCard : appSkinOf(context).chipFill,
              border: _v3 ? Border.all(color: V3.glassCardBorder) : null,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 5, 12, 6),
              child: TranslatedText(
                tag,
                builder: (translation) => Text(
                  '$tag · $translation',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: m.tag),
                ),
                placeholder: Text(
                  tag,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: m.tag),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _description(Drama drama, _Metrics m) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(
      // 参考图简介约 13.5sp/1.5 行高、两行省略。
      fontSize: _v3 ? 13.5 : m.body,
      height: _v3 ? 1.5 : m.bodyHeight,
      color: _v3 ? V3.textSecondary : colors.onSurfaceVariant,
    );
    final collapsedLines = _v3 ? 2 : 3;
    final translationStyle = style.copyWith(fontStyle: FontStyle.italic);
    return LayoutBuilder(
      builder: (context, constraints) {
        Widget build(String? translation) {
          final overflows =
              _exceeds(
                drama.description,
                style,
                collapsedLines,
                constraints.maxWidth,
              ) ||
              (translation != null &&
                  _exceeds(
                    translation,
                    translationStyle,
                    collapsedLines,
                    constraints.maxWidth,
                  ));
          final label = Text(_expanded ? tr('收起简介') : tr('展开简介'));
          void toggle() => setState(() => _expanded = !_expanded);
          final body = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedSize(
                duration: Motion.of(context, Motion.long),
                curve: Motion.standard,
                alignment: Alignment.topCenter,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      drama.description,
                      maxLines: _expanded ? null : collapsedLines,
                      overflow: _expanded ? null : TextOverflow.ellipsis,
                      style: style,
                    ),
                    if (translation != null)
                      Text(
                        translation,
                        maxLines: _expanded ? null : collapsedLines,
                        overflow: _expanded ? null : TextOverflow.ellipsis,
                        style: translationStyle,
                      ),
                  ],
                ),
              ),
              // V3 参考图只有两行省略号、没有「展开简介」按钮：点按简介展开。
              if (overflows && !_v3)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: toggle,
                    child: FadeSwitcher(
                      duration: Motion.short,
                      child: KeyedSubtree(
                        key: ValueKey(_expanded),
                        child: label,
                      ),
                    ),
                  ),
                ),
            ],
          );
          if (!_v3 || !overflows) return body;
          return Semantics(
            button: true,
            label: _expanded ? tr('收起简介') : tr('展开简介'),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: toggle,
              child: body,
            ),
          );
        }

        return TranslatedText(
          drama.description,
          builder: build,
          placeholder: build(null),
        );
      },
    );
  }

  bool _exceeds(String text, TextStyle style, int maxLines, double width) {
    final scaler = MediaQuery.textScalerOf(context);
    final key = (text, style, maxLines, width, scaler);
    if (key == _exceedsKey) return _exceedsCached;
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      textDirection: Directionality.of(context),
      textScaler: scaler,
    )..layout(maxWidth: width);
    final exceeds = painter.didExceedMaxLines;
    painter.dispose();
    _exceedsKey = key;
    return _exceedsCached = exceeds;
  }

  Widget _warning(String text, _Metrics m) {
    final color = Theme.of(context).colorScheme.error;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            Icons.error_outline_rounded,
            size: m.note + 3,
            color: color,
          ),
        ),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: m.note, height: 1.5, color: color),
          ),
        ),
      ],
    );
  }

  Widget _playButton(DramaDetails details, _Metrics m) {
    final loading = details.loading && details.episodes.isEmpty;
    final floatIndex = _floatIndex;
    final label = loading
        ? tr('加载剧集…')
        : floatIndex != null
        ? tr('正在播放 · 第 {0} 集', [details.episodes[floatIndex].number])
        : details.watch != null && details.episodes.isNotEmpty
        ? tr('继续播放 · 第 {0} 集', [details.episodes[details.resumeIndex].number])
        : tr('立即播放');
    // 窗已开时按钮是全屏入口，不再按旧历史集号把窗拽回去重播。
    void onPlay() {
      if (_float != null) {
        unawaited(_floatToFullscreen());
      } else {
        unawaited(_playFloating(details.resumeIndex, resume: true));
      }
    }

    if (_v3) {
      return FocusRing(
        radius: V3.radiusButton,
        child: Semantics(
          button: true,
          label: label,
          child: DecoratedBox(
            decoration: const ShapeDecoration(
              // 主按钮：白色大胶囊黑字（短剧之家标志件）。
              color: V3.pillWhite,
              shape: SquircleBorder(radius: V3.radiusButton),
              shadows: [
                BoxShadow(
                  color: Color(0x40000000),
                  blurRadius: 20,
                  offset: Offset(0, 8),
                ),
              ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: const ValueKey('detail-play'),
                customBorder: const SquircleBorder(radius: V3.radiusButton),
                // 加载中点击不丢意图：记下来，剧集就绪自动开播。
                onTap: _ready
                    ? onPlay
                    : loading
                    ? () => setState(() => _playWhenReady = true)
                    : null,
                child: SizedBox(
                  height: 46,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (loading)
                        const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: V3.onPillWhite,
                          ),
                        )
                      else
                        const Icon(
                          Icons.play_arrow_rounded,
                          size: 21,
                          color: V3.onPillWhite,
                        ),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: V3.onPillWhite,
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
    return FocusRing(
      radius: 999,
      child: PillButton(
        key: const ValueKey('detail-play'),
        label: label,
        icon: Icons.play_arrow_rounded,
        expand: true,
        onPressed: _ready
            ? onPlay
            : loading
            ? () => setState(() => _playWhenReady = true)
            : null,
      ),
    );
  }

  Widget _downloadButton(_Metrics m) => FocusRing(
    radius: 999,
    child: PillButton(
      label: tr('下载选集'),
      icon: Icons.download_rounded,
      style: PillStyle.secondary,
      onPressed: _ready ? _download : null,
    ),
  );

  /// 白色「立即播放」大胶囊 + 闪电（下一集预加载开关）+ 下载圆钮。
  /// 参考图：胶囊高约 46、下载圆钮同高、中间一枚小闪电。
  Widget _playRow(DramaDetails details, _Metrics m) => Row(
    spacing: 10,
    children: [
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: SizedBox(
              width: double.infinity,
              child: _playButton(details, m),
            ),
          ),
        ),
      ),
      ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) {
          final preload = widget.store.playbackPreferences.preload;
          final preloadLabel = '${tr('下一集预加载')} ${preload ? tr('开') : tr('关')}';
          return Semantics(
            button: true,
            label: preloadLabel,
            child: Tooltip(
              message: preloadLabel,
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => unawaited(
                  widget.store.setPlaybackPreferences(
                    widget.store.playbackPreferences.copyWith(
                      preload: !preload,
                    ),
                  ),
                ),
                child: SizedBox.square(
                  dimension: V3.headerCircleSize,
                  child: Icon(
                    Icons.bolt_rounded,
                    size: 18,
                    color: preload
                        ? V3.rating
                        : Colors.white.withValues(alpha: .45),
                  ),
                ),
              ),
            ),
          );
        },
      ),
      if (_canDownload)
        Semantics(
          button: true,
          label: tr('下载选集'),
          child: Material(
            color: V3.circleButton,
            shape: const CircleBorder(
              side: BorderSide(color: V3.glassCardBorder),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: _ready ? _download : null,
              child: SizedBox.square(
                dimension: 40,
                child: Icon(
                  Icons.download_rounded,
                  size: 19,
                  color: _ready
                      ? Colors.white
                      : Colors.white.withValues(alpha: .4),
                ),
              ),
            ),
          ),
        ),
    ],
  );

  ReservationBook get _reservations => ReservationBook(
    widget.store.preferences,
    profileId: widget.store.profile.id,
  );

  /// 预约下一季：写本机预约账本 + 加入追剧，更新检查发现新季后本地通知。
  /// 已预约再点则取消预约（追剧保留）。
  Future<void> _toggleReserve(Drama drama, {DateTime? expectedDate}) async {
    final book = _reservations;
    if (book.isReserved(drama.id)) {
      await book.cancel(drama.id);
      await FollowNotifier.syncReservations(widget.store);
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('已取消预约（追剧保留）'))));
      return;
    }
    // 无痕站源不落预约账本（剧名会进预约页与系统通知），
    // 与不新增收藏一致；取消已有预约上面已放行。
    if (widget.store.isIncognito(drama.source)) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无痕模式下不保存预约，关闭无痕后再预约'))));
      return;
    }
    // 带上待上线季的预计上线日期，到日系统定时提醒才排得上。
    await book.reserve(drama, note: tr('等下一季'), expectedDate: expectedDate);
    await FollowNotifier.syncReservations(
      widget.store,
      requestPermission: true,
    );
    if (!widget.store.isFavorite(drama.id)) {
      await widget.store.toggleFavorite(drama).catchError((Object _) {});
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('已预约「{0}」，更新后会提醒你', [drama.title]))),
    );
  }

  /// 下一季预约玻璃卡：仅当季数据里真有待上线季时出现，不凭空造季。
  Widget? _nextSeasonCard(DramaDetails details) {
    final next = details.seasons.where((season) => season.upcoming).firstOrNull;
    if (next == null) return null;
    final reserved = _reservations.isReserved(details.drama.id);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
      decoration: BoxDecoration(
        color: V3.glassCard,
        border: Border.all(color: V3.glassCardBorder),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        spacing: 12,
        children: [
          const Icon(Icons.calendar_month_rounded, size: 22, color: V3.rating),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 3,
              children: [
                Text(
                  tr('第 {0} 季 · 待上线', [next.number]),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: V3.textPrimary,
                  ),
                ),
                Text(
                  tr('上线后第一时间提醒你'),
                  style: const TextStyle(fontSize: 12, color: V3.textTertiary),
                ),
              ],
            ),
          ),
          Material(
            color: reserved ? V3.pillWhite : V3.glassCard,
            shape: StadiumBorder(
              side: BorderSide(
                color: reserved ? Colors.transparent : V3.glassCardBorder,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => unawaited(
                _toggleReserve(
                  details.drama,
                  expectedDate: DateTime.tryParse(next.drama.onlineDate),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 9,
                ),
                child: Text(
                  reserved ? tr('已预约') : tr('预约'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: reserved ? V3.onPillWhite : V3.textPrimary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 圆入口行：追剧 / 查全季 / 评分 / 相关，等分整行，圆钮约 44、
  /// 下标签 12sp。追剧一点切换，查全季仅多季或有待上线季时出现
  /// （单季无待上线季时点开只有自己一季，属无效入口，故隐藏，
  /// 其余三圆仍等分整行），评分展示真实评分/热度/播放，
  /// 相关拉同站同题材真实目录。
  Widget _circleEntries(DramaDetails details) {
    final seasons = details.seasons;
    final showSeasons =
        seasons.length > 1 || seasons.any((season) => season.upcoming);
    return Row(
      children: [
        Expanded(
          child: ListenableBuilder(
            listenable: widget.store,
            builder: (context, _) {
              final followed = widget.store.isFavorite(details.drama.id);
              return _circleEntry(
                key: const ValueKey('follow-toggle'),
                icon: followed ? Icons.check_rounded : Icons.add_rounded,
                label: tr('追剧'),
                active: followed,
                onTap: () => unawaited(_toggleFollow(details)),
              );
            },
          ),
        ),
        if (showSeasons)
          Expanded(
            child: _circleEntry(
              icon: Icons.layers_outlined,
              label: tr('查全季'),
              onTap: () => unawaited(_openSeasonsSheet(details)),
            ),
          ),
        Expanded(
          child: _circleEntry(
            icon: Icons.star_outline_rounded,
            label: tr('评分'),
            onTap: () => unawaited(_openRatingSheet(details)),
          ),
        ),
        Expanded(
          child: _circleEntry(
            icon: Icons.grid_view_rounded,
            label: tr('相关'),
            onTap: () => unawaited(_openRelatedSheet(details)),
          ),
        ),
      ],
    );
  }

  Widget _circleEntry({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) => Semantics(
    key: key,
    button: true,
    label: label,
    child: InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 7,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: active ? V3.pillWhite : V3.circleButton,
              shape: BoxShape.circle,
              border: Border.all(color: V3.glassCardBorder),
            ),
            child: Icon(
              icon,
              size: 20,
              color: active ? V3.onPillWhite : Colors.white,
            ),
          ),
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: V3.textSecondary),
          ),
        ],
      ),
    ),
  );

  /// 底部面板共用外壳：深色圆角 28 + 拖拽柄。
  Future<T?> _sheet<T>(Widget Function(BuildContext) builder) => _coveredByPage(
    () => showModalBottomSheet<T>(
      context: context,
      backgroundColor: V3.bgCard,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: builder,
    ),
  );

  /// 追剧一点切换：底层只有收藏与否（想看/在看/已看由观看历史
  /// 派生展示），不再弹三卡假选择；切换后用提示说明结果。
  Future<void> _toggleFollow(DramaDetails details) async {
    if (_followBusy) return;
    _followBusy = true;
    final drama = details.drama;
    final wasFollowed = widget.store.isFavorite(drama.id);
    try {
      await widget.store.toggleFavorite(drama);
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    } finally {
      _followBusy = false;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(wasFollowed ? tr('已取消追剧') : tr('已加入追剧'))),
    );
  }

  /// 评分面板：源站没有评论数据，不再挂「剧评」空面板；
  /// 只展示真实评分/热度/播放，无数据时如实说明。
  Future<void> _openRatingSheet(DramaDetails details) async {
    final drama = details.drama;
    await _sheet<void>(
      (sheet) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              Text(
                tr('评分'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: V3.textPrimary,
                ),
              ),
              Text(
                drama.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14, color: V3.textSecondary),
              ),
              if (drama.score.isNotEmpty ||
                  drama.heat.isNotEmpty ||
                  (drama.views.isNotEmpty && drama.views != '0'))
                Wrap(
                  spacing: 9,
                  runSpacing: 9,
                  children: [
                    if (drama.score.isNotEmpty)
                      _infoPill(
                        Icons.star_rounded,
                        tr('评分 {0}', [drama.score]),
                      ),
                    if (drama.heat.isNotEmpty)
                      _infoPill(
                        Icons.local_fire_department_rounded,
                        tr('热度 {0}', [drama.heat]),
                      ),
                    if (drama.views.isNotEmpty && drama.views != '0')
                      _infoPill(
                        Icons.play_arrow_rounded,
                        tr('播放 {0}', [_formatViews(drama.views)]),
                      ),
                  ],
                ),
              if (drama.score.isEmpty &&
                  drama.heat.isEmpty &&
                  (drama.views.isEmpty || drama.views == '0')) ...[
                const SizedBox(height: 12),
                const Icon(
                  Icons.star_outline_rounded,
                  size: 36,
                  color: V3.textTertiary,
                ),
                Text(
                  tr('暂无评分数据'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: V3.textSecondary,
                  ),
                ),
                Text(
                  tr('当前片源没有提供评分数据'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: V3.textTertiary),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoPill(IconData icon, String label) => DecoratedBox(
    decoration: BoxDecoration(
      color: V3.glassCard,
      border: Border.all(color: V3.glassCardBorder),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          Icon(icon, size: 15, color: V3.rating),
          Text(
            label,
            style: const TextStyle(fontSize: 13, color: V3.textPrimary),
          ),
        ],
      ),
    ),
  );

  /// 相关作品面板：同站同题材目录真实拉取，点选进详情。
  Future<void> _openRelatedSheet(DramaDetails details) async {
    final drama = details.drama;
    final repository = AppScope.of(context).repository;
    await _sheet<void>(
      (sheet) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Text(
                tr('相关作品'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: V3.textPrimary,
                ),
              ),
              FutureBuilder<CatalogPage>(
                future: repository.catalog(
                  drama.source,
                  category: drama.category,
                ),
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 36),
                      child: Center(
                        child: CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                    );
                  }
                  final items = [
                    for (final item in snapshot.data?.items ?? const <Drama>[])
                      if (item.id != drama.id) item,
                  ].take(12).toList();
                  if (items.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Text(
                        tr('暂无相关作品'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 14,
                          color: V3.textTertiary,
                        ),
                      ),
                    );
                  }
                  return ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(sheet).height * .55,
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: items.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, index) {
                        final item = items[index];
                        return Material(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(16),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () {
                              Navigator.pop(sheet);
                              unawaited(
                                _coveredByPage(
                                  () => openPage<void>(
                                    this.context,
                                    (_) => DetailPage(
                                      store: widget.store,
                                      drama: item,
                                    ),
                                  ),
                                ),
                              );
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 7,
                              ),
                              child: Row(
                                spacing: 12,
                                children: [
                                  SizedBox(
                                    width: 42,
                                    height: 58,
                                    child: DramaCover(drama: item, radius: 8),
                                  ),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      spacing: 4,
                                      children: [
                                        Text(
                                          item.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: V3.textPrimary,
                                          ),
                                        ),
                                        Text(
                                          [
                                            if (item.category.isNotEmpty)
                                              item.category,
                                            if (item.episodes > 0)
                                              tr('共 {0} 集', [item.episodes]),
                                            SourceSite.byId(item.source).name,
                                          ].join(' · '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: V3.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Icon(
                                    Icons.chevron_right_rounded,
                                    size: 20,
                                    color: V3.textTertiary,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 查全季面板：系列头（图标+剧名+全N季）+ 季卡列表（封面/季标/状态/
  /// 当前勾选）+ 去搜索。预约只留页面上的待上线季卡，面板内不再重复。
  Future<void> _openSeasonsSheet(DramaDetails details) async {
    final seasons = details.seasons.isNotEmpty
        ? details.seasons
        : [DramaSeason(number: 1, drama: details.drama)];
    final currentSeason =
        seasons
            .where((season) => season.drama.id == details.drama.id)
            .firstOrNull ??
        seasons.first;
    final aired = seasons.where((season) => !season.upcoming).toList();
    final latest = aired.isEmpty
        ? currentSeason.number
        : aired.map((season) => season.number).reduce(math.max);
    final picked = await _sheet<DramaSeason>((sheet) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 2, 20, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              Row(
                spacing: 12,
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: V3.glassCard,
                      border: Border.all(color: V3.glassCardBorder),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Icon(
                      Icons.layers_outlined,
                      size: 22,
                      color: V3.textPrimary,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4,
                      children: [
                        Row(
                          spacing: 8,
                          children: [
                            Flexible(
                              child: Text(
                                details.drama.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  color: V3.textPrimary,
                                ),
                              ),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: V3.glassCard,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 3,
                                ),
                                child: Text(
                                  tr('全 {0} 季', [seasons.length]),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: V3.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        Text(
                          currentSeason.number >= latest
                              ? tr('当前正在看第 {0} 季，已是最新一季', [
                                  currentSeason.number,
                                ])
                              : tr('当前正在看第 {0} 季', [currentSeason.number]),
                          style: const TextStyle(
                            fontSize: 12,
                            color: V3.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const Divider(height: 1, color: V3.glassCardBorder),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheet).height * .42,
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: seasons.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (context, index) {
                    final season = seasons[index];
                    final current = season.drama.id == details.drama.id;
                    final watched = widget.store.watched(season.drama.id);
                    final status = current
                        ? tr('正在查看')
                        : season.upcoming
                        ? tr('待上线')
                        : watched != null && !watched.finished
                        ? tr('看至第{0}集', [watched.episode])
                        : '';
                    return Material(
                      color: V3.glassCard,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: const BorderSide(color: V3.glassCardBorder),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: current || season.upcoming
                            ? null
                            : () => Navigator.pop(sheet, season),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
                          child: Row(
                            spacing: 12,
                            children: [
                              SizedBox(
                                width: 42,
                                height: 58,
                                child: DramaCover(
                                  drama: season.drama,
                                  radius: 8,
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  spacing: 5,
                                  children: [
                                    Row(
                                      spacing: 8,
                                      children: [
                                        DecoratedBox(
                                          decoration: BoxDecoration(
                                            color: V3.pillWhite,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 9,
                                              vertical: 2,
                                            ),
                                            child: Text(
                                              tr('第 {0} 季', [season.number]),
                                              style: const TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w700,
                                                color: V3.onPillWhite,
                                              ),
                                            ),
                                          ),
                                        ),
                                        if (status.isNotEmpty)
                                          Text(
                                            status,
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                              color: V3.textPrimary,
                                            ),
                                          ),
                                      ],
                                    ),
                                    Text(
                                      season.drama.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                        color: V3.textPrimary,
                                      ),
                                    ),
                                    Text(
                                      [
                                        SourceSite.byId(
                                          season.drama.source,
                                        ).name,
                                        if (season.drama.episodes > 0)
                                          tr('共 {0} 集', [
                                            season.drama.episodes,
                                          ]),
                                        if (season.onlineLabel
                                            case final label?)
                                          label,
                                      ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: V3.textTertiary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (current)
                                const Icon(
                                  Icons.check_circle_rounded,
                                  size: 23,
                                  color: Colors.white,
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(sheet);
                  unawaited(
                    _coveredByPage(
                      () => openPage<void>(
                        context,
                        (_) => SearchPage(
                          store: widget.store,
                          source: SourceSite.byId(details.drama.source),
                          query: details.drama.title,
                        ),
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.search_rounded, size: 17),
                label: Text(tr('没找到想看的季？去搜索')),
                style: TextButton.styleFrom(
                  foregroundColor: V3.textSecondary,
                  textStyle: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    });
    if (picked != null && mounted) await _selectSeason(picked);
  }

  /// 多线路 chips：选中白底黑字，未选玻璃胶囊；点选真实切换线路。
  Widget _lineChips(DramaDetails details) {
    if (!_v3) {
      return PlayLineChips(
        lines: details.playLines,
        currentId: details.lineId,
        onSelected: _selectLine,
      );
    }
    return Row(
      children: [
        Text(
          tr('线路'),
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: V3.textSecondary,
          ),
        ),
        const SizedBox(width: V3.chipGap),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: V3.chipGap,
              children: [
                for (final line in details.playLines)
                  _whiteChip(
                    label: line.name,
                    selected: line.id == details.lineId,
                    onTap: () => _selectLine(line.id),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _whiteChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) => FocusRing(
    radius: V3.radiusChip,
    child: Material(
      color: selected ? V3.pillWhite : V3.glassCard,
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? Colors.transparent : V3.glassCardBorder,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: V3.chipHeight,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: V3.chipPaddingH),
          child: Text(
            label,
            style: TextStyle(
              fontSize: V3.fontChip,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
              color: selected
                  ? V3.onPillWhite
                  : Colors.white.withValues(alpha: .85),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _episodeStatus(DramaDetails details, {bool autofocus = false}) =>
      FadeSwitcher(
        child: details.loading
            ? StatusView.loading(key: ValueKey('loading'))
            : _episodeError(details, autofocus),
      );

  Widget _episodeError(DramaDetails details, bool autofocus) {
    final unavailable = details.errorCode == 'source_unavailable';
    // 模块说「请点去验证」时，页面上就必须真有一个能点的入口。
    // 以前这里只有「重试」，撞上需要登录/人机验证的站就成了一句话死路。
    final needsVerify = !unavailable && _needsBrowserVerify(details.error);
    if (needsVerify) {
      // 这一笔很重要：验证页只列它认识的模块，不记下来用户就得自己翻。
      final source = details.drama.source;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(ModuleAuthStore.noteVerifyNeeded(source));
      });
    }
    return StatusView(
      key: const ValueKey('error'),
      title: unavailable
          ? tr('剧集已下架或不存在')
          : details.error != null
          ? tr('剧集信息暂时不可用')
          : tr('暂时没有可播放的集数'),
      message: unavailable
          ? tr('该剧集可能已被下架或删除。')
          : details.error ?? tr('可以更新剧集信息后重试。'),
      icon: Icons.error_outline_rounded,
      action: unavailable ? null : tr('重试'),
      onAction: unavailable ? null : details.load,
      secondaryAction: needsVerify ? tr('去验证') : null,
      onSecondaryAction: needsVerify
          ? () => openPage<void>(
                context,
                (_) => const LoginVerifyView(),
              )
          : null,
      autofocus: autofocus,
    );
  }

  /// 错误文案里出现这些词，说明卡在登录或人机验证上，重试是没用的。
  static bool _needsBrowserVerify(String? error) {
    final text = (error ?? '').toLowerCase();
    return text.contains('验证') ||
        text.contains('登录用户') ||
        text.contains('cloudflare') ||
        text.contains('cf_clearance') ||
        text.contains('cf_challenge');
  }

  Widget _episodeTitle(DramaDetails details, _Metrics m) {
    final current = _currentIndex(details);
    final summary = [
      tr('{0} 集', [details.episodes.length]),
      if (current != null) tr('当前第 {0} 集', [details.episodes[current].number]),
    ].join(' · ');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr('选集'),
          style: TextStyle(
            fontSize: m.section,
            fontWeight: FontWeight.w700,
            color: _v3 ? V3.textPrimary : null,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          summary,
          style: TextStyle(
            fontSize: m.summary,
            color: _v3
                ? V3.textTertiary
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _episodeHeader(DramaDetails details, _Metrics m) {
    if (!_v3) {
      return Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: _episodeTitle(details, m),
            ),
          ),
          if (_currentIndex(details) case final current?)
            TextButton(
              onPressed: () => _locate(current),
              child: Text(tr('定位当前')),
            ),
        ],
      );
    }
    // 参考图：左「选集」大粗体，右「共 N 集」灰小字。
    // 点右侧计数定位当前集，保留原定位能力。
    final current = _currentIndex(details);
    return Row(
      children: [
        Text(
          tr('选集'),
          style: TextStyle(
            fontSize: m.section,
            fontWeight: FontWeight.w800,
            color: V3.textPrimary,
          ),
        ),
        const Spacer(),
        // 分组只留下方横滑胶囊（与滑动分页同步、自动滚到当前段），
        // 不再另设「全部」选段面板与胶囊重复。
        Semantics(
          button: current != null,
          label: current != null ? tr('定位当前') : null,
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: current != null ? () => _locate(current) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Text(
                tr('共 {0} 集', [details.episodes.length]),
                style: TextStyle(fontSize: m.summary, color: V3.textTertiary),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _seasonRow(DramaDetails details, _Metrics m) => SeasonStrip(
    seasons: details.seasons,
    current: details.drama.id,
    store: widget.store,
    metaSize: m.meta,
    tagSize: m.tag,
    sectionSize: m.section,
    currentStatus: tr('正在浏览'),
    collapsed: AppScope.formFactorOf(context) == FormFactor.window,
    onSelected: (season) => unawaited(_selectSeason(season)),
  );

  void _selectLine(String lineId) {
    final details = _details!;
    if (lineId == details.lineId) return;
    // 与播放页内换线同语义：悬浮窗同集同进度换线继续播，不杀窗。
    _float?.session.switchLine(lineId);
    // 预开的播放句柄绑的是旧线路选集，作废重开。
    _handle?.dispose();
    _handle = null;
    details.selectLine(lineId);
  }

  Future<void> _selectSeason(DramaSeason season) async {
    final details = _details!;
    if (season.drama.id == details.drama.id) return;
    final floating = _float;
    if (floating != null) {
      // 与播放页内换季同语义：窗内切到该季续播，成功后详情跟随；
      // 失败留在原季，不出现详情新季、窗里旧季各播各的。
      final ok = await floating.session.playSeason(season);
      if (!mounted) return;
      if (!ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('{0}切换失败，请稍后重试', [season.label]))),
        );
        return;
      }
      _handle?.dispose();
      _handle = null;
      await details.selectSeason(season);
      return;
    }
    _handle?.dispose();
    _handle = null;
    await details.selectSeason(season);
  }

  Widget _wideGroupBar(DramaDetails details, _Metrics m) {
    // 分组只留胶囊：段少时平铺换行，段多时横滑；不再另设
    // 「全部」选段面板与胶囊重复（当前段由胶囊高亮标明）。
    if (details.groupCount <= 8) {
      return Wrap(
        spacing: 9,
        runSpacing: 9,
        children: [
          for (var group = 0; group < details.groupCount; group++)
            _groupChip(details, m, group),
        ],
      );
    }
    return SizedBox(
      height: m.chip + 6,
      child: ListView.separated(
        controller: _groupScroll,
        scrollDirection: Axis.horizontal,
        itemCount: details.groupCount,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, group) => _groupChip(details, m, group),
      ),
    );
  }

  Widget _groupChip(DramaDetails details, _Metrics m, int group) => _GroupChip(
    key: _groupKey(group),
    label: details.groupLabel(group),
    selected: group == details.group,
    metrics: m,
    v3: _v3,
    onPressed: () => details.selectGroup(group),
  );

  PageController _groupPagerFor(DramaDetails details) {
    final drama = details.drama.id;
    final pager = _groupPager;
    if (pager != null && drama == _groupPagerDrama) return pager;
    if (pager != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => pager.dispose());
    }
    _groupPagerDrama = drama;
    _groupTarget = null;
    _groupDragging = false;
    return _groupPager = PageController(initialPage: details.group);
  }

  Widget _swipeGroups(DramaDetails details, _Metrics m, {double gutter = 0}) {
    final pager = _groupPagerFor(details);
    final group = details.group;
    WidgetsBinding.instance.addPostFrameCallback((_) => _followGroup(group));
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final columns = _EpisodeColumnsScope.of(context);
        double heightOf(int group) {
          final rows = (details.episodesIn(group).length / columns).ceil();
          return rows * extent + math.max(0, rows - 1) * m.cellGap;
        }

        return NotificationListener<ScrollNotification>(
          onNotification: (notification) =>
              _groupScrolled(notification, details),
          child: AnimatedBuilder(
            animation: pager,
            builder: (context, child) {
              final page =
                  pager.hasClients &&
                      pager.positions.length == 1 &&
                      pager.position.hasContentDimensions
                  ? pager.page ?? group.toDouble()
                  : group.toDouble();
              final last = details.groupCount - 1;
              final low = page.floor().clamp(0, last);
              final high = (low + 1).clamp(0, last);
              return SizedBox(
                height: lerpDouble(heightOf(low), heightOf(high), page - low),
                child: child,
              );
            },
            child: PageView.builder(
              key: ValueKey(details.drama.id),
              controller: pager,
              itemCount: details.groupCount,
              itemBuilder: (context, group) => OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: gutter),
                  child: _groupRows(details, m, group, columns, extent),
                ),
              ),
            ),
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth - gutter * 2),
        child: body,
      ),
    );
  }

  bool _groupScrolled(ScrollNotification notification, DramaDetails details) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _groupDragging = true;
      _groupTarget = null;
    } else if (notification is ScrollEndNotification && _groupDragging) {
      _groupDragging = false;
      final page = _groupPager?.page?.round();
      if (page != null && page != details.group) _swipeTo(details, page);
    }
    return false;
  }

  void _followGroup(int group) {
    final pager = _groupPager;
    if (!mounted || pager == null || !pager.hasClients || _groupDragging) {
      return;
    }
    final page = pager.page;
    if (page == null || _groupTarget == group) return;
    if ((page - group).abs() < .01) return;
    final from = page.round();
    if ((group - from).abs() > 1) {
      pager.jumpToPage(group > from ? group - 1 : group + 1);
    }
    _groupTarget = group;
    unawaited(
      pager
          .animateToPage(
            group,
            duration: Motion.of(context, Motion.long),
            curve: Motion.standard,
          )
          .whenComplete(() {
            if (_groupTarget == group) _groupTarget = null;
          }),
    );
  }

  void _renewKeys(String drama) {
    if (drama == _keyedDrama) return;
    _keyedDrama = drama;
    _currentEpisode = GlobalKey();
    _groupKeys.clear();
  }

  GlobalKey _groupKey(int group) {
    while (_groupKeys.length <= group) {
      _groupKeys.add(GlobalKey());
    }
    return _groupKeys[group];
  }

  void _swipeTo(DramaDetails details, int group) {
    details.selectGroup(group);
    _revealGroupChip(group);
  }

  void _revealGroupChip(int group) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _groupKey(group).currentContext;
      if (chip == null || !chip.mounted) return;
      final position = Scrollable.maybeOf(
        chip,
        axis: Axis.horizontal,
      )?.position;
      final box = chip.findRenderObject();
      if (position == null || box == null) return;
      unawaited(
        position.ensureVisible(
          box,
          alignment: .5,
          duration: Motion.of(chip, Motion.medium),
          curve: Motion.standard,
        ),
      );
    });
  }

  int _columnsFor(DramaDetails details, _Metrics m, double width) {
    if (!episodesNamed(details.episodes)) return m.columnsFor(width);
    return math.max(1, ((width + m.cellGap) / (280 + m.cellGap)).floor());
  }

  double _cellExtent(DramaDetails details, _Metrics m) {
    final named = episodesNamed(details.episodes);
    final base = named && m.columns == 0 ? 44.0 : m.cell;
    final text = named && m.columns == 0 ? 14.0 : m.cellText;
    return math.max(base, MediaQuery.textScalerOf(context).scale(text) + 24);
  }

  Widget _grid(DramaDetails details, _Metrics m) {
    final extent = _cellExtent(details, m);
    final body = Builder(
      builder: (context) {
        final fade = Motion.of(context, Motion.medium);
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: fade == Duration.zero ? 1 : 0, end: 1),
          duration: fade,
          curve: Motion.standard,
          builder: (context, value, child) =>
              Opacity(opacity: value, child: child),
          child: _groupRows(
            details,
            m,
            details.group,
            _EpisodeColumnsScope.of(context),
            extent,
          ),
        );
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) => _EpisodeColumnsScope(
        columns: _columnsFor(details, m, constraints.maxWidth),
        child: body,
      ),
    );
  }

  Widget _groupRows(
    DramaDetails details,
    _Metrics m,
    int group,
    int columns,
    double extent,
  ) {
    final current = _currentIndex(details);
    final start = group * episodeGroupSize;
    final episodes = details.episodesIn(group);
    final named = episodesNamed(details.episodes);
    Widget cell(int offset) {
      final index = start + offset;
      final episode = episodes[offset];
      return _EpisodeCell(
        key: index == current
            ? _currentEpisode
            : ValueKey('episode-${episode.number}'),
        episode: episode,
        named: named,
        metrics: m,
        current: index == current,
        watched: current != null && index < current,
        v3: _v3,
        onPressed: () => unawaited(_playFloating(index)),
      );
    }

    return Column(
      spacing: m.cellGap,
      children: [
        for (var row = 0; row < episodes.length; row += columns)
          SizedBox(
            height: extent,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: m.cellGap,
              children: [
                for (var offset = row; offset < row + columns; offset++)
                  Expanded(
                    child: offset < episodes.length
                        ? cell(offset)
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _GroupChip extends StatelessWidget {
  const _GroupChip({
    super.key,
    required this.label,
    required this.selected,
    required this.metrics,
    required this.onPressed,
    this.v3 = false,
  });
  final String label;
  final bool selected;
  final _Metrics metrics;
  final VoidCallback onPressed;
  final bool v3;

  @override
  Widget build(BuildContext context) {
    if (!v3) {
      return FocusRing(
        radius: metrics.chipRadius,
        child: PillButton(
          label: label,
          dense: true,
          style: selected ? PillStyle.primary : PillStyle.chip,
          onPressed: onPressed,
        ),
      );
    }
    // 选集分段胶囊（1-20/21-40…）：选中白底黑字，未选玻璃胶囊。
    return FocusRing(
      radius: V3.radiusChip,
      child: Material(
        color: selected ? V3.pillWhite : V3.glassCard,
        shape: StadiumBorder(
          side: BorderSide(
            color: selected ? Colors.transparent : V3.glassCardBorder,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: Container(
            height: V3.chipHeight,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: V3.chipPaddingH),
            child: Text(
              label,
              style: TextStyle(
                fontSize: V3.fontChip,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w600,
                color: selected
                    ? V3.onPillWhite
                    : Colors.white.withValues(alpha: .85),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EpisodeCell extends StatelessWidget {
  const _EpisodeCell({
    super.key,
    required this.episode,
    required this.named,
    required this.metrics,
    required this.current,
    required this.watched,
    required this.onPressed,
    this.v3 = false,
  });
  final Episode episode;
  final bool named;
  final _Metrics metrics;
  final bool current;
  final bool watched;
  final bool v3;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final skin = appSkinOf(context);
    final dark = theme.brightness == Brightness.dark;
    final radius = BorderRadius.circular(metrics.cellRadius);
    // 当前集与主按钮同一套：强调色的容器档，深色浅色都自动配对，不再写死黑白。
    final inverseFill = theme.colorScheme.primaryContainer;
    final inverseText = theme.colorScheme.onPrimaryContainer;
    final style = TextStyle(
      fontSize: named && metrics.columns == 0 ? 14 : metrics.cellText,
      // 参考图集数格数字近白半粗；已看只轻微降灰，不消失。
      fontWeight: v3
          ? current
                ? FontWeight.w700
                : FontWeight.w600
          : current
          ? FontWeight.w700
          : watched
          ? FontWeight.w400
          : FontWeight.w500,
      color: v3
          ? current
                ? V3.onPillWhite
                : watched
                ? V3.textSecondary
                : V3.textPrimary
          : current
          ? inverseText
          : watched
          ? skin.tertiaryText
          : skin.primaryText,
    );
    return FocusRing(
      radius: metrics.cellRadius,
      child: Semantics(
        button: true,
        label: [
          named ? episode.label : tr('第 {0} 集', [episode.number]),
          if (episode.vip) 'VIP',
        ].join(tr('，')),
        excludeSemantics: true,
        child: Material(
          // V3 集数格：当前集白格黑字，其余玻璃格白字。
          color: v3
              ? current
                    ? V3.pillWhite
                    : V3.glassCard
              : current
              ? inverseFill
              : Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: current
                ? BorderSide.none
                : BorderSide(color: v3 ? V3.glassCardBorder : skin.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (named)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      14,
                      0,
                      episode.vip ? 36 : 14,
                      0,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        episode.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                  )
                else
                  Center(child: Text('${episode.number}', style: style)),
                if (episode.vip)
                  Positioned(
                    right: 5,
                    top: 4,
                    child: Text(
                      'VIP',
                      style: TextStyle(
                        fontSize: metrics.cellText - 7,
                        fontWeight: FontWeight.w800,
                        color: dark ? vipGold : const Color(0xFFB08200),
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

class _DescriptionDialog extends StatefulWidget {
  const _DescriptionDialog({required this.drama});
  final Drama drama;

  @override
  State<_DescriptionDialog> createState() => _DescriptionDialogState();
}

class _DescriptionDialogState extends State<_DescriptionDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null) return KeyEventResult.ignored;
    if (_scroll.hasClients) {
      final position = _scroll.position;
      _scroll.animateTo(
        (position.pixels + step).clamp(0, position.maxScrollExtent),
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) => _onKey(event),
    child: AlertDialog(
      title: Text(widget.drama.title),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              Text(
                widget.drama.description,
                style: const TextStyle(fontSize: 16, height: 1.7),
              ),
              TranslatedText(
                widget.drama.description,
                style: const TextStyle(
                  fontSize: 16,
                  height: 1.7,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    ),
  );
}

class _OtherFollowsDialog extends StatefulWidget {
  const _OtherFollowsDialog({required this.store, required this.drama});
  final LocalStore store;
  final Drama drama;

  @override
  State<_OtherFollowsDialog> createState() => _OtherFollowsDialogState();
}

class _OtherFollowsDialogState extends State<_OtherFollowsDialog> {
  Set<String>? _followed;
  final _busy = <String>{};
  String? _error;

  List<LocalProfile> get _others => [
    for (final profile in widget.store.profiles)
      if (!profile.admin) profile,
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final followed = await widget.store.profilesFollowing(widget.drama.id);
      if (mounted) setState(() => _followed = followed);
    } catch (failure) {
      if (mounted) {
        setState(() {
          _followed = {};
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
  }

  Future<void> _toggle(LocalProfile profile, bool next) async {
    if (_busy.contains(profile.id)) return;
    setState(() {
      _busy.add(profile.id);
      _error = null;
      if (next) {
        _followed!.add(profile.id);
      } else {
        _followed!.remove(profile.id);
      }
    });
    try {
      await widget.store.setFavoriteForProfile(
        profile.id,
        widget.drama,
        following: next,
      );
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        if (next) {
          _followed!.remove(profile.id);
        } else {
          _followed!.add(profile.id);
        }
        _error = failure is StateError ? failure.message : '$failure';
      });
    } finally {
      if (mounted) setState(() => _busy.remove(profile.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final followed = _followed;
    final others = _others;
    final firstEnabled = others.indexWhere(
      (profile) =>
          (followed?.contains(profile.id) ?? false) ||
          profile.allows(widget.drama.source),
    );
    return AlertDialog(
      title: Text(tr('为其他用户追剧')),
      content: SizedBox(
        width: 420,
        child: followed == null
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  heightFactor: 1,
                  child: SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                ),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 360),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final (index, profile) in others.indexed)
                          Builder(
                            builder: (context) {
                              final checked = followed.contains(profile.id);
                              final allowed = profile.allows(
                                widget.drama.source,
                              );
                              final enabled =
                                  (checked || allowed) &&
                                  !_busy.contains(profile.id);
                              final subtitle = !allowed
                                  ? tr('未开放此站源')
                                  : !profile.browse
                                  ? tr('仅看追剧')
                                  : null;
                              return TileFocus(
                                builder: (focusNode) => ListTile(
                                  focusNode: focusNode,
                                  autofocus: index == firstEnabled,
                                  enabled: enabled,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  title: Text(
                                    profile.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: subtitle == null
                                      ? null
                                      : Text(subtitle),
                                  trailing: ExcludeFocus(
                                    child: Checkbox(
                                      value: checked,
                                      onChanged: enabled
                                          ? (value) =>
                                                _toggle(profile, value ?? false)
                                          : null,
                                    ),
                                  ),
                                  onTap: enabled
                                      ? () => _toggle(profile, !checked)
                                      : null,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                  if (_error case final error?)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        error,
                        style: TextStyle(fontSize: 14, color: colors.error),
                      ),
                    ),
                ],
              ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: followed != null && firstEnabled < 0,
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('完成')),
          ),
        ),
      ],
    );
  }
}

class _DetailSplitScope extends InheritedWidget {
  const _DetailSplitScope({required this.split, required super.child});
  final bool split;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DetailSplitScope>()!.split;

  @override
  bool updateShouldNotify(_DetailSplitScope oldWidget) =>
      split != oldWidget.split;
}

class _EpisodeColumnsScope extends InheritedWidget {
  const _EpisodeColumnsScope({required this.columns, required super.child});
  final int columns;

  static int of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_EpisodeColumnsScope>()!
      .columns;

  @override
  bool updateShouldNotify(_EpisodeColumnsScope oldWidget) =>
      columns != oldWidget.columns;
}
