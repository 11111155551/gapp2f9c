import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../media_controls.dart';
import '../../models.dart';
import '../../playback_session.dart';
import 'playback_sheets.dart';
import 'player_surface.dart' show formatClock;

/// DLNA 投屏：iOS 已放开。明文直链由投影仪直连（可离开前台）；
/// 加密/走代理/带防盗签的片走本机中转，需保持应用前台。
bool get castSupported => true;

/// iOS 系统 AirPlay / 外接输出路由按钮（原生 MPVolumeView，隐藏音量滑条）。
/// 点击弹出系统输出设备选择器，可选投影仪 / 电视 / 音箱；安卓不提供，
/// 安卓走下方 DLNA 设备列表。
Widget airPlayRouteButton() => Platform.isIOS
    ? const SizedBox(
        width: 44,
        height: 44,
        child: UiKitView(
          viewType: 'duanju/airplay_route',
          layoutDirection: TextDirection.ltr,
        ),
      )
    : const SizedBox.shrink();

/// 诊断通道：原生回传 AirPlay 平台视图是否创建、尺寸、挂载状态。
const _airplayChannel = MethodChannel('duanju/airplay_route');

Future<void> startCast(BuildContext context, PlaybackSession session) async {
  // 注意：这里不能无条件暂停本机播放器。
  // AirPlay 靠本机播放器实时推流到投影，暂停会导致外部无视频流；
  // DLNA 直推在选中设备、投影开始拉流后，由 CastPage 暂停本机。
  final navigator = Navigator.of(context);
  CastDevice? picked;
  // 横屏屏高是短边，弹层高度按自适应上限：内容少就跟着内容收缩，内容超长整段可滚，
  // 不再锁死固定高度把设备条目挤出可视区。
  final tall = MediaQuery.orientationOf(context) == Orientation.landscape ? 0.95 : 0.75;
  await showPlayerSheet(
    context,
    (context) => _CastDevices(
      repository: session.repository,
      session: session,
      onPick: (device) {
        picked = device;
        Navigator.pop(context);
      },
    ),
    fitContent: true,
    heightFactor: tall,
  );
  final device = picked;
  if (device == null || !navigator.mounted) return;
  final result = await navigator.push<(int, double, bool)>(
    MaterialPageRoute(
      builder: (_) => CastPage(session: session, device: device),
    ),
  );
  if (result == null) return;
  final (index, position, resumeLocal) = result;
  if (resumeLocal) {
    // 投屏失败回退：直接在本机接着播，不让用户自己再点播放。
    unawaited(session.play(index, position: position));
  } else if (index != session.index ||
      (position - session.currentPosition).abs() > 2) {
    unawaited(session.play(index, position: position, playWhenReady: false));
  }
}

class _CastDevices extends StatefulWidget {
  const _CastDevices({
    required this.repository,
    required this.session,
    required this.onPick,
  });
  final AppRepository repository;
  final PlaybackSession session;
  final ValueChanged<CastDevice> onPick;

  @override
  State<_CastDevices> createState() => _CastDevicesState();
}

class _CastDevicesState extends State<_CastDevices> {
  List<CastDevice> _devices = const [];
  bool _searching = false;
  String? _error;
  String? _airplayProbe;
  String? _engineProbe;
  String? _castDiag;

  @override
  void initState() {
    super.initState();
    unawaited(_search());
    if (Platform.isIOS) {
      Future.delayed(const Duration(milliseconds: 600), _probeAirplay);
      Future.delayed(const Duration(milliseconds: 600), _probeEngine);
    }
  }

  Future<void> _probeAirplay() async {
    if (!Platform.isIOS) return;
    try {
      final r = await _airplayChannel.invokeMethod<Map<Object?, Object?>>('probe');
      if (!mounted) return;
      setState(() {
        if (r == null) {
          _airplayProbe = '未回传';
        } else if (r['created'] != true) {
          _airplayProbe = '工厂未被调用：平台视图没挂上';
        } else {
          _airplayProbe =
              '已创建 ${r['width']}×${r['height']} 挂载=${r['attached']} 子视图=${r['subviews']}';
        }
      });
    } catch (e) {
      if (mounted) setState(() => _airplayProbe = '通道异常: $e');
    }
  }

  Future<void> _probeEngine() async {
    if (!Platform.isIOS) return;
    try {
      final engine = widget.session.activeEngineLabel;
      final diag = await widget.session.currentDiagnostics();
      if (!mounted) return;
      if (diag == null) {
        setState(() => _engineProbe = '内核=$engine（无诊断）');
        return;
      }
      final playing = diag['playing'] == true;
      final error = diag['itemError'];
      final errorText = error is String && error.isNotEmpty ? ' 错误=$error' : '';
      final urlRaw = diag['assetUrl']?.toString() ?? '';
      var urlShow = '';
      if (urlRaw.isNotEmpty) {
        final u = Uri.tryParse(urlRaw);
        if (u != null) urlShow = ' ${u.host}${u.path}';
      }
      final rate = diag['rate'];
      final status = diag['itemStatus'];
      final bufEmpty = diag['bufferEmpty'] == true;
      final pos = diag['positionMs'];
      setState(() {
        final route = widget.session.playbackRoute;
        final key = widget.session.hasPlaybackKey ? '有' : '无';
        final extActive = diag['externalActive'] == true;
        final allowsExt = diag['allowsExternal'] == true;
        final protectedContent = diag['protectedContent'] == true;
        final hostAttached = diag['hostAttached'] == true;
        final layerInTree = diag['layerInTree'] == true;
        final obscured = diag['obscured'] == true;
        _engineProbe = '内核=$engine 链路=$route 密钥=$key 外部=${extActive ? '真' : '假'} '
            '允许外部=${allowsExt ? '真' : '假'} 受保护=$protectedContent '
            '挂载=$hostAttached 层在树=$layerInTree 遮蔽=$obscured '
            '在播=$playing 速率=$rate 状态=$status '
            '缓冲空=$bufEmpty 进度=${pos}ms 视频轨=${diag['videoTracks']} '
            '音频轨=${diag['audioTracks']} 尺寸=${diag['width']}x${diag['height']} '
            '帧=${diag['framesPumped']} 码=${diag['errorCode']}$errorText$urlShow';
      });
    } catch (e) {
      if (mounted) setState(() => _engineProbe = '内核诊断异常: $e');
    }
  }

  String? _formatCastDiag(Map<String, Object?>? d) {
    if (d == null) return null;
    final ips = (d['localIps'] as List? ?? const []).join(',');
    final skip = (d['skipped'] as List? ?? const []).join(',');
    final fail = (d['describeFail'] as List? ?? const []).join('; ');
    final uniTried = d['unicastTried'];
    final uniFound = d['unicastFound'];
    final push = (d['push'] as String? ?? '').trim();
    return '本机IP=$ips 绑定=${d['bindCount']} 自环=${d['selfLoop']} 应答=${d['answers']} '
        '描述地址=${d['locations']} 解析成功=${d['describeOk']}'
        '${uniTried != null ? ' 单播扫描=$uniTried 单播应答=$uniFound' : ''}'
        '${push.isNotEmpty ? '\n推送=$push' : ''}'
        '${skip.isNotEmpty ? ' 跳过VPN=$skip' : ''}'
        '${fail.isNotEmpty ? ' 失败=$fail' : ''}';
  }

  Future<void> _search() async {
    if (_searching) return;
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final devices = await widget.repository.castDevices();
      if (mounted) {
        setState(() {
          _devices = devices;
          _castDiag = _formatCastDiag(widget.repository.lastCastDiag);
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
    if (mounted) setState(() => _searching = false);
    if (Platform.isIOS) unawaited(_probeAirplay());
  }

  Widget _message(String text) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(text, textAlign: TextAlign.center),
    ),
  );

  Widget _deviceBlock() {
    if (_searching) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 16,
          children: [
            const CircularProgressIndicator(),
            Text(tr('正在搜索同一 Wi-Fi 下的电视或盒子…')),
          ],
        ),
      );
    }
    if (_error != null) return _message(_error!);
    if (_devices.isEmpty) {
      return _message(tr('没有找到可投屏的设备。\n请确认电视或盒子已开机，并且和本机连着同一个 Wi-Fi，然后重新搜索。'));
    }
    return Column(
      children: [
        for (final device in _devices)
          ListTile(
            leading: const Icon(Icons.tv_rounded),
            title: Text(device.name),
            onTap: () => widget.onPick(device),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetHeader(
        children: [
          Expanded(child: Text(tr('选择投屏设备'), style: sheetTitle)),
          IconButton(
            onPressed: _searching ? null : _search,
            icon: const Icon(Icons.refresh_rounded),
            tooltip: tr('重新搜索'),
          ),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded),
            tooltip: tr('关闭'),
          ),
        ],
      ),
      Flexible(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(0, 4, 0, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (Platform.isIOS)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(tr('AirPlay 投到电视/投影仪')),
                          airPlayRouteButton(),
                        ],
                      ),
                      if (_airplayProbe != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            _airplayProbe!,
                            style: TextStyle(
                              fontSize: 11,
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (_engineProbe != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            _engineProbe!,
                            style: TextStyle(
                              fontSize: 11,
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (_castDiag != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            _castDiag!,
                            style: TextStyle(
                              fontSize: 11,
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              _deviceBlock(),
            ],
          ),
        ),
      ),
    ],
  );
}

class CastPage extends StatefulWidget {
  const CastPage({super.key, required this.session, required this.device});
  final PlaybackSession session;
  final CastDevice device;

  @override
  State<CastPage> createState() => _CastPageState();
}

class _CastPageState extends State<CastPage> {
  late int _index = widget.session.index;
  Timer? _timer;
  Future<void> _pending = Future.value();
  String _state = 'loading';
  String? _error;
  double? _drag;
  double _position = 0;
  double _duration = 0;
  int _ticks = 0;
  int _failures = 0;
  bool _busy = false;
  bool _started = false;
  bool _played = false;
  bool _polling = false;
  bool _leaving = false;
  bool _intent = true;
  String? _castDiag;

  PlaybackSession get _session => widget.session;
  List<Episode> get _episodes => _session.detail.episodes;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    _play(_index, position: _session.currentPosition);
  }

  @override
  void dispose() {
    _timer?.cancel();
    MediaControls.instance.release(this);
    if (!_leaving) {
      unawaited(
        _session.repository.castControl('stop').catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  void _play(int index, {double position = 0}) {
    if (_busy || _leaving) return;
    setState(() {
      _busy = true;
      _started = false;
      _played = false;
      _error = null;
      _index = index;
      _position = position;
      _duration = 0;
      _state = 'loading';
      _intent = true;
    });
    _syncMedia();
    _pending = () async {
      try {
        await _session.repository.castPlay(
          widget.device,
          _session.detail.drama,
          _episodes[index],
          quality: _session.quality,
          position: position,
        );
        _started = true;
        // DLNA 直推：投影已开始拉流，暂停本机避免两边同时出声。
        _session.pause();
      } catch (error) {
        _error = '$error';
      }
      _busy = false;
      if (mounted) {
        setState(() {});
        _syncMedia();
      }
    }();
  }

  void _syncMedia() {
    final episode = _episodes[_index];
    MediaControls.instance.update(
      this,
      MediaState(
        title: _session.detail.drama.title,
        subtitle: '${episode.title} · ${widget.device.name}',
        artwork: _session.repository.knownCover(_session.detail.drama) ?? '',
        active: _intent && !_leaving && (_busy || _started),
        playing: !_busy && _state == 'playing',
        position: Duration(milliseconds: (_position * 1000).round()),
        duration: Duration(milliseconds: (_duration * 1000).round()),
        rate: 1,
        hasPrevious: _index > 0,
        hasNext: _index + 1 < _episodes.length,
        remote: true,
      ),
      _mediaCommand,
    );
  }

  void _mediaCommand(MediaCommand command, Duration? position) {
    if (!mounted || !_started || _busy || _leaving) return;
    switch (command) {
      case MediaCommand.play:
        _setPlaying(true);
      case MediaCommand.pause:
        _setPlaying(false);
      case MediaCommand.toggle:
        _setPlaying(_state != 'playing');
      case MediaCommand.next:
        if (_index + 1 < _episodes.length) _play(_index + 1);
      case MediaCommand.previous:
        if (_index > 0) _play(_index - 1);
      case MediaCommand.seek:
        if (position == null || _duration <= 0) return;
        setState(() => _position = position.inMilliseconds / 1000);
        unawaited(_control('seek', position: _position));
    }
  }

  void _setPlaying(bool playing) {
    _intent = playing;
    _syncMedia();
    unawaited(_control(playing ? 'resume' : 'pause'));
  }

  Future<void> _poll() async {
    if (!_started || _busy || _polling || _leaving) return;
    _polling = true;
    try {
      final status = await _session.repository.castStatus();
      if (!mounted || _busy || _leaving) return;
      _failures = 0;
      var ended = false;
      if (status.state == 'playing' || status.state == 'paused') {
        _played = true;
        if (status.state == 'playing' && _state != 'playing') _intent = true;
        _position = status.position;
        if (status.duration > 0) _duration = status.duration;
        if (++_ticks % 5 == 0) _save();
      } else if (status.state == 'stopped' && _played) {
        _played = false;
        ended = _duration > 0 && _position >= _duration - 5;
        if (ended) _position = _duration;
        _save();
      }
      setState(() {
        _state = status.state;
        _error = null;
        final push = widget.session.repository.lastCastDiag?['push'];
        _castDiag = push is String && push.isNotEmpty ? '推送=$push' : null;
      });
      if (ended && _index + 1 < _episodes.length) {
        _play(_index + 1);
      } else {
        if (ended) _intent = false;
        _syncMedia();
      }
    } catch (error) {
      if (mounted && !_busy && ++_failures >= 3) {
        setState(() => _error = '$error');
      }
    } finally {
      _polling = false;
    }
  }

  void _save() {
    if (_position < .1) return;
    unawaited(
      _session.store
          .saveWatch(
            WatchEntry(
              drama: _session.repository.catalogUpdates.current(
                _session.detail.drama,
              ),
              episode: _episodes[_index].number,
              position: _position,
              duration: _duration,
              updatedAt: DateTime.now(),
            ),
            quiet: true,
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _control(String command, {double position = 0}) async {
    try {
      await _session.repository.castControl(command, position: position);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _exit({bool resumeLocal = false}) async {
    if (_leaving) return;
    setState(() => _leaving = true);
    _timer?.cancel();
    _save();
    final navigator = Navigator.of(context);
    await _pending;
    try {
      await _session.repository.castControl('stop');
    } catch (_) {}
    if (mounted) navigator.pop((_index, _position, resumeLocal));
  }

  String get _label {
    if (_leaving) return tr('正在结束投屏…');
    if (_busy) return tr('正在连接「{0}」…', [widget.device.name]);
    if (!_started) return tr('投屏没有成功');
    return switch (_state) {
      'playing' => tr('正在播放'),
      'paused' => tr('已暂停'),
      'loading' => tr('电视正在加载…'),
      _ => tr('已停止'),
    };
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: playerTheme(context),
    child: Builder(
      builder: (context) {
        final colors = Theme.of(context).colorScheme;
        final active = _started && !_busy && !_leaving;
        final seekable = active && _duration > 0;
        final max = _duration > 0 ? _duration : 1.0;
        final shown = (_drag ?? _position).clamp(0.0, max);
        final muted = TextStyle(fontSize: 12, color: colors.onSurfaceVariant);
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_exit());
          },
          child: Scaffold(
            appBar: AppBar(
              leading: BackButton(onPressed: _exit),
              title: Text(tr('投屏')),
            ),
            body: SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      spacing: 12,
                      children: [
                        Icon(
                          Icons.cast_connected_rounded,
                          size: 56,
                          color: colors.primary,
                        ),
                        Text(
                          widget.device.name,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${_session.detail.drama.title} · ${_episodes[_index].title}',
                          textAlign: TextAlign.center,
                        ),
                        Text(_label, style: muted),
                        if (_error case final error?)
                          Text(
                            error,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: colors.error),
                          ),
                        if (_castDiag case final diag?)
                          Text(
                            diag,
                            textAlign: TextAlign.center,
                            style: muted.copyWith(fontSize: 12),
                          ),
                        Slider(
                          value: shown,
                          max: max,
                          onChanged: seekable
                              ? (value) => setState(() => _drag = value)
                              : null,
                          onChangeEnd: (value) {
                            setState(() {
                              _drag = null;
                              _position = value;
                            });
                            unawaited(_control('seek', position: value));
                          },
                        ),
                        Text(
                          '${formatClock(Duration(milliseconds: (shown * 1000).round()))} / ${formatClock(Duration(milliseconds: (_duration * 1000).round()))}',
                          style: muted.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          spacing: 16,
                          children: [
                            IconButton(
                              onPressed: !_busy && !_leaving && _index > 0
                                  ? () => _play(_index - 1)
                                  : null,
                              icon: const Icon(Icons.skip_previous_rounded),
                              iconSize: 32,
                              tooltip: tr('上一集'),
                            ),
                            if (_started || _busy)
                              IconButton.filled(
                                onPressed: active
                                    ? () => _setPlaying(_state != 'playing')
                                    : null,
                                icon: Icon(
                                  _state == 'playing'
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                ),
                                iconSize: 40,
                                tooltip: _state == 'playing'
                                    ? tr('暂停')
                                    : tr('播放'),
                              )
                            else
                              IconButton.filled(
                                onPressed: _leaving
                                    ? null
                                    : () => _play(_index, position: _position),
                                icon: const Icon(Icons.refresh_rounded),
                                iconSize: 40,
                                tooltip: tr('重试'),
                              ),
                            IconButton(
                              onPressed:
                                  !_busy &&
                                      !_leaving &&
                                      _index + 1 < _episodes.length
                                  ? () => _play(_index + 1)
                                  : null,
                              icon: const Icon(Icons.skip_next_rounded),
                              iconSize: 32,
                              tooltip: tr('下一集'),
                            ),
                          ],
                        ),
                        if (_started && !_busy)
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            spacing: 8,
                            children: [
                              IconButton(
                                onPressed: _leaving
                                    ? null
                                    : () => unawaited(_control('volumeDown')),
                                icon: const Icon(Icons.volume_down_rounded),
                                tooltip: tr('电视音量减小'),
                              ),
                              IconButton(
                                onPressed: _leaving
                                    ? null
                                    : () => unawaited(_control('volumeUp')),
                                icon: const Icon(Icons.volume_up_rounded),
                                tooltip: tr('电视音量增大'),
                              ),
                              if (_error != null && _failures >= 3)
                                TextButton.icon(
                                  onPressed: _leaving
                                      ? null
                                      : () =>
                                            _play(_index, position: _position),
                                  icon: const Icon(Icons.refresh_rounded),
                                  label: Text(tr('重新连接')),
                                ),
                            ],
                          ),
                        // 结束投屏只走左上返回键，不再重复放按钮。
                        if (!_started && !_busy)
                          FilledButton(
                            onPressed: _leaving
                                ? null
                                : () => _exit(resumeLocal: true),
                            child: Text(tr('改在本机播放')),
                          ),
                        Text(
                          Platform.isAndroid
                              ? tr(
                                  '投屏期间可以切到后台或熄屏，但不要从最近任务里划掉应用：视频要经本机转给电视，自动下一集和观看进度也靠应用运行。',
                                )
                              : tr(
                                  '明文直链由投影仪直接播放，可切后台；加密或走代理的片要经本机转发，请保持应用在前台，自动下一集和进度也靠应用运行。',
                                ),
                          textAlign: TextAlign.center,
                          style: muted,
                        ),
                      ],
                    ),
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
