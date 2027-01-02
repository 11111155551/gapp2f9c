import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/vpn/vpn_channel.dart';

void main() {
  group('parseVpnGroupsJson', () {
    test('核心 proxy.groups 真实形状 {order,groups,nodes}', () {
      final json = jsonEncode({
        'order': ['GLOBAL', '节点选择'],
        'groups': [
          {
            'name': 'GLOBAL',
            'type': 'select',
            'now': '节点选择',
            'all': ['节点选择', 'DIRECT'],
            'testUrl': 'https://www.gstatic.com/generate_204',
            'hidden': false,
            'icon': '',
            'emptyFallback': 'DIRECT',
          },
          {
            'name': '节点选择',
            'type': 'select',
            'now': 'HK-01',
            'all': ['自动选择', 'DIRECT', 'HK-01'],
            'testUrl': 'https://www.gstatic.com/generate_204',
            'hidden': false,
            'icon': '',
            'emptyFallback': 'DIRECT',
          },
          {
            'name': '自动选择',
            'type': 'url-test',
            'now': null,
            'all': ['HK-01'],
            'testUrl': 'https://www.gstatic.com/generate_204',
            'hidden': false,
            'icon': '',
            'emptyFallback': 'DIRECT',
          },
        ],
        'nodes': [
          {'name': 'HK-01', 'type': 'ss'},
          {'name': 'DIRECT', 'type': 'direct'},
        ],
      });
      final groups = parseVpnGroupsJson(json);
      expect(groups.map((g) => g.name), ['GLOBAL', '节点选择', '自动选择']);
      expect(groups[1].now, 'HK-01');
      expect(groups[1].members, ['自动选择', 'DIRECT', 'HK-01']);
      expect(groups[2].now, '');
      expect(groups[2].type, 'url-test');
      // 分组自带测速 URL 要透传，测延迟对齐 FlClash 按分组测。
      expect(groups[1].testUrl, 'https://www.gstatic.com/generate_204');
    });

    test('空/非法 JSON 返回空', () {
      expect(parseVpnGroupsJson(''), isEmpty);
      expect(parseVpnGroupsJson('not json'), isEmpty);
      expect(
        parseVpnGroupsJson('{"order":[],"groups":[],"nodes":[]}'),
        isEmpty,
      );
    });
  });

  group('VpnStatus.fromMap', () {
    test('原生 status/event 字段形状', () {
      final status = VpnStatus.fromMap({
        'running': true,
        'mode': 'global',
        'port': 17890,
        'currentNode': 'HK-01',
        'up': 1024,
        'down': 2048,
        'upSpeed': 100,
        'downSpeed': 200,
      });
      expect(status.running, isTrue);
      expect(status.mode, 'global');
      expect(status.port, 17890);
      expect(status.currentNode, 'HK-01');
      expect(status.up, 1024);
      expect(status.downSpeed, 200);
    });

    test('currentNode 为 null 时为空串', () {
      final status = VpnStatus.fromMap({'running': false, 'currentNode': null});
      expect(status.currentNode, '');
      expect(status.port, 0);
    });
  });

  group('parseVpnCoreStateJson', () {
    test('核心 nodes 含 provider 节点与分组 now', () {
      final state = parseVpnCoreStateJson(
        '{"order":["节点选择","自动选择"],'
        '"groups":[{"name":"节点选择","type":"select","now":"自动选择","all":["自动选择","新加坡01"]},'
        '{"name":"自动选择","type":"url-test","now":"新加坡01","all":["新加坡01"]}],'
        '"nodes":[{"name":"新加坡01","type":"vless"},{"name":"DIRECT","type":"direct"}]}',
      );
      expect(state.nodes.length, 2);
      expect(state.nodes.first.type, 'vless');
      expect(state.groups.first.now, '自动选择');
      expect(state.groups.last.type, 'url-test');
    });
  });
}
