// Last few install specs per plugin, used by the bundle sheet's rollback
// action. A rollback installs the previous spec through the normal install
// queue, so host checks, progress and restart offers still apply.

import 'package:shared_preferences/shared_preferences.dart';

abstract final class PluginInstallHistory {
  static const _prefix = 'plugin.install_history.';
  static const _limit = 5;

  static Future<List<String>> specs(String name) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList('$_prefix$name') ?? const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> record(String name, String spec) async {
    if (name.isEmpty || spec.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = [...?prefs.getStringList('$_prefix$name')]
        ..remove(spec)
        ..insert(0, spec);
      if (list.length > _limit) list.removeRange(_limit, list.length);
      await prefs.setStringList('$_prefix$name', list);
    } catch (_) {
      // No preferences backend: rollback history is best-effort.
    }
  }
}
