import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/session_list_cache.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LocalHost extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('offline build paints the last session list', () async {
    final row = SessionSummary.fromJson({
      'sessionId': 'cached-1',
      'updatedAt': 1798000000000,
      'projections': {
        'asOfSeq': 1,
        'values': {'title': 'Cached'},
      },
    });
    await SessionListCache.write(HostRef.local, null, [row]);
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(_LocalHost.new),
        readListLiveConnectionProvider.overrideWithValue(null),
        companionSessionFilterProvider.overrideWithValue((_, _) => false),
      ],
    );
    addTearDown(container.dispose);
    final rows = await container.read(sessionsProvider.future);
    expect(rows.single.sessionId, 'cached-1');
    expect(rows.single.title, 'Cached');
  });
}
