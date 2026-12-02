# Port build: CET v1.38.1 (Cyberpunk 2.5). Ports current GCO-native instrumentation, not the public standalone branch.
# Reconstructs CONTROL and PROFILER from the same upstream source and toolchain.
param(
    [string]$WorkRoot = "$env:USERPROFILE\Desktop\CET-Native-Profiler-Build-v2.11.0"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$CetCommit = "213151fa22c79182922a08a44e4a44d44739d1cd"
$ReleaseTime = "2026-10-26T01:28:00Z"
$XmakeVersion = "3.1.1"
$RequiredSDK = "10.0.26100.0"

function Require-Command([string]$Name) {
    if (!(Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' was not found in PATH."
    }
}

function Import-CmdEnvironment([string]$Command) {
    # Avoid cmd.exe /s quote-stripping edge cases with paths containing spaces.
    # The command is passed as a normal /d /c payload and VsDevCmd is invoked
    # through CALL with its path quoted.
    $payload = "$Command && set"
    $lines = & $env:ComSpec /d /c $payload
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to initialize MSVC environment."
    }

    foreach ($line in $lines) {
        $idx = $line.IndexOf("=")
        if ($idx -gt 0) {
            $name = $line.Substring(0, $idx)
            $value = $line.Substring($idx + 1)
            [Environment]::SetEnvironmentVariable($name, $value, "Process")
        }
    }
}

function Find-VsDevCmd {
    $roots = @(
        "${env:ProgramFiles}\Microsoft Visual Studio",
        "${env:ProgramFiles(x86)}\Microsoft Visual Studio"
    ) | Where-Object { $_ -and (Test-Path $_) }

    foreach ($root in $roots) {
        $candidates = Get-ChildItem $root -Recurse -File -Filter "VsDevCmd.bat" -ErrorAction SilentlyContinue |
            Sort-Object FullName

        foreach ($candidate in $candidates) {
            $instance = Split-Path (Split-Path (Split-Path $candidate.FullName -Parent) -Parent) -Parent
            $msvcRoot = Join-Path $instance "VC\Tools\MSVC"
            if (Test-Path $msvcRoot) {
                $match = Get-ChildItem $msvcRoot -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match "^14\.\d+\." } |
                    Sort-Object Name -Descending |
                    Select-Object -First 1
                if ($match) {
                    return [pscustomobject]@{
                        VsDevCmd = $candidate.FullName
                        Toolset = $match.Name
                        Instance = $instance
                    }
                }
            }
        }
    }

    return $null
}

function Find-BuiltASI([string]$Repo) {
    return Get-ChildItem -LiteralPath $Repo -Recurse -File -Filter "cyber_engine_tweaks.asi" |
        Where-Object { $_.FullName -match "\\build\\" } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
}

function Copy-BuildArtifacts([string]$Repo, [string]$Out, [string]$Stem) {
    $asi = Find-BuiltASI $Repo
    if (!$asi) {
        throw "Build completed but cyber_engine_tweaks.asi was not found."
    }

    Copy-Item $asi.FullName (Join-Path $Out "$Stem.asi") -Force

    $pdb = [IO.Path]::ChangeExtension($asi.FullName, ".pdb")
    if (Test-Path $pdb) {
        Copy-Item $pdb (Join-Path $Out "$Stem.pdb") -Force
    }
}

Require-Command git

Write-Host "Checking historical CET release toolchain..." -ForegroundColor Cyan
$vs = Find-VsDevCmd
if (!$vs) {
    throw @"
MSVC 14.44 was not found.

Install MSVC v143 C++ x64/x86 build tools and rerun this build.
"@
}

if (!(Test-Path "${env:ProgramFiles(x86)}\Windows Kits\10\Include\$RequiredSDK")) {
    throw "Windows SDK $RequiredSDK was not found."
}

$toolsetMajorMinor = ($vs.Toolset -split '\.')[0..1] -join '.'
Write-Host "Using Visual Studio instance: $($vs.Instance)"
Write-Host "Using MSVC toolset       : $($vs.Toolset)"

$vcBatch = $vs.VsDevCmd

# cmd.exe quoting is intentionally handled inside Import-CmdEnvironment.
# Passing a string that already begins with a quote caused cmd /s /c to see:
#   ""C:\Program Files\...
# and fail before VsDevCmd could run.
$vcCommand = "call `"$vcBatch`" -arch=x64 -host_arch=x64 -vcvars_ver=$toolsetMajorMinor >nul"
Import-CmdEnvironment $vcCommand

$cl = Get-Command cl.exe -ErrorAction Stop
$link = Get-Command link.exe -ErrorAction Stop
Write-Host "cl.exe   : $($cl.Source)"
Write-Host "link.exe : $($link.Source)"

# cl.exe writes its banner to STDERR and returns a non-zero exit code when
# invoked without a source file. With $ErrorActionPreference = "Stop",
# PowerShell turns that perfectly normal banner into NativeCommandError.
# Query the version through cmd.exe so we can inspect the text without
# treating cl.exe's diagnostic exit behavior as a build failure.
$clVersion = (& $env:ComSpec /d /c "cl.exe 2>&1" | Select-Object -First 2) -join " "
Write-Host "Compiler banner: $clVersion"
if ($clVersion -notmatch "19\.") {
    throw "MSVC environment activation failed: $clVersion"
}

$repo = Join-Path $WorkRoot "CyberEngineTweaks"
$histRepo = Join-Path $WorkRoot "xmake-repo-20261026"
$tools = Join-Path $WorkRoot "tools"
$out = Join-Path $PSScriptRoot "BUILD_OUTPUT"
$xmakeGlobal = Join-Path $WorkRoot "xmake-global"
$xmakePkgCache = Join-Path $WorkRoot "xmake-pkg-cache"
$xmakePkgInstall = Join-Path $WorkRoot "xmake-pkg-install"

foreach ($dir in @($WorkRoot, $tools)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
}

foreach ($dir in @($repo, $histRepo, $out, $xmakeGlobal, $xmakePkgCache, $xmakePkgInstall)) {
    if (Test-Path $dir) {
        Remove-Item $dir -Recurse -Force
    }
}
New-Item -ItemType Directory -Path $out -Force | Out-Null
New-Item -ItemType Directory -Path $xmakeGlobal -Force | Out-Null
New-Item -ItemType Directory -Path $xmakePkgCache -Force | Out-Null
New-Item -ItemType Directory -Path $xmakePkgInstall -Force | Out-Null

# Completely isolate this build from packages cached by xmake 3.0.9 / MSVC 19.51.
$env:XMAKE_GLOBALDIR = $xmakeGlobal
$env:XMAKE_PKG_CACHEDIR = $xmakePkgCache
$env:XMAKE_PKG_INSTALLDIR = $xmakePkgInstall

$xmake = Join-Path $tools "xmake-bundle-v$XmakeVersion.win64.exe"
if (!(Test-Path $xmake)) {
    $url = "https://github.com/xmake-io/xmake/releases/download/v$XmakeVersion/xmake-bundle-v$XmakeVersion.win64.exe"
    Write-Host "Downloading historical Xmake $XmakeVersion..."
    Invoke-WebRequest -Uri $url -OutFile $xmake
}

$xmakeBanner = (& $xmake --version 2>&1 | Select-Object -First 1)
Write-Host "Xmake: $xmakeBanner"
if ($xmakeBanner -notmatch ([regex]::Escape($XmakeVersion))) {
    throw "Expected Xmake $XmakeVersion."
}

Write-Host ""
Write-Host "Cloning xmake-repo history..."
git clone --filter=blob:none https://github.com/xmake-io/xmake-repo.git $histRepo
if ($LASTEXITCODE -ne 0) { throw "xmake-repo clone failed" }

Push-Location $histRepo
try {
    $histCommit = "f1df1c451f7721a81367bde49879d56c57d6feb3"
    if (!$histCommit) {
        throw "Could not resolve xmake-repo snapshot before $ReleaseTime"
    }
    git checkout --detach $histCommit
    if ($LASTEXITCODE -ne 0) { throw "Historical xmake-repo checkout failed" }
}
finally {
    Pop-Location
}
Write-Host "Historical xmake-repo commit: $histCommit"

Write-Host ""
Write-Host "Cloning official CET v1.38.1 source..."
git clone https://github.com/maximegmd/CyberEngineTweaks.git $repo
if ($LASTEXITCODE -ne 0) { throw "CET clone failed" }

Push-Location $repo
try {
    git checkout --detach $CetCommit
    if ($LASTEXITCODE -ne 0) { throw "CET commit checkout failed" }

    git submodule sync --recursive
    git submodule update --init --force --recursive
    if ($LASTEXITCODE -ne 0) { throw "CET submodule update failed" }

    & (Join-Path $PSScriptRoot "Patch-CET-HistoricalBuild.ps1") `
        -SourceRoot $repo `
        -HistoricalRepo $histRepo

    # CET 1.38.1 upstream uses set_xmakever("3.1"), which Xmake 3.1.1
    # rejects as a malformed (non-semver) version. Normalize only this
    # build-declaration token in the fetched CET source, not the release DLL.
    $cetXmakeFile = Join-Path $repo 'xmake.lua'
    $cetXmake = [IO.File]::ReadAllText($cetXmakeFile)
    $badXmakeVersion = 'set_xmakever("3.1")'
    if ($cetXmake.Split(@($badXmakeVersion), [StringSplitOptions]::None).Length -ne 2) {
        throw 'CET 1.38.1 xmake version declaration changed; review before building.'
    }
    [IO.File]::WriteAllText(
        $cetXmakeFile,
        $cetXmake.Replace($badXmakeVersion, 'set_xmakever("3.1.0")'),
        [Text.UTF8Encoding]::new($false))


    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "PHASE A: HISTORICAL CONTROL CET" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan

    # IMPORTANT: activating VsDevCmd alone is not enough. Xmake performs
    # its own Visual Studio discovery and, on this machine, auto-selects
    # Visual Studio 2026 with its newest 14.51 toolset. Explicitly pin the
    # MSVC toolset so Xmake and all Xmake-built dependencies use 14.44.
    & $xmake f -y -m release -p windows -a x64 `
        --vs_toolset=$toolsetMajorMinor `
        --vs_sdkver=$RequiredSDK
    if ($LASTEXITCODE -ne 0) { throw "historical CONTROL configure failed" }

    Write-Host ""
    Write-Host "Xmake configuration summary:" -ForegroundColor DarkCyan
    & $xmake show
    if ($LASTEXITCODE -ne 0) {
        Write-Host "xmake show returned a non-zero status; continuing to binary verification." -ForegroundColor Yellow
    }

    & $xmake -y
    if ($LASTEXITCODE -ne 0) { throw "historical CONTROL build failed" }

    Copy-BuildArtifacts $repo $out "cyber_engine_tweaks.CONTROL"

    $control = Join-Path $out "cyber_engine_tweaks.CONTROL.asi"
    $controlInfo = & (Join-Path $PSScriptRoot "Get-CETPEInfo.ps1") -Path $control
    $controlInfo | Format-List

    if ($controlInfo.Linker -ne $toolsetMajorMinor) {
        throw "CONTROL binary linker is $($controlInfo.Linker), expected $toolsetMajorMinor. Xmake did not honor the selected MSVC toolset; refusing to continue."
    }

    $controlVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($control)
    if ($controlVersion.FileMajorPart -ne 1 -or $controlVersion.FileMinorPart -ne 38 -or
        $controlVersion.FileBuildPart -ne 1) {
        throw "Unexpected CET 1.38.1 CONTROL version: $($controlVersion.FileVersion)"
    }
    Write-Host "CONTROL linker verified as $toolsetMajorMinor." -ForegroundColor Green

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "PHASE B: FULL CALLBACK PROFILER CET v2.16.1" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan

    # Rebuild the pinned LuaJIT dependency with a capture-gated internal
    # collector probe. The official CONTROL was compiled unmodified above.
    # No ambient package cache / globally installed LuaJIT is used.
    $recipe = Join-Path $histRepo 'packages\o\openrestry-luajit\xmake.lua'
    if (!(Test-Path -LiteralPath $recipe)) {
        throw "Pinned OpenResty LuaJIT recipe missing: $recipe"
    }
    $recipeText = [IO.File]::ReadAllText($recipe)
    $recipeAnchor = '        os.cp(path.join(package:scriptdir(), "port", "xmake.lua"), "xmake.lua")'
    if ($recipeText.Split(@($recipeAnchor), [StringSplitOptions]::None).Length -ne 2) {
        throw 'Pinned OpenResty LuaJIT install recipe changed; refusing GC patch.'
    }
    $patchScript = (Join-Path $PSScriptRoot 'Patch-LuaJIT-GC-Source.ps1').Replace('\','/')
    $installHook = '        os.execv("pwsh", {"-NoProfile", "-NonInteractive", "-File", "' + $patchScript + '", "-SourceRoot", os.curdir()})'
    $recipeText = $recipeText.Replace($recipeAnchor, $installHook + [Environment]::NewLine + $recipeAnchor)
    [IO.File]::WriteAllText($recipe, $recipeText, [Text.UTF8Encoding]::new($false))

    Write-Host "Rebuilding profiler-only OpenResty LuaJIT with collector instrumentation."
    & $xmake require -y --force openrestry-luajit
    if ($LASTEXITCODE -ne 0) { throw 'collector-probed LuaJIT package rebuild failed' }

    & (Join-Path $PSScriptRoot "Patch-CET-v1.37.1.ps1") -SourceRoot $repo
    if ($LASTEXITCODE -ne 0) { throw "profiler source patch failed" }

    & $xmake clean
    if ($LASTEXITCODE -ne 0) { throw "xmake clean failed" }

    & $xmake -y
    if ($LASTEXITCODE -ne 0) { throw "historical PROFILER build failed" }

    Copy-BuildArtifacts $repo $out "cyber_engine_tweaks.PROFILER"

    $profiler = Join-Path $out "cyber_engine_tweaks.PROFILER.asi"
    $profInfo = & (Join-Path $PSScriptRoot "Get-CETPEInfo.ps1") -Path $profiler
    if ($profInfo.Linker -ne $toolsetMajorMinor) {
        throw "PROFILER binary linker is $($profInfo.Linker), expected $toolsetMajorMinor."
    }

    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($profiler)
    if ($info.FileMajorPart -ne 2 -or $info.FileMinorPart -ne 16 -or
        $info.FileBuildPart -ne 1 -or $info.ProductVersion -ne '2.16.1' -or
        $info.FileDescription -ne 'G-CET Native Runtime Profiler (CET 1.38.1)') {
        throw "Compiled G-CET native VERSIONINFO mismatch: $($info.FileVersion), $($info.ProductVersion), $($info.FileDescription)"
    }
    Write-Host "Native VERSIONINFO verified: $($info.FileVersion) / $($info.ProductVersion)"

    Set-Content -LiteralPath (Join-Path $out "HISTORICAL_BUILD.txt") -Encoding UTF8 -Value @(
        "CET commit=$CetCommit",
        "Upstream CET version=1.38.1",
        "Official release workflow date=$ReleaseTime",
        "Xmake=$XmakeVersion",
        "xmake-repo commit=$histCommit",
        "MSVC toolset=$($vs.Toolset)",
        "Windows SDK=$RequiredSDK",
        "Control linker=$($controlInfo.Linker)",
        "Profiler linker=$($profInfo.Linker)"
    )

    Write-Host ""
    Write-Host "SUCCESS - HISTORICAL CONTROL + PROFILER CREATED" -ForegroundColor Green
    Write-Host "Control : $control"
    Write-Host "Profiler: $profiler"
    Write-Host ""
    Write-Host "TEST CONTROL FIRST. Do NOT install profiler until CONTROL passes overlay test." -ForegroundColor Yellow
}
finally {
    Pop-Location
}
