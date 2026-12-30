import 'dart:convert';

import 'package:dsh_app/state/plugins_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('community market sources cover all presets and persist their keys', () {
    expect(CommunityMarketSource.presets.map((source) => source.id), [
      CommunityMarketSourceId.dshMarketPro,
      CommunityMarketSourceId.dshfind,
      CommunityMarketSourceId.dshOpen,
      CommunityMarketSourceId.awesomeDsh,
      CommunityMarketSourceId.dshMarket,
      CommunityMarketSourceId.dshPluginHub,
      CommunityMarketSourceId.githubTopic,
    ]);
    for (final source in CommunityMarketSource.presets) {
      expect(CommunityMarketSource.byId(source.id).storageKey, source.storageKey);
      expect(CommunityMarketSource.fromStorageKey(source.storageKey)?.id, source.id);
      expect(source.urls, isNotEmpty);
    }
  });

  test('source switch cycles through every preset', () {
    expect(CommunityMarketSource.dshMarketPro.alternate.id, CommunityMarketSourceId.dshfind);
    expect(CommunityMarketSource.dshfind.alternate.id, CommunityMarketSourceId.dshOpen);
    expect(CommunityMarketSource.dshOpen.alternate.id, CommunityMarketSourceId.awesomeDsh);
    expect(CommunityMarketSource.awesomeDsh.alternate.id, CommunityMarketSourceId.dshMarket);
    expect(CommunityMarketSource.dshMarket.alternate.id, CommunityMarketSourceId.dshPluginHub);
    expect(CommunityMarketSource.dshPluginHub.alternate.id, CommunityMarketSourceId.githubTopic);
    expect(CommunityMarketSource.githubTopic.alternate.id, CommunityMarketSourceId.dshMarketPro);
  });

  test('DSH Plugin Hub array is adapted to format 1', () {
    final index = parseCommunityMarketIndex(
      CommunityMarketSourceId.dshPluginHub,
      jsonEncode([
        {
          's': 'dsh-demo',
          'o': 'owner',
          'n': 'dsh-demo',
          'vr': 'v1.2.3',
          'c': 'interface',
          't': ['dsh-plugin', 'demo'],
          'd': 'A demo plugin',
          'r': {'repo': 'owner/dsh-demo', 'npmPackage': 'dsh-demo'},
        },
        {'n': 'bad', 'vr': 'not-a-version'},
      ]),
      Uri.parse('https://api.dsh-plugin.org/plugins.en.json'),
    );
    expect(index.plugins.single.name, 'dsh-demo');
    expect(index.plugins.single.versions.single.version, '1.2.3');
    expect(index.plugins.single.category, 'interface');
    expect(index.plugins.single.author, 'owner');
  });

  test('GitHub topic search becomes installable git entries', () {
    final index = parseCommunityMarketIndex(
      CommunityMarketSourceId.githubTopic,
      jsonEncode({
        'items': [
          {
            'name': 'dsh-plugin-demo',
            'full_name': 'owner/dsh-plugin-demo',
            'default_branch': 'main',
            'html_url': 'https://github.com/owner/dsh-demo',
            'description': 'A GitHub plugin',
            'owner': {'login': 'owner'},
            'topics': ['dsh-plugin', 'demo'],
            'pushed_at': '2026-12-20T10:00:00Z',
          },
        ],
      }),
      Uri.parse('https://api.github.com/search/repositories'),
    );
    final plugin = index.plugins.single;
    expect(plugin.name, 'owner/dsh-plugin-demo');
    expect(plugin.latest.source, isA<MarketGitSource>());
    expect((plugin.latest.source as MarketGitSource).commit, 'main');
    expect(plugin.latest.installTarget(plugin.name).spec, 'git+https://github.com/owner/dsh-plugin-demo.git#main');
  });
}
