import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../background_playback.dart';
import '../../diary_service.dart';
import '../../follow_notifications.dart';
import '../../ios_av_player.dart';
import '../../models.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../reserve/reservation_book.dart';
import '../../reserve/reserve_recommend.dart';
import '../../reserve/taste_profile.dart';
import '../../wide_window.dart';
import '../app_scope.dart';
import 'audio_player_page.dart';
import 'landscape_player_page.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'player_page.dart';
import 'player_surface.dart' show PlaybackLoading;
import 'portrait_player_page.dart';
import '../widgets/cover_image.dart';
import 'television_player_page.dart';
import 'window_fullscreen.dart';

class PlaybackPage extends StatefulWidget {
  const PlaybackPage({
    super.key,
    required this.store,
    required this.handle,
    this.startFullscreen = false,
    this.returnHandleOnExit = false,
  });
  final LocalStore store;
  final PlaybackHandle handle;

  /// 手机宽视频入页即转横屏全屏，全屏返回直接退页，不落横屏小窗页。
  final bool startFullscreen;

  /// 退页时把句柄交还停靠（供详情悬浮窗取回，含暂停态），
  /// 不受 keepPlayingOnExit 限制。
  final bool returnHandleOnExit;

  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  // 从悬浮窗进全屏时入页即全屏（Pad/桌面/窗口形态同样生效，
  // 此前 startFullscreen 只被手机宽视频分支消费，其余落中间页
  // 还要再点一次全屏）。
  late final _padFullscreen = ValueNotifier(widget.startFullscreen);

  /// 宽高比未测出时的等待上限：超时落竖屏页，避免无尺寸流卡死。
  bool _aspectWaitExpired = false;
  Timer? _aspectTimer;
  bool _fullscreenApplied = false;
  bool _windowFullscreen = false;
  final _pageScope = FocusScopeNode(debugLabel: 'playbackPage');
  final _pip = PictureInPicture.instance;
  late bool _wideVideo = _measure();
  late bool _aspectKnown = _session.aspectKnown;
  late bool _audio = _session.audio;
  MediaQueryData? _media;
  Widget? _pageBeforeMini;
  bool _shown = false;
  bool _locked = false;

  /// 本页真播过（防一进页就是已播完状态误触发无限流推荐）。
  bool _sawPlaying = false;

  /// 看完无限流：已处理（触发过/取消过）的剧，同一部不重复推。
  /// 倒计时是播放页底部浮层，不是弹窗，不挡画面其余操作。
  String? _infiniteHandledFor;
  bool _infiniteOpen = false;
  bool _infiniteFetching = false;
  int _infiniteGen = 0;
  List<Drama> _infiniteCandidates = const [];
  TasteProfile? _infiniteTaste;
  int _infiniteIndex = 0;
  final _infiniteRemain = ValueNotifier<int>(
    ReserveRecommend.countdownSeconds * 1000,
  );
  Timer? _infiniteTimer;
  Timer? _infiniteRetryTimer;
  Drama? _infiniteCurrent;
  DramaSeason? _infiniteUpcoming;
  bool _infiniteReserved = false;
  Future<({List<Drama> candidates, TasteProfile taste})>? _infinitePrefetch;
  String? _infinitePrefetchFor;
  final _infiniteDetailCache = <String, Future<DramaDetail?>>{};
  bool _forceDispose = false;
  bool _televisionCached = false;
  BackgroundPlaybackController? _backgroundPlayback;
  Player? _bound;
  final _playbackStreams = <StreamSubscription<Object>>[];

  PlaybackSession get _session => widget.handle.session;

  bool _measure() =>
      _session.aspectKnown && _session.aspectRatio >= 1 && !_session.audio;

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  @override
  void initState() {
    super.initState();
    // 进播放页即看画面：清掉听剧模式，否则听剧会话停靠后
    // 被取回永远是音频页、再也看不到画面。
    if (_session.listenOnly) _session.setListenOnly(false);
    _session.setDocked(false);
    _session.setForeground(
      playerVisible(WidgetsBinding.instance.lifecycleState),
    );
    _session.addListener(_changed);
    _session.onEngineFellBack = (engine, reason) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(_session.fallbackNote ?? tr('已切换 mpv 播放'))),
      );
    };
    widget.store.addListener(_sync);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    _pip.onDiagnostic = _recordPiPDiagnostic;
    if (Platform.isIOS) _pip.onSeek = _seekInPictureInPicture;
    _bind();
    if (!_session.aspectKnown && !_session.audio) {
      _aspectTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _aspectWaitExpired = true);
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _backgroundPlayback = AppScope.of(context).backgroundPlayback;
    _televisionCached = _television;
    if (widget.startFullscreen &&
        !_fullscreenApplied &&
        (desktopPlatform ||
            AppScope.formFactorOf(context) != FormFactor.phone)) {
      _fullscreenApplied = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _padFullscreen.value) _applyPadFullscreen(true);
      });
    }
  }

  @override
  void didUpdateWidget(covariant PlaybackPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_sync);
      widget.store.addListener(_sync);
      _sync();
    }
  }

  @override
  void dispose() {
    _session.removeListener(_changed);
    if (_session.onEngineFellBack != null) _session.onEngineFellBack = null;
    widget.store.removeListener(_sync);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    if (_pip.onDiagnostic == _recordPiPDiagnostic) _pip.onDiagnostic = null;
    if (_pip.onSeek == _seekInPictureInPicture) _pip.onSeek = null;
    _pip.clear();
    if (_pip.window) {
      unawaited(_restore());
      if (_windowFullscreen) {
        unawaited(
          WideWindow.instance.transition(
            () => setWindowFullScreen(false, waitForTransition: true),
          ),
        );
      }
      unawaited(WideWindow.instance.restore());
    }
    _unbind();
    _aspectTimer?.cancel();
    _infiniteTimer?.cancel();
    _infiniteRetryTimer?.cancel();
    _infiniteRemain.dispose();
    _pageScope.dispose();
    if (_padFullscreen.value) _applyPadFullscreen(false);
    _padFullscreen.dispose();
    unawaited(AppDevice.resetBrightness());
    // returnHandleOnExit 时无条件交还停靠：不受 keepPlayingOnExit
    // 限制，暂停/报错态也交回；只保留显式关闭、电视、会话失效、
    // 资料锁定与无停靠控制器这几道安全闸。
    // 画中画进行中退出页面：小窗要悬浮保留，不能 dispose 掉播放器，
    // 否则原生 PiP 控制器随实例一起销毁、小窗直接关掉。PiP 态豁免
    // 退出续播开关（AvPlayer 桥读自身 pipActive，mpv 线读 PiP 单例）。
    final pipPlatform = _session.player.platform;
    final pipActive =
        (pipPlatform is IOSAvPlayer && pipPlatform.pipActive.value) ||
        _pip.active;
    final canDock =
        !_forceDispose &&
        !_televisionCached &&
        _session.usable &&
        !widget.store.locked &&
        _backgroundPlayback != null &&
        (widget.returnHandleOnExit ||
            pipActive ||
            (_session.keepPlayingOnExit &&
                !_session.paused &&
                _session.error == null));
    if (canDock) {
      _backgroundPlayback!.dock(widget.handle, deferNotify: true);
    } else {
      widget.handle.dispose();
    }
    super.dispose();
  }

  void _changed() {
    _bind();
    _sync();
    if (_session.player.state.playing) _sawPlaying = true;
    // 浮层倒计时中用户自己恢复播放（拖回/重播）：收起浮层，
    // 再次看完时重新推荐。
    if (_infiniteOpen &&
        _session.player.state.playing &&
        !_session.player.state.completed) {
      _closeInfinite(unmark: true);
    }
    _maybePrefetchInfinite();
    _maybeInfinite();
    final wide = _measure();
    final audio = _session.audio;
    final aspectKnown = _session.aspectKnown;
    if (wide != _wideVideo || audio != _audio || aspectKnown != _aspectKnown) {
      setState(() {
        _wideVideo = wide;
        _audio = audio;
        _aspectKnown = aspectKnown;
      });
    }
    if (_session.locked != _locked) {
      _locked = _session.locked;
      _holdOrientation(_locked);
    }
  }

  /// 看完无限流开关：设置 › 播放偏好「看完自动推荐」，
  /// 与自动连播任一关掉都不推（看完就停）。
  bool get _infiniteEnabled =>
      widget.store.playbackPreferences.autoAdvance &&
      widget.store.playbackPreferences.reserveRecommend;

  /// 已到整部/整季结尾：无下一集、无可播的下一季。
  bool get _atSeriesEnd {
    final session = _session;
    return !session.preview &&
        !session.listenOnly &&
        !session.sleepAtEpisodeEnd &&
        !session.hasNext &&
        session.detail.nextSeason == null &&
        session.error == null;
  }

  DramaSeason? get _upcomingSeason {
    final seasons = _session.detail.seasons;
    final at = seasons.indexWhere(
      (season) => season.drama.id == _session.detail.drama.id,
    );
    if (at < 0) return null;
    return seasons.skip(at + 1).where((season) => season.upcoming).firstOrNull;
  }

  /// 拉同类候选并提前拉首选详情，倒计时到点直接开播。
  Future<({List<Drama> candidates, TasteProfile taste})> _fetchInfinite(
    Drama drama,
  ) {
    final scope = AppScope.of(context);
    final future = ReserveRecommend.fetch(
      repository: scope.repository,
      store: widget.store,
      current: drama,
      excludeIds: {
        for (final season in _session.detail.seasons) season.drama.id,
      },
      excludeTitles: {
        for (final season in _session.detail.seasons) season.drama.title,
      },
    );
    unawaited(
      future.then((fetched) {
        if (fetched.candidates.isEmpty) return;
        final top = fetched.candidates.first;
        _infiniteDetailCache.putIfAbsent(
          top.id,
          () => scope.repository
              .detail(top)
              .timeout(const Duration(seconds: 10))
              .then<DramaDetail?>((detail) => detail, onError: (_) => null),
        );
      }, onError: (_) {}),
    );
    return future;
  }

  /// 最后一集播到尾段就预取候选，看完不用干等拉取。
  void _maybePrefetchInfinite() {
    if (!mounted || _infiniteOpen || !_infiniteEnabled || !_atSeriesEnd) {
      return;
    }
    final state = _session.player.state;
    if (!state.playing || state.completed) return;
    if (state.duration <= Duration.zero) return;
    if (state.position < const Duration(seconds: 5) ||
        state.duration - state.position > const Duration(seconds: 90)) {
      return;
    }
    final drama = _session.detail.drama;
    if (_infinitePrefetchFor == drama.id) return;
    _infinitePrefetchFor = drama.id;
    _infiniteDetailCache.clear();
    _infinitePrefetch = _fetchInfinite(drama);
  }

  /// 整部/整季看完直接推荐同类剧接着播（无限流打发），
  /// 不弹窗：底部浮层倒计时，可取消/换一部/立即播放。
  /// 睡眠定时、刷一刷预览、听剧、小窗时不推。
  void _maybeInfinite() {
    if (!mounted ||
        _infiniteOpen ||
        !_sawPlaying ||
        _shown ||
        !_infiniteEnabled ||
        !_atSeriesEnd) {
      return;
    }
    final session = _session;
    if (session.loading || !session.player.state.completed) return;
    final drama = session.detail.drama;
    if (_infiniteHandledFor == drama.id) return;
    if (ModalRoute.of(context)?.isCurrent != true) {
      // 上面还压着别的页：先不推，回来再触发，不在别的页底下偷播。
      _scheduleInfiniteRetry();
      return;
    }
    _infiniteHandledFor = drama.id;
    unawaited(_startInfinite(drama, _upcomingSeason));
  }

  void _scheduleInfiniteRetry() {
    if (_infiniteRetryTimer?.isActive ?? false) return;
    _infiniteRetryTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) _maybeInfinite();
    });
  }

  Future<void> _startInfinite(Drama drama, DramaSeason? upcoming) async {
    final gen = ++_infiniteGen;
    setState(() {
      _infiniteOpen = true;
      _infiniteFetching = true;
      _infiniteCurrent = drama;
      _infiniteUpcoming = upcoming;
      _infiniteReserved = false;
      _infiniteCandidates = const [];
      _infiniteIndex = 0;
    });
    // 下一季待上线顺手静默预约（开关开着即同意无限流）：
    // 不加收藏、不弹通知权限，浮层里写明已预约。
    if (upcoming != null) unawaited(_silentReserve(drama, upcoming, gen));
    ({List<Drama> candidates, TasteProfile taste}) fetched;
    try {
      fetched =
          await (_infinitePrefetchFor == drama.id && _infinitePrefetch != null
                  ? _infinitePrefetch!
                  : _fetchInfinite(drama))
              .timeout(const Duration(seconds: 12));
      if (fetched.candidates.isEmpty && gen == _infiniteGen) {
        // 预取时没挑到再试一次（网络/候选池刚恢复）。
        _infinitePrefetchFor = null;
        _infinitePrefetch = null;
        fetched = await _fetchInfinite(
          drama,
        ).timeout(const Duration(seconds: 12));
      }
    } catch (_) {
      fetched = (candidates: const [], taste: TasteProfile.build());
    }
    if (!mounted || gen != _infiniteGen) return;
    if (ModalRoute.of(context)?.isCurrent != true) {
      _closeInfinite(unmark: true);
      _scheduleInfiniteRetry();
      return;
    }
    if (fetched.candidates.isEmpty) {
      final reserved = _infiniteReserved;
      _closeInfinite();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            reserved ? tr('已预约「{0}」，暂时没找到同类剧', [drama.title]) : tr('暂时没找到同类剧'),
          ),
        ),
      );
      return;
    }
    setState(() {
      _infiniteFetching = false;
      _infiniteCandidates = fetched.candidates;
      _infiniteTaste = fetched.taste;
      _infiniteIndex = 0;
    });
    _startInfiniteCountdown(gen);
  }

  Future<void> _silentReserve(
    Drama drama,
    DramaSeason upcoming,
    int gen,
  ) async {
    // 无痕站源不静默落预约账本（剧名会进预约页与系统通知）。
    if (widget.store.isIncognito(drama.source)) return;
    try {
      final book = ReservationBook(
        widget.store.preferences,
        profileId: widget.store.profile.id,
      );
      if (!book.isReserved(drama.id)) {
        await book.reserve(
          drama,
          note: tr('等下一季'),
          expectedDate: DateTime.tryParse(upcoming.drama.onlineDate),
        );
        await FollowNotifier.syncReservations(widget.store);
      }
      if (mounted && gen == _infiniteGen && _infiniteOpen) {
        setState(() => _infiniteReserved = true);
      } else if (gen == _infiniteGen) {
        _infiniteReserved = true;
      }
    } catch (_) {
      // 预约失败不挡推荐，用户还能在详情页手动预约。
    }
  }

  void _startInfiniteCountdown(int gen) {
    _infiniteTimer?.cancel();
    _infiniteRemain.value = ReserveRecommend.countdownSeconds * 1000;
    _infiniteTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted || gen != _infiniteGen) {
        _infiniteTimer?.cancel();
        return;
      }
      // 倒计时中途关掉看完自动推荐/自动连播（含同步过来的
      // 设置）：立即收起，不再自动接着播。
      if (!_infiniteEnabled) {
        _closeInfinite();
        return;
      }
      _infiniteRemain.value -= 100;
      if (_infiniteRemain.value <= 0) {
        _infiniteTimer?.cancel();
        unawaited(_playInfinitePick());
      }
    });
  }

  void _closeInfinite({bool unmark = false}) {
    _infiniteGen++;
    _infiniteTimer?.cancel();
    if (unmark) _infiniteHandledFor = null;
    if (mounted && _infiniteOpen) {
      setState(() => _infiniteOpen = false);
    } else {
      _infiniteOpen = false;
    }
  }

  void _swapInfinite() {
    if (_infiniteCandidates.length < 2) return;
    setState(
      () => _infiniteIndex = (_infiniteIndex + 1) % _infiniteCandidates.length,
    );
    _startInfiniteCountdown(_infiniteGen);
  }

  Future<void> _playInfinitePick() async {
    if (_infiniteCandidates.isEmpty) return;
    final first = _infiniteCandidates[_infiniteIndex];
    final candidates = _infiniteCandidates;
    _closeInfinite();
    await _playRecommended(first, candidates);
  }

  /// 倒计时到点自动播放推荐剧：首选详情拉不到/无集/VIP 时
  /// 按候选顺序兜底，全失败留在本页并提示，不黑屏不串剧。
  /// 推荐剧看完后新页同样触发无限流，一部接一部。
  Future<void> _playRecommended(Drama first, List<Drama> candidates) async {
    if (ModalRoute.of(context)?.isCurrent != true) {
      _infiniteHandledFor = null;
      _scheduleInfiniteRetry();
      return;
    }
    final scope = AppScope.of(context);
    final ordered = [
      first,
      for (final drama in candidates)
        if (drama.id != first.id) drama,
    ];
    for (final drama in ordered) {
      DramaDetail? detail;
      try {
        detail =
            await (_infiniteDetailCache[drama.id] ??
                scope.repository
                    .detail(drama)
                    .timeout(const Duration(seconds: 10)));
      } catch (_) {
        continue;
      }
      if (detail == null) continue;
      if (!mounted) return;
      if (detail.episodes.isEmpty) continue;
      final episode = detail.episodes.first;
      if (episode.vip && SourceSite.byId(drama.source).vipPrompt) continue;
      if (ModalRoute.of(context)?.isCurrent != true) {
        _infiniteHandledFor = null;
        _scheduleInfiniteRetry();
        return;
      }
      // 拉推荐详情期间用户已重播/拖回本集：不能再 pushReplacement
      // 把正在看的集顶掉；取消标记，下次看完重新推荐。
      if (_session.player.state.playing && !_session.player.state.completed) {
        _infiniteHandledFor = null;
        return;
      }
      final handle = PlaybackHandle(
        repository: scope.repository,
        store: widget.store,
        detail: detail,
        index: 0,
        autoplay: true,
        preopen: widget.store.playbackPreferences.preopens(
          television: scope.television,
        ),
        television: scope.television,
      );
      // 旧会话已播完：强制释放不许停靠，免得新剧播着旧剧小条还在。
      _forceDispose = true;
      _session.setPlaying(false);
      await Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => PlaybackPage(store: widget.store, handle: handle),
        ),
      );
      return;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('推荐的剧暂时播不了'))));
  }

  /// 无限流倒计时浮层：贴播放页底部，不弹窗、不挡其余操作。
  Widget _infiniteOverlay() {
    final current = _infiniteCurrent;
    if (!_infiniteOpen || current == null) return const SizedBox.shrink();
    final upcoming = _infiniteUpcoming;
    final colors = Theme.of(context).colorScheme;
    return Positioned(
      left: 12,
      right: 12,
      bottom: MediaQuery.paddingOf(context).bottom + 12,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Material(
            elevation: 8,
            borderRadius: BorderRadius.circular(20),
            color: colors.surfaceContainerHigh,
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
              child: _infiniteFetching
                  ? Row(
                      spacing: 12,
                      children: [
                        const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.4),
                        ),
                        Expanded(child: Text(tr('看完了，正在为你挑同类好剧'))),
                        TextButton(
                          onPressed: () => _closeInfinite(),
                          child: Text(tr('取消')),
                        ),
                      ],
                    )
                  : _infiniteCountdownContent(current, upcoming),
            ),
          ),
        ),
      ),
    );
  }

  Widget _infiniteCountdownContent(Drama current, DramaSeason? upcoming) {
    final drama = _infiniteCandidates[_infiniteIndex];
    final taste = _infiniteTaste;
    final reasons = taste == null
        ? const <String>[]
        : ReserveRecommend.reasons(
            current: current,
            candidate: drama,
            taste: taste,
          );
    final meta = [
      if (drama.category.isNotEmpty) drama.category,
      if (drama.episodes > 0) tr('共 {0} 集', [drama.episodes]),
      if (drama.score.isNotEmpty) drama.score,
    ].join(' · ');
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Row(
          spacing: 12,
          children: [
            SizedBox(
              width: 46,
              height: 64,
              child: DramaCover(drama: drama, radius: 8),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3,
                children: [
                  Text(
                    tr('看完了，为你接着播同类剧'),
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                  Text(
                    drama.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (meta.isNotEmpty)
                    Text(meta, style: TextStyle(fontSize: 12, color: muted)),
                  if (upcoming != null)
                    Text(
                      _infiniteReserved
                          ? tr('第 {0} 季待上线，已预约，上线提醒你', [upcoming.number])
                          : tr('第 {0} 季待上线', [upcoming.number]),
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                ],
              ),
            ),
            if (reasons.isNotEmpty)
              Flexible(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final reason in reasons)
                      Chip(
                        label: Text(reason),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                  ],
                ),
              ),
          ],
        ),
        ValueListenableBuilder<int>(
          valueListenable: _infiniteRemain,
          builder: (_, remainMs, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Text(
                tr('{0} 秒后自动播放「{1}」', [(remainMs / 1000).ceil(), drama.title]),
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              LinearProgressIndicator(
                value: remainMs / (ReserveRecommend.countdownSeconds * 1000),
                minHeight: 4,
                borderRadius: BorderRadius.circular(2),
              ),
            ],
          ),
        ),
        Row(
          spacing: 4,
          children: [
            TextButton(
              onPressed: () => _closeInfinite(),
              child: Text(tr('取消')),
            ),
            if (_infiniteCandidates.length > 1)
              TextButton(onPressed: _swapInfinite, child: Text(tr('换一部'))),
            const Spacer(),
            FilledButton(
              autofocus: true,
              onPressed: () => unawaited(_playInfinitePick()),
              child: Text(tr('立即播放')),
            ),
          ],
        ),
      ],
    );
  }

  void _holdOrientation(bool locked) {
    if (desktopPlatform) return;
    if (!locked) {
      unawaited(AppDevice.releaseHeldOrientation());
      return;
    }
    final landscape =
        (_media ?? MediaQuery.of(context)).orientation == Orientation.landscape;
    unawaited(AppDevice.holdOrientation(landscape: landscape));
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
    _unbind();
    _bound = player;
    final stream = player.stream;
    for (final changes in <Stream<Object>>[
      stream.playing,
      if (Platform.isIOS) ...[
        stream.position,
        stream.duration,
        stream.buffering,
        stream.rate,
        stream.completed,
      ],
    ]) {
      _playbackStreams.add(changes.listen((_) => _sync()));
    }
  }

  void _unbind() {
    for (final subscription in _playbackStreams) {
      unawaited(subscription.cancel());
    }
    _playbackStreams.clear();
  }

  void _sync() {
    if (!mounted) return;
    final session = _session;
    final state = session.player.state;
    if (Platform.isIOS) {
      if (session.player.platform is IOSAvPlayer) {
        // AVPlayer 备选线走自有系统画中画控制器，不向 mpv PiP 通道喂状态。
        return;
      }
      // 音频场景没有画面，不喂视频画中画；其余场景按当前播放状态同步给
      // 原生控制器，使系统画中画可用。进入方式保持手动：autoEnter 恒 false，
      // 不做退后台自动进小窗（原生侧自动进入也已强制关闭）。
      if (session.audio) {
        _pip.updateIOS(null);
      } else {
        _pip.updateIOS((
          player: session.player,
          generation: session.videoGeneration,
          acceptingFrames: session.videoOpened,
          opened: session.videoOpened,
          failed: false,
          playing: state.playing,
          autoEnter: false,
          continues: session.hasNextOrSeason,
          position: state.position,
          duration: state.duration,
          rate: state.rate,
        ));
      }
    } else {
      _pip.update(
        aspectRatio: session.aspectRatio,
        playing: state.playing,
        hasPrevious: session.hasPrevious,
        hasNext: session.hasNextOrSeason,
        autoEnter: false,
      );
    }
    _pip.resize(session.aspectRatio);
  }

  void _recordPiPDiagnostic(String message) {
    if (_session.incognito) return;
    DiaryService.add('[PiP] $message');
    unawaited(
      _session.repository
          .recordVideoDiagnostic(
            'PiP $message',
            source: _session.detail.drama.source,
          )
          .catchError((Object _) {}),
    );
  }

  Future<Duration?> _seekInPictureInPicture(
    int generation,
    Duration offset,
  ) async {
    final session = _session;
    bool current() =>
        mounted &&
        _pip.systemWindowActive &&
        generation == session.videoGeneration &&
        session.videoOpened;

    if (!current()) return null;
    final player = session.player;
    final state = player.state;
    if (state.duration <= Duration.zero) return null;
    final target = Duration(
      microseconds: (state.position + offset).inMicroseconds.clamp(
        0,
        state.duration.inMicroseconds,
      ),
    );
    const tolerance = Duration(milliseconds: 600);
    bool reached(Duration position) => (position - target).abs() <= tolerance;

    if (target == state.position) return state.position;
    if (!await session.seekTo(target) || !current()) return null;
    if (!reached(player.state.position)) {
      final reachedTarget = Completer<void>();
      final subscription = player.stream.position.listen((position) {
        if (!reachedTarget.isCompleted && (!current() || reached(position))) {
          reachedTarget.complete();
        }
      });
      try {
        await reachedTarget.future.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        return null;
      } finally {
        await subscription.cancel();
      }
    }
    return current() ? player.state.position : null;
  }

  void _pipChanged() {
    if (!mounted) return;
    final shown = _pip.shown;
    if (shown && !_shown) {
      _closeRoutesAbove();
      // 进小窗收起无限流浮层，回来再触发，不在小窗里倒计时偷播。
      if (_infiniteOpen) _closeInfinite(unmark: true);
    }
    if (!shown && _shown) _pageScope.requestFocus();
    _shown = shown;
    if (!shown) _maybeInfinite();
    if (!_television) {
      _session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
    }
    _sync();
    setState(() {});
  }

  void _closeRoutesAbove() {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) return;
    Navigator.of(context).popUntil((other) => other == route);
  }

  void _action(String action) {
    switch (action) {
      case 'play':
        if (_session.paused || !_session.player.state.playing) {
          _session.setPlaying(true);
        }
      case 'pause':
        if (!_session.paused || _session.player.state.playing) {
          _session.setPlaying(false);
        }
      case 'toggle':
        _session.togglePlayback();
      case 'previous':
        unawaited(_session.previous());
      case 'next':
        unawaited(_session.next());
      case 'exitMini':
        unawaited(_restore());
    }
  }

  Future<void> _enterMini() async {
    _closeRoutesAbove();
    _session.setLocked(false);
    Future<void> enter() async {
      if (!mounted) return;
      final platform = _session.player.platform;
      if (platform is IOSAvPlayer) {
        // AVPlayer 备选内核：走自带的系统画中画控制器，手动进入。
        final before = await platform.pipStatus();
        _recordPiPDiagnostic(
          'tap avplayer supported=${before?['supported']} '
          'possible=${before?['possible']} active=${before?['active']}',
        );
        final ok = await platform.pipStart();
        _recordPiPDiagnostic(
          'avplayer pipStart returned=$ok active=${platform.pipActive.value} '
          'possible=${platform.pipPossible.value}',
        );
      } else {
        _recordPiPDiagnostic(
          'tap mpv available=${_pip.available} active=${_pip.active} shown=${_pip.shown}',
        );
        await _pip.enter(_session.aspectRatio, frame: widget.store.miniWindow);
        _recordPiPDiagnostic(
          'mpv enter done active=${_pip.active} shown=${_pip.shown}',
        );
      }
    }

    if (desktopPlatform) {
      await WideWindow.instance.transition(enter);
    } else {
      await enter();
    }
  }

  Future<void> _restore() async {
    if (!_pip.window) return;
    final store = widget.store;
    await WideWindow.instance.transition(() async {
      final frame = await _pip.exit();
      if (frame != null) {
        unawaited(store.setMiniWindow(frame).catchError((Object _) {}));
      }
    });
  }

  Future<void> _close() async {
    _forceDispose = true;
    await _restore();
    if (mounted) Navigator.pop(context);
  }

  void _padFullscreenChanged() {
    _applyPadFullscreen(_padFullscreen.value);
    setState(() {});
  }

  void _applyPadFullscreen(bool full) {
    if (desktopPlatform) {
      unawaited(setWindowFullScreen(full));
      return;
    }
    unawaited(
      AppDevice.setPlayerOrientation(
        full ? PlayerOrientation.lockedLandscape : PlayerOrientation.auto,
      ),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final live = MediaQuery.of(context);
    final ios = Platform.isIOS;
    final shown = ios
        ? _pip.systemWindowActive
        : _pip.shown || _pip.leaving && live.size != _media?.size;
    if (!shown || _media == null) _media = live;
    return Stack(
      fit: StackFit.expand,
      children: [
        FocusScope(
          node: _pageScope,
          autofocus: true,
          descendantsAreFocusable: !ios || !shown,
          child: Offstage(
            offstage: shown,
            child: MediaQuery(
              data: _media!,
              child: Builder(
                builder: (context) {
                  if (!desktopPlatform) {
                    return _page(context, videoVisible: !shown);
                  }
                  if (!_pip.window) {
                    _pageBeforeMini = _page(context, videoVisible: !shown);
                  }
                  return _pageBeforeMini ??=
                      _page(context, videoVisible: !shown);
                },
              ),
            ),
          ),
        ),
        if (!shown) _infiniteOverlay(),
        if (ios && shown)
          Scaffold(
            body: Center(
              child: OutlinedButton(
                onPressed: () => unawaited(_enterMini()),
                child: Text(tr('返回播放器')),
              ),
            ),
          )
        else if (shown)
          _pip.window
              ? MiniWindowView(
                  handle: widget.handle,
                  onRestore: () => unawaited(_restore()),
                  onClose: () => unawaited(_close()),
                )
              : PictureInPictureView(handle: widget.handle),
      ],
    );
  }

  Widget _page(BuildContext context, {required bool videoVisible}) {
    final form = AppScope.formFactorOf(context);
    // 宽高比未明不先落竖屏页再跳横屏页（入页闪中间画面）：
    // 手机形态先黑屏加载，测出尺寸一次落对页；报错/音频/超时放行。
    if (form == FormFactor.phone &&
        !_audio &&
        !_session.aspectKnown &&
        _session.error == null &&
        !_aspectWaitExpired) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            PlaybackLoading(session: _session),
            Positioned(
              left: 8,
              top: MediaQuery.paddingOf(context).top + 8,
              child: IconButton(
                tooltip: tr('返回'),
                color: Colors.white,
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => Navigator.maybePop(context),
              ),
            ),
          ],
        ),
      );
    }
    final miniPlatform = _session.player.platform;
    // 按钮显隐只看设备是否支持 PiP；possible 时机晚于首帧时不能把按钮藏掉，
    // 能不能进由点击时原生判定并写诊断（见 _enterMini 的 [PiP] 日志）。
    final pipAvailable = miniPlatform is IOSAvPlayer
        ? miniPlatform.pipSupported.value
        : _pip.available;
    final mini = pipAvailable && (!Platform.isIOS || !_audio)
        ? () => unawaited(_enterMini())
        : null;
    if (_audio && form != FormFactor.television) {
      return AudioPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onMiniWindow: mini,
      );
    }
    if (desktopPlatform) {
      final size = MediaQuery.sizeOf(context);
      return switch (form) {
        FormFactor.phone when _padFullscreen.value => _padPage(
          context,
          mini,
          videoVisible: videoVisible,
        ),
        FormFactor.phone
            when _wideVideo &&
                !widget.store.playbackPreferences.portraitStyleForWide =>
          LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            startFullscreen: widget.startFullscreen,
            onMiniWindow: mini,
            videoVisible: videoVisible,
          ),
        FormFactor.phone => PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          onShortcutFullscreen: () => _padFullscreen.value = true,
          onMiniWindow: mini,
          videoVisible: videoVisible,
        ),
        FormFactor.pad => _padPage(context, mini, videoVisible: videoVisible),
        FormFactor.window
            when !_windowFullscreen &&
                (_padFullscreen.value || size.width <= size.height) =>
          _padPage(context, mini, videoVisible: videoVisible),
        FormFactor.window => PlayerPage(
          store: widget.store,
          handle: widget.handle,
          backExitsPage: widget.returnHandleOnExit,
          onWindowFullscreen: (value) => _windowFullscreen = value,
          onMiniWindow: mini,
          videoVisible: videoVisible,
        ),
        FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
      };
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return switch (form) {
      FormFactor.pad ||
      FormFactor.window => _padPage(context, mini, videoVisible: videoVisible),
      FormFactor.phone
          when _wideVideo &&
              (widget.startFullscreen ||
                  !(portraitStyle &&
                      MediaQuery.orientationOf(context) ==
                          Orientation.portrait)) =>
        LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          followSensor: !portraitStyle,
          startFullscreen: widget.startFullscreen,
          onMiniWindow: mini,
          videoVisible: videoVisible,
        ),
      FormFactor.phone => PortraitPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onFullscreen: _wideVideo
            ? () => unawaited(
                AppDevice.setPlayerOrientation(PlayerOrientation.landscape),
              )
            : null,
        onMiniWindow: mini,
        videoVisible: videoVisible,
      ),
      FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
    };
  }

  Widget _padPage(
    BuildContext context,
    VoidCallback? mini, {
    required bool videoVisible,
  }) {
    final size = MediaQuery.sizeOf(context);
    if (_padFullscreen.value || size.width > size.height) {
      return PlayerPage(
        store: widget.store,
        handle: widget.handle,
        backExitsPage: widget.returnHandleOnExit,
        padFullscreen: _padFullscreen,
        onMiniWindow: mini,
        videoVisible: videoVisible,
      );
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return _wideVideo && !portraitStyle
        ? LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
            videoVisible: videoVisible,
          )
        : PortraitPlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: _wideVideo ? () => _padFullscreen.value = true : null,
            onShortcutFullscreen: desktopPlatform
                ? () => _padFullscreen.value = true
                : null,
            onMiniWindow: mini,
            videoVisible: videoVisible,
          );
  }
}
