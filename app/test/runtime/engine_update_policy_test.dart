import 'package:dsh_app/runtime/engine_update_policy.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

EngineUpdateGate _gate({
  RuntimePhase phase = RuntimePhase.running,
  bool rootMaintenanceEnabled = false,
  bool anySessionRunning = false,
  bool longBackgroundTask = false,
  bool phoneTaskActive = false,
  bool appForeground = true,
}) => EngineUpdateGate(
  phase: phase,
  rootMaintenanceEnabled: rootMaintenanceEnabled,
  anySessionRunning: anySessionRunning,
  longBackgroundTask: longBackgroundTask,
  phoneTaskActive: phoneTaskActive,
  appForeground: appForeground,
);

void main() {
  test('idle only in running or installed', () {
    expect(engineUpdateIdle(_gate()), isTrue);
    expect(engineUpdateIdle(_gate(phase: RuntimePhase.installed)), isTrue);
    for (final phase in [
      RuntimePhase.starting,
      RuntimePhase.stopping,
      RuntimePhase.installing,
      RuntimePhase.error,
      RuntimePhase.notInstalled,
    ]) {
      expect(engineUpdateIdle(_gate(phase: phase)), isFalse, reason: phase.name);
    }
  });

  test('every busy signal blocks', () {
    expect(engineUpdateBlockedReason(_gate(rootMaintenanceEnabled: true)), 'root_maintenance');
    expect(engineUpdateBlockedReason(_gate(anySessionRunning: true)), 'session_running');
    expect(engineUpdateBlockedReason(_gate(longBackgroundTask: true)), 'long_background_task');
    expect(engineUpdateBlockedReason(_gate(phoneTaskActive: true)), 'phone_task');
    expect(engineUpdateBlockedReason(_gate(appForeground: false)), 'background');
  });
}
