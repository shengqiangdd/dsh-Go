import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';

/// Last successful session rows, so the drawer can paint while the engine is
/// still starting. Display-only and bounded; the live list replaces it.
abstract final class SessionListCache {
  static const _prefix = 'session.list.cache.';
  static const _maxRows = 100;
  static const _maxChars = 512 * 1024;
  static const _maxAge = Duration(days: 7);

  static String _key(HostRef host, String? identity) =>
      '$_prefix${host.encode()}${identity == null ? '' : '.$identity'}';

  static Future<List<SessionSummary>?> read(HostRef host, String? identity) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // The startup read has no connection identity yet; the write keeps a
      // host-only copy for it.
      final raw =
          prefs.getString(_key(host, identity)) ?? (identity == null ? null : prefs.getString(_key(host, null)));
      if (raw == null || raw.length > _maxChars) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final at = decoded['at'];
      final stored = decoded['rows'];
      if (at is! int || stored is! List) return null;
      if (DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(at)) > _maxAge) return null;
      final rows = [
        for (final item in stored)
          if (item is Map) SessionSummary.fromJson(item),
      ].where((row) => row.sessionId.isNotEmpty).toList(growable: false);
      return rows.isEmpty ? null : rows;
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(HostRef host, String? identity, Iterable<SessionSummary> rows) async {
    try {
      final raw = jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'rows': [
          for (final row in rows.take(_maxRows))
            if (!row.blank && !row.isSubagent) row.raw,
        ],
      });
      if (raw.length > _maxChars) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key(host, identity), raw);
      if (identity != null) await prefs.setString(_key(host, null), raw);
    } catch (_) {
      // Display cache is best-effort; the live list is authoritative.
    }
  }
}
