// Root launches (kernel chroot or PRoot) import this through NODE_OPTIONS. There
// Node resolves names through glibc, which sends A and AAAA on one socket: a
// network that refuses AAAA fails both (#152). Use Direct's per-family resolver
// instead. If it cannot start (no usable resolv.conf), keep the native lookup:
// this must never stop a Node process from running.
//
// The same preload installs the static shell guard used by Direct launches.
// A root launch runs the engine as a real guest root; the guard keeps a
// mistaken child_process call from deleting /sdcard or another protected root.
import cp from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import { installLookup } from './dns.mjs';
import { argvSafetyError, assertShellSafe, learnedAllow, noteBlockedCommand } from './safe-shell.mjs';

try {
  installLookup({ resolvConf: '/etc/resolv.conf', hostsFile: '/etc/hosts' });
} catch {
  console.error('[dsh-app] guest preload DNS initialization failed; native lookup retained');
}

const danger = (reason) => {
  const error = new Error(`已拦截危险 shell 命令：${reason}`);
  error.code = 'ERR_DANGEROUS_COMMAND';
  return error;
};

function checkInvocation(file, args, options) {
  if (typeof file !== 'string' || !file) return;
  const argv = Array.isArray(args) ? args : [];
  const text = argv.length ? [file, ...argv].join(' ') : String(file);
  if (learnedAllow(text)) return;
  const reason = argvSafetyError(file, argv);
  if (reason) {
    noteBlockedCommand(text, null, reason);
    throw danger(reason);
  }
  if (options?.shell) {
    const commandText = argv.length ? [file, ...argv].join(' ') : String(file);
    assertShellSafe(commandText);
  }
}

function installShellGuard() {
  if (globalThis[Symbol.for('dsh.go.prootShellGuard')]) return;
  globalThis[Symbol.for('dsh.go.prootShellGuard')] = true;
  const original = Object.fromEntries(
    ['spawn', 'spawnSync', 'execFile', 'execFileSync', 'exec', 'execSync']
      .map((key) => [key, cp[key]]),
  );
  for (const name of ['spawn', 'spawnSync']) {
    cp[name] = function (file, args, options) {
      if (Array.isArray(args)) checkInvocation(file, args, options);
      else if (args != null && typeof args === 'object') checkInvocation(file, [], args);
      else checkInvocation(file, [], options);
      return original[name](file, args, options);
    };
  }
  for (const name of ['execFile', 'execFileSync']) {
    cp[name] = function (file, args, options, ...rest) {
      if (Array.isArray(args)) checkInvocation(file, args, options);
      else if (args != null && typeof args === 'object') checkInvocation(file, [], args);
      else checkInvocation(file, [], options);
      return original[name](file, args, options, ...rest);
    };
  }
  cp.exec = function (command, options, callback) {
    if (typeof command === 'string') assertShellSafe(command);
    return original.exec(command, options, callback);
  };
  cp.execSync = function (command, options) {
    if (typeof command === 'string') assertShellSafe(command);
    return original.execSync(command, options);
  };
  syncBuiltinESMExports();
}

try {
  installShellGuard();
} catch {
  console.error('[dsh-app] guest preload shell guard initialization failed; native child_process retained');
}
