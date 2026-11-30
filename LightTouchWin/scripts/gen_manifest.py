import sys
import xml.etree.ElementTree as ET

def main():
    appx_manifest = sys.argv[1]
    out_manifest = sys.argv[2]

    tree = ET.parse(appx_manifest)
    root = tree.getroot()

    # Collect all ActivatableClass elements grouped by Dll Path
    files = {}
    for elem in root.iter():
        if elem.tag.endswith("InProcessServer"):
            dll_path = None
            classes = []
            for child in elem:
                if child.tag.endswith("Path"):
                    dll_path = child.text.strip()
                elif child.tag.endswith("ActivatableClass"):
                    acid = child.attrib.get("ActivatableClassId")
                    tm = child.attrib.get("ThreadingModel", "both")
                    if acid:
                        classes.append((acid, tm))
            if dll_path and classes:
                files.setdefault(dll_path, []).extend(classes)

    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<assembly manifestVersion="1.0" xmlns="urn:schemas-microsoft-com:asm.v1" xmlns:asmv3="urn:schemas-microsoft-com:asm.v3">',
        '  <assemblyIdentity version="1.0.0.0" name="LightTouch.Windows"/>',
        '  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">',
        '    <application>',
        '      <!-- Windows 10 / 11 with XAML Islands support -->',
        '      <maxversiontested Id="10.0.22621.0"/>',
        '      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>',
        '    </application>',
        '  </compatibility>',
        '  <application xmlns="urn:schemas-microsoft-com:asm.v3">',
        '    <windowsSettings>',
        '      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>',
        '      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2</dpiAwareness>',
        '    </windowsSettings>',
        '  </application>',
        '  <dependency>',
        '    <dependentAssembly>',
        '      <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>',
        '    </dependentAssembly>',
        '  </dependency>',
    ]

    for dll_path, classes in files.items():
        lines.append(f'  <file name="{dll_path}">')
        for acid, tm in classes:
            lines.append(f'    <activatableClass name="{acid}" threadingModel="{tm}" xmlns="urn:schemas-microsoft-com:winrt.v1"/>')
        lines.append('  </file>')

    lines.append('</assembly>')
    with open(out_manifest, 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')
    print(f"Generated {out_manifest} with {sum(len(c) for c in files.values())} WinRT classes")

if __name__ == "__main__":
    main()
