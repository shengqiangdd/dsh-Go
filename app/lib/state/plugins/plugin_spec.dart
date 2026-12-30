// What a person may type into the plugin link field, turned into the spec the
// host's `pluginManager/inspect` and `installBundle` take. The host accepts an
// npm name, a Git address or a tarball URL; common page links (npmjs.com,
// github.com/…/tree/…) are rewritten here, before anything is sent.
//
// Kept free of Flutter imports so the rules can be tested as plain Dart.

/// The spec forms a plugin install can take. [npm] is the only one whose
/// registry name is known before the host answers.
enum PluginSpecKind { npm, git, tarball }

class PluginSpec {
  const PluginSpec({required this.kind, required this.spec, required this.name});

  final PluginSpecKind kind;

  /// The exact spec sent to `pluginManager/inspect` and `installBundle`.
  final String spec;

  /// Name to show and to key the install queue by when the host's inspection
  /// returns none (Git and tarball inspections never return one).
  final String name;
}

final _packageName = RegExp(r'^(?:@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$');
final _tarballPath = RegExp(r'\.(?:tgz|tar\.gz)(?:#.*)?$', caseSensitive: false);
final _npmPageHosts = {'npmjs.com', 'www.npmjs.com'};
final _gitShorthand = RegExp(r'^(?:github|gitlab|bitbucket|gist):', caseSensitive: false);
final _gitUrl = RegExp(r'^git(?:\+[a-z]+)?://|^git@[^:]+:', caseSensitive: false);
final _anyScheme = RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false);
final _localPath = RegExp(r'^(?:file|link):|^/|^~|^\.{1,2}(?:[\\/]|$)|^[a-z]:[\\/]', caseSensitive: false);
final _hostedRepoPrefix = RegExp(r'^(?:https?://)?(?:www\.)?(?:github|gitlab|bitbucket)\.com/', caseSensitive: false);
final _refSuffix = RegExp(r'#.*$');

/// The spec [raw] names, or null when it is not something this field installs
/// (empty, a local path, or a URL that is neither a repository nor a tarball).
/// A local file belongs to the import button, not to a link.
PluginSpec? normalizePluginSpec(String raw) {
  var input = raw.trim();
  if (input.isEmpty || _localPath.hasMatch(input)) return null;

  // A shared app link (`dshgo://plugin?url=…`) is just a wrapper around a spec.
  final deep = Uri.tryParse(input);
  if (deep != null && (deep.scheme == 'dshgo' || deep.scheme == 'dsh-go') && deep.host == 'plugin') {
    final url = deep.queryParameters['url']?.trim();
    if (url == null || url.isEmpty || _anyScheme.hasMatch(url) && url.startsWith('dshgo://')) return null;
    return normalizePluginSpec(url);
  }

  // `npm:` is pnpm's way to say "registry, whatever this looks like".
  if (input.toLowerCase().startsWith('npm:')) {
    final inner = input.substring(4).trim();
    final spec = _npmSpec(inner);
    if (spec == null) return null;
    return PluginSpec(kind: PluginSpecKind.npm, spec: inner, name: spec);
  }

  final asUri = Uri.tryParse(input);
  if (asUri != null && _npmPageHosts.contains(asUri.host.toLowerCase())) return _npmPageSpec(input);

  if (_tarballPath.hasMatch(input) && RegExp(r'^https?://', caseSensitive: false).hasMatch(input)) {
    return PluginSpec(kind: PluginSpecKind.tarball, spec: input, name: _tarballName(input));
  }

  if (_gitShorthand.hasMatch(input) || _gitUrl.hasMatch(input)) {
    return PluginSpec(kind: PluginSpecKind.git, spec: input, name: _gitName(input));
  }

  if (_hostedRepoPrefix.hasMatch(input)) return _hostedRepoSpec(input);

  // Any other URL is not a package this field can install. The host refuses
  // it too; refusing here avoids a pointless round trip.
  if (_anyScheme.hasMatch(input)) return null;

  final name = _npmSpec(input);
  return name == null ? null : PluginSpec(kind: PluginSpecKind.npm, spec: input, name: name);
}

/// The registry name in [input] (`name`, `name@range`, `@scope/name@range`), or
/// null when it is not a name the registry accepts. Mirrors the host's rule.
String? _npmSpec(String input) {
  final at = input.indexOf('@', 1);
  final name = at == -1 ? input : input.substring(0, at);
  final range = at == -1 ? null : input.substring(at + 1);
  if (name.isEmpty || name.length > 214 || !_packageName.hasMatch(name)) return null;
  if (range != null && (range.isEmpty || range.contains(RegExp(r'\s')))) return null;
  return name;
}

/// `https://www.npmjs.com/package/name[/v/version]` (scoped names included).
PluginSpec? _npmPageSpec(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null) return null;
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2 || segments.first != 'package') return null;
  var rest = segments.sublist(1);
  final String name;
  if (rest.first.startsWith('@')) {
    if (rest.first.contains('/')) {
      name = rest.first;
      rest = rest.sublist(1);
    } else if (rest.length >= 2) {
      name = '${rest[0]}/${rest[1]}';
      rest = rest.sublist(2);
    } else {
      return null;
    }
  } else {
    name = rest.first;
    rest = rest.sublist(1);
  }
  String? version;
  if (rest.length == 2 && rest.first == 'v') version = rest[1];
  if (rest.isNotEmpty && version == null) return null;
  if (name.length > 214 || !_packageName.hasMatch(name)) return null;
  return PluginSpec(kind: PluginSpecKind.npm, spec: version == null ? name : '$name@$version', name: name);
}

/// `github.com/owner/repo`, its `.git` form, `/tree/<ref>`, `/releases/tag/<tag>`
/// and `commit/<sha>`; GitLab/Bitbucket roots and their `-/tree/<ref>` / `src/<ref>`.
PluginSpec? _hostedRepoSpec(String raw) {
  final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return null;
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2) return null;
  var path = segments;
  String? ref;
  if (host == 'github.com') {
    final rest = segments.sublist(2);
    if (rest.length >= 2 && rest.first == 'tree') {
      ref = rest.sublist(1).join('/');
    } else if (rest.length == 3 && rest[0] == 'releases' && rest[1] == 'tag') {
      ref = rest[2];
    } else if (rest.length == 2 && rest.first == 'commit') {
      ref = rest[1];
    } else if (rest.isNotEmpty) {
      return null;
    }
    path = segments.sublist(0, 2);
  } else if (host == 'gitlab.com') {
    final marker = segments.indexOf('-');
    if (marker != -1) {
      if (marker < 2 ||
          marker + 1 >= segments.length ||
          segments[marker + 1] != 'tree' ||
          marker + 2 >= segments.length) {
        return null;
      }
      ref = segments.sublist(marker + 2).join('/');
      path = segments.sublist(0, marker);
    }
  } else if (host == 'bitbucket.org') {
    final rest = segments.sublist(2);
    if (rest.isNotEmpty) {
      if (rest.first != 'src' || rest.length < 2) return null;
      ref = rest.sublist(1).join('/');
    }
    path = segments.sublist(0, 2);
  } else {
    return null;
  }
  return _repoSpec(host, path, ref);
}

PluginSpec? _repoSpec(String host, List<String> path, String? ref) {
  final repo = path.last.replaceFirst(RegExp(r'\.git$', caseSensitive: false), '');
  final base = [...path.take(path.length - 1), repo].map(Uri.encodeComponent).join('/');
  final cleanRef = ref?.replaceFirst(RegExp(r'\.git$'), '').replaceAll(RegExp(r'^/+|/+$'), '');
  final spec = 'git+https://$host/$base.git${cleanRef == null || cleanRef.isEmpty ? '' : '#$cleanRef'}';
  return PluginSpec(kind: PluginSpecKind.git, spec: spec, name: _gitName('$host/$base.git'));
}

String _tarballName(String spec) {
  final path = Uri.tryParse(spec)?.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? spec;
  return _stripExtension(path, const ['.tar.gz', '.tgz']) ?? 'plugin';
}

String _gitName(String spec) {
  var path = spec.replaceFirst(_refSuffix, '');
  final pathDir = path.indexOf('&path:');
  if (pathDir != -1) path = path.substring(0, pathDir);
  final shorthand = RegExp(r'^[a-z]+:', caseSensitive: false).firstMatch(path);
  if (shorthand != null && !path.toLowerCase().startsWith('http') && !path.toLowerCase().startsWith('git@')) {
    path = path.substring(shorthand.end);
  } else if (path.startsWith('git@')) {
    path = path.substring(path.indexOf(':') + 1);
  } else if (path.contains('://')) {
    path = Uri.tryParse(path)?.path ?? path;
  }
  path = path.replaceAll(RegExp(r'/+$'), '');
  final last = path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '';
  final name = _stripExtension(last, const ['.git']) ?? last;
  return name.isEmpty ? 'plugin' : name;
}

String? _stripExtension(String value, List<String> extensions) {
  final lower = value.toLowerCase();
  for (final extension in extensions) {
    if (lower.endsWith(extension)) return value.substring(0, value.length - extension.length);
  }
  return null;
}
