param([switch]$SkipBuild, [switch]$BuildOnly, [ValidateSet('x64','arm64')][string]$Architecture = $(if ($env:PACER_ARCHITECTURE) { $env:PACER_ARCHITECTURE } else { 'x64' }))
$env:PACER_ARCHITECTURE = $Architecture
if ($BuildOnly -and $Architecture -ne 'arm64') { throw 'The build-only preview path is reserved for the ARM64 matrix job.' }
. (Join-Path $PSScriptRoot 'environment.ps1')
. (Join-Path $PSScriptRoot 'version.ps1')
$taskStaging = $null
Push-Location $taskRoot
try {
    python -S scripts/windows/check-contract.py
    if ($LASTEXITCODE -ne 0) { throw 'The platform contract must pass before packaging a preview.' }
    if (!$SkipBuild) { & (Join-Path $PSScriptRoot 'build-desktop.ps1') -Configuration Release -Architecture $Architecture }
    $taskVersion = Get-PacerVersion
    $taskCommit = (& git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'A source commit is required.' }
    $taskDirty = [bool](& git status --porcelain)
    $taskStamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $taskName = 'CodexPacer-' + $taskVersion.version + '-windows-' + $Architecture + '-preview-' + $taskCommit.Substring(0,7)
    if ($taskDirty) { $taskName += '-worktree' }
    $taskOutput = Join-Path $taskRoot 'output/windows'
    # Staging folders that a stopped run left behind.
    Remove-PacerOldItems -Directory (Join-Path $taskOutput 'preview-staging') -Pattern '^[0-9a-f]{32}$' -Keep 0 -OlderThanHours 24
    $taskStaging = Join-Path $taskOutput ('preview-staging/' + [Guid]::NewGuid().ToString('N'))
    $taskApplication = Join-Path $taskStaging 'CodexPacer'
    New-Item -ItemType Directory -Path $taskApplication -Force | Out-Null
    dotnet publish windows/Desktop/Pacer.Windows.csproj --configuration Release --runtime $taskArchitecture.RuntimeIdentifier --self-contained true --output $taskApplication -warnaserror "-p:PacerArchitecture=$Architecture" "-p:Version=$($taskVersion.version)" "-p:FileVersion=$($taskVersion.version).$($taskVersion.build)"
    if ($LASTEXITCODE -ne 0) { throw 'The self-contained desktop publish failed.' }
    $taskDesktop = Join-Path $taskRoot ('windows/Desktop/bin/Release/net10.0-windows' + $taskArchitecture.DesktopSuffix)
    foreach ($taskBundle in @('Engine','Maintenance','CodexPacerPortable_PacerCore.resources')) {
        $taskSource = Join-Path $taskDesktop $taskBundle
        if (!(Test-Path -LiteralPath $taskSource -PathType Container)) { throw ('Missing runtime bundle: ' + $taskBundle) }
        Copy-Item -LiteralPath $taskSource -Destination $taskApplication -Recurse
    }
    # The Swift installer supplies these Microsoft runtime DLLs. Also place
    # them beside the desktop host, whose notification SDK loads native code.
    foreach ($taskPattern in @('vcruntime*.dll','msvcp*.dll','concrt*.dll','vccorlib*.dll')) {
        Get-ChildItem -LiteralPath (Join-Path $taskApplication 'Engine') -Filter $taskPattern -File | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $taskApplication
        }
    }
    Copy-Item -LiteralPath (Join-Path $taskRoot 'LICENSE') -Destination (Join-Path $taskApplication 'LICENSE.txt')
    $taskLicenses = Join-Path $taskApplication 'Licenses/Swift'
    New-Item -ItemType Directory -Path $taskLicenses -Force | Out-Null
    Get-ChildItem -LiteralPath (Join-Path $taskRoot 'windows/ThirdParty/Swift') -File | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $taskLicenses }
    Copy-Item -LiteralPath (Join-Path $taskRoot 'native/Sources/CZstd/LICENSE') -Destination (Join-Path $taskApplication 'Licenses/Zstd-LICENSE.txt')
    $taskRuntimeConfig = Get-Content -LiteralPath (Join-Path $taskApplication 'CodexPacer.runtimeconfig.json') -Raw | ConvertFrom-Json
    $taskFrameworks = @($taskRuntimeConfig.runtimeOptions.includedFrameworks)
    if ($taskFrameworks.Count -lt 2) { throw 'The preview must include both .NET and Windows Desktop runtimes.' }
    foreach ($taskFramework in $taskFrameworks) {
        $taskPackage = if ($taskFramework.name -eq 'Microsoft.NETCore.App') { 'microsoft.netcore.app.runtime.win-' + $Architecture } elseif ($taskFramework.name -eq 'Microsoft.WindowsDesktop.App') { 'microsoft.windowsdesktop.app.runtime.win-' + $Architecture } else { throw 'Unexpected framework runtime.' }
        $taskPackagePath = Join-Path $env:NUGET_PACKAGES ($taskPackage + '/' + $taskFramework.version)
        $taskLicenseTarget = Join-Path $taskApplication ('Licenses/' + $taskPackage)
        New-Item -ItemType Directory -Path $taskLicenseTarget -Force | Out-Null
        $taskNotices = @(Get-ChildItem -LiteralPath $taskPackagePath -File | Where-Object { $_.Name -match '(?i)license|third.party.notices' })
        if ($taskNotices.Count -eq 0) { throw ('Runtime notices are missing: ' + $taskPackage) }
        foreach ($taskNotice in $taskNotices) { Copy-Item -LiteralPath $taskNotice.FullName -Destination $taskLicenseTarget }
    }
    # SatelliteResourceLanguages keeps only the shipped UI languages.
    $taskSatellites = @(Get-ChildItem -LiteralPath $taskApplication -Directory | Where-Object { $_.Name -ne 'zh-Hans' -and
        @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.resources.dll').Count -gt 0 } | ForEach-Object Name)
    if ($taskSatellites.Count -gt 0) { throw ('Unshipped resource languages were published: ' + ($taskSatellites -join ', ')) }
    if ($Architecture -eq 'arm64') {
        python -S scripts/windows/prune-arm64-runtime.py --root $taskApplication --architecture $Architecture
        if ($LASTEXITCODE -ne 0) { throw 'The ARM64 runtime dependency selection failed.' }
    }
    $taskEngine = Get-Content -LiteralPath (Join-Path $taskRoot ('output/windows/' + $taskArchitecture.Receipt)) -Raw | ConvertFrom-Json
    [IO.File]::WriteAllText((Join-Path $taskApplication 'installation-identity.json'), '{"schemaVersion":1,"qaScope":null}', [Text.UTF8Encoding]::new($false))
    $taskFiles = @(Get-ChildItem -LiteralPath $taskApplication -File -Recurse | Sort-Object FullName | ForEach-Object {
        @{ path = [IO.Path]::GetRelativePath($taskApplication, $_.FullName).Replace([char]92,[char]47); sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
    })
    $taskManifest = @{ schemaVersion=1; version=$taskVersion.version; build=$taskVersion.build;
        sourceCommit=$taskCommit; sourceDirty=$taskDirty; builtAt=[DateTime]::UtcNow.ToString('o'); architecture=$Architecture;
        minimumWindowsBuild=19041; signed=$false; engineSourceHash=(Split-Path $taskEngine.source -Leaf);
        includedFrameworks=$taskFrameworks; toolchain=(Get-Content -LiteralPath windows/toolchain-lock.json -Raw | ConvertFrom-Json); files=$taskFiles }
    [IO.File]::WriteAllText((Join-Path $taskApplication 'build-info.json'), ($taskManifest | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
    python -S scripts/windows/check-architecture.py --root $taskApplication --architecture $Architecture
    if ($LASTEXITCODE -ne 0) { throw 'The application payload contains a mismatched native architecture.' }
    $taskArchive = Join-Path $taskOutput ($taskName + '-' + $taskStamp + '.zip')
    [IO.Compression.ZipFile]::CreateFromDirectory($taskApplication, $taskArchive, [IO.Compression.CompressionLevel]::Optimal, $false)
    $taskDigest = (Get-FileHash -LiteralPath $taskArchive -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText(($taskArchive + '.sha256'), ($taskDigest + '  ' + [IO.Path]::GetFileName($taskArchive) + "`n"), [Text.UTF8Encoding]::new($false))
    # Keep the three latest previews of this architecture for manual checks.
    Remove-PacerOldItems -Directory $taskOutput -Pattern ('^CodexPacer-.+-windows-' + $Architecture + '-preview-.+\.zip$') -Keep 3 -OlderThanHours 1
    Get-ChildItem -LiteralPath $taskOutput -File -Filter '*.zip.sha256' | Where-Object { !(Test-Path -LiteralPath ($_.FullName -replace '\.sha256$', '')) } |
        Remove-Item -Force
    if (!$BuildOnly) { & (Join-Path $PSScriptRoot 'test-preview.ps1') -Archive $taskArchive }
    Write-Output $taskArchive
} finally {
    # The ZIP holds the application; its staging copy is no longer needed.
    if ($taskStaging -and $env:PACER_KEEP_TEMP -ne '1') { Remove-PacerFolder $taskStaging }
    Pop-Location
}
