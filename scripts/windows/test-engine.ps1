param([string]$Filter = '')
. (Join-Path $PSScriptRoot 'environment.ps1')
. (Join-Path $PSScriptRoot 'harness-fixture.ps1')
. (Join-Path $PSScriptRoot 'pipe-fixture.ps1')
. (Join-Path $PSScriptRoot 'ssh-fixture.ps1')
$taskPreviousHarnessFixture = $env:PACER_HARNESS_DESKTOP_FIXTURE
$taskPreviousElectronFixture = $env:PACER_HARNESS_ELECTRON_FIXTURE
$taskPreviousPipeFixture = $env:PACER_DESKTOP_PIPE_FIXTURE
$taskPreviousSSHFixture = $env:PACER_SSH_FIXTURE
$env:PACER_HARNESS_DESKTOP_FIXTURE = Get-HarnessMetadataFixture
$env:PACER_HARNESS_ELECTRON_FIXTURE = Get-HarnessMetadataFixture -Electron
Push-Location $taskRoot
$taskPreviousCatalogReference = $env:PACER_UI_CATALOG_REFERENCE
$taskPreviousTestPython = $env:PACER_TEST_PYTHON
$taskPreviousClaudePython = $env:PACER_CLAUDE_PYTHON_PACKAGE
$taskTemporary = $null
try {
    $env:PACER_DESKTOP_PIPE_FIXTURE = Get-DesktopPipeFixture
    $env:PACER_SSH_FIXTURE = Get-SSHFixture
    python -S scripts/windows/build-localization.py --check
    if ($LASTEXITCODE -ne 0) { throw 'The Windows UI catalogs must match their shared sources.' }
    $env:PACER_UI_CATALOG_REFERENCE = Join-Path $taskRoot 'windows/EngineSupport/Resources/Localization/Catalogs'
    $env:PACER_TEST_PYTHON = (Get-Command python -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $env:PACER_CLAUDE_PYTHON_PACKAGE = & (Join-Path $PSScriptRoot 'setup-claude-python.ps1')
    $taskStage = & python -S scripts/windows/stage-engine.py
    if ($LASTEXITCODE -ne 0) { throw 'Could not prepare the Windows source snapshot.' }
    $taskTests = @()
    if ($Filter) { $taskTests = @('--filter', $Filter) }
    $taskEntry = Join-Path $taskRoot 'windows/Tests/XCTestMain.swift'
    # The source snapshot and the build cache stay in the user's TEMP; the build and the tests use a TEMP of their own.
    $taskTemporary = Enter-PacerTemporary 'engine-tests'
    swift test --build-system native --enable-xctest --disable-swift-testing --experimental-test-entry-point-path $taskEntry @taskSwiftFlags @taskSwiftCacheFlags --package-path $taskStage --scratch-path $taskScratchPath @taskTests
    if ($LASTEXITCODE -ne 0) { throw 'Windows engine tests failed.' }
    python -S scripts/windows/check-shared-compilation.py --scratch-path $taskScratchPath
    if ($LASTEXITCODE -ne 0) { throw 'Shared Core depends on host module members.' }
} finally { Exit-PacerTemporary $taskTemporary; $env:PACER_SSH_FIXTURE = $taskPreviousSSHFixture; $env:PACER_UI_CATALOG_REFERENCE = $taskPreviousCatalogReference; $env:PACER_TEST_PYTHON = $taskPreviousTestPython; $env:PACER_CLAUDE_PYTHON_PACKAGE = $taskPreviousClaudePython; $env:PACER_HARNESS_DESKTOP_FIXTURE = $taskPreviousHarnessFixture; $env:PACER_HARNESS_ELECTRON_FIXTURE = $taskPreviousElectronFixture; $env:PACER_DESKTOP_PIPE_FIXTURE = $taskPreviousPipeFixture; Pop-Location }
