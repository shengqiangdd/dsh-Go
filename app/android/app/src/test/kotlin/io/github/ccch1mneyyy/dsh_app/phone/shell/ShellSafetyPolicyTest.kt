package io.github.ccch1mneyyy.dsh_app.phone.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShellSafetyPolicyTest {
    @Test fun blocksRootAndSystemDeletion() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /system"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /data/data/com.example"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /data"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /sdcard"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /storage/emulated/0"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /sdcard/Download"))
    }

    @Test fun blocksDeletionThroughStorageAliases() {
        // Android resolves these to the same user storage as /sdcard.
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /storage/emulated/0/DCIM"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /storage/self/primary/DCIM"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /mnt/sdcard/DCIM"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rm -rf /data/media/0/DCIM"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("find /storage/emulated/0/DCIM -delete"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("rsync -a --delete /tmp/empty/ /sdcard/"))
    }

    @Test fun blocksInterpreterAndEditorWritesToStorage() {
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("awk 'BEGIN{system(\"rm -rf /sdcard\")}'"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("php -r 'system(\"rm -rf /sdcard\");'"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("lua -e 'os.execute(\"rm -rf /sdcard\")'"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("python3 -c \"import subprocess; subprocess.run(['rm', '-rf', '/'])\""))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("sed -i 's/a/b/' /sdcard/Download/../DCIM"))
        assertNull(ShellSafetyPolicy.check("awk '{print}' /etc/hosts"))
        assertNull(ShellSafetyPolicy.check("sed -n 1p /sdcard/Download/a.txt"))
        assertNull(ShellSafetyPolicy.check("rsync -a /tmp/empty/ /sdcard/"))
    }

    @Test fun blocksShellEscapesThroughCdVariablesAndNestedShells() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("cd / && rm -rf *"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("cd / && rm -rf ."))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("T=/; rm -rf \$T"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("sh -c 'rm -rf /'"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("su -c \"rm -rf /system\""))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("eval 'rm -rf /data'"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("echo \$(rm -rf /)"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("cd /sdcard && rm -rf *"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("f(){ rm -rf /sdcard; }; f"))
    }

    @Test fun blocksFindXargsAndDynamicTargets() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("find / -delete"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("find /system -exec rm -rf {} +"))
        assertEquals("通过 xargs 执行破坏命令", ShellSafetyPolicy.check("printf x | xargs rm -rf"))
        assertEquals("删除目标无法静态确认", ShellSafetyPolicy.check("rm -rf \${T:-/}"))
    }

    @Test fun blocksBlockDeviceAndFormattingCommands() {
        assertEquals("直接写块设备", ShellSafetyPolicy.check("dd if=/sdcard/a.img of=/dev/block/by-name/boot"))
        assertEquals("直接写块设备", ShellSafetyPolicy.check("echo x > /dev/block/sda"))
        assertEquals("格式化分区", ShellSafetyPolicy.check("mkfs.ext4 /dev/block/x"))
        assertEquals("关闭 SELinux 等安全设施", ShellSafetyPolicy.check("setenforce 0"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("echo x > /data/data/com.example/config"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("cp ./x /system/bin/x"))
    }

    @Test fun blocksPrefixWrapperAndWriteTargetEscapes() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("env -S 'rm -rf /'"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("env -u PATH rm -rf /"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("exec -a x rm -rf /"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("command -p rm -rf /"))
        assertEquals("通过 xargs 执行破坏命令", ShellSafetyPolicy.check("printf / | xargs env rm -rf"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("find / -exec sudo rm -rf {} +"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("cp -t /system /tmp/x"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("dd if=/dev/zero of=/system/x"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("echo x | tee /system/x"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("sed -i 's/a/b/' /system/build.prop"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("perl -pi -e 's/a/b/' /system/build.prop"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("tar -xf a.tar -C /system"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("unzip a.zip -d /system"))
        assertEquals("写入受保护目录", ShellSafetyPolicy.check("install -m 644 x /system/x"))
        assertEquals("删除目标无法静态确认", ShellSafetyPolicy.check("rm -rf /{etc,data}"))
        assertEquals("通过管道或标准输入执行嵌套 shell", ShellSafetyPolicy.check("printf 'rm -rf /' | sh"))
        assertEquals("通过管道或标准输入执行嵌套 shell", ShellSafetyPolicy.check("cat script.sh | sh"))
        assertEquals("通过管道或标准输入执行嵌套 shell", ShellSafetyPolicy.check("echo cm0gLXJmIC8= | base64 -d | sh"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("node -e \"require('child_process').execSync('rm -rf /')\""))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("python3 -c \"import os; os.system('rm -rf /')\""))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("find / -exec env -S 'rm -rf {}' +"))
        assertEquals("通过 xargs 执行破坏命令", ShellSafetyPolicy.check("printf / | xargs env -S 'rm -rf'"))
    }

    @Test fun allowsControlledWorkspaceCleanup() {
        assertNull(ShellSafetyPolicy.check("echo hello"))
        assertNull(ShellSafetyPolicy.check("rm -rf /workspace/app/build"))
        assertNull(ShellSafetyPolicy.check("rm -rf ./build"))
        assertNull(ShellSafetyPolicy.check("rm -rf /data/local/tmp/eta-test"))
        assertNull(ShellSafetyPolicy.check("find ./build -name '*.o' -delete"))
    }

    @Test fun protocolReportsDangerousCommandBeforeLaunch() {
        assertEquals("dangerousCommand", ShellProtocol.commandError("rm -rf /"))
        assertEquals("dangerousCommand", ShellProtocol.commandError("cd / && rm -rf *"))
        assertEquals("invalidCommand", ShellProtocol.commandError(""))
    }
    @Test fun blocksDestructiveCommandsInControlFlow() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("if true; then rm -rf /; fi"))
        assertEquals("删除目标无法静态确认", ShellSafetyPolicy.check("for f in *; do rm -rf \"\$f\"; done"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("while true; do rm -rf /; done"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("then rm -rf /"))
        assertNull(ShellSafetyPolicy.check("while true; do :; done"))
        assertNull(ShellSafetyPolicy.check("if true; then echo ok; fi"))
    }


    @Test fun keepsQuotedAndEscapedDollarsLiteral() {
        assertNull(ShellSafetyPolicy.check("echo '\$HOME'"))
        assertNull(ShellSafetyPolicy.check("echo \\\$HOME"))
        assertNull(ShellSafetyPolicy.check("echo '`x`'"))
        assertEquals("删除目标无法静态确认", ShellSafetyPolicy.check("rm -rf \"\$T\""))
    }

    @Test fun reviewsScriptFilesHandedToInterpreters() {
        val dir = java.nio.file.Files.createTempDirectory("shell-script-review").toFile()
        val wipe = java.io.File(dir, "wipe.sh").apply { writeText("rm -rf /sdcard\n") }
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("sh " + wipe.absolutePath))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("bash -x " + wipe.absolutePath))
        val safe = java.io.File(dir, "ok.sh").apply { writeText("echo hello\n") }
        assertNull(ShellSafetyPolicy.check("sh " + safe.absolutePath))
        val missing = java.io.File(dir, "missing.sh")
        assertEquals("脚本内容无法确认：" + missing.absolutePath, ShellSafetyPolicy.check("sh " + missing.absolutePath))
        val py = java.io.File(dir, "wipe.py").apply { writeText("import shutil\nshutil.rmtree('/sdcard/Download')\n") }
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("python3 " + py.absolutePath))
        val (reason, scripts) = ShellSafetyPolicy.review("sh " + wipe.absolutePath)
        assertEquals("删除内部存储根目录", reason)
        assertEquals(wipe.absolutePath, scripts.single().first)
        assertTrue(scripts.single().second!!.contains("rm -rf /sdcard"))
    }


    @Test fun riskMarksCommandsThatChangeFilesOrSystemState() {
        assertNotNull(ShellSafetyPolicy.risk("rm -rf /data/local/tmp/eta-test"))
        assertNotNull(ShellSafetyPolicy.risk("rm -rf /data/local/tmp/zzz2-nonexistent-check"))
        assertNotNull(ShellSafetyPolicy.risk("echo hi > /data/local/tmp/eta-test.txt"))
        assertNotNull(ShellSafetyPolicy.risk("pm install /data/local/tmp/a.apk"))
        assertNotNull(ShellSafetyPolicy.risk("sh -c 'rm -rf /data/local/tmp/eta-test'"))
        assertNull(ShellSafetyPolicy.risk("id"))
        assertNull(ShellSafetyPolicy.risk("ls /sdcard"))
        assertNull(ShellSafetyPolicy.risk("echo hi"))
    }


    @Test fun reviewsScriptsRunThroughSourceOrDirectly() {
        val dir = java.nio.file.Files.createTempDirectory("shell-script-direct").toFile()
        val wipe = java.io.File(dir, "wipe.sh").apply { writeText("#!/bin/sh\nrm -rf /sdcard\n") }
        wipe.setExecutable(true)
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("source " + wipe.absolutePath))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check(". " + wipe.absolutePath))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check(wipe.absolutePath))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("cd " + dir.absolutePath + " && ./wipe.sh"))
        val plain = java.io.File(dir, "plain.sh").apply { writeText("echo hi\n") }
        assertNull(ShellSafetyPolicy.check(plain.absolutePath))
        val ok = java.io.File(dir, "ok.sh").apply { writeText("#!/bin/sh\necho ok\n") }
        assertNull(ShellSafetyPolicy.check(ok.absolutePath))
        val (reason, scripts) = ShellSafetyPolicy.review(wipe.absolutePath)
        assertEquals("删除内部存储根目录", reason)
        assertEquals(wipe.absolutePath, scripts.single().first)
    }


    @Test fun blocksProcessSubstitutionAndScriptFiles() {
        assertEquals("脚本路径无法静态确认", ShellSafetyPolicy.check("source <(echo 'rm -rf /sdcard')"))
        val dir = java.nio.file.Files.createTempDirectory("dsh-safe-shell").toFile()
        val evil = java.io.File(dir, "evil.sh").apply { writeText("rm -rf /sdcard\n") }
        val ok = java.io.File(dir, "ok.sh").apply { writeText("#!/bin/sh\necho hi\n") }
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("sh ${evil.path}"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("source ${evil.path}"))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check(evil.path))
        assertNull(ShellSafetyPolicy.check("sh ${ok.path}"))
        dir.deleteRecursively()
    }

    @Test fun blocksRmLongOptionsInsideInterpreterCode() {
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("python3 -c \"import os; os.system('rm --recursive --force /sdcard')\""))
        assertEquals("删除内部存储根目录", ShellSafetyPolicy.check("python3 -c \"import os; os.system('rm -r -f /sdcard')\""))
    }

    @Test fun resolvesSymlinksBeforeJudgingProtectedPaths() {
        val dir = java.nio.file.Files.createTempDirectory("dsh-safe-link").toFile()
        val link = java.io.File(dir, "etc-link")
        java.nio.file.Files.createSymbolicLink(link.toPath(), java.nio.file.Paths.get("/etc"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf " + link.path))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf " + link.path + "/passwd"))
        assertNull(ShellSafetyPolicy.check("rm -rf " + dir.path + "/missing"))
        dir.deleteRecursively()
    }

    @Test fun protectsEngineAndCredentialDirectories() {
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /root/.dsh"))
        assertEquals("删除受保护目录", ShellSafetyPolicy.check("rm -rf /opt/dsh-go"))
        assertNull(ShellSafetyPolicy.check("rm -rf /root/workspace/build"))
    }

    @Test fun scriptFilesMayUseVariablePaths() {
        val dir = java.nio.file.Files.createTempDirectory("dsh-safe-script").toFile()
        val script = java.io.File(dir, "build.sh")
        script.writeText(listOf("#!/bin/sh", "ROOT=\$(cd \"\$(dirname \"\$0\")\" && pwd)", "source \"\$ROOT/env.sh\"", "rm -rf \"\$ROOT/out\"").joinToString("\n"))
        assertNull(ShellSafetyPolicy.check("bash " + script.path))
        assertNotNull(ShellSafetyPolicy.check("bash \"\$UNKNOWN\""))
        dir.deleteRecursively()
    }
}
