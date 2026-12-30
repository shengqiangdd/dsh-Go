import 'package:dsh_app/runtime/engine_update.dart';
import 'package:flutter_test/flutter_test.dart';

String _feed({String abi = 'arm64-v8a', Object? schema = 1, Object? offers}) =>
    '{"schema": $schema, "abi": "$abi", "offers": ${offers ?? _offers()}}';

String _offers() =>
    '[{"sequence": 7, "runtimeVersion": "r16-dsh0.3.1", "dshVersion": "0.3.1", '
    '"nodeVersion": "24.22.3", "baseId": "${'a' * 64}", "ubuntuVersion": "24.04.5", '
    '"archive": {"name": "engine-arm64-v8a-r16.tar.xz", "size": 123, "sha256": "${'b' * 64}"}}]';

void main() {
  test('parses an offer and its archive', () {
    final feed = EngineUpdateFeed.parse(_feed())!;
    expect(feed.abi, 'arm64-v8a');
    final offer = feed.offers.single;
    expect(offer.sequence, 7);
    expect(offer.runtimeVersion, 'r16-dsh0.3.1');
    expect(offer.archiveName, 'engine-arm64-v8a-r16.tar.xz');
    expect(offer.archiveSize, 123);
  });

  test('malformed offers are skipped, a malformed feed is null', () {
    final feed = EngineUpdateFeed.parse(_feed(offers: '[{"sequence": "7"}, ${_offers().substring(1)}'))!;
    expect(feed.offers.map((o) => o.sequence), [7]);
    expect(EngineUpdateFeed.parse('not json'), isNull);
    expect(EngineUpdateFeed.parse(_feed(schema: 2)), isNull);
    expect(EngineUpdateFeed.parse(_feed(abi: '')), isNull);
  });

  test('selects the newest sequence for this abi and base only', () {
    final feed = EngineUpdateFeed.parse(_feed(offers: '''[
      ${_offers().substring(1, _offers().length - 1)},
      {"sequence": 9, "runtimeVersion": "other-base", "dshVersion": "0.3.1", "nodeVersion": "24.22.3",
       "baseId": "${'c' * 64}", "ubuntuVersion": "24.04.5",
       "archive": {"name": "e.tar.xz", "size": 1, "sha256": "${'d' * 64}"}},
      {"sequence": 8, "runtimeVersion": "newer", "dshVersion": "0.3.1", "nodeVersion": "24.22.3",
       "baseId": "${'a' * 64}", "ubuntuVersion": "24.04.5",
       "archive": {"name": "e.tar.xz", "size": 1, "sha256": "${'d' * 64}"}}
    ]'''))!;
    final picked = selectEngineUpdate(feed, abi: 'arm64-v8a', baseId: 'a' * 64, lastSequence: 0)!;
    expect(picked.sequence, 8);
    expect(selectEngineUpdate(feed, abi: 'arm64-v8a', baseId: 'a' * 64, lastSequence: 8), isNull);
    expect(selectEngineUpdate(feed, abi: 'x86_64', baseId: 'a' * 64, lastSequence: 0), isNull);
  });

  test('the feed URL is per abi', () {
    expect(engineUpdateFeedUri('arm64-v8a').toString(), 'https://dl.chimneys.ai/engine/arm64-v8a/update.json');
  });

  test('an offer round-trips through its stored JSON', () {
    final offer = EngineUpdateFeed.parse(_feed())!.offers.single;
    final again = EngineUpdateOffer.tryParse(offer.toJson())!;
    expect(again.sequence, offer.sequence);
    expect(again.runtimeVersion, offer.runtimeVersion);
    expect(again.baseId, offer.baseId);
    expect(again.archiveName, offer.archiveName);
    expect(again.archiveSize, offer.archiveSize);
    expect(again.archiveSha256, offer.archiveSha256);
  });
}
