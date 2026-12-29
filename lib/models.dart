import 'dart:convert';

import 'app_language.dart';

const hongguoSourceId = 'hongguo';

final _sourceIdPattern = RegExp(r'^[a-z0-9_-]{1,64}$');

bool validSourceId(String id) => _sourceIdPattern.hasMatch(id);

class SourceSite {
  const SourceSite(
    this.id,
    this.name,
    this.description, {
    this.group = '',
    this.groupLabel = '',
    this.entryLabel = '',
    this.available = true,
    this.pagedSearch = false,
    this.quickSearch = false,
    this.searchSuggestions = false,
    this.recommends = false,
    this.danmaku = false,
    this.devices = false,
    this.account = false,
    this.metadata = false,
    this.seasons = false,
    this.adult = false,
    this.vipPrompt = true,
  });
  factory SourceSite.fromJson(Map<String, dynamic> json) => SourceSite(
    json['id'] as String? ?? '',
    json['name'] as String? ?? '',
    json['description'] as String? ?? '',
    group: json['group'] as String? ?? '',
    groupLabel: json['groupName'] as String? ?? '',
    entryLabel: json['entryName'] as String? ?? '',
    available: json['available'] == true,
    pagedSearch: json['search'] == true,
    quickSearch: json['quickSearch'] == true,
    searchSuggestions: json['suggestions'] == true,
    recommends: json['recommendations'] == true,
    danmaku: json['danmaku'] == true,
    devices: json['devices'] == true,
    account: json['account'] == true,
    metadata: json['metadata'] == true,
    seasons: json['seasons'] == true,
    adult: json['adult'] == true,
    vipPrompt: json['vipPrompt'] != false,
  );
  final String id;
  final String name;
  final String description;
  final String group;
  final String groupLabel;
  final String entryLabel;
  final bool available;
  final bool pagedSearch;

  /// FongMi quickSearch：聚搜优先参与标记（不限制普通聚合）。
  final bool quickSearch;
  final bool searchSuggestions;
  final bool recommends;
  final bool danmaku;
  final bool devices;
  final bool account;
  final bool metadata;
  final bool seasons;
  final bool adult;
  final bool vipPrompt;
  bool get onlineSearch => pagedSearch;
  String get groupId => group.isEmpty ? id : group;
  String get groupName => groupLabel.isEmpty ? name : groupLabel;
  String get entryName => entryLabel.isEmpty ? name : entryLabel;

  static List<SourceSite> _installed = const [];
  static List<String> _order = const [];
  static List<SourceSite> _all = const [];
  static List<SourceSite> _available = const [];
  static Map<String, SourceSite> _byId = const {};
  static Set<String> _availableIds = const {};

  static void install(Iterable<SourceSite> sites) {
    _installed = List.unmodifiable(sites.where((site) => site.id.isNotEmpty));
    _arrange();
  }

  static void arrange(Iterable<String> order) {
    _order = List.unmodifiable(order);
    _arrange();
  }

  static void _arrange() {
    final orderIndex = <String, int>{
      for (var i = 0; i < _order.length; i++) _order[i]: i,
    };
    final installedIndex = <SourceSite, int>{
      for (var i = 0; i < _installed.length; i++) _installed[i]: i,
    };
    int rank(SourceSite site) =>
        orderIndex[site.id] ?? _order.length + (installedIndex[site] ?? 0);

    _all = List.unmodifiable(
      [..._installed]..sort((a, b) => rank(a).compareTo(rank(b))),
    );
    _available = List.unmodifiable(_all.where((site) => site.available));
    _byId = {for (final site in _all) site.id: site};
    _availableIds = {for (final site in _available) site.id};
  }

  /// 当前站源顺序（配置导入顺序/用户手动排序），供模块列表同序展示。
  static List<String> get order => _order;
  static List<SourceSite> get allValues => _all;
  static List<SourceSite> get values => _available;
  static bool isAvailable(String id) => _availableIds.contains(id);
  static bool isKnown(String id) => _byId.containsKey(id);
  static bool isAdult(String id) => _byId[id]?.adult ?? false;
  static SourceSite byId(String id) =>
      _byId[id] ?? SourceSite(id, id, '', available: false);
}

class SourceGroup {
  const SourceGroup(this.id, this.name, this.sources);
  final String id;
  final String name;
  final List<SourceSite> sources;

  static List<SourceGroup> fromSources(Iterable<SourceSite> sources) {
    final groups = <String, List<SourceSite>>{};
    for (final source in sources) {
      (groups[source.groupId] ??= []).add(source);
    }
    return [
      for (final group in groups.entries)
        SourceGroup(group.key, group.value.first.groupName, group.value),
    ];
  }
}

class CategoryFilterValue {
  const CategoryFilterValue(this.name, this.value);
  final String name;
  final String value;
}

class CategoryFilter {
  const CategoryFilter(this.key, this.name, this.values);
  final String key;
  final String name;
  final List<CategoryFilterValue> values;
}

class CatalogCategory {
  const CatalogCategory(
    this.id,
    this.name, {
    this.local = false,
    this.filters = const [],
  });
  static const all = CatalogCategory('', '全部');
  final String id;
  final String name;
  final bool local;

  /// catvod 筛选器组（homeContent filters），无则为空。
  final List<CategoryFilter> filters;
  factory CatalogCategory.fromJson(
    Map<String, dynamic> json,
  ) => CatalogCategory(
    json['id'] as String? ?? '',
    json['name'] as String? ?? '全部',
    filters:
        [
              for (final group in json['filters'] as List? ?? const [])
                if (group is Map)
                  CategoryFilter(
                    '${group['key'] ?? ''}',
                    '${group['name'] ?? ''}',
                    [
                      for (final value in group['values'] as List? ?? const [])
                        if (value is Map)
                          CategoryFilterValue(
                            '${value['name'] ?? ''}',
                            '${value['value'] ?? ''}',
                          ),
                    ],
                  ),
            ]
            .where((group) => group.key.isNotEmpty && group.values.isNotEmpty)
            .toList(),
  );
}

int intValue(Object? value) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? 0;

Map<String, dynamic> _jsonMap(Object? value) => value is Map<String, dynamic>
    ? value
    : Map<String, dynamic>.from(value as Map);

class Drama {
  const Drama({
    required this.id,
    required this.source,
    required this.title,
    this.sourceId = '',
    this.description = '',
    this.cover = '',
    this.episodes = 0,
    this.category = '',
    bool? vip,
    this.heat = '',
    this.views = '',
    this.onlineDate = '',
    this.score = '',
    this.tags = const [],
    this.releaseStatus = '',
    this.badge = '',
  }) : vipStatus = vip;
  final String id;
  final String source;
  final String sourceId;
  final String title;
  final String description;
  final String cover;
  final int episodes;
  final String category;
  final bool? vipStatus;
  bool get vip => vipStatus == true;
  final String heat;
  final String views;
  final String onlineDate;
  final String score;
  final List<String> tags;
  final String releaseStatus;
  final String badge;
  String get releaseLabel => switch (releaseStatus) {
    'finished' || 'completed' => tr('已完结'),
    'ongoing' => tr('连载中'),
    _ => tr('状态未知'),
  };

  factory Drama.fromJson(Map<String, dynamic> json) => Drama(
    id: json['id'] as String? ?? '',
    source: json['source'] as String? ?? 'hongguo',
    sourceId: json['sourceId'] as String? ?? '',
    title: json['title'] as String? ?? '短剧',
    description: json['description'] as String? ?? '',
    cover: json['cover'] as String? ?? '',
    episodes: intValue(json['episodes']),
    category: json['category'] as String? ?? '',
    vip: json['vip'] == true
        ? true
        : json['vip'] == false &&
              (json['source'] != 'huangdou' ||
                  intValue(json['metadataSchema']) >= 1)
        ? false
        : null,
    heat: json['heat']?.toString() ?? '',
    views: json['views']?.toString() ?? '',
    onlineDate: json['onlineDate'] as String? ?? '',
    score: json['score'] as String? ?? '',
    tags: (json['tags'] as List? ?? const []).whereType<String>().toList(),
    releaseStatus: json['releaseStatus'] as String? ?? '',
    badge: json['badge'] as String? ?? '',
  );
  Map<String, dynamic> toJson() => {
    'metadataSchema': 1,
    'id': id,
    'source': source,
    'sourceId': sourceId,
    'title': title,
    'description': description,
    'cover': cover,
    'episodes': episodes,
    'category': category,
    'vip': vipStatus,
    'heat': heat,
    'views': views,
    'onlineDate': onlineDate,
    'score': score,
    'tags': tags,
    'releaseStatus': releaseStatus,
    'badge': badge,
  };

  Drama merge(Drama fresh) {
    if (id != fresh.id) return fresh;
    const genericCategories = {
      '短剧',
      '真人剧',
      '漫剧',
      'AI剧',
      'AI 剧',
      'AI短剧',
      'AI 短剧',
      'AI漫剧',
      'AI 漫剧',
    };
    return Drama(
      id: id,
      source: fresh.source.isEmpty ? source : fresh.source,
      sourceId: fresh.sourceId.isEmpty ? sourceId : fresh.sourceId,
      title: fresh.title.isEmpty || fresh.title == '短剧' ? title : fresh.title,
      description: fresh.description.isEmpty ? description : fresh.description,
      cover: fresh.cover.isEmpty || _sameImage(cover, fresh.cover)
          ? cover
          : fresh.cover,
      episodes: fresh.episodes > 0 ? fresh.episodes : episodes,
      category:
          fresh.category.isEmpty ||
              genericCategories.contains(fresh.category) &&
                  category.isNotEmpty &&
                  !genericCategories.contains(category)
          ? category
          : fresh.category,
      vip: fresh.vipStatus ?? vipStatus,
      heat: fresh.heat.isEmpty ? heat : fresh.heat,
      views: fresh.views.isEmpty ? views : fresh.views,
      onlineDate: fresh.onlineDate.isEmpty ? onlineDate : fresh.onlineDate,
      score: fresh.score.isEmpty ? score : fresh.score,
      tags: fresh.tags.isEmpty ? tags : fresh.tags,
      releaseStatus:
          fresh.releaseStatus.isEmpty || fresh.releaseStatus == 'unknown'
          ? releaseStatus
          : fresh.releaseStatus,
      badge: fresh.badge.isEmpty ? badge : fresh.badge,
    );
  }
}

bool _sameImage(String a, String b) {
  if (a.isEmpty) return false;
  final left = Uri.tryParse(a);
  final right = Uri.tryParse(b);
  return left != null &&
      right != null &&
      left.hasAuthority &&
      left.host == right.host &&
      left.path == right.path;
}

class Episode {
  Episode(this.raw, int fallback)
    : id = raw['id'] as String? ?? '',
      title = raw['title'] as String? ?? tr('第{0}集', [fallback]),
      number = intValue(raw['currentEpisode']) > 0
          ? intValue(raw['currentEpisode'])
          : fallback,
      vip = raw['vip'] == true,
      vertical = raw['vertical'] as bool?,
      audio = raw['mediaType'] == 'audio';
  final Map<String, dynamic> raw;
  final String id;
  final String title;
  final int number;
  final bool vip;
  final bool? vertical;
  final bool audio;

  static final _numbered = RegExp(
    r'^(第|ep\.?|e)?\s*\d+\s*[集章话話回期节節]?$',
    caseSensitive: false,
  );

  bool get named {
    final text = title.trim();
    return text.isNotEmpty && !_numbered.hasMatch(text);
  }

  String get label => named ? title.trim() : tr('第 {0} 集', [number]);
}

/// 选集分组大小：详情/竖屏/横屏/TV 统一 1-20、21-40… 分组切换。
const episodeGroupSize = 20;

int episodeGroupCount(int count) =>
    count <= 0 ? 0 : (count + episodeGroupSize - 1) ~/ episodeGroupSize;

String episodeGroupLabel(List<Episode> episodes, int group) {
  final start = group * episodeGroupSize;
  final end = (start + episodeGroupSize).clamp(0, episodes.length) - 1;
  return '${episodes[start].number}-${episodes[end].number}';
}

final _episodesNamedCache = Expando<bool>();

bool episodesNamed(List<Episode> episodes) {
  if (episodes.isEmpty) return false;
  if (_episodesNamedCache[episodes] case final cached?) return cached;
  final threshold = episodes.length ~/ 2;
  var named = 0;
  var remaining = episodes.length;
  for (final episode in episodes) {
    if (episode.named && ++named > threshold) {
      return _episodesNamedCache[episodes] = true;
    }
    remaining--;
    if (named + remaining <= threshold) {
      return _episodesNamedCache[episodes] = false;
    }
  }
  return _episodesNamedCache[episodes] = named * 2 > episodes.length;
}

/// 一条播放线路（子片源）：同一剧在该线路下的完整选集。
class PlayLine {
  const PlayLine({
    required this.id,
    required this.name,
    required this.episodes,
  });
  final String id;
  final String name;
  final List<Episode> episodes;

  factory PlayLine.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    return PlayLine(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      episodes: [
        for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1),
      ],
    );
  }
}

class DramaDetail {
  DramaDetail(
    this.drama,
    this.episodes, {
    this.warning = '',
    this.seasons = const [],
    this.playLines = const [],
    this.lineId = '',
  });
  final Drama drama;
  final List<Episode> episodes;
  final String warning;
  final List<DramaSeason> seasons;

  /// 全部播放线路；不足两条时为空（UI 不显示切换）。
  final List<PlayLine> playLines;

  /// 当前 episodes 所属线路 id。
  final String lineId;

  /// 可直接连播的下一季：待上线季不算，播完本季不能往没上线的季跳，
  /// 那种季走预约提醒（相关季条里仍展示为待上线）。
  DramaSeason? get nextSeason {
    final index = seasons.indexWhere((season) => season.drama.id == drama.id);
    if (index < 0 || index + 1 >= seasons.length) return null;
    final next = seasons[index + 1];
    return next.upcoming ? null : next;
  }

  factory DramaDetail.fromJson(Map<String, dynamic> json) {
    final rows = json['chapters'] as List? ?? const [];
    final lines = [
      for (final row in json['playLines'] as List? ?? const [])
        PlayLine.fromJson(_jsonMap(row)),
    ].where((line) => line.episodes.isNotEmpty).toList();
    return DramaDetail(
      Drama.fromJson(_jsonMap(json['drama'])),
      [for (var i = 0; i < rows.length; i++) Episode(_jsonMap(rows[i]), i + 1)],
      warning: json['warning'] as String? ?? '',
      playLines: lines.length > 1 ? lines : const [],
      lineId: lines.isEmpty ? '' : lines.first.id,
    );
  }
}

class DramaSeason {
  const DramaSeason({required this.number, required this.drama});
  final int number;
  final Drama drama;

  String get label => tr('第{0}季', [number]);

  bool get upcoming {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return drama.episodes == 0;
    final now = DateTime.now();
    return date.isAfter(DateTime(now.year, now.month, now.day));
  }

  String? get onlineLabel {
    final date = DateTime.tryParse(drama.onlineDate);
    if (date == null) return null;
    String two(int value) => value.toString().padLeft(2, '0');
    final day = '${two(date.month)}-${two(date.day)}';
    return upcoming ? tr('{0} 待上线', [day]) : tr('{0} 上线', [day]);
  }

  factory DramaSeason.fromJson(Map<String, dynamic> json) => DramaSeason(
    number: json['number'] as int? ?? 0,
    drama: Drama.fromJson(_jsonMap(json['drama'])),
  );
}

class CatalogPage {
  CatalogPage(
    this.items, {
    this.hasMore = false,
    this.warning = '',
    this.page = 1,
    this.fresh = false,
  });
  final List<Drama> items;
  final bool hasMore;
  final String warning;
  final int page;
  final bool fresh;
  factory CatalogPage.fromJson(Map<String, dynamic> json) => CatalogPage(
    [
      for (final row in json['items'] as List? ?? const [])
        Drama.fromJson(_jsonMap(row)),
    ],
    hasMore: json['hasMore'] == true,
    warning: json['warning'] as String? ?? '',
    page: intValue(json['page']) > 0 ? intValue(json['page']) : 1,
    fresh: json['fresh'] == true,
  );
}

class ExternalSubtitle {
  const ExternalSubtitle({
    required this.url,
    this.title = '',
    this.language = '',
    this.codec = '',
    this.isDefault = false,
  });
  final String url;
  final String title;
  final String language;
  final String codec;
  final bool isDefault;

  factory ExternalSubtitle.fromJson(Map<String, dynamic> json) =>
      ExternalSubtitle(
        url: json['url'] as String? ?? '',
        title: json['title'] as String? ?? '',
        language: json['language'] as String? ?? '',
        codec: json['codec'] as String? ?? '',
        isDefault: json['isDefault'] == true,
      );

  Map<String, dynamic> toJson() => {
    'url': url,
    'title': title,
    'language': language,
    'codec': codec,
    'isDefault': isDefault,
  };
}

class PlaybackPlan {
  const PlaybackPlan({
    required this.url,
    this.rawUrl = '',
    this.decryptedUrl = '',
    this.lanUrl = '',
    this.headers = const {},
    this.decryptionKey = '',
    this.quality = 0,
    this.qualities = const [],
    this.session = '',
    this.danmakuId = '',
    this.danmakuLocal = false,
    this.prefetchedBytes = 0,
    this.expiresAt = 0,
    this.routeIndex = 0,
    this.routeCount = 1,
    this.local = false,
    this.live = false,
    this.subtitles = const [],
  });
  final String url;
  final String rawUrl;
  final String decryptedUrl;
  /// 局域网起源喂流地址（投影可达），AvPlayer 走 AirPlay 时优先；为空退回回环/直链。
  final String lanUrl;
  final Map<String, String> headers;
  final String decryptionKey;
  final int quality;
  final List<int> qualities;
  final String session;
  final String danmakuId;
  final bool danmakuLocal;
  final int prefetchedBytes;
  final int expiresAt;
  final int routeIndex;
  final int routeCount;
  final bool local;
  final bool live;
  final List<ExternalSubtitle> subtitles;
  bool get hasDanmaku => session.isNotEmpty && danmakuId.isNotEmpty;
  bool get hasAlternative => session.isNotEmpty && routeIndex + 1 < routeCount;
  String get decryptedOrRawUrl => decryptedUrl.isNotEmpty ? decryptedUrl : url;
  /// 可直连上游的公网直链：无解密密钥且保留了原始地址时非空。
  /// 系统播放器（AVPlayer）直拉该地址，便于本机起稳并把 URL 交 AirPlay。
  String get directRawUrl =>
      decryptionKey.isEmpty &&
      (rawUrl.startsWith('http://') || rawUrl.startsWith('https://'))
      ? rawUrl
      : '';
  factory PlaybackPlan.fromJson(Map<String, dynamic> json) => PlaybackPlan(
    url: json['url'] as String? ?? '',
    rawUrl: json['rawUrl'] as String? ?? '',
    decryptedUrl: json['decryptedUrl'] as String? ?? '',
    lanUrl: json['lanUrl'] as String? ?? '',
    local: json['local'] == true,
    live: json['live'] == true,
    headers: (json['headers'] as Map? ?? {}).map(
      (key, value) => MapEntry(key.toString(), value.toString()),
    ),
    decryptionKey: json['decryptionKey'] as String? ?? '',
    quality: intValue(json['quality']),
    qualities: (json['qualities'] as List? ?? []).map(intValue).toSet().toList()
      ..sort((a, b) => b.compareTo(a)),
    session: json['session'] as String? ?? '',
    danmakuId: json['danmakuId'] as String? ?? '',
    danmakuLocal: json['danmakuLocal'] == true,
    prefetchedBytes: intValue(json['prefetchedBytes']),
    expiresAt: intValue(json['expiresAt']),
    routeIndex: intValue(json['routeIndex']),
    routeCount: intValue(json['routeCount']) > 0
        ? intValue(json['routeCount'])
        : 1,
    subtitles: [
      for (final row in json['subtitles'] as List? ?? const [])
        if (row is Map) ExternalSubtitle.fromJson(_jsonMap(row)),
    ].where((subtitle) => subtitle.url.isNotEmpty).toList(),
  );
}

class WatchEntry {
  WatchEntry({
    required this.drama,
    required this.episode,
    required this.position,
    required this.duration,
    required this.updatedAt,
  });
  final Drama drama;
  final int episode;
  final double position;
  final double duration;
  final DateTime updatedAt;
  bool get finished => duration > 1 && position >= duration - 1;
  Map<String, dynamic> toJson() => {
    'drama': drama.toJson(),
    'episode': episode,
    'position': position,
    'duration': duration,
    'updatedAt': updatedAt.toIso8601String(),
  };
  factory WatchEntry.fromJson(Map<String, dynamic> json) => WatchEntry(
    drama: Drama.fromJson(Map<String, dynamic>.from(json['drama'] as Map)),
    episode: intValue(json['episode']),
    position: (json['position'] as num?)?.toDouble() ?? 0,
    duration: (json['duration'] as num?)?.toDouble() ?? 0,
    updatedAt:
        DateTime.tryParse(json['updatedAt'].toString()) ?? DateTime(2000),
  );
}

class DownloadJob {
  const DownloadJob({
    required this.id,
    required this.drama,
    required this.episode,
    required this.state,
    this.bytes = 0,
    this.total = 0,
    this.progress = 0,
    this.quality = 0,
    this.actualQuality = 0,
    this.error = '',
    this.created = 0,
    this.revision = 0,
    this.archived = false,
    this.durationMs = 0,
    this.danmakuCached = false,
    this.danmakuCount = 0,
  });
  final int created;
  final int revision;
  final bool archived;
  final int durationMs;
  final bool danmakuCached;
  final int danmakuCount;
  final String id;
  final Drama drama;
  final Episode episode;
  final String state;
  final int bytes;
  final int total;
  final double progress;
  final int quality;
  final int actualQuality;
  final String error;
  bool get completed => state == 'completed';
  bool get active => state == 'queued' || state == 'downloading';
  bool get resumable => state == 'paused' || state == 'failed';
  bool get converting => state == 'converting';
  String get stateLabel => switch (state) {
    'queued' => tr('等待下载'),
    'downloading' => tr('正在下载'),
    'converting' => tr('正在处理'),
    'paused' => tr('已暂停'),
    'failed' => tr('下载失败'),
    'completed' => tr('已下载'),
    'removing' => tr('正在取消'),
    _ => tr('等待更新'),
  };
  factory DownloadJob.fromJson(Map<String, dynamic> value) => DownloadJob(
    id: value['id'] as String? ?? '',
    drama: Drama.fromJson(Map<String, dynamic>.from(value['drama'] as Map)),
    episode: Episode(
      Map<String, dynamic>.from(value['chapter'] as Map),
      intValue(value['index']),
    ),
    state: value['state'] as String? ?? 'failed',
    bytes: intValue(value['bytes']),
    total: intValue(value['total']),
    progress: ((value['progress'] as num?)?.toDouble() ?? 0).clamp(0, 1),
    quality: intValue(value['quality']),
    actualQuality: intValue(value['actualQuality']),
    error: value['error'] as String? ?? '',
    created: intValue(value['created']),
    revision: intValue(value['revision']),
    archived: value['archived'] == true,
    durationMs: intValue(value['durationMs']),
    danmakuCached: value['danmakuCached'] == true,
    danmakuCount: intValue(value['danmakuCount']),
  );
}

typedef DownloadConversion = ({String input, String key, String output});
typedef CastDevice = ({String id, String name});
typedef CastStatus = ({String state, double position, double duration});

List<Map<String, dynamic>> readJsonList(String? value) {
  try {
    return (jsonDecode(value ?? '[]') as List)
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  } catch (_) {
    return [];
  }
}
