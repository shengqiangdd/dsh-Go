// 设置 › 界面 › 精简模式: one switch per part of the app it can put away
// (lib/state/slim_mode_state.dart). First run's step names them the same way
// (ui/onboarding/slim_step.dart).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../performance/performance_state.dart';
import '../../state/slim_mode_state.dart';
import '../../state/slim_power.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

extension SlimFeatureText on SlimFeature {
  IconData get icon => switch (this) {
    SlimFeature.companion => AppIcons.companionRoom,
    SlimFeature.tavern => AppIcons.tavern,
    SlimFeature.pets => AppIcons.pet,
    SlimFeature.whaleIsland => AppIcons.whaleIsland,
    SlimFeature.community => AppIcons.community,
  };

  String title(L10n l10n) => switch (this) {
    SlimFeature.companion => l10n.companionTitle,
    SlimFeature.tavern => l10n.tavernTitle,
    SlimFeature.pets => l10n.slimPets,
    SlimFeature.whaleIsland => l10n.slimWhaleIsland,
    SlimFeature.community => l10n.hubSettingsCommunity,
  };

  /// One line on what goes with it.
  String detail(L10n l10n) => switch (this) {
    SlimFeature.companion => l10n.slimCompanionDetail,
    SlimFeature.tavern => l10n.slimTavernDetail,
    SlimFeature.pets => l10n.slimPetsDetail,
    SlimFeature.whaleIsland => l10n.slimWhaleIslandDetail,
    SlimFeature.community => l10n.slimCommunityDetail,
  };
}

/// ```
///   精简模式
///   ╭──────────────────────────────────╮
///   │ ♡  伙伴小屋                 (●)  │
///   │    她的房间、常驻和门廊            │
///   │ ▢  酒馆                     (●)  │
///   │ ☺  桌宠                     ( )  │
///   │ ⌂  鲸屿卡片                 (●)  │
///   │ ⚇  社区                     (●)  │
///   ╰──────────────────────────────────╯
///   开着的才会出现。关掉的会从侧栏、设置和小技巧里收起…
/// ```
class SlimModeSection extends ConsumerWidget {
  const SlimModeSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final slim = ref.watch(slimModeProvider);
    return SettingsSection(
      title: l10n.slimTitle,
      spot: Spots.slimMode,
      footer: Text(l10n.slimFooter),
      children: [
        const _SlimPowerTile(),
        SettingsSwitchTile(
          key: const ValueKey('slim-power-auto'),
          icon: AppIcons.lowPower,
          tinted: false,
          title: l10n.slimPowerAutoTitle,
          subtitle: l10n.slimPowerAutoHint,
          value: ref.watch(slimPowerAutoProvider),
          onChanged: (on) => unawaited(ref.read(slimPowerAutoProvider.notifier).set(on)),
        ),
        for (final feature in SlimFeature.values)
          SettingsSwitchTile(
            key: ValueKey('slim-${feature.name}'),
            icon: feature.icon,
            tinted: false,
            title: feature.title(l10n),
            subtitle: feature.detail(l10n),
            value: slim.shows(feature),
            onChanged: slim.loaded
                ? (shown) => unawaited(ref.read(slimModeProvider.notifier).show(feature, shown))
                : null,
          ),
      ],
    );
  }
}

/// One switch for a low-power, distraction-free shell: hides the non-core
/// areas, turns sounds, haptics and motion effects off, and lets the system
/// pick the refresh rate. Turning it off restores the default display and
/// effects; each row below can still be changed on its own afterwards.
class _SlimPowerTile extends ConsumerWidget {
  const _SlimPowerTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final slim = ref.watch(slimModeProvider);
    final prefs = ref.watch(performancePrefsProvider);
    final defaults = ref.watch(performanceDefaultsProvider);
    return ValueListenableBuilder<FeelPrefs>(
      valueListenable: Feel.prefs,
      builder: (context, feel, _) {
        final active = slimPowerActive(slim: slim, prefs: prefs, defaults: defaults, feel: feel);
        return SettingsSwitchTile(
          key: const ValueKey('slim-power'),
          icon: AppIcons.lowPower,
          tinted: false,
          title: l10n.slimPowerTitle,
          subtitle: l10n.slimPowerHint,
          value: active,
          onChanged: (on) => unawaited(applySlimPower(ref, on)),
        );
      },
    );
  }
}
