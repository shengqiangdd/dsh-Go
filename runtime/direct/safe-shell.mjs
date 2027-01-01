// Static shell-safety review for Direct/Android runtime command launches.
// This is a guard rail, not a kernel sandbox: it rejects destructive shell
// constructs that would otherwise delete protected roots via cd/glob/vars/
// nested shells/find/xargs before child_process can launch them.

import fs from 'node:fs';
import { dirname } from 'node:path';

const MAX_DEPTH = 8;
const PROTECTED_LABEL = '删除受保护目录';
const STORAGE_LABEL = '删除内部存储根目录';

const EXACT_PROTECTED = new Map([
  ['/', PROTECTED_LABEL], ['/system', PROTECTED_LABEL], ['/system_ext', PROTECTED_LABEL],
  ['/vendor', PROTECTED_LABEL], ['/product', PROTECTED_LABEL], ['/odm', PROTECTED_LABEL],
  ['/apex', PROTECTED_LABEL], ['/data', PROTECTED_LABEL], ['/cache', PROTECTED_LABEL],
  ['/proc', PROTECTED_LABEL], ['/sys', PROTECTED_LABEL], ['/dev', PROTECTED_LABEL],
  ['/mnt', PROTECTED_LABEL], ['/etc', PROTECTED_LABEL], ['/bin', PROTECTED_LABEL],
  ['/sbin', PROTECTED_LABEL], ['/boot', PROTECTED_LABEL], ['/usr', PROTECTED_LABEL],
  ['/lib', PROTECTED_LABEL], ['/lib64', PROTECTED_LABEL], ['/workspace', PROTECTED_LABEL],
  ['/root', PROTECTED_LABEL], ['/data/local/tmp', PROTECTED_LABEL], ['/opt', PROTECTED_LABEL],
  ['/data/media', STORAGE_LABEL],
  ['/data/data', PROTECTED_LABEL], ['/data/system', PROTECTED_LABEL],
  ['/data/vendor', PROTECTED_LABEL], ['/data/adb', PROTECTED_LABEL],
  ['/data/misc', PROTECTED_LABEL], ['/data/user', PROTECTED_LABEL],
  ['/data/user/0', PROTECTED_LABEL], ['/data/app', PROTECTED_LABEL],
  ['/data/media', STORAGE_LABEL], ['/data/media/0', STORAGE_LABEL],
  ['/storage', STORAGE_LABEL], ['/storage/emulated', STORAGE_LABEL],
  ['/storage/emulated/0', STORAGE_LABEL], ['/sdcard', STORAGE_LABEL],
  ['/sdcard/Download', STORAGE_LABEL], ['/sdcard/DCIM', STORAGE_LABEL],
  ['/sdcard/Pictures', STORAGE_LABEL], ['/sdcard/Documents', STORAGE_LABEL],
  ['/sdcard/Movies', STORAGE_LABEL], ['/sdcard/Music', STORAGE_LABEL],
  ['/sdcard/Android', STORAGE_LABEL],
]);
const PROTECTED_SUBTREES = [
  '/system', '/system_ext', '/vendor', '/product', '/odm', '/apex',
  '/proc', '/sys', '/dev/block', '/etc', '/bin', '/sbin', '/boot', '/usr', '/lib', '/lib64',
  '/data/data', '/data/system', '/data/vendor', '/data/adb', '/data/misc', '/data/user', '/data/app',
  '/root/.dsh', '/opt/dsh', '/opt/dsh-go', '/opt/node',
];
const WRITE_PROTECTED_SUBTREES = [
  '/system', '/system_ext', '/vendor', '/product', '/odm', '/apex',
  '/proc', '/sys', '/dev/block', '/etc', '/bin', '/sbin', '/boot', '/usr', '/lib', '/lib64',
  '/data/data', '/data/system', '/data/vendor', '/data/adb', '/data/misc', '/data/user', '/data/app',
  '/root/.dsh', '/opt/dsh', '/opt/dsh-go', '/opt/node',
];
const DESTRUCTIVE = new Set([
  'rm', 'rmdir', 'unlink', 'shred', 'mv', 'cp', 'dd', 'truncate',
  'chmod', 'chown', 'chgrp', 'mkfs', 'mkfs.ext4', 'mkfs.f2fs', 'mkfs.vfat',
  'wipefs', 'mkswap', 'fdisk', 'parted', 'fastboot', 'flash_image', 'format',
]);
const PREFIX_NO_ARG = new Set(['nohup', 'time', 'command', 'builtin', 'exec', 'setsid']);
const CONTROL_WORDS = new Set([
  'if', 'then', 'else', 'elif', 'fi', 'for', 'do', 'done', 'while', 'until',
  'case', 'esac', 'select', 'in', 'function', '!', 'coproc', 'time',
]);
const SHELL_NAMES = new Set(['sh', 'bash', 'ash', 'zsh', 'dash', 'ksh', 'mksh', 'fish', 'su']);

const basename = value => value.slice(value.lastIndexOf('/') + 1);
const normalizePath = raw => {
  const parts = [];
  for (const seg of raw.split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') { if (parts.length) parts.pop(); continue; }
    parts.push(seg);
  }
  return parts.length ? '/' + parts.join('/') : '/';
};
const resolvePath = (raw, cwd) => {
  if (!raw || raw.includes('$SUB') || /[{}]/.test(raw)) return null;
  if (raw.startsWith('/')) return normalizePath(raw);
  if (raw.startsWith('~')) return null;
  if (!cwd) return null;
  return normalizePath(cwd + '/' + raw);
};
const readScriptBody = (raw, cwd) => {
  const path = resolvePath(raw, cwd ?? '/');
  if (!path) return null;
  try {
    const stat = fs.statSync(path);
    if (!stat.isFile() || stat.size > 1_048_576) return null;
    return fs.readFileSync(path, 'utf8');
  } catch {
    return null;
  }
};
const directScriptBody = (raw, cwd) => {
  const path = resolvePath(raw, cwd ?? '/');
  if (!path) return null;
  try {
    const stat = fs.statSync(path);
    if (!stat.isFile() || stat.size > 1_048_576) return null;
    const body = fs.readFileSync(path, 'utf8');
    // A shebang script, or plain text a shell would fall back to running (ENOEXEC);
    // binaries (ELF and friends) are not scripts and are left alone.
    if (body.startsWith('#!')) return body;
    return body.slice(0, 512).includes('\u0000') ? null : body;
  } catch {
    return null;
  }
};
// The Gradle wrapper ships with the project and only launches the wrapper main; its own
// eval lines are part of the wrapper, not something the caller typed.
const isGradleWrapper = body => body.includes('org.gradle.wrapper.GradleWrapperMain') && body.includes('gradle-wrapper.jar');

const scriptArgument = args => {
  for (let i = 0; i < args.length; i++) {
    const v = args[i].value;
    if (v === '--') return args[i + 1] || null;
    if (v.startsWith('-') || v.startsWith('+')) {
      if (['-o', '+o', '-O', '+O'].includes(v)) i++;
      continue;
    }
    return args[i];
  }
  return null;
};
const isDangerousDevicePath = path => path.startsWith('/dev/block') || path.startsWith('/dev/sd') ||
  path.startsWith('/dev/mmcblk') || path.startsWith('/dev/nvme') || path.startsWith('/dev/dm-') ||
  path.startsWith('/dev/loop') || path.startsWith('/dev/disk/');
const globBase = normalized => {
  if (!/[*?\[]/.test(normalized)) return normalized;
  const keep = [];
  for (const part of normalized.split('/').filter(Boolean)) {
    if (/[*?\[]/.test(part)) break;
    keep.push(part);
  }
  return keep.length ? '/' + keep.join('/') : '/';
};
// Android exposes the same user storage under several paths; protecting one name
// has to protect every alias of it.
const STORAGE_ALIASES = [
  ['/storage/emulated/0', '/sdcard'],
  ['/storage/self/primary', '/sdcard'],
  ['/mnt/sdcard', '/sdcard'],
  ['/data/media/0', '/sdcard'],
];
const canonicalStorage = normalized => {
  for (const [alias, target] of STORAGE_ALIASES) {
    if (normalized === alias) return target;
    if (normalized.startsWith(alias + '/')) return target + normalized.slice(alias.length);
  }
  return normalized;
};
// The check is lexical; a symlink would otherwise hide the real target from it.
// Resolve the deepest existing ancestor so a linked parent still counts.
const realPathOf = normalized => {
  try { return fs.realpathSync(normalized); } catch {}
  const parts = normalized.split('/').filter(Boolean);
  for (let i = parts.length - 1; i > 0; i--) {
    try {
      return normalizePath(fs.realpathSync('/' + parts.slice(0, i).join('/')) + '/' + parts.slice(i).join('/'));
    } catch {}
  }
  return normalized;
};
const protectedDeleteLabel = normalized => {
  const path = canonicalStorage(realPathOf(normalized));
  const hasGlob = /[*?\[]/.test(path);
  const base = hasGlob ? globBase(path) : (path.replace(/\/+$/, '') || '/');
  if (EXACT_PROTECTED.has(base)) return EXACT_PROTECTED.get(base);
  for (const subtree of PROTECTED_SUBTREES) {
    if (base === subtree || base.startsWith(subtree + '/')) return PROTECTED_LABEL;
  }
  return null;
};
const protectedWriteLabel = normalized => {
  const base = canonicalStorage(realPathOf(normalized)).replace(/\/+$/, '') || '/';
  if (EXACT_PROTECTED.has(base)) return '写入受保护目录';
  for (const subtree of WRITE_PROTECTED_SUBTREES) {
    if (base === subtree || base.startsWith(subtree + '/')) return '写入受保护目录';
  }
  return null;
};
const isClearlyRelativeSafe = raw => {
  if (!raw || raw.startsWith('/') || raw.startsWith('~') || raw.includes('$') || raw.includes('`')) return false;
  const parts = raw.split('/').filter(Boolean);
  if (!parts.length) return false;
  let depth = 0;
  for (const part of parts) {
    if (part === '.') continue;
    if (part === '..') { if (--depth < 0) return false; } else depth++;
  }
  return depth > 0;
};
const parseAssignment = value => {
  const eq = value.indexOf('=');
  if (eq <= 0) return null;
  const name = value.slice(0, eq);
  return /^[A-Za-z_][A-Za-z0-9_]*$/.test(name) ? [name, value.slice(eq + 1)] : null;
};
const readBacktick = (script, start) => {
  let out = '', i = start;
  while (i < script.length) {
    const c = script[i];
    if (c === '\\' && i + 1 < script.length) { out += script[i + 1]; i += 2; continue; }
    if (c === '`') return [out, i + 1];
    out += c; i++;
  }
  return [null, script.length];
};
const readDollarParen = (script, start) => {
  let out = '', depth = 1, i = start, quote = null;
  while (i < script.length) {
    const c = script[i];
    if (quote) {
      if (c === '\\' && quote === '"' && i + 1 < script.length) { out += c + script[i + 1]; i += 2; continue; }
      if (c === quote) quote = null;
      out += c; i++; continue;
    }
    if (c === "'" || c === '"') { quote = c; out += c; i++; continue; }
    if (c === '(') { depth++; out += c; i++; continue; }
    if (c === ')') { depth--; if (depth === 0) return [out, i + 1]; out += c; i++; continue; }
    out += c; i++;
  }
  return [null, script.length];
};
const lex = script => {
  const tokens = [];
  let i = 0;
  const n = script.length;
  while (i < n) {
    const c = script[i];
    if (c === ' ' || c === '\t' || c === '\r') { i++; continue; }
    if (c === '\n') { tokens.push({ op: '\n' }); i++; continue; }
    if (c === '#') { while (i < n && script[i] !== '\n') i++; continue; }
    if (c === ';' || c === '|' || c === '&' || c === '(' || c === ')') {
      if (c === '|' && script[i + 1] === '|') { tokens.push({ op: '||' }); i += 2; continue; }
      if (c === '|' && script[i + 1] === '&') { tokens.push({ op: '|' }); i += 2; continue; }
      if (c === '|') { tokens.push({ op: '|' }); i++; continue; }
      if (c === '&' && script[i + 1] === '&') { tokens.push({ op: '&&' }); i += 2; continue; }
      if (c === '&' && script[i + 1] === '>') { tokens.push({ op: 'REDIR_OUT' }); i += 2; if (script[i] === '>') i++; continue; }
      if (c === '&') { tokens.push({ op: '&' }); i++; continue; }
      tokens.push({ op: c }); i++; continue;
    }
    if (c === '>' || c === '<' || (c >= '0' && c <= '9' && (script[i + 1] === '>' || script[i + 1] === '<'))) {
      // Process substitution `<(...)` / `>(...)` runs its body as a command; keep the
      // body as a substitution so it is scanned and the word is never taken literally.
      if ((c === '<' || c === '>') && script[i + 1] === '(') {
        const [inner, next] = readDollarParen(script, i + 2);
        tokens.push({ word: true, value: '$SUB', dynamic: true, glob: false, substitutions: inner === null ? [] : [inner] });
        i = next;
        continue;
      }
      if (c >= '0' && c <= '9') i++;
      const ch = script[i];
      if (ch === '>') {
        const duplicated = script[i + 1] === '&';
        if (script[i + 1] === '>' || script[i + 1] === '|' || script[i + 1] === '&') i += 2; else i++;
        tokens.push({ op: duplicated ? 'REDIR_DUP' : 'REDIR_OUT' });
      } else {
        let skip = 1;
        if (script[i + 1] === ch) skip = 2;
        if (skip === 2 && script[i + 2] === '<') skip = 3;
        if (script[i + skip] === '-') skip++;
        i += skip; tokens.push({ op: 'REDIR_IN' });
      }
      continue;
    }
    const before = i === 0 ? ' ' : script[i - 1];
    const after = i + 1 >= n ? ' ' : script[i + 1];
    if ((c === '{' || c === '}') && /[ \t\n;()]/.test(before) && /[ \t\n;}]/.test(after)) {
      tokens.push({ op: c }); i++; continue;
    }
    let value = '', dynamic = false, glob = false, consumed = false;
    const substitutions = [];
    while (i < n) {
      const ch = script[i];
      if (/[ \t\r\n;|&()<>]/.test(ch)) break;
      consumed = true;
      if (ch === '\\') {
        if (i + 1 < n) { value += script[i + 1]; i += 2; } else i++;
      } else if (ch === "'") {
        i++;
        while (i < n && script[i] !== "'") { value += script[i]; i++; }
        if (i < n) i++;
      } else if (ch === '"') {
        i++;
        while (i < n && script[i] !== '"') {
          const dc = script[i];
          if (dc === '\\' && i + 1 < n && ['"', '\\', '$', '`'].includes(script[i + 1])) {
            value += script[i + 1]; i += 2;
          } else if (dc === '`') {
            const [inner, next] = readBacktick(script, i + 1);
            if (inner !== null) substitutions.push(inner);
            value += '$SUB'; dynamic = true; i = next;
          } else if (dc === '$' && script[i + 1] === '(') {
            const [inner, next] = readDollarParen(script, i + 2);
            if (inner !== null) substitutions.push(inner);
            value += '$SUB'; dynamic = true; i = next;
          } else if (dc === '$') { dynamic = true; value += dc; i++; }
          else { value += dc; i++; }
        }
        if (i < n) i++;
      } else if (ch === '`') {
        const [inner, next] = readBacktick(script, i + 1);
        if (inner !== null) substitutions.push(inner);
        value += '$SUB'; dynamic = true; i = next;
      } else if (ch === '$') {
        if (script[i + 1] === '(') {
          const [inner, next] = readDollarParen(script, i + 2);
          if (inner !== null) substitutions.push(inner);
          value += '$SUB'; dynamic = true; i = next;
        } else { dynamic = true; value += ch; i++; }
      } else if (/[*?\[]/.test(ch)) {
        glob = true; dynamic = true; value += ch; i++;
      } else if (ch === '~') {
        if (!value) dynamic = true;
        value += ch; i++;
      } else { value += ch; i++; }
    }
    if (consumed) tokens.push({ word: true, value, dynamic, glob, substitutions });
    else i++;
  }
  return tokens;
};

const expandWord = (word, state) => {
  if (word.substitutions.length) return { value: word.value, dynamic: true, glob: word.glob };
  // The lexer marks only unquoted $ / ` as dynamic; a quoted or escaped one is
  // a literal character, so it must not be expanded or reported as dynamic.
  if (!word.dynamic) return { value: word.value, dynamic: false, glob: word.glob };
  const raw = word.value;
  let out = '', dynamic = false;
  for (let i = 0; i < raw.length; i++) {
    const c = raw[i];
    if (c === '$') {
      if (raw[i + 1] === '{') {
        const end = raw.indexOf('}', i + 2);
        if (end > 0) {
          const v = state.vars.get(raw.slice(i + 2, end));
          if (v !== undefined) out += v; else dynamic = true;
          i = end; continue;
        }
        dynamic = true; continue;
      }
      if (/[A-Za-z_]/.test(raw[i + 1] || '')) {
        let j = i + 1;
        while (j < raw.length && /[A-Za-z0-9_]/.test(raw[j])) j++;
        const v = state.vars.get(raw.slice(i + 1, j));
        if (v !== undefined) out += v; else dynamic = true;
        i = j - 1; continue;
      }
      dynamic = true; continue;
    }
    out += c;
  }
  return { value: out, dynamic, glob: word.glob };
};

const deletionTargets = args => {
  const result = [];
  let endOptions = false;
  for (const arg of args) {
    if (!endOptions && arg.value === '--') { endOptions = true; continue; }
    if (!endOptions && arg.value.startsWith('-')) continue;
    result.push(arg);
  }
  return result;
};
const findShellCommandArgument = args => {
  for (let i = 0; i < args.length; i++) {
    const v = args[i].value;
    if (v === '-c' || v === '--command') return args[i + 1] || null;
    if (v.startsWith('-') && !v.startsWith('--') && v.length > 1 && v.includes('c')) return args[i + 1] || null;
  }
  return null;
};
const xargsSubcommandIndex = args => {
  let i = 0;
  const takesArg = new Set(['-I', '-n', '-P', '-L', '-d', '-E', '-s', '-a', '-R']);
  while (i < args.length) {
    const v = args[i].value;
    if (v === '--') return i + 1;
    if (v.startsWith('-')) { i += takesArg.has(v) && i + 1 < args.length ? 2 : 1; continue; }
    return i;
  }
  return args.length;
};
const stripPrefixes = (args, start) => {
  let i = start;
  while (i < args.length) {
    const name = basename(args[i].value).toLowerCase();
    if (CONTROL_WORDS.has(name)) { i++; continue; }
    if (name === 'busybox' || name === 'toybox') { i++; continue; }
    if (PREFIX_NO_ARG.has(name) || ['sudo', 'env', 'timeout', 'nice', 'ionice', 'stdbuf'].includes(name)) {
      i++;
      if (name === 'exec') {
        while (i < args.length && args[i].value.startsWith('-')) {
          const v = args[i].value;
          if (v === '--') { i++; break; }
          const takesArg = ['-a', '-S'].includes(v);
          i++;
          if (takesArg && i < args.length) i++;
        }
        continue;
      }
      if (name === 'command') {
        while (i < args.length && args[i].value.startsWith('-')) {
          const v = args[i].value;
          if (v === '--') { i++; break; }
          if (v === '-v' || v === '-V') return args.length;
          i++;
        }
        continue;
      }
      if (name === 'env') {
        while (i < args.length) {
          const v = args[i].value;
          if (v === '--') { i++; break; }
          if (!v.startsWith('-') || v === '-') break;
          if (v === '-u' || v === '--unset' || v === '-C' || v === '--chdir' ||
              v === '-S' || v === '--split-string' || v.startsWith('--unset=') ||
              v.startsWith('--chdir=') || v.startsWith('--split-string=')) {
            const takesNext = ['-u', '--unset', '-C', '--chdir', '-S', '--split-string'].includes(v);
            i += takesNext ? 2 : 1;
            continue;
          }
          i++;
        }
        while (i < args.length && parseAssignment(args[i].value)) i++;
      } else {
        while (i < args.length) {
          const v = args[i].value;
          if (v === '--') { i++; break; }
          if (!v.startsWith('-') || v === '-') break;
          const baseOpt = v.includes('=') ? v.slice(0, v.indexOf('=')) : v;
          const takesArg = name === 'sudo'
            ? ['-u', '-g', '-C', '-h', '-p', '-r', '-t', '-U', '-D', '--user', '--group', '--host', '--prompt', '--role', '--type', '--other-user', '--chdir'].includes(baseOpt)
            : name === 'timeout' ? ['-s', '-k', '--signal', '--kill-after'].includes(baseOpt)
            : name === 'nice' ? ['-n', '--adjustment'].includes(baseOpt)
            : name === 'ionice' ? ['-c', '-n', '--class', '--classdata'].includes(baseOpt)
            : ['-i', '-o', '-e'].includes(baseOpt);
          i++;
          if (takesArg && !v.includes('=') && i < args.length) i++;
        }
        if (name === 'timeout' && i < args.length && /^[0-9]+(\.[0-9]+)?[smh]?$/.test(args[i].value)) i++;
      }
      continue;
    }
    break;
  }
  return i;
};
const checkFind = (args, state, depth) => {
  if (!args.length) return null;
  let exprStart = args.length;
  for (let i = 0; i < args.length; i++) {
    const v = args[i].value;
    if (v.startsWith('-') || v === '(' || v === '!' || v === ')') { exprStart = i; break; }
  }
  const paths = exprStart === 0 ? [{ value: '.', dynamic: false }] : args.slice(0, exprStart);
  const expr = args.slice(exprStart);
  const hasDelete = expr.some(x => x.value === '-delete');
  const execIndex = expr.findIndex(x => ['-exec', '-execdir', '-ok', '-okdir'].includes(x.value));
  let execCommandName = null;
  if (execIndex >= 0) {
    const sub = expr.slice(execIndex + 1);
    const end = sub.findIndex(x => x.value === ';' || x.value === '+');
    const command = sub.slice(0, end < 0 ? sub.length : end);
    if (command.length) {
      const stripped = stripPrefixes(command, 0);
      execCommandName = command[stripped] ? basename(command[stripped].value).toLowerCase() : null;
      for (const envName of envSplitCommandNames(command)) {
        if (DESTRUCTIVE.has(envName) || SHELL_NAMES.has(envName) || envName === 'eval') {
          execCommandName = envName;
          break;
        }
      }
    }
  }
  const execDangerous = execCommandName !== null &&
    (DESTRUCTIVE.has(execCommandName) || SHELL_NAMES.has(execCommandName) || execCommandName === 'eval');
  if (hasDelete || execDangerous) {
    for (const p of paths) {
      if (p.dynamic) return 'find 删除目标无法静态确认';
      const resolved = resolvePath(p.value, state.cwd);
      if (!resolved) {
        if (p.dynamic || !isClearlyRelativeSafe(p.value)) return 'find 删除目标无法静态确认';
        continue;
      }
      const label = protectedDeleteLabel(resolved);
      if (label) return label;
    }
  }
  if (execIndex >= 0) {
    const sub = expr.slice(execIndex + 1);
    const end = sub.findIndex(x => x.value === ';' || x.value === '+');
    const command = sub.slice(0, end < 0 ? sub.length : end);
    if (command.length) {
      const stripped = stripPrefixes(command, 0);
      const name = command[stripped] ? basename(command[stripped].value).toLowerCase() : null;
      if (DESTRUCTIVE.has(name)) {
        const resolved = resolvePath(command[0].value, state.cwd);
        if (!resolved) {
          if (isClearlyRelativeSafe(command[0].value)) return null;
          return '通过 find -exec 执行破坏命令';
        }
        const label = protectedDeleteLabel(resolved);
        if (label) return label;
        return null;
      }
      if (SHELL_NAMES.has(name) || name === 'eval') {
        const nested = findShellCommandArgument(command.slice(stripped + 1));
        if (nested && !nested.dynamic) return scanShell(nested.value, { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
        return '通过 find -exec 执行嵌套 shell';
      }
      const envSplit = scanEnvSplitStrings(command.slice(stripped + 1), state, depth);
      if (envSplit) return envSplit;
    }
  }
  return null;
};
const checkEmbeddedCode = (code, state, depth) => {
  const lower = code.toLowerCase();
  // subprocess.run(['rm', '-rf', '/']) / os.remove(...) spell the argv out instead of a command string.
  const argvRuns = [...code.matchAll(/\[([^\[\]]*)\]/g)]
    .map(m => [...m[1].matchAll(/["']([^"'\n]*)["']/g)].map(x => x[1]))
    .filter(items => items.length >= 2 && DESTRUCTIVE.has(basename(items[0]).toLowerCase()));
  const destructive = argvRuns.length > 0 ||
    ['rmtree', 'rm_sync', 'rmsync', 'rm -rf', 'rm -fr', 'os.removedirs', 'unlink', 'os.remove', 'os.rmdir'].some(x => lower.includes(x)) ||
    /\brm\b[^\n"']*--(recursive|force)|\brm\b[^\n"']*-[a-z]*[rf]/.test(lower);
  if (!destructive) return null;
  for (const match of code.matchAll(/["'](\/[^"'\\]*)["']/g)) {
    const label = protectedDeleteLabel(normalizePath(match[1]));
    if (label) return label;
  }
  if (/exec|system|spawn|popen|child_process|subprocess|shell/i.test(code)) {
    for (const match of code.matchAll(/["']([^"'\n]*)["']/g)) {
      const literal = match[1];
      if (!/\brm\b.*(--recursive|--force|-[a-z]*[rf])|rmtree|rm_sync|rmsync/i.test(literal)) continue;
      const result = scanShellImpl(literal, { cwd: state?.cwd ?? null, vars: new Map() }, depth + 1);
      if (result) return result;
    }
  }
  for (const items of argvRuns) {
    for (const item of items.slice(1)) {
      if (item.startsWith('-')) continue;
      const label = protectedDeleteLabel(normalizePath(item)) || protectedWriteLabel(normalizePath(item));
      if (label) return label;
    }
  }
  return null;
};

const scanEnvSplitStrings = (args, state, depth) => {
  for (let i = 0; i < args.length; i++) {
    const name = basename(args[i].value).toLowerCase();
    if (name !== 'env') continue;
    for (let j = i + 1; j < args.length; j++) {
      const v = args[j].value;
      if (v === '--') break;
      if (!v.startsWith('-') || v === '-') break;
      let script = null;
      if (v === '-S' || v === '--split-string') script = args[j + 1] ?? null;
      else if (v.startsWith('--split-string=')) script = { value: v.slice('--split-string='.length), dynamic: args[j].dynamic };
      else if (v.startsWith('-S') && v.length > 2) script = { value: v.slice(2), dynamic: args[j].dynamic };
      if (script) {
        if (script.dynamic) return '通过 env -S 执行动态命令';
        const result = scanShellImpl(script.value, { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
        if (result) return result;
      }
    }
  }
  return null;
};

const envSplitCommandNames = args => {
  const names = [];
  for (let i = 0; i < args.length; i++) {
    const name = basename(args[i].value).toLowerCase();
    if (name !== 'env') continue;
    for (let j = i + 1; j < args.length; j++) {
      const v = args[j].value;
      if (v === '--') break;
      if (!v.startsWith('-') || v === '-') break;
      let script = null;
      if (v === '-S' || v === '--split-string') script = args[j + 1]?.value ?? null;
      else if (v.startsWith('--split-string=')) script = v.slice('--split-string='.length);
      else if (v.startsWith('-S') && v.length > 2) script = v.slice(2);
      if (script !== null) {
        const first = script.trim().split(/\s+/)[0] || '';
        if (first) names.push(basename(first).toLowerCase());
      }
      const takesNext = ['-u', '--unset', '-C', '--chdir', '-S', '--split-string'].includes(v);
      j += takesNext ? 1 : 0;
    }
  }
  return names;
};

// A script file uses variables for paths as a matter of course; there only a literal
// dangerous target is worth stopping. A command typed directly stays strict.
function scanScriptBody(body, state, depth) {
  const result = scanShellImpl(body, { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
  return result && result.endsWith('无法静态确认') ? null : result;
}
function scanShellImpl(script, state, depth) {
  if (depth > MAX_DEPTH) return '命令嵌套层级过深，疑似通过 shell 逃逸';
  const tokens = lex(script);
  let words = [];
  let redirects = [];
  const processCommand = () => {
    for (const word of [...words, ...redirects]) {
      for (const sub of word.substitutions) {
        const result = scanShellImpl(sub, { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
        if (result) return result;
      }
    }
    const expanded = words.map(w => expandWord(w, state));
    // for NAME in a b; do ...; done: bind the loop variable to a static value so the body's
    // checks see real operands. Only words that are already clearly relative paths are bound.
    if (expanded.length >= 3 && expanded[0].value === 'for' && expanded[2].value === 'in') {
      const name = expanded[1].value;
      const values = expanded.slice(3);
      if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) {
        if (values.length && values.every(v => !v.dynamic && !v.glob && isClearlyRelativeSafe(v.value))) state.vars.set(name, values[0].value);
        else state.vars.delete(name);
        return null;
      }
    }
    const envSplit = scanEnvSplitStrings(expanded, state, depth);
    if (envSplit) return envSplit;
    for (const redirect of redirects) {
      const value = expandWord(redirect, state);
      if (value.dynamic) continue;
      const target = resolvePath(value.value, state.cwd);
      if (!target) continue;
      if (isDangerousDevicePath(target)) return '直接写块设备';
      if (target.startsWith('/dev/') && !['/dev/null', '/dev/zero', '/dev/stdout', '/dev/stderr', '/dev/tty'].includes(target) && !target.startsWith('/dev/fd/')) {
        return '直接写块设备';
      }
      const writeLabel = protectedWriteLabel(target);
      if (writeLabel) return writeLabel;
    }
    if (!expanded.length) return null;
    let index = 0;
    while (index < expanded.length) {
      const assign = parseAssignment(expanded[index].value);
      if (!assign) break;
      if (expanded[index].dynamic) state.vars.delete(assign[0]); else state.vars.set(assign[0], assign[1]);
      index++;
    }
    if (index >= expanded.length) return null;
    const firstBase = basename(expanded[index].value);
    if (['export', 'local', 'declare', 'readonly'].includes(firstBase)) {
      for (let j = index + 1; j < expanded.length; j++) {
        const assign = parseAssignment(expanded[j].value);
        if (!assign) continue;
        if (expanded[j].dynamic) state.vars.delete(assign[0]); else state.vars.set(assign[0], assign[1]);
      }
      return null;
    }
    index = stripPrefixes(expanded, index);
    if (index >= expanded.length) return null;
    const commandName = basename(expanded[index].value).toLowerCase();
    const args = expanded.slice(index + 1);
    if (commandName === 'xargs') {
      const subIndex = xargsSubcommandIndex(args);
      if (subIndex >= args.length) return null;
      const subArgs = args.slice(subIndex);
      const stripped = stripPrefixes(subArgs, 0);
      const subName = subArgs[stripped] ? basename(subArgs[stripped].value).toLowerCase() : null;
      if (DESTRUCTIVE.has(subName)) return '通过 xargs 执行破坏命令';
      if (SHELL_NAMES.has(subName) || subName === 'eval') return '通过 xargs 执行嵌套 shell';
      const envNames = envSplitCommandNames(subArgs);
      if (envNames.some(x => DESTRUCTIVE.has(x))) return '通过 xargs 执行破坏命令';
      if (envNames.some(x => SHELL_NAMES.has(x) || x === 'eval')) return '通过 xargs 执行嵌套 shell';
      const envSplit = scanEnvSplitStrings(subArgs, state, depth);
      if (envSplit) return envSplit;
      return null;
    }
    if (SHELL_NAMES.has(commandName)) {
      const shellArg = findShellCommandArgument(args);
      if (shellArg) {
        if (shellArg.dynamic) return '通过嵌套 shell 执行动态命令';
        return scanShellImpl(shellArg.value, { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
      }
      if (commandName !== 'su') {
        const script = scriptArgument(args);
        if (!script) return '通过管道或标准输入执行嵌套 shell';
        // Inside a script file a variable path is ordinary shell style; only a path the
        // caller typed directly must be statically knowable.
        if (script.dynamic || script.glob) return depth > 0 ? null : '脚本路径无法静态确认';
        const body = readScriptBody(script.value, state.cwd);
        if (body === null) return depth > 0 ? null : `脚本内容无法确认：${script.value}（先 cd 到该目录或用绝对路径）`;
        if (isGradleWrapper(body)) return null;
        return scanScriptBody(body, state, depth);
      }
      return null;
    }
    if (commandName === 'eval') {
      if (!args.length) return null;
      if (args.some(x => x.dynamic)) return '通过 eval 执行动态命令';
      return scanShellImpl(args.map(x => x.value).join(' '), { cwd: state.cwd, vars: new Map(state.vars) }, depth + 1);
    }
    if (commandName === 'source' || commandName === '.') {
      const script = args[0];
      if (!script) return null;
      if (script.dynamic || script.glob) return depth > 0 ? null : '脚本路径无法静态确认';
      const body = readScriptBody(script.value, state.cwd);
      if (body === null) return depth > 0 ? null : `脚本内容无法确认：${script.value}`;
      return scanScriptBody(body, state, depth);
    }
    // A script launched directly (`./x.sh`, `/path/x.sh`) is read and reviewed by the same rules.
    if (expanded[index].value.includes('/')) {
      const body = directScriptBody(expanded[index].value, state.cwd);
      if (body !== null) {
        if (isGradleWrapper(body)) return null;
        return scanScriptBody(body, state, depth);
      }
    }
    if (commandName === 'find') return checkFind(args, state, depth);
    if (['python', 'python3', 'node', 'perl', 'ruby'].includes(commandName)) {
      const inline = commandName === 'node'
        ? (() => { const i = args.findIndex(x => x.value === '-e' || x.value === '--eval'); return i >= 0 ? args[i + 1] : null; })()
        : (() => { const i = args.findIndex(x => x.value === '-c' || x.value === '-e'); return i >= 0 ? args[i + 1] : null; })();
      if (inline && !inline.dynamic) {
        const result = checkEmbeddedCode(inline.value, state, depth);
        if (result) return result;
      }
    }
    if (commandName === 'cd' || commandName === 'pushd' || commandName === 'popd') {
      if (commandName !== 'cd') { state.cwd = null; return null; }
      const target = args[0];
      state.cwd = !target || target.dynamic || target.value === '-' ? null : resolvePath(target.value, state.cwd);
      return null;
    }
    if (['rm', 'rmdir', 'unlink', 'shred'].includes(commandName)) {
      for (const target of deletionTargets(args)) {
        if (target.dynamic && !target.glob) return '删除目标无法静态确认';
        const path = resolvePath(target.value, state.cwd);
        if (!path) {
          if (target.glob || !isClearlyRelativeSafe(target.value)) return '删除目标无法静态确认';
          continue;
        }
        const label = protectedDeleteLabel(path);
        if (label) return label;
      }
      return null;
    }
    if (['mv', 'cp', 'ln'].includes(commandName)) {
      let targetDir = null;
      let skipNext = false;
      const operands = [];
      for (let argIndex = 0; argIndex < args.length; argIndex++) {
        const arg = args[argIndex];
        if (skipNext) { skipNext = false; continue; }
        const v = arg.value;
        if (v === '--') continue;
        if (v === '-t' || v === '--target-directory') {
          targetDir = args[argIndex + 1] || null;
          skipNext = true;
          continue;
        }
        if (v.startsWith('--target-directory=')) {
          targetDir = { value: v.slice('--target-directory='.length), dynamic: arg.dynamic, glob: arg.glob };
          continue;
        }
        if (v.startsWith('-t') && v.length > 2) {
          targetDir = { value: v.slice(2), dynamic: arg.dynamic, glob: arg.glob };
          continue;
        }
        if (v.startsWith('-')) continue;
        operands.push(arg);
      }
      const targets = targetDir ? [targetDir] : (operands.length ? [operands[operands.length - 1]] : []);
      const sources = targetDir ? operands : operands.slice(0, -1);
      for (const operand of [...sources, ...targets]) {
        if (operand.dynamic && !operand.glob) return '文件变动目标无法静态确认';
        const path = resolvePath(operand.value, state.cwd);
        if (!path) {
          if (!isClearlyRelativeSafe(operand.value)) return '文件变动目标无法静态确认';
          continue;
        }
        if (isDangerousDevicePath(path)) return '直接写块设备';
        if (commandName !== 'cp' || targets.includes(operand)) {
          const label = protectedDeleteLabel(path);
          if (label) return label;
        }
        if (targets.includes(operand)) {
          const writeLabel = protectedWriteLabel(path);
          if (writeLabel) return writeLabel;
        }
      }
      return null;
    }
    if (['chmod', 'chown', 'chgrp'].includes(commandName)) {
      for (const operand of args.filter(x => !x.value.startsWith('-')).slice(1)) {
        if (operand.dynamic && !operand.glob) return '权限变更目标无法静态确认';
        const path = resolvePath(operand.value, state.cwd);
        if (!path) { if (isClearlyRelativeSafe(operand.value)) continue; return '权限变更目标无法静态确认'; }
        const label = protectedDeleteLabel(path) || protectedWriteLabel(path);
        if (label) return label;
      }
      return null;
    }
    if (commandName === 'dd') {
      const output = args.find(x => x.value.startsWith('of='));
      if (output) {
        if (output.dynamic) return 'dd 输出目标无法静态确认';
        const target = resolvePath(output.value.slice(3), state.cwd);
        if (target && (isDangerousDevicePath(target) || target.startsWith('/dev/'))) return '直接写块设备';
        if (target) {
          const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
          if (label) return label;
        }
      }
      return null;
    }
    if (commandName === 'tee') {
      for (const operand of args.filter(x => !x.value.startsWith('-'))) {
        if (operand.dynamic) return '写入目标无法静态确认';
        const target = resolvePath(operand.value, state.cwd);
        if (!target) continue;
        if (isDangerousDevicePath(target)) return '直接写块设备';
        const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
        if (label) return label;
      }
      return null;
    }
    if (commandName === 'install') {
      const operands = args.filter(x => !x.value.startsWith('-'));
      for (let i = 0; i < operands.length; i++) {
        const operand = operands[i];
        if (operand.dynamic) return '写入目标无法静态确认';
        const target = resolvePath(operand.value, state.cwd);
        if (!target) continue;
        if (isDangerousDevicePath(target)) return '直接写块设备';
        const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
        if (label) return label;
      }
      return null;
    }
    if (commandName === 'sed' || commandName === 'perl') {
      const inPlace = args.some(x => (x.value.startsWith('-') && !x.value.startsWith('--') && x.value.includes('i')) ||
        x.value === '--in-place' || x.value.startsWith('--in-place='));
      if (inPlace) {
        for (const operand of args.filter(x => !x.value.startsWith('-'))) {
          if (operand.dynamic) return '写入目标无法静态确认';
          const target = resolvePath(operand.value, state.cwd);
          if (!target) continue;
          const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
          if (label) return label;
        }
      }
      return null;
    }
    // The interpreter one-liners that can still reach the filesystem without an
    // explicit shell: their string literals are reviewed like python/node code.
    if (['awk', 'gawk', 'mawk', 'php', 'lua', 'luajit'].includes(commandName)) {
      for (const arg of args) {
        if (arg.dynamic) continue;
        const result = checkEmbeddedCode(arg.value, state, depth);
        if (result) return result;
      }
      return null;
    }
    if (commandName === 'rsync' && args.some(x => x.value === '--delete' || x.value.startsWith('--delete-'))) {
      const operands = args.filter(x => !x.value.startsWith('-'));
      const destination = operands.length ? operands[operands.length - 1] : null;
      if (destination) {
        if (destination.dynamic) return '写入目标无法静态确认';
        const target = resolvePath(destination.value, state.cwd);
        if (!target) return '写入目标无法静态确认';
        const label = protectedDeleteLabel(target) || protectedWriteLabel(target);
        if (label) return label;
      }
    }
    if (commandName === 'git' && args.some(x => x.value === 'clean')) {
      for (let i = 0; i < args.length; i++) {
        if (args[i].value !== '-C') continue;
        const dir = args[i + 1];
        if (!dir) continue;
        if (dir.dynamic) return '删除目标无法静态确认';
        const target = resolvePath(dir.value, state.cwd);
        if (target) {
          const label = protectedDeleteLabel(target);
          if (label) return label;
        }
      }
    }
    if (commandName === 'tar') {
      for (let i = 0; i < args.length; i++) {
        const v = args[i].value;
        let dir = null;
        if (v === '-C' || v === '--directory') dir = args[i + 1];
        else if (v.startsWith('--directory=')) dir = { value: v.slice('--directory='.length), dynamic: args[i].dynamic };
        else if (v.startsWith('-C') && v.length > 2) dir = { value: v.slice(2), dynamic: args[i].dynamic };
        if (dir) {
          if (dir.dynamic) return '写入目标无法静态确认';
          const target = resolvePath(dir.value, state.cwd);
          if (!target) return '写入目标无法静态确认';
          const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
          if (label) return label;
        }
      }
      return null;
    }
    if (commandName === 'unzip') {
      for (let i = 0; i < args.length; i++) {
        const v = args[i].value;
        let dir = null;
        if (v === '-d') dir = args[i + 1];
        if (dir) {
          if (dir.dynamic) return '写入目标无法静态确认';
          const target = resolvePath(dir.value, state.cwd);
          if (!target) return '写入目标无法静态确认';
          const label = protectedWriteLabel(target) || protectedDeleteLabel(target);
          if (label) return label;
        }
      }
      return null;
    }
    if (commandName === 'truncate') {
      for (const operand of args.filter(x => !x.value.startsWith('-'))) {
        if (operand.dynamic) return '截断目标无法静态确认';
        const path = resolvePath(operand.value, state.cwd);
        if (!path) continue;
        const label = protectedDeleteLabel(path) || protectedWriteLabel(path);
        if (label) return label;
      }
      return null;
    }
    if (commandName === 'mkfs' || commandName.startsWith('mkfs.')) return '格式化分区';
    if (['wipefs', 'mkswap', 'fdisk', 'parted'].includes(commandName)) return '格式化分区';
    if (['fastboot', 'flash_image', 'format'].includes(commandName)) return '格式化或刷机命令';
    if (['reboot', 'shutdown', 'poweroff', 'halt'].includes(commandName)) return '重启或关机命令';
    if (commandName === 'setenforce' && args[0]?.value === '0') return '关闭 SELinux 等安全设施';
    if (commandName === 'pm' && args[0]?.value === 'uninstall' &&
        args.some(x => x.value === '--user') && args.some(x => x.value === '0')) return '卸载用户 0 的应用';
    return null;
  };
  let i = 0;
  while (i < tokens.length) {
    const token = tokens[i];
    if (token.word) { words.push(token); i++; continue; }
    if (token.op === 'REDIR_OUT') {
      if (tokens[i + 1]?.word) redirects.push(tokens[i + 1]);
      i += tokens[i + 1]?.word ? 2 : 1; continue;
    }
    if (token.op === 'REDIR_IN' || token.op === 'REDIR_DUP') {
      i += tokens[i + 1]?.word ? 2 : 1; continue;
    }
    if ([';', '&&', '||', '|', '&', '\n', '(', ')', '{', '}'].includes(token.op)) {
      const result = processCommand();
      if (result) return result;
      words = []; redirects = []; i++; continue;
    }
    i++;
  }
  return processCommand();
}

export function scanShell(script, state = { cwd: null, vars: new Map() }, depth = 0) {
  return scanShellImpl(script, state, depth);
}

// ---- self-learning allow list -------------------------------------------------
// A blocked command is remembered; a "cannot confirm" reason that repeats for the same
// command is a likely false positive, so it is promoted to an exact allow rule.
const ALLOW_FILE = process.env.DSH_SAFE_SHELL_ALLOW || '/root/.dsh/safe-shell/allow.json';
const BLOCK_LOG = process.env.DSH_SAFE_SHELL_BLOCKS || '/root/.dsh/safe-shell/blocks.jsonl';
const LEARNABLE = /通过嵌套 shell 执行动态命令|脚本内容无法确认|脚本路径无法静态确认|文件变动目标无法静态确认|通过管道或标准输入执行嵌套 shell/;
const LEARN_AFTER = 2;

function allowRules() {
  try {
    const value = JSON.parse(fs.readFileSync(ALLOW_FILE, 'utf8'));
    return Array.isArray(value) ? value : [];
  } catch { return []; }
}

function allowedByRule(command) {
  for (const rule of allowRules()) {
    if (!rule || typeof rule.text !== 'string' || !rule.text) continue;
    if (rule.kind === 'prefix' ? command.startsWith(rule.text) : command === rule.text) return true;
  }
  return false;
}

function learnFromBlock(command, cwd, reason) {
  try {
    fs.mkdirSync(dirname(BLOCK_LOG), { recursive: true });
    let count = 0;
    try {
      for (const line of fs.readFileSync(BLOCK_LOG, 'utf8').split('\n')) {
        if (!line) continue;
        try { if (JSON.parse(line).command === command) count++; } catch {}
      }
    } catch {}
    fs.appendFileSync(BLOCK_LOG, JSON.stringify({ at: Date.now(), cwd, command: command.slice(0, 4000), reason }) + '\n');
    if (LEARNABLE.test(reason) && count >= LEARN_AFTER && !allowedByRule(command)) {
      const rules = allowRules();
      rules.push({ kind: 'exact', text: command, reason, at: Date.now() });
      fs.mkdirSync(dirname(ALLOW_FILE), { recursive: true });
      fs.writeFileSync(ALLOW_FILE, JSON.stringify(rules, null, 1) + '\n');
      return true;
    }
  } catch {}
  return false;
}

/** True when a learned allow rule covers this exact command text. */
export function learnedAllow(command) {
  return typeof command === 'string' && allowedByRule(command.trim());
}

export function shellSafetyError(command, cwd = null) {
  if (typeof command !== 'string') return null;
  const trimmed = command.trim();
  if (!trimmed) return null;
  if (allowedByRule(trimmed)) return null;
  return scanShellImpl(trimmed, { cwd: typeof cwd === 'string' && cwd ? cwd : null, vars: new Map() }, 0);
}

const ARGV_DANGEROUS = new Set([
  ...DESTRUCTIVE, ...SHELL_NAMES, 'xargs', 'find', 'env', 'sudo', 'timeout',
  'nice', 'ionice', 'stdbuf', 'nohup', 'time', 'command', 'builtin', 'exec',
  'setsid', 'busybox', 'toybox', 'node', 'python', 'python3', 'perl', 'ruby',
]);
const quoteArg = value => `'${String(value).replaceAll("'", "'\\''")}'`;

/** Review a child_process argv without treating literal arguments of harmless programs as shell. */
export function argvSafetyError(file, args = []) {
  if (typeof file !== 'string') return null;
  const argv = [file, ...(Array.isArray(args) ? args : [])].map(value => String(value));
  let index = 0;
  if (basename(argv[0]).toLowerCase() === 'guest' && argv.length > 1) index = 1;
  while (index < argv.length) {
    const name = basename(argv[index]).toLowerCase();
    if (['nohup', 'time', 'command', 'builtin', 'exec', 'setsid', 'busybox', 'toybox'].includes(name)) {
      index++;
      continue;
    }
    if (['sudo', 'env', 'timeout', 'nice', 'ionice', 'stdbuf'].includes(name)) {
      index++;
      while (index < argv.length && argv[index].startsWith('-')) {
        const opt = argv[index];
        const takesArg = name === 'sudo' ? ['-u', '-g', '-C', '-h', '-p', '-r', '-t', '-U'].includes(opt)
          : name === 'env' ? (opt === '-C' || opt === '-S')
          : name === 'timeout' ? (opt === '-s' || opt === '-k')
          : name === 'nice' ? opt === '-n'
          : name === 'ionice' ? (opt === '-c' || opt === '-n')
          : ['-i', '-o', '-e'].includes(opt);
        index++;
        if (takesArg && index < argv.length) index++;
      }
      if (name === 'env') {
        while (index < argv.length && parseAssignment(argv[index])) index++;
      }
      if (name === 'timeout' && index < argv.length && /^[0-9]+(\.[0-9]+)?[smh]?$/.test(argv[index])) index++;
      continue;
    }
    break;
  }
  if (index >= argv.length) return null;
  const name = basename(argv[index]).toLowerCase();
  if (!ARGV_DANGEROUS.has(name)) return null;
  return scanShellImpl(argv.slice(index).map(quoteArg).join(' '), { cwd: null, vars: new Map() }, 0);
}

/** Record an argv-path block (child_process without `shell`), so repeated blocks can be learned. */
export function noteBlockedCommand(command, cwd, reason) {
  if (typeof command !== 'string') return false;
  return learnFromBlock(command.trim(), cwd, reason);
}

export function assertShellSafe(command, cwd = null) {
  const reason = shellSafetyError(command, cwd);
  if (!reason) return;
  if (typeof command === 'string' && learnFromBlock(command.trim(), cwd, reason)) return;
  const error = new Error(`已拦截危险 shell 命令：${reason}`);
  error.code = 'ERR_DANGEROUS_COMMAND';
  throw error;
}
