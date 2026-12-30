import 'package:dsh_app/state/plugins/plugin_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('records newest specs, dedupes and caps history', () async {
    for (var i = 1; i <= 7; i++) {
      await PluginInstallHistory.record('demo', 'demo@$i');
    }
    await PluginInstallHistory.record('demo', 'demo@7');
    final specs = await PluginInstallHistory.specs('demo');
    expect(specs, ['demo@7', 'demo@6', 'demo@5', 'demo@4', 'demo@3']);
  });
}
