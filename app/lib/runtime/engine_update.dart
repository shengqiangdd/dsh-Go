/// Engine-layer updates (docs/design/engine-auto-update.md).
///
/// An engine update replaces only the paths in Kotlin's `ENGINE_PATHS` (DSH,
/// Node, the bridge, `etc/dsh-app`). The base layer — Ubuntu, Python and the
/// user's packages — stays what the APK shipped. It is not npm's latest
/// `@deepseek-ai/dsh`: an offer is only published after the runtime patches
/// were rebased for that DSH version and the layered build passed.
library;

import 'dart:convert';

import '../update/update_config.dart';

const engineUpdateFeedSchema = 1;

final _engineVersionPattern = RegExp(r'^[A-Za-z0-9._-]+$');
final _engineSha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final _engineAssetPattern = RegExp(r'^[A-Za-z0-9._-]+\.tar\.xz$');

/// `https://dl.chimneys.ai/engine/<abi>/update.json`.
Uri engineUpdateFeedUri(String abi) => Uri.parse('$updateDownloadOrigin/engine/$abi/update.json');

/// `https://dl.chimneys.ai/engine/<abi>/<archive name>`.
Uri engineUpdateArchiveUri(String abi, String name) => Uri.parse('$updateDownloadOrigin/engine/$abi/$name');

/// One offer in an engine feed. [sequence] is the only orderable number;
/// [runtimeVersion] is a content hash and must never be compared by size.
class EngineUpdateOffer {
  const EngineUpdateOffer({
    required this.sequence,
    required this.runtimeVersion,
    required this.dshVersion,
    required this.nodeVersion,
    required this.baseId,
    required this.ubuntuVersion,
    required this.archiveName,
    required this.archiveSize,
    required this.archiveSha256,
    this.notes = '',
    this.publishedAt,
  });

  final int sequence;
  final String runtimeVersion;
  final String dshVersion;
  final String nodeVersion;
  final String baseId;
  final String ubuntuVersion;
  final String archiveName;
  final int archiveSize;
  final String archiveSha256;
  final String notes;
  final DateTime? publishedAt;

  /// The feed shape, for the pending offer stored across process restarts.
  Map<String, Object?> toJson() => {
    'sequence': sequence,
    'runtimeVersion': runtimeVersion,
    'dshVersion': dshVersion,
    'nodeVersion': nodeVersion,
    'baseId': baseId,
    'ubuntuVersion': ubuntuVersion,
    'archive': {'name': archiveName, 'size': archiveSize, 'sha256': archiveSha256},
    if (notes.isNotEmpty) 'notes': notes,
    if (publishedAt != null) 'publishedAt': publishedAt!.toUtc().toIso8601String(),
  };

  static EngineUpdateOffer? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final sequence = raw['sequence'];
    final runtimeVersion = raw['runtimeVersion'];
    final dshVersion = raw['dshVersion'];
    final nodeVersion = raw['nodeVersion'];
    final baseId = raw['baseId'];
    final ubuntuVersion = raw['ubuntuVersion'];
    final archive = raw['archive'];
    if (sequence is! int || sequence <= 0) return null;
    if (runtimeVersion is! String || !_engineVersionPattern.hasMatch(runtimeVersion)) return null;
    if (dshVersion is! String || dshVersion.isEmpty) return null;
    if (nodeVersion is! String || nodeVersion.isEmpty) return null;
    if (baseId is! String || !_engineSha256Pattern.hasMatch(baseId)) return null;
    if (ubuntuVersion is! String || ubuntuVersion.isEmpty) return null;
    if (archive is! Map) return null;
    final name = archive['name'];
    final size = archive['size'];
    final sha256 = archive['sha256'];
    if (name is! String || !_engineAssetPattern.hasMatch(name)) return null;
    if (size is! int || size <= 0) return null;
    if (sha256 is! String || !_engineSha256Pattern.hasMatch(sha256)) return null;
    final notes = raw['notes'];
    return EngineUpdateOffer(
      sequence: sequence,
      runtimeVersion: runtimeVersion,
      dshVersion: dshVersion,
      nodeVersion: nodeVersion,
      baseId: baseId,
      ubuntuVersion: ubuntuVersion,
      archiveName: name,
      archiveSize: size,
      archiveSha256: sha256,
      notes: notes is String ? notes : '',
      publishedAt: raw['publishedAt'] is String ? DateTime.tryParse(raw['publishedAt'] as String) : null,
    );
  }
}

/// The engine feed for one ABI. A malformed offer is skipped; a malformed feed
/// (wrong schema, missing abi) is null.
class EngineUpdateFeed {
  const EngineUpdateFeed({required this.abi, required this.offers});

  final String abi;
  final List<EngineUpdateOffer> offers;

  static EngineUpdateFeed? tryParse(Object? raw) {
    if (raw is! Map) return null;
    if (raw['schema'] != engineUpdateFeedSchema) return null;
    final abi = raw['abi'];
    final list = raw['offers'];
    if (abi is! String || abi.isEmpty || list is! List) return null;
    return EngineUpdateFeed(
      abi: abi,
      offers: [for (final item in list) ?EngineUpdateOffer.tryParse(item)],
    );
  }

  /// Decodes a feed body; malformed JSON is null.
  static EngineUpdateFeed? parse(String text) {
    try {
      return tryParse(jsonDecode(text));
    } on FormatException {
      return null;
    }
  }
}

/// The newest offer for this device: same ABI and base, sequence above what was
/// installed. Null when there is nothing to do.
EngineUpdateOffer? selectEngineUpdate(
  EngineUpdateFeed feed, {
  required String abi,
  required String baseId,
  required int lastSequence,
}) {
  if (feed.abi != abi) return null;
  EngineUpdateOffer? best;
  for (final offer in feed.offers) {
    if (offer.baseId != baseId || offer.sequence <= lastSequence) continue;
    if (best == null || offer.sequence > best.sequence) best = offer;
  }
  return best;
}
