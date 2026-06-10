# escape=`
#
# Builds Node.js on Windows as a SHARED library (libnode.dll) and packages
# the V8 headers + libnode import library/DLL into zip files that the FreeSWITCH
# mod_v8 JavaScript module can consume in place of the old standalone libv8 zips.
#
# This image only contains the TOOLCHAIN. The actual Node version is built at
# `docker run` time from an env var, so you can produce a new release without
# rebuilding the (slow, multi-GB) toolchain layer.
#
#   Build the toolchain image once:
#     docker build -t libnode-packaging .
#
#   Produce zips for a Node tag (writes to .\artifacts on the host):
#     docker run --rm --cpus 8 --memory 16g `
#       -e NODE_VERSION=v20.19.2 `
#       -v ${PWD}\artifacts:C:\artifacts `
#       libnode-packaging
#
# Requires Windows containers. The host must be able to run a Windows base
# image of an equal-or-older build than the host (process isolation), otherwise
# run with `--isolation=hyperv`.

ARG WINDOWS_BASE=mcr.microsoft.com/windows/servercore:ltsc2025
FROM ${WINDOWS_BASE}

# The Visual Studio bootstrapper. aka.ms/vs/17/release installs the latest VS 2022 Build Tools,
# new enough for the ClangCL components that Node >= 24 requires.
ARG VS_BOOTSTRAPPER_URL=https://aka.ms/vs/17/release/vs_buildtools.exe

SHELL ["powershell", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", "$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue';"]

# ---------------------------------------------------------------------------
# 1. Chocolatey + Node's non-VS prerequisites:
#    - python3 : a Python 3.x on PATH for Node's configure (PEP 514). The build
#                actually uses the 3.13 installed in step 2c (Node 20.x rejects 3.14).
#    - nasm    : OpenSSL assembler modules on x64 (find_nasm.cmd looks in %ProgramFiles%\NASM)
#    - git     : to clone the Node source at the requested tag
# ---------------------------------------------------------------------------
RUN [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12; `
    Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))

RUN choco install -y --no-progress python3 nasm git; `
    if ($LASTEXITCODE -ne 0) { throw "choco install failed ($LASTEXITCODE)" }

# ---------------------------------------------------------------------------
# 2. Visual Studio 2022 Build Tools: C++ workload + ClangCL.
#    Node.js >= 24 forces ClangCL (vcbuild sets clang_cl=1), so the two LLVM
#    components below are mandatory. --includeRecommended pulls in MSVC v143
#    and the Windows SDK.
#    Exit code 3010 == success-but-reboot-required, which is fine in an image.
# ---------------------------------------------------------------------------
RUN Invoke-WebRequest -Uri $env:VS_BOOTSTRAPPER_URL -OutFile C:\vs_buildtools.exe; `
    Write-Host 'Installing Visual Studio Build Tools (this takes a while)...'; `
    $p = Start-Process -FilePath C:\vs_buildtools.exe -Wait -PassThru -ArgumentList `
        '--quiet','--wait','--norestart','--nocache', `
        '--installPath','C:\BuildTools', `
        '--add','Microsoft.VisualStudio.Workload.VCTools', `
        '--add','Microsoft.VisualStudio.Component.VC.Llvm.Clang', `
        '--add','Microsoft.VisualStudio.Component.VC.Llvm.ClangToolset', `
        '--includeRecommended'; `
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "VS Build Tools install failed ($($p.ExitCode))" }; `
    Remove-Item C:\vs_buildtools.exe -Force

# ---------------------------------------------------------------------------
# 2b. Rust toolchain (MSVC ABI). Installed AFTER VS so this small layer can be
#     added without invalidating the cached (slow) VS Build Tools layer above.
#     Node >= 26 builds the deps/crates Rust crates because Temporal support is
#     ON by default; cargo/rustc (>= 1.82) are required unless the build is
#     configured with --v8-disable-temporal-support.
# ---------------------------------------------------------------------------
RUN choco install -y --no-progress rust-ms; `
    if ($LASTEXITCODE -ne 0) { throw "rust install failed ($LASTEXITCODE)" }

# ---------------------------------------------------------------------------
# 2c. Python 3.13. Node 20.x's configure rejects Python 3.14 ("Please use
#     python3.13 or ..."), while newer Node (>= 24) accepts 3.13 too. Installing
#     3.13 alongside the default python3 covers every Node line we build;
#     build-libnode.ps1 puts C:\Python313 first on PATH so find_python picks it.
#     Installed after VS so this small layer doesn't invalidate the VS cache.
# ---------------------------------------------------------------------------
RUN choco install -y --no-progress python313; `
    if ($LASTEXITCODE -ne 0) { throw "python313 install failed ($LASTEXITCODE)" }

# NOTE: do NOT set `ENV PATH` here. The Windows base image exports the variable
# as `Path` (mixed case), but Docker's ${...} substitution is case-sensitive, so
# `${PATH}` expands to empty and wipes C:\Windows\System32 from the path. The
# choco/VS installers already register their dirs in the machine PATH (which
# container processes inherit), and build-libnode.ps1 prepends the tool dirs
# defensively at runtime. vcbuild locates VS itself via vswhere.

# ---------------------------------------------------------------------------
# 3. Build driver.
# ---------------------------------------------------------------------------
COPY build-libnode.ps1 C:\build-libnode.ps1

# Defaults; override any of these with `docker run -e ...`.
# Default matches the Linux libnode-dev on Debian trixie (Node 20 -> V8 11.3) so
# the same mod_v8 source compiles on both platforms. Bump for newer toolchains.
ENV NODE_VERSION=v20.19.2 `
    CONFIGS="Release Debug" `
    ARCH=x64 `
    PKG_PREFIX=libnode `
    OUT_DIR=C:\artifacts `
    NODE_REPO=https://github.com/nodejs/node.git

ENTRYPOINT ["C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "C:\\build-libnode.ps1"]
