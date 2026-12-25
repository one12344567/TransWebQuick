#ifndef AppVersion
  #define AppVersion "3.3.0"
#endif
#ifndef TagLabel
  #define TagLabel "v3.3.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\dist\staging\PressTrans-v3.3.0-win-x64"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

#define HasDictionary FileExists(SourceDir + "\dictionary.sqlite")
#define HasOcrModels FileExists(SourceDir + "\ocr\ch_PP-OCRv5_mobile_det.onnx")

[Setup]
AppId={{8D6B7D92-4D5A-4B53-B6D7-F9C02F174B12}
AppName=PressTrans
AppVersion={#AppVersion}
AppVerName=PressTrans {#TagLabel}
AppPublisher=PressTrans
DefaultDirName={autopf}\PressTrans
DefaultGroupName=PressTrans
AllowNoIcons=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir={#OutputDir}
OutputBaseFilename=PressTrans-{#TagLabel}-win-x64-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
AppMutex=Local\PressTransWindowsSingleInstance
UninstallDisplayName=PressTrans
UninstallDisplayIcon={app}\PressTrans.exe

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

#if HasDictionary || HasOcrModels
[Types]
Name: "full"; Description: "Full installation"
Name: "compact"; Description: "Compact installation"
Name: "custom"; Description: "Custom installation"; Flags: iscustom

[Components]
Name: "core"; Description: "PressTrans Core Application"; Types: full compact custom; Flags: fixed
#if HasOcrModels
Name: "ocr"; Description: "Offline High-Precision OCR Models (PP-OCRv5)"; Types: full compact custom
#endif
#if HasDictionary
Name: "dictionary"; Description: "Offline English-Chinese Dictionary (ECDICT)"; Types: full
#endif
#endif

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "autostart"; Description: "Launch PressTrans automatically when Windows starts"; GroupDescription: "Startup:"

[Files]
#if HasDictionary || HasOcrModels
Source: "{#SourceDir}\PressTrans.exe"; DestDir: "{app}"; Components: core; Flags: ignoreversion
Source: "{#SourceDir}\onnxruntime*.dll"; DestDir: "{app}"; Components: core; Flags: ignoreversion skipifsourcedoesntexist
Source: "{#SourceDir}\README.md"; DestDir: "{app}"; Components: core; Flags: ignoreversion skipifsourcedoesntexist
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}"; Components: core; Flags: ignoreversion skipifsourcedoesntexist
#if HasOcrModels
Source: "{#SourceDir}\ocr\*.onnx"; DestDir: "{app}\ocr"; Components: ocr; Flags: ignoreversion
#endif
#if HasDictionary
Source: "{#SourceDir}\dictionary.sqlite"; DestDir: "{app}"; Components: dictionary; Flags: ignoreversion
Source: "{#SourceDir}\ECDICT-LICENSE.txt"; DestDir: "{app}"; Components: dictionary; Flags: ignoreversion skipifsourcedoesntexist
#endif
#else
Source: "{#SourceDir}\PressTrans.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceDir}\onnxruntime*.dll"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "{#SourceDir}\README.md"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "{#SourceDir}\LICENSE"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
#endif

[Icons]
Name: "{group}\PressTrans"; Filename: "{app}\PressTrans.exe"
Name: "{group}\PressTrans Settings"; Filename: "{app}\PressTrans.exe"; Parameters: "--settings"
Name: "{group}\Uninstall PressTrans"; Filename: "{uninstallexe}"
Name: "{autodesktop}\PressTrans"; Filename: "{app}\PressTrans.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "PressTrans"; ValueData: """{app}\PressTrans.exe"" --silent"; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\PressTrans.exe"; Parameters: "--settings"; Description: "Open PressTrans Settings"; Flags: nowait postinstall skipifsilent
