// What the 「从链接安装」 field accepts: npm names and npmjs.com pages, Git
// addresses and repository pages, and tarball URLs. Local paths and URLs that
// are neither a repository nor a tarball must be refused before any request.

import 'package:dsh_app/state/plugins/plugin_spec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dshgo://plugin?url= unwraps a shared link', () {
    expect(
      normalizePluginSpec('dshgo://plugin?url=https%3A%2F%2Fgithub.com%2Fowner%2Frepo')!.spec,
      'git+https://github.com/owner/repo.git',
    );
    expect(normalizePluginSpec('dshgo://plugin?url=https://www.npmjs.com/package/dsh-weather')!.spec, 'dsh-weather');
    expect(normalizePluginSpec('dshgo://plugin'), isNull);
  });

  group('npm', () {
    test('name and version', () {
      expect(normalizePluginSpec('dsh-weather')!.spec, 'dsh-weather');
      expect(normalizePluginSpec('dsh-weather@1.2.3')!.spec, 'dsh-weather@1.2.3');
      expect(normalizePluginSpec('@someone/dsh-weather')!.name, '@someone/dsh-weather');
      expect(normalizePluginSpec('@someone/dsh-weather@2.0.0')!.spec, '@someone/dsh-weather@2.0.0');
      expect(normalizePluginSpec('npm:dsh-weather@1.0.0')!.spec, 'dsh-weather@1.0.0');
    });

    test('npmjs.com page links become registry specs', () {
      expect(normalizePluginSpec('https://www.npmjs.com/package/dsh-weather')!.spec, 'dsh-weather');
      final scoped = normalizePluginSpec('https://www.npmjs.com/package/@someone/dsh-weather')!;
      expect(scoped.spec, '@someone/dsh-weather');
      expect(scoped.name, '@someone/dsh-weather');
      expect(
        normalizePluginSpec('https://www.npmjs.com/package/@someone/dsh-weather/v/1.2.3')!.spec,
        '@someone/dsh-weather@1.2.3',
      );
      expect(normalizePluginSpec('https://npmjs.com/package/dsh-weather?activeTab=versions')!.spec, 'dsh-weather');
    });
  });

  group('git', () {
    test('repository pages and shorthand', () {
      expect(normalizePluginSpec('https://github.com/owner/repo')!.spec, 'git+https://github.com/owner/repo.git');
      expect(normalizePluginSpec('github.com/owner/repo')!.spec, 'git+https://github.com/owner/repo.git');
      expect(normalizePluginSpec('https://github.com/owner/repo.git')!.spec, 'git+https://github.com/owner/repo.git');
      expect(
        normalizePluginSpec('https://github.com/owner/repo/tree/main')!.spec,
        'git+https://github.com/owner/repo.git#main',
      );
      expect(
        normalizePluginSpec('https://github.com/owner/repo/releases/tag/v1.2.3')!.spec,
        'git+https://github.com/owner/repo.git#v1.2.3',
      );
      final shorthand = normalizePluginSpec('github:owner/repo#main')!;
      expect(shorthand.spec, 'github:owner/repo#main');
      expect(shorthand.name, 'repo');
      expect(
        normalizePluginSpec('git+https://github.com/owner/repo.git#dev')!.spec,
        'git+https://github.com/owner/repo.git#dev',
      );
    });

    test('GitLab subgroups keep their path', () {
      final spec = normalizePluginSpec('https://gitlab.com/group/sub/repo/-/tree/main')!;
      expect(spec.spec, 'git+https://gitlab.com/group/sub/repo.git#main');
      expect(spec.name, 'repo');
    });
  });

  group('tarball', () {
    test('download links', () {
      const url = 'https://github.com/owner/repo/releases/download/v1.0.0/dsh-plugin-1.0.0.tgz';
      final spec = normalizePluginSpec(url)!;
      expect(spec.kind, PluginSpecKind.tarball);
      expect(spec.spec, url);
      expect(spec.name, 'dsh-plugin-1.0.0');
      expect(normalizePluginSpec('https://example.com/plugin.tar.gz')!.kind, PluginSpecKind.tarball);
    });
  });

  group('invalid', () {
    test('local paths and non-package URLs are refused', () {
      for (final input in [
        '',
        '   ',
        '/sdcard/plugin.tgz',
        './plugin.tgz',
        '../plugin.tgz',
        'file:/sdcard/plugin.tgz',
        'https://example.com/plugin',
        'https://github.com/owner/repo/issues',
        'https://www.npmjs.com/package/',
        'https://www.npmjs.com/package/foo/bar',
        'UPPER',
        'foo bar',
        'foo@',
      ]) {
        expect(normalizePluginSpec(input), isNull, reason: input);
      }
    });
  });
}
