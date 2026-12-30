// DSH Desktop's published loopback entry is preferred over a second managed web,
// and a record that is malformed, stale or unreachable falls back cleanly.
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { createDsh } from '../agent-host/lib/dsh.js';
import { publishDesktop, registerDesktopDiscovery } from '../agent-host/lib/desktop-engine.js';

const token = 'D'.repeat(43);

async function workspace(t) {
  const root = await mkdtemp(join(tmpdir(), 'dsh-desktop-engine-'));
  const home = join(root, 'home');
  const dataRoot = join(root, 'data');
  await mkdir(home, { recursive: true });
  await mkdir(dataRoot, { recursive: true });
  t.after(() => rm(root, { recursive: true, force: true }));
  return { root, home, dataRoot };
}

async function serve(t, expected = token) {
  const requests = [];
  const server = createServer((request, response) => {
    requests.push({ url: request.url, host: request.headers.host });
    if (request.method === 'GET' && request.url === `/?token=${encodeURIComponent(expected)}`) {
      response.writeHead(303, { 'set-cookie': 'dsh-auth-desktop=ok; Path=/; HttpOnly' });
      response.end();
      return;
    }
    if (request.method === 'HEAD' && request.url === '/' && request.headers.cookie === 'dsh-auth-desktop=ok') {
      response.writeHead(200);
      response.end();
      return;
    }
    response.writeHead(401);
    response.end();
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.closeAllConnections(); server.close(resolve); }));
  return { port: server.address().port, requests };
}

async function ownWeb({ dataRoot }, port, expected) {
  const dir = join(dataRoot, 'dsh');
  await mkdir(dir, { recursive: true });
  await writeFile(join(dir, 'web.pid'), String(process.pid));
  await writeFile(join(dir, 'web.log'), `http://127.0.0.1:${port}/?token=${expected}`);
}

test('desktop wins over a healthy managed web and supplies its own version', async t => {
  const { home, dataRoot } = await workspace(t);
  const desktop = await serve(t), own = await serve(t, 'own-fake-token');
  const dshHome = join(home, 'custom-dsh');
  await mkdir(dshHome, { recursive: true });
  await writeFile(join(dshHome, 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: desktop.port, token, version: 'desktop-test-v1',
  }));
  await ownWeb({ dataRoot }, own.port, 'own-fake-token');
  const dsh = createDsh({
    dataRoot, home, env: { PATH: '', DSH_HOME: dshHome }, detectExternal: async () => [],
  });

  const status = await dsh.status();
  assert.equal(status.running, true);
  assert.equal(status.port, desktop.port);
  assert.equal(status.token, token);
  assert.equal(status.version, 'desktop-test-v1');
  assert.equal(status.installed, true);
  assert.equal(status.managed, false);
  assert.equal((await dsh.start()).port, desktop.port);
  assert.deepEqual(await dsh.endpoint(), { port: desktop.port, token });
  assert.equal(own.requests.length, 0, 'the managed web is not contacted while Desktop is healthy');
});

test('a running desktop record without a version still counts as installed', async t => {
  const { home, dataRoot } = await workspace(t);
  const desktop = await serve(t);
  await mkdir(join(home, '.dsh'), { recursive: true });
  await writeFile(join(home, '.dsh', 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: desktop.port, token,
  }));
  const dsh = createDsh({ dataRoot, home, env: { PATH: '' }, detectExternal: async () => [] });
  const status = await dsh.status();
  assert.equal(status.running, true);
  assert.equal(status.installed, true);
});

test('DSH_HOME selects the record and the default home is ignored', async t => {
  const { home, dataRoot } = await workspace(t);
  const selected = await serve(t), ignored = await serve(t);
  const dshHome = join(home, 'custom-dsh');
  await mkdir(join(home, '.dsh'), { recursive: true });
  await mkdir(dshHome, { recursive: true });
  await writeFile(join(home, '.dsh', 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: ignored.port, token, version: 'ignored',
  }));
  await writeFile(join(dshHome, 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: selected.port, token, version: 'selected',
  }));
  const dsh = createDsh({
    dataRoot, home, env: { PATH: '', DSH_HOME: dshHome }, detectExternal: async () => [],
  });
  assert.equal((await dsh.status()).port, selected.port);
  assert.equal(ignored.requests.length, 0);
});

test('an invalid desktop record falls back to the managed web', async t => {
  const { home, dataRoot } = await workspace(t);
  const desktop = await serve(t), own = await serve(t, 'own-fake-token');
  await mkdir(join(home, '.dsh'), { recursive: true });
  await writeFile(join(home, '.dsh', 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: desktop.port, token: 'short', version: 'bad',
  }));
  await ownWeb({ dataRoot }, own.port, 'own-fake-token');
  const dsh = createDsh({
    dataRoot, home, env: { PATH: '' }, detectExternal: async () => [],
  });
  assert.equal((await dsh.status()).port, own.port);
  assert.equal(desktop.requests.length, 0);
});

test('stop never signals the desktop PID even when an old pid file names it', async t => {
  const { home, dataRoot } = await workspace(t);
  const desktop = await serve(t);
  await mkdir(join(home, '.dsh'), { recursive: true });
  await writeFile(join(home, '.dsh', 'desktop-engine.json'), JSON.stringify({
    v: 1, pid: process.pid, port: desktop.port, token, version: 'desktop-test-v1',
  }));
  await ownWeb({ dataRoot }, desktop.port, token);
  const calls = [];
  t.mock.method(process, 'kill', (pid, signal) => { calls.push({ pid, signal }); return true; });
  const dsh = createDsh({
    dataRoot, home, env: { PATH: '' }, detectExternal: async () => [],
  });
  await dsh.stop();
  assert.equal(calls.filter(call => call.signal !== 0).length, 0);
  await assert.rejects(readFile(join(dataRoot, 'dsh', 'web.pid')), { code: 'ENOENT' });
});

test('publishDesktop writes the native entry atomically and removes only its own record', async t => {
  const { home } = await workspace(t);
  const cleanups = [];
  const ctx = {
    webServer: { getOrigin: () => 'http://127.0.0.1:12345' },
    emit: (_web, _name, base, entries) => {
      const url = new URL(base);
      url.searchParams.set('token', token);
      entries.push({ label: 'dsh web', url: url.href });
    },
    get: () => undefined,
    effect: setup => cleanups.push(setup()),
  };
  registerDesktopDiscovery(ctx, { version: 'desktop-test-v1' }, { home, pid: process.pid });
  await delay(20);
  const file = join(home, 'desktop-engine.json');
  const record = JSON.parse(await readFile(file, 'utf8'));
  assert.deepEqual(record, { v: 1, pid: process.pid, port: 12345, token, version: 'desktop-test-v1' });
  await cleanups[0]();
  await assert.rejects(readFile(file), { code: 'ENOENT' });

  const second = await publishDesktop(ctx, {}, { home, pid: process.pid });
  await writeFile(file, '{"someone":"else"}\n');
  await second();
  assert.equal(await readFile(file, 'utf8'), '{"someone":"else"}\n');
});
