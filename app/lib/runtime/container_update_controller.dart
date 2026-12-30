/// Manual container (base + engine) updates: check → confirm → download → stop
/// → native install → start again. Never runs automatically; the user is
/// warned that apt/pip packages outside /root are not carried.
library;

import 'dart:async';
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
import '../update/update_http.dart';
import 'container_update.dart';
import 'engine_update_policy.dart';
import 'runtime_bridge.dart';
import 'runtime_state.dart';

enum ContainerUpdateStage { idle, checking, available, downloading, installing, upToDate, failed }

class ContainerUpdateState {
  const ContainerUpdateState({
    this.stage = ContainerUpdateStage.idle,
    this.offer,
    this.offers = const [],
    this.channel = 'stable',
    this.error,
  });

  final ContainerUpdateStage stage;
  final ContainerUpdateOffer? offer;
  final List<ContainerUpdateOffer> offers;
  final String channel;
  final String? error;

  ContainerUpdateState copyWith({
    ContainerUpdateStage? stage,
    ContainerUpdateOffer? offer,
    List<ContainerUpdateOffer>? offers,
    String? channel,
    String? error,
    bool clearError = false,
  }) => ContainerUpdateState(
    stage: stage ?? this.stage,
    offer: offer ?? this.offer,
    offers: offers ?? this.offers,
    channel: channel ?? this.channel,
    error: clearError ? null : error ?? this.error,
  );
}

final containerUpdateProvider = NotifierProvider<ContainerUpdateController, ContainerUpdateState>(
  ContainerUpdateController.new,
);

class ContainerUpdateController extends Notifier<ContainerUpdateState> {
  static const sequenceKey = 'container_update_sequence';
  static const channelKey = 'container_update_channel';
  static const feedOverrideKey = 'container_update_feed_url';

  @override
  ContainerUpdateState build() => const ContainerUpdateState();

  Future<bool> check() async {
    if (state.stage == ContainerUpdateStage.checking ||
        state.stage == ContainerUpdateStage.downloading ||
        state.stage == ContainerUpdateStage.installing) {
      return false;
    }
    final status = ref.read(localRuntimeProvider).status;
    final abi = status.abi;
    if (abi == null) return false;
    final prefs = await SharedPreferences.getInstance();
    final channel = prefs.getString(channelKey) ?? 'stable';
    final override = prefs.getString(feedOverrideKey)?.trim() ?? '';
    state = state.copyWith(stage: ContainerUpdateStage.checking, channel: channel, clearError: true);
    try {
      final http = ref.read(updateHttpProvider);
      final uri = override.isNotEmpty ? Uri.parse(override) : containerUpdateFeedUri(abi, channel: channel);
      final response = await http.get(uri, timeout: const Duration(seconds: 15));
      if (response.status != 200) {
        await response.discard();
        if (ref.mounted) state = state.copyWith(stage: ContainerUpdateStage.failed, error: 'http_${response.status}');
        return false;
      }
      final feed = ContainerUpdateFeed.parse(await response.text());
      if (feed == null) {
        if (ref.mounted) state = state.copyWith(stage: ContainerUpdateStage.failed, error: 'feed');
        return false;
      }
      final offers = [
        for (final offer in feed.offers)
          if (feed.abi == abi &&
              offer.sequence > (prefs.getInt(sequenceKey) ?? 0) &&
              offer.runtimeVersion != status.installedVersion)
            offer,
      ]..sort((a, b) => a.sequence.compareTo(b.sequence));
      if (!ref.mounted) return false;
      state = offers.isEmpty
          ? const ContainerUpdateState(stage: ContainerUpdateStage.upToDate)
          : ContainerUpdateState(
              stage: ContainerUpdateStage.available,
              offer: offers.last,
              offers: offers,
              channel: channel,
            );
      return offers.isNotEmpty;
    } catch (error) {
      if (ref.mounted) state = state.copyWith(stage: ContainerUpdateStage.failed, error: '$error');
      return false;
    }
  }

  Future<bool> setChannel(String channel) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(channelKey, channel);
    if (ref.mounted) state = ContainerUpdateState(channel: channel);
    return check();
  }

  /// Select an older available offer (the UI still confirms before installing).
  void selectOffer(ContainerUpdateOffer offer) {
    if (!state.offers.any((o) => o.sequence == offer.sequence)) return;
    if (ref.mounted) state = state.copyWith(offer: offer);
  }

  Future<bool> setFeedOverride(String? url) async {
    final prefs = await SharedPreferences.getInstance();
    final value = url?.trim() ?? '';
    if (value.isEmpty) {
      await prefs.remove(feedOverrideKey);
    } else {
      await prefs.setString(feedOverrideKey, value);
    }
    if (ref.mounted) state = state.copyWith(clearError: true);
    return check();
  }

  /// Download both layers and install them after stopping the engine. The
  /// caller must have confirmed the data-loss warning for apt/pip packages.
  Future<bool> install() async {
    final offer = state.offer;
    if (offer == null ||
        state.stage == ContainerUpdateStage.downloading ||
        state.stage == ContainerUpdateStage.installing) {
      return false;
    }
    if (!engineUpdateIdle(_gate())) {
      state = state.copyWith(error: 'busy');
      return false;
    }
    final wasRunning = ref.read(localRuntimeProvider).status.phase == RuntimePhase.running;
    state = state.copyWith(stage: ContainerUpdateStage.downloading, clearError: true);
    try {
      final http = ref.read(updateHttpProvider);
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/runtime-container');
      final base = await _download(http, directory, offer.base, containerUpdateArchiveUri);
      if (base == null) throw StateError('base_download_failed');
      final engine = await _download(http, directory, offer.engine, containerUpdateArchiveUri);
      if (engine == null) throw StateError('engine_download_failed');
      if (!ref.mounted) return false;
      if (!engineUpdateIdle(_gate())) {
        state = state.copyWith(stage: ContainerUpdateStage.available, error: 'busy');
        return false;
      }
      if (!await EngineControl.stopAndWait(ref.container)) {
        state = state.copyWith(stage: ContainerUpdateStage.failed, error: 'runtime_not_stopped');
        return false;
      }
      state = state.copyWith(stage: ContainerUpdateStage.installing);
      await ref.read(runtimeBridgeProvider).installContainerUpdate(
        basePath: base.path,
        enginePath: engine.path,
        runtimeVersion: offer.runtimeVersion,
        sequence: offer.sequence,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(sequenceKey, offer.sequence);
      if (wasRunning) await ref.read(localRuntimeProvider.notifier).start();
      if (ref.mounted) state = const ContainerUpdateState();
      return true;
    } catch (error) {
      if (ref.mounted) {
        state = state.copyWith(stage: ContainerUpdateStage.failed, error: '$error');
      }
      return false;
    }
  }

  /// Restore the previous base/engine tree; current /root is carried over.
  Future<bool> rollback() async {
    if (state.stage == ContainerUpdateStage.downloading ||
        state.stage == ContainerUpdateStage.installing) {
      return false;
    }
    if (!engineUpdateIdle(_gate())) {
      state = state.copyWith(error: 'busy');
      return false;
    }
    final wasRunning = ref.read(localRuntimeProvider).status.phase == RuntimePhase.running;
    state = state.copyWith(stage: ContainerUpdateStage.installing, clearError: true);
    try {
      if (!await EngineControl.stopAndWait(ref.container)) {
        state = state.copyWith(stage: ContainerUpdateStage.failed, error: 'runtime_not_stopped');
        return false;
      }
      await ref.read(runtimeBridgeProvider).rollbackContainerUpdate();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(sequenceKey);
      if (wasRunning) await ref.read(localRuntimeProvider.notifier).start();
      if (ref.mounted) state = const ContainerUpdateState();
      return true;
    } catch (error) {
      if (ref.mounted) state = state.copyWith(stage: ContainerUpdateStage.failed, error: '$error');
      return false;
    }
  }

  Future<File?> _download(
    UpdateHttp http,
    Directory directory,
    ContainerArchive archive,
    Uri Function(String abi, String name) uri,
  ) async {
    final abi = ref.read(localRuntimeProvider).status.abi;
    if (abi == null) return null;
    final outcome = await ApkDownloader(http: http, directory: directory).download(
      fileName: archive.name,
      sha256: archive.sha256,
      urls: [DownloadUrl(uri(abi, archive.name), mirrorId: null, label: 'dl.chimneys.ai')],
      expectedSize: archive.size,
    );
    return switch (outcome) {
      DownloadDone(:final file) => file,
      DownloadFailed() || DownloadCancelled() => null,
    };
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
