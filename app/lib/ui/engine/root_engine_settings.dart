import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../common/brief_notice.dart';
import '../settings/settings_widgets.dart';

/// Root/chroot launch is an engine launch choice, so it lives on the engine
/// page instead of developer options.
class RootEngineSettings extends ConsumerStatefulWidget {
  const RootEngineSettings({super.key});

  @override
  ConsumerState<RootEngineSettings> createState() => _RootEngineSettingsState();
}

class _RootEngineSettingsState extends ConsumerState<RootEngineSettings> {
  bool _saving = false;
  bool _checking = false;
  Map<String, dynamic>? _check;

  @override
  Widget build(BuildContext context) {
    final runtime = ref.watch(localRuntimeProvider);
    final status = runtime.status;
    final l10n = context.l10n;
    final stopped = !status.phase.isBusy && status.phase != RuntimePhase.running;
    final enabled = runtime.loaded && stopped && !_saving && (status.rootRuntimeAvailable || status.rootRuntimeEnabled);
    final hint = !status.rootRuntimeAvailable
        ? l10n.phoneRootUnavailable
        : status.rootRuntimeFallbackReason == 'rootPermissionLost'
        ? l10n.phoneRootPermissionLost
        : !stopped
        ? l10n.phoneDirectStopFirst
        : status.inSafeMode
        ? l10n.phoneRootSafeHint
        : l10n.phoneRootHint;
    return SettingsSection(
      title: l10n.phoneRootEngine,
      children: [
        SettingsSwitchTile(
          key: const ValueKey('root-engine-switch'),
          title: l10n.phoneRootEngine,
          subtitle: hint,
          value: status.rootRuntimeEnabled,
          onChanged: enabled ? _changeRoot : null,
        ),
        if (status.rootRuntimeEnabled)
          SettingsSegmentTile<String>(
            key: const ValueKey('root-launch-mode'),
            title: l10n.phoneRootLaunchTitle,
            subtitle: status.rootChrootFallbackReason != null ? l10n.phoneRootLaunchFallback : l10n.phoneRootLaunchHint,
            segments: const [PillSegment('proot', 'PRoot'), PillSegment('chroot', 'chroot')],
            selected: status.rootLaunchMode,
            onChanged: stopped && !_saving
                ? (mode) {
                    if (mode != status.rootLaunchMode) unawaited(_changeMode(mode));
                  }
                : null,
          ),
        if (status.rootRuntimeEnabled)
          SettingsTile(
            key: const ValueKey('root-chroot-check'),
            title: l10n.phoneChrootCheck,
            subtitle: _checking
                ? l10n.phoneChrootChecking
                : _check == null
                ? l10n.phoneChrootCheckHint
                : _summary(l10n, _check!),
            onTap: _checking ? null : _checkChroot,
          ),
      ],
    );
  }

  String _summary(L10n l10n, Map<String, dynamic> result) {
    final reason = result['preflight'] as String?;
    final su = result['su'] == true;
    final map = result['tools'] is Map ? result['tools'] as Map : const {};
    final tools = map.values.where((v) => v == true).length;
    if (reason == null && su) return '${l10n.phoneChrootCheckOk} · su ✓ · $tools/${map.length}';
    return '${l10n.phoneChrootCheckFailed(reason ?? 'chrootUnavailable')} · su ${su ? '✓' : '✗'} · $tools/${map.length}';
  }

  Future<void> _checkChroot() async {
    setState(() => _checking = true);
    try {
      final result = await ref.read(runtimeBridgeProvider).checkChroot();
      if (mounted) setState(() => _check = result);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.phoneDirectChangeFailed);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _changeRoot(bool value) async {
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setRootRuntime(value);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.phoneRootChangeFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeMode(String mode) async {
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setRootLaunchMode(mode);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.phoneRootChangeFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}
