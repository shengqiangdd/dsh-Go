// What a plain send does while a turn is running (设置 › 界面 › 生成中直接发送).
// Explicit choices from the send-mode sheet always win; this is only the
// default for tapping send. The default is queue (next turn), not steer.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engine_settings_state.dart';

enum RunningSendDefault { queue, steer, ask }

class RunningSendDefaultController extends Notifier<RunningSendDefault> {
  static const key = 'send.running_default';

  @override
  RunningSendDefault build() {
    unawaited(_load());
    return RunningSendDefault.queue;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(key);
      final stored = name == null ? null : RunningSendDefault.values.asNameMap()[name];
      if (ref.mounted && stored != null) state = stored;
    } catch (_) {
      // No preferences backend (tests) or an unreadable store: next turn.
    }
  }

  Future<void> set(RunningSendDefault value) async {
    state = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, value.name);
    } catch (_) {}
    await _syncHostWebDefault(value);
  }

  /// The Web composer has its own `ui-conversation.busyEnter`; keep it in
  /// step when the host serves that field. Failures stay local to the host
  /// setting and never block the native choice.
  Future<void> _syncHostWebDefault(RunningSendDefault value) async {
    try {
      final settings = ref.read(engineSettingsProvider).value;
      if (settings == null) return;
      const field = FieldRef('ui-conversation', ['busyEnter']);
      if (settings.nodeOf(field) == null) return;
      final editor = ref.read(engineSettingsProvider.notifier).edit(settings);
      await editor.set(field, value == RunningSendDefault.steer ? 'steer' : 'queue');
    } catch (_) {}
  }
}

final runningSendDefaultProvider = NotifierProvider<RunningSendDefaultController, RunningSendDefault>(
  RunningSendDefaultController.new,
);

/// Per-conversation overrides keyed by the agent conversation key; an absent
/// key follows [runningSendDefaultProvider]. Stored as one JSON map so a
/// conversation can be switched without touching the global default.
class RunningSendOverrideController extends Notifier<Map<String, RunningSendDefault>> {
  static const key = 'send.running_overrides';

  @override
  Map<String, RunningSendDefault> build() {
    unawaited(_load());
    return const {};
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null || !ref.mounted) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final names = RunningSendDefault.values.asNameMap();
      state = {
        for (final entry in decoded.entries)
          if (entry.key is String && names[entry.value] != null) entry.key as String: names[entry.value]!,
      };
    } catch (_) {
      // No preferences backend: this run follows the global default.
    }
  }

  Future<void> set(String? conversationKey, RunningSendDefault? value) async {
    if (conversationKey == null || conversationKey.isEmpty) return;
    final next = Map<String, RunningSendDefault>.of(state);
    if (value == null) {
      next.remove(conversationKey);
    } else {
      next[conversationKey] = value;
    }
    state = Map.unmodifiable(next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode({for (final e in next.entries) e.key: e.value.name}));
    } catch (_) {}
  }
}

final runningSendOverrideProvider =
    NotifierProvider<RunningSendOverrideController, Map<String, RunningSendDefault>>(
      RunningSendOverrideController.new,
    );
