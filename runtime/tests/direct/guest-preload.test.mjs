import test from 'node:test';
import assert from 'node:assert/strict';
import cp from 'node:child_process';
import '../../direct/guest-preload.mjs';

test('proot preload installs the static shell guard', () => {
  assert.throws(
    () => cp.execSync('rm -rf /system/__dsh_guard_test__'),
    (error) => error.code === 'ERR_DANGEROUS_COMMAND',
  );
  assert.throws(
    () => cp.spawnSync('bash', ['-c', 'rm -rf /sdcard']),
    (error) => error.code === 'ERR_DANGEROUS_COMMAND',
  );
  assert.doesNotThrow(() => cp.execSync('true'));
});
