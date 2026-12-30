import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/plugins/plugin_spec.dart';
import '../../state/plugins_state.dart';
import '../common/app_sheet.dart';
import 'plugin_actions.dart';

/// Opens the 「从链接安装」 sheet. The spec is inspected on the host before
/// anything is installed, and the actual install goes through the shared
/// install queue (progress, cancel and reconnect recovery included).
Future<void> showPluginLinkInstallSheet(BuildContext context, {String? initialText}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => PluginLinkInstallSheet(initialText: initialText),
);

class PluginLinkInstallSheet extends ConsumerStatefulWidget {
  const PluginLinkInstallSheet({super.key, this.initialText});

  final String? initialText;

  @override
  ConsumerState<PluginLinkInstallSheet> createState() => _PluginLinkInstallSheetState();
}

class _PluginLinkInstallSheetState extends ConsumerState<PluginLinkInstallSheet> {
  final _input = TextEditingController();

  PluginHost? _host;
  PluginSpec? _spec;
  PluginInspection? _inspection;
  String? _errorTitle;
  String? _errorDetail;
  bool _checking = false;
  bool _installing = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialText?.trim();
    if (initial != null && initial.isNotEmpty) {
      _input.text = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_check());
      });
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _inputChanged(String _) {
    if (_spec != null || _inspection != null || _errorTitle != null) {
      setState(() {
        _spec = null;
        _inspection = null;
        _errorTitle = null;
        _errorDetail = null;
      });
    }
  }

  Future<void> _check() async {
    if (_checking || _installing) return;
    final l10n = context.l10n;
    final host = ref.read(pluginHostProvider);
    final spec = normalizePluginSpec(_input.text);
    if (host == null || !host.canInstall) return;
    if (spec == null) {
      setState(() {
        _host = null;
        _spec = null;
        _inspection = null;
        _errorTitle = l10n.pluginsLinkInvalid;
        _errorDetail = null;
      });
      return;
    }
    if (!host.client.supportsEndpoint('pluginManager/inspect')) {
      setState(() {
        _host = null;
        _spec = null;
        _inspection = null;
        _errorTitle = l10n.pluginsLinkUnsupported;
        _errorDetail = null;
      });
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _checking = true;
      _host = host;
      _spec = spec;
      _inspection = null;
      _errorTitle = null;
      _errorDetail = null;
    });
    try {
      final inspection = await host.client.inspectPlugin(spec.spec);
      if (!mounted) return;
      if (!identical(host, ref.read(pluginHostProvider))) {
        setState(() {
          _host = null;
          _spec = null;
          _inspection = null;
          _errorTitle = l10n.pluginsOperationHostChanged;
          _errorDetail = null;
        });
        return;
      }
      setState(() => _inspection = inspection);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _errorTitle = l10n.pluginsLinkInspectFailed(describePluginError(error).message);
        _errorDetail = null;
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _install() async {
    if (_installing || _checking) return;
    final spec = _spec;
    final inspection = _inspection;
    final host = _host;
    if (spec == null || inspection is! PluginInspectionAccepted || host == null) return;
    if (!identical(host, ref.read(pluginHostProvider)) || !host.canInstall) {
      setState(() {
        _host = null;
        _inspection = null;
        _errorTitle = context.l10n.pluginsOperationHostChanged;
        _errorDetail = null;
      });
      return;
    }
    setState(() => _installing = true);
    final job = await runPluginInstall(
      context,
      PluginInstallRequest(
        name: inspection.name ?? spec.name,
        spec: spec.spec,
        title: inspection.name ?? spec.name,
        registry: spec.kind == PluginSpecKind.npm ? inspection.registry : null,
      ),
    );
    if (!mounted) return;
    setState(() => _installing = false);
    if (job.phase == PluginInstallPhase.succeeded) Navigator.of(context).pop();
  }

  String _kindLabel(PluginInspectionAccepted inspection, L10n l10n) => switch (inspection.kind) {
    'registry' => l10n.pluginsLinkKindNpm,
    'git' => l10n.pluginsLinkKindGit,
    'tarball' => l10n.pluginsLinkKindTarball,
    _ => l10n.pluginsLinkKindOther,
  };

  String _refusalTitle(PluginInspectionRefused refused, L10n l10n) => switch (refused.problem) {
    'invalid-spec' => l10n.pluginsLinkRefusedInvalid,
    'already-installed' => l10n.pluginsLinkRefusedAlready,
    'not-found' => l10n.pluginsLinkRefusedNotFound,
    'not-a-package' => l10n.pluginsLinkRefusedNotPackage,
    'not-a-bundle' => l10n.pluginsLinkRefusedNotBundle,
    'network' => l10n.pluginsLinkRefusedNetwork,
    _ => l10n.pluginsLinkRefusedUnknown,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final host = ref.watch(pluginHostProvider);
    final inspection = _inspection;
    final accepted = inspection is PluginInspectionAccepted ? inspection : null;
    final refused = inspection is PluginInspectionRefused ? inspection : null;
    final busy = _checking || _installing;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(l10n.pluginsInstallByLink),
              Text(l10n.pluginsLinkHint, style: theme.textTheme.bodyMedium),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('plugin-link-input'),
                controller: _input,
                enabled: !busy,
                autocorrect: false,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.search,
                onChanged: _inputChanged,
                onSubmitted: (_) => unawaited(_check()),
                decoration: InputDecoration(hintText: l10n.pluginsLinkHint, border: const OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              if (refused != null) ...[
                SheetGroup(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(_refusalTitle(refused, l10n), style: theme.textTheme.titleSmall),
                          if (refused.reason.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(refused.reason, style: theme.textTheme.bodySmall),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              if (_errorTitle != null) ...[
                Text(_errorTitle!, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
                if (_errorDetail != null) Text(_errorDetail!, style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
              ],
              if (accepted != null) ...[
                SheetGroup(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(accepted.name ?? _spec?.name ?? '', style: theme.textTheme.titleMedium),
                          if (accepted.version != null) ...[
                            const SizedBox(height: 2),
                            Text('${l10n.commonVersion} ${accepted.version}', style: theme.textTheme.bodySmall),
                          ],
                          const SizedBox(height: 4),
                          Text(
                            [
                              _kindLabel(accepted, l10n),
                              if (accepted.host != null) accepted.host!,
                              if (accepted.registry != null) accepted.registry!,
                            ].join(' · '),
                            style: theme.textTheme.bodySmall,
                          ),
                          if (accepted.description != null && accepted.description!.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(accepted.description!, style: theme.textTheme.bodyMedium),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(l10n.pluginsLinkConfirm(host?.label ?? ''), style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
              ],
              Row(
                children: [
                  TextButton(
                    onPressed: busy ? null : () => Navigator.of(context).pop(),
                    child: Text(l10n.commonCancel),
                  ),
                  const Spacer(),
                  if (accepted == null)
                    FilledButton(
                      key: const ValueKey('plugin-link-check'),
                      onPressed: busy || (host?.canInstall ?? false) == false ? null : () => unawaited(_check()),
                      child: Text(_checking ? l10n.pluginsLinkChecking : l10n.pluginsLinkCheck),
                    )
                  else
                    FilledButton(
                      key: const ValueKey('plugin-link-install'),
                      onPressed: busy ? null : () => unawaited(_install()),
                      child: Text(_installing ? l10n.pluginsInstalling : l10n.commonInstall),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
