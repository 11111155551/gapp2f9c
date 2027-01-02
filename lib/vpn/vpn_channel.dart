/// 原生 VPN 核心通道封装（契约由 Kotlin 侧实现，名称不可改）。
///
/// 本地代理模式（非系统 VPN，无授权弹窗）：核心只监听 127.0.0.1 本地端口，
/// app 内按模块分流，退出 app 即失效。
/// MethodChannel `com.guoapp.app2/vpn`：
/// start(configYaml, mode)->Map（完整 status，含实际 port）；stop()->bool；
/// status()->Map{running,mode,currentNode,up,down,upSpeed,downSpeed,port}；
/// groups()->String（核心 proxy.groups JSON `{order,groups,nodes}`）；
/// selectNode(group,name)->bool；
/// setMode(mode)->bool（rule/global/direct）；
/// testDelay(name,url,timeoutMs)->Map{value:int ms（>0 成功，-1=超时，
/// -2=失败）, error:String 核心日志失败原因}；
/// validateConfig(configYaml)->String?（null=通过）。
/// EventChannel `com.guoapp.app2/vpn_events` 推送 status Map（字段同 status）。
/// configYaml 由原生落盘为文件后以 config.apply 文件路径形状传核心，
/// Dart 侧只传文本。
///
/// 原生未就绪（MissingPluginException）时抛 [VpnCoreUnavailable]，
/// UI 显示「核心未就绪」，不崩溃。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

class VpnCoreUnavailable implements Exception {
  const VpnCoreUnavailable([this.message = 'VPN 核心未就绪']);
  final String message;
  @override
  String toString() => message;
}

/// 一次延迟探测结果：[value] >0 毫秒、-1 超时、-2 失败；
/// [error] 为核心日志中该节点的失败原因（无则空）。
class DelayProbeResult {
  const DelayProbeResult(this.value, [this.error = '']);
  final int value;
  final String error;

  factory DelayProbeResult.fromRaw(Object? raw) {
    if (raw is Map) {
      final value = raw['value'];
      return DelayProbeResult(
        value is int ? value : -2,
        raw['error']?.toString() ?? '',
      );
    }
    if (raw is int) return DelayProbeResult(raw);
    return const DelayProbeResult(-2);
  }
}

class VpnStatus {
  const VpnStatus({
    this.running = false,
    this.mode = 'rule',
    this.currentNode = '',
    this.up = 0,
    this.down = 0,
    this.upSpeed = 0,
    this.downSpeed = 0,
    this.port = 0,
  });

  final bool running;
  final String mode;
  final String currentNode;

  /// 累计上行/下行字节。
  final int up;
  final int down;

  /// 当前上行/下行速率（字节/秒）。
  final int upSpeed;
  final int downSpeed;

  /// 本地 mixed/socks 监听端口（127.0.0.1），0=未运行。
  final int port;

  factory VpnStatus.fromMap(Map<dynamic, dynamic> map) => VpnStatus(
    running: map['running'] == true,
    mode: map['mode']?.toString() ?? 'rule',
    currentNode: map['currentNode']?.toString() ?? '',
    up: (map['up'] as num?)?.toInt() ?? 0,
    down: (map['down'] as num?)?.toInt() ?? 0,
    upSpeed: (map['upSpeed'] as num?)?.toInt() ?? 0,
    downSpeed: (map['downSpeed'] as num?)?.toInt() ?? 0,
    port: (map['port'] as num?)?.toInt() ?? 0,
  );
}

/// groups() JSON 里的一个分组（容错解析原生返回格式）。
class VpnGroupState {
  const VpnGroupState({
    required this.name,
    required this.type,
    required this.now,
    required this.members,
    this.testUrl = '',
  });
  final String name;
  final String type;

  /// 当前选中成员名。
  final String now;
  final List<String> members;

  /// 分组自带测速 URL（核心 GroupInfo.testUrl），测延迟对齐
  /// FlClash 按分组 testUrl 测。
  final String testUrl;
}

/// 核心 `proxy.groups` 的完整状态：分组 + 全部节点（含 proxy-providers
/// 由核心拉取的节点，本地 YAML 轻量解析看不到的那部分）。
class VpnCoreState {
  const VpnCoreState({required this.groups, required this.nodes});
  final List<VpnGroupState> groups;
  final List<({String name, String type})> nodes;
}

/// 解析核心 `proxy.groups` 的 JSON 为完整状态（分组 + 节点）。
VpnCoreState parseVpnCoreStateJson(String json) {
  final groups = parseVpnGroupsJson(json);
  var nodes = const <({String name, String type})>[];
  try {
    final decoded = jsonDecode(json);
    if (decoded is Map && decoded['nodes'] is List) {
      nodes = [
        for (final item in decoded['nodes'] as List)
          if (item is Map && item['name'] != null)
            (
              name: item['name'].toString(),
              type: item['type']?.toString() ?? '',
            ),
      ];
    }
  } catch (_) {}
  return VpnCoreState(groups: groups, nodes: nodes);
}

/// 解析核心 `proxy.groups` 的 JSON。核心真实形状（concord schema
/// ProxyGroups）：`{order:[分组名], groups:[{name,type,now,all:[成员名]}],
/// nodes:[{name,type}]}`。另兼容裸 List 与 {分组名:{...}} 两种旧形态。
List<VpnGroupState> parseVpnGroupsJson(String json) {
  if (json.trim().isEmpty) return const [];
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } catch (_) {
    return const [];
  }
  List<String> membersOf(Object? all) => [
    if (all is List)
      for (final item in all)
        if (item is String)
          item
        else if (item is Map && item['name'] != null)
          item['name'].toString(),
  ];
  List<VpnGroupState> fromList(List<dynamic> list) => [
    for (final item in list)
      if (item is Map && item['name'] != null)
        VpnGroupState(
          name: item['name'].toString(),
          type: item['type']?.toString() ?? 'select',
          now: item['now']?.toString() ?? '',
          members: membersOf(item['all'] ?? item['proxies']),
          testUrl:
              (item['testUrl'] ?? item['test_url'] ?? item['url'])
                  ?.toString() ??
              '',
        ),
  ];
  if (decoded is List) return fromList(decoded);
  if (decoded is Map) {
    final groups = decoded['groups'];
    if (groups is List) return fromList(groups);
    return [
      for (final entry in decoded.entries)
        if (entry.value is Map)
          VpnGroupState(
            name: entry.key.toString(),
            type: (entry.value as Map)['type']?.toString() ?? 'select',
            now: (entry.value as Map)['now']?.toString() ?? '',
            members: membersOf(
              (entry.value as Map)['all'] ?? (entry.value as Map)['proxies'],
            ),
            testUrl:
                ((entry.value as Map)['testUrl'] ??
                        (entry.value as Map)['test_url'] ??
                        (entry.value as Map)['url'])
                    ?.toString() ??
                '',
          ),
    ];
  }
  return const [];
}

class VpnChannel {
  VpnChannel._();
  static final instance = VpnChannel._();

  static const _method = MethodChannel('com.guoapp.app2/vpn');
  static const _events = EventChannel('com.guoapp.app2/vpn_events');

  Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _method.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const VpnCoreUnavailable();
    }
  }

  /// 启动核心（本地代理），返回状态（含实际监听端口）。
  Future<VpnStatus> start(String configYaml, String mode) async {
    final map = await _invoke<Map<dynamic, dynamic>>('start', {
      'configYaml': configYaml,
      'mode': mode,
    });
    if (map == null) return const VpnStatus();
    final parsed = VpnStatus.fromMap(map);
    return VpnStatus(
      running: parsed.running,
      mode: parsed.mode == 'rule' && mode != 'rule' ? mode : parsed.mode,
      currentNode: parsed.currentNode,
      up: parsed.up,
      down: parsed.down,
      upSpeed: parsed.upSpeed,
      downSpeed: parsed.downSpeed,
      port: parsed.port,
    );
  }

  Future<bool> stop() async => await _invoke<bool>('stop') ?? false;

  Future<VpnStatus> status() async {
    final map = await _invoke<Map<dynamic, dynamic>>('status');
    return map == null ? const VpnStatus() : VpnStatus.fromMap(map);
  }

  /// 解析 groups() 的 JSON（核心 proxy.groups 形状，见 [parseVpnCoreStateJson]）。
  Future<VpnCoreState> groups() async {
    final json = await _invoke<String>('groups');
    if (json == null) return const VpnCoreState(groups: [], nodes: []);
    return parseVpnCoreStateJson(json);
  }

  Future<bool> selectNode(String group, String name) async =>
      await _invoke<bool>('selectNode', {'group': group, 'name': name}) ??
      false;

  Future<bool> setMode(String mode) async =>
      await _invoke<bool>('setMode', {'mode': mode}) ?? false;

  /// 经节点真实请求 [url] 测延迟：value 毫秒（>0）、-1=超时、-2=失败；
  /// error 为核心日志里该节点的失败原因（成功或无日志时为空）。
  Future<DelayProbeResult> testDelay(
    String name,
    String url,
    int timeoutMs,
  ) async {
    final raw = await _invoke<Object?>('testDelay', {
      'name': name,
      'url': url,
      'timeoutMs': timeoutMs,
    });
    return DelayProbeResult.fromRaw(raw);
  }

  /// 返回 null 表示配置通过，否则为错误信息。
  Future<String?> validateConfig(String configYaml) =>
      _invoke<String>('validateConfig', {'configYaml': configYaml});

  /// status 事件流；原生未就绪时流以 [VpnCoreUnavailable] 出错一次后关闭语义
  /// 由监听方处理（这里把 MissingPluginException 转成该异常）。
  Stream<VpnStatus> get statusStream => _events
      .receiveBroadcastStream()
      .map(
        (event) => event is Map ? VpnStatus.fromMap(event) : const VpnStatus(),
      )
      .handleError((Object error) {
        if (error is MissingPluginException) {
          throw const VpnCoreUnavailable();
        }
        throw error;
      });
}
