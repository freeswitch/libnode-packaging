<#
.SYNOPSIS
    Clones a Node.js tag, builds it as a shared library (libnode.dll) with
    vcbuild, and packages the V8 headers + libnode binaries into zip files
    laid out the same way the old libv8 packages were, so mod_v8's vcxproj can
    consume them.

    Produces, in $OutDir:
      <prefix>-<ver>-headers.zip
          <prefix>-<ver>/include/...                (everything from deps/v8/include)
      <prefix>-<ver>-binaries-<arch>-<config>.zip   (one per requested config)
          <prefix>-<ver>/binaries/<Platform>/<Config>/libnode.dll
                                                    /libnode.lib
                                                    /libnode.pdb   (Debug only)
      SHA256SUMS.txt

    All parameters are read from environment variables (set via `docker run -e`).
#>
[CmdletBinding()]
param(
    [string]$NodeVersion = $env:NODE_VERSION,   # git tag, e.g. v26.3.0
    [string]$Configs     = $env:CONFIGS,        # space separated: "Release Debug"
    [string]$Arch        = $env:ARCH,           # x64 | arm64
    [string]$PkgPrefix   = $env:PKG_PREFIX,     # zip/folder name prefix (libnode, or v8 to match old naming)
    [string]$OutDir      = $env:OUT_DIR,        # where the zips land (mount this)
    [string]$NodeRepo    = $env:NODE_REPO
)

$ErrorActionPreference = 'Stop'

# The toolchain is installed via Chocolatey/VS, which register their dirs in the
# machine PATH. Prepend them defensively so git/python/nasm resolve even if the
# inherited PATH is incomplete. (vcbuild finds VS itself via vswhere.)
$toolDirs = @()
# Put a Node-compatible Python FIRST so find_python's `where python.exe` picks it.
# Node 20.x rejects Python 3.14, so prefer 3.13/3.12/3.11 over the default python3.
$toolDirs += @('C:\Python313', 'C:\Python312', 'C:\Python311') | Where-Object { Test-Path $_ }
$toolDirs += @(
    'C:\Program Files\Git\cmd',
    'C:\Program Files\NASM',
    'C:\ProgramData\chocolatey\bin'
)
# Rust (rust-ms) installs under a versioned dir like 'C:\Program Files\Rust stable MSVC 1.85\bin';
# cargo/rustc are needed for Node's default Temporal build.
$toolDirs += @(Get-ChildItem 'C:\Program Files' -Directory -Filter 'Rust*' -ErrorAction SilentlyContinue |
    ForEach-Object { Join-Path $_.FullName 'bin' })
$toolDirs = $toolDirs | Where-Object { Test-Path $_ }
$env:Path = (($toolDirs + ($env:Path -split ';')) | Where-Object { $_ } | Select-Object -Unique) -join ';'

if (-not $NodeVersion) { $NodeVersion = 'v26.3.0' }
if (-not $Configs)     { $Configs     = 'Release Debug' }
if (-not $Arch)        { $Arch        = 'x64' }
if (-not $PkgPrefix)   { $PkgPrefix   = 'libnode' }
if (-not $OutDir)      { $OutDir      = 'C:\artifacts' }
if (-not $NodeRepo)    { $NodeRepo    = 'https://github.com/nodejs/node.git' }

# --- normalize inputs -------------------------------------------------------
$tag = if ($NodeVersion -match '^[vV]') { $NodeVersion } else { "v$NodeVersion" }
$ver = $tag.TrimStart('vV')                                  # 26.3.0
$configList = $Configs -split '\s+' | Where-Object { $_ }    # Release, Debug

# MSBuild Platform macro (matches $(Platform) used inside the vcxproj).
switch ($Arch.ToLower()) {
    'x64'   { $platform = 'x64';   $vcArch = 'x64' }
    'arm64' { $platform = 'ARM64'; $vcArch = 'arm64' }
    default { throw "Unsupported ARCH '$Arch' (Node only builds x64 or arm64 on Windows)." }
}

$src   = 'C:\node'
$stage = 'C:\stage'
$pkg   = "$PkgPrefix-$ver"

Write-Host "==================================================================="
Write-Host " Node tag      : $tag"
Write-Host " Configs       : $($configList -join ', ')"
Write-Host " Arch/Platform : $Arch / $platform"
Write-Host " Package name  : $pkg"
Write-Host " Output dir    : $OutDir"
Write-Host "==================================================================="

# --- fetch source -----------------------------------------------------------
if (Test-Path $src)   { Remove-Item -Recurse -Force $src }
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Write-Host "Cloning $NodeRepo @ $tag ..."
git clone --depth 1 --branch $tag $NodeRepo $src
if ($LASTEXITCODE -ne 0) { throw "git clone of '$tag' failed." }

Set-Location $src

# Report the bundled V8 version (useful when picking the CDN folder name).
$vh = Get-Content 'deps\v8\include\v8-version.h'
function Get-V8 ($name) { ($vh | Select-String "define $name\s+(\d+)").Matches.Groups[1].Value }
$v8ver = "$(Get-V8 'V8_MAJOR_VERSION').$(Get-V8 'V8_MINOR_VERSION').$(Get-V8 'V8_BUILD_NUMBER').$(Get-V8 'V8_PATCH_LEVEL')"
Write-Host "Node $tag bundles V8 $v8ver"

# --- ensure v8::platform is exported from libnode.dll on Windows ------------
# Older Node lines (e.g. 20.x/22.x) compile libplatform into libnode but do NOT
# mark V8_PLATFORM_EXPORT as dllexport, so embedders can't import
# v8::platform::NewDefaultPlatform (link error LNK2019). On Linux it's exported
# via default ELF visibility regardless, which is why the same code links there.
# common.gypi's win 'defines' apply to every target (including v8_libplatform),
# so injecting the macro there exports it from libnode.dll. NOTE: v8.gyp also
# mentions BUILDING_V8_PLATFORM_SHARED but only under `component=="shared_library"`,
# which is NOT active for Node's build (V8 is static-linked into libnode) -- so we
# must NOT key off v8.gyp. Guard on common.gypi itself to stay idempotent.
$cg  = 'common.gypi'
$txt = Get-Content $cg -Raw
if ($txt -match 'BUILDING_V8_PLATFORM_SHARED') {
    Write-Host "common.gypi already defines BUILDING_V8_PLATFORM_SHARED; no patch needed."
} elseif ($txt -match "'BUILDING_V8_SHARED=1',") {
    $txt = $txt -replace "('BUILDING_V8_SHARED=1',)", "`$1`r`n          'BUILDING_V8_PLATFORM_SHARED=1',"
    Set-Content -Path $cg -Value $txt -Encoding ASCII -NoNewline
    Write-Host "Patched common.gypi: BUILDING_V8_PLATFORM_SHARED=1 (export v8::platform / NewDefaultPlatform)."
} else {
    Write-Host "WARNING: 'BUILDING_V8_SHARED=1' not found in common.gypi; libplatform may not export." -ForegroundColor Yellow
}

# --- build each configuration ----------------------------------------------
# `dll`  -> configure --shared       -> libnode.dll + libnode.lib
#           On Windows the shared build defines BUILDING_V8_SHARED=1, so the V8
#           and libplatform symbols are exported from libnode.dll. Consumers
#           import them by defining USING_V8_SHARED / USING_V8_PLATFORM_SHARED.
# `nonpm` skips bundling npm (faster; mod_v8 doesn't need it).
foreach ($config in $configList) {
    $cfgArg = $config.ToLower()   # release | debug
    Write-Host "-------------------------------------------------------------------"
    Write-Host "Building Node ($config / $Arch) as shared library ..."
    Write-Host "-------------------------------------------------------------------"
    Set-Location $src

    # vcbuild sets up the VS environment itself (via vswhere) and forces ClangCL
    # for Node >= 24, so we can call it from a plain shell. Tee the full output to
    # a log on the (mounted) output dir so failures are diagnosable on the host.
    $log = Join-Path $OutDir "build-$cfgArg.log"
    & cmd.exe /c "vcbuild.bat dll $cfgArg $vcArch nonpm" 2>&1 | Tee-Object -FilePath $log
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        Write-Host ""
        Write-Host "===== vcbuild ($config) FAILED (exit $code) - error lines from $log =====" -ForegroundColor Red
        Select-String -Path $log -Pattern '(: |\b)(error|fatal error)\b' -CaseSensitive:$false |
            Select-Object -Last 80 | ForEach-Object { Write-Host $_.Line }
        throw "vcbuild ($config) failed with exit code $code. Full log preserved at: $log"
    }

    $outRoot = Join-Path $src $config        # Release\ or Debug\ junction -> out\<Config>
    $dll = Join-Path $outRoot 'libnode.dll'
    if (-not (Test-Path $dll)) { throw "Expected '$dll' was not produced by the build." }

    # gyp/MSVS names the import lib libnode.lib; tolerate libnode.dll.lib too.
    $lib = Get-ChildItem -Path $outRoot -Filter 'libnode*.lib' -File |
           Sort-Object Length -Descending | Select-Object -First 1
    if (-not $lib) { throw "No libnode import library (.lib) found in '$outRoot'." }

    $dst = Join-Path $stage "bin-$config\$pkg\binaries\$platform\$config"
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Copy-Item $dll              -Destination (Join-Path $dst 'libnode.dll')
    Copy-Item $lib.FullName     -Destination (Join-Path $dst 'libnode.lib')

    if ($config -eq 'Debug') {
        $pdb = Join-Path $outRoot 'libnode.pdb'
        if (Test-Path $pdb) { Copy-Item $pdb -Destination (Join-Path $dst 'libnode.pdb') }
    }

    # Node's aggregated LICENSE (Node MIT + every bundled dep: V8, OpenSSL, ICU,
    # libuv, zlib, ...). Required when redistributing the statically-linked binary.
    # Place it NEXT TO libnode.dll so each config's copy has a unique path -- the
    # three zips all extract into the same libnode-<ver>\ tree, so a shared root
    # LICENSE would overwrite across zips.
    Copy-Item (Join-Path $src 'LICENSE') -Destination (Join-Path $dst 'LICENSE')

    $zip = Join-Path $OutDir "$pkg-binaries-$($Arch.ToLower())-$cfgArg.zip"
    if (Test-Path $zip) { Remove-Item -Force $zip }
    Compress-Archive -Path (Join-Path $stage "bin-$config\$pkg") -DestinationPath $zip
    Write-Host "  -> $zip"
}

# --- package headers (config-independent) -----------------------------------
Write-Host "-------------------------------------------------------------------"
Write-Host "Packaging V8 headers ..."
$hdrDst = Join-Path $stage "hdr\$pkg\include"
New-Item -ItemType Directory -Force -Path $hdrDst | Out-Null
Copy-Item -Recurse -Force (Join-Path $src 'deps\v8\include\*') $hdrDst
Copy-Item (Join-Path $src 'LICENSE') -Destination (Join-Path $stage "hdr\$pkg\LICENSE")

# Historical naming scheme: <prefix>-<ver>-headers.zip  (e.g. libnode-26.3.0-headers.zip)
$hdrZip = Join-Path $OutDir "${pkg}-headers.zip"
if (Test-Path $hdrZip) { Remove-Item -Force $hdrZip }
Compress-Archive -Path (Join-Path $stage "hdr\$pkg") -DestinationPath $hdrZip
Write-Host "  -> $hdrZip"

# --- checksums --------------------------------------------------------------
$sums = Join-Path $OutDir 'SHA256SUMS.txt'
Get-ChildItem -Path $OutDir -Filter '*.zip' | ForEach-Object {
    "{0}  {1}" -f (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLower(), $_.Name
} | Set-Content -Encoding ASCII $sums

Write-Host "==================================================================="
Write-Host " Done. Node $tag (V8 $v8ver) packaged in $OutDir :"
Get-ChildItem -Path $OutDir -Filter '*.zip' | ForEach-Object {
    Write-Host ("   {0,12:N0}  {1}" -f $_.Length, $_.Name)
}
Write-Host "==================================================================="
