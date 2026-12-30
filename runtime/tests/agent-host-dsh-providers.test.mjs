// DSH model providers become AgentHub channels without copying the DSH
// settings document into the channel store; the gateway keeps translating the
// external agent's own protocol.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  createDshProviderCommands,
  listDshProviders,
  useDshProvider,
} from '../bridge/dsh-go-bridge/lib/agents/dsh-providers.js';
import { runAgentCommand } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

const provider = {
  displayName: 'Gateway',
  api: 'anthropic-messages',
  baseURL: 'https://gateway.example/v1',
  apiKeyEnv: 'GATEWAY_API_KEY',
  headers: { 'x-tenant': 'one' },
  models: [{ id: 'm-one' }],
};

function fixture() {
  const ctx = {
    get(name) {
      if (name === 'settings') {
        return {
          describe: () => [{
            ns: 'llm-pi-ai',
            value: { providers: { gateway: provider } },
          }],
        };
      }
      if (name === 'credentials') return { resolve: async ref => (ref === 'GATEWAY_API_KEY' ? { value: 'sk-test' } : undefined) };
      if (name === 'llm') return { listModels: async () => [{ id: 'm-two' }] };
      return undefined;
    },
  };
  const saved = [];
  const used = [];
  let channels = [];
  const hub = {
    async channels() { return { channels }; },
    async saveChannel(raw) {
      saved.push(raw);
      const channel = {
        id: raw.channelId ?? 'dsh-gateway',
        name: raw.name,
        note: raw.note,
        endpoints: raw.endpoints,
        models: raw.models,
        ...(raw.modelSlots ? { modelSlots: raw.modelSlots } : {}),
      };
      channels = [...channels.filter(each => each.id !== channel.id), channel];
      return { channel };
    },
    async useChannel(id, backend, on) { used.push({ id, backend, on }); },
  };
  return { ctx, hub, saved, used };
}

test('lists DSH providers with their catalog models but no key or endpoint', async () => {
  const { ctx } = fixture();
  assert.deepEqual(await listDshProviders(ctx), [{
    id: 'gateway',
    name: 'Gateway',
    api: 'anthropic-messages',
    models: ['m-one', 'm-two'],
    hasKey: true,
  }]);
});

test('lists a provider as missing a key when its credential cannot be resolved', async () => {
  const { ctx } = fixture();
  ctx.get = name => (name === 'credentials' ? { resolve: async () => undefined } : fixture().ctx.get(name));
  const rows = await listDshProviders(ctx);
  assert.equal(rows[0].hasKey, false);
});

test('reports a DSH provider list when the settings service throws', async () => {
  const { ctx } = fixture();
  const get = ctx.get;
  ctx.get = name => (name === 'settings' ? { describe() { throw new Error('settings locked'); } } : get(name));
  await assert.rejects(listDshProviders(ctx), { code: 'dsh-provider-unavailable' });
});

test('reports a DSH provider list when settings are unavailable', async () => {
  await assert.rejects(listDshProviders({ get: () => undefined }), { code: 'dsh-provider-unavailable' });
});

test('passes a DSH provider through as a gateway channel and assigns it to an agent', async () => {
  const { ctx, hub, saved, used } = fixture();
  const result = await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway', model: 'm-two' });
  assert.equal(result.provider, 'gateway');
  assert.equal(saved[0].name, 'DSH · Gateway');
  assert.equal(saved[0].note, 'DSH gateway');
  assert.deepEqual(saved[0].endpoints, { anthropic: 'https://gateway.example/v1' });
  assert.deepEqual(saved[0].models, ['m-one', 'm-two']);
  assert.equal(saved[0].key, 'sk-test');
  assert.equal(saved[0].transport, 'gateway');
  assert.deepEqual(saved[0].headers, { 'x-tenant': 'one' });
  assert.deepEqual(saved[0].modelSlots, { default: 'm-two' });
  assert.deepEqual(used, [{ id: 'dsh-gateway', backend: 'claude', on: true }]);
});

test('a channel keeps every provider model even when another model is chosen', async () => {
  const { ctx, hub, saved } = fixture();
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway', model: 'm-one' });
  assert.deepEqual(saved[0].models, ['m-one', 'm-two']);
});

test('updates the existing DSH channel instead of creating another', async () => {
  const { ctx, hub, saved } = fixture();
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' });
  await useDshProvider(ctx, hub, { backend: 'codex', provider: 'gateway' });
  assert.equal(saved.length, 2);
  assert.equal(saved[1].channelId, 'dsh-gateway');
});

test('updating an existing DSH channel keeps its display name', async () => {
  const { ctx, hub, saved } = fixture();
  const current = await hub.channels();
  current.channels.push({
    id: 'dsh-gateway',
    name: 'DSH · Gateway (gateway)',
    note: 'DSH gateway',
    endpoints: {},
    models: [],
  });
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' });
  assert.equal(saved[0].channelId, 'dsh-gateway');
  assert.equal(saved[0].name, 'DSH · Gateway (gateway)');
});

test('updating an existing DSH channel keeps its model slots when no model is chosen', async () => {
  const { ctx, hub, saved } = fixture();
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway', model: 'm-two' });
  await useDshProvider(ctx, hub, { backend: 'codex', provider: 'gateway' });
  assert.deepEqual(saved[1].modelSlots, { default: 'm-two' });
});

test('choosing a new default model keeps the other model slots', async () => {
  const { ctx, hub, saved } = fixture();
  const current = await hub.channels();
  current.channels.push({
    id: 'dsh-gateway',
    name: 'DSH · Gateway',
    note: 'DSH gateway',
    endpoints: {},
    models: [],
    modelSlots: { default: 'm-one', planning: 'm-two' },
  });
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway', model: 'm-two' });
  assert.deepEqual(saved[0].modelSlots, { default: 'm-two', planning: 'm-two' });
});

test('updating an existing DSH channel keeps its user channel options', async () => {
  const { ctx, hub, saved } = fixture();
  const current = await hub.channels();
  current.channels.push({
    id: 'dsh-gateway',
    name: 'DSH · Gateway',
    note: 'DSH gateway',
    endpoints: {},
    models: [],
    authHeader: 'x-api-key',
    extraEnv: { FOO: 'bar' },
    fallbackIds: ['backup'],
    piProvider: 'gateway',
  });
  await useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' });
  assert.equal(saved[0].authHeader, 'x-api-key');
  assert.deepEqual(saved[0].extraEnv, { FOO: 'bar' });
  assert.deepEqual(saved[0].fallbackIds, ['backup']);
  assert.equal(saved[0].piProvider, 'gateway');
});

test('refuses a DSH provider whose key cannot be resolved', async () => {
  const { ctx, hub } = fixture();
  ctx.get = name => (name === 'credentials' ? { resolve: async () => undefined } : fixture().ctx.get(name));
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' }), {
    code: 'dsh-provider-key-missing',
  });
});

test('reports a DSH provider whose credentials service throws', async () => {
  const { ctx, hub } = fixture();
  ctx.get = name => (name === 'credentials' ? { resolve: async () => { throw new Error('keychain locked'); } } : fixture().ctx.get(name));
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' }), {
    code: 'dsh-provider-unavailable',
  });
});

test('reports a DSH provider whose settings service throws', async () => {
  const { ctx, hub } = fixture();
  const get = ctx.get;
  ctx.get = name => (name === 'settings' ? { describe() { throw new Error('settings locked'); } } : get(name));
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' }), {
    code: 'dsh-provider-unavailable',
  });
});

test('reports a missing DSH provider', async () => {
  const { ctx, hub } = fixture();
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'missing' }), {
    code: 'dsh-provider-not-found',
  });
});

test('reports a DSH provider with no models', async () => {
  const { ctx, hub } = fixture();
  const get = ctx.get;
  ctx.get = name => {
    if (name === 'settings') {
      return {
        describe: () => [{
          ns: 'llm-pi-ai',
          value: { providers: { gateway: { ...provider, models: [] } } },
        }],
      };
    }
    if (name === 'llm') return { listModels: async () => [] };
    return get(name);
  };
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' }), {
    code: 'dsh-provider-models-missing',
  });
});

test('reports a DSH provider whose credentials service is unavailable', async () => {
  const { ctx, hub } = fixture();
  const get = ctx.get;
  ctx.get = name => (name === 'credentials' ? undefined : get(name));
  await assert.rejects(useDshProvider(ctx, hub, { backend: 'claude', provider: 'gateway' }), {
    code: 'dsh-provider-unavailable',
  });
});

test('reports a configured DSH provider whose protocol the gateway cannot translate', async () => {
  const ctx = {
    get(name) {
      if (name === 'settings') {
        return {
          describe: () => [{
            ns: 'llm-pi-ai',
            value: {
              providers: {
                vertex: {
                  displayName: 'Vertex',
                  api: 'google-vertex',
                  baseURL: 'https://vertex.example/v1',
                  apiKeyEnv: 'VERTEX_API_KEY',
                  models: [{ id: 'm-one' }],
                },
              },
            },
          }],
        };
      }
      return undefined;
    },
  };
  assert.deepEqual(await listDshProviders(ctx), []);
  await assert.rejects(
    useDshProvider(ctx, { channels: async () => ({ channels: [] }) }, { backend: 'claude', provider: 'vertex' }),
    { code: 'dsh-provider-unsupported' },
  );
});

test('the agent channel exposes the DSH provider operations', async () => {
  const { ctx, hub } = fixture();
  const commands = createDshProviderCommands(ctx, () => hub);
  assert.equal((await runAgentCommand(commands, { op: 'channels' })).result.dshProviders, true);
  assert.deepEqual((await runAgentCommand(commands, { op: 'dsh-providers' })).result.providers[0].id, 'gateway');
  const used = await runAgentCommand(commands, { op: 'dsh-provider-use', backend: 'claude', provider: 'gateway' });
  assert.equal(used.ok, true);
  assert.equal(used.result.channel.name, 'DSH · Gateway');
});
