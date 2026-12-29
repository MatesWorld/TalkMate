# Exercise the real custom template with the locked CLI, without compiling TalkMate.
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

if (-not $IsWindows) { throw "The installer test requires Windows" }

$repoRoot = Split-Path $PSScriptRoot -Parent
$fixture = Join-Path ([System.IO.Path]::GetTempPath()) ("talkmate-installer-" + [guid]::NewGuid())
$tauri = Join-Path $repoRoot "node_modules/.bin/tauri.exe"
$originalTargetDir = $env:CARGO_TARGET_DIR

# The smoke product's name keys every shortcut, registry entry and folder the
# installs below touch, so cleanup never meets real data.
$product = "TalkMate Installer Smoke Test"
$exeName = "talkmate-installer-smoke.exe"
$runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
# Fresh CI runners may not have the key yet; real Windows installs always do.
if (-not (Test-Path $runKey)) { New-Item -Path $runKey | Out-Null }
$uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$product"
# Tauri names the manufacturer after the identifier's second part.
$installDirKey = "HKCU:\Software\talkmate\$product"
$startMenuLink = Join-Path ([Environment]::GetFolderPath("Programs")) "$product.lnk"
$desktopLink = Join-Path ([Environment]::GetFolderPath("Desktop")) "$product.lnk"
$pinnedLink = Join-Path $env:APPDATA "Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar\$product.lnk"
$shell = New-Object -ComObject WScript.Shell

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command failed with exit code $LASTEXITCODE" }
}

# -Windowless starts the installer normally and fails if it ever shows a window.
function Invoke-Installer {
    param([string]$Installer, [string[]]$Arguments, [string]$What, [switch]$Windowless, [switch]$ExpectFailure, [switch]$Wizard)
    $style = if ($Windowless) { "Normal" } else { "Hidden" }
    $process = Start-Process -FilePath $Installer -ArgumentList $Arguments -WindowStyle $style -PassThru
    $deadline = (Get-Date).AddMinutes(2)
    while (-not $process.HasExited) {
        $process.Refresh()
        if ($Wizard) {
            # A hidden wizard has no MainWindowHandle. Look only on the
            # smoke installer's own threads, including on headless CI.
            foreach ($thread in $process.Threads) { [Smoke.Wizard]::Advance($thread.Id, $ExpectFailure.IsPresent) }
            Start-Sleep -Milliseconds 250
        }
        if ($Windowless -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
            $process.Kill()
            throw "$What showed a window"
        }
        if ((Get-Date) -gt $deadline) {
            $process.Kill()
            throw "$What timed out"
        }
        Start-Sleep -Milliseconds 20
    }
    $process.WaitForExit()
    if ($ExpectFailure) {
        Assert-Equal $process.ExitCode 2 "$What must abort installation"
        return
    }
    if ($process.ExitCode -ne 0) { throw "$What failed: $($process.ExitCode)" }
}

function Assert-Exists {
    param([string]$Path, [string]$What)
    if (-not (Test-Path -LiteralPath $Path)) { throw "${What}: missing $Path" }
}

function Assert-Missing {
    param([string]$Path, [string]$What)
    if (Test-Path -LiteralPath $Path) { throw "${What}: unexpected $Path" }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$What)
    if ($Actual -ne $Expected) { throw "${What}: expected '$Expected', got '$Actual'" }
}

function Wait-Until {
    param([scriptblock]$Condition, [string]$What, [int]$Consecutive = 1)
    $deadline = (Get-Date).AddSeconds(30)
    $matchesInRow = 0
    while ($true) {
        if (& $Condition) {
            $matchesInRow++
            if ($matchesInRow -ge $Consecutive) { return }
        } else {
            $matchesInRow = 0
        }
        if ((Get-Date) -gt $deadline) { throw "$What timed out" }
        Start-Sleep -Milliseconds 250
    }
}

Add-Type -Name Wizard -Namespace Smoke -MemberDefinition @'
    private delegate bool EnumProc(IntPtr window, IntPtr data);
    [DllImport("user32.dll")]
    private static extern bool EnumThreadWindows(uint thread, EnumProc callback, IntPtr data);
    [DllImport("user32.dll")]
    private static extern IntPtr GetDlgItem(IntPtr dialog, int id);
    [DllImport("user32.dll")]
    private static extern bool IsWindowEnabled(IntPtr window);
    [DllImport("user32.dll")]
    private static extern bool PostMessageW(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    public static void Advance(uint thread, bool expectFailure) {
        EnumThreadWindows(thread, (window, data) => {
            var next = GetDlgItem(window, 1); // Next, Install or Finish
            var back = GetDlgItem(window, 3);
            if (next == IntPtr.Zero || back == IntPtr.Zero) return true;
            if (IsWindowEnabled(next))
                PostMessageW(window, 0x111, (IntPtr)1, next); // WM_COMMAND, IDOK
            // After Abort only Cancel is enabled. NSIS exits with code 2.
            else if (expectFailure && !IsWindowEnabled(back) && IsWindowEnabled(GetDlgItem(window, 2)))
                PostMessageW(window, 0x111, (IntPtr)2, GetDlgItem(window, 2));
            return true;
        }, IntPtr.Zero);
    }
'@

# Restart Manager considers every process using the exe, including a scanner
# opening a newly installed file. Ask it for a fresh list on each check.
Add-Type -Name RestartManager -Namespace Smoke -MemberDefinition @'
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    public static extern int RmStartSession(out int session, int flags, System.Text.StringBuilder key);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    public static extern int RmRegisterResources(int session, int files, string[] paths,
        int apps, IntPtr processes, int services, IntPtr names);
    [DllImport("rstrtmgr.dll")]
    public static extern int RmGetList(int session, out int needed, ref int count, IntPtr list, out int reasons);
    [DllImport("rstrtmgr.dll")]
    public static extern int RmEndSession(int session);
'@

function Get-ExeUsage {
    param([string]$Path)
    $session = $needed = $count = $reasons = 0
    $result = [Smoke.RestartManager]::RmStartSession([ref]$session, 0, [Text.StringBuilder]::new(33))
    if ($result) { throw "RmStartSession failed: $result" }
    try {
        $result = [Smoke.RestartManager]::RmRegisterResources($session, 1, @($Path), 0, 0, 0, 0)
        if ($result) { throw "RmRegisterResources failed: $result" }
        $result = [Smoke.RestartManager]::RmGetList($session, [ref]$needed, [ref]$count, 0, [ref]$reasons)
        # With no output buffer, ERROR_MORE_DATA (234) gives the number of users.
        if ($result -notin 0, 234) { throw "RmGetList failed: $result" }
        [pscustomobject]@{ Processes = $needed; RebootReasons = $reasons }
    } finally {
        [Smoke.RestartManager]::RmEndSession($session) | Out-Null
    }
}

function New-Shortcut {
    param([string]$Path, [string]$Target)
    New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null
    $link = $shell.CreateShortcut($Path)
    $link.TargetPath = $Target
    $link.Save()
}

function Get-ShortcutTarget {
    param([string]$Path)
    $shell.CreateShortcut($Path).TargetPath
}

function Remove-SmokeInstallState {
    foreach ($link in @($startMenuLink, $desktopLink, $pinnedLink)) {
        if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link -Force }
    }
    Remove-ItemProperty -Path $runKey -Name $product -ErrorAction SilentlyContinue
    foreach ($key in @($uninstallKey, $installDirKey)) {
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
    }
}

try {
    $project = Join-Path $fixture "src-tauri"
    New-Item -ItemType Directory -Path (Join-Path $project "src") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $project "res") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $project "res/smoke.txt") -Value "resource"
    Set-Content -LiteralPath (Join-Path $project "Cargo.toml") -Value @'
[package]
name = "talkmate-installer-smoke"
version = "0.1.0"
edition = "2021"

[dependencies]
semver = "1"
tempfile = "3"
'@
    Copy-Item -LiteralPath (Join-Path $repoRoot "src-tauri/src/windows_runtime.rs") -Destination (Join-Path $project "src/windows_runtime.rs")
    Set-Content -LiteralPath (Join-Path $project "src/main.rs") -Value @'
#![windows_subsystem = "windows"]
mod windows_runtime;
// `--exit-slowly` stands in for an app that is still exiting when its update
// starts, `--linger` for a running app that stages an update, and
// `--mark-launched` records which version folder the installer started.
fn main() {
    let exe = std::env::current_exe().unwrap();
    if exe.ends_with("uninstall.exe") {
        std::fs::write(exe.with_file_name("legacy-uninstaller-ran"), "").unwrap();
        return;
    }
    if std::env::args().any(|arg| arg == "--check-runtime") {
        if windows_runtime::redirect() { return; }
        let root = exe.parent().unwrap();
        let server = root.join("talkmate-server.exe");
        assert!(std::process::Command::new(server).arg("--server-path").status().unwrap().success());
        std::fs::write(root.join("app-path"), exe.to_str().unwrap()).unwrap();
    }
    for arg in std::env::args() {
        match arg.as_str() {
            "--server-path" => std::fs::write(exe.with_file_name("server-path"), exe.to_str().unwrap()).unwrap(),
            "--exit-slowly" => {
                std::thread::sleep(std::time::Duration::from_secs(3));
                std::fs::write(exe.with_file_name("exited"), "").unwrap();
            }
            "--linger" => std::thread::sleep(std::time::Duration::from_secs(120)),
            "--mark-launched" => std::fs::write(exe.with_file_name("launched"), "").unwrap(),
            _ => {}
        }
    }
}
'@

    $appConfig = Get-Content -LiteralPath (Join-Path $repoRoot "src-tauri/tauri.conf.json") -Raw | ConvertFrom-Json
    $template = Join-Path $repoRoot (Join-Path "src-tauri" $appConfig.bundle.windows.nsis.template)
    $configPath = Join-Path $project "tauri.conf.json"
    function Write-SmokeConfig {
        param([string]$Version)
        @{
            productName = $product
            version = $Version
            identifier = "com.talkmate.installer-smoke"
            bundle = @{
                active = $true
                targets = @("nsis")
                icon = @((Join-Path $repoRoot "src-tauri/icons/icon.ico"))
                resources = @("res/smoke.txt","runtime.dll")
                externalBin = @("talkmate-server")
                windows = @{
                    webviewInstallMode = @{ type = "skip" }
                    nsis = @{ template = $template }
                }
            }
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $configPath
    }

    # Do not reuse the app's target directory (or the CI runner's short drive).
    $env:CARGO_TARGET_DIR = Join-Path $fixture "target"
    $hostTarget = (rustc -vV | Select-String '^host: (.+)$').Matches.Groups[1].Value
    if (-not $hostTarget) { throw "Could not determine the Rust host target" }
    $bundleDir = Join-Path $env:CARGO_TARGET_DIR "$hostTarget/release/bundle/nsis"
    # The same app bundled as two versions, for updates and downgrades.
    $installers = @{}
    Push-Location $project
    try {
        Invoke-Checked "cargo" @("build", "--release", "--target", $hostTarget)
        Copy-Item -LiteralPath (Join-Path $env:CARGO_TARGET_DIR "$hostTarget/release/$exeName") -Destination "talkmate-server-$hostTarget.exe"
        foreach ($version in @("0.1.0", "0.2.0")) {
            Set-Content -LiteralPath "runtime.dll" -Value $version
            Write-SmokeConfig $version
            Invoke-Checked $tauri @("bundle", "--bundles", "nsis", "--target", $hostTarget)
            $installer = @(Get-ChildItem -LiteralPath $bundleDir -Filter "*_${version}_*-setup.exe")
            if ($installer.Count -ne 1) { throw "Expected one $version NSIS installer in $bundleDir" }
            $installers[$version] = $installer[0].FullName
        }
    } finally {
        Pop-Location
    }

    # The built app, copied into a flat install for the migration test below.
    $exe = Join-Path $env:CARGO_TARGET_DIR "$hostTarget/release/$exeName"

    # A fresh normal install puts the app in its version folder.
    Remove-SmokeInstallState
    $root = Join-Path $fixture "fresh"
    Invoke-Installer $installers["0.1.0"] @("/S", "/D=$root") "Fresh install"
    $v1 = Join-Path $root "versions\0.1.0"
    Assert-Exists (Join-Path $v1 $exeName) "Fresh install"
    Assert-Exists (Join-Path $v1 "res\smoke.txt") "Fresh install"
    Assert-Exists (Join-Path $root "uninstall.exe") "Fresh install"
    Assert-Missing (Join-Path $root $exeName) "Fresh install"
    Assert-Equal (Get-ShortcutTarget $startMenuLink) (Join-Path $v1 $exeName) "Fresh install Start menu shortcut"
    Assert-Equal (Get-ItemProperty $uninstallKey).DisplayIcon "`"$(Join-Path $v1 $exeName)`"" "Fresh install uninstall entry"
    Invoke-Installer (Join-Path $root "uninstall.exe") @("/S", "_?=$root") "Fresh uninstall"
    Assert-Missing (Join-Path $root "versions") "Fresh uninstall"
    Assert-Missing $startMenuLink "Fresh uninstall"
    Assert-Missing $uninstallKey "Fresh uninstall"

    # A remembered location is not a live install. Either reserved file may
    # have been created by somebody else after uninstall.
    Assert-Equal (Get-Item -LiteralPath $installDirKey).GetValue("") $root "Remembered location"
    New-Item -ItemType Directory -Path (Join-Path $root "versions") | Out-Null
    foreach ($name in @("selected", ".activate")) {
        $path = Join-Path $root "versions\$name"
        Set-Content -LiteralPath $path -Value "not ours"
        Invoke-Installer $installers["0.1.0"] @("/S", "/D=$root") "Reserved $name" -ExpectFailure
        Assert-Equal (Get-Content -LiteralPath $path) "not ours" "Reserved $name"
        Assert-Missing $v1 "Reinstall after uninstall"
        Remove-Item -LiteralPath $path
    }

    # Follow the real wizard defaults. A harmless recorder stands in for
    # the destructive legacy uninstaller that the wizard used to invoke.
    $root = Join-Path $fixture "legacy"
    Invoke-Installer $installers["0.1.0"] @("/S", "/D=$root") "Legacy install"
    Remove-Item -LiteralPath (Join-Path $root "versions\0.1.0\.talkmate-install")
    Copy-Item -LiteralPath $exe -Destination (Join-Path $root "uninstall.exe") -Force
    Set-Content -LiteralPath (Join-Path $root "versions\mine.txt") -Value "not ours"
    Invoke-Installer $installers["0.2.0"] @("/D=$root") "Legacy wizard upgrade" -Wizard
    Assert-Missing (Join-Path $root "legacy-uninstaller-ran") "Called the old uninstaller"
    Assert-Equal (Get-Content -LiteralPath (Join-Path $root "versions\selected")) "0.2.0" "Wizard upgrade"
    Assert-Equal (Get-Content -LiteralPath (Join-Path $root "versions\mine.txt")) "not ours" "Wizard upgrade"
    Invoke-Installer (Join-Path $root "uninstall.exe") @("/S", "_?=$root") "Legacy uninstall"

    # A custom folder can already contain unrelated resources and versions.
    $root = Join-Path $fixture "shared"
    $unrelated = @("resources\mine.txt", "res\smoke.txt", "runtime.dll",
        "versions\notes\mine.txt", "versions\0.0.1\mine.txt", "versions\current\mine.txt",
        "versions\mine.txt", "versions\backup\notes.txt", "versions\1.2.3 copy\notes.txt")
    foreach ($file in $unrelated + "versions\0.2.0\mine.txt") {
        $path = Join-Path $root $file
        New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
        Set-Content -LiteralPath $path -Value "not ours"
    }
    function Assert-UnrelatedFiles {
        foreach ($file in $unrelated) {
            Assert-Equal (Get-Content -LiteralPath (Join-Path $root $file)) "not ours" $file
        }
        foreach ($backup in $backups) {
            Assert-Exists (Join-Path $backup $exeName) "Backup app"
            Assert-Exists (Join-Path $backup "talkmate-server.exe") "Backup server"
        }
    }
    # Users may have copied an entire installation, including its marker.
    $backups = @((Join-Path $root "versions\backup"), (Join-Path $root "versions\1.2.3 copy"))
    foreach ($backup in $backups) {
        Copy-Item -LiteralPath $exe -Destination (Join-Path $backup $exeName)
        Copy-Item -LiteralPath $exe -Destination (Join-Path $backup "talkmate-server.exe")
    }
    Set-Content -LiteralPath (Join-Path $backups[1] ".talkmate-install") -Value "1.2.3"
    Invoke-Installer $installers["0.1.0"] @("/S", "/D=$root") "Shared folder"
    Assert-UnrelatedFiles
    Invoke-Installer $installers["0.2.0"] @("/S", "/UPDATE", "/D=$root") "Version collision" -ExpectFailure
    Assert-Equal (Get-Content -LiteralPath (Join-Path $root "versions\selected")) "0.1.0" "Selection after collision"
    Invoke-Installer $installers["0.2.0"] @("/D=$root") "Wizard version collision" -Wizard -ExpectFailure
    Assert-Equal (Get-Content -LiteralPath (Join-Path $root "versions\selected")) "0.1.0" "Wizard kept selection"
    $oldApp = Join-Path $root "versions\0.1.0\$exeName"
    Assert-Equal (Get-ShortcutTarget $startMenuLink) $oldApp "Wizard kept shortcut"
    Start-Process -FilePath $oldApp -ArgumentList "--mark-launched" -WindowStyle Hidden -Wait
    Assert-Exists (Join-Path $root "versions\0.1.0\launched") "Previous version did not launch"
    Wait-Until { (Get-ExeUsage $oldApp).Processes -eq 0 } "Waiting for the old smoke app to exit" -Consecutive 2
    Invoke-Installer (Join-Path $root "uninstall.exe") @("/S", "_?=$root") "Shared uninstall"
    Assert-Missing (Join-Path $root "versions\0.1.0") "Shared uninstall"
    Assert-UnrelatedFiles
    Assert-Equal (Get-Content -LiteralPath (Join-Path $root "versions\0.2.0\mine.txt")) "not ours" "Version collision"

    # Migration: the in-app updater of 1.0.36 and earlier runs the new installer
    # with /P /UPDATE /R over a flat install while that app is still exiting.
    # Updates must not show the passive installer window any more.
    Remove-SmokeInstallState
    $root = Join-Path $fixture "flat"
    $flatExe = Join-Path $root $exeName
    New-Item -ItemType Directory -Path (Join-Path $root "res") -Force | Out-Null
    Copy-Item -LiteralPath $exe -Destination $flatExe
    Set-Content -LiteralPath (Join-Path $root "res\smoke.txt") -Value "old resource"
    Set-Content -LiteralPath (Join-Path $root "unrelated.txt") -Value "not ours"
    # An unlisted file is indistinguishable from user data.
    New-Item -ItemType Directory -Force -Path (Join-Path $root "resources\licenses") | Out-Null
    Set-Content -LiteralPath (Join-Path $root "resources\licenses\old.txt") -Value "old resource"
    New-Shortcut $startMenuLink $flatExe
    New-Shortcut $desktopLink $flatExe
    New-Shortcut $pinnedLink $flatExe
    Set-ItemProperty -Path $runKey -Name $product -Value "$flatExe "
    $app = Start-Process -FilePath $flatExe -ArgumentList "--exit-slowly" -PassThru
    Invoke-Installer $installers["0.1.0"] @("/P", "/UPDATE", "/R", "/ARGS", "--mark-launched", "/D=$root") "Migration" -Windowless
    $app.WaitForExit(10000) | Out-Null
    Assert-Exists (Join-Path $root "exited") "Migration stopped the running app instead of waiting for it to exit"
    $v1 = Join-Path $root "versions\0.1.0"
    $v1Exe = Join-Path $v1 $exeName
    Assert-Exists $v1Exe "Migration"
    Assert-Missing $flatExe "Migration"
    Assert-Missing (Join-Path $root "res") "Migration"
    Assert-Exists (Join-Path $root "resources\licenses\old.txt") "Migration removed an unlisted file"
    Assert-Exists (Join-Path $root "unrelated.txt") "Migration removed a file it does not own"
    foreach ($link in @($startMenuLink, $desktopLink, $pinnedLink)) {
        Assert-Equal (Get-ShortcutTarget $link) $v1Exe "Migration shortcut $link"
    }
    Assert-Equal (Get-ItemProperty $runKey).$product "`"$v1Exe`" --start-hidden" "Migration autostart entry"
    # An elevated installer relaunches the app through the desktop shell. A
    # service (the CI runner) runs in session 0 without one, so the relaunch
    # silently does nothing there.
    if ((Get-Process -Id $PID).SessionId -eq 0) {
        Write-Host "Skipping the migration relaunch check: no desktop session"
    } else {
        Wait-Until { Test-Path -LiteralPath (Join-Path $v1 "launched") } "Migration relaunch"
    }

    # Staging: the running app installs the next version beside itself with
    # /S /UPDATE and keeps running; everything else follows the new version.
    $active = Join-Path $root "versions\current"
    $activeExe = Join-Path $active $exeName
    function Assert-ActiveVersion {
        param([string]$Launch, [string]$Version)
        $record = Join-Path $active "app-path"
        if (Test-Path -LiteralPath $record) { Remove-Item -LiteralPath $record }
        Start-Process -FilePath $Launch -ArgumentList "--check-runtime" -WindowStyle Hidden -Wait
        Assert-Equal (Get-Content -LiteralPath $record) $activeExe "Running app path"
        Assert-Equal (Get-Content -LiteralPath (Join-Path $active "server-path")) (Join-Path $active "talkmate-server.exe") "Running server path"
        Assert-Equal (Get-Content -LiteralPath (Join-Path $active "runtime.dll")) $Version "Runtime version"
        Assert-Exists (Join-Path $active "res\smoke.txt") "Runtime resources"
    }
    Assert-ActiveVersion $v1Exe "0.1.0"
    # An existing installation from before the ownership marker still upgrades.
    Remove-Item -LiteralPath (Join-Path $v1 ".talkmate-install")
    $app = Start-Process -FilePath $activeExe -ArgumentList "--linger" -WindowStyle Hidden -PassThru
    try {
        Invoke-Installer $installers["0.2.0"] @("/S", "/UPDATE", "/D=$root") "Stage"
        if ($app.HasExited) { throw "Staging stopped the running app" }
        $v2Exe = Join-Path $root "versions\0.2.0\$exeName"
        Assert-Exists $v2Exe "Stage"
        Assert-Exists $activeExe "Stage removed the running version"
        Assert-Equal (Get-Content -LiteralPath (Join-Path $active "runtime.dll")) "0.1.0" "Stage changed the running libraries"
        foreach ($link in @($startMenuLink, $desktopLink, $pinnedLink)) {
            Assert-Equal (Get-ShortcutTarget $link) $v2Exe "Stage shortcut $link"
        }
        Assert-Equal (Get-ItemProperty $runKey).$product "`"$v2Exe`" --start-hidden" "Stage autostart entry"
        Assert-Equal (Get-ItemProperty $uninstallKey).DisplayVersion "0.2.0" "Stage uninstall entry"
    } finally {
        if (-not $app.HasExited) { $app.Kill() }
        $app.WaitForExit(10000) | Out-Null
    }

    # Switch: the staged version starts; the next install (here a downgrade
    # by hand) removes version folders nothing runs.
    Assert-ActiveVersion $activeExe "0.2.0"
    Assert-ActiveVersion $v2Exe "0.2.0"
    $app = Start-Process -FilePath $v2Exe -ArgumentList "--mark-launched", "--linger" -PassThru
    try {
        # Defender can open the exe just after launch. Restart Manager cannot
        # stop it, so require two samples with only the smoke app using the file.
        $marker = Join-Path (Split-Path $v2Exe) "launched"
        Wait-Until {
            if ($app.HasExited) { throw "Staged app exited before downgrade: $($app.ExitCode)" }
            if (-not (Test-Path -LiteralPath $marker)) { return $false }
            $usage = Get-ExeUsage $v2Exe
            $usage.Processes -eq 1 -and $usage.RebootReasons -eq 0
        } "Waiting for the staged app to run alone" -Consecutive 2
        Invoke-Installer $installers["0.1.0"] @("/S", "/D=$root") "Downgrade"
        $app.WaitForExit(10000) | Out-Null
        if (-not $app.HasExited) { throw "A manual install left the running version open" }
    } catch {
        Write-Host "Staged app PID $($app.Id), exited=$($app.HasExited), path=$v2Exe"
        if (Test-Path -LiteralPath $v2Exe) {
            try { Write-Host "Restart Manager: $(Get-ExeUsage $v2Exe)" }
            catch { Write-Warning $_ }
        }
        throw
    } finally {
        if (-not $app.HasExited) { $app.Kill() }
    }
    Assert-Exists $v1Exe "Downgrade"
    Assert-ActiveVersion $v1Exe "0.1.0"
    Assert-Missing (Join-Path $root "versions\0.2.0") "Downgrade"
    Assert-Equal (Get-ShortcutTarget $startMenuLink) $v1Exe "Downgrade Start menu shortcut"

    # As before the downgrade, let scanners release the freshly launched binaries.
    Wait-Until {
        (Get-ExeUsage $activeExe).Processes -eq 0 -and (Get-ExeUsage $v1Exe).Processes -eq 0
    } "Waiting for the smoke binaries to be idle before uninstall" -Consecutive 2
    # Uninstall removes every version and everything pointing at them.
    Invoke-Installer (Join-Path $root "uninstall.exe") @("/S", "_?=$root") "Uninstall"
    Assert-Missing (Join-Path $root "versions") "Uninstall"
    Assert-Exists (Join-Path $root "resources\licenses\old.txt") "Uninstall removed an unlisted file"
    Assert-Exists (Join-Path $root "unrelated.txt") "Uninstall removed a file it does not own"
    foreach ($link in @($startMenuLink, $desktopLink)) { Assert-Missing $link "Uninstall" }
    Assert-Missing $uninstallKey "Uninstall"
    if ($null -ne (Get-ItemProperty $runKey).PSObject.Properties[$product]) {
        throw "Uninstall left the autostart entry"
    }

    Write-Host "NSIS template, fresh install, migration, staging, downgrade and uninstall passed ($hostTarget)"
} finally {
    $env:CARGO_TARGET_DIR = $originalTargetDir
    # A failed step can leave a smoke app running, which locks the fixture.
    Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith($fixture) } | Stop-Process -Force
    Start-Sleep -Milliseconds 500
    Remove-SmokeInstallState
    # Only remove this invocation's uniquely named fixture under the temp directory.
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
