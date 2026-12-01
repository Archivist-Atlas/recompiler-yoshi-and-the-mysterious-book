# Yoshi and the Mysterious Book (pcdinobuds / yoshi4pc) installer for Windows (driven by NUP Studio)
param(
    [string]$Nup = "",
    [string]$Dir = "",
    [string]$ShortcutName = "Yoshi and the Mysterious Book",
    [string]$IconPath = "",
    [string]$LauncherUiPath = "",
    [switch]$NoDesktopShortcut
)

$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}
function Say($msg) { Write-Host "[Yoshi-Recomp] $msg" -ForegroundColor Cyan }

if (-not $Nup -or -not (Test-Path -LiteralPath $Nup)) {
    Say "error: missing .nup file or game folder: $Nup"
    exit 1
}
if (-not $Dir) {
    $Dir = Join-Path $env:LOCALAPPDATA "Switch2Recomp\Yoshi and the Mysterious Book"
}
$Dir = [System.IO.Path]::GetFullPath($Dir)
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
Say "installing into $Dir"

$source = $PSScriptRoot
$globalMsysInstaller = Join-Path $source "..\..\install_msys2.ps1"
$clang64Prefix = "C:\msys64\clang64"
$clang64Bin = Join-Path $clang64Prefix "bin"

if (-not (Test-Path -LiteralPath (Join-Path $clang64Bin "clang.exe")) -or
    -not (Test-Path -LiteralPath (Join-Path $clang64Bin "ninja.exe")) -or
    -not (Test-Path -LiteralPath (Join-Path $clang64Bin "python.exe")) -or
    -not (Test-Path -LiteralPath (Join-Path $clang64Prefix "include\SDL3\SDL.h")) -or
    -not (Test-Path -LiteralPath (Join-Path $clang64Prefix "include\vpx\vpx_decoder.h")) -or
    -not (Test-Path -LiteralPath (Join-Path $clang64Prefix "include\vma\vk_mem_alloc.h"))) {
    if (-not (Test-Path -LiteralPath $globalMsysInstaller)) {
        Say "error: MSYS2 missing and global installer not found: $globalMsysInstaller"
        exit 1
    }
    & $globalMsysInstaller -Msys "C:\msys64"
    if ($LASTEXITCODE -ne 0) {
        Say "MSYS2 installation cancelled or failed; stopping recompilation."
        exit 1
    }
}

$pyExe = Join-Path $clang64Bin "python.exe"
$xlateExe = Join-Path $source "bin\totk_xlate.exe"
$xlateId = Join-Path $source "bin\totk_xlate.id"
$ninjaExe = Join-Path $clang64Bin "ninja.exe"
foreach ($req in @($pyExe, $xlateExe, $xlateId, (Join-Path $clang64Bin "clang.exe"), $ninjaExe)) {
    if (-not (Test-Path -LiteralPath $req)) {
        Say "error: required component missing: $req"
        exit 1
    }
}

$env:PATH = "$clang64Bin;" + $env:PATH
$env:CLANG64_PREFIX = "C:/msys64/clang64"
$env:PYTHONUTF8 = "1"
$env:PYTHONUNBUFFERED = "1"
$env:PYTHON_JIT = "0"

# Pin to E-cores on Intel 13th/14th-gen for heavy Python/C codegen stability
$proc = [System.Diagnostics.Process]::GetCurrentProcess()
$jobs = [Math]::Max(1, [Math]::Min([Environment]::ProcessorCount, 12))
try {
    $cpuName = (Get-CimInstance Win32_Processor | Select-Object -First 1 -ExpandProperty Name)
    if ($cpuName -match 'Intel.*1[34]\d{3}' -and [Environment]::ProcessorCount -gt 16) {
        $eCoreMask = [int64]0
        for ($c = 16; $c -lt [Math]::Min(63, [Environment]::ProcessorCount); $c++) {
            $eCoreMask = $eCoreMask -bor ([int64]1 -shl $c)
        }
        if ($eCoreMask -gt 0) {
            Say "detected ${cpuName}: pinning codegen & build to E-cores for stability"
            $proc.ProcessorAffinity = [IntPtr]$eCoreMask
            $jobs = [Math]::Max(1, [Math]::Min([Environment]::ProcessorCount - 16, 12))
        }
    }
} catch {}

# ---- Global Saves folder (<ParentDir>\Saves\<GameFolderName>) ----
$parentInstallDir = Split-Path -Parent $Dir
$globalSavesRoot = Join-Path $parentInstallDir "Saves"
$globalSaveDir = Join-Path $globalSavesRoot (Split-Path -Leaf $Dir)
New-Item -ItemType Directory -Force -Path $globalSaveDir | Out-Null

$legacyProfileDir = Join-Path $Dir "profile"
if ((Test-Path -LiteralPath $legacyProfileDir) -and -not (Get-ChildItem -LiteralPath $globalSaveDir -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
    Say "migrating existing saves into global folder: $globalSaveDir"
    Copy-Item -Path (Join-Path $legacyProfileDir "*") -Destination $globalSaveDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- 1. Prepare ExeFS & packed RomFS (supports both .nup and extracted source folder) ----
$workRoot = Join-Path $Dir "_work"
$exefsDir = Join-Path $Dir "exefs"
$romfsDir = Join-Path $Dir "romfs"
New-Item -ItemType Directory -Force -Path $workRoot | Out-Null

$resolvedRomPath = $Nup
if (-not (Test-Path -LiteralPath (Join-Path $exefsDir "main")) -or -not (Test-Path -LiteralPath (Join-Path $romfsDir "romfs.bin"))) {
    if (Test-Path -LiteralPath $Nup -PathType Container) {
        $dumpRoot = $Nup
        $updatesDir = Join-Path $Nup "updates"
        if (Test-Path -LiteralPath $updatesDir -PathType Container) {
            $bestUpd = Get-ChildItem -LiteralPath $updatesDir -Directory |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "exefs\main") } |
                Sort-Object { if ($_.Name -match '^\d+$') { [int64]$_.Name } else { -1 } } -Descending |
                Select-Object -First 1
            if ($bestUpd) {
                Say "detected update folder: $($bestUpd.FullName)"
                $dumpRoot = $bestUpd.FullName
                $resolvedRomPath = $bestUpd.FullName
            }
        }
        $srcExefs = if (Test-Path -LiteralPath (Join-Path $dumpRoot "exefs\main")) { Join-Path $dumpRoot "exefs" } else { $dumpRoot }
        $srcRomfs = Join-Path $dumpRoot "romfs"
        if (-not (Test-Path -LiteralPath (Join-Path $srcExefs "main")) -or -not (Test-Path -LiteralPath $srcRomfs)) {
            Say "error: folder must contain exefs/main and romfs/: $dumpRoot"; exit 1
        }
        Say "copying ExeFS and preparing packed RomFS from folder..."
        if (Test-Path -LiteralPath $exefsDir) { Remove-Item -Recurse -Force $exefsDir }
        if (Test-Path -LiteralPath $romfsDir) { Remove-Item -Recurse -Force $romfsDir }
        Copy-Item -LiteralPath $srcExefs -Destination $exefsDir -Recurse -Force
        if ((Test-Path -LiteralPath (Join-Path $srcRomfs "romfs.bin")) -and (Test-Path -LiteralPath (Join-Path $srcRomfs "index.json"))) {
            Copy-Item -LiteralPath $srcRomfs -Destination $romfsDir -Recurse -Force
        } else {
            New-Item -ItemType Directory -Force -Path $romfsDir | Out-Null
            & $pyExe (Join-Path $source "tools\dkb_pack_romfs.py") --dir $srcRomfs --out $romfsDir
            if ($LASTEXITCODE -ne 0) { Say "dkb_pack_romfs.py failed"; exit 1 }
        }
    } else {
        Say "extracting ExeFS and packing RomFS from .nup..."
        $extractTmp = Join-Path $workRoot "extracted"
        if (Test-Path -LiteralPath $extractTmp) { Remove-Item -Recurse -Force $extractTmp }
        & $pyExe (Join-Path $source "tools\extract_nup.py") $Nup --select latest --pack --out $extractTmp
        if ($LASTEXITCODE -ne 0) { Say "extract_nup.py failed"; exit 1 }
        if (Test-Path -LiteralPath $exefsDir) { Remove-Item -Recurse -Force $exefsDir }
        if (Test-Path -LiteralPath $romfsDir) { Remove-Item -Recurse -Force $romfsDir }
        Move-Item -LiteralPath (Join-Path $extractTmp "exefs") -Destination $exefsDir -Force
        Move-Item -LiteralPath (Join-Path $extractTmp "romfs") -Destination $romfsDir -Force
    }
}

# Force clean rebuild if ExeFS main changed
$mainSha = (Get-FileHash -LiteralPath (Join-Path $exefsDir "main") -Algorithm SHA256).Hash.ToLowerInvariant()
$builtMarker = Join-Path $Dir ".built_main_sha256"
$prevSha = if (Test-Path -LiteralPath $builtMarker) { (Get-Content -LiteralPath $builtMarker -Raw).Trim().ToLowerInvariant() } else { "" }
if ($prevSha -ne $mainSha) {
    foreach ($oldItem in @((Join-Path $Dir "yoshi.exe"), (Join-Path $Dir "romfs-index.bin"), (Join-Path $Dir "shader-cache"), (Join-Path $Dir "shader-prepared.bin"), $workRoot)) {
        if (Test-Path -LiteralPath $oldItem) { Remove-Item -Recurse -Force -LiteralPath $oldItem -ErrorAction SilentlyContinue }
    }
    New-Item -ItemType Directory -Force -Path $workRoot | Out-Null
}

# Identify ExeFS version record (match tools/data/expected-yoshi131072.json or generate custom record)
$expectedJson = Join-Path $workRoot "expected-yoshi.json"
& $pyExe -c "
import hashlib, json, sys
from pathlib import Path
exefs = Path(sys.argv[1])
data_dir = Path(sys.argv[2])
out_path = Path(sys.argv[3])
files = ('main', 'main.npdm', 'rtld', 'sdk', 'subsdk0', 'subsdk1', 'subsdk2')
hashes = {n: hashlib.sha256((exefs / n).read_bytes()).hexdigest() for n in files if (exefs / n).is_file()}
rec = None
for cand in sorted(data_dir.glob('expected-yoshi*.json')):
    d = json.loads(cand.read_text(encoding='utf-8'))
    if d.get('exefs_sha256') == hashes:
        rec = {k: v for k, v in d.items() if k != '_comment'}
        break
if rec is None:
    rec = {'title_id': '0400245021D2C000', 'display_version': 'custom', 'title_version': 0, 'exefs_sha256': hashes}
out_path.write_text(json.dumps(rec, indent=2) + '\n', encoding='utf-8')
print('detected version:', rec.get('display_version'))
" $exefsDir (Join-Path $source "tools\data") $expectedJson
if ($LASTEXITCODE -ne 0) { Say "failed to inspect ExeFS hashes"; exit 1 }

# Detect all present liftable modules (main, subsdk*, sdk)
$modList = @()
foreach ($m in @("main", "subsdk0", "subsdk1", "subsdk2", "sdk")) {
    if (Test-Path -LiteralPath (Join-Path $exefsDir $m)) { $modList += $m }
}
$modulesArg = ($modList -join ",")
Say "liftable modules: $modulesArg"

# ---- 2. Lift ARM64 ExeFS modules to C ----
$genDir = Join-Path $workRoot "gen"
$needLift = -not (Test-Path -LiteralPath (Join-Path $genDir "layout.json"))
foreach ($m in $modList) {
    if (-not (Test-Path -LiteralPath (Join-Path $genDir "$m\manifest.json"))) { $needLift = $true }
}
if ($needLift) {
    Say "lifting ARM64 code ($modulesArg) to C..."
    New-Item -ItemType Directory -Force -Path $genDir | Out-Null
    & $pyExe (Join-Path $source "recomp\gen.py") --exefs $exefsDir --out $genDir --modules $modulesArg --jobs $jobs
    if ($LASTEXITCODE -ne 0) { Say "recomp/gen.py failed"; exit 1 }
}

# ---- 3. Compile native Windows executable (yoshi.exe) ----
$buildDir = Join-Path $workRoot "build"
$yoshiExe = Join-Path $Dir "yoshi.exe"
if (-not (Test-Path -LiteralPath $yoshiExe)) {
    Say "compiling yoshi.exe with Clang64 + Ninja..."
    New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
    & $pyExe (Join-Path $source "tools\build_game.py") `
        --version yoshi131072 `
        --expected $expectedJson `
        --gen $genDir `
        --out $buildDir `
        --modules $modulesArg `
        --exefs $exefsDir `
        --romfs $romfsDir `
        --profile $globalSaveDir `
        --ninja $ninjaExe `
        --jobs $jobs `
        --full-build
    if ($LASTEXITCODE -ne 0) { Say "build_game.py failed"; exit 1 }

    Copy-Item -LiteralPath (Join-Path $buildDir "yoshi.exe") -Destination $yoshiExe -Force
    Copy-Item -LiteralPath (Join-Path $buildDir "romfs-index.bin") -Destination (Join-Path $Dir "romfs-index.bin") -Force
    [System.IO.File]::WriteAllText($builtMarker, $mainSha, (New-Object System.Text.UTF8Encoding($false)))
}

# Copy required runtime DLLs and shader translator next to yoshi.exe
foreach ($dll in @("SDL3.dll", "libiconv-2.dll", "libopus-0.dll")) {
    $dllSrc = Join-Path $clang64Bin $dll
    if (Test-Path -LiteralPath $dllSrc) {
        Copy-Item -LiteralPath $dllSrc -Destination (Join-Path $Dir $dll) -Force
    }
}
Copy-Item -LiteralPath $xlateExe -Destination (Join-Path $Dir "totk_xlate.exe") -Force
Copy-Item -LiteralPath $xlateId -Destination (Join-Path $Dir "totk_xlate.id") -Force

# ---- 4. Pre-launch UI, config, shortcuts & Windows uninstaller ----
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$repoRoot = Resolve-Path (Join-Path $source "..\..\..")
$launcherUiSrc = $LauncherUiPath
if (-not $launcherUiSrc -or -not (Test-Path -LiteralPath $launcherUiSrc)) {
    $toolsExe = Join-Path $repoRoot "tools\game_launcher.exe"
    $exeCand = Join-Path $repoRoot "game_launcher.exe"
    if (Test-Path -LiteralPath $toolsExe) { $launcherUiSrc = $toolsExe }
    elseif (Test-Path -LiteralPath $exeCand) { $launcherUiSrc = $exeCand }
    else { $launcherUiSrc = Join-Path $repoRoot "src\game_launcher.py" }
}
$isLauncherExe = $launcherUiSrc -match "\.exe$"
$launcherUiDst = Join-Path $Dir $(if ($isLauncherExe) { "game_launcher.exe" } else { "game_launcher.py" })
if (Test-Path -LiteralPath $launcherUiSrc) {
    Copy-Item -LiteralPath $launcherUiSrc -Destination $launcherUiDst -Force
}

$launchConfigPath = Join-Path $Dir "launch_options.json"
$tplPath = Join-Path $source "launch_options_template.json"
if (Test-Path -LiteralPath $tplPath) {
    $tpl = Get-Content -LiteralPath $tplPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $tpl | Add-Member -NotePropertyName "working_dir" -NotePropertyValue $Dir -Force
    $tpl | Add-Member -NotePropertyName "rom_path" -NotePropertyValue $resolvedRomPath -Force
    $tpl | Add-Member -NotePropertyName "command" -NotePropertyValue @($yoshiExe) -Force
    if (-not $tpl.env) {
        $tpl | Add-Member -NotePropertyName "env" -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $tpl.env | Add-Member -NotePropertyName "TOTK_PROFILE_DIR" -NotePropertyValue $globalSaveDir -Force
    $tpl.env | Add-Member -NotePropertyName "YOSHI_PROFILE_DIR" -NotePropertyValue $globalSaveDir -Force
    [System.IO.File]::WriteAllText($launchConfigPath, ($tpl | ConvertTo-Json -Depth 10), $utf8NoBom)
}

$iconSrc = $IconPath
if (-not $iconSrc -or -not (Test-Path -LiteralPath $iconSrc)) {
    $iconSrc = Join-Path $source "game_icon.ico"
}
$iconDst = Join-Path $Dir "game_icon.ico"
if (Test-Path -LiteralPath $iconSrc) {
    Copy-Item -LiteralPath $iconSrc -Destination $iconDst -Force
}
$pngSrc = Join-Path $source "game_icon.png"
$pngDst = Join-Path $Dir "game_icon.png"
if (Test-Path -LiteralPath $pngSrc) {
    Copy-Item -LiteralPath $pngSrc -Destination $pngDst -Force
}

$runner = Join-Path $Dir "yoshi.cmd"
if ($isLauncherExe -and (Test-Path -LiteralPath $launcherUiDst) -and (Test-Path -LiteralPath $launchConfigPath)) {
    $cmdText = @"
@echo off
chcp 65001 >nul
cd /d "%~dp0"
"%~dp0game_launcher.exe" --config "%~dp0launch_options.json" %*
"@
} else {
    $cmdText = @"
@echo off
chcp 65001 >nul
cd /d "%~dp0"
set "TOTK_PROFILE_DIR=$globalSaveDir"
set "YOSHI_PROFILE_DIR=$globalSaveDir"
set "TOTK_FULLSCREEN=0"
set "TOTK_WINDOW_MODE=windowed"
set "TOTK_WINDOW_SIZE=1280x720"
"%~dp0yoshi.exe" %*
"@
}
[System.IO.File]::WriteAllText($runner, $cmdText, $utf8NoBom)

$safeShortcutName = ($ShortcutName -replace '[<>:"/\\|?*]+', ' -').Trim()
if (-not $safeShortcutName) { $safeShortcutName = "Yoshi and the Mysterious Book" }

$startMenuPrograms = [Environment]::GetFolderPath("Programs")
$shortcutDirs = @((Join-Path $startMenuPrograms $safeShortcutName))
if (-not $NoDesktopShortcut) {
    $shortcutDirs += [Environment]::GetFolderPath("Desktop")
}

$wsh = New-Object -ComObject WScript.Shell
foreach ($sdir in $shortcutDirs) {
    New-Item -ItemType Directory -Force -Path $sdir | Out-Null
    $linkPath = Join-Path $sdir "$safeShortcutName.lnk"
    $link = $wsh.CreateShortcut($linkPath)
    if ($isLauncherExe -and (Test-Path -LiteralPath $launcherUiDst) -and (Test-Path -LiteralPath $launchConfigPath)) {
        $link.TargetPath = $launcherUiDst
        $link.Arguments = "--config `"$launchConfigPath`""
    } else {
        $link.TargetPath = $runner
    }
    $link.WorkingDirectory = $Dir
    $link.Description = "$safeShortcutName - Native PC port (F11 Fullscreen)"
    if (Test-Path -LiteralPath $iconDst) { $link.IconLocation = "$iconDst,0" }
    $link.Save()
}

# ---- 5. Clean up temporary build files ----
Say "cleaning up temporary build files in $Dir..."
if (Test-Path -LiteralPath $workRoot) {
    Remove-Item -Recurse -Force $workRoot -ErrorAction SilentlyContinue
}

# ---- 6. Register in Windows Installed Apps + create uninstaller (never deletes ROM or saves) ----
$uninstKeyName = "Switch2Recomp_" + ($safeShortcutName -replace '[^A-Za-z0-9_-]', '_')
$uninstRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$uninstKeyName"
$uninstPs1 = Join-Path $Dir "uninstall.ps1"
$desktopLnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "$safeShortcutName.lnk"
$startMenuDir = Join-Path ([Environment]::GetFolderPath("Programs")) $safeShortcutName
$eAcute = [char]0x00E9
$uninstScript = @"
Add-Type -AssemblyName System.Windows.Forms
`$res = [System.Windows.Forms.MessageBox]::Show(
    "Voulez-vous d${eAcute}sinstaller $safeShortcutName ?``n``nLe dossier d'installation et les raccourcis seront supprim${eAcute}s.``nVotre fichier ROM (.nup) et vos sauvegardes ne seront PAS supprim${eAcute}s.",
    "D${eAcute}sinstaller $safeShortcutName",
    [System.Windows.Forms.MessageBoxButtons]::YesNo,
    [System.Windows.Forms.MessageBoxIcon]::Question
)
if (`$res -ne [System.Windows.Forms.DialogResult]::Yes) { exit 0 }
if (Test-Path -LiteralPath "$desktopLnk") { Remove-Item -LiteralPath "$desktopLnk" -Force -ErrorAction SilentlyContinue }
if (Test-Path -LiteralPath "$startMenuDir") { Remove-Item -LiteralPath "$startMenuDir" -Recurse -Force -ErrorAction SilentlyContinue }
if (Test-Path -LiteralPath "$uninstRegPath") {
    Remove-Item -LiteralPath "$uninstRegPath" -Recurse -Force -ErrorAction SilentlyContinue
}
Set-Location `$env:TEMP
Start-Process -FilePath "cmd.exe" -ArgumentList "/c timeout /t 1 /nobreak >nul & rmdir /s /q ``"$Dir``"" -WindowStyle Hidden
"@
[System.IO.File]::WriteAllText($uninstPs1, $uninstScript, (New-Object System.Text.UTF8Encoding($true)))

$sizeKb = [int](((Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum) / 1KB)
New-Item -Path $uninstRegPath -Force | Out-Null
Set-ItemProperty -Path $uninstRegPath -Name "DisplayName" -Value $safeShortcutName
Set-ItemProperty -Path $uninstRegPath -Name "Publisher" -Value "Switch2Recomp (NUP Studio)"
Set-ItemProperty -Path $uninstRegPath -Name "InstallLocation" -Value $Dir
if (Test-Path -LiteralPath $iconDst) { Set-ItemProperty -Path $uninstRegPath -Name "DisplayIcon" -Value "$iconDst,0" }
$uninstCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$uninstPs1`""
Set-ItemProperty -Path $uninstRegPath -Name "UninstallString" -Value $uninstCmd
Set-ItemProperty -Path $uninstRegPath -Name "QuietUninstallString" -Value $uninstCmd
Set-ItemProperty -Path $uninstRegPath -Name "NoModify" -Value 1 -Type DWord
Set-ItemProperty -Path $uninstRegPath -Name "NoRepair" -Value 1 -Type DWord
Set-ItemProperty -Path $uninstRegPath -Name "EstimatedSize" -Value $sizeKb -Type DWord

Say "installed. Start the game from the Start menu or the desktop shortcut (windowed 720p by default, F11 for fullscreen)."
