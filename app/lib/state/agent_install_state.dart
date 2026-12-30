// Agent installs running on the active Host. Kept here rather than in a page
// so an install outlives the sheet or page that started it (agy is a 100 MB
// download) and every surface listing the agent shows the same progress.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import 'agent_backend_state.dart';
import 'agent_settings_state.dart';
import 'hosts_state.dart';
import 'model_channels_state.dart';

/// What one [AgentInstalls.update] call did. [started] is false when another
/// job already owns this backend or the active Host has no connection.
class AgentUpdateOutcome {
  const AgentUpdateOutcome({this.failure, this.updated = false, this.version, this.latest, this.started = false});

  final String? failure;
  final bool updated;
  final String? version;
  final String? latest;
  final bool started;
}

/// What one [AgentInstalls.install] call did. [started] is false when another
/// job already owns this backend or the active Host has no connection.
class AgentInstallOutcome {
  const AgentInstallOutcome({this.failure, this.started = false});

  final String? failure;
  final bool started;
}

/// By backend id: the installer's latest line, '' before its first.
class AgentInstalls extends Notifier<Map<String, String>> {
  /// The Host these installs run on; one started on another Host no longer
  /// reports here.
  Object _host = Object();

  @override
  Map<String, String> build() {
    ref.watch(activeHostProvider);
    _host = Object();
    return const {};
  }

  bool _stillOn(Object token, HostRef host) =>
      ref.mounted && identical(token, _host) && ref.read(activeHostProvider) == host;

  /// Installs [backend] and looks for it again. [AgentInstallOutcome.started]
  /// is false when another job already owns this backend or the active Host
  /// has no connection; otherwise failure is null when it is there
  /// afterwards, else what went wrong in a line ('' when the Host gave none).
  Future<AgentInstallOutcome> install(AgentBackendInfo backend) async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || state.containsKey(backend.id)) return const AgentInstallOutcome();
    final host = _host;
    final active = ref.read(activeHostProvider);
    void put(String? line) {
      if (!_stillOn(host, active)) return;
      state = line == null ? ({...state}..remove(backend.id)) : {...state, backend.id: line};
    }

    put('');
    String? failure;
    try {
      failure = await installAgentBackend(connection.client, backend.id, onLine: put);
    } catch (error) {
      failure = switch (error) {
        DshRemoteException(code: 'agent-backends/unsupported') => appL10n.agentSettingsUpdateUnsupported(backend.label),
        DshException(:final message) => message,
        _ => '$error',
      };
    }
    put(null);
    if (_stillOn(host, active)) {
      ref.invalidate(agentUpdateCheckProvider(backend.id));
      if (failure == null) ref.invalidate(modelChannelsProvider);
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
    }
    return AgentInstallOutcome(failure: failure, started: true);
  }

  /// Fetches [backend]'s newest tool version and installs it unless already
  /// current. Keeps the same progress slot as an install.
  Future<AgentUpdateOutcome> update(AgentBackendInfo backend) async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || state.containsKey(backend.id)) return const AgentUpdateOutcome();
    final host = _host;
    final active = ref.read(activeHostProvider);
    void put(String? line) {
      if (!_stillOn(host, active)) return;
      state = line == null ? ({...state}..remove(backend.id)) : {...state, backend.id: line};
    }

    put('');
    String? failure;
    AgentInstallResult? result;
    try {
      result = await updateAgentBackend(connection.client, backend.id, onLine: put);
      if (!result.ok) failure = result.tail.isEmpty ? '' : result.tail.last;
    } catch (error) {
      failure = switch (error) {
        DshRemoteException(code: 'agent-backends/unsupported') => appL10n.agentSettingsUpdateUnsupported(backend.label),
        DshException(:final message) => message,
        _ => '$error',
      };
    }
    put(null);
    if (_stillOn(host, active)) {
      ref.invalidate(agentUpdateCheckProvider(backend.id));
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
    }
    if (_stillOn(host, active) && result != null && result.ok && result.updated) {
      ref
          .read(agentLastUpdateProvider.notifier)
          .record(backend.id, from: backend.version, to: result.version ?? result.latest);
    }
    return AgentUpdateOutcome(
      failure: failure,
      updated: result?.updated ?? false,
      version: result?.version,
      latest: result?.latest,
      started: true,
    );
  }
}

final agentInstallsProvider = NotifierProvider<AgentInstalls, Map<String, String>>(AgentInstalls.new);

/// The last successful tool update in this run, per backend. Cleared when the
/// active Host changes, so a remote Host's version never labels the local one.
class AgentLastUpdate {
  const AgentLastUpdate({this.from, this.to, this.at});

  final String? from;
  final String? to;
  final DateTime? at;

  Map<String, Object?> toJson() => {
    'from': from,
    'to': to,
    if (at != null) 'at': at!.millisecondsSinceEpoch,
  };

  static AgentLastUpdate? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final from = raw['from'];
    final to = raw['to'];
    if (to == null || to is! String || (from != null && from is! String)) return null;
    final at = raw['at'];
    return AgentLastUpdate(
      from: from as String?,
      to: to as String?,
      at: at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null,
    );
  }
}

class AgentLastUpdateNotifier extends Notifier<Map<String, AgentLastUpdate>> {
  late HostRef _host;
  Future<void> _writes = Future<void>.value();

  static String prefsKey(HostRef host) => 'agent_last_update.${host.kind.name}.${host.id}';

  @override
  Map<String, AgentLastUpdate> build() {
    _host = ref.watch(activeHostProvider);
    unawaited(_load());
    return const {};
  }

  Future<void> _load() async {
    final host = _host;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey(host));
      if (host != _host || raw == null) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final parsed = <String, AgentLastUpdate>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) continue;
        final value = AgentLastUpdate.fromJson(entry.value);
        if (value != null) parsed[entry.key as String] = value;
      }
      if (host != _host || parsed.isEmpty) return;
      final before = state.length;
      state = {...parsed, ...state};
      if (state.length != before) unawaited(_save());
    } catch (_) {
      // Some test hosts have no SharedPreferences plugin; keep records in memory.
    }
  }

  Future<void> _save() {
    final host = _host;
    final payload = jsonEncode({for (final entry in state.entries) entry.key: entry.value.toJson()});
    _writes = _writes.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (host != _host) return;
        await prefs.setString(prefsKey(host), payload);
      } catch (_) {
        // The in-memory record is still useful when prefs cannot be written.
      }
    });
    return _writes;
  }

  void record(String backend, {String? from, String? to}) {
    if (to == null) return;
    state = {...state, backend: AgentLastUpdate(from: from, to: to, at: DateTime.now())};
    unawaited(_save());
  }
}

final agentLastUpdateProvider =
    NotifierProvider<AgentLastUpdateNotifier, Map<String, AgentLastUpdate>>(AgentLastUpdateNotifier.new);
