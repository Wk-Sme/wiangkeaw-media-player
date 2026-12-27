#ifndef AppSource
  #error AppSource was not provided by the build workflow.
#endif
#ifndef WebView2Bootstrapper
  #error WebView2Bootstrapper was not provided by the build workflow.
#endif

#define MyAppName "WiangKaew Media Player"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "Wk-Sme"
#define MyAppExeName "wiangkeaw_media_player.exe"

[Setup]
AppId={{A61F2B18-9E8A-4C67-9C2D-31F4B4BDBA41}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\WiangKaew Media Player
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputBaseFilename=WiangKaew-Media-Player-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64
UninstallDisplayIcon={app}\{#MyAppExeName}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked

[Files]
Source: "{#AppSource}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#WebView2Bootstrapper}"; DestDir: "{tmp}"; DestName: "MicrosoftEdgeWebView2Setup.exe"; Flags: deleteafterinstall

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{tmp}\MicrosoftEdgeWebView2Setup.exe"; Parameters: "/silent /install"; StatusMsg: "Installing Microsoft Edge WebView2 Runtime..."; Flags: waituntilterminated
Filename: "{app}\{#MyAppExeName}"; Description: "Launch {#MyAppName}"; Flags: postinstall nowait skipifsilent
