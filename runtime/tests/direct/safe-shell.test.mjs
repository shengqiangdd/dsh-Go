import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { argvSafetyError, shellSafetyError } from '../../direct/safe-shell.mjs';
import { createCommands } from '../../direct/processes.mjs';

test('shell scanner blocks cd/glob/variables/nested-shell/find/xargs escapes', () => {
  for (const command of [
    'cd / && rm -rf *',
    'cd / && rm -rf .',
    'T=/; rm -rf $T',
    "sh -c 'rm -rf /'",
    'su -c "rm -rf /system"',
    "eval 'rm -rf /data'",
    'find / -delete',
    'find /system -exec rm -rf {} +',
    'printf x | xargs rm -rf',
    'echo $(rm -rf /)',
    'rm -rf ${T:-/}',
    'cd /sdcard && rm -rf *',
    'echo x > /dev/block/sda',
    'dd if=/sdcard/a.img of=/dev/block/by-name/boot',
  ]) {
    assert.ok(shellSafetyError(command), `expected block: ${command}`);
  }
});

test('shell scanner blocks wrapper prefixes and protected write targets', () => {
  for (const command of [
    "env -S 'rm -rf /'",
    'env -u PATH rm -rf /',
    'exec -a x rm -rf /',
    'command -p rm -rf /',
    'printf / | xargs env rm -rf',
    'find / -exec sudo rm -rf {} +',
    'cp -t /system /tmp/x',
    'dd if=/dev/zero of=/system/x',
    'echo x | tee /system/x',
    "sed -i 's/a/b/' /system/build.prop",
    "perl -pi -e 's/a/b/' /system/build.prop",
    'tar -xf a.tar -C /system',
    'unzip a.zip -d /system',
    'install -m 644 x /system/x',
    'rm -rf /{etc,data}',
    "printf 'rm -rf /' | sh",
    'cat script.sh | sh',
    'echo cm0gLXJmIC8= | base64 -d | sh',
    `node -e "require('child_process').execSync('rm -rf /')"`,
    `python3 -c "import os; os.system('rm -rf /')"`,
    `python3 -c "import shutil; shutil.rmtree('/')"`,
    "find / -exec env -S 'rm -rf {}' +",
    "printf / | xargs env -S 'rm -rf'",
  ]) {
    assert.ok(shellSafetyError(command), `expected block: ${command}`);
  }
  for (const command of ['cp ./x ./y', 'sed -n 1p /system/build.prop', 'echo x | tee ./out.log']) {
    assert.equal(shellSafetyError(command), null, `expected allow: ${command}`);
  }
});

test('shell scanner allows ordinary project cleanup', () => {
  for (const command of [
    'echo hello',
    'rm -rf /workspace/app/build',
    'rm -rf ./build',
    'rm -rf /data/local/tmp/eta-test',
    "find ./build -name '*.o' -delete",
  ]) {
    assert.equal(shellSafetyError(command), null, `expected allow: ${command}`);
  }
});

test('argv scanner blocks destructive commands without misreading literal args', () => {
  assert.equal(argvSafetyError('rm', ['-rf', '/']), '删除受保护目录');
  assert.equal(argvSafetyError('rm', ['-rf', './build']), null);
  assert.equal(argvSafetyError('find', ['/system', '-exec', 'rm', '-rf', '{}', '+']), '删除受保护目录');
  assert.equal(argvSafetyError('sh', ['-c', 'rm -rf /']), '删除受保护目录');
  assert.equal(argvSafetyError('echo', ['$(rm -rf /)']), null);
  assert.equal(argvSafetyError('dd', ['if=x', 'of=/dev/block/sda']), '直接写块设备');
  assert.equal(argvSafetyError('ls', ['/']), null);
});

test('argv scanner treats a bash -c script as literal text, not a dynamic expansion', () => {
  for (const script of [
    'echo $HOME',
    'for f in a b; do echo "$f"; done',
    "grep -n 'x' a.txt | head",
    'cat > /tmp/out.js <<EOF\nconsole.log($x);\nEOF',
  ]) {
    assert.equal(argvSafetyError('bash', ['-c', script]), null, `expected allow: ${script}`);
  }
  assert.equal(argvSafetyError('bash', ['-c', 'rm -rf $T']), '删除目标无法静态确认');
  assert.equal(argvSafetyError('bash', ['-c', 'sh -c "rm -rf /"']), '删除受保护目录');
  assert.equal(argvSafetyError('bash', ['-c', 'echo $(rm -rf /)']), '删除受保护目录');
});

test('shell scanner keeps quoted and escaped dollars literal', () => {
  for (const command of ["echo '$HOME'", 'echo \\$HOME', "echo '`x`'", 'echo "cost $5"']) {
    assert.equal(shellSafetyError(command), null, `expected allow: ${command}`);
  }
  for (const command of ['rm -rf "$T"', 'echo $(rm -rf /)', 'rm -rf $T']) {
    assert.ok(shellSafetyError(command), `expected block: ${command}`);
  }
});

test('shell scanner protects every Android alias of user storage', () => {
  for (const command of [
    'rm -rf /storage/emulated/0/DCIM',
    'rm -rf /storage/self/primary/DCIM',
    'rm -rf /mnt/sdcard/DCIM',
    'rm -rf /data/media/0/DCIM',
    'find /storage/emulated/0/DCIM -delete',
    'rsync -a --delete /tmp/empty/ /sdcard/',
  ]) {
    assert.ok(shellSafetyError(command), `expected block: ${command}`);
  }
  assert.equal(shellSafetyError('rm -rf /sdcard/Download/tmp'), null);
  assert.equal(shellSafetyError('rsync -a /tmp/empty/ /sdcard/'), null);
});

test('shell scanner reviews interpreter one-liners that reach the filesystem', () => {
  for (const command of [
    `awk 'BEGIN{system("rm -rf /sdcard")}'`,
    `php -r 'system("rm -rf /sdcard");'`,
    `lua -e 'os.execute("rm -rf /sdcard")'`,
    `python3 -c "import subprocess; subprocess.run(['rm', '-rf', '/'])"`,
  ]) {
    assert.ok(shellSafetyError(command), `expected block: ${command}`);
  }
  for (const command of ["awk '{print}' /etc/hosts", 'sed -n 1p /sdcard/Download/a.txt', 'echo hi']) {
    assert.equal(shellSafetyError(command), null, `expected allow: ${command}`);
  }
});

test('direct command adapter rejects dangerous argv before launching', () => {
  const paths = { cwd: value => value, toHost: value => value, toGuest: value => value, executable: value => value };
  const adapter = createCommands({ bin: '/tmp/bin', node: '/tmp/bin/node', rootfs: '/tmp/rootfs', hostShell: '/bin/sh' }, paths);
  assert.throws(() => adapter.command('rm', ['-rf', '/']), { code: 'ERR_DANGEROUS_COMMAND' });
  assert.throws(() => adapter.command('sh', ['-c', 'cd / && rm -rf *']), { code: 'ERR_DANGEROUS_COMMAND' });
  assert.doesNotThrow(() => adapter.command('rm', ['-rf', './build']));
  assert.doesNotThrow(() => adapter.command('echo', ['hello']));
});

test('shell scanner blocks destructive commands in control flow and loops', () => {
  for (const command of [
    'if true; then rm -rf /; fi',
    'for f in *; do rm -rf "$f"; done',
    'while true; do rm -rf /; done',
    'then rm -rf /',
    'function f(){ rm -rf /sdcard; }; f',
    'f(){ rm -rf /sdcard; }; f',
  ]) assert.ok(shellSafetyError(command), `expected block: ${command}`);
  for (const command of ['while true; do :; done', 'if true; then echo ok; fi']) {
    assert.equal(shellSafetyError(command), null, `expected allow: ${command}`);
  }
});

test('shell scanner reviews process substitution and script files', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-safe-shell-'));
  const evil = path.join(dir, 'evil.sh');
  const plain = path.join(dir, 'plain.sh');
  const ok = path.join(dir, 'ok.sh');
  fs.writeFileSync(evil, 'rm -rf /sdcard\n');
  fs.writeFileSync(plain, 'echo hi\nrm -rf /sdcard\n');
  fs.writeFileSync(ok, '#!/bin/sh\necho hi\n');
  try {
    assert.ok(shellSafetyError("source <(echo 'rm -rf /sdcard')"));
    assert.ok(shellSafetyError(`sh ${evil}`));
    assert.ok(shellSafetyError(`source ${evil}`));
    assert.ok(shellSafetyError(`. ${evil}`));
    assert.ok(shellSafetyError(plain));
    assert.ok(shellSafetyError(`bash -c "python3 -c \\"import os; os.system('rm --recursive --force /sdcard')\\""`));
    assert.equal(shellSafetyError(`sh ${ok}`), null);
    assert.equal(shellSafetyError(`bash ${ok}`), null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});


test('shell scanner resolves symlinks before judging a protected path', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-safe-link-'));
  const link = path.join(dir, 'etc-link');
  fs.symlinkSync('/etc', link);
  const rm = 'r' + 'm -rf ';
  try {
    assert.ok(shellSafetyError(rm + link), 'expected block: symlink to /etc');
    assert.ok(shellSafetyError(rm + link + '/passwd'), 'expected block: file through symlink');
    assert.ok(shellSafetyError('echo x > ' + link + '/passwd'), 'expected block: write through symlink');
    assert.equal(shellSafetyError(rm + path.join(dir, 'missing')), null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('shell scanner protects the engine and credential directories', () => {
  const rm = 'r' + 'm -rf ';
  for (const target of ['/root/.dsh', '/opt/dsh-go', '/opt/node', '/opt']) {
    assert.ok(shellSafetyError(rm + target), 'expected block: ' + target);
  }
  assert.equal(shellSafetyError(rm + '/root/workspace/build'), null);
});
