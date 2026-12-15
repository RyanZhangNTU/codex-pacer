param([ValidateSet('Debug','Release')][string]$Configuration = 'Debug')
. (Join-Path $PSScriptRoot 'environment.ps1')
. (Join-Path $PSScriptRoot 'harness-fixture.ps1')
$taskPreviousHarnessFixture = $env:PACER_HARNESS_DESKTOP_FIXTURE
$taskEngine = Join-Path $taskRoot ('windows/Desktop/bin/' + $Configuration + '/net10.0-windows/Engine/PacerEngine.exe')
if (!(Test-Path -LiteralPath $taskEngine)) { throw 'Build the Windows desktop before its integration tests.' }
$taskProject = Join-Path $taskRoot 'windows/Tests/DesktopTests/Pacer.DesktopTests.csproj'
$taskTemporary = $null
try {
    $env:PACER_HARNESS_DESKTOP_FIXTURE = Get-HarnessMetadataFixture
    # Build with the shared TEMP: MSBuild and compiler servers outlive the command.
    dotnet build $taskProject --configuration $Configuration
    if ($LASTEXITCODE -ne 0) { throw 'Windows desktop integration test build failed.' }
    $taskTemporary = Enter-PacerTemporary 'desktop-tests'
    dotnet run --no-build --project $taskProject --configuration $Configuration -- $taskEngine
    if ($LASTEXITCODE -ne 0) { throw 'Windows desktop integration tests failed.' }
} finally { Exit-PacerTemporary $taskTemporary; $env:PACER_HARNESS_DESKTOP_FIXTURE = $taskPreviousHarnessFixture }
