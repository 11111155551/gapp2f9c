import 'dart:convert';

import 'package:duanju_app/vpn/subscription_parser.dart';
import 'package:flutter_test/flutter_test.dart';

String b64(String text) => base64.encode(utf8.encode(text));

void main() {
  group('URI 协议解析', () {
    test('ss SIP002', () {
      final proxy = parseProxyUri(
        'ss://${b64('aes-256-gcm:fake-pass-1')}@ss.example.com:8388#HK-SS',
      )!;
      expect(proxy['name'], 'HK-SS');
      expect(proxy['type'], 'ss');
      expect(proxy['server'], 'ss.example.com');
      expect(proxy['port'], 8388);
      expect(proxy['cipher'], 'aes-256-gcm');
      expect(proxy['password'], 'fake-pass-1');
    });

    test('ss 旧版整体 base64 + obfs 插件', () {
      final legacy = parseProxyUri(
        'ss://${b64('chacha20-ietf-poly1305:fake-pass@old.example.com:443')}#Old',
      )!;
      expect(legacy['server'], 'old.example.com');
      expect(legacy['cipher'], 'chacha20-ietf-poly1305');

      final plugin = parseProxyUri(
        'ss://${b64('aes-128-gcm:fake')}@p.example.com:80'
        '/?plugin=${Uri.encodeComponent('obfs-local;obfs=http;obfs-host=cdn.example.com')}#P',
      )!;
      expect(plugin['plugin'], 'obfs');
      expect((plugin['plugin-opts']! as Map)['mode'], 'http');
      expect((plugin['plugin-opts']! as Map)['host'], 'cdn.example.com');
    });

    test('ssr', () {
      final inner =
          'ssr.example.com:443:auth_aes128_md5:aes-256-cfb:tls1.2_ticket_auth:'
          '${b64('fake-ssr-pass')}/?obfsparam=${b64('cdn.example.com')}'
          '&protoparam=${b64('12345:fake')}&remarks=${b64('SSR节点')}';
      final proxy = parseProxyUri('ssr://${b64(inner)}')!;
      expect(proxy['type'], 'ssr');
      expect(proxy['server'], 'ssr.example.com');
      expect(proxy['port'], 443);
      expect(proxy['cipher'], 'aes-256-cfb');
      expect(proxy['protocol'], 'auth_aes128_md5');
      expect(proxy['obfs'], 'tls1.2_ticket_auth');
      expect(proxy['password'], 'fake-ssr-pass');
      expect(proxy['name'], 'SSR节点');
    });

    test('vmess base64 JSON + ws + tls', () {
      final json = jsonEncode({
        'v': '2',
        'ps': 'VMess-WS',
        'add': 'vm.example.com',
        'port': '443',
        'id': '11111111-2222-3333-4444-555555555555',
        'aid': '0',
        'scy': 'auto',
        'net': 'ws',
        'type': 'none',
        'host': 'cdn.example.com',
        'path': '/ws-path',
        'tls': 'tls',
        'sni': 'sni.example.com',
      });
      final proxy = parseProxyUri('vmess://${b64(json)}')!;
      expect(proxy['type'], 'vmess');
      expect(proxy['uuid'], '11111111-2222-3333-4444-555555555555');
      expect(proxy['alterId'], 0);
      expect(proxy['tls'], true);
      expect(proxy['servername'], 'sni.example.com');
      expect(proxy['network'], 'ws');
      final ws = proxy['ws-opts']! as Map;
      expect(ws['path'], '/ws-path');
      expect((ws['headers']! as Map)['Host'], 'cdn.example.com');
    });

    test('vless REALITY + flow', () {
      final proxy = parseProxyUri(
        'vless://11111111-2222-3333-4444-555555555555@vl.example.com:443'
        '?encryption=none&security=reality&pbk=FAKEPUBLICKEY123&sid=ab12'
        '&fp=chrome&sni=www.example.com&type=tcp&flow=xtls-rprx-vision#VL-R',
      )!;
      expect(proxy['type'], 'vless');
      expect(proxy['tls'], true);
      expect(proxy['flow'], 'xtls-rprx-vision');
      expect(proxy['servername'], 'www.example.com');
      expect(proxy['client-fingerprint'], 'chrome');
      final reality = proxy['reality-opts']! as Map;
      expect(reality['public-key'], 'FAKEPUBLICKEY123');
      expect(reality['short-id'], 'ab12');
    });

    test('vless ws + grpc + xhttp 传输', () {
      final ws = parseProxyUri(
        'vless://u@a.example.com:443?security=tls&type=ws&path=%2Fws&host=h.example.com#W',
      )!;
      expect(ws['network'], 'ws');
      expect((ws['ws-opts']! as Map)['path'], '/ws');

      final grpc = parseProxyUri(
        'vless://u@a.example.com:443?security=tls&type=grpc&serviceName=svc#G',
      )!;
      expect(grpc['network'], 'grpc');
      expect((grpc['grpc-opts']! as Map)['grpc-service-name'], 'svc');

      final xhttp = parseProxyUri(
        'vless://u@a.example.com:443?security=tls&type=xhttp&path=%2Fx&host=h.example.com&mode=packet-up#X',
      )!;
      expect(xhttp['network'], 'xhttp');
      expect((xhttp['xhttp-opts']! as Map)['mode'], 'packet-up');
    });

    test('trojan ws', () {
      final proxy = parseProxyUri(
        'trojan://fake-trojan-pass@tr.example.com:443?sni=sni.example.com'
        '&type=ws&path=%2Ftr&host=cdn.example.com&allowInsecure=1#TR',
      )!;
      expect(proxy['type'], 'trojan');
      expect(proxy['password'], 'fake-trojan-pass');
      expect(proxy['sni'], 'sni.example.com');
      expect(proxy['skip-cert-verify'], true);
      expect(proxy['network'], 'ws');
    });

    test('hysteria', () {
      final proxy = parseProxyUri(
        'hysteria://hy.example.com:443?auth=fake-auth&peer=sni.example.com'
        '&insecure=1&upmbps=50&downmbps=100&alpn=h3#HY',
      )!;
      expect(proxy['type'], 'hysteria');
      expect(proxy['auth-str'], 'fake-auth');
      expect(proxy['up'], '50 Mbps');
      expect(proxy['down'], '100 Mbps');
      expect(proxy['sni'], 'sni.example.com');
      expect(proxy['skip-cert-verify'], true);
    });

    test('hysteria2 / hy2 + obfs', () {
      final proxy = parseProxyUri(
        'hy2://fake-hy2-pass@hy2.example.com:8443?sni=sni.example.com'
        '&insecure=1&obfs=salamander&obfs-password=fake-obfs&mport=20000-30000#HY2',
      )!;
      expect(proxy['type'], 'hysteria2');
      expect(proxy['password'], 'fake-hy2-pass');
      expect(proxy['port'], 8443);
      expect(proxy['obfs'], 'salamander');
      expect(proxy['obfs-password'], 'fake-obfs');
      expect(proxy['ports'], '20000-30000');
    });

    test('tuic', () {
      final proxy = parseProxyUri(
        'tuic://11111111-2222-3333-4444-555555555555:fake-tuic-pass'
        '@tuic.example.com:443?congestion_control=bbr&udp_relay_mode=native'
        '&alpn=h3&sni=sni.example.com&allow_insecure=1#TUIC',
      )!;
      expect(proxy['type'], 'tuic');
      expect(proxy['uuid'], '11111111-2222-3333-4444-555555555555');
      expect(proxy['password'], 'fake-tuic-pass');
      expect(proxy['congestion-controller'], 'bbr');
      expect(proxy['udp-relay-mode'], 'native');
      expect(proxy['alpn'], ['h3']);
    });

    test('wireguard', () {
      final proxy = parseProxyUri(
        'wireguard://FAKEPRIVATEKEY%3D@wg.example.com:51820'
        '?publickey=FAKEPUBLICKEY%3D&presharedkey=FAKEPSK%3D'
        '&address=10.0.0.2%2F32&mtu=1280&reserved=1%2C2%2C3#WG',
      )!;
      expect(proxy['type'], 'wireguard');
      expect(proxy['private-key'], 'FAKEPRIVATEKEY=');
      expect(proxy['public-key'], 'FAKEPUBLICKEY=');
      expect(proxy['pre-shared-key'], 'FAKEPSK=');
      expect(proxy['ip'], '10.0.0.2/32');
      expect(proxy['mtu'], 1280);
      expect(proxy['reserved'], [1, 2, 3]);
    });

    test('socks5 / http / https', () {
      final socks = parseProxyUri(
        'socks5://fake-user:fake-pass@socks.example.com:1080#SOCKS',
      )!;
      expect(socks['type'], 'socks5');
      expect(socks['username'], 'fake-user');
      expect(socks['password'], 'fake-pass');

      final http = parseProxyUri('http://u:p@http.example.com:8080#HTTP')!;
      expect(http['type'], 'http');
      expect(http.containsKey('tls'), isFalse);

      final https = parseProxyUri('https://u:p@https.example.com:8443#HTTPS')!;
      expect(https['type'], 'http');
      expect(https['tls'], true);
    });

    test('anytls / snell / naive', () {
      final anytls = parseProxyUri(
        'anytls://fake-anytls-pass@any.example.com:443?sni=sni.example.com&insecure=1#ANY',
      )!;
      expect(anytls['type'], 'anytls');
      expect(anytls['password'], 'fake-anytls-pass');
      expect(anytls['sni'], 'sni.example.com');

      final snell = parseProxyUri(
        'snell://fake-psk@snell.example.com:443?version=4&obfs=http&obfs-host=cdn.example.com#SNELL',
      )!;
      expect(snell['type'], 'snell');
      expect(snell['psk'], 'fake-psk');
      expect(snell['version'], 4);
      expect((snell['obfs-opts']! as Map)['mode'], 'http');

      final naive = parseProxyUri(
        'naive+https://fake-user:fake-pass@naive.example.com:443#NAIVE',
      )!;
      expect(naive['type'], 'naive');
      expect(naive['username'], 'fake-user');
      expect(naive['password'], 'fake-pass');
    });

    test('不支持的协议返回 null，坏 URI 抛错且不含凭据', () {
      expect(parseProxyUri('unknownproto://x.example.com:1#A'), isNull);
      expect(
        () => parseProxyUri('trojan://secretpass@:0#A'),
        throwsA(
          predicate(
            (e) => e is FormatException && !e.message.contains('secretpass'),
          ),
        ),
      );
    });
  });

  group('订阅格式识别', () {
    test('Clash YAML：提取节点与分组，原文保留', () {
      const yaml = '''
mixed-port: 7890
proxies:
  - name: HK-01
    type: ss
    server: hk.example.com
    port: 8388
    cipher: aes-256-gcm
    password: fake
  - {name: JP-01, type: trojan, server: jp.example.com, port: 443, password: fake}
proxy-groups:
  - name: 节点选择
    type: select
    proxies:
      - HK-01
      - JP-01
      - DIRECT
  - name: 自动
    type: url-test
    proxies: [HK-01, JP-01]
rules:
  - MATCH,节点选择
''';
      final parsed = parseSubscription(yaml);
      expect(parsed.format, SubscriptionFormat.clashYaml);
      expect(parsed.nodes.map((n) => n.name), ['HK-01', 'JP-01']);
      expect(parsed.nodes.map((n) => n.type), ['ss', 'trojan']);
      expect(parsed.groups.length, 2);
      expect(parsed.groups.first.members, ['HK-01', 'JP-01', 'DIRECT']);
      expect(parsed.groups.last.members, ['HK-01', 'JP-01']);
      expect(parsed.isUsable, isTrue);
    });

    test('Base64 URI 列表', () {
      final content = b64(
        'trojan://fake@a.example.com:443#A\n'
        'hy2://fake@b.example.com:443#B\n',
      );
      final parsed = parseSubscription(content);
      expect(parsed.format, SubscriptionFormat.base64UriList);
      expect(parsed.nodes.length, 2);
      expect(parsed.skippedCount, 0);
    });

    test('明文 URI 列表：坏行跳过计数、重名去重', () {
      final parsed = parseSubscription(
        'trojan://fake@a.example.com:443#同名\n'
        'trojan://fake@b.example.com:443#同名\n'
        'not-a-uri-line\n'
        'unknownproto://x.example.com:1#X\n',
      );
      expect(parsed.format, SubscriptionFormat.plainUriList);
      expect(parsed.nodes.map((n) => n.name), ['同名', '同名 #2']);
      expect(parsed.skippedCount, 2);
      expect(parsed.groups.first.name, selectGroupName);
    });

    test('URI 型生成完整配置', () {
      final parsed = parseSubscription('trojan://fake@a.example.com:443#节点A');
      final config = parsed.buildConfig(mode: 'global');
      expect(config, contains('mixed-port: 7890'));
      expect(config, contains("bind-address: 127.0.0.1"));
      expect(config, contains('mode: global'));
      expect(config, contains('enable: false')); // tun 关闭（本地代理）
      expect(config, contains('type: select'));
      expect(config, contains('type: url-test'));
      expect(config, contains('GEOIP,CN,DIRECT'));
      expect(config, contains('MATCH,$selectGroupName'));
      expect(config, contains('节点A'));
    });
  });

  group('YAML 注入', () {
    test('覆盖已有同名键并移除 external-controller/secret', () {
      const yaml = '''
port: 7890
socks-port: 7891
mixed-port: 7892
allow-lan: true
mode: global
external-controller: 127.0.0.1:9090
secret: fake-secret
tun:
  enable: true
  stack: system
dns:
  enable: false
proxies:
  - name: HK-01
    type: ss
    server: hk.example.com
    port: 8388
    cipher: aes-256-gcm
    password: fake
proxy-groups:
  - name: 节点选择
    type: select
    proxies: [HK-01]
rules:
  - MATCH,节点选择
''';
      final injected = injectClashConfig(yaml, mode: 'rule');
      // 注入值唯一出现
      expect('mixed-port: 7890'.allMatches(injected).length, 1);
      expect(injected, contains('mode: rule'));
      expect(injected, isNot(contains('mode: global')));
      expect(injected, contains('allow-lan: false'));
      expect(injected, isNot(contains('external-controller')));
      expect(injected, isNot(contains('fake-secret')));
      expect(injected, isNot(contains('socks-port')));
      expect(injected, isNot(contains('stack: system')));
      // 订阅自带内容保留
      expect(injected, contains('HK-01'));
      expect(injected, contains('MATCH,节点选择'));
      // tun 关闭
      expect(injected, contains('tun:\n  enable: false'));
    });

    test('剥离订阅 geox/geo 自动更新，注入 geo-auto-update: false', () {
      const yaml = '''
geodata-mode: true
geo-auto-update: true
geo-update-interval: 24
geox-url:
  geoip: https://example.com/geoip.dat
  geosite: https://example.com/geosite.dat
proxies:
  - name: A
    type: ss
    server: a.example.com
    port: 1
    cipher: aes-128-gcm
rules:
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,DIRECT
''';
      final injected = injectClashConfig(yaml);
      expect(injected, isNot(contains('geox-url')));
      expect(injected, isNot(contains('example.com/geoip.dat')));
      expect(injected, isNot(contains('geodata-mode')));
      expect(injected, contains('geo-auto-update: false'));
      expect('geo-auto-update'.allMatches(injected).length, 1);
      // 规则本身保留（靠内置 geodata 命中，不靠下载）。
      expect(injected, contains('GEOSITE,cn,DIRECT'));
      expect(injected, contains('GEOIP,CN,DIRECT'));
    });

    test('订阅 dns 已启用时原样保留，不注入自备 dns', () {
      const yaml = '''
dns:
  enable: true
  enhanced-mode: fake-ip
  proxy-server-nameserver:
    - https://example.com/dns-query
  nameserver-policy:
    "+.example.com": https://example.com/dns-query
proxies:
  - name: A
    type: vless
    server: us.example.com
    port: 443
rules:
  - MATCH,DIRECT
''';
      final injected = injectClashConfig(yaml);
      expect(injected, contains('proxy-server-nameserver'));
      expect(injected, contains('nameserver-policy'));
      expect(injected, contains('enhanced-mode: fake-ip'));
      // 自备 dns 的标志不应出现（只保留订阅那一份）。
      expect('enhanced-mode: normal'.allMatches(injected).length, 0);
      expect('dns:'.allMatches(injected).length, 1);
    });

    test('无订阅 dns 时注入的 proxy-server-nameserver 为 DoH', () {
      const yaml = '''
proxies:
  - name: A
    type: vless
    server: us.example.com
    port: 443
rules:
  - MATCH,DIRECT
''';
      final injected = injectClashConfig(yaml);
      expect(injected, contains('proxy-server-nameserver'));
      expect(injected, contains('https://dns.alidns.com/dns-query'));
      expect(injected, isNot(contains('proxy-server-nameserver:\n    - 223')));
    });

    test('顶格列表块随被移除键一起移除', () {
      const yaml = '''
dns:
  nameserver:
  - 8.8.8.8
  - 1.1.1.1
proxies:
  - name: A
    type: ss
    server: a.example.com
    port: 1
    cipher: aes-128-gcm
    password: fake
''';
      final injected = injectClashConfig(yaml);
      expect(injected, isNot(contains('8.8.8.8')));
      expect(injected, contains('name: A'));
    });
  });

  group('subscription-userinfo 与名称', () {
    test('解析流量与到期', () {
      final info = parseSubscriptionUserInfo(
        'upload=1024; download=2048; total=107374182400; expire=1893456000',
      )!;
      expect(info.upload, 1024);
      expect(info.download, 2048);
      expect(info.used, 3072);
      expect(info.total, 107374182400);
      expect(info.expireDate!.year, 2030);
      expect(parseSubscriptionUserInfo(null), isNull);
      expect(parseSubscriptionUserInfo(''), isNull);
    });

    test('profile-title base64 与 content-disposition', () {
      expect(
        subscriptionNameFromHeaders({'profile-title': 'base64:${b64('我的机场')}'}),
        '我的机场',
      );
      expect(
        subscriptionNameFromHeaders({
          'content-disposition':
              "attachment; filename*=UTF-8''%E6%9C%BA%E5%9C%BA.yaml",
        }),
        '机场',
      );
      expect(
        subscriptionNameFromHeaders({
          'content-disposition': 'attachment; filename="sub.yaml"',
        }),
        'sub',
      );
    });
  });
  group('YAML 节点/分组提取（provider 型订阅）', () {
    test('use 分组标记 usesProviders，本地节点去重', () {
      const yaml =
          'proxies:\n'
          '  - {name: info, type: ss, server: a, port: 1, cipher: aes-128-gcm, password: x}\n'
          '  - {name: info, type: ss, server: a, port: 1, cipher: aes-128-gcm, password: x}\n'
          'proxy-providers:\n'
          '  ikuuu:\n'
          '    type: http\n'
          '    url: https://example.com/sub\n'
          '    path: ./providers/ikuuu.yaml\n'
          'proxy-groups:\n'
          '  - name: select-group\n'
          '    type: select\n'
          '    use: [ikuuu]\n'
          '  - name: auto-group\n'
          '    type: url-test\n'
          '    use: [ikuuu]\n'
          'rules:\n'
          '  - MATCH,select-group\n';
      final parsed = parseSubscription(yaml);
      expect(parsed.hasProxyProviders, isTrue);
      expect(parsed.nodes.length, 1);
      expect(parsed.groups.length, 2);
      expect(parsed.groups.every((g) => g.usesProviders), isTrue);
    });

    test('flow proxies 全量提取不丢节点', () {
      final buffer = StringBuffer('proxies:\n');
      for (var i = 1; i <= 30; i++) {
        buffer.writeln(
          '  - {name: node$i, type: vless, server: s$i, port: 443}',
        );
      }
      final parsed = parseSubscription(buffer.toString());
      expect(parsed.nodes.length, 30);
    });
  });
}
