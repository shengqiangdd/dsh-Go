// DSH's configured model providers, handed to the external agents this host
// runs. The AgentHub gateway already translates between Anthropic Messages,
// OpenAI Responses, OpenAI Chat and Gemini, so a provider only needs its
// protocol, endpoint and key: the gateway keeps the route and converts each
// agent's own wire protocol.
import { AgentError } from './hub.js';

const PROTOCOL_OF = {
  'openai-completions': 'openai',
  'openai-responses': 'responses',
  'anthropic-messages': 'anthropic',
  'google-generative-ai': 'gemini',
  'google-gemini': 'gemini',
};

const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);
const textOf = value => (typeof value === 'string' ? value.trim() : '');

function modelsOf(profile) {
  return Array.isArray(profile?.models)
    ? profile.models.map(model => (typeof model === 'string' ? model : textOf(model?.id))).filter(Boolean)
    : [];
}

function profileOf(provider, value) {
  if (!isObject(value)) return undefined;
  const api = textOf(value.api);
  const protocol = PROTOCOL_OF[api];
  const baseUrl = textOf(value.baseURL);
  if (!protocol) return undefined;
  return {
    id: provider,
    name: textOf(value.displayName) || provider,
    api,
    protocol,
    baseUrl,
    models: modelsOf(value),
    keyRef: textOf(value.apiKeyEnv),
    headers: isObject(value.headers)
      ? Object.fromEntries(Object.entries(value.headers).filter(([, header]) => typeof header === 'string'))
      : undefined,
  };
}

/** Every provider the DSH engine currently configures, without its key or endpoint. */
export async function listDshProviders(ctx) {
  const settings = ctx.get?.('settings');
  if (!settings || typeof settings.describe !== 'function') {
    throw new AgentError('dsh-provider-unavailable', 'this host has no DSH model provider settings');
  }
  let rows;
  try {
    rows = settings.describe();
  } catch (error) {
    throw new AgentError('dsh-provider-unavailable', `this host could not read DSH model provider settings: ${error?.message ?? error}`);
  }
  const llm = ctx.get?.('llm');
  const seen = new Map();
  for (const row of Array.isArray(rows) ? rows : []) {
    if (!isObject(row) || !isObject(row.value)) continue;
    const value = row.value;
    const candidates = isObject(value.providers) ? Object.entries(value.providers) : [];
    for (const [provider, profile] of candidates) {
      const full = profileOf(provider, profile);
      if (full && !seen.has(provider)) seen.set(provider, full);
    }
  }
  const out = [];
  for (const full of seen.values()) {
    if (!full.baseUrl) full.baseUrl = await defaultBaseUrl(llm, full.id);
    if (!full.baseUrl) continue;
    const models = [...new Set([...full.models, ...await modelsFromCatalog(llm, full.id)])];
    if (models.length === 0) continue;
    const credentials = ctx.get?.('credentials');
    let hasKey = false;
    if (full.keyRef && credentials && typeof credentials.resolve === 'function') {
      try {
        hasKey = Boolean(textOf((await credentials.resolve(full.keyRef))?.value));
      } catch {
        hasKey = false;
      }
    }
    out.push({
      id: full.id,
      name: full.name,
      api: full.api,
      models,
      hasKey,
    });
  }
  return out.sort((left, right) => left.name.localeCompare(right.name) || left.id.localeCompare(right.id));
}

async function defaultBaseUrl(llm, provider) {
  if (!llm || typeof llm.listConfigurableProviders !== 'function') return '';
  try {
    const listed = await llm.listConfigurableProviders();
    return textOf(listed?.find?.(entry => entry?.provider === provider)?.defaultBaseURL);
  } catch {
    return '';
  }
}

async function modelsFromCatalog(llm, provider) {
  if (!llm || typeof llm.listModels !== 'function') return [];
  try {
    const listed = await llm.listModels(provider);
    return Array.isArray(listed)
      ? listed.map(model => (typeof model === 'string' ? model : textOf(model?.id))).filter(Boolean)
      : [];
  } catch {
    return [];
  }
}

async function resolveDshProvider(ctx, providerId) {
  const settings = ctx.get?.('settings');
  if (!settings || typeof settings.describe !== 'function') {
    throw new AgentError('dsh-provider-unavailable', 'this host has no DSH model provider settings');
  }
  let rows;
  try {
    rows = settings.describe();
  } catch (error) {
    throw new AgentError('dsh-provider-unavailable', `this host could not read DSH model provider settings: ${error?.message ?? error}`);
  }
  let full;
  let found = false;
  for (const row of Array.isArray(rows) ? rows : []) {
    if (!isObject(row) || !isObject(row.value?.providers)) continue;
    const profile = row.value.providers[providerId];
    if (profile !== undefined) {
      found = true;
      full = profileOf(providerId, profile);
      if (full) break;
    }
  }
  if (!full) {
    throw new AgentError(
      found ? 'dsh-provider-unsupported' : 'dsh-provider-not-found',
      found
        ? `DSH provider "${providerId}" uses a protocol the gateway cannot translate`
        : `DSH has no model provider "${providerId}"`,
    );
  }
  if (!full.baseUrl) full.baseUrl = await defaultBaseUrl(ctx.get?.('llm'), full.id);
  if (!full.baseUrl) throw new AgentError('dsh-provider-unavailable', `DSH provider "${providerId}" has no endpoint to pass on`);
  if (!full.keyRef) throw new AgentError('dsh-provider-key-missing', `DSH provider "${providerId}" has no API key reference to pass on`);
  const credentials = ctx.get?.('credentials');
  if (!credentials || typeof credentials.resolve !== 'function') {
    throw new AgentError('dsh-provider-unavailable', 'this host cannot resolve the DSH provider credential');
  }
  let resolved;
  try {
    resolved = await credentials.resolve(full.keyRef);
  } catch (error) {
    throw new AgentError('dsh-provider-unavailable', `this host could not resolve the DSH provider credential: ${error?.message ?? error}`);
  }
  const key = textOf(resolved?.value);
  if (!key) throw new AgentError('dsh-provider-key-missing', `DSH provider "${providerId}" has no usable API key`);
  return { ...full, key };
}

/** Make (or refresh) one AgentHub channel from a DSH provider and give it to [backend]. */
export async function useDshProvider(ctx, hub, { backend, provider, model } = {}) {
  if (!textOf(backend)) throw new AgentError('bad-request', 'backend is required');
  if (!textOf(provider)) throw new AgentError('bad-request', 'provider is required');
  const full = await resolveDshProvider(ctx, textOf(provider));
  const chosen = textOf(model);
  const catalog = await modelsFromCatalog(ctx.get?.('llm'), full.id);
  const models = [...new Set([...(full.models ?? []), ...catalog, ...(chosen ? [chosen] : [])])];
  if (models.length === 0) throw new AgentError('dsh-provider-models-missing', `DSH provider "${provider}" lists no models`);
  const note = `DSH ${full.id}`;
  const current = await hub.channels();
  const existing = current.channels.find(channel => channel.note === note);
  const modelSlots = chosen ? { ...(existing?.modelSlots ?? {}), default: chosen } : existing?.modelSlots;
  let name = existing?.name ?? `DSH · ${full.name}`;
  if (!existing) {
    const taken = new Set(current.channels.map(channel => channel.name));
    if (taken.has(name)) name = `DSH · ${full.name} (${full.id})`;
    for (let n = 2; taken.has(name); n += 1) name = `DSH · ${full.name} (${full.id} ${n})`;
  }
  const saved = await hub.saveChannel({
    ...(existing ? { channelId: existing.id } : {}),
    name,
    endpoints: { [full.protocol]: full.baseUrl },
    models,
    key: full.key,
    transport: 'gateway',
    ...(full.headers && Object.keys(full.headers).length > 0 ? { headers: full.headers } : {}),
    ...(modelSlots ? { modelSlots } : {}),
    ...(existing?.authHeader !== undefined ? { authHeader: existing.authHeader } : {}),
    ...(existing?.extraEnv !== undefined ? { extraEnv: existing.extraEnv } : {}),
    ...(existing?.fallbackIds !== undefined ? { fallbackIds: existing.fallbackIds } : {}),
    ...(existing?.piProvider !== undefined ? { piProvider: existing.piProvider } : {}),
    note,
  });
  await hub.useChannel(saved.channel.id, textOf(backend), true);
  return { provider: full.id, channel: saved.channel };
}

/** Agent-channel operations for the bridge; the standalone agent host has no DSH to read. */
export function createDshProviderCommands(ctx, getHub) {
  return {
    async channels() {
      return { ...await getHub().channels(), dshProviders: true };
    },
    async 'dsh-providers'() {
      return { providers: await listDshProviders(ctx) };
    },
    async 'dsh-provider-use'(message) {
      return useDshProvider(ctx, getHub(), {
        backend: message.backend,
        provider: message.provider,
        model: message.model,
      });
    },
  };
}
