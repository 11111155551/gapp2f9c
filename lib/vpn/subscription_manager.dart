/// 订阅代理管理与连接控制（Dart 侧状态中枢，单例 ChangeNotifier）。
///
/// 本地代理模式：核心只监听 127.0.0.1 本地端口（非系统 VPN、无授权弹窗），
/// 按模块勾选分流（见 proxy_routing.dart），退出 app 即失效。
///
/// - 多订阅：添加/删除/手动更新/自动更新间隔，subscription-userinfo
///   流量与到期；更新失败保留旧节点。
/// - 持久化：元数据走 shared_preferences，配置原文存文件
///   （getApplicationDocumentsDirectory()/vpn/ID.txt）。
/// - 拉取：dart:io HttpClient，clash.meta 类 UA 以拿到 YAML 格式，
///   超时与重定向由 HttpClient 处理（默认跟随重定向）。
/// - 延迟：只走原生 testDelay（经节点请求 generate_204），并发池限流，
///   可取消；核心未运行时不测（UI 提示先开启代理，见 [testDelays]）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models.dart';
import '../resource_settings.dart';
import 'proxy_routing.dart';
import 'subscription_parser.dart';
import 'vpn_channel.dart';

enum DelayStateKind { untested, testing, ok, timeout, failed }

class DelayState {
  const DelayState(
    this.kind, [
    this.ms = 0,
    this.error = '',
    this.pending = false,
  ]);
  final DelayStateKind kind;
  final int ms;

  /// 正在重测：保留上次结果展示（与 FlClash 一致，测速中不清空旧值，
  /// 否则整墙数字先消失再逐个跳回来，看起来一直在变）。
  final bool pending;

  /// 失败/超时时核心日志给出的原因（无则空），UI 点按失败卡片显示。
  final String error;
  static const untested = DelayState(DelayStateKind.untested);
  static const testing = DelayState(DelayStateKind.testing);
  static const timeout = DelayState(DelayStateKind.timeout);
  static const failed = DelayState(DelayStateKind.failed);
}

class Subscription {
  Subscription({
    required this.id,
    required this.name,
    required this.url,
    this.updatedAt,
    this.userInfo,
    this.nodeCount = 0,
    this.formatName = '',
    this.lastError = '',
  });

  final String id;
  String name;
  final String url;
  DateTime? updatedAt;
  SubscriptionUserInfo? userInfo;
  int nodeCount;
  String formatName;
  String lastError;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'updatedAt': updatedAt?.millisecondsSinceEpoch,
    'userInfo': userInfo?.toJson(),
    'nodeCount': nodeCount,
    'formatName': formatName,
    'lastError': lastError,
  };

  factory Subscription.fromJson(Map<String, Object?> json) => Subscription(
    id: json['id']! as String,
    name: json['name']?.toString() ?? '订阅',
    url: json['url']?.toString() ?? '',
    updatedAt: json['updatedAt'] is num
        ? DateTime.fromMillisecondsSinceEpoch(
            (json['updatedAt']! as num).toInt(),
          )
        : null,
    userInfo: json['userInfo'] is Map
        ? SubscriptionUserInfo.fromJson(
            (json['userInfo']! as Map).cast<String, Object?>(),
          )
        : null,
    nodeCount: (json['nodeCount'] as num?)?.toInt() ?? 0,
    formatName: json['formatName']?.toString() ?? '',
    lastError: json['lastError']?.toString() ?? '',
  );
}

class VpnController extends ChangeNotifier {
  VpnController._();
  static final instance = VpnController._();

  static const _prefix = 'vpn.';
  // 并发 12（2.2.4 的 32 打出 1000ms 尖峰；2.2.5 降到 8 后整批
  // 时长拉长、尾部节点更易撞上网络波动且超时变多，2.2.6 回到
  // 2.2.3 验证过的 12）：2.2.4 对齐 FlClash 的
  // 32 并发后，用户真机出现上一版没有的 1000ms 级延迟且整体仍
  // 高。我方核心同时承担 app 自身流量（封面/内容经同一节点），
  // 32 路探针同时与机场入口建连（VLESS+REALITY 多 RTT 握手）
  // 在移动网络上自相拥塞，尾部被打出 1000ms。低并发测得的是
  // 节点本身延迟，不是排队拥塞。超时保持 8000ms。
  static const delayConcurrency = 12;
  static const delayTimeoutMs = 8000;

  /// 批次测完后串行复测的异常阈值：超过此值的成功样本与失败/
  /// 超时样本，逐个串行（零并发拥塞）复测一次，复测成功取复测
  /// 值。单次拥塞尖峰（如 1000ms）不直接展示为节点延迟。
  static const delayRetestThresholdMs = 500;

  final _channel = VpnChannel.instance;

  bool _loaded = false;
  bool loading = false;
  String loadError = '';

  List<Subscription> subscriptions = [];
  String? activeSubscriptionId;
  ParsedSubscription? parsed;

  String mode = 'rule'; // rule / global / direct
  String selectedGroup = selectGroupName;
  String selectedNode = '';
  bool sortByDelay = false;

  /// 勾选走代理的条目 id（anime/manga/站源 id），默认动漫+漫画。
  Set<String> checkedModules = {'anime', 'manga'};

  /// 本地代理监听端口（核心运行时有效）。
  int get port => status.port;

  Future<ResourceSettings> Function()? _loadSettings;
  Future<ResourceSettings> Function(ResourceSettings)? _saveSettings;
  bool _intentionalStop = false;

  /// 期望状态（保活）：用户手动打开后为 true，直到手动关闭才 false。
  /// 退出界面/划掉任务/进程被杀/重启后据此自动恢复；手动关闭后
  /// 绝不自动重启。原生侧另有一份同义标记供保活服务/开机恢复用。
  bool desiredRunning = false;
  int _autoRestartAttempts = 0;

  /// 注入连接设置读写（main 里绑 repository），用于开启前备份、
  /// 关闭时恢复用户原有连接设置。
  void bindSettingsGateway({
    required Future<ResourceSettings> Function() load,
    required Future<ResourceSettings> Function(ResourceSettings) save,
  }) {
    _loadSettings = load;
    _saveSettings = save;
  }

  /// 自动更新间隔（小时），0=关闭。
  int autoUpdateHours = 24;

  VpnStatus status = const VpnStatus();

  /// 流量/状态局部刷新通道：核心每秒推送流量时只更新这里，
  /// 状态卡单独监听，避免整页（含节点网格）每秒重绘。
  final ValueNotifier<VpnStatus> trafficNotifier = ValueNotifier(
    const VpnStatus(),
  );

  /// null=未知，false=核心未就绪（MissingPluginException），true=可用。
  bool? coreReady;
  bool busy = false; // 开关/模式切换进行中
  String actionError = '';

  /// 延迟结果按「测速 URL + 叶子节点」存（与 FlClash delayMap 同构）：
  /// 同一节点在不同分组用不同 testUrl 测得的值互不覆盖。以前只按
  /// 节点名存，切分组测一次就把另一分组的值冲掉，数字来回变。
  final Map<String, DelayState> delays = {};
  final Set<String> _pendingDelayKeys = {};

  /// 测速批次开始时的结果快照：排序用它，整批测完才换新值，
  /// 避免测速中卡片实时重排跳动（FlClash delaysAtLastTestBatch 同理）。
  Map<String, DelayState> _sortDelays = {};
  bool testingDelays = false;
  int delayDone = 0;
  int delayTotal = 0;
  bool _cancelDelayTest = false;

  final Set<String> updatingIds = {};

  StreamSubscription<VpnStatus>? _statusSubscription;
  Timer? _autoUpdateTimer;

  Subscription? get activeSubscription {
    for (final sub in subscriptions) {
      if (sub.id == activeSubscriptionId) return sub;
    }
    return subscriptions.isEmpty ? null : subscriptions.first;
  }

  /// 核心启动后同步的节点/分组（含 proxy-providers 拉取的节点），
  /// 非空时以核心为准覆盖本地轻量解析（本地只能看到 YAML 里写死的
  /// proxies，provider 型订阅本地计数会远少于实际，如只显示 7 个）。
  List<ProxyNodeInfo>? _coreNodes;
  List<ProxyGroupInfo>? _coreGroups;

  List<ProxyNodeInfo> get nodes => _coreNodes ?? parsed?.nodes ?? const [];
  List<ProxyGroupInfo> get groups => _coreGroups ?? parsed?.groups ?? const [];

  /// 当前订阅节点是否主要来自 proxy-providers（本地计数不可信）。
  bool get nodesFromProviders =>
      _coreNodes == null && (parsed?.hasProxyProviders ?? false);
  bool get running => status.running;

  static String delayKey(String testUrl, String name) => '$testUrl\u0000$name';

  static bool _validTestUrl(String url) =>
      url.startsWith('http://') || url.startsWith('https://');

  /// 已知 generate_204 测速地址的 http 版升级为 https：http 版
  /// 响应带 `connection: close`（实测 www.gstatic.com），核心
  /// unified-delay 的同连接第二发 HEAD 必然失败，计时退回
  /// 「建连握手+首发」全程，数值系统性高 150-200ms（新加坡
  /// 节点 FlClash <200ms、我方 300-400ms 的嫌疑主因之一）。
  /// https 版支持 keep-alive，第二发成功只计单 RTT。只升级
  /// 已知支持 https 的测速主机，不动订阅自定义地址。
  static String normalizeTestUrl(String url) {
    const knownHttpHosts = {
      'www.gstatic.com',
      'cp.cloudflare.com',
      'connectivitycheck.gstatic.com',
    };
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'http') return url;
    if (!knownHttpHosts.contains(uri.host)) return url;
    return uri.replace(scheme: 'https').toString();
  }

  /// https 测速超时/失败时的 http 回退地址（双轨）：https 需经节点
  /// 额外 TLS 握手，弱节点/移动网络下 2.2.5 真机超时变多；FlClash
  /// 默认 testUrl 虽为 https，但分组自带 http 地址原样使用不升级。
  /// 我方保留 https 首测保 unified-delay 收敛，超时/失败再用同主机
  /// http 地址复测一次判活，超时数不高于 http 口径。仅已知
  /// generate_204 主机，自定义地址无回退返回空串。
  static String fallbackTestUrl(String url) {
    const knownHttpsHosts = {
      'www.gstatic.com',
      'cp.cloudflare.com',
      'connectivitycheck.gstatic.com',
    };
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return '';
    if (!knownHttpsHosts.contains(uri.host)) return '';
    return uri.replace(scheme: 'http').toString();
  }

  /// 把卡片名解析到真正要测的叶子节点与测速 URL（对齐 FlClash
  /// computeRealSelectedProxyState）：嵌套分组沿 group.now 逐级下钻，
  /// 测速 URL 取最内层分组自带 testUrl，无效时用外层 fallback，
  /// 再无则默认 gstatic。以前直接测分组名，核心按当时自动挑的
  /// 成员测，健康检查一换成员数值就变，且与叶子单独测的值互相覆盖。
  ({String name, String testUrl}) resolveDelayTarget(
    String name, {
    String fallbackTestUrl = '',
  }) {
    var current = name;
    var url = _validTestUrl(fallbackTestUrl)
        ? normalizeTestUrl(fallbackTestUrl)
        : '';
    final seen = <String>{};
    while (seen.add(current)) {
      ProxyGroupInfo? group;
      for (final g in groups) {
        if (g.name == current) {
          group = g;
          break;
        }
      }
      if (group == null || group.now.isEmpty || group.now == current) break;
      if (_validTestUrl(group.testUrl)) url = normalizeTestUrl(group.testUrl);
      current = group.now;
    }
    return (name: current, testUrl: url.isEmpty ? delayTestUrl : url);
  }

  DelayState _withPending(String key, DelayState state) {
    if (!_pendingDelayKeys.contains(key)) return state;
    if (state.kind == DelayStateKind.untested) return DelayState.testing;
    return DelayState(state.kind, state.ms, state.error, true);
  }

  /// 卡片延迟：解析到叶子后按 (testUrl, 叶子) 取值。
  DelayState delayOf(String name, {String fallbackTestUrl = ''}) {
    final target = resolveDelayTarget(name, fallbackTestUrl: fallbackTestUrl);
    final key = delayKey(target.testUrl, target.name);
    return _withPending(key, delays[key] ?? DelayState.untested);
  }

  /// 排序用延迟：测速中用批次开始快照，测完才更新顺序。
  DelayState delayForSort(String name, {String fallbackTestUrl = ''}) {
    final target = resolveDelayTarget(name, fallbackTestUrl: fallbackTestUrl);
    final key = delayKey(target.testUrl, target.name);
    final source = testingDelays ? _sortDelays : delays;
    return source[key] ?? DelayState.untested;
  }

  // -------------------------------------------------------------------------
  // 加载与持久化
  // -------------------------------------------------------------------------

  Future<void> ensureLoaded() async {
    if (_loaded || loading) return;
    loading = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      mode = prefs.getString('${_prefix}mode') ?? 'rule';
      selectedGroup =
          prefs.getString('${_prefix}selectedGroup') ?? selectGroupName;
      selectedNode = prefs.getString('${_prefix}selectedNode') ?? '';
      sortByDelay = prefs.getBool('${_prefix}sortByDelay') ?? false;
      desiredRunning = prefs.getBool('${_prefix}desiredRunning') ?? false;
      final rawChecked = prefs.getString('${_prefix}checkedModules');
      if (rawChecked != null) {
        final decoded = jsonDecode(rawChecked);
        if (decoded is List) {
          checkedModules = {for (final item in decoded) item.toString()};
        }
      }
      autoUpdateHours = prefs.getInt('${_prefix}autoUpdateHours') ?? 24;
      activeSubscriptionId = prefs.getString('${_prefix}activeId');
      final rawSubs = prefs.getString('${_prefix}subscriptions');
      if (rawSubs != null) {
        final decoded = jsonDecode(rawSubs);
        if (decoded is List) {
          subscriptions = [
            for (final item in decoded)
              if (item is Map)
                Subscription.fromJson(item.cast<String, Object?>()),
          ];
        }
      }
      await _loadActiveContent();
      _loaded = true;
      _listenStatus();
      await refreshStatus();
      unawaited(_autoRestore());
      _scheduleAutoUpdate();
      unawaited(_maybeAutoUpdate());
    } catch (e) {
      loadError = '订阅数据读取失败：$e';
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  Future<File> _contentFile(String id) async {
    final dir = await getApplicationDocumentsDirectory();
    final vpnDir = Directory(p.join(dir.path, 'vpn'));
    if (!await vpnDir.exists()) await vpnDir.create(recursive: true);
    return File(p.join(vpnDir.path, '$id.txt'));
  }

  Future<void> _loadActiveContent() async {
    parsed = null;
    _coreNodes = null;
    _coreGroups = null;
    final active = activeSubscription;
    if (active == null) return;
    activeSubscriptionId = active.id;
    try {
      final file = await _contentFile(active.id);
      if (await file.exists()) {
        parsed = await compute(parseSubscription, await file.readAsString());
      }
    } catch (_) {
      parsed = null;
    }
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '${_prefix}subscriptions',
      jsonEncode([for (final sub in subscriptions) sub.toJson()]),
    );
    if (activeSubscriptionId != null) {
      await prefs.setString('${_prefix}activeId', activeSubscriptionId!);
    }
    await prefs.setString('${_prefix}mode', mode);
    await prefs.setString('${_prefix}selectedGroup', selectedGroup);
    await prefs.setString('${_prefix}selectedNode', selectedNode);
    await prefs.setBool('${_prefix}sortByDelay', sortByDelay);
    await prefs.setBool('${_prefix}desiredRunning', desiredRunning);
    await prefs.setString(
      '${_prefix}checkedModules',
      jsonEncode(checkedModules.toList()),
    );
    await prefs.setInt('${_prefix}autoUpdateHours', autoUpdateHours);
  }

  // -------------------------------------------------------------------------
  // 订阅增删改与拉取
  // -------------------------------------------------------------------------

  /// 添加订阅并立即拉取。名称为空时从响应头/域名推导。
  Future<void> addSubscription(String url, {String name = ''}) async {
    final trimmedUrl = url.trim();
    final uri = Uri.tryParse(trimmedUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const FormatException('订阅链接无效');
    }
    final sub = Subscription(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      name: name.trim().isEmpty ? uri.host : name.trim(),
      url: trimmedUrl,
    );
    subscriptions = [...subscriptions, sub];
    activeSubscriptionId ??= sub.id;
    notifyListeners();
    await _persist();
    await updateSubscription(sub.id, renameFromHeader: name.trim().isEmpty);
    if (subscriptions.length == 1) {
      activeSubscriptionId = sub.id;
      await _loadActiveContent();
      await _persist();
      notifyListeners();
    }
  }

  Future<void> removeSubscription(String id) async {
    subscriptions = subscriptions.where((s) => s.id != id).toList();
    try {
      final file = await _contentFile(id);
      if (await file.exists()) await file.delete();
    } catch (_) {}
    if (activeSubscriptionId == id) {
      activeSubscriptionId = subscriptions.isEmpty
          ? null
          : subscriptions.first.id;
      await _loadActiveContent();
    }
    await _persist();
    notifyListeners();
  }

  Future<void> setActiveSubscription(String id) async {
    if (activeSubscriptionId == id) return;
    activeSubscriptionId = id;
    delays.clear();
    _pendingDelayKeys.clear();
    _sortDelays = {};
    await _loadActiveContent();
    await _persist();
    notifyListeners();
    // 正在运行时切换订阅：用新配置重启核心。
    if (running) await restartWithCurrentConfig();
  }

  Future<void> setAutoUpdateHours(int hours) async {
    autoUpdateHours = hours;
    await _persist();
    _scheduleAutoUpdate();
    notifyListeners();
  }

  void _scheduleAutoUpdate() {
    _autoUpdateTimer?.cancel();
    if (autoUpdateHours <= 0) return;
    // 每小时检查一次是否到期，避免长 Timer 漂移。
    _autoUpdateTimer = Timer.periodic(
      const Duration(hours: 1),
      (_) => unawaited(_maybeAutoUpdate()),
    );
  }

  Future<void> _maybeAutoUpdate() async {
    if (autoUpdateHours <= 0) return;
    // 自动更新只在前台跑（拉取本身强制直连、不走节点，但后台
    // 也不必耗电耗流量）；回前台的下一次检查会补上。
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    final now = DateTime.now();
    for (final sub in subscriptions) {
      final updated = sub.updatedAt;
      if (updated == null ||
          now.difference(updated).inHours >= autoUpdateHours) {
        await updateSubscription(sub.id);
      }
    }
  }

  /// 拉取并更新一个订阅。失败时保留旧节点，只记录 lastError。
  Future<bool> updateSubscription(
    String id, {
    bool renameFromHeader = false,
  }) async {
    Subscription? sub;
    for (final item in subscriptions) {
      if (item.id == id) sub = item;
    }
    if (sub == null || updatingIds.contains(id)) return false;
    updatingIds.add(id);
    notifyListeners();
    try {
      final fetched = await _fetch(sub.url);
      // 大订阅解析放 isolate，不阻塞主线程。
      final parsedNew = await compute(parseSubscription, fetched.content);
      if (!parsedNew.isUsable) {
        throw const FormatException('订阅内容里没有可用节点');
      }
      final file = await _contentFile(id);
      await file.writeAsString(fetched.content);
      sub
        ..updatedAt = DateTime.now()
        ..nodeCount = parsedNew.nodes.length
        ..formatName = switch (parsedNew.format) {
          SubscriptionFormat.clashYaml => 'Clash YAML',
          SubscriptionFormat.base64UriList => 'Base64',
          SubscriptionFormat.plainUriList => 'URI 列表',
        }
        ..lastError = '';
      if (fetched.userInfo != null) sub.userInfo = fetched.userInfo;
      if (renameFromHeader && fetched.name != null) sub.name = fetched.name!;
      if (activeSubscriptionId == id) {
        parsed = parsedNew;
        delays.clear();
        _pendingDelayKeys.clear();
        _sortDelays = {};
        if (running) await restartWithCurrentConfig();
      }
      await _persist();
      return true;
    } catch (e) {
      sub.lastError = _friendlyError(e);
      await _persist();
      return false;
    } finally {
      updatingIds.remove(id);
      notifyListeners();
    }
  }

  String _friendlyError(Object e) => switch (e) {
    FormatException f => f.message,
    SocketException _ => '网络连接失败',
    TimeoutException _ => '拉取超时',
    HttpException h => h.message,
    _ => '更新失败',
  };

  Future<({String content, SubscriptionUserInfo? userInfo, String? name})>
  _fetch(String url) async {
    // 订阅拉取默认直连（不经本地代理，避免节点失效时订阅也更新不了）。
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..userAgent = 'clash.meta/1.19.8'
      ..findProxy = (_) => 'DIRECT';
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 20));
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      // 部分面板按 UA 区分格式，clash.meta 类 UA 可拿到 YAML。
      request.headers.set(HttpHeaders.userAgentHeader, 'clash.meta/1.19.8');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException('服务器返回 ${response.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        bytes.addAll(chunk);
        if (bytes.length > 10 * 1024 * 1024) {
          throw const HttpException('订阅内容过大');
        }
      }
      final headers = <String, String>{};
      response.headers.forEach((name, values) {
        headers[name] = values.join(',');
      });
      return (
        content: utf8.decode(bytes, allowMalformed: true),
        userInfo: parseSubscriptionUserInfo(headers['subscription-userinfo']),
        name: subscriptionNameFromHeaders(headers),
      );
    } finally {
      client.close(force: true);
    }
  }

  // -------------------------------------------------------------------------
  // 连接控制
  // -------------------------------------------------------------------------

  void _listenStatus() {
    _statusSubscription?.cancel();
    _statusSubscription = _channel.statusStream.listen(
      (event) {
        coreReady = true;
        final wasRunning = status.running;
        final structuralChange =
            wasRunning != event.running ||
            status.port != event.port ||
            status.currentNode != event.currentNode ||
            status.mode != event.mode;
        status = event;
        trafficNotifier.value = event;
        // 纯流量更新只刷状态卡，不整页重绘。
        if (structuralChange) notifyListeners();
        // 核心意外停止：期望开启时自动重启（限次退避），不静默改
        // 直连；期望关闭时才恢复原连接设置。
        if (wasRunning && !event.running && !_intentionalStop) {
          if (desiredRunning && _autoRestartAttempts < 3) {
            _autoRestartAttempts++;
            actionError = '代理核心已停止，正在自动重启…';
            notifyListeners();
            unawaited(
              Future<void>.delayed(
                Duration(seconds: 2 * _autoRestartAttempts),
                _autoRestore,
              ),
            );
          } else if (desiredRunning) {
            actionError = '代理核心多次重启失败，请检查节点后手动重新开启';
            notifyListeners();
          } else {
            actionError = '代理核心已停止，已恢复直连设置，请检查节点后重新开启';
            notifyListeners();
            unawaited(_restoreOriginalSettings());
          }
        }
        if (event.running) _autoRestartAttempts = 0;
      },
      onError: (Object error) {
        if (error is VpnCoreUnavailable) {
          coreReady = false;
          notifyListeners();
        }
      },
    );
  }

  Future<void> refreshStatus() async {
    try {
      status = await _channel.status();
      trafficNotifier.value = status;
      coreReady = true;
    } on VpnCoreUnavailable {
      coreReady = false;
    } catch (_) {
      // 状态读取失败不打扰用户，保留上次状态。
    }
    notifyListeners();
  }

  String? get currentConfigYaml => parsed?.buildConfig(mode: mode);

  /// 勾选/取消一个模块。运行中立即重新应用分流。
  Future<void> setModuleChecked(String entryId, bool checked) async {
    if (checked) {
      checkedModules.add(entryId);
    } else {
      checkedModules.remove(entryId);
    }
    notifyListeners();
    await _persist();
    if (running) await _applyRouting();
  }

  /// 全选/取消全选全部模块：走与单个勾选相同的持久化与运行中
  /// 即时分流。取消全选后零勾选，开启代理仍被拒绝（规则不变）。
  Future<void> toggleAllModulesChecked() async {
    checkedModules = toggledAllChecked(checkedModules);
    notifyListeners();
    await _persist();
    if (running) await _applyRouting();
  }

  bool get allModulesChecked => checkedModules.containsAll(allModuleEntryIds());

  bool isModuleChecked(String entryId) => checkedModules.contains(entryId);

  /// 该模块当前是否应走本地代理（Dart 侧出网用）。
  bool moduleUsesProxy(String entryId) =>
      mode != 'direct' &&
      running &&
      port > 0 &&
      checkedModules.contains(entryId);

  /// 该站源是否可能经订阅代理出网（按分流组判定、保活拉起中
  /// 也算）：后台预取等非播放流量据此跳过，不耗订阅流量。
  bool sourceMayUseProxy(String source) =>
      mode != 'direct' &&
      (running || desiredRunning) &&
      checkedGroupsOf(checkedModules).contains(SourceSite.byId(source).groupId);

  /// 本地 HTTP 代理地址（mpv http-proxy / ExoPlayer 数据源代理用），
  /// 未勾选或未运行时为 null（直连）。
  String? proxyUrlForModule(String entryId) =>
      moduleUsesProxy(entryId) ? 'http://127.0.0.1:$port' : null;

  /// Dart HttpClient.findProxy 回调结果：
  /// 未运行 → 恢复环境默认（零残留）；勾选 → 本地代理；未勾选 → DIRECT。
  String findProxyForModule(String entryId, Uri uri) {
    if (!running || port <= 0) {
      return HttpClient.findProxyFromEnvironment(uri);
    }
    return mode != 'direct' && checkedModules.contains(entryId)
        ? 'PROXY 127.0.0.1:$port'
        : 'DIRECT';
  }

  /// 模块安装等非内容流量：代理运行中走本地代理（GitHub 等更易达），
  /// 未运行时恢复环境默认。
  String findProxyForUtility(Uri uri) => mode != 'direct' && running && port > 0
      ? 'PROXY 127.0.0.1:$port'
      : HttpClient.findProxyFromEnvironment(uri);

  /// 开启前备份用户原有连接设置（已有快照不覆盖，避免把分流后设置当原设置）。
  Future<ResourceSettings?> _backupOriginalSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString('${_prefix}snapshot');
    if (existing != null) {
      try {
        return ResourceSettings.fromJson(
          Map<String, dynamic>.from(jsonDecode(existing) as Map),
        );
      } catch (_) {}
    }
    final load = _loadSettings;
    if (load == null) return null;
    final original = await load();
    await prefs.setString('${_prefix}snapshot', jsonEncode(original.toJson()));
    return original;
  }

  /// 把分流写入连接设置（勾选组 manual 本地代理、未勾选组 direct）。
  Future<void> _applyRouting() async {
    final save = _saveSettings;
    if (save == null || port <= 0) return;
    final original = await _backupOriginalSettings();
    if (original == null) return;
    await save(
      routedSettings(
        original,
        checkedGroups: mode == 'direct'
            ? const <String>{}
            : checkedGroupsOf(checkedModules),
        allGroups: allProxyGroups(),
        port: port,
      ),
    );
  }

  /// 关闭/核心停止时恢复用户原有连接设置并清快照。
  Future<void> _restoreOriginalSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final snapshot = prefs.getString('${_prefix}snapshot');
    if (snapshot == null) return;
    final save = _saveSettings;
    if (save != null) {
      try {
        await save(
          ResourceSettings.fromJson(
            Map<String, dynamic>.from(jsonDecode(snapshot) as Map),
          ),
        );
      } catch (_) {
        // 恢复失败保留快照，下次启动 main 里再恢复。
        return;
      }
    }
    await prefs.remove('${_prefix}snapshot');
  }

  /// 启动/核心异常后按期望状态自动恢复：核心还在跑就按当前端口
  /// 重写分流（端口可能已变），没跑就重新拉起。手动关闭后
  /// desiredRunning=false，这里直接返回，绝不自动重启。
  Future<void> _autoRestore() async {
    final action = decideRestore(
      desiredRunning: desiredRunning,
      coreRunning: running,
      hasUsableConfig: currentConfigYaml != null && parsed?.isUsable == true,
      hasCheckedModules: checkedModules.isNotEmpty,
    );
    switch (action) {
      case RestoreAction.none:
        return;
      case RestoreAction.applyRoutingOnly:
        await _applyRouting();
        // 先同步核心分组（含 provider 节点），再恢复用户选择：
        // 顺序反了会因本地节点名单里没有 provider 节点而跳过恢复，
        // 核心默认 now（自动选择）就成了实际选中。
        await _syncGroupsFromCore();
        await _restoreSelection();
        // 保活服务恢复的核心可能带着旧模式，与持久化模式对齐。
        try {
          await _channel.setMode(mode);
        } catch (_) {}
        await refreshStatus();
        notifyListeners();
      case RestoreAction.startCore:
        try {
          await setRunning(true);
        } catch (_) {
          // setRunning 已把原因写入 actionError；期望状态保留，
          // 下次启动/核心事件再重试，不静默改直连。
          notifyListeners();
        }
    }
  }

  /// 开关代理（本地代理，无授权弹窗）。开启流程：校验配置 → 启动核心
  /// 拿本地端口 → 备份原设置并应用按模块分流 → 恢复选中节点。
  /// 一个模块都没勾时拒绝开启并明确提示。失败抛错给 UI 展示。
  Future<void> setRunning(bool enable) async {
    if (busy) return;
    busy = true;
    actionError = '';
    notifyListeners();
    try {
      if (!enable) {
        // 手动关闭：清期望状态，快照只在此刻恢复，之后绝不自动重启。
        desiredRunning = false;
        _autoRestartAttempts = 0;
        await _persist();
        _intentionalStop = true;
        try {
          await _channel.stop();
        } finally {
          status = const VpnStatus();
          trafficNotifier.value = status;
          await _restoreOriginalSettings();
          _intentionalStop = false;
        }
        return;
      }
      if (checkedModules.isEmpty) {
        throw const FormatException('请先勾选至少一个走代理的模块');
      }
      final config = currentConfigYaml;
      if (config == null || parsed?.isUsable != true) {
        throw const FormatException('请先添加订阅并更新节点');
      }
      final validationError = await _channel.validateConfig(config);
      coreReady = true;
      if (validationError != null && validationError.isNotEmpty) {
        // 校验通道自身的文件/权限类错误（如 2.2.0 相对路径找不到
        // validate.yaml）不阻断开启：真正的配置问题会在 start 的
        // config.apply 被核心拒绝并如实报错，不能让已导入订阅卡死。
        final infraFailure =
            validationError.contains('no such file') ||
            validationError.contains('Permission denied') ||
            validationError.contains('代理控制器未初始化');
        if (!infraFailure) {
          throw FormatException('配置校验失败：$validationError');
        }
      }
      final started = await _channel.start(config, mode);
      if (!started.running || started.port <= 0) {
        throw const FormatException('代理核心启动失败（未返回本地端口）');
      }
      status = VpnStatus(
        running: true,
        mode: mode,
        currentNode: selectedNode,
        port: started.port,
      );
      try {
        await _applyRouting();
      } catch (e) {
        // 分流写入失败：停核心并恢复，避免半开状态。
        _intentionalStop = true;
        await _channel.stop().catchError((_) => false);
        status = const VpnStatus();
        trafficNotifier.value = status;
        await _restoreOriginalSettings();
        _intentionalStop = false;
        throw FormatException('应用分流设置失败：${_friendlyError(e)}');
      }
      await _syncGroupsFromCore();
      await _restoreSelection();
      await refreshStatus();
      desiredRunning = true;
      await _persist();
    } on VpnCoreUnavailable {
      coreReady = false;
      actionError = '代理核心未就绪（原生模块未接入）';
      rethrow;
    } on PlatformException catch (e) {
      actionError = e.message ?? '代理操作失败';
      rethrow;
    } catch (e) {
      actionError = _friendlyError(e);
      rethrow;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> restartWithCurrentConfig() async {
    final config = currentConfigYaml;
    if (config == null) return;
    try {
      final started = await _channel.start(config, mode);
      if (started.port > 0 && started.port != port) {
        status = VpnStatus(
          running: true,
          mode: mode,
          currentNode: status.currentNode,
          port: started.port,
        );
        await _applyRouting();
      }
      await _syncGroupsFromCore();
      await _restoreSelection();
      await refreshStatus();
    } catch (e) {
      actionError = '应用新配置失败：${_friendlyError(e)}';
      notifyListeners();
    }
  }

  List<GroupView> get _groupViews => [
    for (final group in groups)
      (name: group.name, members: group.members, now: group.now),
  ];

  /// 把选择真正应用到核心：从根分组逐级 select 到目标节点
  /// （只选子分组、父分组仍指自动选择时流量不走用户节点）。
  Future<void> _applySelection(String group, String node) async {
    for (final step in selectionApplySteps(
      groups: _groupViews,
      group: group,
      node: node,
    )) {
      await _channel.selectNode(step.$1, step.$2);
    }
  }

  /// 恢复用户手动选择。调用前须先 _syncGroupsFromCore，让 provider
  /// 节点进名单。核心默认 now（自动选择）绝不覆盖用户选择；只有
  /// 节点在订阅里彻底消失才回退并提示。恢复失败保留保存的选择，
  /// 不改写持久化，下次启动再试。
  Future<void> _restoreSelection() async {
    final decision = resolveSelection(
      savedGroup: selectedGroup,
      savedNode: selectedNode,
      groups: _groupViews,
      nodeNames: {for (final node in nodes) node.name},
    );
    if (decision == null) return;
    try {
      await _applySelection(decision.group, decision.node);
    } catch (e) {
      actionError = '恢复上次选中的节点失败：${_friendlyError(e)}';
      notifyListeners();
      return;
    }
    if (decision.isFallback) {
      selectedGroup = decision.group;
      selectedNode = decision.node;
      actionError =
          '之前选的节点「${decision.fallbackFrom}」已不在订阅里，已切到「${decision.node}」';
      await _persist();
      notifyListeners();
    } else if (decision.group != selectedGroup) {
      // 分组改名/成员迁移：跟随节点所在分组并持久化。
      selectedGroup = decision.group;
      await _persist();
    }
  }

  /// 从核心 groups() 同步节点/分组/当前选中（以核心为准，含
  /// proxy-providers 拉取的节点与分组当前成员）。
  Future<void> _syncGroupsFromCore() async {
    try {
      final state = await _channel.groups();
      if (state.nodes.isNotEmpty) {
        final seen = <String>{};
        _coreNodes = [
          for (final node in state.nodes)
            if (seen.add(node.name))
              ProxyNodeInfo(name: node.name, type: node.type),
        ];
        final active = activeSubscription;
        if (active != null && active.nodeCount != _coreNodes!.length) {
          active.nodeCount = _coreNodes!.length;
        }
      }
      if (state.groups.isNotEmpty) {
        _coreGroups = [
          for (final group in state.groups)
            ProxyGroupInfo(
              name: group.name,
              type: group.type,
              members: group.members,
              now: group.now,
              testUrl: group.testUrl,
            ),
        ];
      }
      // 注意：绝不能用 group.now 覆盖 selectedNode。核心刚启动时
      // now 是订阅默认成员（通常是「自动选择」），覆盖并持久化
      // 会把用户手动选的节点冲掉——退出重进变自动选择的根因。
      // 用户选择只由 selectNode/_restoreSelection 决定。
      await _persist();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setMode(String newMode) async {
    if (mode == newMode) return;
    mode = newMode;
    notifyListeners();
    await _persist();
    if (running) {
      try {
        await _channel.setMode(newMode);
        await _applyRouting();
        await refreshStatus();
      } catch (e) {
        actionError = '模式切换失败：${_friendlyError(e)}';
        notifyListeners();
      }
    }
  }

  Future<void> selectNode(String group, String name) async {
    selectedGroup = group;
    selectedNode = name;
    notifyListeners();
    await _persist();
    if (running) {
      try {
        // 逐级 select：父分组也指向该子分组/节点，流量才真走它。
        await _applySelection(group, name);
        await refreshStatus();
        await _syncGroupsFromCore();
      } catch (e) {
        actionError = '切换节点失败：${_friendlyError(e)}';
        notifyListeners();
      }
    }
  }

  Future<void> setSortByDelay(bool value) async {
    sortByDelay = value;
    notifyListeners();
    await _persist();
  }

  // -------------------------------------------------------------------------
  // 延迟测试（真实经节点请求，只走原生 testDelay）
  // -------------------------------------------------------------------------

  /// 测一批节点延迟。核心未运行时直接返回 false，UI 应提示先启动 VPN
  /// （原生 testDelay 需要核心已加载配置）。并发 [delayConcurrency]，
  /// 可用 [cancelDelayTest] 取消；已测结果保留。
  /// [testUrl] 为当前分组自带测速 URL（对齐 FlClash 按分组
  /// testUrl 测）；为空/非法时用默认 gstatic https。
  Future<bool> testDelays(List<String> names, {String testUrl = ''}) async {
    if (!running) return false;
    if (testingDelays) return true;
    // 解析到叶子并按 (testUrl, 叶子) 去重：同一叶子被多个分组卡片
    // 引用时只测一次（FlClash 同理），不重复抢连接。
    final targets = <String, ({String name, String testUrl})>{};
    for (final name in names) {
      final target = resolveDelayTarget(name, fallbackTestUrl: testUrl);
      targets[delayKey(target.testUrl, target.name)] = target;
    }
    if (targets.isEmpty) return true;
    testingDelays = true;
    _cancelDelayTest = false;
    delayDone = 0;
    delayTotal = targets.length;
    _sortDelays = Map.of(delays);
    _pendingDelayKeys.addAll(targets.keys);
    notifyListeners();
    var lastNotify = DateTime.now();

    Future<void> probe(
      String key,
      ({String name, String testUrl}) target,
    ) async {
      try {
        var result = await _channel.testDelay(
          target.name,
          target.testUrl,
          delayTimeoutMs,
        );
        // 双轨回退：https 首测超时/失败时用同主机 http 地址再测
        // 一次（少一层 TLS 握手），成功则展示该真实值，节点不因
        // https 握手失败被误判超时。http 也失败保留 https 结果分类。
        if (result.value <= 0 && !_cancelDelayTest) {
          final fallback = fallbackTestUrl(target.testUrl);
          if (fallback.isNotEmpty) {
            final retry = await _channel.testDelay(
              target.name,
              fallback,
              delayTimeoutMs,
            );
            if (retry.value > 0) result = retry;
          }
        }
        // 核心 delay.test：>0 毫秒，-1 超时，-2 失败；error 为核心日志原因。
        delays[key] = switch (result.value) {
          > 0 => DelayState(DelayStateKind.ok, result.value),
          -1 => DelayState(DelayStateKind.timeout, 0, result.error),
          _ => DelayState(DelayStateKind.failed, 0, result.error),
        };
      } on VpnCoreUnavailable {
        coreReady = false;
        delays[key] = DelayState.failed;
        _cancelDelayTest = true;
      } catch (e) {
        delays[key] = DelayState(DelayStateKind.failed, 0, '$e');
      } finally {
        _pendingDelayKeys.remove(key);
      }
    }

    void throttledNotify() {
      final now = DateTime.now();
      if (now.difference(lastNotify).inMilliseconds >= 120) {
        lastNotify = now;
        notifyListeners();
      }
    }

    final entries = targets.entries.toList();
    var index = 0;
    Future<void> worker() async {
      while (!_cancelDelayTest && index < entries.length) {
        final entry = entries[index++];
        await probe(entry.key, entry.value);
        delayDone++;
        throttledNotify();
      }
    }

    final workers = entries.length < delayConcurrency
        ? entries.length
        : delayConcurrency;
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);

    // 异常样本串行复测（2.2.5 恢复并扩大 2.2.3 的重试）：2.2.4
    // 去掉重试+32 并发后真机出现 1000ms 级尖峰直接展示。批次
    // 测完后，失败/超时或 >500ms 的样本逐个串行复测一次（此刻
    // 零并发拥塞），复测成功取复测值；复测仍失败则保留原值
    // （原成功值不被复测失败冲掉）。这是真实复测样本，不是
    // 人为扣减。正常样本不复测，不拖慢整批。
    if (!_cancelDelayTest) {
      final abnormal = entries.where((entry) {
        final state = delays[entry.key];
        if (state == null) return false;
        return state.kind != DelayStateKind.ok ||
            state.ms > delayRetestThresholdMs;
      }).toList();
      for (final entry in abnormal) {
        if (_cancelDelayTest) break;
        final original = delays[entry.key];
        _pendingDelayKeys.add(entry.key);
        throttledNotify();
        await probe(entry.key, entry.value);
        final retest = delays[entry.key];
        // 复测只有成功才替换原值：原成功不被复测失败冲掉，原
        // 失败也不被复测超时改写成「超时」（2.2.5 超时计数虚增
        // 之一）。复测成功取复测值。
        if (original != null &&
            (retest == null || retest.kind != DelayStateKind.ok)) {
          delays[entry.key] = original;
        }
        throttledNotify();
      }
    }
    _pendingDelayKeys.removeAll(targets.keys);
    _sortDelays = Map.of(delays);
    testingDelays = false;
    notifyListeners();
    return true;
  }

  void cancelDelayTest() => _cancelDelayTest = true;
}
