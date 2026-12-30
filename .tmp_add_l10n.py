from pathlib import Path

root = Path("/workspace/dsh-Go/app/lib/l10n/gen")

base_anchor = """  /// No description provided for @phoneTawcUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'当前安装包不含 tawcroot，或系统低于 Android 10'**
  String get phoneTawcUnavailable;"""

base_add = """

  /// No description provided for @phoneRootEngine.
  ///
  /// In zh, this message translates to:
  /// **'以 root 运行引擎'**
  String get phoneRootEngine;

  /// No description provided for @phoneRootHint.
  ///
  /// In zh, this message translates to:
  /// **'下次启动生效：引擎经 su 启动，容器内是真实 uid 0，可读写系统目录。需设备已 root；首次开启会请求管理器授权。'**
  String get phoneRootHint;

  /// No description provided for @phoneRootUnavailable.
  ///
  /// In zh, this message translates to:
  /// **'未检测到可用的 su（设备未 root 或管理器不可用）'**
  String get phoneRootUnavailable;

  /// No description provided for @phoneRootPermissionLost.
  ///
  /// In zh, this message translates to:
  /// **'root 授权已失效，下次启动会退回应用身份；关掉再打开可重新授权。'**
  String get phoneRootPermissionLost;

  /// No description provided for @phoneRootSafeHint.
  ///
  /// In zh, this message translates to:
  /// **'安全模式始终以应用身份启动；恢复正常模式后应用此选项。'**
  String get phoneRootSafeHint;

  /// No description provided for @phoneRootChangeFailed.
  ///
  /// In zh, this message translates to:
  /// **'未能开启 root（授权被拒绝或超时）。'**
  String get phoneRootChangeFailed;"""

zh_anchor = "  String get phoneTawcUnavailable => '当前安装包不含 tawcroot，或系统低于 Android 10';"
zh_add = """

  @override
  String get phoneRootEngine => '以 root 运行引擎';

  @override
  String get phoneRootHint =>
      '下次启动生效：引擎经 su 启动，容器内是真实 uid 0，可读写系统目录。需设备已 root；首次开启会请求管理器授权。';

  @override
  String get phoneRootUnavailable => '未检测到可用的 su（设备未 root 或管理器不可用）';

  @override
  String get phoneRootPermissionLost => 'root 授权已失效，下次启动会退回应用身份；关掉再打开可重新授权。';

  @override
  String get phoneRootSafeHint => '安全模式始终以应用身份启动；恢复正常模式后应用此选项。';

  @override
  String get phoneRootChangeFailed => '未能开启 root（授权被拒绝或超时）。';"""

en_anchor = "  String get phoneTawcUnavailable => 'tawcroot isn’t included in this build, or Android is below 10';"
en_add = """

  @override
  String get phoneRootEngine => 'Run engine as root';

  @override
  String get phoneRootHint =>
      'Applies on next start: the engine launches through su and the container runs as real uid 0 with system-wide access. Requires a rooted device; the first enable asks the manager for permission.';

  @override
  String get phoneRootUnavailable =>
      'No usable su found (the device isn’t rooted, or the manager is unavailable)';

  @override
  String get phoneRootPermissionLost =>
      'The root grant is gone; the next start uses the app identity. Turn the switch off and on to ask again.';

  @override
  String get phoneRootSafeHint =>
      'Safe mode always starts with the app identity. This choice applies in normal mode.';

  @override
  String get phoneRootChangeFailed => 'Could not enable root (permission denied or timed out).';"""

for name, anchor, add in [
    ("app_localizations.dart", base_anchor, base_add),
    ("app_localizations_zh.dart", zh_anchor, zh_add),
    ("app_localizations_en.dart", en_anchor, en_add),
]:
    path = root / name
    text = path.read_text(encoding="utf-8")
    count = text.count(anchor)
    if count != 1:
        raise SystemExit(f"{name}: anchor count {count}")
    path.write_text(text.replace(anchor, anchor + add, 1), encoding="utf-8")
    print(f"{name}: inserted")
