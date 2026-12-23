# Builds, installs and starts my nvim fork without touching the
# nvim that is installed under C:\Program Files\Neovim. Both read the same config.
# On Linux: run-custom-nvim.sh
#
# It is installed in %LOCALAPPDATA%\nvim-fork, where the PowerShell profile (`vim`)
# and wezterm's nvim_server.lua look for it.
#
# Usage examples:
#
# start the installed fork, with or without files:
# .\run-custom-nvim.ps1
# .\run-custom-nvim.ps1 notes.txt src\main.c
#
# build and install, then start it:
# .\run-custom-nvim.ps1 -Build
#
# build and install only:
# .\run-custom-nvim.ps1 -Build -NoRun
#
# build a checkout in another directory (positional or named):
# .\run-custom-nvim.ps1 C:\src\neovim -Build
# .\run-custom-nvim.ps1 -Path C:\src\neovim -Build
#
# build the dependencies again, although they are there:
# .\run-custom-nvim.ps1 -Build -Deps -NoRun
#
# pass options on to nvim (after --):
# .\run-custom-nvim.ps1 -- --clean notes.txt
#
# print the equivalent commands instead of running anything:
# .\run-custom-nvim.ps1 -Build -ShowCmd
#
# print this help and exit (help / -h / --help, any casing):
# .\run-custom-nvim.ps1 help
# .\run-custom-nvim.ps1 -Help

param(
    # Files (and, after --, options) for nvim. A first one that is a neovim
    # checkout is the -Path
    [Parameter(Position = 0, ValueFromRemainingArguments)]
    [string[]]$Files = @(),

    # neovim checkout to build; default: where this script is
    [string]$Path,

    # Build the dependencies (when needed) and nvim, and install it
    [switch]$Build,

    # Build the dependencies even when they are up to date
    [switch]$Deps,

    # Build only; don't start nvim afterwards
    [switch]$NoRun,

    # Print the commands this run would execute instead of executing them
    [switch]$ShowCmd,

    # Print usage information and exit
    [Alias('h')]
    [switch]$Help
)

function Write-Ok      ([string]$m) { Write-Host $m -ForegroundColor Green }
function Write-Err     ([string]$m) { Write-Host $m -ForegroundColor Red }
function Write-Warn    ([string]$m) { Write-Host $m -ForegroundColor DarkYellow }
function Write-Info    ([string]$m) { Write-Host $m -ForegroundColor Cyan }
function Write-InfoAlt ([string]$m) { Write-Host $m -ForegroundColor Magenta }

# Only a checkout with the fast start has it (master and fast-start; not upstream's branches)
$FastStartFile = 'runtime\lua\vim\_core\loader_bundle.lua'
$ZigVersion = '0.17'
# The profile and ~/.wezterm/nvim_server.lua look exactly here
$InstallDir = Join-Path $env:LOCALAPPDATA 'nvim-fork'
$ExePath = Join-Path $InstallDir 'bin\nvim.exe'
# Build trees of their own: .deps and build may be another version's
$BuildRoot = 'build-fast-start'
$BuildType = 'Release'
$DepsList = 'cmake.deps\deps.txt'
$VsArch = 'x64'
# A running nvim locks its exe and dlls: they are renamed to this and deleted by a later build
$AsideSuffix = '.locked-old'
# The files an install wrote: cmake lists them in the build tree, and a copy goes into the install
$ManifestName = 'install_manifest.txt'
$InstalledManifest = Join-Path $InstallDir $ManifestName

$HelpTokens = @('help', '-help', '--help', '/help', 'h', '-h', '--h', '/h', '/?', '-?')

function Show-Help {
    Write-InfoAlt 'run-custom-nvim.ps1 - build, install and start my nvim fork'
    Write-Host ''
    Write-Host 'The fork starts faster than the installed nvim, which is left alone.'
    Write-Host "It is installed in $InstallDir, where the PowerShell"
    Write-Host 'profile (`vim`) and wezterm look for it.'
    Write-Host ''
    Write-Info 'Usage:'
    Write-Host '  .\run-custom-nvim.ps1 [[-Path] <dir>] [-Build] [-Deps] [-NoRun] [-ShowCmd] [<file> ...] [-- <nvim args>]'
    Write-Host ''
    Write-Info 'Options:'
    Write-Host '  -Path <dir>       neovim checkout to build; also accepted as the first argument'
    Write-Host "                    (default: $PSScriptRoot)"
    Write-Host '  -Build            build the dependencies (when needed) and nvim, and install it'
    Write-Host '  -Deps             with -Build: build the dependencies again'
    Write-Host '  -NoRun            build only; do not start nvim afterwards'
    Write-Host '  -ShowCmd          print the equivalent commands instead of running them'
    Write-Host '  -Help, -h, help   show this help'
    Write-Host ''
    Write-Info 'Examples:'
    Write-Host '  .\run-custom-nvim.ps1 notes.txt             start the installed fork'
    Write-Host '  .\run-custom-nvim.ps1 -Build                build, install, start'
    Write-Host '  .\run-custom-nvim.ps1 -Build -NoRun         build and install only'
    Write-Host '  .\run-custom-nvim.ps1 C:\src\neovim -Build  another checkout'
    Write-Host '  .\run-custom-nvim.ps1 -- --clean notes.txt  options for nvim'
    Write-Host '  .\run-custom-nvim.ps1 -Build -ShowCmd       print, do not execute'
    Write-Host ''
    Write-Warn 'Notes:'
    Write-Warn "  The build trees are $BuildRoot\deps and $BuildRoot\nvim in the checkout; .deps and"
    Write-Warn '  build are not used. The first build downloads the dependencies.'
    Write-Warn "  Building needs cmake, ninja, zig $ZigVersion (for libghostty) and Visual Studio (C++ workload);"
    Write-Warn '  any shell will do.'
    Write-Warn '  An nvim of the fork that is running keeps the old build until it is restarted.'
    Write-Warn '  Files of the previous install that the new one no longer has are deleted; your own are kept.'
    Write-Warn "  To remove the fork (vim uses the servers again): Remove-Item -Recurse $InstallDir"
}

if ($Help -or ($Files.Count -and $HelpTokens -contains $Files[0])) {
    Show-Help
    return
}

function Test-Checkout([string]$dir) { Test-Path -LiteralPath (Join-Path $dir $DepsList) -PathType Leaf }

if (-not $Path -and $Files.Count -and (Test-Checkout $Files[0])) {
    $Path = $Files[0]
    $Files = @($Files | Select-Object -Skip 1)
}
if (-not $Path) { $Path = $PSScriptRoot }
$RepoPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

$DepsDir = Join-Path $RepoPath "$BuildRoot\deps"
$BuildDir = Join-Path $RepoPath "$BuildRoot\nvim"
$BuildManifest = Join-Path $BuildDir $ManifestName
# Written after a complete build of the dependencies: the hash of deps.txt they were built from
$DepsStamp = Join-Path $DepsDir 'built-from.sha256'

$DepsConfigure = @('-S', (Join-Path $RepoPath 'cmake.deps'), '-B', $DepsDir, '-G', 'Ninja', '-D', "CMAKE_BUILD_TYPE=$BuildType")
$DepsBuild = @('--build', $DepsDir)
# From scratch: a failed step (LuaJIT's batch file reports success) may count as built
if ($Deps) { $DepsBuild += '--clean-first' }
$NvimConfigure = @('-S', $RepoPath, '-B', $BuildDir, '-G', 'Ninja', '-D', "CMAKE_BUILD_TYPE=$BuildType",
    '-D', "DEPS_PREFIX=$(Join-Path $DepsDir 'usr')")
$NvimBuild = @('--build', $BuildDir)
$NvimInstall = @('--install', $BuildDir, '--prefix', $InstallDir)

function Get-DepsHash { (Get-FileHash -LiteralPath (Join-Path $RepoPath $DepsList) -Algorithm SHA256).Hash }

function Test-DepsNeeded {
    if ($Deps -or -not (Test-Path -LiteralPath $DepsStamp)) { return $true }
    return (Get-Content -LiteralPath $DepsStamp -TotalCount 1) -ne (Get-DepsHash)
}

function Find-VsDevCmd {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return $null }
    $install = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $install) { return $null }
    $bat = Join-Path @($install)[0] 'Common7\Tools\VsDevCmd.bat'
    if (Test-Path -LiteralPath $bat) { return $bat }
}

if ($ShowCmd) {
    $origin = '# equivalent of: .\run-custom-nvim.ps1'
    foreach ($name in 'Build', 'Deps', 'NoRun') { if ((Get-Variable $name -ValueOnly)) { $origin += " -$name" } }
    if ($RepoPath -ne $PSScriptRoot) { $origin += " -Path '$RepoPath'" }
    if ($Files.Count) { $origin += " $($Files -join ' ')" }
    Write-InfoAlt $origin
    function Show-CMake([string[]]$words) { Write-Host "cmake $(($words | ForEach-Object { if ($_ -match '^-{1,2}[A-Za-z-]+$') { $_ } else { "'$_'" } }) -join ' ')" }
    if ($Build) {
        if (-not (Get-Command cl -ErrorAction SilentlyContinue)) {
            Write-Host "# the Visual Studio environment, for this shell"
            Write-Host "cmd /c '`"$(Find-VsDevCmd)`" -arch=$VsArch -host_arch=$VsArch -no_logo >nul 2>nul && set' | ForEach-Object { `$n, `$v = `$_ -split '=', 2; if (`$n) { Set-Item -LiteralPath `"Env:`$n`" `$v } }"
        }
        Write-Host "`$env:CC = 'cl'"
        if ($env:NoDefaultCurrentDirectoryInExePath) { Write-Host 'Remove-Item Env:NoDefaultCurrentDirectoryInExePath' }
        if (Test-DepsNeeded) {
            Show-CMake $DepsConfigure
            Show-CMake $DepsBuild
            Write-Host "(Get-FileHash '$(Join-Path $RepoPath $DepsList)').Hash | Set-Content '$DepsStamp'"
        }
        else { Write-Host '# the dependencies are up to date' }
        Show-CMake $NvimConfigure
        Show-CMake $NvimBuild
        Write-Host "# when the fork is running: Rename-Item '$ExePath' 'nvim.exe$AsideSuffix' (and the dlls it has loaded)"
        Write-Host '# files of the previous install that the new one no longer has are deleted'
        Write-Host "`$list = { Get-Content `$args -Encoding UTF8 -ErrorAction SilentlyContinue | ForEach-Object { `$_ -replace '[\\/]+', '\' } | Where-Object { `$_ -like '$InstallDir\*' } }"
        Write-Host "`$old = & `$list '$InstalledManifest' '$BuildManifest'"
        Show-CMake $NvimInstall
        Write-Host "`$new = & `$list '$BuildManifest'"
        Write-Host "if (`$new) { `$old | Where-Object { `$_ -notin `$new } | Remove-Item -ErrorAction SilentlyContinue; `$new | Set-Content '$InstalledManifest' -Encoding UTF8 }"
    }
    if (-not $NoRun) { Write-Host "& '$ExePath' $(($Files | ForEach-Object { "'$_'" }) -join ' ')" }
    return
}

# Loads the Visual Studio environment into this process when cl is missing
function Import-VsEnvironment {
    if (Get-Command cl -ErrorAction SilentlyContinue) { return $true }
    $bat = Find-VsDevCmd
    if (-not $bat) {
        Write-Err 'Visual Studio with the C++ workload was not found.'
        Write-Warn 'Install it (winget install Microsoft.VisualStudio.Community, workload "Desktop development with C++").'
        return $false
    }
    Write-Info "Visual Studio environment: $bat"
    foreach ($line in (& cmd.exe /c "`"$bat`" -arch=$VsArch -host_arch=$VsArch -no_logo >nul 2>nul && set")) {
        $name, $value = $line -split '=', 2
        if ($name -and [Environment]::GetEnvironmentVariable($name) -cne $value) { [Environment]::SetEnvironmentVariable($name, $value) }
    }
    return [bool](Get-Command cl -ErrorAction SilentlyContinue)
}

function Invoke-CMake([string]$what, [string[]]$words) {
    Write-Info "$what ..."
    & cmake @words | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$what failed (cmake exit code $LASTEXITCODE)" }
}

# Windows refuses to overwrite an exe or dll that is in use, but allows renaming it
function Move-LockedAside {
    $moved = @()
    # Per run: an nvim left open since an earlier build still holds the files that one renamed
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    if (-not (Test-Path -LiteralPath $InstallDir)) { return $moved }
    $binaries = @(Get-ChildItem -LiteralPath $InstallDir -Recurse -File | Where-Object { $_.Name -match "\.(exe|dll|so)$" })
    foreach ($file in $binaries) {
        try { [System.IO.File]::Open($file.FullName, 'Open', 'ReadWrite', 'None').Dispose() }
        catch {
            $aside = "$($file.FullName).$stamp$AsideSuffix"
            Move-Item -LiteralPath $file.FullName -Destination $aside -Force -ErrorAction Stop
            $moved += @{ From = $file.FullName; To = $aside }
        }
    }
    return $moved
}

function Remove-OldAside {
    if (-not (Test-Path -LiteralPath $InstallDir)) { return }
    Get-ChildItem -LiteralPath $InstallDir -Recurse -File -Filter "*$AsideSuffix" |
        ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch {} }
}

# The files in the install dir that a manifest lists; none when there is no manifest
function Read-Manifest([string]$manifest) {
    if (-not (Test-Path -LiteralPath $manifest)) { return }
    # cmake writes C:\...\nvim-fork/share/nvim/runtime//tutor/...
    Get-Content -LiteralPath $manifest -Encoding UTF8 | ForEach-Object { $_ -replace '[\\/]+', '\' } |
        Where-Object { $_.StartsWith("$InstallDir\", [System.StringComparison]::OrdinalIgnoreCase) }
}

# cmake only adds and overwrites: a file neovim has dropped would stay, and nvim would still load
# it. Only files of an earlier install ($before) are deleted, not e.g. a sysinit.vim of my own
function Remove-Leftovers([string[]]$before) {
    $installed = @(Read-Manifest $BuildManifest)
    if (-not $installed.Count) { Write-Warn "No $BuildManifest; old files are not looked for."; return }
    $current = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $installed) { [void]$current.Add($file) }
    $deleted = 0
    $kept = @()
    foreach ($file in $before) {
        # Add: a file both manifests of $before list is looked at once
        if (-not $current.Add($file) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop; $deleted++ }
        catch { Write-Warn "Not deleted: $_"; $kept += $file }
    }
    if ($deleted) { Write-Info "Deleted $deleted file(s) of the previous install that this one no longer has." }
    # Those that could not be deleted stay listed: the next build tries again
    Set-Content -LiteralPath $InstalledManifest -Value ($installed + $kept) -Encoding UTF8
}

function Build-Fork {
    if (-not (Test-Checkout $RepoPath)) { throw "Not a neovim checkout: $RepoPath" }
    if (-not (Test-Path -LiteralPath (Join-Path $RepoPath $FastStartFile))) {
        $current = & git -C $RepoPath branch --show-current 2>$null
        Write-Warn "This checkout ($current) has no fast start; the fork's master has it."
    }
    if (-not (Import-VsEnvironment)) { throw 'No MSVC compiler (cl)' }
    foreach ($tool in 'cmake', 'ninja') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool was not found on PATH (winget install $(if ($tool -eq 'cmake') { 'Kitware.CMake' } else { 'Ninja-build.Ninja' }))"
        }
    }
    # libghostty is built with zig; without this check that fails after minutes
    if ((Test-DepsNeeded) -and (Select-String -LiteralPath (Join-Path $RepoPath $DepsList) -Pattern '^GHOSTTY_URL' -Quiet) -and
        -not (Get-Command zig -ErrorAction SilentlyContinue)) {
        throw "zig was not found on PATH; the dependency libghostty needs zig $ZigVersion.x (winget install zig.zig, or https://ziglang.org/download/)"
    }
    # cmake would take the first compiler on PATH, e.g. Strawberry Perl's gcc
    $env:CC = 'cl'
    # LuaJIT's msvcbuild.bat runs the tools it builds from the current dir, which this variable
    # (set by some shells, e.g. Claude Code's) forbids
    $env:NoDefaultCurrentDirectoryInExePath = $null

    if (Test-DepsNeeded) {
        Remove-Item -LiteralPath $DepsStamp -Force -ErrorAction SilentlyContinue
        Invoke-CMake 'Configuring the dependencies' $DepsConfigure
        Invoke-CMake 'Building the dependencies' $DepsBuild
        Set-Content -LiteralPath $DepsStamp -Value (Get-DepsHash) -Encoding ascii
    }
    else { Write-Info 'The dependencies are up to date.' }

    Invoke-CMake 'Configuring nvim' $NvimConfigure
    Invoke-CMake 'Building nvim' $NvimBuild

    Remove-OldAside
    $moved = @(Move-LockedAside)
    if ($moved.Count) { Write-Warn 'The fork is running: that nvim keeps the old build until it is restarted.' }
    # The build tree's own (cmake is about to replace it) covers an install from before the copy existed
    $before = @(Read-Manifest $InstalledManifest) + @(Read-Manifest $BuildManifest)
    try {
        Write-Info "Installing in $InstallDir ..."
        $out = & cmake @NvimInstall
        if ($LASTEXITCODE -ne 0) { $out | Select-Object -Last 20 | Out-Host; throw "The install failed (cmake exit code $LASTEXITCODE)" }
    }
    catch {
        foreach ($m in $moved) { if (-not (Test-Path -LiteralPath $m.From)) { Move-Item -LiteralPath $m.To -Destination $m.From } }
        throw
    }
    Remove-Leftovers $before
    Write-Ok "Installed: $((& $ExePath --version | Select-Object -First 1)) in $InstallDir"
}

if ($Build) {
    # The script runs in the caller's process: give its environment back afterwards
    $before = [Environment]::GetEnvironmentVariables()
    try { Build-Fork }
    catch {
        Write-Err "$_"
        exit 1
    }
    finally {
        foreach ($name in @([Environment]::GetEnvironmentVariables().Keys)) {
            if (-not $before.Contains($name)) { [Environment]::SetEnvironmentVariable($name, $null) }
        }
        foreach ($name in $before.Keys) { [Environment]::SetEnvironmentVariable($name, $before[$name]) }
    }
}
if ($NoRun) { return }

if (-not (Test-Path -LiteralPath $ExePath)) {
    Write-Err "The fork is not installed: $ExePath"
    Write-Warn 'Run this script with -Build.'
    exit 1
}
& $ExePath @Files
exit $LASTEXITCODE
