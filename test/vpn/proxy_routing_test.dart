import 'package:duanju_app/models.dart';
import 'package:duanju_app/resource_settings.dart';
import 'package:duanju_app/vpn/proxy_routing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('按模块分流', () {
    test('勾选组走本地代理，未勾选组显式 direct', () {
      const original = ResourceSettings(
        proxyMode: 'auto',
        sourceProxies: {
          'anime': SourceProxy('manual', 'http://192.168.1.1:8080'),
          'unknown-group': SourceProxy('manual', 'http://10.0.0.1:3128'),
        },
      );
      final routed = routedSettings(
        original,
        checkedGroups: {'anime', 'manga'},
        allGroups: {'anime', 'manga', 'hongguo'},
        port: 17890,
      );
      expect(routed.sourceProxies['anime']!.mode, 'manual');
      expect(routed.sourceProxies['anime']!.url, 'socks5h://127.0.0.1:17890');
      expect(routed.sourceProxies['manga']!.mode, 'manual');
      // 未勾选显式 direct，覆盖全局 auto/系统代理。
      expect(routed.sourceProxies['hongguo']!.mode, 'direct');
      // 全局设置与未知组原样保留。
      expect(routed.proxyMode, 'auto');
      expect(
        routed.sourceProxies['unknown-group']!.url,
        'http://10.0.0.1:3128',
      );
    });

    test('关开关恢复原设置（快照往返）', () {
      const original = ResourceSettings(
        proxyMode: 'manual',
        proxyUrl: 'http://192.168.1.1:8080',
        catalogConcurrency: 4,
        sourceProxies: {'hongguo': SourceProxy('direct')},
      );
      // 备份 = 原设置 JSON；开启后写入分流；关闭时用快照恢复。
      final snapshot = original.toJson();
      final routed = routedSettings(
        original,
        checkedGroups: {'anime'},
        allGroups: {'anime', 'hongguo'},
        port: 7890,
      );
      expect(routed.sourceProxies['hongguo']!.mode, 'direct');
      final restored = ResourceSettings.fromJson(
        Map<String, dynamic>.from(snapshot),
      );
      expect(restored.proxyMode, 'manual');
      expect(restored.proxyUrl, 'http://192.168.1.1:8080');
      expect(restored.catalogConcurrency, 4);
      expect(restored.sourceProxies.keys, ['hongguo']);
      expect(restored.sourceProxies['hongguo']!.mode, 'direct');
    });

    test('勾选条目映射到分流组（站源按 groupId）', () {
      SourceSite.install(const [
        SourceSite('site-a', '站源A', '', group: 'group-x'),
        SourceSite('site-b', '站源B', ''),
      ]);
      addTearDown(() => SourceSite.install(const []));
      final entries = proxyModuleEntries();
      expect(entries.first.$1, 'anime');
      expect(entries[1].$1, 'manga');
      expect(entries.map((e) => e.$1), containsAll(['site-a', 'site-b']));
      expect(checkedGroupsOf({'anime', 'site-a'}), {'anime', 'group-x'});
      expect(
        allProxyGroups(),
        containsAll(['anime', 'manga', 'group-x', 'site-b']),
      );
    });

    test('全选/取消全选往返', () {
      SourceSite.install(const [SourceSite('site-a', '站源A', '')]);
      addTearDown(() => SourceSite.install(const []));
      final all = allModuleEntryIds();
      expect(all, containsAll(['anime', 'manga', 'site-a']));
      // 部分勾选 → 全选；已全选 → 清空；空 → 全选。
      expect(toggledAllChecked({'anime'}), all);
      expect(toggledAllChecked(all), isEmpty);
      expect(toggledAllChecked(<String>{}), all);
    });

    group('选择恢复（退出重进不变成自动选择）', () {
      const groups = <GroupView>[
        (name: 'GLOBAL', members: ['自动选择', '美国01', '台湾01'], now: '自动选择'),
        (
          name: '漏网之鱼',
          members: ['节点选择', 'DIRECT'],
          now: '节点选择',
        ),
        (
          name: '节点选择',
          members: ['自动选择', '美国节点', '美国01', '台湾01'],
          now: '自动选择',
        ),
        (name: '自动选择', members: ['美国01', '台湾01'], now: '台湾01'),
        (name: '美国节点', members: ['美国01'], now: '美国01'),
      ];

      test('核心默认 now 不覆盖用户选择', () {
        final decision = resolveSelection(
          savedGroup: '节点选择',
          savedNode: '美国01',
          groups: groups,
          nodeNames: {'美国01', '台湾01'},
        );
        expect(decision!.group, '节点选择');
        expect(decision.node, '美国01');
        expect(decision.isFallback, isFalse);
      });

      test('provider 节点只在核心分组里也能恢复', () {
        // 本地节点名单为空（provider 型订阅），分组来自核心同步。
        final decision = resolveSelection(
          savedGroup: '美国节点',
          savedNode: '美国01',
          groups: groups,
          nodeNames: const {},
        );
        expect(decision!.node, '美国01');
        expect(decision.isFallback, isFalse);
      });

      test('分组改名后跟随节点所在分组', () {
        final decision = resolveSelection(
          savedGroup: '旧分组名',
          savedNode: '台湾01',
          groups: groups,
          nodeNames: {'台湾01'},
        );
        expect(decision!.group, '节点选择');
        expect(decision.node, '台湾01');
      });

      test('节点消失才回退并标记原节点', () {
        final decision = resolveSelection(
          savedGroup: '节点选择',
          savedNode: '已下线节点',
          groups: groups,
          nodeNames: {'美国01', '台湾01'},
        );
        expect(decision!.isFallback, isTrue);
        expect(decision.fallbackFrom, '已下线节点');
        expect(decision.group, '节点选择');
        expect(decision.node, '自动选择');
      });

      test('从未选过不恢复、保持核心默认', () {
        expect(
          resolveSelection(
            savedGroup: '节点选择',
            savedNode: '',
            groups: groups,
            nodeNames: const {},
          ),
          isNull,
        );
      });

      test('应用步骤逐级指向子分组并含 GLOBAL', () {
        final steps = selectionApplySteps(
          groups: groups,
          group: '美国节点',
          node: '美国01',
        );
        expect(steps, [
          ('GLOBAL', '美国01'),
          ('漏网之鱼', '节点选择'),
          ('节点选择', '美国节点'),
          ('美国节点', '美国01'),
        ]);
      });

      test('直接在根分组选节点只选一级加 GLOBAL', () {
        final steps = selectionApplySteps(
          groups: groups,
          group: '节点选择',
          node: '台湾01',
        );
        expect(steps, [
          ('GLOBAL', '台湾01'),
          ('漏网之鱼', '节点选择'),
          ('节点选择', '台湾01'),
        ]);
      });
    });

    test('保活恢复决策：手动关闭绝不自动重启', () {
      // 期望关闭：核心在不在都不恢复。
      expect(
        decideRestore(
          desiredRunning: false,
          coreRunning: false,
          hasUsableConfig: true,
          hasCheckedModules: true,
        ),
        RestoreAction.none,
      );
      // 期望开启 + 核心还在跑：只按当前端口重写分流。
      expect(
        decideRestore(
          desiredRunning: true,
          coreRunning: true,
          hasUsableConfig: true,
          hasCheckedModules: true,
        ),
        RestoreAction.applyRoutingOnly,
      );
      // 期望开启 + 核心已死 + 配置可用：重新拉起。
      expect(
        decideRestore(
          desiredRunning: true,
          coreRunning: false,
          hasUsableConfig: true,
          hasCheckedModules: true,
        ),
        RestoreAction.startCore,
      );
      // 期望开启但无配置/未勾模块：不硬拉起。
      expect(
        decideRestore(
          desiredRunning: true,
          coreRunning: false,
          hasUsableConfig: false,
          hasCheckedModules: true,
        ),
        RestoreAction.none,
      );
      expect(
        decideRestore(
          desiredRunning: true,
          coreRunning: false,
          hasUsableConfig: true,
          hasCheckedModules: false,
        ),
        RestoreAction.none,
      );
    });
  });
}
