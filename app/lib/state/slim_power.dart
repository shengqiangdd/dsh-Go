// One switch for a low-power, distraction-free shell, shared by 设置 › 界面
// and the quick panel. It hides non-core areas, turns sounds/haptics/motion
// off and lets the system pick the refresh rate; turning it off restores the
// settings captured before it was enabled.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_residency.dart';
import '../feel/feel.dart';
import '../performance/performance_state.dart';
import 'slim_mode_state.dart';

const slimPowerPreviousKey = 'slim.power.previous';

bool slimPowerActive({
  required SlimModeState slim,
  required PerformancePrefs prefs,
  required PerformanceDefaults defaults,
  required FeelPrefs feel,
}) =>
    slim.hidden.length == SlimFeature.values.length &&
    prefs.mode == PerformanceMode.light &&
    prefs.refreshRate == RefreshRateMode.system &&
    !defaults.blur &&
    defaults.reduceMotion &&
    !defaults.fluidMotion &&
    !defaults.progressiveBlur &&
    !defaults.textShimmer &&
    !defaults.textScramble &&
    !defaults.dynamicToolbar &&
    !feel.sounds &&
    !feel.haptics;

Future<void> applySlimPower(WidgetRef ref, bool on) async {
  final slim = ref.read(slimModeProvider.notifier);
  final performance = ref.read(performancePrefsProvider.notifier);
  final feel = Feel.prefs.value;
  final frameCache = ref.read(performancePrefsProvider).frameCache;
  if (on) {
    try {
      final prefs = await SharedPreferences.getInstance();
      final perf = ref.read(performancePrefsProvider);
      final slimState = ref.read(slimModeProvider);
      await prefs.setString(
        slimPowerPreviousKey,
        jsonEncode({
          'slim': [for (final feature in slimState.hidden) feature.name],
          'performance': {
            'mode': perf.mode.name,
            'blur': perf.blur,
            'animations': perf.animations,
            'fluid': perf.fluid,
            'progressiveBlur': perf.progressiveBlur,
            'textShimmer': perf.textShimmer,
            'textScramble': perf.textScramble,
            'dynamicToolbar': perf.dynamicToolbar,
            'refreshRate': perf.refreshRate.name,
            'frameCache': perf.frameCache,
          },
          'feel': {
            'sounds': feel.sounds,
            'launchSound': feel.launchSound,
            'haptics': feel.haptics,
            'streamHaptics': feel.streamHaptics,
          },
        }),
      );
    } catch (_) {
      // No preferences backend: still apply, but off restores defaults.
    }
    await slim.set(SlimFeature.values.toSet());
    await performance.applyPreset(
      PerformancePrefs(
        mode: PerformanceMode.light,
        blur: false,
        animations: false,
        fluid: false,
        progressiveBlur: false,
        textShimmer: false,
        textScramble: false,
        dynamicToolbar: false,
        refreshRate: RefreshRateMode.system,
        frameCache: frameCache,
        loaded: true,
      ),
    );
    await Feel.set(feel.copyWith(sounds: false, launchSound: false, haptics: false, streamHaptics: false));
    return;
  }
  Map<String, dynamic>? previous;
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(slimPowerPreviousKey);
    if (raw != null) previous = jsonDecode(raw) as Map<String, dynamic>;
    await prefs.remove(slimPowerPreviousKey);
  } catch (_) {}
  if (previous != null) {
    final savedSlim = previous['slim'] is List ? (previous['slim'] as List).cast<String>() : const <String>[];
    final names = SlimFeature.values.asNameMap();
    await slim.set({for (final name in savedSlim) ?names[name]});
    final savedPerf = previous['performance'] is Map
        ? previous['performance'] as Map<String, dynamic>
        : const <String, dynamic>{};
    bool? flag(String key) => savedPerf[key] is bool ? savedPerf[key] as bool : null;
    await performance.applyPreset(
      PerformancePrefs(
        mode: PerformanceMode.values.asNameMap()[savedPerf['mode']] ?? PerformanceMode.auto,
        blur: flag('blur'),
        animations: flag('animations'),
        fluid: flag('fluid'),
        progressiveBlur: flag('progressiveBlur'),
        textShimmer: flag('textShimmer'),
        textScramble: flag('textScramble'),
        dynamicToolbar: flag('dynamicToolbar'),
        refreshRate: RefreshRateMode.values.asNameMap()[savedPerf['refreshRate']] ?? RefreshRateMode.auto,
        frameCache: savedPerf['frameCache'] is bool ? savedPerf['frameCache'] as bool : frameCache,
        loaded: true,
      ),
    );
    final savedFeel = previous['feel'] is Map
        ? previous['feel'] as Map<String, dynamic>
        : const <String, dynamic>{};
    bool feelFlag(String key, bool fallback) => savedFeel[key] is bool ? savedFeel[key] as bool : fallback;
    await Feel.set(
      FeelPrefs(
        sounds: feelFlag('sounds', true),
        launchSound: feelFlag('launchSound', true),
        haptics: feelFlag('haptics', true),
        streamHaptics: feelFlag('streamHaptics', true),
      ),
    );
    return;
  }
  await slim.set({});
  await performance.applyPreset(
    PerformancePrefs(
      mode: PerformanceMode.auto,
      refreshRate: RefreshRateMode.auto,
      frameCache: frameCache,
      loaded: true,
    ),
  );
  await Feel.set(feel.copyWith(sounds: true, launchSound: true, haptics: true, streamHaptics: true));
}

class SlimPowerAutoController extends Notifier<bool> {
  static const key = 'slim.power.auto';

  @override
  bool build() {
    unawaited(_load());
    return false;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final value = prefs.getBool(key);
      if (ref.mounted && value != null) state = value;
    } catch (_) {}
  }

  Future<void> set(bool on) async {
    state = on;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, on);
    } catch (_) {}
  }
}

final slimPowerAutoProvider = NotifierProvider<SlimPowerAutoController, bool>(SlimPowerAutoController.new);

/// Watches system low-battery/power-save and thermal pressure. It only
/// restores slim power if it was the one that turned it on, so a manual
/// choice during the trigger is not overwritten when conditions clear.
class SlimPowerAutoHost extends ConsumerStatefulWidget {
  const SlimPowerAutoHost({super.key});

  @override
  ConsumerState<SlimPowerAutoHost> createState() => _SlimPowerAutoHostState();
}

class _SlimPowerAutoHostState extends ConsumerState<SlimPowerAutoHost> {
  bool _lastShould = false;
  bool _applied = false;
  bool _busy = false;

  bool _active() => slimPowerActive(
    slim: ref.read(slimModeProvider),
    prefs: ref.read(performancePrefsProvider),
    defaults: ref.read(performanceDefaultsProvider),
    feel: Feel.prefs.value,
  );

  Future<void> _transition(bool should) async {
    if (!mounted || _busy) return;
    _busy = true;
    try {
      if (should) {
        if (!_active()) {
          await applySlimPower(ref, true);
          _applied = true;
        }
      } else if (_applied) {
        if (_active()) await applySlimPower(ref, false);
        _applied = false;
      }
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(slimPowerAutoProvider);
    final residency = ref.watch(companionResidencyProvider);
    final thermal = ref.watch(performanceProvider).thermalLightweight;
    final should = enabled && (residency.reducedPower || thermal);
    if (should != _lastShould) {
      _lastShould = should;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_transition(should));
      });
    }
    return const SizedBox.shrink();
  }
}
