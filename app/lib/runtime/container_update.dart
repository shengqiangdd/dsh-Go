/// Container (base + engine) update feed, docs/design/container-update.md.
///
/// Unlike the engine feed, a container offer may change `baseId`: it replaces
/// Ubuntu/Python as well as the engine. It is manual and explicit because
/// apt/pip packages outside /root are not carried across.
library;

import 'dart:convert';

import '../update/update_config.dart';

const containerUpdateFeedSchema = 1;

final _containerVersionPattern = RegExp(r'^[A-Za-z0-9._-]+$');
final _containerSha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final _containerAssetPattern = RegExp(r'^[A-Za-z0-9._-]+\.tar\.xz$');

/// `stable` uses the published default path; other channels live under
/// `container/<abi>/<channel>/update.json` and share the same archive directory.
Uri containerUpdateFeedUri(String abi, {String channel = 'stable'}) {
  final path = channel == 'stable' ? 'container/$abi/update.json' : 'container/$abi/$channel/update.json';
  return Uri.parse('$updateDownloadOrigin/$path');
}

Uri containerUpdateArchiveUri(String abi, String name) => Uri.parse('$updateDownloadOrigin/container/$abi/$name');

class ContainerArchive {
  const ContainerArchive({required this.name, required this.size, required this.sha256});

  final String name;
  final int size;
  final String sha256;

  static ContainerArchive? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    final size = raw['size'];
    final sha256 = raw['sha256'];
    if (name is! String || !_containerAssetPattern.hasMatch(name)) return null;
    if (size is! int || size <= 0) return null;
    if (sha256 is! String || !_containerSha256Pattern.hasMatch(sha256)) return null;
    return ContainerArchive(name: name, size: size, sha256: sha256);
  }
}

class ContainerUpdateOffer {
  const ContainerUpdateOffer({
    required this.sequence,
    required this.runtimeVersion,
    required this.dshVersion,
    required this.nodeVersion,
    required this.baseId,
    required this.ubuntuVersion,
    required this.base,
    required this.engine,
    this.notes = '',
    this.publishedAt,
  });

  final int sequence;
  final String runtimeVersion;
  final String dshVersion;
  final String nodeVersion;
  final String baseId;
  final String ubuntuVersion;
  final ContainerArchive base;
  final ContainerArchive engine;
  final String notes;
  final DateTime? publishedAt;

  static ContainerUpdateOffer? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final sequence = raw['sequence'];
    final runtimeVersion = raw['runtimeVersion'];
    final dshVersion = raw['dshVersion'];
    final nodeVersion = raw['nodeVersion'];
    final baseId = raw['baseId'];
    final ubuntuVersion = raw['ubuntuVersion'];
    if (sequence is! int || sequence <= 0) return null;
    if (runtimeVersion is! String || !_containerVersionPattern.hasMatch(runtimeVersion)) return null;
    if (dshVersion is! String || dshVersion.isEmpty) return null;
    if (nodeVersion is! String || nodeVersion.isEmpty) return null;
    if (baseId is! String || !_containerSha256Pattern.hasMatch(baseId)) return null;
    if (ubuntuVersion is! String || ubuntuVersion.isEmpty) return null;
    final base = ContainerArchive.tryParse(raw['base']);
    final engine = ContainerArchive.tryParse(raw['engine']);
    if (base == null || engine == null) return null;
    final notes = raw['notes'];
    return ContainerUpdateOffer(
      sequence: sequence,
      runtimeVersion: runtimeVersion,
      dshVersion: dshVersion,
      nodeVersion: nodeVersion,
      baseId: baseId,
      ubuntuVersion: ubuntuVersion,
      base: base,
      engine: engine,
      notes: notes is String ? notes : '',
      publishedAt: raw['publishedAt'] is String ? DateTime.tryParse(raw['publishedAt'] as String) : null,
    );
  }
}

class ContainerUpdateFeed {
  const ContainerUpdateFeed({required this.abi, required this.offers});

  final String abi;
  final List<ContainerUpdateOffer> offers;

  static ContainerUpdateFeed? tryParse(Object? raw) {
    if (raw is! Map) return null;
    if (raw['schema'] != containerUpdateFeedSchema) return null;
    final abi = raw['abi'];
    final list = raw['offers'];
    if (abi is! String || abi.isEmpty || list is! List) return null;
    return ContainerUpdateFeed(
      abi: abi,
      offers: [for (final item in list) ?ContainerUpdateOffer.tryParse(item)],
    );
  }

  static ContainerUpdateFeed? parse(String text) {
    try {
      return tryParse(jsonDecode(text));
    } on FormatException {
      return null;
    }
  }
}

/// The newest offer above [lastSequence] for this ABI, ignoring the runtime
/// that is already installed. No baseId filter: changing the base is the point.
ContainerUpdateOffer? selectContainerUpdate(
  ContainerUpdateFeed feed, {
  required String abi,
  required int lastSequence,
  required String? installedVersion,
}) {
  if (feed.abi != abi) return null;
  ContainerUpdateOffer? best;
  for (final offer in feed.offers) {
    if (offer.sequence <= lastSequence || offer.runtimeVersion == installedVersion) continue;
    if (best == null || offer.sequence > best.sequence) best = offer;
  }
  return best;
}
