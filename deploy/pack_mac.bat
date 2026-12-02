@echo off
REM Blendkit for Rhino 8 - cross-pack the macOS .yak from Windows.
REM
REM Why this exists:
REM   deploy_rhino.bat packs the Windows yak (bk_client + net7.0-windows .rhp).
REM   On Mac the Go client must be a Mach-O binary, and the C# .rhp must come
REM   from the cross-platform net7.0 target (no Win32 P/Invokes compiled in).
REM   Doing a Mac release used to require running deploy_rhino.sh on a Mac.
REM
REM   This script reproduces the Mac yak from Windows by:
REM     1. downloading the CI-built macOS client for the exact fetched commit,
REM     2. dotnet build -f net7.0 for the cross-platform .rhp,
REM     3. staging files alongside manifest_mac.yml (renamed to manifest.yml),
REM     4. yak build --platform mac to produce blendkit-X.Y.Z-rh8_0-mac.yak,
REM     5. patching the zip's external_attr on the client binary to 0o100755 so
REM        the executable bit survives — yak.exe on Windows defaults to 0,
REM        which would leave the Mach-O non-executable on extract.
REM
REM Usage:
REM   pack_mac.bat            - build everything, produce + post-process .yak
REM   pack_mac.bat --help
REM
REM Output:
REM   build\Release\packages\blendkit-<version>-rh8_0-mac.yak
REM
REM Requires GitHub Actions read/write access for BlenderKit/bk_client (via
REM GH_TOKEN/GITHUB_TOKEN or authenticated gh CLI), the .NET 7 SDK, and yak.exe.

setlocal EnableDelayedExpansion

if /I "%~1"=="--help" goto usage
if /I "%~1"=="-h"     goto usage
if /I "%~1"=="/?"     goto usage

set RHINO_DIR=%~dp0..
set YAK_EXE=C:\Program Files\Rhino 8\System\Yak.exe

REM Always build from the latest bk_client main; never package a prebuilt or
REM sibling-checkout binary.
where git >nul 2>&1
if errorlevel 1 (
    echo ERROR: git is required to fetch the latest bk_client main.
    exit /b 2
)
git -C "%RHINO_DIR%" submodule update --init --remote --checkout bk_client
if errorlevel 1 (
    echo ERROR: could not update bk_client to origin/main.
    exit /b 2
)
set CLIENT_REPO=%RHINO_DIR%\bk_client
set CLIENT_DIR=%CLIENT_REPO%\client
if not exist "%CLIENT_DIR%\go.mod" (
    echo ERROR: bk_client submodule is missing client\go.mod.
    exit /b 2
)
for /f "delims=" %%C in ('git -C "%CLIENT_REPO%" rev-parse HEAD') do set CLIENT_COMMIT=%%C
if not exist "%CLIENT_DIR%\VERSION" (
    echo ERROR: bk_client\client\VERSION is missing.
    exit /b 2
)

set STAGING=%RHINO_DIR%\build\Release-mac-pack
set RHP_OUT=%RHINO_DIR%\build\Release-mac
set PKG_OUT=%RHINO_DIR%\build\Release\packages

REM Match the Blender add-on's client naming (decide_client_binary_name
REM in client_lib.py + dev.py). os = {windows,macos,linux}, arch =
REM {x86_64,arm64}. The Rhino plug-in's runtime probe in
REM BlendkitPlugIn.cs:CandidateClientBinaryNames() picks this up first.
set CLIENT_BIN_NAME=bk_client-macos-arm64

REM Read the Go client's version for the package log. The downloaded binary
REM is built by CI from this exact commit and already embeds this version.
set CLIENT_VERSION=
for /f "usebackq delims=" %%V in ("%CLIENT_DIR%\VERSION") do (
    if not defined CLIENT_VERSION set CLIENT_VERSION=%%V
)
if not defined CLIENT_VERSION (
    echo ERROR: could not read Client version from %CLIENT_DIR%\VERSION.
    exit /b 2
)

echo.
echo ==================================================
echo  Blendkit for Rhino 8 - cross-pack macOS .yak
echo ==================================================
echo  rhino dir   : %RHINO_DIR%
echo  client src  : %CLIENT_DIR%
echo  client ver  : %CLIENT_VERSION%
echo  client main : %CLIENT_COMMIT%
echo  client name : %CLIENT_BIN_NAME%
echo  staging     : %STAGING%
echo.

REM ---- 1) Fetch CI-built Go client (darwin/arm64) ----------------------
REM Wipe the whole staging dir up-front so the package contains exactly
REM the binaries and resources built from the fetched Client commit.
if exist "%STAGING%" rmdir /S /Q "%STAGING%"

if not exist "%STAGING%\client" mkdir "%STAGING%\client"
echo [pack_mac] Fetching %CLIENT_BIN_NAME% for Client commit %CLIENT_COMMIT%...
powershell -NoProfile -ExecutionPolicy Bypass -File "%RHINO_DIR%\deploy\fetch_client_artifact.ps1" -Commit "%CLIENT_COMMIT%" -ArtifactName "%CLIENT_BIN_NAME%" -Destination "%STAGING%\client\%CLIENT_BIN_NAME%"
if errorlevel 1 (
    echo ERROR: could not fetch the CI-built Client artifact for %CLIENT_COMMIT%.
    exit /b 4
)

REM ---- 2) dotnet build the cross-platform .rhp -------------------------
echo [pack_mac] dotnet build -f net7.0 ^(cross-platform target^)...
dotnet build "%RHINO_DIR%\src\BlendkitRhino.csproj" -c Release -f net7.0 -o "%RHP_OUT%"
if errorlevel 1 (
    echo ERROR: dotnet build -f net7.0 failed.
    exit /b 5
)

REM ---- 3) Stage files alongside manifest_mac.yml -----------------------
echo [pack_mac] Staging files for yak build...
copy /Y "%RHP_OUT%\BlendkitRhino.rhp"            "%STAGING%\BlendkitRhino.rhp"  >nul
copy /Y "%RHINO_DIR%\src\Resources\blenderkit_logo.png" "%STAGING%\icon.png"    >nul
REM yak build looks for manifest.yml in the working dir. The Mac flavour
REM lives under deploy/ as manifest_mac.yml; copy it under the canonical
REM filename inside the staging dir only.
copy /Y "%RHINO_DIR%\deploy\manifest_mac.yml"    "%STAGING%\manifest.yml"       >nul

REM Python tree: same xcopy pattern as deploy_rhino.bat. The /E flag
REM keeps __pycache__ to match the published Windows yak's contents.
if not exist "%STAGING%\python" mkdir "%STAGING%\python"
xcopy /E /Y /I /Q "%RHINO_DIR%\python\blendkit_rhino" "%STAGING%\python\blendkit_rhino\" >nul
copy /Y "%RHINO_DIR%\python\*.py" "%STAGING%\python\" >nul 2>&1

REM Client tools (Blender-script recipes referenced by script_id).
if exist "%CLIENT_DIR%\tools" (
    if not exist "%STAGING%\client\tools" mkdir "%STAGING%\client\tools"
    xcopy /E /Y /I /Q "%CLIENT_DIR%\tools" "%STAGING%\client\tools\" >nul
)

REM Optional toolbar — copy if present in the source tree.
if exist "%RHINO_DIR%\deploy\Blendkit.rui" (
    copy /Y "%RHINO_DIR%\deploy\Blendkit.rui" "%STAGING%\Blendkit.rui" >nul
)

REM Drop any stale .yak from a previous pack so we don't accidentally
REM glob-pick the wrong one when moving the artefact below.
del /Q "%STAGING%\*.yak" >nul 2>&1

REM ---- 4) yak build --platform mac --------------------------------------
echo [pack_mac] yak build --platform mac...
pushd "%STAGING%" >nul
"%YAK_EXE%" build --platform mac
if errorlevel 1 (
    popd >nul
    echo ERROR: yak build failed ^(check manifest_mac.yml^).
    exit /b 6
)
popd >nul

REM Find the produced .yak (yak picks the filename based on platform +
REM rh tag derived from the .rhp's RhinoCommon reference).
set MAC_YAK=
for %%f in ("%STAGING%\*.yak") do set MAC_YAK=%%f
if not defined MAC_YAK (
    echo ERROR: yak build claimed success but produced no .yak.
    exit /b 6
)

REM ---- 5) Patch external_attr on the client binary to 0o100755 --------
REM yak.exe on Windows leaves ExternalAttributes at 0 for every entry,
REM which on Mac extract translates to no executable bit. The Mach-O
REM client binary needs +x or Rhino can't spawn it. Fix in-place via
REM .NET ZipArchive's Update mode — sets the upper 16 bits to 0o100755
REM (regular file, rwxr-xr-x), which standard zip extractors honour.
echo [pack_mac] Patching exec bit on client/%CLIENT_BIN_NAME%...
powershell -NoProfile -Command "$ErrorActionPreference='Stop'; Add-Type -AssemblyName System.IO.Compression; Add-Type -AssemblyName System.IO.Compression.FileSystem; $z=[System.IO.Compression.ZipFile]::Open('%MAC_YAK%',[System.IO.Compression.ZipArchiveMode]::Update); $found=$false; foreach ($e in $z.Entries) { if ($e.FullName -eq 'client/%CLIENT_BIN_NAME%') { $e.ExternalAttributes = 0x81ED0000; $found=$true } }; $z.Dispose(); if (-not $found) { Write-Error 'client/%CLIENT_BIN_NAME% entry not found in yak'; exit 1 }"
if errorlevel 1 (
    echo ERROR: failed to patch exec bit.
    exit /b 7
)

REM ---- 6) Move .yak into the canonical packages dir -------------------
if not exist "%PKG_OUT%" mkdir "%PKG_OUT%"
for %%f in ("%MAC_YAK%") do (
    move /Y "%%f" "%PKG_OUT%\%%~nxf" >nul
    set MAC_YAK=%PKG_OUT%\%%~nxf
)

echo.
echo ==================================================
echo  Mac .yak packed successfully:
echo  %MAC_YAK%
echo ==================================================
echo.
echo To publish manually: "%YAK_EXE%" push "%MAC_YAK%"
echo ^(release.bat does this for you on a full release.^)

exit /b 0


:usage
echo Usage: pack_mac.bat
echo.
echo Cross-builds the macOS .yak from this Windows machine:
echo   1. fetches the CI-built darwin/arm64 client for the current main commit
echo   2. dotnet build -f net7.0 ^(cross-platform .rhp^)
echo   3. stages the client, plugin, and resources
echo   4. yak build --platform mac and patches the client's exec bit
echo.
echo Output: build\Release\packages\blendkit-^<version^>-rh8_0-mac.yak
echo.
echo Requires GitHub Actions read/write access for BlenderKit/bk_client and the .NET 7 SDK.
exit /b 1
