// The desktop host is HostKind.computer('this'), not HostKind.local. Once its
// own DSH is running, the plugin's 「网页界面」 must use that loopback entry
// instead of telling the person to connect to 「这台电脑」.
import 'package:dsh_app/desktop/dsh_presence.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/web/dsh_web_launcher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FixedHost extends ActiveHostController {
  @override
  HostRef build() => HostRef.thisComputer;
}

class _Presence extends DshPresenceController {
  _Presence(this.value);
  final DshPresence value;

  @override
  Future<DshPresence?> build() async => value;

  @override
  Future<void> start() async {}

  @override
  Future<void> install() async {}
}

Future<ProviderContainer> _container(DshPresence presence) async {
  final container = ProviderContainer(
    overrides: [
      activeHostProvider.overrideWith(_FixedHost.new),
      hostNameProvider.overrideWith((ref, host) => 'This PC'),
      dshPresenceProvider.overrideWith(() => _Presence(presence)),
    ],
  );
  addTearDown(container.dispose);
  await container.read(dshPresenceProvider.future);
  return container;
}

void main() {
  test('this computer opens its own DSH Web once the engine reports a loopback entry', () async {
    final container = await _container(
      const DshPresence(installed: true, running: true, port: 43123, token: 'launch-token'),
    );
    final access = container.read(dshWebAccessProvider);
    expect(access, isA<ComputerDshWeb>());
    final computer = access as ComputerDshWeb;
    expect(computer.url.toString(), 'http://127.0.0.1:43123/?token=launch-token');
    expect(computer.hostName, 'This PC');
  });

  test('a stopped desktop engine says the engine is not running, not that the computer is unconnected', () async {
    final container = await _container(const DshPresence(installed: true, running: false));
    final access = container.read(dshWebAccessProvider);
    expect(access, isA<NoDshWeb>());
    expect((access as NoDshWeb).reason, appL10n.webEngineNotRunning);
  });

  test('the host answer keeps the port and token it needs to open the page', () {
    final presence = DshPresence.fromJson({
      'installed': true,
      'version': '0.3.0-rc.5',
      'running': true,
      'port': 43123,
      'token': 'launch-token',
    });
    expect((presence.installed, presence.running, presence.port, presence.token), (true, true, 43123, 'launch-token'));
    expect(presence.usable, isTrue);
  });
}
