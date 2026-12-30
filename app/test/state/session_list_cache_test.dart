import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_list_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('round-trips display rows per host', () async {
    final row = SessionSummary.fromJson({
      'sessionId': 's1',
      'updatedAt': 1798000000000,
      'projections': {
        'asOfSeq': 1,
        'values': {'title': 'Hello'},
      },
    });
    await SessionListCache.write(HostRef.local, null, [row]);
    final read = await SessionListCache.read(HostRef.local, null);
    expect(read, hasLength(1));
    expect(read!.single.sessionId, 's1');
    expect(read.single.title, 'Hello');
  });
}
