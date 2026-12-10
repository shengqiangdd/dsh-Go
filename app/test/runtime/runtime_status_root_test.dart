// Root runtime status wiring: the six fields the native side added must survive
// the map round trip, and an old host that knows nothing about them must still
// parse as "root off" rather than throwing.
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a host that predates root support parses as root off', () {
    final status = RuntimeStatus.fromMap(const {'phase': 'running'});

    expect(status.phase, RuntimePhase.running);
    expect(status.rootRuntimeEnabled, isFalse);
    expect(status.rootRuntimeAvailable, isFalse);
    expect(status.rootRuntimeGranted, isFalse);
    expect(status.rootRuntimeStatus, isNull);
    expect(status.rootRuntimeActive, isFalse);
    expect(status.rootRuntimeFallbackReason, isNull);
  });

  test('a grant survives the launch-diagnostics round trip', () {
    const status = RuntimeStatus(
      phase: RuntimePhase.installed,
      rootRuntimeEnabled: true,
      rootRuntimeAvailable: true,
      rootRuntimeGranted: true,
      rootRuntimeStatus: 'granted',
      rootRuntimeActive: false,
    );

    final back = RuntimeStatus.fromMap(status.launchDiagnostics);

    expect(back.rootRuntimeEnabled, isTrue);
    expect(back.rootRuntimeAvailable, isTrue);
    expect(back.rootRuntimeGranted, isTrue);
    expect(back.rootRuntimeStatus, 'granted');
    expect(back.rootRuntimeActive, isFalse);
    expect(back.rootRuntimeFallbackReason, isNull);
  });

  test('a launch that fell back keeps the reason and the user choice', () {
    const status = RuntimeStatus(
      phase: RuntimePhase.running,
      rootRuntimeEnabled: true,
      rootRuntimeAvailable: true,
      rootRuntimeGranted: false,
      rootRuntimeStatus: 'denied',
      rootRuntimeActive: false,
      rootRuntimeFallbackReason: 'rootPermissionLost',
    );

    final back = RuntimeStatus.fromMap(status.launchDiagnostics);

    expect(back.rootRuntimeEnabled, isTrue, reason: 'the user choice outlives a lost grant');
    expect(back.rootRuntimeGranted, isFalse);
    expect(back.rootRuntimeActive, isFalse);
    expect(back.rootRuntimeFallbackReason, 'rootPermissionLost');
  });

  test('wire values other than true read as false, not as truthy junk', () {
    final status = RuntimeStatus.fromMap(const {
      'phase': 'running',
      'rootRuntimeEnabled': 'true',
      'rootRuntimeGranted': 1,
    });

    expect(status.rootRuntimeEnabled, isFalse);
    expect(status.rootRuntimeGranted, isFalse);
  });
}
