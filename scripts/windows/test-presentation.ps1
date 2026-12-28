param([ValidateSet('Debug','Release')][string]$Configuration = 'Debug', [ValidateSet('all','island','alert','settings','collapsed','panel','quota','web','connection','host','harness','antigravity','approvalGuide','moduleLibrary','conversation','responsive','idle','quotaIdle','recovery','persistence','deepseek','display','displaySettings','position','taskbar','pages','history','accessibility','ssh','updates','progress','collaboration')][string[]]$Group = @('all'),
    [ValidateNotNullOrEmpty()][string]$Display)
. (Join-Path $PSScriptRoot 'environment.ps1')
. (Join-Path $PSScriptRoot 'version.ps1')
. (Join-Path $PSScriptRoot 'harness-fixture.ps1')
$taskPreviousFixture = $env:PACER_HARNESS_DESKTOP_FIXTURE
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
    # Each alert run saves its captures in a folder of its own; keep the four latest besides this one.
    Remove-PacerOldItems -Directory (Join-Path $taskOutput 'alerts') -Pattern '^[0-9a-f]{32}$' -Keep 4 -OlderThanHours 1
    $taskTemporary = Enter-PacerTemporary 'presentation-tests'
    dotnet run --no-build --project windows/Tests/PresentationTests/Pacer.PresentationTests.csproj --configuration $Configuration -- $taskOutput ($Group -join ',') $taskDesktop @taskDisplayArgs
    if ($LASTEXITCODE -ne 0) { throw 'Functional presentation tests failed.' }
} finally {
    Exit-PacerTemporary $taskTemporary
    $env:PACER_HARNESS_DESKTOP_FIXTURE = $taskPreviousFixture; Pop-Location
}
