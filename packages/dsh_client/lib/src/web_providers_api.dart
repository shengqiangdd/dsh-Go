/// Web provider registry (`web/listProviders`): the search and fetch providers
/// the Host has registered — its own and those from installed plugins — in
/// registration order. A provider picker lists exactly these ids; a configured
/// id that is not registered fails as `WEB_PROVIDER_CONFIGURED_MISSING`.
library;

import 'json.dart';
import 'session_api.dart';

/// One registered provider: its registry id (the value `searchProvider` /
/// `fetchProvider` select) and the texts its picker entry shows.
class WebProviderInfo {
  const WebProviderInfo({required this.id, this.title, this.description});

  factory WebProviderInfo.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return WebProviderInfo(
      id: asString(map['id']) ?? '',
      title: asString(map['title']),
      description: webProviderText(map['description']),
    );
  }

  final String id;

  /// The provider's display name; absent when it declares none.
  final String? title;

  /// The provider's own picker description; absent when it declares none.
  final String? description;

  String get label => title ?? id;
}

/// `web/listProviders`: both capabilities' registered providers.
class WebProviderList {
  const WebProviderList({required this.search, required this.fetch});

  factory WebProviderList.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return WebProviderList(
      search: [
        for (final provider in asListOrEmpty(map['search']))
          WebProviderInfo.fromJson(provider),
      ],
      fetch: [
        for (final provider in asListOrEmpty(map['fetch']))
          WebProviderInfo.fromJson(provider),
      ],
    );
  }

  final List<WebProviderInfo> search;
  final List<WebProviderInfo> fetch;

  /// The entry whose id is [id], or null when the Host does not register it.
  WebProviderInfo? find(String capability, String id) {
    final providers = capability == 'fetch' ? fetch : search;
    for (final provider in providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }
}

/// A provider description as the Host may send it: a plain string, or a
/// locale map (`{en: text, ...}`) whose first declared language is shown.
String? webProviderText(Object? value) {
  if (value is String) return value;
  final map = asMap(value);
  if (map == null) return null;
  for (final key in const ['zh', 'en']) {
    final text = asString(map[key]);
    if (text != null && text.isNotEmpty) return text;
  }
  return null;
}

extension WebProvidersApi on DshClient {
  /// `web/listProviders`: every registered search and fetch provider for
  /// provider pickers. Availability does not filter the lists.
  Future<WebProviderList> webListProviders() async =>
      WebProviderList.fromJson(await rpc.call('web/listProviders'));
}
