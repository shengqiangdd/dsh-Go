// DSH Desktop owns the native Web entry. Publish its loopback port and launch
// token beside the profile so DSH Go can attach to the desktop engine instead
// of starting a second `dsh web` and reporting the conversation as interrupted.
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { mkdir, readFile, rename, unlink, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

export function desktopRecord({ pid, port, version }, entries) {
  if (!Number.isSafeInteger(pid) || pid <= 0 || !Number.isSafeInteger(port) || port <= 0 || port > 65535) return;
  if (version !== undefined && (typeof version !== 'string' || !version.trim() || version.length > 256)) return;
  for (const entry of entries) {
    try {
      if (entry.label !== 'dsh web') continue;
      const url = new URL(entry.url);
      const tokens = url.searchParams.getAll('token');
      if (url.protocol !== 'http:' || !['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) continue;
      if (Number(url.port) !== port || url.username || url.password || url.pathname !== '/' || tokens.length !== 1) continue;
      const token = tokens[0];
      if (!/^[A-Za-z0-9_-]{43}$/.test(token)) continue;
      return { v: 1, pid, port, token, ...(version === undefined ? {} : { version }) };
    } catch {}
  }
}

export async function restrictRegistration(file, { platform = process.platform, run = promisify(execFile) } = {}) {
  if (platform !== 'win32') return;
  const options = { windowsHide: true, timeout: 10000 };
  const { stdout } = await run('whoami.exe', ['/user', '/fo', 'csv', '/nh'], options);
  const sid = stdout.match(/S-1-5-(?:[0-9]+-)*[0-9]+/)?.[0];
  if (!sid) throw new Error('Cannot resolve the current Windows user for desktop registration');
  await run('icacls.exe', [file, '/inheritance:r', '/grant:r', `*${sid}:(F)`, '*S-1-5-18:(F)', '*S-1-5-32-544:(F)'], options);
}

/** The running DSH engine version, when the process can resolve its own package. */
export function desktopRuntimeVersion() {
  try {
    const require = createRequire(process.argv[1] || import.meta.url);
    const manifest = JSON.parse(readFileSync(require.resolve('@deepseek-ai/dsh-app-boot/package.json'), 'utf8'));
    if (typeof manifest.version === 'string' && manifest.version.trim()) return manifest.version;
  } catch {}
  return undefined;
}

export async function publishDesktop(ctx, config, options = {}) {
  const home = options.home
    ?? (process.env.DSH_HOME?.trim() || ctx.get?.('profileContext')?.home || join(homedir(), '.dsh'));
  const pid = options.pid ?? process.pid;
  const version = options.version ?? config?.version ?? desktopRuntimeVersion();
  const web = ctx.webServer;
  const origin = new URL(web.getOrigin());
  if (origin.protocol !== 'http:') throw new Error('Desktop discovery requires the local HTTP listener');
  const port = Number(origin.port);
  const entries = [];
  ctx.emit(web, 'webserver/entry-url', `http://127.0.0.1:${port}/`, entries);
  const record = desktopRecord({ pid, port, version }, entries);
  if (!record) throw new Error('Desktop discovery requires the native token login entry');
  const file = join(home, 'desktop-engine.json');
  const contents = JSON.stringify(record) + String.fromCharCode(10);
  const temporary = `${file}.${randomUUID()}.tmp`;
  await mkdir(home, { recursive: true, mode: 0o700 });
  try {
    await writeFile(temporary, contents, { mode: 0o600, flag: 'wx' });
    await restrictRegistration(temporary);
    await rename(temporary, file);
  } finally {
    await unlink(temporary).catch(error => { if (error.code !== 'ENOENT') throw error; });
  }
  return async () => {
    try {
      if (await readFile(file, 'utf8') === contents) await unlink(file);
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
  };
}

/** Registers the discovery file with the plugin's lifetime; appReady owns the final port. */
export function registerDesktopDiscovery(ctx, config, options) {
  if (typeof ctx.effect !== 'function') return;
  const ready = ctx.get('appReady');
  if (!ready) {
    const pending = publishDesktop(ctx, config, options).catch(() => undefined);
    ctx.effect(() => async () => {
      const dispose = await pending;
      await dispose?.();
    }, 'desktop-engine-discovery: local registration');
    return;
  }
  let pending = Promise.resolve();
  let dispose;
  let stopped = false;
  const unsubscribe = ready.onReady(() => {
    if (stopped) return;
    pending = publishDesktop(ctx, config, options).then(cleanup => { dispose = cleanup; }).catch(() => {
      ctx.logger?.warn?.('Could not publish the local desktop engine registration');
    });
  });
  ctx.effect(() => async () => {
    stopped = true;
    unsubscribe();
    await pending;
    await dispose?.();
  }, 'desktop-engine-discovery: local registration');
}
