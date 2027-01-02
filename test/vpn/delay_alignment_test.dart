import 'package:duanju_app/vpn/subscription_manager.dart';
import 'package:duanju_app/vpn/subscription_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('健康检查强制 lazy（退出 app 后不周期耗流量）', () {
    test('分组与 provider health-check 的 lazy: false 改为 true', () {
      const yaml = '''
proxies:
  - {name: A, type: ss, server: a.example.com, port: 1, cipher: aes-128-gcm, password: x}
proxy-providers:
  p:
    type: http
    url: https://example.com/sub
    interval: 3600
    health-check:
      enable: true
      url: http://www.gstatic.com/generate_204
      interval: 300
      lazy: false
proxy-groups:
  - name: 自动选择
    type: url-test
    url: http://www.gstatic.com/generate_204
    interval: 300
    lazy: false
    proxies: [A]
  - {name: 故障转移, type: fallback, url: http://example.com/204, interval: 60, lazy: false, proxies: [A]}
rules:
  - MATCH,自动选择
''';
      final injected = injectClashConfig(yaml);
      expect(injected, isNot(contains('lazy: false')));
      expect('lazy: true'.allMatches(injected).length, 3);
      // 其余订阅内容保留。
      expect(injected, contains('interval: 300'));
      expect(injected, contains('MATCH,自动选择'));
    });

    test('锚点模板里的 lazy: false 一并改掉', () {
      const yaml = '''
x-check: &check
  type: url-test
  interval: 300
  lazy: false
proxies:
  - {name: A, type: ss, server: a.example.com, port: 1, cipher: aes-128-gcm, password: x}
proxy-groups:
  - {name: 自动选择, <<: *check, url: http://example.com/204, proxies: [A]}
rules:
  - MATCH,自动选择
''';
      final injected = injectClashConfig(yaml);
      expect(injected, isNot(contains('lazy: false')));
      expect(injected, contains('lazy: true'));
    });
  });

  group('延迟解析到叶子并按 testUrl 分开存（对齐 FlClash）', () {
    late VpnController controller;

    setUp(() {
      controller = VpnController.instance;
      controller.parsed = const ParsedSubscription(
        format: SubscriptionFormat.clashYaml,
        rawContent: '',
        nodes: [],
        groups: [
          ProxyGroupInfo(
            name: '节点选择',
            type: 'select',
            members: ['自动选择', 'HK-01'],
            now: '自动选择',
            testUrl: 'https://outer.example/204',
          ),
          ProxyGroupInfo(
            name: '自动选择',
            type: 'url-test',
            members: ['HK-01', 'JP-01'],
            now: 'JP-01',
            testUrl: 'http://inner.example/204',
          ),
        ],
        skippedCount: 0,
        skippedReasons: [],
      );
      controller.delays.clear();
      controller.testingDelays = false;
    });

    tearDown(() {
      controller.parsed = null;
      controller.delays.clear();
      controller.testingDelays = false;
    });

    test('嵌套分组下钻到叶子，testUrl 取最内层分组', () {
      final target = controller.resolveDelayTarget(
        '节点选择',
        fallbackTestUrl: 'https://outer.example/204',
      );
      expect(target.name, 'JP-01');
      expect(target.testUrl, 'http://inner.example/204');
    });

    test('叶子节点用外层分组 testUrl，无则默认', () {
      final withFallback = controller.resolveDelayTarget(
        'HK-01',
        fallbackTestUrl: 'http://group.example/204',
      );
      expect(withFallback.name, 'HK-01');
      expect(withFallback.testUrl, 'http://group.example/204');
      expect(controller.resolveDelayTarget('HK-01').testUrl, delayTestUrl);
    });

    test('同一节点不同 testUrl 的结果互不覆盖', () {
      controller.delays[VpnController.delayKey(
        'http://a.example/204',
        'HK-01',
      )] = const DelayState(
        DelayStateKind.ok,
        120,
      );
      controller.delays[VpnController.delayKey(
        'https://b.example/204',
        'HK-01',
      )] = const DelayState(
        DelayStateKind.ok,
        340,
      );
      expect(
        controller.delayOf('HK-01', fallbackTestUrl: 'http://a.example/204').ms,
        120,
      );
      expect(
        controller
            .delayOf('HK-01', fallbackTestUrl: 'https://b.example/204')
            .ms,
        340,
      );
    });

    test('分组卡显示当前成员在内层 testUrl 下的延迟', () {
      controller.delays[VpnController.delayKey(
        'http://inner.example/204',
        'JP-01',
      )] = const DelayState(
        DelayStateKind.ok,
        88,
      );
      final delay = controller.delayOf(
        '自动选择',
        fallbackTestUrl: 'https://outer.example/204',
      );
      expect(delay.kind, DelayStateKind.ok);
      expect(delay.ms, 88);
    });

    test('并发低拥塞、超时 8000、异常复测阈值', () {
      // 32 并发打出 1000ms 尖峰、8 并发整批拖长超时变多，定 12。
      expect(VpnController.delayConcurrency, 12);
      expect(VpnController.delayTimeoutMs, 8000);
      expect(VpnController.delayRetestThresholdMs, 500);
    });

    test('已知 http 测速地址升级 https 保统一延迟', () {
      expect(
        VpnController.normalizeTestUrl('http://www.gstatic.com/generate_204'),
        'https://www.gstatic.com/generate_204',
      );
      expect(
        VpnController.normalizeTestUrl('http://cp.cloudflare.com/generate_204'),
        'https://cp.cloudflare.com/generate_204',
      );
      // 自定义地址不动。
      expect(
        VpnController.normalizeTestUrl('http://inner.example/204'),
        'http://inner.example/204',
      );
      // 分组 testUrl 为 http gstatic 时解析结果已升级。
      final target = controller.resolveDelayTarget(
        'HK-01',
        fallbackTestUrl: 'http://www.gstatic.com/generate_204',
      );
      expect(target.testUrl, 'https://www.gstatic.com/generate_204');
    });

    test('https 超时回退同主机 http、自定义地址无回退', () {
      expect(
        VpnController.fallbackTestUrl(
          'https://www.gstatic.com/generate_204',
        ),
        'http://www.gstatic.com/generate_204',
      );
      expect(
        VpnController.fallbackTestUrl('https://cp.cloudflare.com/generate_204'),
        'http://cp.cloudflare.com/generate_204',
      );
      expect(
        VpnController.fallbackTestUrl('https://inner.example/204'),
        '',
      );
      expect(
        VpnController.fallbackTestUrl('http://www.gstatic.com/generate_204'),
        '',
      );
    });
  });
}
