// DSH sessions can hand a task to an installed external agent through the
// subagent seam; the provider keeps the external session and returns its last
// assistant message as the child result.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  createExternalSubagentProvider,
  mountDshDelegate,
} from '../bridge/dsh-go-bridge/lib/agents/dsh-delegate.js';
import { createAgentCommands, runAgentCommand } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

function externalHub() {
  let listener;
  const closed = [];
  return {
    closed,
    async start() { return 'claude/s1'; },
    attach(_key, receive) { listener = receive; return { events: [], detach() {} }; },
    async submit() {
      queueMicrotask(() => listener({ events: [
        { type: 'turn.start' },
        { type: 'assistant.message', blocks: [{ type: 'text', text: 'done' }] },
        { type: 'turn.end', reason: { kind: 'completed' } },
      ] }));
      return { accepted: true };
    },
    async close(key) { closed.push(key); },
  };
}

test('an external subagent returns the last assistant message', async () => {
  const hub = externalHub();
  const provider = createExternalSubagentProvider({ name: 'dsh-go-claude', backendId: 'claude', getHub: () => hub });
  const run = await provider.start({
    cwd: '/w',
    prompt: [{ type: 'text', text: 'do it' }],
    signal: new AbortController().signal,
  });
  assert.deepEqual(await run.result, {
    output: [{ type: 'text', text: 'done' }],
    stopReason: 'completed',
  });
});

test('cancelling an external subagent closes its session', async () => {
  const hub = externalHub();
  hub.submit = async () => ({ accepted: true });
  const provider = createExternalSubagentProvider({ name: 'dsh-go-claude', backendId: 'claude', getHub: () => hub });
  const controller = new AbortController();
  const run = await provider.start({
    cwd: '/w',
    prompt: [{ type: 'text', text: 'do it' }],
    signal: controller.signal,
  });
  controller.abort();
  assert.equal((await run.result).stopReason, 'aborted');
  await run.dispose();
  assert.deepEqual(hub.closed, ['claude/s1']);
});

test('cancelling while the external agent is starting closes the session', async () => {
  const hub = externalHub();
  let release;
  hub.start = () => new Promise(resolve => { release = () => resolve('claude/s1'); });
  const provider = createExternalSubagentProvider({ name: 'dsh-go-claude', backendId: 'claude', getHub: () => hub });
  const controller = new AbortController();
  const starting = provider.start({
    cwd: '/w',
    prompt: [{ type: 'text', text: 'do it' }],
    signal: controller.signal,
  });
  controller.abort();
  release();
  await assert.rejects(starting, /cancelled before it started/);
  assert.deepEqual(hub.closed, ['claude/s1']);
});

test('a DSH conversation gets delegate_agent and starts the selected backend', async () => {
  let tool;
  const providerNames = [];
  const subagents = {
    registerProvider(provider) { providerNames.push(provider.name); return () => {}; },
    async startActivation(spec) {
      assert.equal(spec.provider, 'dsh-go-codex');
      assert.equal(spec.delivery, 'parent');
      assert.equal(spec.prompt[0].text, 'ship it');
      return { name: 'agent-1' };
    },
  };
  const ctx = {
    get(name) { return name === 'subagents' ? subagents : undefined; },
    on(name, listener) { if (name === 'agent/created') this.created = listener; },
  };
  mountDshDelegate(ctx, { getHub: externalHub, wanted: () => true });
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  ctx.created({ agent });
  assert.equal(tool.name, 'delegate_agent');
  const result = await tool.execute({ agent: 'codex', task: 'ship it' }, {
    agent: { id: 'dsh/s1' },
    signal: new AbortController().signal,
  });
  assert.match(result, /Delegated to codex/);
  assert.deepEqual(providerNames, ['dsh-go-codex']);
});

test('delegate_agent names the installed agents when the selected one is unknown', async () => {
  let tool;
  const subagents = {
    registerProvider() { return () => {}; },
    async startActivation() {
      throw Object.assign(new Error('unknown backend ghost'), { code: 'unknown-backend' });
    },
  };
  const hub = {
    ...externalHub(),
    async list() {
      return [
        { id: 'claude', installed: true },
        { id: 'codex', installed: false },
      ];
    },
  };
  const ctx = {
    get(name) { return name === 'subagents' ? subagents : undefined; },
    on(name, listener) { if (name === 'agent/created') this.created = listener; },
  };
  mountDshDelegate(ctx, { getHub: () => hub, wanted: () => true });
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  ctx.created({ agent });
  await assert.rejects(
    tool.execute({ agent: 'ghost', task: 'ship it' }, {
      agent: { id: 'dsh/s1' },
      signal: new AbortController().signal,
    }),
    /available: claude/,
  );
});

test('delegate_agent keeps the original error when an installed agent fails to start', async () => {
  let tool;
  const subagents = {
    registerProvider() { return () => {}; },
    async startActivation() {
      throw Object.assign(new Error('configured ghost executable was not found'), { code: 'not-installed' });
    },
  };
  const hub = {
    ...externalHub(),
    async list() { return [{ id: 'ghost', installed: true }]; },
  };
  const ctx = {
    get(name) { return name === 'subagents' ? subagents : undefined; },
    on(name, listener) { if (name === 'agent/created') this.created = listener; },
  };
  mountDshDelegate(ctx, { getHub: () => hub, wanted: () => true });
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  ctx.created({ agent });
  await assert.rejects(
    tool.execute({ agent: 'ghost', task: 'ship it' }, {
      agent: { id: 'dsh/s1' },
      signal: new AbortController().signal,
    }),
    /configured ghost executable was not found/,
  );
});

test('a DSH conversation gets no delegate_agent while no external agent is installed', () => {
  let registered = false;
  const ctx = {
    on(name, listener) { if (name === 'agent/created') this.created = listener; },
  };
  mountDshDelegate(ctx, { getHub: externalHub, wanted: () => false });
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin() {
        registered = true;
      },
    },
  };
  ctx.created({ agent });
  assert.equal(registered, false);
});

test('an already open DSH conversation gets delegate_agent when the bridge mounts', () => {
  let tool;
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [agent] } : undefined;
    },
    on() {},
  };
  mountDshDelegate(ctx, { getHub: externalHub, wanted: () => true });
  assert.equal(tool?.name, 'delegate_agent');
});

test('equipAll gives an already open conversation the tool after an agent is installed', () => {
  let tool;
  let installed = false;
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [agent] } : undefined;
    },
    on() {},
  };
  const delegate = mountDshDelegate(ctx, { getHub: externalHub, wanted: () => installed });
  assert.equal(tool, undefined);
  installed = true;
  delegate.equipAll();
  assert.equal(tool?.name, 'delegate_agent');
});

test('equipAll removes the tool when the last external agent disappears', () => {
  let tool;
  let installed = true;
  let disposed = 0;
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
        return { dispose() { disposed += 1; } };
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [agent] } : undefined;
    },
    on() {},
  };
  const delegate = mountDshDelegate(ctx, { getHub: externalHub, wanted: () => installed });
  assert.equal(tool?.name, 'delegate_agent');
  installed = false;
  delegate.equipAll();
  assert.equal(disposed, 1);
});

test('creating a conversation with no external agent removes stale delegate tools', () => {
  let installed = true;
  let disposed = 0;
  let tool;
  let createdListener;
  const existing = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
        return { dispose() { disposed += 1; } };
      },
    },
  };
  const created = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin() {
        throw new Error('a new conversation must not get the tool');
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [existing] } : undefined;
    },
    on(name, listener) {
      if (name === 'agent/created') createdListener = listener;
    },
  };
  mountDshDelegate(ctx, { getHub: externalHub, wanted: () => installed });
  assert.equal(tool?.name, 'delegate_agent');
  installed = false;
  createdListener({ agent: created });
  assert.equal(disposed, 1);
});

test('disposing a conversation releases its delegate registration', () => {
  let plugins = 0;
  let disposedListener;
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        plugins += 1;
        apply({ tools: { register() {} } });
        return { dispose() {} };
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [agent] } : undefined;
    },
    on(name, listener) {
      if (name === 'agent/disposed') disposedListener = listener;
    },
  };
  const delegate = mountDshDelegate(ctx, { getHub: externalHub, wanted: () => true });
  assert.equal(plugins, 1);
  disposedListener({ agent });
  delegate.equipAll();
  assert.equal(plugins, 2);
});

test('equipAll removes subagent providers when no external agent remains', async () => {
  let tool;
  let installed = true;
  let disposed = 0;
  const subagents = {
    registerProvider() {
      return () => { disposed += 1; };
    },
    async startActivation() {
      return { name: 'agent-1' };
    },
  };
  const ctx = {
    get(name) { return name === 'subagents' ? subagents : undefined; },
    on(name, listener) { if (name === 'agent/created') this.created = listener; },
  };
  const delegate = mountDshDelegate(ctx, { getHub: externalHub, wanted: () => installed });
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin({ apply }) {
        apply({ tools: { register(definition) { tool = definition; } } });
      },
    },
  };
  ctx.created({ agent });
  await tool.execute({ agent: 'codex', task: 'ship it' }, {
    agent: { id: 'dsh/s1' },
    signal: new AbortController().signal,
  });
  assert.equal(disposed, 0);
  installed = false;
  delegate.equipAll();
  assert.equal(disposed, 1);
});

test('install, update, custom agent add, custom agent remove, backend path set and refresh notify the delegate mount', async () => {
  let calls = 0;
  const hub = {
    async install() { return { ok: true }; },
    async update() { return { ok: true }; },
    async addCustomAgent() { return {}; },
    async removeCustomAgent() { return {}; },
    async setBackendPath() { return {}; },
    async list() { return []; },
    liveSessions() { return []; },
  };
  const commands = createAgentCommands(hub, { onInstalled: () => { calls += 1; } });
  await runAgentCommand(commands, { op: 'install', backend: 'codex' });
  await runAgentCommand(commands, { op: 'update', backend: 'codex' });
  await runAgentCommand(commands, { op: 'custom-agent-add', agent: { id: 'acp:custom-x' } });
  await runAgentCommand(commands, { op: 'backend-path-set', backend: 'codex', path: '/bin/codex' });
  assert.equal(calls, 4);
  await runAgentCommand(commands, { op: 'list' });
  assert.equal(calls, 4);
  await runAgentCommand(commands, { op: 'list', refresh: true });
  assert.equal(calls, 5);
  await runAgentCommand(commands, { op: 'custom-agent-remove', backend: 'acp:custom-x' });
  assert.equal(calls, 6);
});

test('an already open DSH conversation gets no delegate_agent while no external agent is installed', () => {
  let registered = false;
  const agent = {
    session: { header: { origin: 'user' } },
    ctx: {
      plugin() {
        registered = true;
      },
    },
  };
  const ctx = {
    get(name) {
      return name === 'agents' ? { list: () => [agent] } : undefined;
    },
    on() {},
  };
  mountDshDelegate(ctx, { getHub: externalHub, wanted: () => false });
  assert.equal(registered, false);
});
