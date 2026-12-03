; Inno Setup script — FocusFence (Free Tester & Steam All-in-One Package)
; Build payload first:
;   1. flutter build windows --release
;   2. powershell -File steam_release\scripts\Prepare-SteamAndInstallerPayload.ps1
;   3. "C:\Program Files (x86)\Inno Setup 6\ISCC.exe" installer_script.iss

#define MyAppName "FocusFence"
#define MyAppVersion "1.0.0"
#define MyAppVersionFull "1.0.0.572"
#define MyAppPublisher "FocusFence Studio"
#define MyAppExeName "FocusFense.exe"
#define MyStagingDir "steam_staging"

[Setup]
AppId={{A7B3C9E1-6VPN-BLOCKER-2026-FLUTTER-WIN}}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersionFull}
AppPublisher={#MyAppPublisher}
AppPublisherURL=https://github.com/delight0517/FocusFense-Source
DefaultDirName={localappdata}\Programs\FocusFenceBundle
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputDir=installer_output
OutputBaseFilename=FocusFence_AllInOne_Free_Setup
Compression=lzma2/fast
SolidCompression=no
WizardStyle=modern
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=assets\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName} (All-in-One Free Tester)
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "korean"; MessagesFile: "compiler:Languages\Korean.isl"

[Types]
Name: "full"; Description: "전체 패키지 설치 (FocusFence + 3F Browser + AI Account Router)"
Name: "compact"; Description: "FocusFence 코어만 설치 (포모도로 + AIEB 책 설정 포함)"
Name: "custom"; Description: "사용자 지정 설치"; Flags: iscustom

[Components]
Name: "core"; Description: "FocusFence 코어 + 내장 빈티지 포모도로 + AIEB 책 설정"; Types: full compact custom; Flags: fixed
Name: "browser3f"; Description: "3F Browser (브라우저 시간 소실 관리 번들)"; Types: full custom
Name: "airouter"; Description: "AI Account Router (내 AI 계정 로컬 멀티 라우터)"; Types: full custom

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: checkedonce
Name: "browsericon"; Description: "바탕화면에 3F Browser 바로가기 만들기"; GroupDescription: "{cm:AdditionalIcons}"; Components: browser3f; Flags: unchecked

[Files]
; Core FocusFence + Pomodoro + AIEB integration + standard_user_mode.json
Source: "{#MyStagingDir}\core\*"; DestDir: "{app}"; Components: core; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "tools\Uninstall-BundleClean.ps1"; DestDir: "{app}\tools"; Components: core; Flags: ignoreversion
Source: "assets\app_icon.ico"; DestDir: "{app}"; Components: core; Flags: ignoreversion
; Bundled 3F Browser
Source: "{#MyStagingDir}\3FBrowser\*"; DestDir: "{app}\3FBrowser"; Components: browser3f; Flags: ignoreversion recursesubdirs createallsubdirs
; Bundled AI Account Router (runtime + pristine source)
Source: "{#MyStagingDir}\AIAccountRouter\*"; DestDir: "{app}\AIAccountRouter"; Components: airouter; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\app_icon.ico"; Components: core
Name: "{autoprograms}\{#MyAppName} (3F Browser)"; Filename: "{app}\3FBrowser\3F.Browser.exe"; Components: browser3f
Name: "{autoprograms}\{#MyAppName} (AI Account Router)"; Filename: "{app}\AIAccountRouter\run-router.bat"; WorkingDir: "{app}\AIAccountRouter"; Components: airouter
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\app_icon.ico"; Tasks: desktopicon; Components: core
Name: "{autodesktop}\3F Browser"; Filename: "{app}\3FBrowser\3F.Browser.exe"; Tasks: browsericon; Components: browser3f

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\tools\Uninstall-BundleClean.ps1"" -InstallDir ""{app}"" -RemoveBundledRouterState"; Flags: runhidden waituntilterminated; RunOnceId: "FocusFenceBundleClean"

[UninstallDelete]
Type: filesandordirs; Name: "{app}"
