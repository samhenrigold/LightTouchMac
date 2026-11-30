# LightTouchWin

Native Windows (WinUI 3 + Windows App SDK) frontend for Light Touch, built in Swift 6 on top of the shared `LightTouchCore`, `HostRuntime`, `FirmwareKit`, `LegacyStore`, `ZipArchive`, and `LightTouchPresentation` packages.

## Prerequisites (Windows x86-64)

- Swift 6.4+ for Windows
- Windows App Runtime (matching the `.winmd` version used with `swiftwinrt.exe`)
- `swiftwinrt.exe` (0.6.0+) to generate the statically linked WinRT bindings into `Sources/{CWinRT,WindowsFoundation,UWP,WinAppSDK,WinUI}`
- `win-include` (`zlib.h`, `zconf.h`, `sqlite3.h`) and `win-libs` (`z.lib`, `sqlite3.lib`)

## Build

```cmd
cd Packages\LightTouchWin
swift build -Xcc -I..\..\win-include -Xswiftc -L -Xswiftc ..\..\win-libs
```

Stage `Microsoft.WindowsAppRuntime.Bootstrap.dll`, `zlib1.dll`, and `LightTouchWin.exe.manifest` next to `.build\debug\LightTouchWin.exe` before launching.
