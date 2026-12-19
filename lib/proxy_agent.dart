/// App 内代理的状态模型：订阅里的节点、延迟、当前选中项。
class ProxyAgentNode {
  const ProxyAgentNode({
    required this.id,
    required this.name,
    required this.type,
    required this.server,
    required this.port,
    required this.delay,
    required this.ok,
    required this.selected,
    required this.unsupported,
    this.nodeError = '',
    this.trafficUp = 0,
    this.trafficDown = 0,
    this.trafficTotal = 0,
  });

  final String id;
  final String name;
  final String type;
  final String server;
  final int port;
  final int delay;
  final bool ok;
  final bool selected;
  final String unsupported;
  final String nodeError;
  final int trafficUp;
  final int trafficDown;
  final int trafficTotal;

  bool get supported => unsupported.isEmpty;

  factory ProxyAgentNode.fromJson(Map<String, dynamic> json) => ProxyAgentNode(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    type: json['type'] as String? ?? '',
    server: json['server'] as String? ?? '',
    port: (json['port'] as num?)?.toInt() ?? 0,
    delay: (json['delay'] as num?)?.toInt() ?? 0,
    ok: json['ok'] as bool? ?? false,
    selected: json['selected'] as bool? ?? false,
    unsupported: json['unsupported'] as String? ?? '',
    nodeError: json['error'] as String? ?? '',
    trafficUp: (json['trafficUp'] as num?)?.toInt() ?? 0,
    trafficDown: (json['trafficDown'] as num?)?.toInt() ?? 0,
    trafficTotal: (json['trafficTotal'] as num?)?.toInt() ?? 0,
  );
}

/// 一套可一键切换的组合（对应小火箭的「场景」）。
class ProxyScene {
  const ProxyScene({required this.name, required this.mode, required this.nodeId});

  final String name;
  final String mode;
  final String nodeId;

  factory ProxyScene.fromJson(Map<String, dynamic> json) => ProxyScene(
    name: json['name'] as String? ?? '',
    mode: json['mode'] as String? ?? 'rule',
    nodeId: json['nodeId'] as String? ?? '',
  );
}

/// 一条已保存的订阅链接。
class ProxySubscription {
  const ProxySubscription({required this.url, this.name = ''});

  final String url;
  final String name;

  factory ProxySubscription.fromJson(Map<String, dynamic> json) =>
      ProxySubscription(
        url: json['url'] as String? ?? '',
        name: json['name'] as String? ?? '',
      );
}

class ProxyAgentState {
  const ProxyAgentState({
    required this.running,
    required this.enabled,
    this.testing = false,
    required this.port,
    required this.subscriptionUrl,
    required this.subscriptionName,
    required this.updatedAt,
    required this.selectedId,
    required this.selectedName,
    required this.autoSwitch,
    required this.summary,
    required this.mode,
    required this.directRules,
    required this.proxyRules,
    required this.scenes,
    required this.nodes,
    this.subscriptions = const [],
    this.activeSubscription = '',
    required this.error,
    required this.logs,
    this.measureMethod = 'connect',
    this.measureURL = '',
    this.proxyLogOn = true,
    this.webPort = 0,
    this.proxyUp = 0,
    this.proxyDown = 0,
    this.directUp = 0,
    this.directDown = 0,
    this.lastRouteVia = '',
    this.lastRouteHost = '',
    this.lastRouteNode = '',
  });

  const ProxyAgentState.empty()
    : running = false,
      enabled = false,
      testing = false,
      port = 0,
      subscriptionUrl = '',
      subscriptionName = '',
      updatedAt = 0,
      selectedId = '',
      selectedName = '',
      autoSwitch = false,
      summary = '',
      mode = 'rule',
      directRules = const [],
      proxyRules = const [],
      scenes = const [],
      nodes = const [],
      subscriptions = const [],
      activeSubscription = '',
      error = '',
      logs = const [],
      webPort = 0,
      proxyUp = 0,
      proxyDown = 0,
      directUp = 0,
      directDown = 0,
      lastRouteVia = '',
      lastRouteHost = '',
      lastRouteNode = '',
      measureMethod = 'connect',
      measureURL = '',
      proxyLogOn = true;

  final bool running;
  final bool enabled;

  /// 后台测速是否正在进行。
  final bool testing;
  final int port;

  /// 内嵌浏览器用的 HTTP CONNECT 端口（iOS 17+ 才用得上）。
  final int webPort;
  final String subscriptionUrl;
  final String subscriptionName;
  final int updatedAt;
  final String selectedId;
  final String selectedName;
  final bool autoSwitch;
  final String summary;
  final String mode;
  final List<String> directRules;
  final List<String> proxyRules;
  final List<ProxyScene> scenes;
  final List<ProxyAgentNode> nodes;

  /// 已保存的多条订阅链接与当前激活的那条。
  final List<ProxySubscription> subscriptions;
  final String activeSubscription;
  final String error;
  final List<String> logs;

  /// 累计走节点的流量（所有节点相加）。
  final int proxyUp;
  final int proxyDown;

  /// 累计直连流量（没走节点的部分，用的是手机自己的网络）。
  final int directUp;
  final int directDown;

  /// 最近一条连接的最终分流结论：direct / proxy，对应内核 dial 的实际去向。
  final String lastRouteVia;
  final String lastRouteHost;
  final String lastRouteNode;

  /// 测速方法：tcp / icmp / connect（默认 connect）。
  final String measureMethod;

  /// connect 方式的探测地址（留空用默认探测站）。
  final String measureURL;

  /// 代理内存日志是否记录。
  final bool proxyLogOn;

  int get proxyTotal => proxyUp + proxyDown;
  int get directTotal => directUp + directDown;
  int get usableCount => nodes.where((node) => node.ok).length;
  int get supportedCount => nodes.where((node) => node.supported).length;

  factory ProxyAgentState.fromJson(Map<String, dynamic> json) =>
      ProxyAgentState(
        running: json['running'] as bool? ?? false,
        enabled: json['enabled'] as bool? ?? false,
        testing: json['testing'] as bool? ?? false,
        port: (json['port'] as num?)?.toInt() ?? 0,
        webPort: (json['webPort'] as num?)?.toInt() ?? 0,
        subscriptionUrl: json['subscriptionUrl'] as String? ?? '',
        subscriptionName: json['subscriptionName'] as String? ?? '',
        updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
        selectedId: json['selectedId'] as String? ?? '',
        selectedName: json['selectedName'] as String? ?? '',
        autoSwitch: json['autoSwitch'] as bool? ?? false,
        summary: json['summary'] as String? ?? '',
        mode: json['mode'] as String? ?? 'rule',
        directRules: [
          for (final item in (json['directRules'] as List? ?? const []))
            if (item is String) item,
        ],
        proxyRules: [
          for (final item in (json['proxyRules'] as List? ?? const []))
            if (item is String) item,
        ],
        scenes: [
          for (final item in (json['scenes'] as List? ?? const []))
            if (item is Map<String, dynamic>) ProxyScene.fromJson(item),
        ],
        subscriptions: [
          for (final item in (json['subscriptions'] as List? ?? const []))
            if (item is Map<String, dynamic>) ProxySubscription.fromJson(item),
        ],
        activeSubscription: json['activeSubscription'] as String? ?? '',
        nodes: [
          for (final item in (json['nodes'] as List? ?? const []))
            if (item is Map<String, dynamic>) ProxyAgentNode.fromJson(item),
        ],
        proxyUp: (json['proxyUp'] as num?)?.toInt() ?? 0,
        proxyDown: (json['proxyDown'] as num?)?.toInt() ?? 0,
        directUp: (json['directUp'] as num?)?.toInt() ?? 0,
        directDown: (json['directDown'] as num?)?.toInt() ?? 0,
        lastRouteVia: (json['lastRoute']?['via'] as String?) ?? '',
        lastRouteHost: (json['lastRoute']?['host'] as String?) ?? '',
        lastRouteNode: (json['lastRoute']?['node'] as String?) ?? '',
        measureMethod: json['measureMethod'] as String? ?? 'connect',
        measureURL: json['measureUrl'] as String? ?? '',
        proxyLogOn: json['proxyLogOn'] as bool? ?? true,
        error: json['error'] as String? ?? '',
        logs: [
          for (final item in (json['logs'] as List? ?? const []))
            if (item is String) item,
        ],
      );
}