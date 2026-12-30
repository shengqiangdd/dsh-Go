// Tests for CLI scan contract v1 on the Flutter side:
// - Stale-While-Revalidate (SWR) instant display + background refresh
// - Two-phase progressive probing (fast -> bounded concurrent per-backend)
// - Slow/failing probe isolation & legacy Host graceful degradation
// - Cooldown-gated auto-refresh vs explicit manual rescan
// - Claude needs-component fix, broken diagnostics, path/source/Off-PATH,
//   built-in custom CLI path override, WSL card + toggle + badges, and
//   DesktopFirstRun real progressive lighting without artificial delay.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/desktop/dsh_presence.dart';
import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/desktop/ui/first_run.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_channel_switch.dart';
import 'package:dsh_app/state/agent_host_state.dart';
import 'package:dsh_app/state/agent_install_state.dart';
import 'package:dsh_app/state/agent_known_state.dart';
import 'package:dsh_app/state/agent_live_state.dart';
import 'package:dsh_app/state/agent_settings_state.dart';
import 'package:dsh_app/state/attachments.dart' show DraftAttachment;
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/engine_settings_state.dart' show EngineSettings, EngineSettingsController, engineSettingsProvider;
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/state/sessions_state.dart' show sessionsProvider;
import 'package:dsh_app/state/settings_state.dart' show settingsProvider;
import 'package:dsh_app/ui/chat/agent_chat_screen.dart';
import 'package:dsh_app/ui/chat/agent/agent_history_sheet.dart';
import 'package:dsh_app/ui/chat/agent/agent_lane_page.dart';
import 'package:dsh_app/ui/chat/agent/agent_usage_sheet.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/remote/agent_api_key_form_page.dart';
import 'package:dsh_app/ui/remote/agent_api_keys_page.dart';
import 'package:dsh_app/ui/remote/agent_custom_page.dart';
import 'package:dsh_app/ui/remote/agent_instruction_file_page.dart';
import 'package:dsh_app/ui/remote/agent_inventory_pages.dart';
import 'package:dsh_app/ui/remote/agent_providers_page.dart';
import 'package:dsh_app/ui/remote/agent_scan_widgets.dart';
import 'package:dsh_app/ui/remote/agent_settings_page.dart';
import 'package:dsh_app/ui/remote/agent_sign_in_page.dart';
import 'package:dsh_app/ui/remote/agents_page.dart';
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show FakeSessions, NoLocalEngine, TestSettings, testTheme;
import 'support.dart';

class _FakeScanCarrier extends DshCarrier {
  _FakeScanCarrier(this.handler);

  final Future<RpcResult> Function(String endpoint, Map<String, Object?> request) handler;
  final calls = <(String endpoint, Map<String, Object?> request)>[];

  @override
  String get kind => 'fake-scan-carrier';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = Map<String, Object?>.of((args['request'] as Map?)?.cast<String, Object?>() ?? args);
    calls.add((endpoint, request));
    final reply = await handler(endpoint, request);
    if (endpoint == agentBackendsCallEndpoint) {
      return switch (reply) {
        RpcOk(:final value) => RpcOk({'ok': true, 'result': value}),
        RpcError(:final error) => RpcOk({
          'ok': false,
          'error': {
            'code': error.code.startsWith('agent-backends/')
                ? error.code.substring('agent-backends/'.length)
                : error.code,
            'message': error.message,
          },
        }),
      };
    }
    return reply;
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Completer<DshMuxLink>().future;

  @override
  Future<void> close() async {}
}

class _FakeMuxLink implements DshMuxLink {
  _FakeMuxLink(this.started, this.release, this.attachment);
  final Completer<void> started;
  final Completer<void> release;
  final Map<String, Object?> attachment;
  DshMuxFrameHandler? _onFrame;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    _onFrame = onFrame;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    final args = payload['args'];
    final request = args is Map ? args['request'] : null;
    if (endpoint == r'$events') {
      Future<void>.microtask(
        () => _onFrame?.call({
          'type': 'item',
          'streamId': streamId,
          'value': {
            'type': 'ready',
            'clientId': 'fake-client',
            'host': {'home': '/home/fake'},
          },
        }),
      );
      return;
    }
    if (endpoint != agentBackendsWatchEndpoint || request is! Map) return;
    if (request['node'] != null) {
      Future<void>.microtask(
        () => _onFrame?.call({
          'type': 'error',
          'streamId': streamId,
          'error': {'code': 'agent-backends/unknown-op', 'message': 'link unsupported'},
        }),
      );
    } else if (request['key'] != null) {
      if (!started.isCompleted) started.complete();
      Future<void>.microtask(() async {
        await release.future;
        _onFrame?.call({'type': 'item', 'streamId': streamId, 'value': attachment});
      });
    }
  }

  @override
  void sendItem(String streamId, Object? value) {}

  @override
  void endUplink(String streamId) {}

  @override
  void cancel(String streamId) {}

  @override
  Future<void> close(int code, String reason) async {}
}

class _FakeChatCarrier extends _FakeScanCarrier {
  _FakeChatCarrier(this.started, this.release, this.attachment)
    : super((endpoint, request) async => const RpcOk({'backends': <Object?>[], 'live': <Object?>[]}));
  final Completer<void> started;
  final Completer<void> release;
  final Map<String, Object?> attachment;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async => _FakeMuxLink(started, release, attachment);
}

HostConnection _fakeConnection(_FakeScanCarrier carrier) => HostConnection(
  client: DshClient.withCarrier(carrier),
  label: 'Test PC',
  isLocal: true,
  hasDsh: true,
);

const _testHost = HostRef.local;

class _FixedActiveHost extends ActiveHostController {
  @override
  HostRef build() => _testHost;
}

class _UnsupportedAgentHost extends AgentHostController {
  _UnsupportedAgentHost(super.host);

  @override
  AgentHostView build() => const AgentHostView(supported: false);
}

Widget _wrapApp(Widget home, List<Override> overrides) => ProviderScope(
  overrides: overrides,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: testTheme(Brightness.light),
    locale: AppLocale.zhCN,
    supportedLocales: AppLocale.supported,
    localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
    home: home,
  ),
);

List<Override> _baseOverrides(_FakeScanCarrier carrier, {DateTime Function()? clock}) => [
  activeHostProvider.overrideWith(_FixedActiveHost.new),
  activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
  agentHostProvider(_testHost).overrideWith(() => _UnsupportedAgentHost(_testHost)),
  modelChannelsProvider.overrideWith((ref) async => null),
  if (clock != null) agentScanClockProvider.overrideWithValue(clock),
];

void main() {
  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({});
  });

  group('truncateCliPath', () {
    test('keeps short paths intact and middle-truncates long Windows/POSIX paths', () {
      expect(truncateCliPath('/usr/bin/claude'), '/usr/bin/claude');
      final win = truncateCliPath(r'C:\Users\devuser\AppData\Roaming\npm\claude.cmd', maxChars: 34);
      expect(win, contains('…'));
      expect(win, endsWith(r'npm\claude.cmd'));
      expect(win.length, lessThanOrEqualTo(34));
    });
  });

  group('AgentBackendsScanController', () {
    test('SWR hydrates cached snapshot immediately while refreshing in background', () async {
      final cached = AgentBackendsSnapshot(
        backends: const [
          AgentBackendInfo(
            id: 'claude',
            label: 'Claude Code',
            acp: false,
            installed: true,
            version: '2.0.0',
            status: 'ready',
            executablePath: '/opt/old/claude',
            source: 'npm',
          ),
        ],
        live: const [],
      );
      SharedPreferences.setMockInitialValues({
        AgentBackendsScanController.swrPrefsKey(_testHost): jsonEncode(cached.toSummaryJson()),
      });

      final hostGate = Completer<RpcResult>();
      final carrier = _FakeScanCarrier((endpoint, args) => hostGate.future);
      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);

      // Keep provider alive and trigger lazy activation.
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      // Let SWR SharedPreferences hydration complete while Host call is pending.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final swrValue = container.read(agentBackendsProvider).value;
      expect(swrValue, isNotNull);
      expect(swrValue!.backends.single.version, '2.0.0');
      expect(container.read(agentBackendsScanProvider).fromCache, isTrue);
      expect(container.read(agentBackendsScanProvider).isRescanning, isTrue);

      // Now let the Host respond with updated version.
      hostGate.complete(
        const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '2.1.50',
              'status': 'ready',
              'executablePath': '/opt/new/claude',
              'source': 'bun',
            },
          ],
          'live': <Object?>[],
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final liveValue = container.read(agentBackendsProvider).value;
      expect(liveValue!.backends.single.version, '2.1.50');
      expect(liveValue.backends.single.source, 'bun');
      expect(container.read(agentBackendsScanProvider).fromCache, isFalse);
      expect(container.read(agentBackendsScanProvider).isRescanning, isFalse);

      // Updated summary was persisted back to SharedPreferences.
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(AgentBackendsScanController.swrPrefsKey(_testHost));
      expect(saved, contains('2.1.50'));
    });

    test('two-phase scan settles fast backends immediately and isolates slow/failed probes', () async {
      final codexGate = Completer<RpcResult>();
      final carrier = _FakeScanCarrier((endpoint, args) async {
        final only = args['only'] as List<Object?>?;
        if (only == null) {
          expect(args['mode'], 'fast');
          return const RpcOk({
            'backends': [
              {
                'id': 'claude',
                'label': 'Claude Code',
                'kind': 'native',
                'installed': false,
                'status': 'checking',
                'cliFound': true,
                'executablePath': r'C:\npm\claude.cmd',
                'source': 'npm',
              },
              {
                'id': 'codex',
                'label': 'Codex',
                'kind': 'native',
                'installed': false,
                'status': 'checking',
                'cliFound': true,
                'executablePath': r'C:\tools\codex.exe',
                'source': 'path',
              },
              {
                'id': 'acp:gemini',
                'label': 'Gemini CLI',
                'kind': 'acp',
                'installed': false,
                'status': 'not-installed',
              },
            ],
            'live': <Object?>[],
          });
        }
        if (only.single == 'claude') {
          return const RpcOk({
            'backends': [
              {
                'id': 'claude',
                'label': 'Claude Code',
                'kind': 'native',
                'installed': true,
                'version': '2.1.34',
                'status': 'ready',
                'executablePath': r'C:\npm\claude.cmd',
                'source': 'npm',
              },
            ],
            'live': <Object?>[],
          });
        }
        if (only.single == 'codex') return codexGate.future;
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      // Claude already settled to ready while Codex is still checking; Gemini was NOT probed.
      final mid = container.read(agentBackendsProvider).value!;
      expect(mid.backends.firstWhere((b) => b.id == 'claude').isReady, isTrue);
      expect(mid.backends.firstWhere((b) => b.id == 'claude').version, '2.1.34');
      expect(mid.backends.firstWhere((b) => b.id == 'codex').isChecking, isTrue);
      expect(container.read(agentBackendsScanProvider).probingIds, {'codex'});
      expect(carrier.calls.where((c) => (c.$2['only'] as List?)?.contains('acp:gemini') == true), isEmpty);

      // Fail codex probe — must isolate into broken without dropping claude.
      codexGate.complete(const RpcError(DshRemoteException('agent-backends/timeout', 'probe timed out after 15s')));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final done = container.read(agentBackendsProvider).value!;
      expect(done.backends.firstWhere((b) => b.id == 'claude').isReady, isTrue);
      final codex = done.backends.firstWhere((b) => b.id == 'codex');
      expect(codex.isBroken, isTrue);
      expect(codex.diagnostic, contains('probe timed out'));
      expect(container.read(agentBackendsScanProvider).isRescanning, isFalse);
    });

    test('degrades cleanly on legacy Host without mode=fast or status field', () async {
      final carrier = _FakeScanCarrier((endpoint, args) async {
        if (args['mode'] == 'fast') {
          return const RpcError(DshRemoteException('agent-backends/bad-request', 'unknown param mode'));
        }
        return const RpcOk({
          'backends': [
            {'id': 'claude', 'label': 'Claude Code', 'kind': 'native', 'installed': true, 'version': '1.0.9'},
          ],
          'live': <Object?>[],
        });
      });

      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      final snap = container.read(agentBackendsProvider).value!;
      expect(snap.backends.single.isReady, isTrue);
      expect(snap.backends.single.version, '1.0.9');
      // 1 failed fast attempt + 1 fallback full call; zero `only` calls.
      expect(carrier.calls.length, 2);
      expect(carrier.calls.last.$2.containsKey('mode'), isFalse);
    });

    test('cooldown gates maybeRefresh while rescan bypasses cooldown with refresh: true', () async {
      var now = DateTime(2026, 6, 1, 10, 0, 0);
      final carrier = _FakeScanCarrier(
        (endpoint, args) async => const RpcOk({
          'backends': [
            {'id': 'claude', 'label': 'Claude Code', 'kind': 'native', 'installed': true, 'status': 'ready'},
          ],
          'live': <Object?>[],
        }),
      );

      final container = ProviderContainer(overrides: _baseOverrides(carrier, clock: () => now));
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(carrier.calls.length, 1);

      // Within 30s cooldown: maybeRefresh is a no-op.
      now = now.add(const Duration(seconds: 15));
      await container.read(agentBackendsScanProvider.notifier).maybeRefresh();
      expect(carrier.calls.length, 1);

      // Past 30s cooldown: maybeRefresh fires with refresh: true.
      now = now.add(const Duration(seconds: 20));
      await container.read(agentBackendsScanProvider.notifier).maybeRefresh();
      expect(carrier.calls.length, 2);
      expect(carrier.calls.last.$2['refresh'], isTrue);

      // Immediately after (within cooldown): manual rescan bypasses cooldown.
      now = now.add(const Duration(seconds: 2));
      await container.read(agentBackendsScanProvider.notifier).rescan();
      expect(carrier.calls.length, 3);
      expect(carrier.calls.last.$2['refresh'], isTrue);
    });

    test('manual rescan refreshes update checks', () async {
      var checks = 0;
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'codex',
                    'label': 'Codex',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '0.177.4',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'update-check':
              checks++;
              return const RpcOk({
                'ok': true,
                'current': '0.177.4',
                'latest': '0.177.5',
                'updateAvailable': true,
              });
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);
      final listSub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(listSub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(agentBackendsProvider).value, isNotNull);

      final checkSub = container.listen(agentUpdateCheckProvider('codex'), (_, _) {});
      addTearDown(checkSub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(checks, 1);
      final firstCheck = container.read(agentUpdateCheckProvider('codex')).value;
      expect(firstCheck?.info.updateAvailable, isTrue);
      expect(firstCheck?.at, isNotNull);

      await container.read(agentBackendsScanProvider.notifier).rescan();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(checks, 2);
    });

    test('probes needs-component without version in Phase 2 and refreshes WSL + rebuilds wslMatches for all rows', () async {
      final claudeProbeGate = Completer<RpcResult>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        final only = request['only'] as List<Object?>?;
        if (only == null) {
          // Phase 1 fast: Claude missing SDK has no version yet; Codex not installed; WSL available & enabled with empty cache.
          return const RpcOk({
            'backends': [
              {
                'id': 'claude',
                'label': 'Claude Code',
                'kind': 'native',
                'installed': false,
                'status': 'needs-component',
                'cliFound': true,
                'install': {'version': '0.2.72'},
                'executablePath': r'C:\npm\claude.cmd',
                'source': 'npm',
              },
              {
                'id': 'codex',
                'label': 'Codex',
                'kind': 'native',
                'installed': false,
                'status': 'not-installed',
              },
            ],
            'live': <Object?>[],
            'wsl': {'available': true, 'enabled': true, 'distros': <Object?>[]},
          });
        }
        if (only.isEmpty && request['wsl'] == true) {
          // Dedicated Phase 2 WSL scan returns matches for both claude and native-uninstalled codex.
          return const RpcOk({
            'backends': <Object?>[],
            'live': <Object?>[],
            'wsl': {
              'available': true,
              'enabled': true,
              'distros': [
                {
                  'name': 'Ubuntu-24.04',
                  'state': 'running',
                  'clis': [
                    {
                      'backendId': 'claude',
                      'command': 'claude',
                      'executablePath': '/usr/local/bin/claude',
                      'version': '2.1.30',
                      'source': 'path',
                    },
                    {
                      'backendId': 'codex',
                      'command': 'codex',
                      'executablePath': '/usr/local/bin/codex',
                      'version': '0.177.4',
                      'source': 'npm',
                    },
                  ],
                },
              ],
            },
          });
        }
        if (only.length == 1 && only.single == 'claude') {
          expect(request['wsl'], isFalse);
          return claudeProbeGate.future;
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Dedicated WSL probe ran immediately and populated wslMatches even on non-probed `codex`!
      final mid = container.read(agentBackendsProvider).value!;
      expect(mid.backends.firstWhere((b) => b.id == 'codex').wslMatches.single.distro, 'Ubuntu-24.04');
      expect(mid.backends.firstWhere((b) => b.id == 'claude').wslMatches.single.distro, 'Ubuntu-24.04');
      expect(
        carrier.calls.any((c) => (c.$2['only'] as List?)?.isEmpty == true && c.$2['wsl'] == true),
        isTrue,
      );

      // Now complete Claude's Phase 2 probe (which was called with wsl: false so item.wslMatches is empty):
      // version & hint populate AND previously discovered wslMatches stay intact.
      claudeProbeGate.complete(
        const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': false,
              'status': 'needs-component',
              'cliFound': true,
              'version': '2.1.34',
              'hint': 'Install runtime SDK',
              'install': {'version': '0.2.72'},
              'executablePath': r'C:\npm\claude.cmd',
              'source': 'npm',
            },
          ],
          'live': <Object?>[],
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final done = container.read(agentBackendsProvider).value!;
      final claude = done.backends.firstWhere((b) => b.id == 'claude');
      expect(claude.version, '2.1.34');
      expect(claude.hint, 'Install runtime SDK');
      expect(claude.wslMatches.single.distro, 'Ubuntu-24.04');
      expect(done.backends.firstWhere((b) => b.id == 'codex').wslMatches.single.distro, 'Ubuntu-24.04');
      expect(container.read(agentBackendsScanProvider).isRescanning, isFalse);
    });

    test('runs Phase 2 WSL refresh even when no native CLI needs probing and on manual rescan', () async {
      final carrier = _FakeScanCarrier((endpoint, request) async {
        final only = request['only'] as List<Object?>?;
        if (only == null) {
          return const RpcOk({
            'backends': [
              {'id': 'claude', 'label': 'Claude Code', 'kind': 'native', 'installed': false, 'status': 'not-installed'},
            ],
            'live': <Object?>[],
            'wsl': {'available': true, 'enabled': true, 'distros': <Object?>[]},
          });
        }
        if (only.isEmpty && request['wsl'] == true) {
          return const RpcOk({
            'backends': <Object?>[],
            'live': <Object?>[],
            'wsl': {
              'available': true,
              'enabled': true,
              'distros': [
                {
                  'name': 'Ubuntu',
                  'state': 'running',
                  'clis': [
                    {
                      'backendId': 'claude',
                      'command': 'claude',
                      'executablePath': '/usr/bin/claude',
                      'version': '2.1.34',
                    },
                  ],
                },
              ],
            },
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      final container = ProviderContainer(overrides: _baseOverrides(carrier));
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(container.read(agentBackendsProvider).value!.backends.single.wslMatches.single.distro, 'Ubuntu');

      // Manual rescan also refreshes WSL with refresh: true.
      await container.read(agentBackendsScanProvider.notifier).rescan();
      expect(
        carrier.calls.any(
          (c) => (c.$2['only'] as List?)?.isEmpty == true && c.$2['wsl'] == true && c.$2['refresh'] == true,
        ),
        isTrue,
      );
    });

    test('switching Host scans the new Host instead of reusing the old snapshot', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final local = _FakeScanCarrier(
        (endpoint, args) async => const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '1.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        }),
      );
      final remote = _FakeScanCarrier(
        (endpoint, args) async => const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': true,
              'version': '2.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        }),
      );
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) {
            final current = ref.watch(activeHostProvider);
            return AsyncValue.data(_fakeConnection(current == other ? remote : local));
          }),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(agentBackendsProvider, (_, _) {});
      addTearDown(sub.close);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(container.read(agentBackendsProvider).value?.backends.single.id, 'claude');
      host.switchTo(other);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(container.read(agentBackendsProvider).value?.backends.single.id, 'codex');
      expect(local.calls, isNotEmpty);
      expect(remote.calls, isNotEmpty);
    });

    test('rescan after a host switch does not use the old Host connection', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final local = _FakeScanCarrier((endpoint, request) async {
        return const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '1.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        });
      });
      final remote = _FakeScanCarrier((endpoint, request) async {
        return const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': true,
              'version': '2.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        });
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) {
            final current = ref.watch(activeHostProvider);
            return AsyncValue.data(_fakeConnection(current == other ? remote : local));
          }),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      notifier.ensureActivated();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final before = local.calls.length;
      expect(before, greaterThan(0));
      host.switchTo(other);
      await notifier.rescan();
      expect(local.calls.length, before);
    });

    test('rescan after a host switch does not invalidate the new Host update check', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      var delay = false;
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'list' && request['only'] == null && delay) {
          if (!started.isCompleted) started.complete();
          await release.future;
        }
        return const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': true,
              'status': 'ready',
              'version': '1.0.0',
            },
          ],
          'live': <Object?>[],
          'updates': true,
        });
      });
      var builds = 0;
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
          agentUpdateCheckProvider.overrideWith((ref, backend) async {
            builds++;
            return null;
          }),
        ],
      );
      addTearDown(container.dispose);
      final checkSub = container.listen(agentUpdateCheckProvider('codex'), (_, _) {});
      addTearDown(checkSub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final before = builds;
      expect(before, 1);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      notifier.ensureActivated();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      delay = true;
      final pending = notifier.rescan();
      await started.future;
      host.switchTo(other);
      release.complete();
      await pending;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(builds, before);
    });

    test('maybeRefresh after a host switch does not use the old Host connection', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final local = _FakeScanCarrier((endpoint, request) async {
        return const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '1.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        });
      });
      final remote = _FakeScanCarrier((endpoint, request) async {
        return const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': true,
              'version': '2.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        });
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) {
            final current = ref.watch(activeHostProvider);
            return AsyncValue.data(_fakeConnection(current == other ? remote : local));
          }),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      notifier.ensureActivated();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final before = local.calls.length;
      expect(before, greaterThan(0));
      host.switchTo(other);
      await notifier.maybeRefresh(cooldown: Duration.zero);
      expect(local.calls.length, before);
    });

    test('manual paths are not read from the old Host after a switch', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      SharedPreferences.setMockInitialValues({
        AgentBackendsScanController.manualPathsPrefsKey(HostRef.local): jsonEncode({'claude': '/opt/claude'}),
      });
      final container = ProviderContainer(
        overrides: [activeHostProvider.overrideWith(() => host)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      host.switchTo(other);
      expect(await notifier.loadManualPaths(), isEmpty);
    });

    test('scan results are not written to the new Host known agents after a switch', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'list' && request['only'] == null) {
          if (!started.isCompleted) started.complete();
          await release.future;
        }
        return const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '1.0.0',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        });
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      notifier.ensureActivated();
      await started.future;
      host.switchTo(other);
      expect(container.read(knownAgentsProvider), isEmpty);
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(container.read(knownAgentsProvider), isEmpty);
    });

    test('agent choice after a host switch is written to the new Host', () async {
      AgentBackendChoiceController.resetPreload();
      addTearDown(AgentBackendChoiceController.resetPreload);
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final container = ProviderContainer(
        overrides: [activeHostProvider.overrideWith(() => host)],
      );
      addTearDown(container.dispose);
      container.read(agentBackendChoiceProvider);
      final notifier = container.read(agentBackendChoiceProvider.notifier);
      host.switchTo(other);
      await notifier.select('codex');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AgentBackendChoiceController.keyFor(other)), 'codex');
      expect(prefs.getString(AgentBackendChoiceController.keyFor(HostRef.local)), isNull);
    });
  });

  group('Desktop Scan UI', () {
    test('agent install reports not started without a connection', () async {
      final container = ProviderContainer(overrides: [agentBackendsConnectionProvider.overrideWithValue(null)]);
      addTearDown(container.dispose);
      final outcome = await container
          .read(agentInstallsProvider.notifier)
          .install(const AgentBackendInfo(id: 'codex', label: 'Codex', acp: false, installed: false));
      expect(outcome.started, isFalse);
    });

    test('update all summary names skipped work instead of reporting up to date', () {
      final zh = lookupL10n(AppLocale.zhCN);
      expect(
        agentsUpdateAllSummary(zh, updated: 0, failed: 0, failedNames: const [], skipped: 2),
        zh.agentsUpdateAllSkipped(2),
      );
      expect(
        agentsUpdateAllSummary(zh, updated: 1, failed: 0, failedNames: const [], skipped: 1),
        '${zh.agentsUpdateAllDone(1)}\n${zh.agentsUpdateAllSkipped(1)}',
      );
      expect(
        agentsUpdateAllSummary(zh, updated: 0, failed: 1, failedNames: const ['Claude'], skipped: 1),
        '${zh.agentsUpdateAllFailed(0, 1)}\n${zh.agentsUpdateAllFailedNames('Claude')}\n${zh.agentsUpdateAllSkipped(1)}',
      );
    });

    testWidgets('AgentsPage shows Claude needs-component, broken diagnostic, path/Off-PATH, WSL card & rescan', (
      tester,
    ) async {
      useDesktop(tester, const Size(1180, 820));
      var scanWsl = true;
      final carrier = _FakeScanCarrier((endpoint, args) async {
        if (args['op'] == 'settings') {
          scanWsl = args['scanWsl'] as bool? ?? scanWsl;
          return RpcOk({'idleMinutes': 30, 'maxLive': 4, 'scanWsl': scanWsl});
        }
        return RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': false,
              'status': 'needs-component',
              'cliFound': true,
              'version': '2.1.34',
              'install': {'version': '0.2.72'},
              'executablePath': r'C:\Users\demo\AppData\Roaming\npm\claude.cmd',
              'source': 'npm',
              'offPath': true,
              'wslMatches': [
                {
                  'distro': 'Ubuntu-24.04',
                  'executablePath': '/usr/local/bin/claude',
                  'version': '2.1.30',
                  'source': 'path',
                  'state': 'running',
                },
              ],
            },
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': false,
              'status': 'broken',
              'cliFound': true,
              'executablePath': r'C:\tools\codex.exe',
              'diagnostic': 'spawn EACCES',
            },
          ],
          'live': <Object?>[],
          'wsl': {
            'available': true,
            'enabled': scanWsl,
            'distros': scanWsl
                ? [
                    {
                      'name': 'Ubuntu-24.04',
                      'state': 'running',
                      'clis': [
                        {
                          'backendId': 'claude',
                          'command': 'claude',
                          'executablePath': '/usr/local/bin/claude',
                          'version': '2.1.30',
                        },
                      ],
                    },
                    {
                      'name': 'Debian',
                      'state': 'asleep',
                      'clis': [
                        {
                          'backendId': 'codex',
                          'command': 'codex',
                          'executablePath': '/usr/bin/codex',
                          'version': '0.177.4',
                        },
                      ],
                    },
                  ]
                : <Object?>[],
          },
        });
      });

      await tester.pumpWidget(_wrapApp(const AgentsPage(), _baseOverrides(carrier)));
      await tester.pumpAndSettle();

      // Claude needs-component bug fixed: shows version + needs-component + source + Off-PATH + Install button, NOT 未安装.
      expect(find.textContaining('2.1.34'), findsOneWidget);
      expect(find.textContaining('已找到 CLI · 需装组件'), findsOneWidget);
      expect(find.textContaining('npm'), findsWidgets);
      expect(find.textContaining('不在 PATH 中'), findsOneWidget);
      expect(find.text('WSL · Ubuntu-24.04'), findsOneWidget);
      expect(find.text('安装'), findsOneWidget);
      expect(find.text('未安装'), findsNothing);

      // Broken diagnostic shown directly.
      expect(find.textContaining('检测异常'), findsOneWidget);
      expect(find.textContaining('spawn EACCES'), findsOneWidget);

      // Scroll down to verify WSL card & toggle.
      final wslCard = find.byKey(const ValueKey('agents-wsl-card'));
      await tester.scrollUntilVisible(wslCard, 200);
      expect(find.text('WSL 环境'), findsOneWidget);
      expect(find.textContaining('不会自动唤醒'), findsOneWidget);
      expect(find.text('Ubuntu-24.04'), findsOneWidget);
      expect(find.text('运行中'), findsOneWidget);
      expect(find.text('Debian'), findsOneWidget);
      expect(find.text('休眠中 · 快照'), findsOneWidget);

      // Toggle WSL scan off -> calls op: settings { scanWsl: false }.
      await tester.tap(find.byKey(const ValueKey('agents-wsl-toggle')));
      await tester.pumpAndSettle();
      expect(carrier.calls.any((c) => c.$2['op'] == 'settings' && c.$2['scanWsl'] == false), isTrue);

      // Explicit rescan button calls list with refresh: true.
      final beforeRescan = carrier.calls.length;
      await tester.tap(find.byKey(const ValueKey('agents-rescan')));
      await tester.pumpAndSettle();
      expect(carrier.calls.length, greaterThan(beforeRescan));
      expect(carrier.calls.last.$2['refresh'], isTrue);
    });

    testWidgets('AgentSettingsPage supports custom CLI path override and reset', (tester) async {
      useDesktop(tester, const Size(1180, 820));
      String? overridePath;
      final carrier = _FakeScanCarrier((endpoint, args) async {
        if (args['op'] == 'backend-path-set') {
          overridePath = args['path'] as String?;
          return RpcOk({
            'backend': 'claude',
            'overridePath': overridePath,
            'item': {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': overridePath != null,
              'status': overridePath != null ? 'ready' : 'needs-component',
              'cliFound': true,
              'version': '2.1.34',
              if (overridePath == null) 'install': {'version': '0.2.72'},
              'executablePath': overridePath ?? r'C:\npm\claude.cmd',
              'source': overridePath != null ? 'override' : 'npm',
              'overridePath': overridePath,
            },
          });
        }
        return const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': false,
              'status': 'needs-component',
              'cliFound': true,
              'version': '2.1.34',
              'install': {'version': '0.2.72'},
              'executablePath': r'C:\npm\claude.cmd',
              'source': 'npm',
              'offPath': true,
            },
          ],
          'live': <Object?>[],
        });
      });

      await tester.pumpWidget(
        _wrapApp(const AgentSettingsPage(backendId: 'claude'), _baseOverrides(carrier)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('agent-install-component')), findsOneWidget);
      expect(find.textContaining('已找到 CLI · 需装组件'), findsOneWidget);
      expect(find.textContaining('不在 PATH 中'), findsWidgets);
      expect(find.byKey(const ValueKey('agent-settings-rescan')), findsOneWidget);

      // Open custom CLI path sheet, enter custom path, save and check.
      await tester.tap(find.byKey(const ValueKey('agent-custom-cli-path-row')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('custom-cli-path-input')), r'D:\bin\claude.exe');
      await tester.tap(find.byKey(const ValueKey('custom-cli-path-save')));
      await tester.pumpAndSettle();

      expect(
        carrier.calls.any(
          (c) => c.$2['op'] == 'backend-path-set' && c.$2['backend'] == 'claude' && c.$2['path'] == r'D:\bin\claude.exe',
        ),
        isTrue,
      );
      expect(find.textContaining('可用'), findsOneWidget);
      expect(find.text('自定义路径'), findsOneWidget);

      // Open again and reset to auto-detect.
      final customPathRow = find.byKey(const ValueKey('agent-custom-cli-path-row'));
      await tester.ensureVisible(customPathRow);
      await tester.pumpAndSettle();
      await tester.tap(customPathRow);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('custom-cli-path-reset')));
      await tester.pumpAndSettle();

      expect(
        carrier.calls.any(
          (c) => c.$2['op'] == 'backend-path-set' && c.$2['backend'] == 'claude' && c.$2['path'] == null,
        ),
        isTrue,
      );
    });

    testWidgets('DesktopFirstRun lights rows progressively in real time and exposes Rescan', (tester) async {
      useDesktop(tester, const Size(1180, 760));
      final claudeProbe = Completer<RpcResult>();
      final carrier = _FakeScanCarrier((endpoint, args) async {
        final only = args['only'] as List<Object?>?;
        if (only == null) {
          return const RpcOk({
            'backends': [
              {
                'id': 'codex',
                'label': 'Codex',
                'kind': 'native',
                'installed': true,
                'version': '0.177.4',
                'status': 'ready',
              },
              {
                'id': 'claude',
                'label': 'Claude Code',
                'kind': 'native',
                'installed': false,
                'status': 'checking',
                'cliFound': true,
                'executablePath': r'C:\npm\claude.cmd',
              },
            ],
            'live': <Object?>[],
          });
        }
        return claudeProbe.future;
      });

      await tester.pumpWidget(
        _wrapApp(
          DesktopFirstRun(onDone: () {}),
          [
            ..._baseOverrides(carrier),
            thisComputerProvider.overrideWith(
              () => FakeComputer(const ThisComputer(phase: ThisComputerPhase.ready)),
            ),
            dshPresenceProvider.overrideWith(
              () => FakeDsh(const DshPresence(installed: true, running: true, version: '2.0.0')),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Codex is immediately visible (no fake 320ms stagger timer), while Claude is actively checking.
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.textContaining('正在检测…'), findsOneWidget);
      expect(find.byType(AgentRowSpinner), findsOneWidget);

      // Resolve Claude's probe -> immediately transitions to settled without waiting on any timer.
      claudeProbe.complete(
        const RpcOk({
          'backends': [
            {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'version': '2.1.34',
              'status': 'ready',
            },
          ],
          'live': <Object?>[],
        }),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('2.1.34'), findsOneWidget);
      expect(find.byType(AgentRowSpinner), findsNothing);

      // Rescan button in DesktopFirstRun triggers a fresh scan.
      final rescanButton = find.byKey(const ValueKey('first-run-rescan'));
      expect(rescanButton, findsOneWidget);
      final before = carrier.calls.length;
      await tester.tap(rescanButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(carrier.calls.length, greaterThan(before));
      expect(carrier.calls.any((c) => c.$2['refresh'] == true), isTrue);
    });

    testWidgets('stale Codex with status=broken prioritizes outdated status and shows Update action', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final carrier = _FakeScanCarrier(
        (endpoint, request) async => const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': false,
              'stale': true,
              'status': 'broken',
              'cliFound': true,
              'version': '0.10.0',
              'install': {'version': '0.177.4'},
              'executablePath': r'C:\tools\codex.exe',
              'diagnostic': 'Codex 0.10.0 is too old',
              'wslMatches': [
                {
                  'distro': 'Ubuntu-Very-Long-Custom-Enterprise-Distribution-Name-24.04',
                  'executablePath': '/usr/bin/codex',
                  'state': 'running',
                },
              ],
            },
          ],
          'live': <Object?>[],
        }),
      );

      // 1) AgentsPage: shows 版本过旧 + 更新 pill (NOT 检测异常) and elides long WSL badge without overflow.
      await tester.pumpWidget(_wrapApp(const AgentsPage(), _baseOverrides(carrier)));
      await tester.pumpAndSettle();
      expect(find.textContaining('版本过旧'), findsOneWidget);
      expect(find.textContaining('检测异常'), findsNothing);
      expect(find.byKey(const ValueKey('agent-update-codex')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) AgentSettingsPage: shows 版本过旧 + 更新 card (NOT broken diagnostic card).
      await tester.pumpWidget(_wrapApp(const AgentSettingsPage(backendId: 'codex'), _baseOverrides(carrier)));
      await tester.pumpAndSettle();
      expect(find.textContaining('版本过旧'), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-update-stale')), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-broken-diagnostic')), findsNothing);
      expect(tester.takeException(), isNull);

      // 3) DesktopFirstRun: shows 版本过旧 + 更新 button.
      await tester.pumpWidget(
        KeyedSubtree(
          key: const ValueKey('stale-first-run'),
          child: _wrapApp(
            DesktopFirstRun(onDone: () {}),
            [
              ..._baseOverrides(carrier),
              thisComputerProvider.overrideWith(() => FakeComputer(const ThisComputer(phase: ThisComputerPhase.ready))),
              dshPresenceProvider.overrideWith(() => FakeDsh(const DshPresence(installed: true, running: true))),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('版本过旧'), findsOneWidget);
      expect(find.text('更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentsPage marks an installed Codex when a newer tool version is available', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'codex',
                    'label': 'Codex',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '0.177.4',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'update-check':
              return const RpcOk({
                'ok': true,
                'current': '0.177.4',
                'latest': '0.177.5',
                'updateAvailable': true,
              });
            case 'update':
              return const RpcOk({
                'ok': true,
                'updated': true,
                'version': '0.177.5',
                'latest': '0.177.5',
              });
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      await tester.pumpWidget(_wrapApp(const AgentsPage(), _baseOverrides(carrier)));
      await tester.pumpAndSettle();
      expect(find.textContaining('有更新'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Tooltip && (widget.message ?? '').startsWith('有新版本 0.177.5 · 当前 0.177.4'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('agents-update-all')), findsOneWidget);
      expect((tester.widget<Badge>(find.byType(Badge)).label! as Text).data, '1');
      await tester.tap(find.byKey(const ValueKey('agents-update-all')));
      await tester.pumpAndSettle();
      expect(find.text('更新全部（1）'), findsOneWidget);
      expect(find.text('Codex: 0.177.4 → 0.177.5'), findsOneWidget);
      expect(find.text('更新（1）'), findsOneWidget);
      expect(find.byKey(const ValueKey('agents-update-all-confirm')), findsOneWidget);
      expect(find.text('取消全选'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agents-update-all-toggle')));
      await tester.pump();
      expect(find.text('全选'), findsOneWidget);
      expect(find.text('更新（0）'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('agents-update-all-confirm'))).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('agents-update-all-toggle')));
      await tester.pump();
      expect(find.text('取消全选'), findsOneWidget);
      expect(find.text('更新（1）'), findsOneWidget);
      final checkbox = find.byType(Checkbox);
      expect(checkbox, findsOneWidget);
      await tester.tap(checkbox);
      await tester.pump();
      expect(find.text('更新（0）'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('agents-update-all-confirm'))).onPressed, isNull);
      await tester.tap(checkbox);
      await tester.pump();
      expect(find.text('更新（1）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agents-update-all-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('已更新 1 个 Agent'), findsOneWidget);
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentsPage)));
      expect(container.read(agentLastUpdateProvider)['codex']?.to, '0.177.5');
      expect(container.read(agentLastUpdateProvider)['codex']?.at, isNotNull);
      final host = container.read(activeHostProvider);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AgentLastUpdateNotifier.prefsKey(host)), contains('0.177.5'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentsPage names the agents that failed to update', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'codex',
                    'label': 'Codex',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '0.177.4',
                  },
                  {
                    'id': 'claude',
                    'label': 'Claude',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '1.0.0',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'update-check':
              if (request['backend'] == 'codex') {
                return const RpcOk({
                  'ok': true,
                  'current': '0.177.4',
                  'latest': '0.177.5',
                  'updateAvailable': true,
                });
              }
              return const RpcOk({
                'ok': true,
                'current': '1.0.0',
                'latest': '1.0.1',
                'updateAvailable': true,
              });
            case 'update':
              if (request['backend'] == 'claude') {
                return const RpcError(DshRemoteException('agent-backends/update-failed', 'boom'));
              }
              return const RpcOk({
                'ok': true,
                'updated': true,
                'version': '0.177.5',
                'latest': '0.177.5',
              });
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });

      await tester.pumpWidget(_wrapApp(const AgentsPage(), _baseOverrides(carrier)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('agents-update-all')));
      await tester.pumpAndSettle();
      expect(find.text('更新全部（2）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agents-update-all-confirm')));
      await tester.pumpAndSettle();
      expect(find.textContaining('已更新 1 个 Agent，1 个失败'), findsOneWidget);
      expect(find.textContaining('失败：Claude'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('更新全部（1）'), findsOneWidget);
      expect(find.text('Claude: 1.0.0 → 1.0.1'), findsOneWidget);
      expect(find.textContaining('Codex:'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentsPage stops an update-all when the active host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'codex',
                    'label': 'Codex',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '0.177.4',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'update-check':
              return const RpcOk({
                'ok': true,
                'current': '0.177.4',
                'latest': '0.177.5',
                'updateAvailable': true,
              });
            case 'update':
              if (!started.isCompleted) started.complete();
              await release.future;
              return const RpcOk({
                'ok': true,
                'updated': true,
                'version': '0.177.5',
                'latest': '0.177.5',
              });
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentsPage(),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('agents-update-all')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('agents-update-all-confirm')));
      await tester.pump();
      await started.future;
      host.switchTo(other);
      await tester.pump();
      release.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('已更新'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentSettingsPage discards a DSH model update after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'codex',
                    'label': 'Codex',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '0.177.4',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'dsh-providers':
              return const RpcOk({
                'providers': [
                  {
                    'id': 'test-provider',
                    'name': 'Test Provider',
                    'api': 'openai-completions',
                    'models': ['test-model'],
                    'hasKey': true,
                  },
                ],
              });
            case 'dsh-provider-use':
              if (!started.isCompleted) started.complete();
              await release.future;
              return const RpcOk({});
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentSettingsPage(backendId: 'codex'),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => const ModelChannels(dshProviders: true)),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final dshModel = find.byKey(const ValueKey('agent-settings-dsh-model'));
      await tester.scrollUntilVisible(dshModel, 200);
      await tester.tap(dshModel);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Test Provider'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await started.future;
      host.switchTo(other);
      await tester.pump();
      release.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('Test Provider'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentApiKeysPage discards a key switch after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          switch (request['op']) {
            case 'list':
              return const RpcOk({
                'backends': [
                  {
                    'id': 'claude',
                    'label': 'Claude',
                    'kind': 'native',
                    'installed': true,
                    'status': 'ready',
                    'version': '1.0.0',
                  },
                ],
                'live': <Object?>[],
                'updates': true,
              });
            case 'api-keys':
              return const RpcOk({
                'backend': 'claude',
                'active': 'k1',
                'keys': [
                  {'id': 'k1', 'name': 'Work', 'keyTail': '1234'},
                  {'id': 'k2', 'name': 'Home', 'keyTail': '5678'},
                ],
              });
            case 'api-key-use':
              if (!started.isCompleted) started.complete();
              await release.future;
              return const RpcOk({
                'backend': 'claude',
                'active': 'k2',
                'keys': [
                  {'id': 'k1', 'name': 'Work', 'keyTail': '1234'},
                  {'id': 'k2', 'name': 'Home', 'keyTail': '5678'},
                ],
              });
          }
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentApiKeysPage(backendId: 'claude'),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Home'));
      await tester.pump();
      await started.future;
      host.switchTo(other);
      await tester.pump();
      release.complete();
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentApiKeyFormPage saves to the Host it opened on', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final local = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'api-key-save') {
          return const RpcOk({
            'backend': 'claude',
            'active': 'k1',
            'keys': [
              {'id': 'k1', 'name': 'sk-test', 'keyTail': '7890'},
            ],
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final remote = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'api-key-save') {
          return const RpcOk({'backend': 'claude', 'active': 'k1', 'keys': <Object?>[]});
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentApiKeyFormPage(backend: 'claude', saved: AgentApiKeys(backend: 'claude')),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) {
              final current = ref.watch(activeHostProvider);
              return AsyncValue.data(_fakeConnection(current == other ? remote : local));
            }),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await tester.pumpAndSettle();
      host.switchTo(other);
      await tester.pump();
      await tester.enterText(find.byType(TextField).last, 'sk-test-1234567890');
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(local.calls.any((c) => c.$2['op'] == 'api-key-save'), isTrue);
      expect(remote.calls.any((c) => c.$2['op'] == 'api-key-save'), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentProvidersPage discards auth status after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'auth' && request['action'] == 'status') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({
            'backend': 'claude',
            'method': 'providers',
            'command': '',
            'login': true,
            'auth': 'ok',
            'providers': [
              {'id': 'legacy', 'name': 'Legacy Provider', 'state': 'ready', 'via': 'oauth'},
            ],
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentProvidersPage(backendId: 'claude'),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await started.future;
      host.switchTo(other);
      release.complete();
      await tester.pumpAndSettle();
      expect(find.text('Legacy Provider'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentSignInPage discards auth status after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'auth' && request['action'] == 'status') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({
            'backend': 'claude',
            'method': 'oauth',
            'command': '',
            'login': true,
            'auth': 'ok',
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentSignInPage(backendId: 'claude'),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
            agentApiKeysProvider.overrideWith((ref, backend) async => null),
            agentBackendsProvider.overrideWith(
              (ref) async => const AgentBackendsSnapshot(
                backends: [
                  AgentBackendInfo(
                    id: 'claude',
                    label: 'Claude Code',
                    acp: false,
                    installed: true,
                    auth: 'missing',
                    status: 'ready',
                  ),
                ],
                live: [],
              ),
            ),
          ],
        ),
      );
      await started.future;
      host.switchTo(other);
      release.complete();
      await tester.pumpAndSettle();
      expect(find.text('已用账号登录'), findsNothing);
      expect(find.text('还没登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('custom agent add result is discarded after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        switch (request['op']) {
          case 'custom-agents':
            return const RpcOk({'agents': <Object?>[]});
          case 'custom-agent-add':
            if (!started.isCompleted) started.complete();
            await release.future;
            return const RpcOk({
              'id': 'acp:custom-host-1',
              'label': 'My Mac ACP',
              'command': '/opt/homebrew/bin/my-agent',
              'args': ['--acp', '--stdio'],
            });
          default:
            return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
        }
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentCustomAgentsPage(),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentCustomAgentsPage)));
      final before = container.read(agentBackendsRefreshProvider);
      await tester.tap(find.text('添加 Agent'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'My Mac ACP');
      await tester.enterText(fields.at(1), '/opt/homebrew/bin/my-agent --acp --stdio');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '添加'));
      await started.future;
      host.switchTo(other);
      release.complete();
      await tester.pumpAndSettle();
      expect(container.read(agentBackendsRefreshProvider), before);
      expect(tester.takeException(), isNull);
    });

    testWidgets('custom agent remove result is discarded after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        switch (request['op']) {
          case 'custom-agents':
            return const RpcOk({
              'agents': [
                {
                  'id': 'acp:custom-1',
                  'label': 'My Mac ACP',
                  'command': '/opt/my-agent',
                  'args': <Object?>[],
                },
              ],
            });
          case 'custom-agent-remove':
            if (!started.isCompleted) started.complete();
            await release.future;
            return const RpcOk(<String, Object?>{});
          default:
            return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
        }
      });
      await tester.pumpWidget(
        _wrapApp(
          const AgentCustomAgentsPage(),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentCustomAgentsPage)));
      final before = container.read(agentBackendsRefreshProvider);
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await started.future;
      host.switchTo(other);
      release.complete();
      await tester.pumpAndSettle();
      expect(container.read(agentBackendsRefreshProvider), before);
      expect(tester.takeException(), isNull);
    });

    testWidgets('default model pick is discarded after the host changes', (tester) async {
      useDesktop(tester, const Size(820, 760));
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final defaults = _RecordingDefaults('claude');
      final carrier = _FakeScanCarrier(
        (endpoint, request) async => const RpcOk({'backends': <Object?>[], 'live': <Object?>[]}),
      );
      await tester.pumpWidget(
        _wrapApp(
          const AgentSettingsPage(backendId: 'claude'),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
            agentApiKeysProvider.overrideWith((ref, backend) async => null),
            agentBackendsProvider.overrideWith(
              (ref) async => const AgentBackendsSnapshot(
                backends: [
                  AgentBackendInfo(
                    id: 'claude',
                    label: 'Claude Code',
                    acp: false,
                    installed: true,
                    auth: 'missing',
                    status: 'ready',
                  ),
                ],
                live: [],
              ),
            ),
            agentChatDefaultsProvider.overrideWith2((_) => defaults),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('模型'));
      await tester.pumpAndSettle();
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('Model One'));
      await tester.pumpAndSettle();
      expect(defaults.picks, isEmpty);
      expect(tester.takeException(), isNull);
    });

    test('agent chat does not adopt an attach result after the host changes', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final attachment = <String, Object?>{
        'key': 'codex/chat-host-test',
        'backendId': 'codex',
        'sessionId': 'chat-host-test',
        'cwd': '/work',
        'status': 'running',
        'title': 'Bench',
        'turn': {'instanceId': 'i1', 'turnToken': 1},
        'capabilities': <String, Object?>{},
        'events': [
          {'type': 'turn.start', 'turn': 1, 'time': 1000},
          {'type': 'assistant.attempt.start', 'attemptId': 'a1', 'time': 1001},
        ],
      };
      final carrier = _FakeChatCarrier(started, release, attachment);
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
          activeAgentBackendProvider.overrideWithValue('codex'),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      container.read(agentChatProvider);
      final notifier = container.read(agentChatProvider.notifier);
      final pending = notifier.resume(
        const AgentSessionSummary(id: 'chat-host-test', cwd: '/work', title: 'Bench'),
      );
      await started.future;
      host.switchTo(other);
      container.read(agentChatProvider);
      release.complete();
      await pending;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(agentChatProvider).session, isNull);
    });

    testWidgets('use button does not leave the settings page after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier(
        (endpoint, request) async => const RpcOk({
          'backends': [
            {
              'id': 'codex',
              'label': 'Codex',
              'kind': 'native',
              'installed': true,
              'status': 'ready',
              'version': '1.0.0',
            },
          ],
          'live': <Object?>[],
        }),
      );
      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(AgentSettingsPage.route('codex')),
                  child: const Text('open-settings'),
                ),
              ),
            ),
          ),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
            agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
            modelChannelsProvider.overrideWith((ref) async => null),
            agentBackendChoiceProvider.overrideWith(() => _DelayedBackendChoice(started, release)),
          ],
        ),
      );
      await tester.tap(find.text('open-settings'));
      await tester.pumpAndSettle();
      expect(find.byType(AgentSettingsPage), findsOneWidget);
      final use = find.text('用它聊天');
      await tester.ensureVisible(use);
      await tester.pumpAndSettle();
      await tester.tap(use);
      await started.future;
      host.switchTo(other);
      release.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AgentSettingsPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('channel switch does not clear defaults after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final defaults = _RecordingDefaults('claude');
      late WidgetRef capturedRef;
      await tester.pumpWidget(
        _wrapApp(
          Consumer(
            builder: (context, ref, child) {
              capturedRef = ref;
              return const SizedBox();
            },
          ),
          [
            activeHostProvider.overrideWith(() => host),
            modelChannelActionsProvider.overrideWith((ref) => _DelayedChannelActions(ref, started, release)),
            agentChatDefaultsProvider.overrideWith2((_) => defaults),
          ],
        ),
      );
      final before = capturedRef.read(agentBackendsRefreshProvider);
      final pending = switchAgentChannel(capturedRef, backend: 'claude');
      await started.future;
      host.switchTo(other);
      release.complete();
      await pending;
      expect(defaults.picks, isEmpty);
      expect(capturedRef.read(agentBackendsRefreshProvider), before);
      expect(tester.takeException(), isNull);
    });

    test('path override result is discarded after the host changes', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint && request['op'] == 'backend-path-set') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({
            'backend': 'claude',
            'overridePath': '/opt/claude',
            'item': {
              'id': 'claude',
              'label': 'Claude Code',
              'kind': 'native',
              'installed': true,
              'status': 'ready',
              'cliFound': true,
              'version': '2.1.34',
              'executablePath': '/opt/claude',
              'source': 'override',
              'overridePath': '/opt/claude',
            },
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      container.read(agentBackendsScanProvider);
      final pending = container.read(agentBackendsScanProvider.notifier).setBackendPath('claude', '/opt/claude');
      await started.future;
      host.switchTo(other);
      release.complete();
      expect(await pending, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(AgentBackendsScanController.manualPathsPrefsKey(HostRef.local)),
        contains('/opt/claude'),
      );
      expect(prefs.getString(AgentBackendsScanController.manualPathsPrefsKey(other)), isNull);
      expect(container.read(agentBackendsScanProvider).snapshot, isNull);
    });

    test('path override uses the new Host connection after a switch', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      RpcResult pathResult() => const RpcOk({
        'backend': 'claude',
        'overridePath': '/opt/claude',
        'item': {
          'id': 'claude',
          'label': 'Claude Code',
          'kind': 'native',
          'installed': true,
          'status': 'ready',
          'cliFound': true,
          'version': '2.1.34',
          'executablePath': '/opt/claude',
          'source': 'override',
          'overridePath': '/opt/claude',
        },
      });
      final local = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint && request['op'] == 'backend-path-set') {
          return pathResult();
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final remote = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint && request['op'] == 'backend-path-set') {
          return pathResult();
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) {
            final current = ref.watch(activeHostProvider);
            return AsyncValue.data(_fakeConnection(current == other ? remote : local));
          }),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      host.switchTo(other);
      expect(await notifier.setBackendPath('claude', '/opt/claude'), isNull);
      expect(local.calls.any((c) => c.$2['op'] == 'backend-path-set'), isFalse);
      expect(remote.calls.any((c) => c.$2['op'] == 'backend-path-set'), isTrue);
    });

    test('WSL setting uses the new Host connection after a switch', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      RpcResult settings() => const RpcOk({
        'idleMinutes': 10,
        'maxLive': 2,
        'phone': false,
        'scanWsl': true,
      });
      final local = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'settings') return settings();
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final remote = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'settings') return settings();
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) {
            final current = ref.watch(activeHostProvider);
            return AsyncValue.data(_fakeConnection(current == other ? remote : local));
          }),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(agentBackendsScanProvider.notifier);
      host.switchTo(other);
      expect(await notifier.setScanWsl(true), isNull);
      expect(local.calls.any((c) => c.$2['op'] == 'settings'), isFalse);
      expect(remote.calls.any((c) => c.$2['op'] == 'settings'), isTrue);
    });

    testWidgets('host settings result does not invalidate the new Host cache after a switch', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'settings') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({'idleMinutes': 5, 'maxLive': 2, 'phone': false, 'scanWsl': false});
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      var builds = 0;
      late WidgetRef capturedRef;
      await tester.pumpWidget(
        _wrapApp(
          Consumer(
            key: const ValueKey('host-settings-test'),
            builder: (context, ref, child) {
              capturedRef = ref;
              return const SizedBox();
            },
          ),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentHostSettingsProvider.overrideWith((ref) async {
              builds++;
              return const AgentHostSettings(idleMinutes: 10, maxLive: 2);
            }),
          ],
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byKey(const ValueKey('host-settings-test'))));
      final sub = container.listen(agentHostSettingsProvider, (_, _) {});
      addTearDown(sub.close);
      await tester.pump();
      final before = builds;
      expect(before, 1);
      final pending = setAgentHostSettings(capturedRef, idleMinutes: 5);
      await started.future;
      host.switchTo(other);
      release.complete();
      await pending;
      await tester.pump();
      expect(builds, before);
      expect(tester.takeException(), isNull);
    });

    testWidgets('history pick is discarded after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final chat = _HistoryChat();
      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showAgentHistorySheet(context, label: 'Codex'),
                  child: const Text('history'),
                ),
              ),
            ),
          ),
          [
            activeHostProvider.overrideWith(() => host),
            activeAgentBackendProvider.overrideWithValue('codex'),
            agentChatProvider.overrideWith(() => chat),
            agentBackendsProvider.overrideWith(
              (ref) async => const AgentBackendsSnapshot(backends: [], live: []),
            ),
            agentSessionsProvider.overrideWith2((arg) => _HistorySessions()),
          ],
        ),
      );
      await tester.tap(find.text('history'));
      await tester.pumpAndSettle();
      expect(find.text('Old'), findsOneWidget);
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('Old'));
      await tester.pumpAndSettle();
      expect(chat.resumed, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('subagent stop is discarded after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final chat = _LaneChat();
      await tester.pumpWidget(
        _wrapApp(
          const AgentLanePage(callId: 'call-1'),
          [
            activeHostProvider.overrideWith(() => host),
            agentChatProvider.overrideWith(() => chat),
          ],
        ),
      );
      await tester.pump();
      expect(find.text('停止'), findsOneWidget);
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('停止'));
      await tester.pump();
      expect(chat.stopped, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('compact is discarded after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final chat = _UsageChat();
      await tester.pumpWidget(
        _wrapApp(
          const Scaffold(body: AgentUsageBody(inset: 20)),
          [
            activeHostProvider.overrideWith(() => host),
            agentChatProvider.overrideWith(() => chat),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('压缩上下文'), findsOneWidget);
      await tester.tap(find.text('压缩上下文'));
      await tester.pumpAndSettle();
      expect(find.text('压缩上下文？'), findsOneWidget);
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('压缩'));
      await tester.pumpAndSettle();
      expect(chat.compacted, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MCP reconnect is discarded after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final chat = _InventoryChat();
      await tester.pumpWidget(
        _wrapApp(
          const AgentInventoryPage(backendId: 'codex', part: AgentInventoryPart.mcp),
          [
            activeHostProvider.overrideWith(() => host),
            agentChatProvider.overrideWith(() => chat),
            agentBackendsProvider.overrideWith(
              (ref) async => const AgentBackendsSnapshot(backends: [], live: []),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('github'), findsOneWidget);
      await tester.tap(find.text('github'));
      await tester.pumpAndSettle();
      expect(find.text('重新连接'), findsOneWidget);
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('重新连接'));
      await tester.pumpAndSettle();
      expect(chat.reconnected, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('instruction file save is discarded after the host changes', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final chat = _InstructionChat();
      await tester.pumpWidget(
        _wrapApp(
          const AgentInstructionFilePage(backendId: 'codex', path: '/work/CLAUDE.md', exists: true),
          [
            activeHostProvider.overrideWith(() => host),
            agentChatProvider.overrideWith(() => chat),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      host.switchTo(other);
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(chat.saved, isEmpty);
      expect(find.byType(AgentInstructionFilePage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ending sessions does not invalidate the new Host live list after a switch', (tester) async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (request['op'] == 'close-all') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({'closed': 0});
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      var builds = 0;
      late WidgetRef capturedRef;
      await tester.pumpWidget(
        _wrapApp(
          Consumer(
            key: const ValueKey('live-sessions-test'),
            builder: (context, ref, child) {
              capturedRef = ref;
              return const SizedBox();
            },
          ),
          [
            activeHostProvider.overrideWith(() => host),
            activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
            agentLiveProvider.overrideWith((ref) async {
              builds++;
              return const <AgentLiveSession>[];
            }),
          ],
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byKey(const ValueKey('live-sessions-test'))));
      final sub = container.listen(agentLiveProvider, (_, _) {});
      addTearDown(sub.close);
      await tester.pump();
      final before = builds;
      expect(before, 1);
      final pending = endAgentSessions(capturedRef, const [], all: true);
      await started.future;
      host.switchTo(other);
      release.complete();
      await pending;
      await tester.pump();
      expect(builds, before);
      expect(tester.takeException(), isNull);
    });

    test('an update result is not recorded after the host changes', () async {
      final host = _MutableActiveHost(HostRef.local);
      final other = HostRef.ssh('other');
      final started = Completer<void>();
      final release = Completer<void>();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint && request['op'] == 'update') {
          if (!started.isCompleted) started.complete();
          await release.future;
          return const RpcOk({
            'ok': true,
            'updated': true,
            'version': '0.177.5',
            'latest': '0.177.5',
          });
        }
        return const RpcOk({'backends': <Object?>[], 'live': <Object?>[]});
      });
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => host),
          activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_fakeConnection(carrier))),
          agentHostProvider(HostRef.local).overrideWith(() => _UnsupportedAgentHost(HostRef.local)),
          agentHostProvider(other).overrideWith(() => _UnsupportedAgentHost(other)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      container.read(agentLastUpdateProvider);
      final pending = container.read(agentInstallsProvider.notifier).update(
        const AgentBackendInfo(id: 'codex', label: 'Codex', acp: false, installed: true, version: '0.177.4'),
      );
      await started.future;
      host.switchTo(other);
      release.complete();
      final outcome = await pending;
      expect(outcome.started, isTrue);
      expect(outcome.updated, isTrue);
      expect(container.read(agentLastUpdateProvider)['codex'], isNull);
    });

    test('agent last update record is restored from prefs', () async {
      final at = DateTime(2026, 6, 1, 10);
      final payload = jsonEncode({
        'codex': {'from': '0.177.4', 'to': '0.177.5', 'at': at.millisecondsSinceEpoch},
      });
      SharedPreferences.setMockInitialValues({
        AgentLastUpdateNotifier.prefsKey(HostRef.local): payload,
        AgentLastUpdateNotifier.prefsKey(HostRef.thisComputer): payload,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(agentLastUpdateProvider);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final restored = container.read(agentLastUpdateProvider)['codex'];
      expect(restored?.to, '0.177.5');
      expect(restored?.at, at);
    });

    test('last update records without a target version are ignored', () async {
      final payload = jsonEncode({
        'codex': {'from': '0.177.4'},
      });
      SharedPreferences.setMockInitialValues({
        AgentLastUpdateNotifier.prefsKey(HostRef.local): payload,
        AgentLastUpdateNotifier.prefsKey(HostRef.thisComputer): payload,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(agentLastUpdateProvider);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(agentLastUpdateProvider), isEmpty);

      container.read(agentLastUpdateProvider.notifier).record('codex', from: '0.177.4');
      expect(container.read(agentLastUpdateProvider), isEmpty);
    });

    test('last update records for multiple agents are all persisted', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(agentLastUpdateProvider.notifier);
      notifier.record('codex', from: '0.177.4', to: '0.177.5');
      notifier.record('claude', from: '0.3.357', to: '0.3.358');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(AgentLastUpdateNotifier.prefsKey(container.read(activeHostProvider)));
      expect(saved, contains('0.177.5'));
      expect(saved, contains('0.3.358'));
    });

    testWidgets('AgentsPage, AgentSettingsPage, and agentLiveProvider use direct local agent host while dsh web loads', (
      tester,
    ) async {
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          final only = request['only'];
          if (only is List && only.isEmpty) {
            return const RpcOk({
              'v': 1,
              'backends': <Object?>[],
              'live': [
                {'key': 'codex:1', 'backend': 'codex', 'status': 'idle', 'cwd': '/work', 'startedAt': 1},
              ],
            });
          }
          return const RpcOk({
            'v': 1,
            'backends': [
              {
                'id': 'codex',
                'label': 'Codex',
                'acp': false,
                'installed': true,
                'cliFound': true,
                'status': 'ready',
                'auth': 'ok',
                'version': '0.174.0',
              },
            ],
            'live': [
              {'key': 'codex:1', 'backend': 'codex', 'status': 'idle', 'cwd': '/work', 'startedAt': 1},
            ],
          });
        }
        return const RpcError(DshRemoteException('unsupported', 'unsupported'));
      });
      final direct = HostConnection(
        client: DshClient.withCarrier(carrier),
        label: 'Desk',
        kind: HostKind.computer,
        hostId: HostRef.thisComputer.id,
        isLocal: false,
        hasDsh: false,
      );
      final overrides = <Override>[
        activeHostProvider.overrideWith(_FixedThisComputerHost.new),
        defaultHostProvider.overrideWithValue(HostRef.thisComputer),
        thisHostAgentsConnectionProvider.overrideWithValue(direct),
        // Simulate `dsh web` still booting indefinitely.
        activeConnectionProvider.overrideWith((ref) => const AsyncLoading()),
        agentHostProvider(HostRef.thisComputer).overrideWith(() => _UnsupportedAgentHost(HostRef.thisComputer)),
        modelChannelsProvider.overrideWith((ref) async => null),
      ];

      await tester.pumpWidget(_wrapApp(const AgentsPage(), overrides));
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsOneWidget);
      expect(find.textContaining('0.174.0'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final container = ProviderScope.containerOf(tester.element(find.byType(AgentsPage)));
      expect(container.read(agentBackendsConnectionProvider)?.isThisComputer, isTrue);
      final live = await container.read(agentLiveProvider.future);
      expect(live.map((s) => s.key), ['codex:1']);
      await container.read(agentBackendChoiceProvider.notifier).select('codex');
      expect(container.read(activeAgentBackendProvider), 'codex');

      await tester.pumpWidget(_wrapApp(const AgentSettingsPage(backendId: 'codex'), overrides));
      await tester.pumpAndSettle();
      expect(find.text('Codex'), findsAtLeastNWidgets(1));
      expect(find.textContaining('0.174.0'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentsPage keeps native DSH row when activeConnection hasDsh is true despite direct wrapper hasDsh false', (
      tester,
    ) async {
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          return const RpcOk({
            'v': 1,
            'backends': [
              {
                'id': 'codex',
                'label': 'Codex',
                'acp': false,
                'installed': true,
                'cliFound': true,
                'status': 'ready',
                'auth': 'ok',
                'version': '0.174.0',
              },
              {
                'id': 'acp:dsh',
                'label': 'DSH ACP Wrapper',
                'acp': true,
                'installed': true,
                'cliFound': true,
                'status': 'ready',
              },
            ],
            'live': <Object?>[],
          });
        }
        return const RpcError(DshRemoteException('unsupported', 'unsupported'));
      });
      final direct = HostConnection(
        client: DshClient.withCarrier(carrier),
        label: 'Desk',
        kind: HostKind.computer,
        hostId: HostRef.thisComputer.id,
        isLocal: false,
        hasDsh: false,
      );
      final dshConnection = HostConnection(
        client: DshClient.withCarrier(carrier),
        label: 'Desk',
        kind: HostKind.computer,
        hostId: HostRef.thisComputer.id,
        isLocal: false,
        hasDsh: true,
      );
      await tester.pumpWidget(
        _wrapApp(const AgentsPage(), [
          activeHostProvider.overrideWith(_FixedThisComputerHost.new),
          defaultHostProvider.overrideWithValue(HostRef.thisComputer),
          thisHostAgentsConnectionProvider.overrideWithValue(direct),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(dshConnection)),
          agentBackendChoiceProvider.overrideWith(() => _FixedBackendChoice('codex')),
          agentHostProvider(HostRef.thisComputer).overrideWith(() => _UnsupportedAgentHost(HostRef.thisComputer)),
          modelChannelsProvider.overrideWith((ref) async => null),
        ]),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('agent-use-dsh')), findsOneWidget);
      expect(find.text('DSH ACP Wrapper'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AgentSessionDrawerList and AgentChatScreen stay online via direct local agent host while dsh web loads', (
      tester,
    ) async {
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          if (request['op'] == 'sessions') {
            return const RpcOk({
              'sessions': [
                {'id': 's1', 'title': 'Saved Codex Chat', 'cwd': '/work', 'updatedAt': 1700000000000},
              ],
            });
          }
          return const RpcOk({
            'v': 1,
            'backends': [
              {
                'id': 'codex',
                'label': 'Codex',
                'acp': false,
                'installed': true,
                'cliFound': true,
                'status': 'ready',
                'auth': 'ok',
              },
            ],
            'live': <Object?>[],
          });
        }
        return const RpcError(DshRemoteException('unsupported', 'unsupported'));
      });
      final direct = HostConnection(
        client: DshClient.withCarrier(carrier),
        label: 'Desk',
        kind: HostKind.computer,
        hostId: HostRef.thisComputer.id,
        isLocal: false,
        hasDsh: false,
      );
      final chat = _RecordingAgentChat();
      final overrides = <Override>[
        activeHostProvider.overrideWith(_FixedThisComputerHost.new),
        defaultHostProvider.overrideWithValue(HostRef.thisComputer),
        thisHostAgentsConnectionProvider.overrideWithValue(direct),
        activeConnectionProvider.overrideWith((ref) => const AsyncLoading()),
        localConnectionProvider.overrideWith(NoLocalEngine.new),
        sessionsProvider.overrideWith(() => FakeSessions()),
        engineSettingsProvider.overrideWith(_NoEngineSettings.new),
        settingsProvider.overrideWith(() => TestSettings()),
        agentBackendChoiceProvider.overrideWith(() => _FixedBackendChoice('codex')),
        agentChatProvider.overrideWith(() => chat),
      ];

      await tester.pumpWidget(_wrapApp(AgentSessionDrawerList(onClose: () {}), overrides));
      await tester.pumpAndSettle();
      expect(find.text('Saved Codex Chat'), findsOneWidget);
      expect(carrier.calls.any((c) => c.$2['op'] == 'sessions'), isTrue);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(_wrapApp(const AgentChatScreen(), overrides));
      await tester.pumpAndSettle();
      final composer = tester.widget<Composer>(find.byType(Composer));
      expect(composer.connected, isTrue);
      await tester.enterText(find.byType(TextField), 'hello from direct host');
      await tester.pump();
      composer.onSend();
      await tester.pump();
      expect(chat.sent, ['hello from direct host']);
      expect(tester.takeException(), isNull);
    });
  });

  group('default startup agent', () {
    tearDown(AgentBackendChoiceController.resetPreload);

    test('preload resolves startup agent and last-used choice symmetrically on desktop and mobile', () async {
      for (final defaultHost in [HostRef.thisComputer, HostRef.local]) {
        final choiceKey = AgentBackendChoiceController.keyFor(defaultHost);
        final startupKey = StartupAgentController.keyFor(defaultHost);

        // Follow last used (default): uses agent_backend.<kind>.<id>.
        SharedPreferences.setMockInitialValues({choiceKey: 'codex'});
        await AgentBackendChoiceController.preload(defaultHost: defaultHost);
        var container = ProviderContainer(
          overrides: [
            defaultHostProvider.overrideWithValue(defaultHost),
            activeHostProvider.overrideWith(() => _ConstantActiveHost(defaultHost)),
          ],
        );
        expect(container.read(agentBackendChoiceProvider), 'codex');
        expect(container.read(activeAgentBackendProvider), 'codex', reason: 'no DSH flash while connecting');
        expect(container.read(startupAgentProvider), isNull);
        container.dispose();

        // Explicit DSH overrides last-used external agent.
        SharedPreferences.setMockInitialValues({startupKey: dshStartupAgentId, choiceKey: 'codex'});
        await AgentBackendChoiceController.preload(defaultHost: defaultHost);
        container = ProviderContainer(
          overrides: [
            defaultHostProvider.overrideWithValue(defaultHost),
            activeHostProvider.overrideWith(() => _ConstantActiveHost(defaultHost)),
          ],
        );
        expect(container.read(agentBackendChoiceProvider), isNull);
        expect(container.read(activeAgentBackendProvider), isNull);
        expect(container.read(startupAgentProvider), dshStartupAgentId);
        container.dispose();

        // Explicit external agent overrides unset/DSH and survives temporary select(null).
        SharedPreferences.setMockInitialValues({startupKey: 'acp:agy'});
        await AgentBackendChoiceController.preload(defaultHost: defaultHost);
        container = ProviderContainer(
          overrides: [
            defaultHostProvider.overrideWithValue(defaultHost),
            activeHostProvider.overrideWith(() => _ConstantActiveHost(defaultHost)),
          ],
        );
        expect(container.read(agentBackendChoiceProvider), 'acp:agy');
        expect(container.read(activeAgentBackendProvider), 'acp:agy');
        await container.read(agentBackendChoiceProvider.notifier).select(null);
        expect(container.read(agentBackendChoiceProvider), isNull);
        expect(container.read(startupAgentProvider), 'acp:agy');
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(startupKey), 'acp:agy');
        expect(prefs.getString(choiceKey), isNull);
        container.dispose();
      }
    });

    test('thisComputer derives native DSH and new-chat cwd without opening activeConnectionProvider', () async {
      var connectionOpened = false;
      final container = ProviderContainer(
        overrides: [
          defaultHostProvider.overrideWithValue(HostRef.thisComputer),
          activeHostProvider.overrideWith(_FixedThisComputerHost.new),
          dshPresenceProvider.overrideWith(() => _ConstantDshPresence(const DshPresence(installed: false))),
          activeConnectionProvider.overrideWith((ref) {
            connectionOpened = true;
            return const AsyncData<HostConnection?>(null);
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(dshPresenceProvider.future);
      expect(container.read(activeHostHasNativeDshProvider), isFalse);
      expect(container.read(agentNewChatCwdProvider), isNull);
      expect(connectionOpened, isFalse);
      expect(container.exists(activeConnectionProvider), isFalse);
    });

    test('activeHostHasNativeDshProvider keeps native DSH true when lazily stopped on thisComputer', () async {
      final client = DshClient.withCarrier(_FakeScanCarrier((_, _) async => const RpcOk({})));
      addTearDown(client.close);
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _ConstantActiveHost(HostRef.thisComputer)),
          activeConnectionProvider.overrideWith(
            (_) => AsyncData(HostConnection(client: client, isLocal: false, kind: HostKind.computer, hasDsh: false)),
          ),
          dshPresenceProvider.overrideWith(() => _ConstantDshPresence(const DshPresence(installed: true, running: false))),
        ],
      );
      addTearDown(container.dispose);
      await container.read(dshPresenceProvider.future);
      expect(container.read(activeHostHasNativeDshProvider), isTrue);
    });

    test('switching from a fixed startup agent back to follow-last-used reopens the active engine', () async {
      const host = HostRef.thisComputer;
      SharedPreferences.setMockInitialValues({
        AgentBackendChoiceController.keyFor(host): 'claude',
        StartupAgentController.keyFor(host): 'codex',
      });
      await AgentBackendChoiceController.preload(defaultHost: host);
      final first = ProviderContainer(overrides: [activeHostProvider.overrideWith(() => _ConstantActiveHost(host))]);
      expect(first.read(agentBackendChoiceProvider), 'codex');
      await first.read(startupAgentProvider.notifier).set(null);
      first.dispose();

      await AgentBackendChoiceController.preload(defaultHost: host);
      final relaunched = ProviderContainer(
        overrides: [activeHostProvider.overrideWith(() => _ConstantActiveHost(host))],
      );
      addTearDown(relaunched.dispose);
      expect(relaunched.read(agentBackendChoiceProvider), 'codex');
    });

    testWidgets('StartupAgentRow opens picker and persists selection', (tester) async {
      SharedPreferences.setMockInitialValues({});
      AgentBackendChoiceController.resetPreload();
      final carrier = _FakeScanCarrier((endpoint, request) async {
        if (endpoint == agentBackendsCallEndpoint) {
          return const RpcOk({
            'v': 1,
            'backends': [
              {
                'id': 'acp:agy',
                'label': 'Antigravity',
                'acp': true,
                'installed': true,
                'cliFound': true,
                'version': '1.2.3',
                'status': 'ready',
              },
            ],
            'live': <Object?>[],
          });
        }
        return const RpcError(DshRemoteException('unsupported', 'unsupported'));
      });
      await tester.pumpWidget(
        _wrapApp(
          const Scaffold(body: StartupAgentRow()),
          _baseOverrides(carrier),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('agents-startup')), findsOneWidget);
      expect(find.text('跟随上次'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('agents-startup')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('startup-agent-option-last')), findsOneWidget);
      expect(find.byKey(const ValueKey('startup-agent-option-dsh')), findsOneWidget);
      expect(find.byKey(const ValueKey('startup-agent-option-acp:agy')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('startup-agent-option-acp:agy')));
      await tester.pumpAndSettle();
      expect(find.text('Antigravity'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(StartupAgentController.keyFor(_testHost)), 'acp:agy');

      await tester.tap(find.byKey(const ValueKey('agents-startup')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('startup-agent-option-last')));
      await tester.pumpAndSettle();
      expect(find.text('跟随上次'), findsOneWidget);
      expect(prefs.getString(StartupAgentController.keyFor(_testHost)), isNull);
      expect(tester.takeException(), isNull);
    });
  });
}

class _ConstantActiveHost extends ActiveHostController {
  _ConstantActiveHost(this._host);
  final HostRef _host;

  @override
  HostRef build() => _host;
}

class _MutableActiveHost extends ActiveHostController {
  _MutableActiveHost(this._host);
  HostRef _host;

  @override
  HostRef build() => _host;

  void switchTo(HostRef host) {
    _host = host;
    state = host;
  }
}

class _RecordingDefaults extends AgentChatDefaultsController {
  // ignore: use_super_parameters
  _RecordingDefaults(String backend) : super(backend);
  final picks = <Object?>[];

  @override
  AgentChatDefaults build() => const AgentChatDefaults(
    loaded: true,
    learned: true,
    models: [
      AgentOption(id: 'm1', label: 'Model One'),
      AgentOption(id: 'm2', label: 'Model Two'),
    ],
    modes: [AgentOption(id: 'default', label: 'Default')],
  );

  @override
  Future<void> pick({Object? model, Object? mode, Object? effort}) async {
    picks.add(model);
  }
}

class _DelayedChannelActions extends ModelChannelActions {
  // ignore: use_super_parameters
  _DelayedChannelActions(Ref ref, this.started, this.release) : super(ref);
  final Completer<void> started;
  final Completer<void> release;

  @override
  Future<ModelChannelUseResult> switchChannel({required String backend, String? channelId, String? current}) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    return const ModelChannelUseResult(state: ModelChannels());
  }
}

class _ConstantDshPresence extends DshPresenceController {
  _ConstantDshPresence(this._value);
  final DshPresence _value;

  @override
  Future<DshPresence?> build() async => _value;

  @override
  Future<void> start() async {}

  @override
  Future<void> install() async {}
}

class _FixedBackendChoice extends AgentBackendChoiceController {
  _FixedBackendChoice(this._backend);
  final String? _backend;

  @override
  String? build() => _backend;
}

class _DelayedBackendChoice extends AgentBackendChoiceController {
  _DelayedBackendChoice(this.started, this.release);
  final Completer<void> started;
  final Completer<void> release;

  @override
  String? build() => null;

  @override
  Future<void> select(String? backendId) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    state = backendId;
  }
}

class _NoEngineSettings extends EngineSettingsController {
  @override
  Future<EngineSettings?> build() async => null;
}

class _RecordingAgentChat extends AgentChatController {
  final sent = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(backendId: 'codex', connected: true);
  }

  @override
  Future<bool> send(String text, {bool steer = false, List<DraftAttachment> images = const []}) async {
    sent.add(text);
    return true;
  }
}

class _InstructionChat extends AgentChatController {
  final saved = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(
      backendId: 'codex',
      connected: true,
      session: const AgentLiveSession(
        key: 'codex/s',
        backendId: 'codex',
        sessionId: 's',
        cwd: '/work',
        status: 'running',
      ),
    );
  }

  @override
  Future<String> instructionFile(String path) async => 'old';

  @override
  Future<void> saveInstructionFile(String path, String text) async {
    saved.add(text);
  }
}

class _InventoryChat extends AgentChatController {
  final reconnected = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(
      backendId: 'codex',
      connected: true,
      session: const AgentLiveSession(
        key: 'codex/s',
        backendId: 'codex',
        sessionId: 's',
        cwd: '/work',
        status: 'running',
      ),
      capabilities: const AgentSessionCapabilities(mcpReconnect: true, mcpToggle: true),
    );
  }

  @override
  Future<AgentInventory?> inventory() async => AgentInventory.fromJson({
    'mcpServers': [
      {'name': 'github', 'status': 'connected', 'toolCount': 26, 'scope': 'user'},
    ],
  });

  @override
  Future<void> reconnectMcp(String server) async {
    reconnected.add(server);
  }
}

class _UsageChat extends AgentChatController {
  final compacted = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(
      backendId: 'codex',
      connected: true,
      capabilities: const AgentSessionCapabilities(compact: true),
    );
  }

  @override
  Future<AgentContextUsage?> contextUsage() async => null;

  @override
  Future<void> compact() async {
    compacted.add('codex');
  }
}

class _LaneChat extends AgentChatController {
  final stopped = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    final transcript = AgentTranscript()
      ..reset([
        {
          'type': 'subagent.start',
          'agentId': 'agent-1',
          'parentCallId': 'call-1',
          'description': 'Explore',
          'kind': 'explore',
          'time': 1000,
        },
      ]);
    return AgentChatView(
      backendId: 'codex',
      connected: true,
      transcript: transcript,
      capabilities: const AgentSessionCapabilities(subagents: true),
    );
  }

  @override
  Future<void> stopSubagent(String agentId) async {
    stopped.add(agentId);
  }
}

class _HistoryChat extends AgentChatController {
  final resumed = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(backendId: 'codex', connected: true);
  }

  @override
  Future<void> resume(AgentSessionSummary summary) async {
    resumed.add(summary.id);
  }
}

class _HistorySessions extends AgentSessionsController {
  _HistorySessions() : super(null);

  @override
  AgentSessionsState build() => const AgentSessionsState(
    sessions: [AgentSessionSummary(id: 'old', title: 'Old', cwd: '/work')],
    loaded: true,
  );

  @override
  void refreshIfStale() {}
}

class _FixedThisComputerHost extends ActiveHostController {
  @override
  HostRef build() => HostRef.thisComputer;
}
