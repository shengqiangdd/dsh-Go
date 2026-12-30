import 'package:dsh_app/runtime/container_update.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> offer(int sequence, String version, {String baseId = 'a'}) => {
  'sequence': sequence,
  'runtimeVersion': version,
  'dshVersion': '0.3.0',
  'nodeVersion': '24.22.3',
  'baseId': baseId * 64,
  'ubuntuVersion': '24.04.5',
  'base': {'name': 'base-arm64-v8a-$version.tar.xz', 'size': 10, 'sha256': 'b' * 64},
  'engine': {'name': 'engine-arm64-v8a-$version.tar.xz', 'size': 20, 'sha256': 'c' * 64},
};

void main() {
  test('parses a container feed and skips malformed offers', () {
    final feed = ContainerUpdateFeed.tryParse({
      'schema': 1,
      'abi': 'arm64-v8a',
      'offers': [
        offer(1, 'v1'),
        {'sequence': 2, 'runtimeVersion': 'bad'},
      ],
    });
    expect(feed, isNotNull);
    expect(feed!.offers.single.runtimeVersion, 'v1');
    expect(feed.offers.single.base.name, 'base-arm64-v8a-v1.tar.xz');
  });

  test('selects the newest offer above the local sequence and may change base', () {
    final feed = ContainerUpdateFeed.tryParse({
      'schema': 1,
      'abi': 'arm64-v8a',
      'offers': [offer(3, 'v3', baseId: 'd'), offer(2, 'v2', baseId: 'b'), offer(1, 'v1')],
    })!;
    expect(
      selectContainerUpdate(feed, abi: 'arm64-v8a', lastSequence: 1, installedVersion: 'v2')!.runtimeVersion,
      'v3',
    );
    expect(
      selectContainerUpdate(feed, abi: 'arm64-v8a', lastSequence: 1, installedVersion: 'v3')!.runtimeVersion,
      'v2',
    );
    expect(selectContainerUpdate(feed, abi: 'arm64-v8a', lastSequence: 3, installedVersion: 'v1'), isNull);
    expect(selectContainerUpdate(feed, abi: 'x86_64', lastSequence: 0, installedVersion: null), isNull);
  });

  test('beta channel uses its own feed while archives stay in the abi directory', () {
    expect(containerUpdateFeedUri('arm64-v8a').path, '/container/arm64-v8a/update.json');
    expect(containerUpdateFeedUri('arm64-v8a', channel: 'beta').path, '/container/arm64-v8a/beta/update.json');
    expect(containerUpdateArchiveUri('arm64-v8a', 'base.tar.xz').path, '/container/arm64-v8a/base.tar.xz');
  });
}
