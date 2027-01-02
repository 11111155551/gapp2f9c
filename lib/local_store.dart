import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';
import 'catalog_sort.dart' show normalizedSearchText;
import 'diary_service.dart';
import 'dock_preferences.dart';
import 'download_preferences.dart';
import 'follow_state.dart';
import 'legacy_secret_cleanup.dart';
import 'local_files.dart';
import 'local_profiles.dart';
import 'local_snapshot.dart';
import 'models.dart';
import 'page_animation.dart';
import 'playback_preferences.dart';
import 'stats/watch_log.dart';
import 'theme_color.dart';

const _usersFile = LocalFiles.marker;
const _maxRecentSearches = 100;
const _maxSearchRunes = 80;

String _recentSearchKey(String query) {
  final normalized = normalizedSearchText(query);
  return normalized.isNotEmpty ? normalized : query.trim();
}
const _settingsFile = 'settings.json';
const _displayModes = {'auto', 'television', 'phone', 'pad', 'window'};
const _themeModes = {'light', 'dark', 'system'};
const _languages = {'system', 'zh', 'en'};
Map<String, String> get coverBlurLaunchModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
Map<String, String> get incognitoBrowseModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
const _movedFlags = {
  'followSystemColor': 'followSystemColor',
  'checkUpdates': 'checkUpdates',
  'shareUsage': 'shareUsage',
  'autoExport': 'exportAfterDownload',
  'deleteAfterAutoExport': 'deleteAfterAutoExport',
  'deleteAfterManualExport': 'deleteAfterManualExport',
  'televisionKeyboard': 'televisionKeyboard',
};
const _movedTexts = {'themeColor', 'ignoredUpdate'};
const _backupFlagDefaults = {
  'followSystemColor': true,
  'televisionKeyboard': true,
  'historyTab': true,
  'exploreBanner': true,
  'pureBlack': false,
  'translateContent': false,
  'blurCoversButton': true,
  'blurAllCovers': true,
  'checkUpdates': true,
  'exportAfterDownload': false,
  'deleteAfterAutoExport': false,
  'deleteAfterManualExport': false,
  'shareUsage': true,
  'crashReports': true,
  'followNotifications': true,
  'hongguoAutoUpdate': true,
  'moduleAutoUpdate': false,
  'v3Ui': true,
};
String get _blocked => tr('本地用户配置损坏，已锁定访问。原始记录已保留，请重新读取或从备份恢复。');
String get _unreadable =>
    tr('读写本地记录时系统报错，已锁定访问，原有记录已保留。请稍后重新读取；反复出现时请查看日记里的报错内容。');

String _userFile(String id, String name) => 'users/$id/$name.json';

List<Object?> _list(Object? value) => value is List ? value : const [];
Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : {};
Iterable<Map<String, dynamic>> _rows(Object? value) =>
    _list(value).whereType<Map>().map(Map<String, dynamic>.from);

bool _sameDrama(Drama a, Drama b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.source == b.source &&
        a.sourceId == b.sourceId &&
        a.title == b.title &&
        a.description == b.description &&
        a.cover == b.cover &&
        a.episodes == b.episodes &&
        a.category == b.category &&
        a.vipStatus == b.vipStatus &&
        a.heat == b.heat &&
        a.views == b.views &&
        a.onlineDate == b.onlineDate &&
        a.score == b.score &&
        a.releaseStatus == b.releaseStatus &&
        a.badge == b.badge &&
        listEquals(a.tags, b.tags);

bool _sameSeriesSeasonNotice(SeriesSeasonNotice a, SeriesSeasonNotice b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.title == b.title &&
        a.season == b.season &&
        a.unit == b.unit &&
        a.read == b.read;

bool _sameSeriesSeasons(
  Map<String, SeriesSeasonNotice> a,
  Map<String, SeriesSeasonNotice> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || !_sameSeriesSeasonNotice(entry.value, other)) {
      return false;
    }
  }
  return true;
}

bool _sameFollowState(FollowState a, FollowState b) =>
    identical(a, b) ||
    a.knownEpisodes == b.knownEpisodes &&
        a.readEpisodes == b.readEpisodes &&
        a.seasonsSeeded == b.seasonsSeeded &&
        a.seasonsCataloged == b.seasonsCataloged &&
        _sameSeriesSeasons(a.seriesSeasons, b.seriesSeasons) &&
        sameSeriesCatalog(a.seriesCatalog, b.seriesCatalog);

class _SignalNotifier extends ChangeNotifier {
  void emit() => notifyListeners();
}

class LocalStore extends ChangeNotifier {
  LocalStore._(this.preferences, this.files, this._pinHasher);

  static Future<LocalStore> open(
    SharedPreferences preferences,
    LocalFiles files, {
    Future<String> Function(String, String)? pinHasher,
  }) async {
    final store = LocalStore._(preferences, files, pinHasher ?? hashProfilePin);
    await store._initialize();
    return store;
  }

  final SharedPreferences preferences;
  final LocalFiles files;
  final Future<String> Function(String pin, String salt) _pinHasher;
  final _appConfig = _SignalNotifier();
  Object? _appConfigKey;
  final Map<String, WatchEntry> _history = {};
  Map<String, Drama> _favorites = {};
  Map<String, FollowState> _followStates = {};
  Map<String, FollowCheck> _followChecks = {};
  Map<String, Object?> _settings = {};
  Map<String, Object?> _userSettings = {};
  DockPreferences? _cachedDock;
  Future<void> _writes = Future<void>.value();
  List<LocalProfile> _profiles = [];
  String _current = 'default';
  bool? _forceLogin;
  bool _locked = false;
  bool _disposed = false;
  bool _erased = false;
  String? _configurationError;
  String? _incognitoSource;
  String? _lastNonAdultSource;
  int _epoch = 0;
  int _failures = 0;
  DateTime _retryAfter = DateTime(2000);
  List<WatchEntry>? _cachedHistory;
  List<Drama>? _cachedFavorites;
  PlaybackPreferences? _cachedPlayback;
  DownloadPreferences? _cachedDownload;
  LocalProfile? _cachedProfile;
  List<SourceSite>? _cachedSources;
  List<SourceSite>? _cachedSourceValues;

  Listenable get appConfig => _appConfig;

  var _libraryRevision = 0;
  int get libraryRevision => _libraryRevision;

  void _invalidateCaches() {
    _libraryRevision++;
    _cachedHistory = null;
    _cachedFavorites = null;
    _cachedPlayback = null;
    _cachedDownload = null;
    _cachedProfile = null;
    _cachedSources = null;
    _cachedSourceValues = null;
  }

  Object _appConfigSignature() => (
    locked,
    _epoch,
    acceptedTerms,
    language,
    displayMode,
    themeMode,
    followSystemColor,
    themeColor,
    pureBlack,
    // 根 MaterialApp 只听 appConfig 重建：界面风格不进签名时，
    // 设置里切换要等下次启动/其他配置变化才生效。
    v3Ui,
    translateContent,
    blurCoversButton,
    blurCoversLaunch,
    blurAllCovers,
    incognitoBrowse,
    canBrowse,
    historyTab,
    sideBarExpanded,
    source,
    SourceSite.values,
  );

  Future<void> _initialize() async {
    try {
      await _load();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _invalidateCaches();
    _appConfigKey = _appConfigSignature();
  }

  Future<void> _load() async {
    try {
      if (!await files.exists()) await _migrate();
    } on FileSystemException {
      rethrow;
    } catch (error) {
      DiaryService.add('[存储] 本地记录初始化失败，已锁定保护原有记录：$error');
      _block(_blocked);
      return;
    }
    final loaded = await Future.wait<Object?>([
      _readMap(_settingsFile),
      files.read(_usersFile),
    ]);
    _settings = loaded[0] as Map<String, Object?>;
    final users = loaded[1];
    SourceSite.arrange(sourceOrder);
    try {
      if (users is! Map) throw FormatException(tr('用户配置无效'));
      _profiles = _readProfiles(users['profiles']);
      _current = users['active'] is String
          ? users['active'] as String
          : 'default';
      _forceLogin = users['forceLogin'] is bool
          ? users['forceLogin'] as bool
          : null;
    } on FileSystemException {
      rethrow;
    } catch (error) {
      DiaryService.add('[存储] 用户配置无法解析，已锁定保护原有记录：$error');
      _block(_blocked);
      return;
    }
    if (!_profiles.any((profile) => profile.id == _current)) {
      _current = _profiles.firstWhere((profile) => profile.admin).id;
    }
    _configurationError = null;
    _locked =
        (forceLogin && profile.protected) ||
        (_forceLogin == true && _profiles.length > 1);
    // 旧版红果账号的登录凭据文件启动时清掉（含备份副本），
    // 删不掉也不挡启动；settings 里的旧开关值不再读取，安全忽略。
    for (final profile in _profiles) {
      await files
          .removeFile('users/${profile.id}/hongguoSync.json')
          .catchError(
            (Object error) => DiaryService.addThrottled(
              'hongguo-credential-cleanup',
              '[存储] 旧红果登录凭据清理失败：$error',
            ),
          );
      // 同步已删除：旧同步墓碑文件启动时清掉，删不掉也不挡启动。
      await files
          .removeFile('users/${profile.id}/syncMeta.json')
          .catchError((Object _) {});
    }
    // 同步/借力已删除：旧 token 是凭据，不能只从内存摘掉等
    // 下次保存——启动时立即落盘清掉，并 scrub 写新版时改名
    // 出的 .bak 备份副本（旧版含 token）。落盘失败不挡启动，
    // 下次启动再清；WebDAV 配置在偏好里一并清。
    final hadLegacyTokens = _settings.keys.any(
      (key) => key.startsWith('pythonEngine') || key == 'pythonBorrowToken',
    );
    _settings.removeWhere(
      (key, _) => key.startsWith('pythonEngine') || key == 'pythonBorrowToken',
    );
    if (hadLegacyTokens) {
      await _write(_settingsFile, _settings).catchError((Object error) {
        DiaryService.addThrottled(
          'legacy-token-cleanup',
          '[存储] 旧借力 token 清理落盘失败，下次启动再清：$error',
        );
      });
    }
    await files
        .scrubBackup(_settingsFile, const ['pythonEngine', 'pythonBorrowToken'])
        .catchError((Object _) {});
    await cleanupLegacySecretVault();
    await preferences.remove('webdav.config');
    await preferences.remove('webdav.lastSyncAt');
    await _loadUser();
  }

  Future<void> _migrate() async {
    final snapshot = LocalSnapshot(preferences);
    String? text(String key) => snapshot.getString(key);
    T decoded<T>(String? raw, T fallback) {
      try {
        final value = raw == null ? null : jsonDecode(raw);
        return value is T ? value : fallback;
      } catch (error) {
        DiaryService.addThrottled(
          'migrate-decode',
          '[存储] 旧记录某项内容无法解析，迁移时按空值处理：$error',
        );
        return fallback;
      }
    }

    String key(String name, String id) =>
        id == 'default' ? name : 'profile.$id.$name';
    final rawProfiles = text('profiles');
    if (rawProfiles == null &&
        (text('activeProfile') != null ||
            snapshot.values.keys.any((key) => key.startsWith('profile.')))) {
      throw FormatException(tr('已有用户配置缺失'));
    }
    final profiles = rawProfiles == null
        ? [LocalProfile(id: 'default', name: tr('管理员'), admin: true)]
        : _readProfiles(jsonDecode(rawProfiles));
    final contents = <String, Object?>{
      _settingsFile: {
        'displayMode': ?text('displayMode'),
        'themeMode': ?text('themeMode'),
        'sourceSwitches': decoded<Map>(text('sourceSwitches'), {}),
        'exportAfterDownload': ?snapshot.getBool('autoExport'),
        for (final entry in _movedFlags.entries)
          if (preferences.get(entry.key) case final bool value)
            entry.value: value,
        for (final name in _movedTexts)
          if (preferences.get(name) case final String value) name: value,
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': text('activeProfile') ?? 'default',
        'forceLogin': ?snapshot.getBool('forceLogin'),
      },
    };
    for (final profile in profiles) {
      final id = profile.id;
      final checks = preferences.get('followChecks.$id');
      contents.addAll({
        _userFile(id, 'history'): readJsonList(text(key('history', id))),
        _userFile(id, 'favorites'): {
          'favorites': readJsonList(text(key('favorites', id))),
          'followStates': decoded<Map>(text(key('followStates', id)), {}),
        },
        _userFile(id, 'followChecks'): decoded<Map>(
          checks is String ? checks : null,
          {},
        ),
        _userFile(id, 'settings'): {
          'source': ?text(key('source', id)),
          'playback': decoded<Map>(text(key('playback', id)), {}),
          'downloadPreferences': decoded<Map>(
            text(key('downloadPreferences', id)),
            {},
          ),
          'recentSearches': decoded<List>(text(key('recentSearches', id)), []),
        },
      });
    }
    await files.replaceAll(contents);
    await _removeLegacy();
  }

  Future<void> _removeLegacy() async {
    for (final key in preferences.getKeys().toList()) {
      if (LocalSnapshot.legacy(key) ||
          _movedFlags.containsKey(key) ||
          _movedTexts.contains(key)) {
        await preferences.remove(key);
      }
    }
  }

  Future<Object?> _readFile(String name) async {
    try {
      return await files.read(name);
    } on FormatException {
      DiaryService.add('[存储] $name 内容无法解析，已改名保留，按空记录继续');
      await files
          .quarantine(name)
          .catchError(
            (Object error) => DiaryService.addThrottled(
              'quarantine',
              '[存储] $name 改名保留失败，下次写入可能覆盖损坏原件：$error',
            ),
          );
      return null;
    }
  }

  Future<Map<String, Object?>> _readMap(String name) async =>
      _map(await _readFile(name));

  Future<({List<Object?> favorites, Map<String, Object?> states})>
  _readFavorites(String id) async {
    final data = await _readFile(_userFile(id, 'favorites'));
    if (data is Map) {
      return (
        favorites: _list(data['favorites']),
        states: _map(data['followStates']),
      );
    }
    return (
      favorites: _list(data),
      states: await _readMap(_userFile(id, 'followStates')),
    );
  }

  Future<void> _loadUser() async {
    _history.clear();
    _favorites.clear();
    _followStates.clear();
    _followChecks = {};
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _invalidateCaches();
    if (_configurationError != null) return;
    final id = _current;
    final loaded = await Future.wait<Object?>([
      _readMap(_userFile(id, 'settings')),
      _readFile(_userFile(id, 'history')),
      _readFavorites(id),
      _readFile(_userFile(id, 'followChecks')),
    ]);
    final userSettings = loaded[0] as Map<String, Object?>;
    final rawHistory = loaded[1];
    final collection =
        loaded[2] as ({List<Object?> favorites, Map<String, Object?> states});
    final rawChecks = loaded[3];
    _userSettings = userSettings..remove('syncCode');
    final savedSource = _userSettings['source'];
    if (savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    // 损坏行跳过不挡启动，但不能无声丢记录：汇总计数后落一条日志。
    var droppedHistory = 0;
    var droppedFavorites = 0;
    var resetFollowStates = 0;
    var droppedChecks = 0;
    for (final row in _rows(rawHistory)) {
      try {
        final entry = WatchEntry.fromJson(row);
        _history[entry.drama.id] = entry;
      } catch (_) {
        droppedHistory++;
      }
    }
    for (final row in _rows(collection.favorites)) {
      try {
        final drama = Drama.fromJson(row);
        _favorites[drama.id] = drama;
      } catch (_) {
        droppedFavorites++;
      }
    }
    for (final drama in _favorites.values) {
      try {
        _followStates[drama.id] = FollowState.fromJson(
          Map<String, dynamic>.from(collection.states[drama.id] as Map),
        );
      } catch (_) {
        // 无状态记录的新收藏走这里是常态，不计数；有记录却解析失败
        // 才算状态被重置。
        if (collection.states.containsKey(drama.id)) resetFollowStates++;
        _followStates[drama.id] = FollowState.initial(drama);
      }
    }
    final checks = _map(rawChecks);
    for (final entry in checks.entries) {
      try {
        _followChecks[entry.key] = FollowCheck.fromJson(entry.value);
      } catch (_) {
        droppedChecks++;
      }
    }
    if (droppedHistory + droppedFavorites + resetFollowStates + droppedChecks >
        0) {
      DiaryService.add(
        '[存储] 本地记录有损坏行已跳过：历史 $droppedHistory 条、'
        '收藏 $droppedFavorites 条、追剧状态重置 $resetFollowStates 条、'
        '追剧检查 $droppedChecks 条（原件未改动，下次保存会以剩余记录为准）',
      );
    }
    _invalidateCaches();
  }

  static List<LocalProfile> _readProfiles(dynamic records) {
    final profiles = (records as List)
        .map(
          (row) => LocalProfile.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .toList();
    if (profiles.isEmpty ||
        profiles.length > 20 ||
        profiles.map((profile) => profile.id).toSet().length !=
            profiles.length ||
        profiles.where((profile) => profile.admin).length != 1) {
      throw FormatException(tr('用户配置无效'));
    }
    return profiles;
  }

  void _block(String message) {
    _configurationError = message;
    _locked = true;
    _profiles = [
      LocalProfile(id: 'default', name: tr('配置待恢复'), download: false),
    ];
    _current = 'default';
    _forceLogin = null;
    _history.clear();
    _favorites.clear();
    _followStates.clear();
    _followChecks = {};
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _invalidateCaches();
  }

  void _notify() {
    _invalidateCaches();
    if (_disposed) return;
    final nextConfig = _appConfigSignature();
    final configChanged = nextConfig != _appConfigKey;
    _appConfigKey = nextConfig;
    notifyListeners();
    if (configChanged) _appConfig.emit();
  }

  void sourcesChanged() {
    final savedSource = _userSettings['source'];
    if (_lastNonAdultSource == null &&
        savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    _notify();
  }

  ({Map<String, int> follows, Map<String, int> history})
  missingSourceRecords() {
    Map<String, int> count(Iterable<String> sources) {
      final counts = <String, int>{};
      for (final source in sources) {
        if (!SourceSite.isAvailable(source)) {
          counts[source] = (counts[source] ?? 0) + 1;
        }
      }
      return counts;
    }

    if (locked) return (follows: const {}, history: const {});
    return (
      follows: count(_favorites.values.map((drama) => drama.source)),
      history: count(_history.values.map((entry) => entry.drama.source)),
    );
  }

  Future<void> _write(String name, Object? value, {bool flush = true}) async {
    try {
      await (flush
          ? files.write(name, value)
          : files.writeUnflushed(name, value));
    } catch (error) {
      // 落盘失败必须留日志（含文件名与原始错误），否则记录
      // 静默丢失无从排查；对用户仍只报可行动的提示。
      DiaryService.add('[存储] 保存 $name 失败：$error');
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
  }

  void _ensureSourceCacheCurrent() {
    final current = SourceSite.values;
    if (!identical(_cachedSourceValues, current)) {
      _cachedSourceValues = current;
      _cachedSources = null;
      _cachedHistory = null;
      _cachedFavorites = null;
      _libraryRevision++;
    }
  }

  String? get configurationError => _configurationError;
  List<LocalProfile> get profiles => List.unmodifiable(_profiles);
  LocalProfile get profile => _cachedProfile ??= _profiles.firstWhere(
    (profile) => profile.id == _current,
  );
  bool get locked => _locked || _configurationError != null;
  int get profileEpoch => _epoch;
  bool get forceLogin {
    if (_configurationError != null) return true;
    final admin = _profiles.firstWhere((profile) => profile.admin);
    return _forceLogin ?? admin.protected;
  }

  bool get canDownload => !locked && (profile.admin || profile.download);
  bool get canBrowse => !locked && (profile.admin || profile.browse);
  bool get canManageOtherFollows =>
      !locked && profile.admin && _profiles.any((profile) => !profile.admin);
  bool get adminProtected =>
      _profiles.firstWhere((profile) => profile.admin).protected;

  Future<void> verifyAdmin(String pin) => _queue(
    () => _checkPin(_profiles.firstWhere((profile) => profile.admin), pin),
  );

  /// 独立模块密码：与账号密码分开，仅用于安装/更新模块的门禁。
  Map<String, String> get _modulePin {
    final stored = _map(_settings['modulePin']);
    return {
      'salt': stored['salt']?.toString() ?? '',
      'hash': stored['hash']?.toString() ?? '',
    };
  }

  bool get modulePasswordProtected {
    final pin = _modulePin;
    return pin['salt']!.isNotEmpty && pin['hash']!.isNotEmpty;
  }

  Future<void> setModulePassword(String? pin) => _queue(() async {
    _requireAdmin();
    if (pin == null || pin.isEmpty) {
      await _setting('modulePin', const <String, Object?>{});
      return;
    }
    if (pin.length < 6 || pin.length > 128) {
      throw StateError(tr('密码需要 6 至 128 个字符'));
    }
    final salt = randomProfileToken();
    final hash = await _pinHasher(pin, salt);
    await _setting('modulePin', {'salt': salt, 'hash': hash});
  });

  Future<bool> verifyModulePassword(String pin) async {
    final stored = _modulePin;
    final salt = stored['salt']!;
    final hash = stored['hash']!;
    if (salt.isEmpty || hash.isEmpty) return true;
    final actual = await _pinHasher(pin, salt);
    var difference = actual.length ^ hash.length;
    for (var i = 0; i < actual.length && i < hash.length; i++) {
      difference |= actual.codeUnitAt(i) ^ hash.codeUnitAt(i);
    }
    return difference == 0;
  }

  Future<List<String>> eraseAll(Future<List<String>> Function() wipe) async {
    var leftover = const <String>[];
    await _queue(() async {
      _requireAdmin();
      leftover = await wipe();
      _erased = true;
      await preferences.clear();
    });
    return leftover;
  }

  bool allowsSource(String source) =>
      !locked &&
      SourceSite.isAvailable(source) &&
      profile.allows(source) &&
      sourceEnabled(source);
  List<SourceSite> get sources {
    _ensureSourceCacheCurrent();
    return _cachedSources ??= List.unmodifiable(
      SourceSite.values.where((site) => allowsSource(site.id)),
    );
  }

  List<SourceSite> get permittedSources => [
    for (final site in SourceSite.values)
      if (!locked && profile.allows(site.id)) site,
  ];

  bool get mangaSectionInstalled =>
      preferences.getBool('section.manga.installed') ?? false;
  bool get animeSectionInstalled =>
      preferences.getBool('section.anime.installed') ?? false;

  bool get desktopSidebar => preferences.getBool('desktopSidebar') ?? false;

  DockPreferences get dockPreferences =>
      _cachedDock ??= DockPreferences.fromJson(
        Map<String, dynamic>.from(_map(_settings['dock'])),
      );

  PageAnimation get pageAnimation =>
      PageAnimation.values.asNameMap()[preferences.getString('pageAnimation')] ??
      PageAnimation.defaultMode;

  Future<void> setDesktopSidebar(bool value) => _queue(() async {
    await preferences.setBool('desktopSidebar', value);
    _notify();
  });

  Future<void> setMangaSectionInstalled(bool value) => _queue(() async {
    await preferences.setBool('section.manga.installed', value);
    _notify();
  });

  Future<void> setAnimeSectionInstalled(bool value) => _queue(() async {
    await preferences.setBool('section.anime.installed', value);
    _notify();
  });

  Future<void> setPageAnimation(PageAnimation value) => _queue(() async {
    await preferences.setString('pageAnimation', value.name);
    _notify();
  });

  /// 代理内核选择：`candy` = 糖果自有二改内核（xray/sing-box 回落，FFI 直连 Go 库）；
  /// `concord` = 果映 Concord 内核（Rust 静态库，独立通道 com.guoapp.app2/vpn）。
  /// 两套并存、独立入口；切换时由页面层互斥停掉另一套，避免端口冲突。
  String get proxyEngine => preferences.getString('proxyEngine') ?? 'candy';

  Future<void> setProxyEngine(String value) => _queue(() async {
    await preferences.setString('proxyEngine', value);
    _notify();
  });

  Future<void> setDockPreferences(DockPreferences value) {
    _cachedDock = value;
    _settings = {..._settings, 'dock': value.toJson()};
    _notify();
    return _queue(() => _saveSettings(_settings));
  }

  bool sourceEnabled(String source) => switch (_settings['sourceSwitches']) {
    final Map switches when switches[source] is bool =>
      switches[source] as bool,
    _ => true,
  };

  Future<void> setSourceEnabled(String source, bool enabled) {
    if (!SourceSite.isAvailable(source)) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final switches = {..._map(_settings['sourceSwitches']), source: enabled};
      await _saveSettings({..._settings, 'sourceSwitches': switches});
    });
  }

  List<String> get sourceOrder =>
      _list(_settings['sourceOrder']).whereType<String>().toList();

  Future<void> setSourceOrder(List<String> order) {
    if (order.any((id) => !validSourceId(id))) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      // 上限须盖住整份配置的站点数（主流接口 100+ 站），
      // 截断会让尾部站点脱离配置顺序。
      final merged = {...order, ...sourceOrder}.take(1000).toList();
      await _saveSettings({..._settings, 'sourceOrder': merged});
    });
  }

  List<String> _restoredModules = const [];

  List<String> takeRestoredModules() {
    final modules = _restoredModules;
    _restoredModules = const [];
    return modules;
  }

  Map<String, FollowCheck> get followChecks => Map.of(_followChecks);

  Future<void> saveFollowChecks(
    Map<String, FollowCheck> checks, {
    required int epoch,
  }) => _queue(() async {
    if (locked || epoch != _epoch) return;
    final kept = {
      for (final entry in _followChecks.entries)
        if (_favorites[entry.key] case final drama?
            when isIncognito(drama.source))
          entry.key: entry.value,
      for (final entry in checks.entries)
        if (_favorites[entry.key] case final drama?
            when !isIncognito(drama.source))
          entry.key: entry.value,
    };
    await _write(_userFile(_current, 'followChecks'), {
      for (final entry in kept.entries) entry.key: entry.value.toJson(),
    });
    _followChecks = kept;
  });

  List<WatchEntry> get history {
    _ensureSourceCacheCurrent();
    return _cachedHistory ??= List.unmodifiable(
      _history.values
          .where((entry) => allowsSource(entry.drama.source))
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
    );
  }

  List<Drama> get favorites {
    _ensureSourceCacheCurrent();
    return _cachedFavorites ??= List.unmodifiable(
      _favorites.values
          .where((drama) => allowsSource(drama.source))
          .toList()
          .reversed,
    );
  }

  WatchEntry? watched(String id) {
    final entry = _history[id];
    return entry != null && allowsSource(entry.drama.source) ? entry : null;
  }

  bool isFavorite(String id) =>
      _favorites[id] != null && allowsSource(_favorites[id]!.source);
  FollowState? following(String id) =>
      isFavorite(id) ? _followStates[id] : null;

  bool _backupFlag(String key) => switch (_settings[key]) {
    final bool value => value,
    _ => _backupFlagDefaults[key]!,
  };

  String get displayMode {
    final value = _settings['displayMode'];
    return _displayModes.contains(value) ? value as String : 'auto';
  }

  String get themeMode {
    final value = _settings['themeMode'];
    return _themeModes.contains(value) ? value as String : 'system';
  }

  String get language {
    final value = _settings['language'];
    return _languages.contains(value) ? value as String : 'zh';
  }

  bool get followSystemColor => _backupFlag('followSystemColor');
  ThemeColor get themeColor =>
      ThemeColor.byName(_settings['themeColor']) ?? ThemeColor.orange;
  bool get sideBarExpanded => preferences.getBool('sideBarExpanded') ?? true;

  /// PC 侧栏完全隐藏（空间全给内容，Ctrl+B 或左缘悬停找回）。
  bool get sideBarHidden => preferences.getBool('sideBarHidden') ?? false;

  /// 冷启动后是否后台静默跑一遍节点测速（不弹界面）。
  bool get coldStartSpeedTest =>
      preferences.getBool('coldStartSpeedTest') ?? true;

  /// 上次选的播放线路（按剧记忆）。
  String? playLineOf(String dramaId) =>
      preferences.getString('playLine.$dramaId');

  Future<void> setPlayLine(String dramaId, String lineId) =>
      preferences.setString('playLine.$dramaId', lineId);

  /// 导入爬虫配置的地址历史（参考 FongMi：多条记录、点选填入、
  /// 可逐条删除），最新在前，最多保留 20 条。只记地址
  /// （http/https/file），粘贴的整段 JSON 不入历史，避免撑爆偏好。
  /// 旧版只记一条的 lastCatvodImport 自动迁移为第一条。
  List<String> get catvodImportHistory {
    final history = preferences.getStringList('catvodImportHistory');
    if (history != null) return history;
    final legacy = preferences.getString('lastCatvodImport')?.trim() ?? '';
    return _isCatvodImportAddress(legacy) ? [legacy] : const [];
  }

  static bool _isCatvodImportAddress(String value) =>
      value.length <= 2048 &&
      (value.startsWith('http://') ||
          value.startsWith('https://') ||
          value.startsWith('file://'));

  /// 记录一条配置地址：已有的移到最前，超上限丢最旧。
  Future<void> addCatvodImportHistory(String value) async {
    final address = value.trim();
    if (!_isCatvodImportAddress(address)) return;
    final history = [
      address,
      for (final item in catvodImportHistory)
        if (item != address) item,
    ].take(20).toList();
    await preferences.setStringList('catvodImportHistory', history);
    await preferences.remove('lastCatvodImport');
  }

  /// 当前影视配置接口地址（单接口模型：换接口旧站点消失）。
  /// 空 = 还没载入接口，或上次是粘贴 JSON 载入。
  String get vodConfigAddress =>
      preferences.getString('vodConfigAddress')?.trim() ?? '';

  Future<void> setVodConfigAddress(String value) async {
    final address = value.trim();
    if (address.isEmpty) {
      await preferences.remove('vodConfigAddress');
    } else {
      await preferences.setString('vodConfigAddress', address);
    }
  }

  Future<void> removeCatvodImportHistory(String value) async {
    final history = [
      for (final item in catvodImportHistory)
        if (item != value) item,
    ];
    await preferences.setStringList('catvodImportHistory', history);
    await preferences.remove('lastCatvodImport');
  }

  bool get playerWide => preferences.getBool('playerWide') ?? false;
  double get playerVolume => preferences.getDouble('playerVolume') ?? 100;
  ({double left, double top, double extent})? get miniWindow {
    final values = preferences
        .getString('miniWindow')
        ?.split(',')
        .map(double.tryParse)
        .toList();
    if (values == null || values.length != 3 || values.contains(null)) {
      return null;
    }
    return (left: values[0]!, top: values[1]!, extent: values[2]!);
  }

  bool get televisionKeyboard => _backupFlag('televisionKeyboard');
  bool get historyTab => _backupFlag('historyTab');
  bool get exploreBanner => _backupFlag('exploreBanner');
  bool get v3Ui => _backupFlag('v3Ui');

  bool get pureBlack => _backupFlag('pureBlack');
  bool get translateContent => _backupFlag('translateContent');
  bool get blurCoversButton => _backupFlag('blurCoversButton');
  String get blurCoversLaunch => switch (_settings['blurCoversLaunch']) {
    final String mode when coverBlurLaunchModes.containsKey(mode) => mode,
    _ => switch (_settings['blurCoversOnLaunch']) {
      true => 'all',
      false => 'off',
      _ => 'adult',
    },
  };
  bool get blurAllCovers => _backupFlag('blurAllCovers');
  bool get checkUpdates => _backupFlag('checkUpdates');
  bool get autoExport => _backupFlag('exportAfterDownload');
  bool get deleteAfterAutoExport => _backupFlag('deleteAfterAutoExport');
  bool get deleteAfterManualExport => _backupFlag('deleteAfterManualExport');
  bool get shareUsage => _backupFlag('shareUsage');
  bool get crashReports => _backupFlag('crashReports');
  bool get followNotifications => _backupFlag('followNotifications');
  bool get hongguoAutoUpdate => _backupFlag('hongguoAutoUpdate');
  bool get moduleAutoUpdate => _backupFlag('moduleAutoUpdate');

  /// TMDB API key（当前用户；不进备份，空=首页不显示 TMDB 趋势）。
  String get tmdbApiKey => locked
      ? ''
      : switch (_userSettings['tmdbApiKey']) {
          final String key => key,
          _ => '',
        };

  int get acceptedTerms => switch (_settings['acceptedTerms']) {
    final int version => version,
    _ => 0,
  };
  String get ignoredUpdate => switch (_settings['ignoredUpdate']) {
    final String version => version,
    _ => '',
  };

  String get incognitoBrowse {
    if (locked) return 'off';
    final value = _userSettings['incognitoBrowse'];
    return value is String && incognitoBrowseModes.containsKey(value)
        ? value
        : 'off';
  }

  bool isIncognito(String source) => switch (incognitoBrowse) {
    'all' => true,
    'adult' => SourceSite.isAdult(source),
    _ => false,
  };

  String get source {
    if (locked) return '';
    final transient = _incognitoSource;
    if (transient != null && allowsSource(transient)) return transient;
    final value = _userSettings['source'];
    final saved = value is String && allowsSource(value) ? value : null;
    if (saved != null &&
        !(incognitoBrowse == 'adult' && SourceSite.isAdult(saved))) {
      return saved;
    }
    if (incognitoBrowse == 'adult') {
      final safe = sources.where((site) => !site.adult).firstOrNull?.id;
      if (safe != null) return safe;
    }
    return sources.firstOrNull?.id ?? '';
  }

  DownloadPreferences get downloadPreferences {
    if (locked) return const DownloadPreferences();
    if (_cachedDownload case final cached?) return cached;
    try {
      return _cachedDownload = DownloadPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['downloadPreferences'] as Map),
      );
    } catch (_) {
      return _cachedDownload = const DownloadPreferences();
    }
  }

  PlaybackPreferences get playbackPreferences {
    if (locked) return const PlaybackPreferences();
    if (_cachedPlayback case final cached?) return cached;
    try {
      return _cachedPlayback = PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['playback'] as Map),
      );
    } catch (_) {
      return _cachedPlayback = const PlaybackPreferences();
    }
  }

  List<String> get recentSearches {
    if (locked) return const [];
    return _list(
      _userSettings['recentSearches'],
    ).whereType<String>().take(_maxRecentSearches).toList();
  }

  Future<void> _saveSettings(Map<String, Object?> settings) async {
    await _write(_settingsFile, settings);
    _settings = settings;
    SourceSite.arrange(sourceOrder);
    _notify();
  }

  Future<void> _setting(String key, Object value) =>
      _queue(() => _saveSettings({..._settings, key: value}));

  Future<void> _userSetting(String key, Object value) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, key: value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> rememberSearch(String text, {String source = ''}) {
    final query = text.trim();
    if (query.isEmpty || query.runes.length > _maxSearchRunes) {
      return Future.value();
    }
    final epoch = _epoch;
    return _queue(() async {
      final incognito = source.isNotEmpty
          ? isIncognito(source)
          : incognitoBrowse == 'all';
      if (locked || incognito || epoch != _epoch) return;
      final key = _recentSearchKey(query);
      final entries = [
        query,
        ...recentSearches.where((entry) => _recentSearchKey(entry) != key),
      ].take(_maxRecentSearches).toList();
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _notify();
    });
  }

  Future<void> clearRecentSearches() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'recentSearches': const <String>[]};
      await _write(_userFile(_current, 'settings'), settings);
      _notify();
    });
  }

  Future<void> forgetSearch(String query) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final current = recentSearches;
      final entries = [
        for (final entry in current)
          if (entry != query) entry,
      ];
      if (entries.length == current.length) return;
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _notify();
    });
  }

  Future<void> setForceLogin(bool value) => _queue(() async {
    _requireAdmin();
    await _saveUsers(_profiles, _current, value);
    _forceLogin = value;
    _notify();
  });

  Future<void> setSource(String value) {
    if (!allowsSource(value)) {
      return Future.error(StateError(tr('当前用户没有此站源权限')));
    }
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      if (!allowsSource(value)) throw StateError(tr('当前用户没有此站源权限'));
      if (isIncognito(value)) {
        _incognitoSource = value;
        _notify();
        return;
      }
      final settings = {..._userSettings, 'source': value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource = null;
      if (!SourceSite.isAdult(value)) _lastNonAdultSource = value;
      _notify();
    });
  }

  Future<void> setIncognitoBrowse(String value) {
    if (!incognitoBrowseModes.containsKey(value)) return Future.value();
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'incognitoBrowse': value};
      var nextTransient = _incognitoSource;
      if (value == 'adult') {
        final saved = _userSettings['source'];
        if (saved is String && SourceSite.isAdult(saved)) {
          final fallback =
              _lastNonAdultSource != null &&
                  allowsSource(_lastNonAdultSource!) &&
                  !SourceSite.isAdult(_lastNonAdultSource!)
              ? _lastNonAdultSource
              : sources.where((site) => !site.adult).firstOrNull?.id;
          if (fallback != null) {
            settings['source'] = fallback;
            if (nextTransient == null && allowsSource(saved)) {
              nextTransient = saved;
            }
          }
        }
      }
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource =
          nextTransient != null &&
              allowsSource(nextTransient) &&
              isIncognito(nextTransient)
          ? nextTransient
          : null;
      _notify();
    });
  }

  Future<void> setDisplayMode(String value) => _displayModes.contains(value)
      ? _setting('displayMode', value)
      : Future.value();
  Future<void> setThemeMode(String value) => _themeModes.contains(value)
      ? _setting('themeMode', value)
      : Future.value();
  Future<void> setLanguage(String value) =>
      _languages.contains(value) ? _setting('language', value) : Future.value();
  Future<void> setFollowSystemColor(bool value) =>
      _setting('followSystemColor', value);
  Future<void> setThemeColor(ThemeColor value) =>
      _setting('themeColor', value.name);
  Future<void> setSideBarExpanded(bool value) => _queue(() async {
    await preferences.setBool('sideBarExpanded', value);
    _notify();
  });
  Future<void> setSideBarHidden(bool value) => _queue(() async {
    await preferences.setBool('sideBarHidden', value);
    _notify();
  });
  Future<void> setColdStartSpeedTest(bool value) => _queue(() async {
    await preferences.setBool('coldStartSpeedTest', value);
    _notify();
  });
  Future<void> setPlayerWide(bool value) => _queue(() async {
    await preferences.setBool('playerWide', value);
    _notify();
  });
  Future<void> setPlayerVolume(double value) =>
      _queue(() => preferences.setDouble('playerVolume', value));
  Future<void> setMiniWindow(
    ({double left, double top, double extent}) value,
  ) => _queue(
    () => preferences.setString(
      'miniWindow',
      '${value.left},${value.top},${value.extent}',
    ),
  );
  Future<void> setTelevisionKeyboard(bool value) =>
      _setting('televisionKeyboard', value);
  Future<void> setHistoryTab(bool value) => _setting('historyTab', value);
  Future<void> setExploreBanner(bool value) => _setting('exploreBanner', value);
  Future<void> setV3Ui(bool value) => _setting('v3Ui', value);
  Future<void> setPureBlack(bool value) => _setting('pureBlack', value);
  Future<void> setTranslateContent(bool value) =>
      _setting('translateContent', value);
  Future<void> setBlurCoversButton(bool value) =>
      _setting('blurCoversButton', value);
  Future<void> setBlurCoversLaunch(String value) =>
      coverBlurLaunchModes.containsKey(value)
      ? _setting('blurCoversLaunch', value)
      : Future.value();
  Future<void> setBlurAllCovers(bool value) => _setting('blurAllCovers', value);
  Future<void> setCheckUpdates(bool value) => _setting('checkUpdates', value);
  Future<void> setAutoExport(bool value) =>
      _setting('exportAfterDownload', value);
  Future<void> setDeleteAfterAutoExport(bool value) =>
      _setting('deleteAfterAutoExport', value);
  Future<void> setDeleteAfterManualExport(bool value) =>
      _setting('deleteAfterManualExport', value);
  Future<void> setShareUsage(bool value) => _setting('shareUsage', value);
  Future<void> setCrashReports(bool value) => _setting('crashReports', value);
  Future<void> setFollowNotifications(bool value) =>
      _setting('followNotifications', value);
  Future<void> setHongguoAutoUpdate(bool value) =>
      _setting('hongguoAutoUpdate', value);
  Future<void> setModuleAutoUpdate(bool value) =>
      _setting('moduleAutoUpdate', value);
  Future<void> setTmdbApiKey(String value) =>
      _userSetting('tmdbApiKey', value.trim());
  Future<void> setAcceptedTerms(int version) =>
      _setting('acceptedTerms', version);
  Future<void> setIgnoredUpdate(String version) =>
      _setting('ignoredUpdate', version);
  Future<void> setPlaybackPreferences(PlaybackPreferences value) {
    PlaybackPreferences.fromJson(value.toJson());
    return _userSetting('playback', value.toJson());
  }

  Future<void> setDownloadPreferences(DownloadPreferences value) {
    DownloadPreferences.fromJson(value.toJson());
    return _userSetting('downloadPreferences', value.toJson());
  }

  /// 重置播放设置：只清当前用户的播放/弹幕/手势偏好与播放器窗口状态，
  /// 历史、收藏、追剧、接口、模块都不动。
  Future<void> resetPlaybackSettings() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings}..remove('playback');
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _cachedPlayback = null;
      for (final key in ['playerWide', 'playerVolume', 'miniWindow']) {
        await preferences.remove(key);
      }
      _notify();
    });
  }

  /// 重置全部设置：偏好恢复默认（外观/播放/弹幕/下载/通知/更新等）。
  /// 保留：历史、收藏、追剧、搜索记录、当前站源与站源开关/顺序、
  /// 影视接口地址与导入历史、已安装模块、TMDB key、用户与权限、
  /// 已接受条款。代理/下载并发等资源设置由调用方另行恢复默认。
  Future<void> resetAllSettings() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      const keepGlobal = {
        'acceptedTerms',
        'sourceOrder',
        'sourceSwitches',
      };
      final global = {
        for (final entry in _settings.entries)
          if (keepGlobal.contains(entry.key)) entry.key: entry.value,
      };
      // incognitoBrowse 是隐私开关：重置后悄悄关掉会让后续浏览被记录，保留。
      const keepUser = {
        'source',
        'recentSearches',
        'tmdbApiKey',
        'incognitoBrowse',
      };
      final user = {
        for (final entry in _userSettings.entries)
          if (keepUser.contains(entry.key)) entry.key: entry.value,
      };
      await _write(_userFile(_current, 'settings'), user);
      _userSettings = user;
      _cachedPlayback = null;
      _cachedDownload = null;
      _incognitoSource = null;
      for (final key in [
        'sideBarExpanded',
        'playerWide',
        'playerVolume',
        'miniWindow',
        'windowOnTop',
        'miniWindowOnTop',
        'moduleIndexUrl',
        'moduleCustomIndexRepos',
        'showLoginModules',
        'bossKey',
        'bossKeyEnabled',
      ]) {
        await preferences.remove(key);
      }
      await _saveSettings(global);
    });
  }

  Future<void> _saveFavorites(
    Map<String, Drama> favorites,
    Map<String, FollowState> states,
  ) async {
    await _write(_userFile(_current, 'favorites'), {
      'favorites': [for (final drama in favorites.values) drama.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
    });
    _favorites = favorites;
    _followStates = states;
    _cachedFavorites = null;
    _libraryRevision++;
  }

  Future<void> _saveHistory(
    Iterable<WatchEntry> entries, {
    bool flush = true,
  }) async {
    final rows = entries.toList();
    await _write(_userFile(_current, 'history'), [
      for (final entry in rows) entry.toJson(),
    ], flush: flush);
    _history
      ..clear()
      ..addEntries(rows.map((entry) => MapEntry(entry.drama.id, entry)));
    _cachedHistory = null;
    _libraryRevision++;
  }

  Future<void> toggleFavorite(Drama drama) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(drama.source) || epoch != _epoch) return;
      // 无痕站源不新增收藏（与 saveWatch/rememberSearch 一致）；
      // 取消已有收藏仍允许。
      if (!_favorites.containsKey(drama.id) && isIncognito(drama.source)) {
        return;
      }
      final entries = Map.of(_favorites);
      final states = Map.of(_followStates);
      if (entries.containsKey(drama.id)) {
        entries.remove(drama.id);
        states.remove(drama.id);
      } else {
        if (entries.length >= 20000) throw StateError(tr('追剧数量已达上限，请先整理追剧'));
        entries[drama.id] = drama;
        states[drama.id] = FollowState.initial(drama);
        for (final entry in states.entries.toList()) {
          if (entry.key == drama.id) continue;
          final pruned = entry.value.removeSeriesSeason(drama.id);
          if (!identical(pruned, entry.value)) states[entry.key] = pruned;
        }
      }
      await _saveFavorites(entries, states);
      _notify();
    });
  }

  Future<Set<String>> profilesFollowing(String dramaId) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final followed = <String>{};
    for (final profile in _profiles) {
      if (profile.admin) continue;
      for (final row in _rows((await _readFavorites(profile.id)).favorites)) {
        try {
          if (Drama.fromJson(row).id == dramaId) {
            followed.add(profile.id);
            break;
          }
        } catch (_) {}
      }
    }
    return followed;
  }

  Future<void> setFavoriteForProfile(
    String profileId,
    Drama drama, {
    required bool following,
  }) => _queue(() async {
    _requireAdmin();
    final target = _profiles
        .where((profile) => !profile.admin && profile.id == profileId)
        .firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (following &&
        (!SourceSite.isAvailable(drama.source) ||
            !sourceEnabled(drama.source) ||
            !target.allows(drama.source))) {
      throw StateError(tr('该用户未开放此站源'));
    }
    final collection = await _readFavorites(target.id);
    final entries = <String, Drama>{};
    for (final row in _rows(collection.favorites)) {
      try {
        final item = Drama.fromJson(row);
        entries[item.id] = item;
      } catch (_) {}
    }
    final rawStates = collection.states;
    final states = <String, FollowState>{};
    for (final item in entries.values) {
      try {
        states[item.id] = FollowState.fromJson(
          Map<String, dynamic>.from(rawStates[item.id] as Map),
        );
      } catch (_) {
        states[item.id] = FollowState.initial(item);
      }
    }
    if (following) {
      if (!entries.containsKey(drama.id) && entries.length >= 20000) {
        throw StateError(tr('追剧数量已达上限，请先整理追剧'));
      }
      entries[drama.id] = drama;
      states.putIfAbsent(drama.id, () => FollowState.initial(drama));
      for (final entry in states.entries.toList()) {
        if (entry.key == drama.id) continue;
        final pruned = entry.value.removeSeriesSeason(drama.id);
        if (!identical(pruned, entry.value)) states[entry.key] = pruned;
      }
    } else {
      entries.remove(drama.id);
      states.remove(drama.id);
    }
    await _write(_userFile(target.id, 'favorites'), {
      'favorites': [for (final item in entries.values) item.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
    });
  });

  Future<void> removeFavorites(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_favorites[id] case final drama? when allowsSource(drama.source))
            id,
      };
      if (removed.isEmpty) return;
      await _saveFavorites(
        Map.of(_favorites)..removeWhere((id, _) => removed.contains(id)),
        Map.of(_followStates)..removeWhere((id, _) => removed.contains(id)),
      );
      _notify();
    });
  }

  Future<void> markUpdatesRead(String id) => markUpdatesReadBatch([id]);

  Future<void> markUpdatesReadBatch(Iterable<String> ids) {
    final epoch = _epoch;
    final targets = ids.toSet();
    return _queue(() async {
      if (locked || epoch != _epoch || targets.isEmpty) return;
      final states = Map.of(_followStates);
      var changed = false;
      for (final id in targets) {
        if (!isFavorite(id)) continue;
        final favorite = _favorites[id];
        final current = states[id];
        if (favorite == null ||
            current == null ||
            isIncognito(favorite.source)) {
          continue;
        }
        final marked = current.markRead();
        if (!_sameFollowState(marked, current)) {
          states[id] = marked;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
    });
  }

  Future<void> observeFollowSeasons(
    String id,
    List<DramaSeason> seasons, {
    bool? baseline,
  }) => observeFollowSeasonsBatch({id: seasons}, baseline: baseline);

  Future<void> observeFollowSeasonsBatch(
    Map<String, List<DramaSeason>> batches, {
    bool? baseline,
  }) {
    final epoch = _epoch;
    final copied = Map<String, List<DramaSeason>>.of(batches);
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final expanded = Map<String, List<DramaSeason>>.of(copied);
      for (final list in copied.values) {
        if (list.length < 2) continue;
        for (final season in list) {
          final id = season.drama.id;
          if (_favorites.containsKey(id) && !expanded.containsKey(id)) {
            expanded[id] = list;
          }
        }
      }
      final states = Map.of(_followStates);
      final favoriteIds = _favorites.keys.toSet();
      final watchedIds = _history.keys.toSet();
      var changed = false;
      for (final entry in expanded.entries) {
        final favorite = _favorites[entry.key];
        final current = states[entry.key];
        if (favorite == null ||
            current == null ||
            !allowsSource(favorite.source) ||
            isIncognito(favorite.source)) {
          continue;
        }
        final updated = current.observeSeasons(
          anchorId: entry.key,
          seasons: entry.value,
          favoriteIds: favoriteIds,
          watchedIds: watchedIds,
          baseline: baseline,
        );
        if (!identical(updated, current)) {
          states[entry.key] = updated;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
    });
  }

  Future<void> saveWatch(WatchEntry watchEntry, {bool quiet = false}) {
    var entry = watchEntry;
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(entry.drama.source) ||
          isIncognito(entry.drama.source) ||
          epoch != _epoch) {
        return;
      }
      final id = entry.drama.id;
      final latest = _history.values.firstOrNull;
      final previousEntry = _history[id];
      final previous = previousEntry?.drama;
      final current = previous == null
          ? entry
          : WatchEntry(
              drama: previous.merge(entry.drama),
              episode: entry.episode,
              position: entry.position,
              duration: entry.duration,
              updatedAt: entry.updatedAt,
            );
      final sorted = [
        for (final other in _history.values)
          if (other.drama.id != id) other,
        current,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      await _saveHistory(sorted.take(300), flush: !quiet);
      // 观看统计每日日志：只记刚刚真实推进的播放（旧时间戳的
      // 补记也不计，避免日历被污染）。
      final delta = WatchLog.deltaSeconds(previousEntry, current);
      if (delta > 0 &&
          DateTime.now().difference(current.updatedAt).abs() <
              const Duration(minutes: 10)) {
        await WatchLog(preferences, profileId: _current).add(delta);
      }
      var changed =
          !quiet ||
          latest == null ||
          latest.drama.id != id ||
          latest.episode != current.episode ||
          !_sameDrama(latest.drama, current.drama);
      var favorites = _favorites;
      var states = _followStates;
      if (states[id] case final following?) {
        final state = following.observe(current.drama);
        if (!_sameFollowState(state, following)) {
          states = Map.of(states)..[id] = state;
        }
        final favorite = _favorites[id]!;
        final merged = favorite.merge(current.drama);
        if (!_sameDrama(merged, favorite)) {
          favorites = Map.of(_favorites)..[id] = merged;
        }
      }
      for (final item in states.entries.toList()) {
        if (item.key == id) continue;
        final marked = item.value.markSeriesSeasonRead(id);
        if (!identical(marked, item.value)) {
          if (identical(states, _followStates)) states = Map.of(states);
          states[item.key] = marked;
        }
      }
      if (!identical(states, _followStates) ||
          !identical(favorites, _favorites)) {
        await _saveFavorites(favorites, states);
        changed = true;
      }
      if (changed) _notify();
    });
  }

  Future<void> clearHistory() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      await _saveHistory(const []);
      _notify();
    });
  }

  Future<void> removeHistory(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_history[id] case final entry?
              when allowsSource(entry.drama.source))
            id,
      };
      if (removed.isEmpty) return;
      await _saveHistory(
        _history.values.where((entry) => !removed.contains(entry.drama.id)),
      );
      _notify();
    });
  }

  Future<void> refreshDrama(Drama drama) => refreshDramas([drama]);

  Future<void> refreshDramas(Iterable<Drama> dramas) {
    final epoch = _epoch;
    final updates = dramas.toList();
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      Map<String, Drama>? favorites;
      Map<String, WatchEntry>? history;
      Map<String, FollowState>? states;
      for (final drama in updates) {
        if (!allowsSource(drama.source) || isIncognito(drama.source)) continue;
        if ((favorites?[drama.id] ?? _favorites[drama.id])
            case final favorite?) {
          final merged = favorite.merge(drama);
          if (!_sameDrama(merged, favorite)) {
            (favorites ??= Map.of(_favorites))[drama.id] = merged;
          }
          final previousState = states?[drama.id] ?? _followStates[drama.id]!;
          final nextState = previousState.observe(merged);
          if (!_sameFollowState(nextState, previousState)) {
            (states ??= Map.of(_followStates))[drama.id] = nextState;
          }
        }
        if ((history?[drama.id] ?? _history[drama.id]) case final watched?) {
          final merged = watched.drama.merge(drama);
          if (!_sameDrama(merged, watched.drama)) {
            (history ??= Map.of(_history))[drama.id] = WatchEntry(
              drama: merged,
              episode: watched.episode,
              position: watched.position,
              duration: watched.duration,
              updatedAt: watched.updatedAt,
            );
          }
        }
      }
      if (favorites == null && history == null && states == null) return;
      if (favorites != null || states != null) {
        await _saveFavorites(favorites ?? _favorites, states ?? _followStates);
      }
      if (history != null) await _saveHistory(history.values);
      _notify();
    });
  }

  void _requireAdmin() {
    if (locked || !profile.admin) throw StateError(tr('仅管理员可以修改此设置'));
  }

  Future<void> _checkPin(LocalProfile target, String pin) async {
    if (DateTime.now().isBefore(_retryAfter)) {
      throw StateError(tr('密码输入过于频繁，请稍后再试'));
    }
    if (!await checkProfilePin(target, pin)) {
      _failures++;
      if (_failures >= 3) {
        _retryAfter = DateTime.now().add(
          Duration(seconds: (_failures * 2).clamp(0, 30)),
        );
      }
      throw StateError(tr('密码不正确'));
    }
    _failures = 0;
  }

  Future<void> _saveUsers(
    List<LocalProfile> profiles,
    String active,
    bool? forceLogin,
  ) => _write(_usersFile, {
    'profiles': [for (final profile in profiles) profile.toJson()],
    'active': active,
    'forceLogin': ?forceLogin,
  });

  Future<void> switchProfile(String id, {String pin = ''}) => _queue(() async {
    if (_configurationError != null) throw StateError(_configurationError!);
    final target = _profiles.firstWhere((profile) => profile.id == id);
    await _checkPin(target, pin);
    await _saveUsers(_profiles, id, _forceLogin);
    _current = id;
    _locked = false;
    try {
      await _loadUser();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _epoch++;
    _notify();
  });
  void lock() {
    if (!profile.protected) return;
    _locked = true;
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _notify();
  }

  Future<void> saveProfile({
    String? id,
    required String name,
    required List<String> sources,
    required bool download,
    bool browse = true,
    String? pin,
    String? avatar,
  }) => _queue(() async {
    _requireAdmin();
    final old = _profiles.where((profile) => profile.id == id).firstOrNull;
    final targetId = old?.id ?? randomProfileToken();
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.length > 40) {
      throw StateError(tr('用户名需要 1 至 40 个字符'));
    }
    if (sources.any((source) => !validSourceId(source))) {
      throw StateError(tr('站源无效'));
    }
    if (old == null && _profiles.length >= 20) {
      throw StateError(tr('最多支持 20 个本地用户'));
    }
    var salt = old?.salt ?? '', hash = old?.pinHash ?? '';
    if (pin != null) {
      if (pin.isEmpty) {
        salt = '';
        hash = '';
      } else {
        if (pin.length < 6 || pin.length > 128) {
          throw StateError(tr('密码需要 6 至 128 个字符'));
        }
        salt = randomProfileToken();
        hash = await _pinHasher(pin, salt);
      }
    }
    _requireAdmin();
    // 管理员身份以现有记录为准：备份恢复的管理员 id 未必是
    // 'default'，按 id 推断会把唯一管理员降级、下次启动锁死。
    final isAdmin = old?.admin ?? targetId == 'default';
    final updated = LocalProfile(
      id: targetId,
      name: cleanName,
      admin: isAdmin,
      sources: sources.toSet().toList(),
      download: download,
      browse: isAdmin ? true : browse,
      salt: salt,
      pinHash: hash,
      avatar: avatar ?? old?.avatar ?? '',
    );
    final profiles =
        [
          for (final profile in _profiles)
            if (profile.id != targetId) profile,
          updated,
        ]..sort(
          (a, b) => a.admin
              ? -1
              : b.admin
              ? 1
              : a.name.compareTo(b.name),
        );
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    _notify();
  });
  Future<void> deleteProfile(String id) => _queue(() async {
    _requireAdmin();
    final target = _profiles.where((profile) => profile.id == id).firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (target.admin) throw StateError(tr('不能删除管理员'));
    if (id == _current) throw StateError(tr('不能删除当前用户'));
    final profiles = _profiles.where((profile) => profile.id != id).toList();
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    await files.remove('users/$id').catchError((Object _) {});
    _notify();
  });

  Future<String> exportBackup({Iterable<String> modules = const []}) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final libraries = <String, Object?>{};
    for (final profile in _profiles) {
      Future<Object?> read(String name) =>
          _readFile(_userFile(profile.id, name));
      final settings = _map(await read('settings'));
      final collection = await _readFavorites(profile.id);
      final favorites = collection.favorites;
      final ids = {
        for (final row in favorites)
          if (row is Map) row['id'],
      };
      libraries[profile.id] = {
        'history': _list(await read('history')),
        'favorites': favorites,
        'followStates': collection.states
          ..removeWhere((id, _) => !ids.contains(id)),
        'source': settings['source'] is String ? settings['source'] : '',
        if (settings['incognitoBrowse'] case final String mode
            when incognitoBrowseModes.containsKey(mode))
          'incognitoBrowse': mode,
        'playback': _map(settings['playback']),
        'downloadPreferences': _map(settings['downloadPreferences']),
        'recentSearches': _list(settings['recentSearches']),
      };
    }
    final content = jsonEncode({
      'schema': 1,
      'app': 'zhenguojian',
      'profiles': _profiles.map((profile) => profile.toJson()).toList(),
      for (final key in _backupFlagDefaults.keys) key: _backupFlag(key),
      'displayMode': displayMode,
      'themeMode': themeMode,
      'language': language,
      'themeColor': themeColor.name,
      'blurCoversLaunch': blurCoversLaunch,
      'forceLogin': forceLogin,
      'sourceSwitches': _map(_settings['sourceSwitches']),
      'sourceOrder': sourceOrder,
      'modules': modules.where(validSourceId).toSet().toList(),
      'libraries': libraries,
    });
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw StateError(tr('备份超过 8 MiB 保存上限，请先整理记录；尚未写出备份文件'));
    }
    validateBackup(content);
    return content;
  }

  Map<String, dynamic> validateBackup(String content) {
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw FormatException(tr('备份文件过大'));
    }
    final data = jsonDecode(content) as Map<String, dynamic>;
    if (data['schema'] != 1 || data['app'] != 'zhenguojian') {
      throw FormatException(tr('不支持的备份格式'));
    }
    final profiles = _readProfiles(data['profiles']);
    if (data.containsKey('themeMode') &&
        !_themeModes.contains(data['themeMode'])) {
      throw FormatException(tr('备份主题设置无效'));
    }
    if (data.containsKey('language') &&
        !_languages.contains(data['language'])) {
      throw FormatException(tr('备份语言设置无效'));
    }
    if (data.containsKey('followSystemColor') &&
            data['followSystemColor'] is! bool ||
        data.containsKey('themeColor') &&
            ThemeColor.byName(data['themeColor']) == null) {
      throw FormatException(tr('备份主题色设置无效'));
    }
    if (data.containsKey('blurCoversLaunch') &&
        !coverBlurLaunchModes.containsKey(data['blurCoversLaunch'])) {
      throw FormatException(tr('备份封面模糊设置无效'));
    }
    if (data.containsKey('forceLogin') && data['forceLogin'] is! bool) {
      throw FormatException(tr('备份登录设置无效'));
    }
    if ({
      ..._backupFlagDefaults.keys,
      'blurCoversOnLaunch',
    }.any((key) => data.containsKey(key) && data[key] is! bool)) {
      throw FormatException(tr('备份设置无效'));
    }
    // 上限与 setSourceOrder 的 1000 对齐：主流接口 100+ 站时，
    // 100 的旧上限会让导出备份在自校验时直接失败。
    if (data['sourceSwitches'] case final Object switches) {
      if (switches is! Map ||
          switches.length > 1000 ||
          switches.entries.any(
            (entry) =>
                entry.key is! String ||
                !validSourceId(entry.key as String) ||
                entry.value is! bool,
          )) {
        throw FormatException(tr('备份站源设置无效'));
      }
    }
    if (data['sourceOrder'] case final Object order) {
      if (order is! List ||
          order.length > 1000 ||
          order.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份站源顺序无效'));
      }
    }
    if (data['modules'] case final Object modules) {
      if (modules is! List ||
          modules.length > 100 ||
          modules.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份模块列表无效'));
      }
    }
    final libraries = data['libraries'] as Map;
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      final history = library['history'] as List,
          favorites = library['favorites'] as List;
      if (history.length > 300 || favorites.length > 20000) {
        throw FormatException(tr('备份记录过多'));
      }
      for (final row in history) {
        WatchEntry.fromJson(Map<String, dynamic>.from(row as Map));
      }
      for (final row in favorites) {
        Drama.fromJson(Map<String, dynamic>.from(row as Map));
      }
      final states = library['followStates'] as Map? ?? {};
      final favoriteIds = favorites.map((row) => (row as Map)['id']).toSet();
      if (states.length > 20000 ||
          states.keys.any((id) => id is! String || !favoriteIds.contains(id))) {
        throw FormatException(tr('备份追剧状态无效'));
      }
      for (final row in states.values) {
        FollowState.fromJson(Map<String, dynamic>.from(row as Map));
      }
      if (library['source'] is! String) {
        throw FormatException(tr('备份设置无效'));
      }
      if (library.containsKey('incognitoBrowse') &&
          !incognitoBrowseModes.containsKey(library['incognitoBrowse'])) {
        throw FormatException(tr('备份无痕浏览设置无效'));
      }
      PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(library['playback'] as Map? ?? {}),
      );
      DownloadPreferences.fromJson(
        Map<String, dynamic>.from(library['downloadPreferences'] as Map? ?? {}),
      );
      final searches = library['recentSearches'] as List? ?? [];
      if (searches.length > _maxRecentSearches ||
          searches.any(
            (value) =>
                value is! String || value.runes.length > _maxSearchRunes,
          )) {
        throw FormatException(tr('备份搜索记录无效'));
      }
    }
    return data;
  }

  Future<void> _installBackup(Map<String, dynamic> data) async {
    final profiles = _readProfiles(data['profiles']);
    final libraries = data['libraries'] as Map;
    final contents = <String, Object?>{
      _settingsFile: {
        ..._settings,
        'displayMode': _displayModes.contains(data['displayMode'])
            ? data['displayMode']
            : 'auto',
        if (data['themeMode'] case final String mode) 'themeMode': mode,
        if (data['language'] case final String language) 'language': language,
        if (ThemeColor.byName(data['themeColor']) case final color?)
          'themeColor': color.name,
        for (final key in _backupFlagDefaults.keys)
          if (data[key] case final bool value) key: value,
        if (data['sourceSwitches'] case final Map switches)
          'sourceSwitches': switches,
        if (data['sourceOrder'] case final List order) 'sourceOrder': order,
        if (data['blurCoversLaunch'] case final String mode)
          'blurCoversLaunch': mode
        else if (data['blurCoversOnLaunch'] case final bool launch)
          'blurCoversLaunch': launch ? 'all' : 'off',
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': profiles.firstWhere((profile) => profile.admin).id,
        if (data['forceLogin'] case final bool force) 'forceLogin': force,
      },
    };
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      contents.addAll({
        _userFile(profile.id, 'history'): library['history'],
        _userFile(profile.id, 'favorites'): {
          'favorites': library['favorites'],
          'followStates': library['followStates'] ?? {},
        },
        _userFile(profile.id, 'followChecks'): const {},
        _userFile(profile.id, 'settings'): {
          'source': library['source'],
          if (library['incognitoBrowse'] case final String mode
              when incognitoBrowseModes.containsKey(mode))
            'incognitoBrowse': mode,
          'playback': library['playback'] ?? {},
          'downloadPreferences': library['downloadPreferences'] ?? {},
          'recentSearches': library['recentSearches'] ?? [],
        },
      });
    }
    try {
      await files.replaceAll(contents);
    } catch (error) {
      DiaryService.add('[存储] 恢复备份落盘失败：$error');
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
    await _removeLegacy();
    await _initialize();
    _restoredModules = [
      if (data['modules'] case final List modules) ...modules.cast<String>(),
    ];
    _epoch++;
    _notify();
  }

  Future<void> importBackup(String content) => _queue(() async {
    _requireAdmin();
    await _installBackup(validateBackup(content));
  });

  Future<LocalProfile?> _originalAdmin() async {
    Object? records;
    try {
      final users = await files.read(_usersFile);
      if (users is Map) records = users['profiles'];
    } catch (error) {
      DiaryService.addThrottled(
        'original-admin-read',
        '[存储] 读取原管理员配置失败，改走旧存储兜底：$error',
      );
    }
    if (records == null) {
      try {
        final raw = preferences.getString(LocalSnapshot.storageKey);
        final values = raw == null
            ? null
            : (jsonDecode(raw) as Map)['values'] as Map;
        records = jsonDecode(
          (values?['profiles'] as String?) ??
              preferences.getString('profiles') ??
              '[]',
        );
      } catch (error) {
        DiaryService.addThrottled(
          'original-admin-legacy',
          '[存储] 旧存储里的原管理员配置无法解析：$error',
        );
      }
    }
    for (final row in _list(records)) {
      if (row is Map && row['admin'] == true) {
        try {
          return LocalProfile.fromJson(Map<String, dynamic>.from(row));
        } catch (error) {
          DiaryService.addThrottled(
            'original-admin-profile',
            '[存储] 原管理员记录无法解析：$error',
          );
        }
      }
    }
    return null;
  }

  Future<void> recoverBackup(String content, {required String pin}) =>
      _queue(() async {
        if (_configurationError == null) throw StateError(tr('请从设置中恢复备份'));
        final data = validateBackup(content);
        final originalAdmin = await _originalAdmin();
        final backupAdmin = _readProfiles(
          data['profiles'],
        ).firstWhere((profile) => profile.admin);
        final verifier = originalAdmin?.protected == true
            ? originalAdmin!
            : backupAdmin;
        if (!verifier.protected) {
          throw StateError(tr('无法验证管理员身份，请使用包含管理员密码的备份恢复'));
        }
        await _checkPin(verifier, pin);
        await _installBackup(data);
      });

  Future<String> exportRecoveryData() async {
    if (_configurationError == null) throw StateError(tr('请从设置中导出备份'));
    return jsonEncode({
      'app': 'zhenguojian',
      'recovery': true,
      'values': {
        for (final key in preferences.getKeys())
          if (LocalSnapshot.legacy(key)) key: preferences.get(key),
      },
      'files': await files.dump(),
    });
  }

  Future<void> reload() => _queue(() async {
    final previousProfiles = _configurationError == null
        ? jsonEncode(_profiles)
        : null;
    final previousId = _current;
    final previousLocked = locked;
    await preferences.reload();
    await _initialize();
    if (_configurationError == null &&
        previousProfiles == jsonEncode(_profiles) &&
        previousId == _current) {
      _locked = previousLocked;
    } else {
      _epoch++;
    }
    _notify();
  });

  Future<void> _queue(Future<void> Function() action) {
    _writes = _writes
        .catchError((Object _) {})
        .then((_) => _erased ? null : action());
    return _writes;
  }

  @override
  void dispose() {
    _disposed = true;
    _appConfig.dispose();
    super.dispose();
  }
}
