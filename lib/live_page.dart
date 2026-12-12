import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'app_language.dart';

/// 秀场直播源：平台清单 json 里再套一层频道清单，频道地址本身就是播放地址。
const List<String> _sources = [
  'http://api.hclyz.com:81/mf/',
  'http://api.vipmisss.com:81/xcdsw/',
];

const String _ua = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';

Future<dynamic> _getJson(String url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.userAgentHeader, _ua);
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (body.trim().isEmpty) return null;
    return jsonDecode(body);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

class _Platform {
  const _Platform({
    required this.title,
    required this.address,
    required this.count,
  });

  final String title;
  final String address;
  final String count;
}

class _Channel {
  const _Channel({
    required this.title,
    required this.url,
    required this.image,
  });

  final String title;
  final String url;
  final String image;
}

/// 秀场直播：平台分组 + 频道列表 + 直接播放。
class LivePage extends StatefulWidget {
  const LivePage({super.key});

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  String _base = _sources.first;
  List<_Platform> _platforms = const [];
  _Platform? _platform;
  List<_Channel> _channels = const [];
  bool _loading = true;
  bool _loadingChannels = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    dynamic json;
    for (final base in _sources) {
      final probe = await _getJson('${base}json.txt');
      if (probe is Map && probe['pingtai'] is List) {
        _base = base;
        json = probe;
        break;
      }
    }
    if (!mounted) return;
    final raw = json is Map ? json['pingtai'] : null;
    final list = <_Platform>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final title = '${item['title'] ?? ''}'.trim();
        final address = '${item['address'] ?? ''}'.trim();
        if (title.isEmpty || address.isEmpty) continue;
        list.add(
          _Platform(
            title: title,
            address: address,
            count: '${item['Number'] ?? ''}',
          ),
        );
      }
    }
    if (!mounted) return;
    if (list.isEmpty) {
      setState(() {
        _loading = false;
        _error = tr('频道源这会儿连不上，点重试再试一次');
      });
      return;
    }
    setState(() {
      _platforms = list;
      _platform = list.first;
    });
    await _loadChannels();
  }

  Future<void> _loadChannels() async {
    final platform = _platform;
    if (platform == null) return;
    setState(() {
      _loading = true;
      _channels = const [];
    });
    final json = await _getJson('$_base${platform.address}');
    if (!mounted) return;
    final raw = json is Map ? (json['zhubo'] ?? json['list']) : null;
    final list = <_Channel>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final url = '${item['address'] ?? ''}'.trim();
        final title = '${item['title'] ?? ''}'.trim();
        if (url.isEmpty) continue;
        list.add(
          _Channel(
            title: title.isEmpty ? tr('未命名') : title,
            url: url,
            image: '${item['img'] ?? ''}'.trim(),
          ),
        );
      }
    }
    setState(() {
      _channels = list;
      _loading = false;
      _error = list.isEmpty ? tr('这个平台暂时没有频道') : null;
    });
  }

  void _selectPlatform(_Platform platform) {
    if (_platform?.address == platform.address) return;
    setState(() => _platform = platform);
    _loadChannels();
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
          if (_platforms.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                itemCount: _platforms.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final platform = _platforms[index];
                  return ChoiceChip(
                    label: Text(
                      platform.count.isEmpty
                          ? platform.title
                          : '${platform.title} ${platform.count}',
                    ),
                    selected: platform.address == _platform?.address,
                    onSelected: (_) => _selectPlatform(platform),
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
    if (_channels.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error ?? tr('暂无内容')),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _platform == null ? _bootstrap : _loadChannels,
              child: Text(tr('重试')),
            ),
          ],
        ),
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 12,
        crossAxisSpacing: 10,
        childAspectRatio: 0.66,
      ),
      itemCount: _channels.length,
      itemBuilder: (context, index) {
        final channel = _channels[index];
        return InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) =>
                  LivePlayerPage(title: channel.title, url: channel.url),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: channel.image.isEmpty
                      ? const ColoredBox(color: Color(0xFF232323))
                      : Image.network(
                          channel.image,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              const ColoredBox(color: Color(0xFF232323)),
                        ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                channel.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 直播播放页：媒体地址本身带鉴权参数，直接交给播放器。
class LivePlayerPage extends StatefulWidget {
  const LivePlayerPage({super.key, required this.title, required this.url});

  final String title;
  final String url;

  @override
  State<LivePlayerPage> createState() => _LivePlayerPageState();
}

class _LivePlayerPageState extends State<LivePlayerPage> {
  late final Player _player;
  late final VideoController _controller;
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
    _open();
  }

  Future<void> _open() async {
    setState(() => _message = null);
    try {
      await _player.open(
        Media(widget.url, httpHeaders: {'User-Agent': _ua}),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _message = tr('这个频道播不了，可能已下播'));
    }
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
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _message!,
                            style: const TextStyle(color: Colors.white70),
                          ),
                          const SizedBox(height: 16),
                          FilledButton(
                            onPressed: _open,
                            child: Text(tr('重试')),
                          ),
                        ],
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
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}