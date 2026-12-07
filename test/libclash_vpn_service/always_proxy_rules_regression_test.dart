import 'package:flutter_test/flutter_test.dart';
import 'package:libclash_vpn_service/src/kernel_config.dart';

/// 「规则模式下社媒/AI 强制走代理」的回归测试。
///
/// 守的是什么：真机反馈「规则模式下领英 / TikTok / ChatGPT 打不开，切全局才行」。
/// 根因是订阅规则把这些站点判成直连（兜底组被选成直连、`DOMAIN-SUFFIX,cn`、
/// `GEOIP,CN` 等）。客户端必须在规则最前面插入强制代理规则，且：
///   1. 目标分组必须是**能到达真实节点的代理选择器**（不能指到直连/拦截/兜底）；
///   2. 覆盖清单要全，且新增平台时这里必须有断言（否则下次又漏）；
///   3. 幂等、不重复、不误删无关规则；
///   4. 国内可直连的 AI 平台**不能**被误伤成走代理。
void main() {
  Map<String, dynamic> config(List<Map<String, dynamic>> groups) => {
    'proxies': [
      {'name': 'node', 'type': 'ss'},
    ],
    'proxy-groups': groups,
    'rules': ['MATCH,DIRECT'],
  };
  Map<String, dynamic> makeGroup(String name, List<String> members,
          {String type = 'select'}) =>
      {'name': name, 'type': type, 'proxies': members};

  group('目标分组选择', () {
    test('跳过只能直连/不可达的分组，选真正的代理分组', () {
      final c = config([
        makeGroup('Local', ['DIRECT', 'REJECT']),
        makeGroup('Missing', ['unknown']),
        makeGroup('Proxy', ['node']),
      ]);
      expect(alwaysProxyRuleTarget(c), 'Proxy');
      injectAlwaysProxyRules(c, []);
      expect((c['rules'] as List).contains('DOMAIN-SUFFIX,linkedin.com,Proxy'),
          isTrue);
    });

    test('优先按常见主选择器名字（🚀 节点选择），而不是配置里的第一个 select', () {
      final c = config([
        // 直连分组排在最前：按"第一个 select"会挑错，必须按语义名字挑
        makeGroup('🎯 全球直连', ['DIRECT', '🚀 节点选择']),
        makeGroup('🚀 节点选择', ['node']),
      ]);
      expect(alwaysProxyRuleTarget(c), '🚀 节点选择');
      injectAlwaysProxyRules(c, []);
      expect((c['rules'] as List).first, 'DOMAIN-SUFFIX,tiktok.com,🚀 节点选择');
    });

    test('名字像直连/拦截/兜底的分组不会被选成目标', () {
      final c = config([
        makeGroup('直连组', ['node']),
        makeGroup('广告拦截', ['node']),
        makeGroup('🐟 漏网之鱼', ['node']),
        makeGroup('Proxy', ['node']),
      ]);
      expect(alwaysProxyRuleTarget(c), 'Proxy');
    });

    test('嵌套分组与环依赖不会死循环', () {
      final c = config([
        makeGroup('cycle', ['cycle']),
        makeGroup('Proxy', ['Auto']),
        {'name': 'Auto', 'type': 'url-test', 'proxies': ['node']},
      ]);
      expect(alwaysProxyRuleTarget(c), 'Proxy');
    });

    test('provider-only 选择器也可作为目标', () {
      final c = config([
        {
          'name': 'Provider',
          'type': 'select',
          'use': ['sub'],
        },
      ]);
      c['proxy-providers'] = {
        'sub': {'type': 'http'},
      };
      expect(alwaysProxyRuleTarget(c), 'Provider');
    });

    test('全是直连路径时不硬造目标（宁可不修，也不能改坏配置）', () {
      final c = config([
        makeGroup('Local', ['DIRECT']),
      ]);
      injectAlwaysProxyRules(c, []);
      expect(c['rules'], ['MATCH,DIRECT']);
    });
  });

  group('覆盖清单', () {
    test('清单本身干净：小写、无协议/通配符/前导点、无重复', () {
      expect(kAlwaysProxyDomainSuffixes, isNotEmpty);
      expect(kAlwaysProxyDomainSuffixes.toSet().length,
          kAlwaysProxyDomainSuffixes.length,
          reason: '清单里有重复域名');
      for (final d in kAlwaysProxyDomainSuffixes) {
        expect(d, d.trim().toLowerCase(), reason: '$d 不是小写/带空白');
        expect(d.contains('://'), isFalse, reason: '$d 不该带协议');
        expect(d.contains('*'), isFalse, reason: '$d 不该带通配符');
        expect(d.startsWith('.'), isFalse, reason: '$d 不该带前导点');
        expect(d.contains(' '), isFalse, reason: '$d 不该含空格');
      }
    });

    test('每个域名都生成一条 DOMAIN-SUFFIX 规则，数量与清单一致', () {
      final c = config([
        makeGroup('Proxy', ['node']),
      ]);
      injectAlwaysProxyRules(c, []);
      final rules = List<dynamic>.from(c['rules'] as List);
      final injected = rules.take(kAlwaysProxyDomainSuffixes.length).toList();
      expect(injected.length, kAlwaysProxyDomainSuffixes.length);
      for (var i = 0; i < kAlwaysProxyDomainSuffixes.length; i++) {
        expect(injected[i], 'DOMAIN-SUFFIX,${kAlwaysProxyDomainSuffixes[i]},Proxy');
      }
      expect(rules.last, 'MATCH,DIRECT', reason: '原有规则必须保留在后面');
    });

    test('用户点名的平台都在覆盖清单里（防止回归时被删掉）', () {
      // 用户明确要求的：TikTok / 领英 / GPT / Gemini / Claude，以及各主流社媒
      const required = <String>[
        'tiktok.com',
        'linkedin.com',
        'openai.com',
        'chatgpt.com',
        'gemini.google',
        'claude.ai',
        'anthropic.com',
        'x.com',
        'twitter.com',
        'facebook.com',
        'instagram.com',
        'whatsapp.com',
        'telegram.org',
        'youtube.com',
        'reddit.com',
        'discord.com',
        'snapchat.com',
        'pinterest.com',
        'twitch.tv',
        'threads.net',
        'bsky.app',
        'perplexity.ai',
        'grok.com',
        'copilot.microsoft.com',
        'midjourney.com',
        'huggingface.co',
        'suno.com',
        'elevenlabs.io',
        'deepseek.com',
        'character.ai',
      ];
      for (final d in required) {
        expect(kAlwaysProxyDomainSuffixes, contains(d),
            reason: '$d 必须在「社媒/AI 强制走代理」清单里');
      }
    });

    test('国内可直连的 AI 平台不进强制代理清单（否则更慢甚至不可用）', () {
      for (final d in kAlwaysDirectCnAiSuffixes) {
        expect(kAlwaysProxyDomainSuffixes, isNot(contains(d)),
            reason: '$d 是国内直连平台，被强制代理会变慢/不可用');
      }
    });

    test('CN AI 域名不会被注入的规则命中（保留订阅原有直连判定）', () {
      final c = config([
        makeGroup('Proxy', ['node']),
      ]);
      injectAlwaysProxyRules(c, []);
      final injected = (c['rules'] as List)
          .take(kAlwaysProxyDomainSuffixes.length)
          .cast<String>();
      bool hits(String domain) => injected.any((rule) {
            final suffix = rule.split(',')[1];
            return domain == suffix || domain.endsWith('.$suffix');
          });
      expect(hits('kimi.moonshot.cn'), isFalse);
      expect(hits('dashscope.aliyuncs.com'), isFalse);
      expect(hits('bigmodel.cn'), isFalse);
    });
  });

  group('注入行为', () {
    test('重复注入保持幂等', () {
      final c = config([
        makeGroup('Proxy', ['node']),
      ]);
      injectAlwaysProxyRules(c, []);
      final first = List<dynamic>.from(c['rules'] as List);
      injectAlwaysProxyRules(c, []);
      expect(c['rules'], first);
      expect(first.length, kAlwaysProxyDomainSuffixes.length + 1);
      expect(first.last, 'MATCH,DIRECT');
    });

    test('清掉订阅里与清单同域名、指向别处的重复规则（避免前后矛盾）', () {
      final c = config([
        makeGroup('Proxy', ['node']),
      ]);
      c['rules'] = [
        'DOMAIN-SUFFIX,linkedin.com,🎯 全球直连',
        'DOMAIN,tiktok.com,🎯 全球直连',
        'DOMAIN-SUFFIX,example.com,🎯 全球直连',
        'MATCH,DIRECT',
      ];
      injectAlwaysProxyRules(c, []);
      final rules = (c['rules'] as List).cast<String>();
      expect(rules.where((r) => r.contains('linkedin.com')).length, 1,
          reason: '同域名只留我们注入的那条');
      expect(rules.where((r) => r.contains('tiktok.com')).length, 1);
      expect(rules, contains('DOMAIN-SUFFIX,example.com,🎯 全球直连'),
          reason: '无关规则不能动');
      expect(rules.last, 'MATCH,DIRECT');
    });

    test('订阅把目标平台写在更宽的直连规则里也不影响：我们排在最前', () {
      final c = config([
        makeGroup('Proxy', ['node']),
        makeGroup('🎯 全球直连', ['DIRECT']),
      ]);
      c['rules'] = [
        'DOMAIN-SUFFIX,google.com,🎯 全球直连',
        'DOMAIN-SUFFIX,cn,🎯 全球直连',
        'GEOIP,CN,🎯 全球直连',
        'MATCH,🐟 漏网之鱼',
      ];
      injectAlwaysProxyRules(c, []);
      final rules = (c['rules'] as List).cast<String>();
      final geminiIdx = rules.indexOf('DOMAIN-SUFFIX,gemini.google,Proxy');
      final googleIdx = rules.indexOf('DOMAIN-SUFFIX,google.com,🎯 全球直连');
      expect(geminiIdx, greaterThanOrEqualTo(0));
      expect(geminiIdx, lessThan(googleIdx),
          reason: '强制代理规则必须在更宽的谷歌直连规则之前');
    });

    test('没有 rules 字段时能安全创建', () {
      final c = <String, dynamic>{
        'proxies': [
          {'name': 'node', 'type': 'ss'},
        ],
        'proxy-groups': [
          {'name': 'Proxy', 'type': 'select', 'proxies': ['node']},
        ],
      };
      injectAlwaysProxyRules(c, []);
      expect((c['rules'] as List).length, kAlwaysProxyDomainSuffixes.length);
    });
  });
}
