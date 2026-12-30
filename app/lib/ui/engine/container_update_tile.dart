import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/container_update.dart';
import '../../runtime/container_update_controller.dart';
import '../../runtime/runtime_state.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../settings/settings_widgets.dart';

/// Manual container update entry in 设置 › 引擎 › 运行时.
class ContainerUpdateTile extends ConsumerWidget {
  const ContainerUpdateTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final state = ref.watch(containerUpdateProvider);
    final status = ref.watch(localRuntimeProvider).status;
    final offer = state.offer;
    final version = offer?.ubuntuVersion ?? offer?.runtimeVersion ?? status.ubuntuVersion ?? '—';
    final (title, subtitle, onTap) = switch (state.stage) {
      ContainerUpdateStage.idle => (
        l10n.containerUpdateCheck,
        l10n.containerUpdateHint(status.ubuntuVersion ?? '—'),
        () => unawaited(ref.read(containerUpdateProvider.notifier).check()),
      ),
      ContainerUpdateStage.checking => (l10n.containerUpdateChecking, null, null),
      ContainerUpdateStage.available => (
        l10n.containerUpdateAvailable(version),
        state.error == 'busy'
            ? l10n.containerUpdateBusy
            : offer != null && offer.notes.isNotEmpty
            ? offer.notes
            : l10n.containerUpdateConfirmBody,
        () => unawaited(_confirm(context, ref)),
      ),
      ContainerUpdateStage.downloading => (l10n.containerUpdateDownloading, null, null),
      ContainerUpdateStage.installing => (l10n.containerUpdateInstalling, null, null),
      ContainerUpdateStage.upToDate => (
        l10n.containerUpdateUpToDate,
        l10n.containerUpdateHint(status.ubuntuVersion ?? '—'),
        () => unawaited(ref.read(containerUpdateProvider.notifier).check()),
      ),
      ContainerUpdateStage.failed => (
        l10n.containerUpdateRetry,
        state.error == 'busy'
            ? l10n.containerUpdateBusy
            : l10n.containerUpdateFailed(state.error ?? ''),
        offer != null
            ? () => unawaited(_confirm(context, ref))
            : () => unawaited(ref.read(containerUpdateProvider.notifier).check()),
      ),
    };
    return SettingsTile(
      key: const ValueKey('container-update'),
      title: title,
      subtitle: subtitle,
      onTap: onTap,
    );
  }

  Future<void> _confirm(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final offer = ref.read(containerUpdateProvider).offer;
    if (offer == null) return;
    final version = offer.ubuntuVersion.isNotEmpty ? offer.ubuntuVersion : offer.runtimeVersion;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.containerUpdateConfirmTitle(version)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.containerUpdateConfirmBody),
            const SizedBox(height: 12),
            Text(l10n.containerUpdateBackupHint, style: Theme.of(dialog).textTheme.bodySmall),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('container-update-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.containerUpdateAction),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final installed = await ref.read(containerUpdateProvider.notifier).install();
    if (!installed && context.mounted && ref.read(containerUpdateProvider).error == 'busy') {
      showBriefNotice(context, l10n.containerUpdateBusy);
    }
  }
}

/// Version picker when the feed carries more than the newest offer.
class ContainerUpdateVersionTile extends ConsumerWidget {
  const ContainerUpdateVersionTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final state = ref.watch(containerUpdateProvider);
    final offer = state.offer;
    if (state.stage != ContainerUpdateStage.available || offer == null || state.offers.length <= 1) {
      return const SizedBox.shrink();
    }
    return SettingsTile(
      key: const ValueKey('container-update-version'),
      title: l10n.containerUpdateVersionTitle,
      value: Text(offer.ubuntuVersion),
      onTap: () => _pick(context, ref),
    );
  }

  Future<void> _pick(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final offers = ref.read(containerUpdateProvider).offers;
    final current = ref.read(containerUpdateProvider).offer;
    final picked = await showModalBottomSheet<ContainerUpdateOffer>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(title: Text(l10n.containerUpdateVersionTitle, style: Theme.of(sheet).textTheme.titleMedium)),
            for (final offer in offers.reversed)
              ListTile(
                title: Text(offer.ubuntuVersion),
                subtitle: Text(
                  offer.notes.isNotEmpty ? '${offer.runtimeVersion}\n${offer.notes}' : offer.runtimeVersion,
                ),
                trailing: offer.sequence == current?.sequence ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(sheet, offer),
              ),
          ],
        ),
      ),
    );
    if (picked != null) ref.read(containerUpdateProvider.notifier).selectOffer(picked);
  }
}

/// Stable/beta container feed selector.
class ContainerUpdateChannelTile extends ConsumerWidget {
  const ContainerUpdateChannelTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final state = ref.watch(containerUpdateProvider);
    return SettingsSegmentTile<String>(
      key: const ValueKey('container-update-channel'),
      title: l10n.containerUpdateChannelTitle,
      segments: [
        PillSegment('stable', l10n.containerUpdateChannelStable),
        PillSegment('beta', l10n.containerUpdateChannelBeta),
      ],
      selected: state.channel == 'beta' ? 'beta' : 'stable',
      onChanged: (channel) => unawaited(ref.read(containerUpdateProvider.notifier).setChannel(channel)),
    );
  }
}

/// Restore the previous base/engine tree kept by a manual container update.
class ContainerRollbackTile extends ConsumerWidget {
  const ContainerRollbackTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final status = ref.watch(localRuntimeProvider).status;
    if (!status.containerRollbackAvailable) return const SizedBox.shrink();
    final state = ref.watch(containerUpdateProvider);
    final busy =
        state.stage == ContainerUpdateStage.downloading || state.stage == ContainerUpdateStage.installing;
    return SettingsTile(
      key: const ValueKey('container-rollback'),
      title: l10n.containerRollbackTitle,
      subtitle: state.error == 'busy' ? l10n.containerUpdateBusy : l10n.containerRollbackBody,
      onTap: busy ? null : () => unawaited(_confirm(context, ref)),
    );
  }

  Future<void> _confirm(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.containerRollbackTitle),
        content: Text(l10n.containerRollbackBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('container-rollback-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.containerRollbackAction),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final done = await ref.read(containerUpdateProvider.notifier).rollback();
    if (!done && context.mounted && ref.read(containerUpdateProvider).error == 'busy') {
      showBriefNotice(context, l10n.containerUpdateBusy);
    }
  }
}

/// Debug-only local container feed override (empty resets to dl.chimneys.ai).
class ContainerUpdateFeedTile extends ConsumerWidget {
  const ContainerUpdateFeedTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    return SettingsTile(
      key: const ValueKey('container-update-feed'),
      title: l10n.containerUpdateFeedTitle,
      subtitle: l10n.containerUpdateFeedHint,
      onTap: () => _edit(context, ref),
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final input = TextEditingController();
    final value = await showAppDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.containerUpdateFeedTitle),
        content: TextField(
          controller: input,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(hintText: 'https://…/container/arm64-v8a/update.json'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('container-update-feed-save'),
            onPressed: () => Navigator.pop(dialog, input.text),
            child: Text(l10n.commonSave),
          ),
        ],
      ),
    );
    input.dispose();
    if (value != null) {
      await ref.read(containerUpdateProvider.notifier).setFeedOverride(value);
    }
  }
}
