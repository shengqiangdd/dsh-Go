import 'package:dsh_app/state/send_behavior_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('a plain send while running queues for the next turn by default', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(runningSendDefaultProvider), RunningSendDefault.queue);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(runningSendDefaultProvider), RunningSendDefault.queue);
  });

  test('choosing steer persists and reloads', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(runningSendDefaultProvider.notifier).set(RunningSendDefault.steer);
    expect(container.read(runningSendDefaultProvider), RunningSendDefault.steer);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(RunningSendDefaultController.key), 'steer');

    final next = ProviderContainer();
    addTearDown(next.dispose);
    next.read(runningSendDefaultProvider);
    await Future<void>.delayed(Duration.zero);
    expect(next.read(runningSendDefaultProvider), RunningSendDefault.steer);
  });

  test('choosing ask each time persists and reloads', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(runningSendDefaultProvider.notifier).set(RunningSendDefault.ask);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(RunningSendDefaultController.key), 'ask');
    final next = ProviderContainer();
    addTearDown(next.dispose);
    next.read(runningSendDefaultProvider);
    await Future<void>.delayed(Duration.zero);
    expect(next.read(runningSendDefaultProvider), RunningSendDefault.ask);
  });

  test('per-conversation override persists and can be cleared', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(runningSendOverrideProvider.notifier);
    await controller.set('agent/session-1', RunningSendDefault.steer);
    expect(container.read(runningSendOverrideProvider)['agent/session-1'], RunningSendDefault.steer);

    final next = ProviderContainer();
    addTearDown(next.dispose);
    next.read(runningSendOverrideProvider);
    await Future<void>.delayed(Duration.zero);
    expect(next.read(runningSendOverrideProvider)['agent/session-1'], RunningSendDefault.steer);

    await next.read(runningSendOverrideProvider.notifier).set('agent/session-1', null);
    expect(next.read(runningSendOverrideProvider), isEmpty);
  });
}
