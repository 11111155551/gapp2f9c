import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'app_language.dart';

const String _ua = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';

Future<dynamic> _getJson(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.userAgentHeader, _ua);
    request.headers.set(HttpHeaders.refererHeader, 'https://live.bilibili.com/');
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (body.isEmpty) return null;
    return jsonDecode(body);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

String _count(int n) {
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
  return '$n';
}

class _Area {
  const _Area(this.id, this.name);
  final int id;
  final String name;
}

/// 直播首页：B 站直播分区 + 房间列表。
class LivePage extends StatefulWidget {
  const LivePage({super.key});

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  final ScrollController _scroll = ScrollController();
  List<_Area> _areas = const [];
  _Area? _area;
  List<Map<String, dynamic>> _rooms = const [];
  int _page = 1;
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _bootstrap();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels < _scroll.position.maxScrollExtent - 600) {
      return;
    }
    if (!_loading && !_loadingMore && _hasMore) _loadRooms(more: true);
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final json = await _getJson(
      'https://api.live.bilibili.com/room/v1/Area/getList',
    );
    final list = <_Area>[];
    final data = json is Map ? json['data'] : null;
    if (data is List) {
      for (final group in data) {
        if (group is! Map) continue;
        final id = int.tryParse('${group['id']}') ?? 0;
        final name = '${group['name'] ?? ''}';
        if (id == 0 || name.isEmpty) continue;
        list.add(_Area(id, name));
      }
    }
    if (!mounted) return;
    if (list.isEmpty) {
      setState(() {
        _loading = false;
        _error = tr('直播分区加载失败');
      });
      return;
    }
    setState(() {
      _areas = list;
      _area = list.first;
    });
    await _loadRooms();
  }

  Future<void> _loadRooms({bool more = false}) async {
    final area = _area;
    if (area == null) return;
    setState(() {
      if (more) {
        _loadingMore = true;
      } else {
        _loading = true;
        _page = 1;
        _hasMore = true;
        _rooms = const [];
        _error = null;
      }
    });
    final json = await _getJson(
      'https://api.live.bilibili.com/room/v1/Area/getRoomList'
      '?platform=web&parent_area_id=${area.id}&area_id=0'
      '&sort_type=online&page=$_page&page_size=30',
    );
    final data = json is Map ? json['data'] : null;
    final fetched = <Map<String, dynamic>>[];
    if (data is List) {
      for (final item in data) {
        if (item is Map) fetched.add(Map<String, dynamic>.from(item));
      }
    }
    if (!mounted) return;
    setState(() {
      _rooms = more ? [..._rooms, ...fetched] : fetched;
      _loading = false;
      _loadingMore = false;
      _hasMore = fetched.isNotEmpty;
      if (fetched.isNotEmpty) _page += 1;
      if (_rooms.isEmpty) _error = tr('没有拿到直播房间，稍后重试');
    });
  }

  void _selectArea(_Area area) {
    if (_area?.id == area.id) return;
    setState(() => _area = area);
    _loadRooms();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('直播')),
        actions: [
          IconButton(
            onPressed: _bootstrap,
            icon: const Icon(Icons.refresh_rounded),
            tooltip: tr('刷新'),
          ),
        ],
      ),
      body: Column(
        children: [
          SizedBox(
            height: 48,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              itemCount: _areas.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final area = _areas[index];
                final selected = area.id == _area?.id;
                return ChoiceChip(
                  label: Text(area.name),
                  selected: selected,
                  onSelected: (_) => _selectArea(area),
                );
              },
            ),
          ),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_rooms.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error ?? tr('暂无内容')),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _loadRooms,
              child: Text(tr('重试')),
            ),
          ],
        ),
      );
    }
    return GridView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.92,
      ),
      itemCount: _rooms.length + (_loadingMore ? 2 : 0),
      itemBuilder: (context, index) {
        if (index >= _rooms.length) {
          return const Center(child: CircularProgressIndicator());
        }
        final room = _rooms[index];
        final cover = '${room['system_cover'] ?? room['user_cover'] ?? room['cover'] ?? ''}';
        final online = int.tryParse('${room['online'] ?? 0}') ?? 0;
        return InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _openRoom(room),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (cover.isEmpty)
                        const ColoredBox(color: Color(0xFF222222))
                      else
                        Image.network(
                          cover,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              const ColoredBox(color: Color(0xFF222222)),
                        ),
                      Positioned(
                        left: 6,
                        bottom: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Text(
                              _count(online),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '${room['title'] ?? ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, height: 1.25),
              ),
              const SizedBox(height: 2),
              Text(
                '${room['uname'] ?? ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openRoom(Map<String, dynamic> room) {
    final id = int.tryParse('${room['roomid'] ?? room['room_id'] ?? 0}') ?? 0;
    if (id == 0) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LivePlayerPage(
          roomId: id,
          title: '${room['title'] ?? ''}',
        ),
      ),
    );
  }
}

/// 单房间播放页：取 B 站直播流地址后交给 media_kit。
class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({
    super.key,
    required this.roomId,
    required this.title,
  });

  final int roomId;
  final String title;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage> {
  late final Player _player;
  late final VideoController _controller;
  bool _resolving = true;
  String? _message;

  @override
  void initState() {
    super.initState();
    MediaKit.ensureInitialized();
    _player = Player();
    _controller = VideoController(_player);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _start();
  }

  Future<void> _start() async {
    setState(() {
      _resolving = true;
      _message = null;
    });
    final url = await _resolve();
    if (!mounted) return;
    if (url == null || url.isEmpty) {
      setState(() {
        _resolving = false;
        _message = tr('这个房间当前没有可用的直播流（可能未开播）');
      });
      return;
    }
    setState(() => _resolving = false);
    await _player.open(
      Media(
        url,
        httpHeaders: {
          'User-Agent': _ua,
          'Referer': 'https://live.bilibili.com/',
        },
      ),
    );
  }

  Future<String?> _resolve() async {
    final json = await _getJson(
      'https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo'
      '?room_id=${widget.roomId}&protocol=0,1&format=0,1,2&codec=0,1'
      '&qn=10000&platform=web&ptype=8&dolby=5&panorama=1',
    );
    final playurl = json is Map
        ? (json['data'] as Map?)?['playurl_info']?['playurl']
        : null;
    if (playurl is! Map) return null;
    final streams = playurl['stream'];
    if (streams is! List) return null;
    String? hls;
    String? other;
    for (final stream in streams) {
      if (stream is! Map) continue;
      final formats = stream['format'];
      if (formats is! List) continue;
      for (final format in formats) {
        if (format is! Map) continue;
        final codecs = format['codec'];
        if (codecs is! List) continue;
        for (final codec in codecs) {
          if (codec is! Map) continue;
          final infos = codec['url_info'];
          if (infos is! List) continue;
          for (final info in infos) {
            if (info is! Map) continue;
            final url =
                '${info['host'] ?? ''}${codec['base_url'] ?? ''}${info['extra'] ?? ''}';
            if (url.length < 20) continue;
            if ('${stream['protocol_name']}' == 'http_hls') {
              hls ??= url;
            } else {
              other ??= url;
            }
          }
        }
      }
    }
    return hls ?? other;
  }

  @override
  void dispose() {
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: _message != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _message!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70),
                            ),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: _start,
                              child: Text(tr('重试')),
                            ),
                          ],
                        ),
                      ),
                    )
                  : Video(
                      controller: _controller,
                      controls: NoVideoControls,
                      fit: BoxFit.contain,
                    ),
            ),
            Positioned(
              left: 8,
              top: 8,
              right: 8,
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.arrow_back_rounded),
                    color: Colors.white,
                  ),
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_resolving)
                    const Padding(
                      padding: EdgeInsets.only(right: 8),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}