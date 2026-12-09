param([ValidateSet('Debug','Release')][string]$Configuration = 'Debug', [ValidateSet('all','island','alert','settings','collapsed','panel','quota','web','connection','host','harness','antigravity','approvalGuide','moduleLibrary','conversation','responsive','idle','quotaIdle','recovery','persistence','deepseek','display','displaySettings','position','pages','accessibility','ssh','updates','progress','collaboration')][string[]]$Group = @('all'),
    [ValidateNotNullOrEmpty()][string]$Display)
. (Join-Path $PSScriptRoot 'environment.ps1')
. (Join-Path $PSScriptRoot 'version.ps1')
. (Join-Path $PSScriptRoot 'harness-fixture.ps1')
$taskPreviousFixture = $env:PACER_HARNESS_DESKTOP_FIXTURE
$taskVirtualDisplay = Join-Path $PSScriptRoot 'virtual-display.ps1'
$taskAttachedDisplay = $false
$taskTemporary = $null
Push-Location $taskRoot
try {
    $env:PACER_HARNESS_DESKTOP_FIXTURE = Get-HarnessMetadataFixture
    $taskVersion = Get-PacerVersion
    dotnet build windows/Tests/PresentationTests/Pacer.PresentationTests.csproj --configuration $Configuration -warnaserror "-p:Version=$($taskVersion.version)" "-p:FileVersion=$($taskVersion.version).$($taskVersion.build)"
    if ($LASTEXITCODE -ne 0) { throw 'Presentation test build failed.' }
    $taskOutput = Join-Path $taskRoot 'output/windows/presentation'
    $taskDesktop = Join-Path $taskRoot ('windows/Desktop/bin/' + $Configuration + '/net10.0-windows/CodexPacer.exe')
    $taskDisplayArgs = @()
    if ($Display) { $taskDisplayArgs = @($Display) }
    if ($Display -eq 'virtual') {
        # A machine with the Virtual Display Driver keeps it detached between runs, so no window
        # can open on a screen no one sees. Attach it for this run only.
        try { $taskAttachedDisplay = (& $taskVirtualDisplay -Action Attach).Changed }
        catch { Write-Host "Virtual display not switched: $($_.Exception.Message)" }
        if ($taskAttachedDisplay) { Write-Host "Attached $(& $taskVirtualDisplay -Action Status) for this run." }
    }
    # Each alert run saves its captures in a folder of its own; keep the four latest besides this one.
    Remove-PacerOldItems -Directory (Join-Path $taskOutput 'alerts') -Pattern '^[0-9a-f]{32}$' -Keep 4 -OlderThanHours 1
    $taskTemporary = Enter-PacerTemporary 'presentation-tests'
    dotnet run --no-build --project windows/Tests/PresentationTests/Pacer.PresentationTests.csproj --configuration $Configuration -- $taskOutput ($Group -join ',') $taskDesktop @taskDisplayArgs
    if ($LASTEXITCODE -ne 0) { throw 'Functional presentation tests failed.' }
} finally {
    Exit-PacerTemporary $taskTemporary
    if ($taskAttachedDisplay) {
        try { $null = & $taskVirtualDisplay -Action Detach; Write-Host 'Detached the virtual display.' }
        catch { Write-Warning "The virtual display is still attached: $($_.Exception.Message)" }
    }
    $env:PACER_HARNESS_DESKTOP_FIXTURE = $taskPreviousFixture; Pop-Location
}
