// The update operation shares install progress with the channel; the Hub does
// the network and package work, so a fake Hub proves the wire shape alone.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createAgentCommands, runAgentCommand } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

test('update forwards its progress and final result', async () => {
  const progress = [];
  const hub = {
    async update(backend, onProgress) {
      assert.equal(backend, 'codex');
      onProgress({ stage: 'starting' });
      return { ok: true, updated: true, version: '0.177.5', latest: '0.177.5' };
    },
  };
  const commands = createAgentCommands(hub, { push: message => progress.push(message) });
  const reply = await runAgentCommand(commands, { id: 7, op: 'update', backend: 'codex' });
  assert.deepEqual(reply, {
    ok: true,
    result: { ok: true, updated: true, version: '0.177.5', latest: '0.177.5' },
  });
  assert.deepEqual(progress, [
    { op: 'install-progress', backend: 'codex', requestId: 7, stage: 'starting' },
  ]);
});

test('list advertises update support only when the Hub can update', async () => {
  const base = {
    listSnapshot: async () => ({ backends: [] }),
    liveSessions: () => [],
  };
  const supported = await runAgentCommand(createAgentCommands({ ...base, update: async () => ({}) }), { op: 'list' });
  assert.equal(supported.result.updates, true);
  const legacy = await runAgentCommand(createAgentCommands(base), { op: 'list' });
  assert.equal('updates' in legacy.result, false);
});

test('update-check reports the current and latest versions without installing', async () => {
  const hub = {
    async checkUpdate(backend) {
      assert.equal(backend, 'codex');
      return { ok: true, current: '0.177.4', latest: '0.177.5', updateAvailable: true };
    },
  };
  const reply = await runAgentCommand(createAgentCommands(hub), { op: 'update-check', backend: 'codex' });
  assert.deepEqual(reply, {
    ok: true,
    result: { ok: true, current: '0.177.4', latest: '0.177.5', updateAvailable: true },
  });
});
