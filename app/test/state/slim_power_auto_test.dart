import 'package:dsh_app/companion/companion_residency.dart';
import 'package:dsh_app/feel/feel.dart';
import 'package:dsh_app/performance/performance_state.dart';
import 'package:dsh_app/state/slim_mode_state.dart';
import 'package:dsh_app/state/slim_power.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AutoOn extends SlimPowerAutoController {
  @override
  bool build() => true;
}

class _TestPerformance extends PerformanceController {
  @override
  PerformanceSnapshot build() {
    ready = Future.value();
    return const PerformanceSnapshot(thermal: {'lightweight': true});
  }

  void setHot(bool hot) {
    state = PerformanceSnapshot(thermal: {'lightweight': hot});
  }
}

class _TestCompanion extends CompanionResidency {
  @override
  CompanionAlwaysOnStatus build() => const CompanionAlwaysOnStatus();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('auto slim applies on thermal pressure and restores afterwards', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          slimPowerAutoProvider.overrideWith(_AutoOn.new),
          performanceProvider.overrideWith(_TestPerformance.new),
          companionResidencyProvider.overrideWith(_TestCompanion.new),
        ],
        child: const MaterialApp(home: SlimPowerAutoHost()),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(tester.element(find.byType(SlimPowerAutoHost)));
    expect(container.read(slimModeProvider).hidden, SlimFeature.values.toSet());
    expect(container.read(performancePrefsProvider).mode, PerformanceMode.light);
    expect(Feel.prefs.value.sounds, isFalse);

    (container.read(performanceProvider.notifier) as _TestPerformance).setHot(false);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(container.read(slimModeProvider).hidden, isEmpty);
    expect(container.read(performancePrefsProvider).mode, PerformanceMode.auto);
    expect(Feel.prefs.value.sounds, isTrue);
  });
}
