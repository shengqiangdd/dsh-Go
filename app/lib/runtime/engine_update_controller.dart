/// The client side of engine-layer updates (docs/design/engine-auto-update.md §4.2).
///
/// Check → download → wait for idle → stop → native install → start again.
/// Downloads may happen while the engine is running; only the install waits
/// for an idle phone (see engine_update_policy.dart).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/engine_control.dart';
import '../state/phone_state.dart';
import '../state/sessions_state.dart';
import '../state/update_state.dart' show updateHttpProvider;
import '../update/downloader.dart';
import '../update/update_config.dart';
import 'engine_update.dart';
import 'engine_update_policy.dart';
import 'runtime_bridge.dart';
import 'runtime_state.dart';

enum EngineUpdateStage { idle, checking, downloading, ready, installing, failed }

class EngineUpdateState {
  const EngineUpdateState({this.stage = EngineUpdateStage.idle, this.offer, this.archivePath, this.error});

  final EngineUpdateStage stage;
  final EngineUpdateOffer? offer;
  final String? archivePath;
  final String? error;

  EngineUpdateState copyWith({
    EngineUpdateStage? stage,
    EngineUpdateOffer? offer,
    String? archivePath,
    String? error,
  }) => EngineUpdateState(
    stage: stage ?? this.stage,
    offer: offer ?? this.offer,
    archivePath: archivePath ?? this.archivePath,
    error: error ?? this.error,
  );
}

final engineUpdateProvider = NotifierProvider<EngineUpdateController, EngineUpdateState>(EngineUpdateController.new);

class EngineUpdateController extends Notifier<EngineUpdateState> {
  static const checkedKey = 'engine_update_checked_at';
  static const sequenceKey = 'engine_update_sequence';
  static const pendingKey = 'engine_update_pending';
  static const checkInterval = Duration(hours: 24);

  Future<void>? _running;

  @override
  EngineUpdateState build() => const EngineUpdateState();

  /// The launch / resume check: throttled to one feed GET per [checkInterval],
  /// then downloads a newer offer in the background.
  Future<void> checkAndDownloadIfDue() => _running ??= _checkAndDownload().whenComplete(() => _running = null);

  Future<void> _checkAndDownload() async {
    // A downloaded offer waits for the phone to become idle; every resume
    // retries the gate before considering another feed check.
    if (state.stage == EngineUpdateStage.ready) {
      await installWhenIdle();
      return;
    }
    final status = ref.read(localRuntimeProvider).status;
    final abi = status.abi;
    final baseId = status.baseId;
    if (abi == null || baseId == null) return;
    if (state.stage == EngineUpdateStage.downloading || state.stage == EngineUpdateStage.installing) return;

    final prefs = await SharedPreferences.getInstance();
    // A download that finished before the app was killed still waits to be
    // installed: pick it up before the 24 h feed throttle would hide it.
    if (await _restorePending(prefs)) {
      await installWhenIdle();
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (prefs.getInt(checkedKey) ?? 0) < checkInterval.inMilliseconds) return;

    state = state.copyWith(stage: EngineUpdateStage.checking, error: null);
    try {
      final http = ref.read(updateHttpProvider);
      final response = await http.get(engineUpdateFeedUri(abi), timeout: const Duration(seconds: 15));
      if (response.status != 200) {
        await response.discard();
        state = state.copyWith(stage: EngineUpdateStage.idle);
        return;
      }
      final feed = EngineUpdateFeed.parse(await response.text());
      if (feed == null) {
        state = state.copyWith(stage: EngineUpdateStage.idle);
        return;
      }
      final offer = selectEngineUpdate(
        feed,
        abi: abi,
        baseId: baseId,
        lastSequence: prefs.getInt(sequenceKey) ?? 0,
      );
      if (offer == null) {
        await prefs.setInt(checkedKey, now);
        state = state.copyWith(stage: EngineUpdateStage.idle);
        return;
      }

      state = state.copyWith(stage: EngineUpdateStage.downloading, offer: offer);
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/runtime-engine');
      final outcome = await ApkDownloader(http: http, directory: directory).download(
        fileName: offer.archiveName,
        sha256: offer.archiveSha256,
        urls: [DownloadUrl(engineUpdateArchiveUri(abi, offer.archiveName), mirrorId: null, label: 'dl.chimneys.ai')],
        expectedSize: offer.archiveSize,
      );
      if (!ref.mounted) return;
      switch (outcome) {
        case DownloadDone(:final file):
          await prefs.setString(pendingKey, jsonEncode(offer.toJson()));
          state = state.copyWith(stage: EngineUpdateStage.ready, archivePath: file.path, error: null);
          await installWhenIdle();
        case DownloadFailed(:final failure):
          await prefs.setInt(checkedKey, now);
          state = state.copyWith(stage: EngineUpdateStage.failed, error: 'download_${failure.name}');
        case DownloadCancelled():
          state = state.copyWith(stage: EngineUpdateStage.idle);
      }
    } catch (error) {
      if (ref.mounted) state = state.copyWith(stage: EngineUpdateStage.failed, error: '$error');
    }
  }

  /// Stops the engine, installs the downloaded archive, and starts it again if
  /// it was running. False when the phone is not idle (stay [ready]) or the
  /// install failed.
  Future<bool> installWhenIdle() async {
    final offer = state.offer;
    final path = state.archivePath;
    if (offer == null || path == null || state.stage == EngineUpdateStage.installing) return false;
    if (!engineUpdateIdle(_gate())) return false;

    final wasRunning = ref.read(localRuntimeProvider).status.phase == RuntimePhase.running;
    state = state.copyWith(stage: EngineUpdateStage.installing, error: null);
    try {
      // Snapshot again right before stopping: a session may have started
      // while the archive was downloading or the gate was being read.
      if (!engineUpdateIdle(_gate())) {
        state = state.copyWith(stage: EngineUpdateStage.ready);
        return false;
      }
      if (!await EngineControl.stopAndWait(ref.container)) {
        state = state.copyWith(stage: EngineUpdateStage.failed, error: 'runtime_not_stopped');
        return false;
      }
      await ref.read(runtimeBridgeProvider).installEngineUpdate(
        path: path,
        runtimeVersion: offer.runtimeVersion,
        sequence: offer.sequence,
        baseId: offer.baseId,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingKey);
      await prefs.setInt(sequenceKey, offer.sequence);
      await prefs.setInt(checkedKey, DateTime.now().millisecondsSinceEpoch);
      if (wasRunning) await ref.read(localRuntimeProvider.notifier).start();
      state = const EngineUpdateState();
      return true;
    } catch (error) {
      // The archive was rejected (base mismatch, corrupt tree): do not retry it
      // on every launch; the next feed check is 24 h away.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingKey);
      await prefs.setInt(checkedKey, DateTime.now().millisecondsSinceEpoch);
      if (ref.mounted) state = state.copyWith(stage: EngineUpdateStage.failed, error: '$error');
      return false;
    }
  }

  /// Restores a downloaded offer from the previous process. True when its
  /// archive is still there and the state is now [EngineUpdateStage.ready].
  Future<bool> _restorePending(SharedPreferences prefs) async {
    final raw = prefs.getString(pendingKey);
    if (raw == null) return false;
    EngineUpdateOffer? offer;
    try {
      offer = EngineUpdateOffer.tryParse(jsonDecode(raw));
    } on FormatException {
      offer = null;
    }
    if (offer == null) {
      await prefs.remove(pendingKey);
      return false;
    }
    final support = await getApplicationSupportDirectory();
    final file = File('${support.path}/runtime-engine/${offer.archiveName}');
    if (!await file.exists()) {
      await prefs.remove(pendingKey);
      return false;
    }
    if (!ref.mounted) return false;
    state = EngineUpdateState(stage: EngineUpdateStage.ready, offer: offer, archivePath: file.path);
    return true;
  }

  EngineUpdateGate _gate() {
    final status = ref.read(localRuntimeProvider).status;
    final phone = ref.read(phoneProvider).status;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return EngineUpdateGate(
      phase: status.phase,
      rootMaintenanceEnabled: status.rootMaintenanceEnabled,
      anySessionRunning: ref.read(sessionsProvider.notifier).allSessions.any((s) => s.running),
      longBackgroundTask: status.backgroundTask?.longRunning == true,
      phoneTaskActive: phone.task.active || phone.tasks.any((t) => t.active),
      appForeground: lifecycle == null || lifecycle == AppLifecycleState.resumed,
    );
  }
}
