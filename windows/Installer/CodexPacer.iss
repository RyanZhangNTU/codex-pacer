#ifndef SourceDir
  #error SourceDir is required
#endif
#ifndef ArtifactDir
  #error ArtifactDir is required
#endif
#ifndef PacerVersion
  #error PacerVersion is required
#endif
#ifndef PacerFileVersion
  #error PacerFileVersion is required
#endif
#ifndef PacerScope
  #define PacerScope "default"
#endif
#ifndef PacerAppId
  #define PacerAppId "CodexPacer.Windows"
#endif
#ifndef PacerAppName
  #define PacerAppName "Codex Pacer"
#endif
#ifndef ArtifactName
  #define ArtifactName "CodexPacer-setup"
#endif
#ifndef PacerArchitecture
  #define PacerArchitecture "x64"
#endif
#ifndef PacerCompression
  #define PacerCompression "lzma2/ultra64"
#endif
; A patch installer (PacerPatch) carries only changed files in SourceDir; its
; icon and license still come from the complete payload.
#ifndef PacerAssetsDir
  #define PacerAssetsDir SourceDir
#endif
#ifdef PacerPatch
  #ifndef PacerPatchFile
    #error PacerPatchFile is required for a patch installer
  #endif
#endif

[Setup]
AppId={#PacerAppId}
AppName={#PacerAppName}
VersionInfoProductName={#PacerAppName}
VersionInfoDescription={#PacerAppName} Setup
AppVersion={#PacerVersion}
VersionInfoVersion={#PacerFileVersion}
AppPublisher=Codex Pacer contributors
AppPublisherURL=https://github.com/RyanZhangNTU/codex-pacer
DefaultDirName={localappdata}\Programs\{#PacerAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
#if PacerArchitecture == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#elif PacerArchitecture == "x64"
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#else
  #error PacerArchitecture must be x64 or arm64
#endif
MinVersion=10.0.19041
OutputDir={#ArtifactDir}
OutputBaseFilename={#ArtifactName}
SetupIconFile={#PacerAssetsDir}\Assets\Pacer.ico
UninstallDisplayIcon={app}\Assets\Pacer.ico
Compression={#PacerCompression}
SolidCompression=yes
; The 64-bit compressor keeps ultra64's dictionary out of 32-bit ISCC.
LZMAUseSeparateProcess=yes
CloseApplications=no
RestartApplications=no
RestartIfNeededByRun=no
SignedUninstaller=no
UninstallLogging=yes
WizardStyle=modern
DisableWelcomePage=no
LicenseFile={#PacerAssetsDir}\LICENSE.txt
; Chinese on a Chinese Windows UI, English otherwise; a selector only when
; neither matches.
ShowLanguageDialog=auto
LanguageDetectionMethod=uilanguage

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "chinesesimplified"; MessagesFile: "..\ThirdParty\InnoSetup\ChineseSimplified.isl"

[CustomMessages]
english.PacerPrepareFailed=This installation could not be prepared. Close this copy of Codex Pacer, check file access, and try again.
chinesesimplified.PacerPrepareFailed=无法准备此安装。请关闭正在运行的 Codex Pacer，检查文件访问权限，然后重试。
english.PacerRegistrationFailed=Pacer registration failed. Run this installer again to repair the installation.
chinesesimplified.PacerRegistrationFailed=Pacer 注册失败。请再次运行此安装程序以修复安装。
english.PacerCleanupClaude=Claude configuration could not be cleaned. The affected files are settings.json and pacer\installation.json in the Claude configuration folder: %CLAUDE_CONFIG_DIR%, otherwise %USERPROFILE%\.claude, and any Claude Home selected in Pacer settings.
chinesesimplified.PacerCleanupClaude=无法清理 Claude 配置。涉及 Claude 配置文件夹中的 settings.json 和 pacer\installation.json：%CLAUDE_CONFIG_DIR%，未设置时为 %USERPROFILE%\.claude，以及 Pacer 设置中选择的 Claude Home。
english.PacerCleanupClaudeManual=Manual cleanup: in settings.json, remove only Pacer command entries under hooks that launch pacer/hook.py. If statusLine.command launches that Pacer wrapper, restore previousStatusLine from pacer\installation.json (or remove statusLine when the saved value is null). Remove an env value only when it still equals the value recorded in addedEnvironment. Preserve all user and other application entries. Then remove pacer\installation.json.
chinesesimplified.PacerCleanupClaudeManual=手动清理：在 settings.json 中，只删除 hooks 下启动 pacer/hook.py 的 Pacer 命令条目。如果 statusLine.command 启动的是 Pacer 的包装程序，请用 pacer\installation.json 中的 previousStatusLine 恢复（保存的值为 null 时删除 statusLine）。只有当 env 中的值仍等于 addedEnvironment 记录的值时才删除它。保留所有用户和其他应用的条目，最后删除 pacer\installation.json。
english.PacerCleanupRegistrations=Some Windows registrations could not be cleaned. Retained items may include this installation's current-user Run/StartupApproved entry, Start menu or desktop shortcut, Software\CodexPacer\Installations marker, or notification activation registration. Remove only entries that still point to this installation; leave other entries unchanged.
chinesesimplified.PacerCleanupRegistrations=部分 Windows 注册项无法清理。保留的项目可能包括此安装的当前用户 Run/StartupApproved 启动项、开始菜单或桌面快捷方式、Software\CodexPacer\Installations 标记或通知激活注册。只删除仍指向此安装的条目，其他条目保持不变。
english.PacerCleanupRuntime=The shared Python runtime is under %LOCALAPPDATA%\CodexPacer\ClaudeRuntime. Keep versions still referenced by any hook, and preserve unknown or modified files.
chinesesimplified.PacerCleanupRuntime=共享的 Python 运行时位于 %LOCALAPPDATA%\CodexPacer\ClaudeRuntime。请保留仍被任何 hook 引用的版本，以及未知或已修改的文件。
english.PacerCleanupCodex=Codex progress reporting could not be removed. In the affected Codex profiles, remove only the pacer_progress MCP entry that launches Pacer's CodexProgressRuntime.
chinesesimplified.PacerCleanupCodex=未能移除 Codex 进度上报。请在受影响的 Codex 配置中，只移除启动 Pacer 的 CodexProgressRuntime 的 pacer_progress MCP 条目。
english.PacerCleanupDeepSeek=DeepSeek Harness progress reporting could not be removed. In cordis.patch.yml in the Harness data folder (%USERPROFILE%\.dsh, DSH_HOME or the folder chosen in Pacer), remove only the lines from "# BEGIN Codex Pacer DeepSeek progress" to "# END Codex Pacer DeepSeek progress", including both marker lines, then delete the pacer\deepseek-progress folder there.
chinesesimplified.PacerCleanupDeepSeek=未能移除 DeepSeek Harness 进度上报。请在 Harness 数据目录（%USERPROFILE%\.dsh、DSH_HOME 或在 Pacer 中选择的目录）的 cordis.patch.yml 中，只删除从“# BEGIN Codex Pacer DeepSeek progress”到“# END Codex Pacer DeepSeek progress”的几行（包括这两行标记），然后删除该目录下的 pacer\deepseek-progress 文件夹。
english.PacerCleanupLocalHarness=Could not remove Pacer’s progress tool from WorkBuddy. In WorkBuddy’s custom connectors, remove pacer_progress if its command points to this Pacer installation.
chinesesimplified.PacerCleanupLocalHarness=未能移除 WorkBuddy 里的 Pacer 进度工具。请在 WorkBuddy 的自定义连接器中检查 pacer_progress。如果它指向当前卸载的 Pacer，请移除该条目。
english.PacerCleanupKimi=Pacer could not clean up its Kimi Code configuration. Open the Kimi Code data folder. In config.toml, remove the [[hooks]] tables whose command runs this Pacer installation with --kimi-permission-hook. In mcp.json, remove its pacer_progress server. In AGENTS.md, remove the section from <!-- Codex Pacer progress --> through <!-- /Codex Pacer progress -->, including both marker lines.
chinesesimplified.PacerCleanupKimi=Pacer 未能清理 Kimi Code 配置。请打开 Kimi Code 的数据文件夹。在 config.toml 中，删除通过 --kimi-permission-hook 调用当前卸载的 Pacer 的 [[hooks]] 表。在 mcp.json 中，删除指向此 Pacer 的 pacer_progress 服务。在 AGENTS.md 中，删除从 <!-- Codex Pacer progress --> 到 <!-- /Codex Pacer progress --> 的整段内容，包括首尾两行标记。
english.PacerCleanupZCode=Pacer could not clean up its ZCode configuration. In cli/config.json, remove this installation's --zcode-hook entries and pacer_progress server. Check the prior hooks.enabled setting in pacer-zcode/installation.json. Review the marked Pacer rule in AGENTS.md.
chinesesimplified.PacerCleanupZCode=Pacer 未能清理 ZCode 配置。请打开 ZCode 数据文件夹，在 cli/config.json 中删除调用本次卸载的 Pacer 的 --zcode-hook 条目和 pacer_progress 服务。请在 pacer-zcode/installation.json 中查看 hooks.enabled 的原值，并检查 AGENTS.md 中带有 Pacer 标记的规则。
english.PacerCleanupMiniMax=Pacer could not clean up its MiniMax Code configuration. In mcp.json, remove pacer_progress if its command points to this copy of Pacer. After removing the last copy, delete the lines marked Codex Pacer progress in AGENTS.md.
chinesesimplified.PacerCleanupMiniMax=Pacer 未能清理 MiniMax Code 配置。如果 mcp.json 中的 pacer_progress 指向本次卸载的 Pacer，请删除该条目。卸载最后一份 Pacer 后，请删除 AGENTS.md 中标有 Codex Pacer progress 的那段文字。
english.PacerCleanupGrokBuild=Pacer could not clean up its Grok Build configuration. In the Grok Build data folder, remove the --grok-build-hook entries in hooks.json that run this copy of Pacer. In mcp.json, remove pacer_progress if its command points to the same executable.
chinesesimplified.PacerCleanupGrokBuild=Pacer 未能清理 Grok Build 配置。请打开 Grok Build 数据文件夹，在 hooks.json 中删除调用本次卸载的 Pacer 的 --grok-build-hook 条目。如果 mcp.json 中的 pacer_progress 服务指向同一可执行文件，也请删除该服务。
english.PacerCleanupContinue=Continuing removes the application but preserves anything that could not be cleaned. Retained Pacer hooks may call a deleted program and cause Claude Code errors until you remove those Pacer entries manually. Preferences and read state are retained.
chinesesimplified.PacerCleanupContinue=继续卸载会删除应用程序，但保留无法清理的内容。在你手动删除这些 Pacer 条目之前，保留的 Pacer hook 可能会调用已删除的程序，导致 Claude Code 报错。偏好设置和已读状态会保留。
english.PacerCleanupTitle=Pacer cleanup could not finish
chinesesimplified.PacerCleanupTitle=Pacer 清理未能完成
english.PacerRetry=Retry
chinesesimplified.PacerRetry=重试
english.PacerContinueUninstall=Continue uninstall
chinesesimplified.PacerContinueUninstall=继续卸载
english.PacerCancel=Cancel
chinesesimplified.PacerCancel=取消
english.PacerSilentUninstallStopped=Pacer cleanup failed. Silent uninstall was stopped before application file removal. See the uninstall log for manual cleanup instructions.
chinesesimplified.PacerSilentUninstallStopped=Pacer 清理失败。静默卸载已在删除应用文件前停止。手动清理说明见卸载日志。
english.PacerStartMenuShortcut=Add to the &Start menu
chinesesimplified.PacerStartMenuShortcut=添加到开始菜单(&S)
english.PacerPatchMismatch=This update package applies only to the Codex Pacer installation it was made for, and this one differs. Download the full installer from the GitHub release instead.
chinesesimplified.PacerPatchMismatch=此更新包只适用于它所对应的 Codex Pacer 安装，当前安装与之不符。请改为从 GitHub Release 下载完整安装包。
english.PacerPatchVerifyFailed=The updated files could not be verified. Run the full installer from the GitHub release to repair Codex Pacer.
chinesesimplified.PacerPatchVerifyFailed=更新后的文件未通过校验。请从 GitHub Release 下载完整安装包，运行它来修复 Codex Pacer。
english.PacerUninstallCancelled=Uninstall cancelled. Application files have not been removed.
chinesesimplified.PacerUninstallCancelled=卸载已取消，应用文件没有被删除。

[Dirs]
; Maintenance creates {app} before Setup does, so Setup would otherwise leave
; it behind, empty, after uninstalling.
Name: "{app}"; Flags: uninsalwaysuninstall

[Run]
; The finish page offers both shortcuts and launch, all checked. Maintenance
; owns the shortcuts, so uninstall removes them only while unchanged. A silent
; update skips them (registration refreshes the ones already owned) and
; relaunches through its own handoff; a silent new installation gets both.
Filename: "{app}\Maintenance\PacerMaintenance.exe"; Parameters: "shortcut {#PacerScope} ""{app}"" desktop"; Description: "{cm:CreateDesktopIcon}"; Flags: postinstall runhidden waituntilterminated; Check: OfferShortcuts
Filename: "{app}\Maintenance\PacerMaintenance.exe"; Parameters: "shortcut {#PacerScope} ""{app}"" start-menu"; Description: "{cm:PacerStartMenuShortcut}"; Flags: postinstall runhidden waituntilterminated; Check: OfferShortcuts
#if PacerScope == "default"
Filename: "{app}\CodexPacer.exe"; Description: "{cm:LaunchProgram,{#PacerAppName}}"; Flags: nowait postinstall skipifsilent
#else
Filename: "{app}\CodexPacer.exe"; Parameters: "--demo --reference-fixture --activation-qa {#PacerScope}"; Description: "{cm:LaunchProgram,{#PacerAppName}}"; Flags: nowait postinstall skipifsilent
#endif

[Files]
; First in the solid stream: repair uses a fresh, independent .NET host.
Source: "{#SourceDir}\Maintenance\PacerMaintenance.exe"; DestDir: "{app}\Maintenance"; Flags: ignoreversion
Source: "{#SourceDir}\build-info.json"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "Maintenance\PacerMaintenance.exe,build-info.json"; Flags: ignoreversion recursesubdirs createallsubdirs
#ifdef PacerPatch
Source: "{#PacerPatchFile}"; Flags: dontcopy
#endif

[Code]
var
  Bootstrap: String;
  MaintenanceExitCode: Integer;
  Upgrading: Boolean;

function InitializeSetup: Boolean;
begin
  Upgrading := RegKeyExists(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{#PacerAppId}_is1');
  Result := True;
end;

function OfferShortcuts: Boolean;
begin
  Result := not WizardSilent or not Upgrading;
end;

function Maintenance(const Host, Operation, Extra: String): Boolean;
var
  ExitCode: Integer;
  Arguments: String;
begin
  Arguments := Operation + ' {#PacerScope} ' + AddQuotes(ExpandConstant('{app}'));
  if Extra <> '' then Arguments := Arguments + ' ' + AddQuotes(Extra);
  Result := Exec(Host, Arguments, '', SW_HIDE, ewWaitUntilTerminated, ExitCode);
  MaintenanceExitCode := ExitCode;
  if not Result then MaintenanceExitCode := 24;
  if Result then Result := ExitCode = 0;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  ExtractTemporaryFile('PacerMaintenance.exe');
  ExtractTemporaryFile('build-info.json');
  Bootstrap := ExpandConstant('{tmp}\PacerMaintenance.exe');
#ifdef PacerPatch
  { Before any file changes: the installation must be exactly this patch's
    base, and every file the patch does not carry must already be current. }
  ExtractTemporaryFile('pacer-patch.json');
  if not Maintenance(Bootstrap, 'prepare-patch', ExpandConstant('{tmp}\pacer-patch.json')) then
    Result := CustomMessage('PacerPatchMismatch')
#else
  if not Maintenance(Bootstrap, 'prepare', ExpandConstant('{tmp}\build-info.json')) then
    Result := CustomMessage('PacerPrepareFailed')
#endif
  else
    Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then begin
    { Best effort: a file the old version listed that is still present is
      harmless, and a changed or unknown file is kept. }
    if not Maintenance(Bootstrap, 'remove-stale', ExpandConstant('{tmp}\pacer-stale.json')) then
      Log('Pacer stale file removal code ' + IntToStr(MaintenanceExitCode) + '.');
    if not Maintenance(Bootstrap, 'register', '') then
      RaiseException(CustomMessage('PacerRegistrationFailed'));
#ifdef PacerPatch
    if not Maintenance(Bootstrap, 'verify', '') then
      RaiseException(CustomMessage('PacerPatchVerifyFailed'));
#endif
  end;
end;

function CleanupInstructions(const Code: Integer): String;
var
  Flags: Integer;
begin
  Result := '';
  Flags := Code - 20;
  { 124 is Maintenance's watchdog, which says nothing about which cleanup failed. }
  if (Code = 124) or (Flags < 1) or (Flags > 511) then Flags := 511;
  if (Flags and 1) <> 0 then
    Result := CustomMessage('PacerCleanupClaude') + #13#10#13#10 + CustomMessage('PacerCleanupClaudeManual') + #13#10#13#10 + CustomMessage('PacerCleanupRuntime') + #13#10#13#10;
  if (Flags and 2) <> 0 then
    Result := Result + CustomMessage('PacerCleanupRegistrations') + #13#10#13#10;
  if (Flags and 4) <> 0 then
    Result := Result + CustomMessage('PacerCleanupCodex') + #13#10#13#10;
  if (Flags and 8) <> 0 then
    Result := Result + CustomMessage('PacerCleanupDeepSeek') + #13#10#13#10;
  if (Flags and 16) <> 0 then
    Result := Result + CustomMessage('PacerCleanupLocalHarness') + #13#10#13#10;
  if (Flags and 32) <> 0 then
    Result := Result + CustomMessage('PacerCleanupKimi') + #13#10#13#10;
  if (Flags and 64) <> 0 then
    Result := Result + CustomMessage('PacerCleanupZCode') + #13#10#13#10;
  if (Flags and 128) <> 0 then
    Result := Result + CustomMessage('PacerCleanupGrokBuild') + #13#10#13#10;
  if (Flags and 256) <> 0 then
    Result := Result + CustomMessage('PacerCleanupMiniMax') + #13#10#13#10;
  Result := Result + CustomMessage('PacerCleanupContinue');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Choice, Attempts: Integer;
  TestChoice, Instructions: String;
begin
  { After confirmation, before file removal. Exceptions are fatal at this step. }
  if CurUninstallStep = usUninstall then begin
    Attempts := 0;
    while not Maintenance(ExpandConstant('{app}\Maintenance\PacerMaintenance.exe'), 'uninstall', '') do begin
      Instructions := CleanupInstructions(MaintenanceExitCode);
      Log('Pacer cleanup failure code ' + IntToStr(MaintenanceExitCode) + '. ' + Instructions);
      TestChoice := '';
      { QA packages alone can simulate the interactive decision in CI. }
      if '{#PacerScope}' <> 'default' then
        TestChoice := ExpandConstant('{param:PACERQAUNINSTALL|}');
      if TestChoice = 'continue' then Choice := IDIGNORE
      else if (TestChoice = 'retry-once') and (Attempts = 0) then Choice := IDRETRY
      else if (TestChoice = 'cancel') or (TestChoice = 'retry-once') then Choice := IDABORT
      else if UninstallSilent then
        RaiseException(CustomMessage('PacerSilentUninstallStopped'))
      else
        Choice := TaskDialogMsgBox(CustomMessage('PacerCleanupTitle'), Instructions,
          mbError, MB_ABORTRETRYIGNORE, [CustomMessage('PacerRetry'), CustomMessage('PacerContinueUninstall'), CustomMessage('PacerCancel')], 0);
      if Choice = IDRETRY then begin
        Attempts := Attempts + 1;
        Log('Pacer cleanup retry requested.');
      end else if Choice = IDIGNORE then begin
        { Same maintenance entry and ownership checks, now best-effort. }
        if not Maintenance(ExpandConstant('{app}\Maintenance\PacerMaintenance.exe'), 'uninstall-continue', '') then
          Log('Pacer continued cleanup code ' + IntToStr(MaintenanceExitCode) + '. ' + CleanupInstructions(MaintenanceExitCode));
        Log('Pacer application removal explicitly continued with retained cleanup items.');
        Break;
      end else
        RaiseException(CustomMessage('PacerUninstallCancelled'));
    end;
  end;
end;
