$ErrorActionPreference = 'Stop'
$taskRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $PSScriptRoot 'architecture.ps1')
$taskArchitecture = Get-PacerArchitecture
$taskHostArchitecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
function Set-PacerEnvironmentPrefix([string]$Name, [string[]]$Entries) {
    $taskExisting = [Environment]::GetEnvironmentVariable($Name, 'Process')
    $taskSeen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $taskOrdered = [Collections.Generic.List[string]]::new()
    foreach ($taskEntry in @($Entries) + @($taskExisting -split ';')) {
        if ([string]::IsNullOrWhiteSpace($taskEntry)) { continue }
        $taskKey = $taskEntry.Trim().Trim('"').TrimEnd([IO.Path]::DirectorySeparatorChar)
        if ($taskSeen.Add($taskKey)) { $taskOrdered.Add($taskEntry) }
    }
    [Environment]::SetEnvironmentVariable($Name, ($taskOrdered -join ';'), 'Process')
}
$taskVsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
if (Test-Path -LiteralPath $taskVsWhere) {
    $taskComponent = if ($taskArchitecture.Name -eq 'arm64') { 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' } else { 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
    $taskVs = & $taskVsWhere -latest -products '*' -requires $taskComponent -property installationPath
    $taskVsReady = $taskVs -and $env:VSINSTALLDIR -and
        [string]::Equals($taskVs.TrimEnd('\'), $env:VSINSTALLDIR.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) -and
        $env:VSCMD_ARG_TGT_ARCH -eq $taskArchitecture.Name -and $env:VSCMD_ARG_HOST_ARCH -eq $taskHostArchitecture -and
        [bool](Get-Command cl.exe -CommandType Application -ErrorAction SilentlyContinue)
    if ($taskVs -and !$taskVsReady) {
        Import-Module (Join-Path $taskVs 'Common7/Tools/Microsoft.VisualStudio.DevShell.dll')
        Enter-VsDevShell -VsInstallPath $taskVs -SkipAutomaticLocation -DevCmdArguments ('-arch=' + $taskArchitecture.Name + ' -host_arch=' + $taskHostArchitecture)
    }
}
$taskRuntime = $null
$taskSwiftRoot = if ($env:PACER_SWIFT_ROOT) { $env:PACER_SWIFT_ROOT } else { Join-Path $taskRoot 'output/toolchains/swift' }
if (Test-Path -LiteralPath $taskSwiftRoot) {
    $taskToolchain = Get-ChildItem -LiteralPath (Join-Path $taskSwiftRoot 'Toolchains') -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $taskPlatform = Get-ChildItem -LiteralPath (Join-Path $taskSwiftRoot 'Platforms') -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $taskRuntime = Get-ChildItem -LiteralPath (Join-Path $taskSwiftRoot 'Runtimes') -Directory | Sort-Object Name -Descending | Select-Object -First 1
    Set-PacerEnvironmentPrefix 'Path' @((Join-Path $taskToolchain.FullName 'usr/bin'), (Join-Path $taskRuntime.FullName 'usr/bin'))
    $env:SDKROOT = Join-Path $taskPlatform.FullName 'Windows.platform/Developer/SDKs/Windows.sdk'
}
# A workspace SDK can be used without installing or replacing the system SDK.
$taskSdkRoot = if ($env:PACER_WINDOWS_SDK_ROOT) { $env:PACER_WINDOWS_SDK_ROOT } else { Join-Path $taskRoot 'output/toolchains' }
$taskSdk = Join-Path $taskSdkRoot 'microsoft.windows.sdk.cpp/c'
$taskSdkLibraries = Join-Path $taskSdkRoot ('microsoft.windows.sdk.cpp.' + $taskArchitecture.Name + '/c')
$taskSwiftFlags = @()
if (Test-Path -LiteralPath $taskSdk) {
    $taskSdkVersion = Get-ChildItem -LiteralPath (Join-Path $taskSdk 'Include') -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $taskIncludes = @('ucrt','shared','um','winrt','cppwinrt') | ForEach-Object { Join-Path $taskSdkVersion.FullName $_ }
    Set-PacerEnvironmentPrefix 'INCLUDE' $taskIncludes
    Set-PacerEnvironmentPrefix 'LIB' @((Join-Path $taskSdkLibraries ('ucrt/' + $taskArchitecture.Name)), (Join-Path $taskSdkLibraries ('um/' + $taskArchitecture.Name)))
    $env:WindowsSdkDir = $taskSdk + '\'
    $env:WindowsSDKVersion = $taskSdkVersion.Name + '\'
    $env:UniversalCRTSdkDir = $taskSdk + '\'
    $env:UCRTVersion = $taskSdkVersion.Name
    $taskSwiftFlags = @('-Xbuild-tools-swiftc','-windows-sdk-root','-Xbuild-tools-swiftc',$taskSdk,
        '-Xbuild-tools-swiftc','-windows-sdk-version','-Xbuild-tools-swiftc',$taskSdkVersion.Name,
        '-Xswiftc','-windows-sdk-root','-Xswiftc',$taskSdk,
        '-Xswiftc','-windows-sdk-version','-Xswiftc',$taskSdkVersion.Name)
    foreach ($taskInclude in $taskIncludes) {
        $taskIncludeFlag = '-I' + $taskInclude
        $taskSwiftFlags += @('-Xcc', $taskIncludeFlag, '-Xswiftc', '-Xcc', '-Xswiftc', $taskIncludeFlag,
            '-Xbuild-tools-swiftc', '-Xcc', '-Xbuild-tools-swiftc', $taskIncludeFlag)
    }
}
# Match the pinned SDK's ownership of Clang builtin typedefs (not SwiftShims).
$taskSwiftFlags += @('-Xswiftc','-Xcc','-Xswiftc','-fno-builtin-headers-in-system-modules',
    '-Xbuild-tools-swiftc','-Xcc','-Xbuild-tools-swiftc','-fno-builtin-headers-in-system-modules')
$taskDotnet = if ($env:PACER_DOTNET_ROOT) { $env:PACER_DOTNET_ROOT } else { Join-Path $taskRoot 'output/toolchains/dotnet' }
if (Test-Path -LiteralPath (Join-Path $taskDotnet 'dotnet.exe')) {
    Set-PacerEnvironmentPrefix 'Path' @($taskDotnet)
    $env:DOTNET_ROOT = $taskDotnet
}
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$env:DOTNET_CLI_HOME = Join-Path $taskRoot 'output/dotnet-home'
# Each checkout has its own CLI home; its first run must not add a tools folder to the user PATH.
$env:DOTNET_ADD_GLOBAL_TOOLS_TO_PATH = '0'
$env:NUGET_PACKAGES = Join-Path $taskRoot 'output/nuget-packages'

# The user's TEMP. The end of this file points TEMP at a folder of its own, and scripts started
# from these scripts inherit the original through PACER_SYSTEM_TEMP.
$taskSystemTemp = if ($env:PACER_SYSTEM_TEMP) { $env:PACER_SYSTEM_TEMP } else { [IO.Path]::GetTempPath() }
$env:PACER_SYSTEM_TEMP = $taskSystemTemp
# Sources are immutable snapshots; dependencies and object files reuse one isolated cache.
$taskScratchPath = if ($env:PACER_WINDOWS_SCRATCH_PATH) { [IO.Path]::GetFullPath($env:PACER_WINDOWS_SCRATCH_PATH) } else {
    Join-Path $taskSystemTemp ('codex-pacer-windows/build-6.4.2-' + $taskArchitecture.Name)
}
$taskSwiftTargetFlags = @('--triple', $taskArchitecture.Triple)
# SwiftPM keeps its shared manifest and repository cache under TEMP on Windows. Pin it there,
# so a command that runs with another TEMP (below) still reuses the cache.
$taskSwiftCacheFlags = @('--cache-path', (Join-Path $taskSystemTemp 'org.swift.swiftpm'))

# Swift builds and the test suites leave folders in TEMP: driver scratch, fixtures and engine data.
# Enter-PacerTemporary gives a command a TEMP of its own, and Exit-PacerTemporary deletes it after
# success or failure. Set PACER_KEEP_TEMP=1 to keep the folder for inspection. The folder lives in
# the shared tools folder below, so one left by a stopped run goes after a day.
# The name stays short: some test fixtures already come within a few characters of MAX_PATH, and
# CI's longer user name adds six more.
$taskTemporaryPrefix = 'run-'
function Enter-PacerTemporary([Parameter(Mandatory)][string]$Label) {
    $taskFolder = Join-Path $taskToolTemp ($taskTemporaryPrefix + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-PacerFolder $taskFolder
    $taskState = [pscustomobject]@{ Folder = $taskFolder; Label = $Label; Temp = $env:TEMP; Tmp = $env:TMP }
    $env:TEMP = $taskFolder; $env:TMP = $taskFolder
    return $taskState
}
function Exit-PacerTemporary($State) {
    if (!$State) { return }
    $env:TEMP = $State.Temp; $env:TMP = $State.Tmp
    if ($env:PACER_KEEP_TEMP -eq '1') { Write-Host "Kept the temporary files of $($State.Label) in $($State.Folder)"; return }
    Remove-PacerFolder $State.Folder
}
# Creates a folder that belongs to the user. An elevated run (CI) would otherwise create folders
# owned by Administrators.
function New-PacerFolder([string]$Path) {
    $null = New-Item -ItemType Directory -Path $Path
    $taskAcl = Get-Acl -LiteralPath $Path
    $taskAcl.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User)
    Set-Acl -LiteralPath $Path -AclObject $taskAcl
}
# Deletes a folder without following links inside it. A process that is still exiting can hold a
# file for a moment, so it retries before giving up with a warning.
function Remove-PacerFolder([string]$Path, [int]$Attempts = 5) {
    for ($taskAttempt = 1; Test-Path -LiteralPath $Path; $taskAttempt++) {
        try {
            Get-ChildItem -LiteralPath $Path -Recurse -Force -Attributes ReadOnly -ErrorAction SilentlyContinue |
                ForEach-Object { $_.Attributes = $_.Attributes -band -bnot [IO.FileAttributes]::ReadOnly }
            [IO.Directory]::Delete($Path, $true)
        } catch {
            if ($taskAttempt -ge $Attempts) {
                if ($Attempts -gt 1) { Write-Warning "Could not remove ${Path}: $($_.Exception.Message)" }
                return
            }
            Start-Sleep -Seconds 2
        }
    }
}
# Keeps the $Keep newest entries of $Directory whose names match $Pattern, and removes the
# others once they are older than $OlderThanHours. Links are never followed or removed. An entry
# that is still in use stays until a later run.
function Remove-PacerOldItems([string]$Directory, [string]$Pattern, [int]$Keep, [double]$OlderThanHours) {
    if (!(Test-Path -LiteralPath $Directory -PathType Container)) { return }
    $taskCutoff = [DateTime]::Now.AddHours(-$OlderThanHours)
    Get-ChildItem -LiteralPath $Directory -Force | Where-Object { $_.Name -match $Pattern -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip $Keep | Where-Object LastWriteTime -lt $taskCutoff |
        ForEach-Object { if ($_.PSIsContainer) { Remove-PacerFolder $_.FullName -Attempts 1 } else { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } }
}

# Tools leave files in TEMP that nobody removes: the .NET SDK an empty random folder per command,
# MSBuild and compiler servers that outlive the command, installers and Python fixtures. Everything
# these scripts start uses one TEMP of their own, whose entries go once a day has passed.
$taskToolTemp = Join-Path $taskSystemTemp 'pacer-tools'
if (!(Test-Path -LiteralPath $taskToolTemp)) { New-PacerFolder $taskToolTemp }
Remove-PacerOldItems -Directory $taskToolTemp -Pattern '.' -Keep 0 -OlderThanHours 24
$env:TEMP = $taskToolTemp; $env:TMP = $taskToolTemp
