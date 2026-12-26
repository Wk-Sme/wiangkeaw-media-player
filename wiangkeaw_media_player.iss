#define MyAppName "WiangKaew Media Player"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "Wk-Sme"

#ifndef AppSource
  #define AppSource "build\windows\x64\runner\Release"
#endif
#ifndef WebView2Bootstrapper
  #define WebView2Bootstrapper "build\installer\prerequisites\MicrosoftEdgeWebView2Setup.exe"
#endif

[Setup]
AppId={{B4E63A29-9C91-4E92-A3D2-9F2A7B6C1D40}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\WiangKaew Media Player
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputDir=..\..\build\installer
OutputBaseFilename=WiangKaew-Media-Player-Setup
UninstallDisplayIcon={app}\wiangkeaw_media_player.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64
PrivilegesRequired=admin
CloseApplications=yes

[Tasks]
Name: "desktopicon"; Description: "สร้างไอคอนบน Desktop"; GroupDescription: "ไอคอนเพิ่มเติม:"

[Files]
Source: "{#AppSource}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#WebView2Bootstrapper}"; DestDir: "{tmp}"; Flags: deleteafterinstall

[Icons]
Name: "{autoprograms}\WiangKaew Media Player"; Filename: "{app}\wiangkeaw_media_player.exe"
Name: "{autodesktop}\WiangKaew Media Player"; Filename: "{app}\wiangkeaw_media_player.exe"; Tasks: desktopicon

[Run]
Filename: "{tmp}\MicrosoftEdgeWebView2Setup.exe"; Parameters: "/silent /install"; StatusMsg: "กำลังติดตั้ง WebView2 Runtime สำหรับ YouTube..."; Flags: waituntilterminated
Filename: "{app}\wiangkeaw_media_player.exe"; Description: "เปิด WiangKaew Media Player"; Flags: nowait postinstall skipifsilent
