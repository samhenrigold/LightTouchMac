param(
    [switch]$RebuildPch,
    [string]$RuntimeDir = "C:\Users\shg\Developer\LightTouchWindows",
    [string]$CrossDir = "C:\Users\shg\Developer\LightTouchCross"
)
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$buildDir = "$root\build"
$outDir = "$buildDir\out"
New-Item -ItemType Directory -Force -Path $buildDir, $outDir | Out-Null

Get-Process LightTouchWin, LightTouchWindows -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300

# Locate WinUI 2.7 package and generated C++/WinRT projections (local or shared runtime dir)
$pkgRoot = if (Test-Path "$root\packages\Microsoft.UI.Xaml.2.7.3") { "$root\packages\Microsoft.UI.Xaml.2.7.3" } else { "$RuntimeDir\packages\Microsoft.UI.Xaml.2.7.3" }
$genInc = if (Test-Path "$root\generated") { "$root\generated" } else { "$RuntimeDir\generated" }

# Generate manifest if missing
$appxManifest = "$pkgRoot\appx_x64\AppxManifest.xml"
$manifestOut = "$outDir\LightTouchWin.exe.manifest"
if (-not (Test-Path $manifestOut) -and (Test-Path $appxManifest)) {
    python "$root\scripts\gen_manifest.py" $appxManifest $manifestOut
}

# Copy WinUI 2.7 runtime files, VCLibs *_app.dll, and device bezel assets if missing
if ((Test-Path "$pkgRoot\appx_x64\Microsoft.UI.Xaml.dll") -and -not (Test-Path "$outDir\Microsoft.UI.Xaml.dll")) {
    Copy-Item -Force "$pkgRoot\appx_x64\Microsoft.UI.Xaml.dll" "$outDir\"
}
if ((Test-Path "$pkgRoot\appx_x64\resources.pri") -and -not (Test-Path "$outDir\resources.pri")) {
    Copy-Item -Force "$pkgRoot\appx_x64\resources.pri" "$outDir\"
}
if (Test-Path "$RuntimeDir\build\out") {
    Get-ChildItem "$RuntimeDir\build\out\*_app.dll" -ErrorAction SilentlyContinue | ForEach-Object {
        if (-not (Test-Path "$outDir\$($_.Name)")) { Copy-Item -Force $_.FullName "$outDir\" }
    }
    if ((Test-Path "$RuntimeDir\build\out\assets") -and -not (Test-Path "$outDir\assets")) {
        Copy-Item -Recurse -Force "$RuntimeDir\build\out\assets" "$outDir\assets"
    }
}

# Stage canonical 2D device frame PNGs directly from LightTouchMac\Assets.xcassets (single source of truth)
$macAssets = "$root\..\LightTouchMac\Assets.xcassets"
if (Test-Path $macAssets) {
    New-Item -ItemType Directory -Force -Path "$outDir\assets\frames", "$outDir\assets\thumbs" | Out-Null
    $frameMap = @{
        "shell.imageset\shell_opaque.png"          = "shell.png"
        "shell-1g.imageset\shell-1g.png"           = "shell-1g.png"
        "shell-4g.imageset\shell-4g.png"           = "shell-4g.png"
        "shell-iphone2g.imageset\shell-iphone2g.png" = "shell-iphone2g.png"
        "shell-iphone4.imageset\shell-iphone4.png" = "shell-iphone4.png"
        "shell-iphone5.imageset\shell-iphone5.png" = "shell-iphone5.png"
        "ipad-frame.imageset\ipad-frame.png"       = "ipad-frame.png"
    }
    foreach ($kv in $frameMap.GetEnumerator()) {
        $srcPng = Join-Path $macAssets $kv.Key
        if (Test-Path $srcPng) {
            Copy-Item -Force $srcPng "$outDir\assets\frames\$($kv.Value)"
            if (-not (Test-Path "$outDir\assets\thumbs\$($kv.Value)")) {
                Copy-Item -Force $srcPng "$outDir\assets\thumbs\$($kv.Value)"
            }
        }
    }
}

# Stage cross-platform device icons exported from macOS CoreTypes
$deviceIcons = "$root\..\Assets\DeviceIcons"
if (Test-Path $deviceIcons) {
    New-Item -ItemType Directory -Force -Path "$outDir\assets\icons" | Out-Null
    Copy-Item -Force "$deviceIcons\*.png" "$outDir\assets\icons\"
}

# Stage guest tools (.itpack, itinstall, itphoto, itmedia, itproxy, ittrust), Help, Licenses, and OpenSSL DLLs
$guestTools = "$root\..\Assets\GuestTools"
if (Test-Path $guestTools) {
    New-Item -ItemType Directory -Force -Path "$outDir\assets\guest" | Out-Null
    Copy-Item -Force "$guestTools\*" "$outDir\assets\guest\"
}
$helpTxt = "$root\..\Assets\Help.txt"
if (Test-Path $helpTxt) {
    Copy-Item -Force $helpTxt "$outDir\assets\Help.txt"
}
$buildInputs = "$root\..\Assets\build-inputs.json"
if (Test-Path $buildInputs) {
    Copy-Item -Force $buildInputs "$outDir\assets\build-inputs.json"
}
$licensesDir = "$root\..\Assets\Licenses"
if (Test-Path $licensesDir) {
    Copy-Item -Recurse -Force $licensesDir "$outDir\assets\Licenses"
}
foreach ($sslDll in @("libcrypto-3-x64.dll", "libssl-3-x64.dll")) {
    $srcSsl = "C:\msys64\ucrt64\bin\$sslDll"
    if ((Test-Path $srcSsl) -and -not (Test-Path "$outDir\$sslDll")) {
        Copy-Item -Force $srcSsl "$outDir\$sslDll"
    }
}
$gradImg = "$root\..\Assets\gradient.jpeg"
if (Test-Path $gradImg) {
    Copy-Item -Force $gradImg "$outDir\assets\gradient.jpeg"
}

$appIco = "$root\..\Assets\AppIcon\LightTouch.ico"
if (Test-Path $appIco) {
    Copy-Item -Force $appIco "$outDir\assets\LightTouch.ico"
}

# Stage firmware-catalog.json beside LightTouchWin.exe
$catalogCandidates = @(
    "$root\..\LightTouchMac\Resources\firmware-catalog.json",
    "$CrossDir\State\firmware-catalog.json"
)
foreach ($c in $catalogCandidates) {
    if (Test-Path $c) {
        Copy-Item -Force $c "$outDir\firmware-catalog.json"
        break
    }
}

# Stage latest Swift bridge DLL, LightTouchDevice.exe, and firmwarekit.exe if built
$swiftDllCandidates = @(
    "$root\SwiftBridge\.build\out\Products\Release-windows-x86_64\LightTouchSwiftBridge.dll",
    "$root\SwiftBridge\.build\release\LightTouchSwiftBridge.dll",
    "$root\SwiftBridge\.build\out\Products\Debug-windows-x86_64\LightTouchSwiftBridge.dll",
    "$root\SwiftBridge\.build\debug\LightTouchSwiftBridge.dll"
) | Where-Object { Test-Path $_ } | ForEach-Object { Get-Item $_ } | Sort-Object LastWriteTime -Descending
if ($swiftDllCandidates.Count -gt 0) {
    Copy-Item -Force $swiftDllCandidates[0].FullName "$outDir\LightTouchSwiftBridge.dll"
}

$helperCandidates = @(
    "$root\..\Packages\DeviceRuntime\.build\out\Products\Debug-windows-x86_64\LightTouchDevice.exe",
    "$root\..\Packages\DeviceRuntime\.build\debug\LightTouchDevice.exe",
    "$CrossDir\Packages\DeviceRuntime\.build\out\Products\Debug-windows-x86_64\LightTouchDevice.exe",
    "$CrossDir\Packages\DeviceRuntime\.build\debug\LightTouchDevice.exe"
)
foreach ($h in $helperCandidates) {
    if (Test-Path $h) {
        Copy-Item -Force $h "$outDir\LightTouchDevice.exe"
        break
    }
}

$fwCandidates = @(
    "$root\..\Packages\FirmwareKit\.build\debug\firmwarekit.exe",
    "$CrossDir\Packages\FirmwareKit\.build\debug\firmwarekit.exe"
)
foreach ($f in $fwCandidates) {
    if (Test-Path $f) {
        Copy-Item -Force $f "$outDir\firmwarekit.exe"
        break
    }
}

# Build using vcvars64 + cl.exe
$vcvars = "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat"
$sdkInc = "C:\Program Files (x86)\Windows Kits\10\Include\10.0.22621.0\cppwinrt"

$sources = Get-ChildItem "$root\src" -Filter "*.cpp" | Where-Object { $_.Name -ne "pch.cpp" -and -not $_.Name.StartsWith("._") } | ForEach-Object { "`"$($_.FullName)`"" }
$srcList = $sources -join " "

$pchObj = "$buildDir\pch.obj"
$pchFile = "$buildDir\pch.pch"
$pchCmd = ""
if ($RebuildPch -or -not (Test-Path $pchFile) -or -not (Test-Path $pchObj)) {
    $pchCmd = "cl.exe /nologo /utf-8 /std:c++20 /EHsc /bigobj /MD /O2 /Zi /W3 /DUNICODE /D_UNICODE /D_CRT_SECURE_NO_WARNINGS /DWIN32_LEAN_AND_MEAN /DNOMINMAX /I`"$root\src`" /I`"$genInc`" /I`"$sdkInc`" /Yc`"pch.h`" /Fp`"$pchFile`" /Fo`"$pchObj`" /Fd`"$buildDir\vc140.pdb`" /c `"$root\src\pch.cpp`" || exit /b 1"
}

$rcCmd = ""
$resArg = ""
if (Test-Path "$outDir\assets\LightTouch.ico") {
    $rcPath = "$buildDir\app.rc"
    $resPath = "$buildDir\app.res"
    $icoEsc = ("$outDir\assets\LightTouch.ico") -replace '\\', '\\'
    Set-Content -Path $rcPath -Value "1 ICON `"$icoEsc`"" -Encoding ASCII
    $rcCmd = "rc.exe /nologo /fo `"$resPath`" `"$rcPath`" || exit /b 1"
    $resArg = "`"$resPath`""
}

$compileCmd = "cl.exe /nologo /utf-8 /std:c++20 /EHsc /bigobj /MD /O2 /Zi /W3 /DUNICODE /D_UNICODE /D_CRT_SECURE_NO_WARNINGS /DWIN32_LEAN_AND_MEAN /DNOMINMAX /I`"$root\src`" /I`"$genInc`" /I`"$sdkInc`" /Yu`"pch.h`" /Fp`"$pchFile`" /Fo`"$buildDir\\`" /Fd`"$buildDir\vc140.pdb`" /Fe`"$outDir\LightTouchWin.exe`" $srcList `"$pchObj`" $resArg /link /SUBSYSTEM:WINDOWS /MANIFEST:EMBED /MANIFESTINPUT:`"$manifestOut`" user32.lib gdi32.lib advapi32.lib windowsapp.lib d3d11.lib dxgi.lib dwmapi.lib comctl32.lib shell32.lib ole32.lib shlwapi.lib uxtheme.lib windowscodecs.lib || exit /b 1"

$bat = @"
@echo off
call "$vcvars" >nul
$rcCmd
$pchCmd
$compileCmd
"@
$batPath = "$buildDir\do_build.cmd"
Set-Content -Path $batPath -Value $bat -Encoding ASCII
& cmd.exe /c $batPath
if ($LASTEXITCODE -ne 0) {
    throw "Build failed with exit code $LASTEXITCODE"
}
Write-Host "BUILD SUCCEEDED: $outDir\LightTouchWin.exe"
