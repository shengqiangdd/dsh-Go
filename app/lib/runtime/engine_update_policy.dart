/// Whether an engine update may be installed right now (docs/design/engine-auto-update.md §4.1).
///
/// A pure function over state the caller already has, so the whole truth table
/// is unit-testable. The caller snapshots again right before stopping the
/// engine: a session may have started while the archive was downloading.
library;

import 'runtime_bridge.dart';

/// The inputs the idle gate reads.
class EngineUpdateGate {
  const EngineUpdateGate({
    required this.phase,
    required this.rootMaintenanceEnabled,
    required this.anySessionRunning,
    required this.longBackgroundTask,
    required this.phoneTaskActive,
    required this.appForeground,
  });

  final RuntimePhase phase;
  final bool rootMaintenanceEnabled;
  final bool anySessionRunning;
  final bool longBackgroundTask;
  final bool phoneTaskActive;
  final bool appForeground;
}

/// Why an engine update cannot run now; null when the phone is idle.
///
/// [EngineUpdateGate.anySessionRunning] must come from the full session list
/// (`SessionsController.allSessions`), not the visible list: hidden subagent
/// sessions count too. A long-running background task (the system keeps the app
/// alive for a turn) and an active phone-control task both mean work is in
/// flight.
String? engineUpdateBlockedReason(EngineUpdateGate gate) {
  if (!gate.appForeground) return 'background';
  if (gate.rootMaintenanceEnabled) return 'root_maintenance';
  if (gate.anySessionRunning) return 'session_running';
  if (gate.longBackgroundTask) return 'long_background_task';
  if (gate.phoneTaskActive) return 'phone_task';
  if (gate.phase == RuntimePhase.installed || gate.phase == RuntimePhase.running) return null;
  return 'runtime_${gate.phase.name}';
}

bool engineUpdateIdle(EngineUpdateGate gate) => engineUpdateBlockedReason(gate) == null;
