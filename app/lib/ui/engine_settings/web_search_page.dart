// 「联网搜索」, after `dsh-client-ui-settings-web-search`: the provider menus for
// `web.searchProvider` / `web.fetchProvider` — the Host's registered providers,
// built-in and plugin ones alike — then the switch between DeepSeek Messages
// search (`web-search-deepseek`) and the Search / Fetch APIs
// (`web-deepseek-api`), which writes both provider selections of `web`
// together; then the selected API's key, endpoint and per-search limit. The
// key goes to the credential the selected section names.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/engine_settings_state.dart';
import '../theme/theme.dart';
import 'field_row.dart';
import 'field_sheets.dart';
import 'namespace_copy.dart';
import 'schema_form.dart';

/// Provider ids the switch writes, by `web` field and position.
const webSearchProviders = {
  'searchProvider': (api: 'deepseek-search-api', messages: 'deepseek-official'),
  'fetchProvider': (api: 'deepseek-fetch-api', messages: 'http'),
};

/// The ids each provider menu always offers: the switch's two positions, so the
/// page still selects a provider on a Host that does not serve
/// `web/listProviders`. Every other entry comes from that call, which is how a
/// plugin's provider becomes selectable here.
const webProviderBuiltins = {
  'searchProvider': ['deepseek-official', 'deepseek-search-api'],
  'fetchProvider': ['http', 'deepseek-fetch-api'],
};

/// The `web` edits for one switch position: a target equal to the composed
/// value clears the override instead of storing a copy of it.
List<SettingsOp> webSearchSwitchOps(SettingsNamespaceView web, {required bool api}) => [
  for (final MapEntry(:key, :value) in webSearchProviders.entries)
    if (lookupPath(web.base, [key]).$2 == (api ? value.api : value.messages))
      SettingsOp.unset([key])
    else
      SettingsOp.set([key], api ? value.api : value.messages),
];

/// One provider menu's entries: the built-ins first, then every provider the
/// Host registers (a plugin's own title, or its id when it declares none).
List<(String, String)> webProviderOptions(L10n l10n, String field, WebProviderList? providers) {
  final builtins = webProviderBuiltins[field] ?? const <String>[];
  final registered = (field == 'fetchProvider' ? providers?.fetch : providers?.search) ?? const <WebProviderInfo>[];
  return [
    for (final id in builtins) (id, _builtinProviderLabel(l10n, id)),
    for (final provider in registered)
      if (!builtins.contains(provider.id)) (provider.id, provider.label),
  ];
}

String _builtinProviderLabel(L10n l10n, String id) => switch (id) {
  'deepseek-official' => l10n.engineSearchProviderServer,
  'http' => l10n.engineSearchProviderDirect,
  'deepseek-search-api' => 'DeepSeek Search API',
  'deepseek-fetch-api' => 'DeepSeek Fetch API',
  _ => id,
};

class WebSearchSettingsPage extends ConsumerWidget {
  const WebSearchSettingsPage({super.key});

  static const messagesNs = 'web-search-deepseek';
  static const apiNs = 'web-deepseek-api';
  static const webNs = 'web';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final providers = ref.watch(webProvidersProvider).value;
    return EngineFormScaffold(
      title: l10n.engineSearchTitle,
      namespaces: const [messagesNs],
      builder: (context, settings) {
        final switchable = settings.served(webNs) && settings.served(apiNs);
        final api = switchable && settings.valueOf(const FieldRef(webNs, ['searchProvider'])) == 'deepseek-search-api';
        final ns = api ? apiNs : messagesNs;
        SchemaFieldSpec field(String key) => SchemaFieldSpec(
          ns,
          [key],
          copy: copyOf(ns, [key]),
          keyboardType: key == 'baseURL' ? TextInputType.url : null,
        );
        return schemaFormGroups([
          if (settings.served(webNs))
            SchemaFormSection(
              children: [
                for (final key in webProviderBuiltins.keys)
                  _ProviderRow(settings: settings, field: key, providers: providers),
              ],
            ),
          if (switchable)
            SchemaFormSection(
              children: [_ApiSwitch(settings: settings, api: api)],
            ),
          SchemaFormSection(
            title: l10n.engineSearchDeepSeek,
            fields: [field('apiKey'), field('baseURL'), field(api ? 'count' : 'maxUses')],
          ),
        ], settings: settings);
      },
    );
  }
}

/// One `web` provider field as a menu of the registered providers. Selecting
/// writes the id the Host resolves at execution time; the built-in ids keep
/// their own credential section below.
class _ProviderRow extends ConsumerWidget {
  const _ProviderRow({required this.settings, required this.field, required this.providers});

  final EngineSettings settings;
  final String field;
  final WebProviderList? providers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final ref_ = FieldRef(WebSearchSettingsPage.webNs, [field]);
    final stored = settings.valueOf(ref_);
    final current = stored is String ? stored : '';
    final title = field == 'fetchProvider' ? l10n.engineSearchProviderFetch : l10n.engineSearchProviderSearch;
    final entries = webProviderOptions(l10n, field, providers);
    final options = [
      ('', l10n.engineSearchProviderAuto),
      ...entries,
      if (current.isNotEmpty && !entries.any((entry) => entry.$1 == current)) (current, current),
    ];
    final label = options.firstWhere((entry) => entry.$1 == current, orElse: () => (current, current)).$2;
    final error = settings.errorOf(ref_);
    final enabled = settings.canWrite(WebSearchSettingsPage.webNs) && !settings.isSaving(ref_);
    void select(Object? picked) {
      final id = picked is String ? picked : '';
      unawaited(
        ref
            .read(engineSettingsProvider.notifier)
            .write(
              WebSearchSettingsPage.webNs,
              [
                if (id.isEmpty) SettingsOp.unset([field]) else SettingsOp.set([field], id),
              ],
              fields: [ref_],
            ),
      );
    }

    return EngineFieldRow(
      title: title,
      subtitle: error,
      subtitleColor: error == null ? null : DshColors.of(context).danger,
      value: label,
      enabled: enabled,
      onTap: enabled
          ? () => unawaited(
              showChoiceSheet(
                context,
                title: title,
                options: [for (final (id, text) in options) (id as Object?, text)],
                selected: current,
                onSelect: select,
              ),
            )
          : null,
    );
  }
}

class _ApiSwitch extends ConsumerWidget {
  const _ApiSwitch({required this.settings, required this.api});

  final EngineSettings settings;
  final bool api;

  static const _fields = [
    FieldRef(WebSearchSettingsPage.webNs, ['searchProvider']),
    FieldRef(WebSearchSettingsPage.webNs, ['fetchProvider']),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final web = settings[WebSearchSettingsPage.webNs]!;
    final saving = _fields.any(settings.isSaving);
    final error = _fields.map(settings.errorOf).nonNulls.firstOrNull;
    final enabled = settings.canWrite(WebSearchSettingsPage.webNs) && !saving;
    final layer = settings.layerOf(_fields.first);
    void toggle(bool on) {
      for (final f in _fields) {
        ref.read(engineSettingsProvider.notifier).clearError(f);
      }
      unawaited(
        ref
            .read(engineSettingsProvider.notifier)
            .write(WebSearchSettingsPage.webNs, webSearchSwitchOps(web, api: on), fields: _fields),
      );
    }

    return MergeSemantics(
      child: EngineFieldRow(
        title: l10n.engineSearchNewApi,
        subtitle: error ?? (layer == FieldLayer.locked ? lockedHint : null),
        subtitleColor: error != null ? colors.danger : null,
        badge: layer == FieldLayer.user && enabled ? modifiedBadge : null,
        enabled: enabled,
        onTap: enabled
            ? () {
                Feel.toggle(!api);
                toggle(!api);
              }
            : null,
        trailing: Switch.adaptive(value: api, onChanged: feelToggle(enabled ? toggle : null)),
      ),
    );
  }
}
