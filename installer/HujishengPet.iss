; 槲寄生桌宠 - Inno Setup 安装脚本
; 编译：ISCC.exe /DAppVersion=14.0.0 installer\HujishengPet.iss
#ifndef AppVersion
  #define AppVersion "14.0.2"
#endif
#define MyAppName "槲寄生桌宠"
#define MyAppPublisher "Justin"
#define MyAppExeName "HujishengPet.exe"
#define MyAppId "{{9D9851FF-6525-4770-8894-6E20807D6562}"
#define PayloadDir "..\build\payload"
#define OutputDir "..\dist"
#ifndef RepoUrl
  #define RepoUrl "https://github.com/REPLACE_ME/hujisheng-desktop-pet"
#endif

[Setup]
AppId={#MyAppId}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppVerName={#MyAppName} v{#AppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#RepoUrl}
AppSupportURL={#RepoUrl}/issues
AppUpdatesURL={#RepoUrl}/releases
DefaultDirName={localappdata}\Programs\HujishengPet
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#OutputDir}
OutputBaseFilename=HujishengPet-Setup-{#AppVersion}
SetupIconFile=assets\icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
CloseApplications=no
RestartIfNeededByRun=no
VersionInfoVersion={#AppVersion}.0
VersionInfoProductName={#MyAppName}
VersionInfoCompany={#MyAppPublisher}
VersionInfoDescription={#MyAppName} 安装程序
SetupLogging=yes
UsePreviousAppDir=yes
UsePreviousGroup=yes
UsePreviousTasks=yes
DisableReadyPage=no

[Languages]
Name: "chinesesimp"; MessagesFile: "Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式："; Flags: checkedonce

[Files]
; payload 由 scripts\build.ps1 从 app\ 生成，已排除密钥、用户数据、日志、旧运行缓存。
Source: "{#PayloadDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"
Name: "{group}\使用说明"; Filename: "{app}\使用说明.md"
Name: "{group}\卸载 {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "立即启动 {#MyAppName}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\stop-old-pet.ps1"""; Flags: runhidden waituntilterminated; RunOnceId: "StopPet"
Filename: "{win}\System32\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\stop-voice-api.ps1"""; Flags: runhidden waituntilterminated; RunOnceId: "StopVoice"

[UninstallDelete]
Type: filesandordirs; Name: "{app}\voice-runtime"
Type: filesandordirs; Name: "{app}\runtime"
Type: filesandordirs; Name: "{app}\voice-lite\__pycache__"
Type: filesandordirs; Name: "{app}\voice-training\__pycache__"

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ScriptPath: String;
  PowerShell: String;
  ResultCode: Integer;
begin
  Result := '';
  PowerShell := ExpandConstant('{win}\System32\WindowsPowerShell\v1.0\powershell.exe');
  // 升级/覆盖安装前先停掉旧实例和本应用语音服务（首次安装时脚本不存在，直接跳过）。
  ScriptPath := ExpandConstant('{app}\stop-old-pet.ps1');
  if FileExists(ScriptPath) then
    Exec(PowerShell, '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ScriptPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  ScriptPath := ExpandConstant('{app}\stop-voice-api.ps1');
  if FileExists(ScriptPath) then
    Exec(PowerShell, '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + ScriptPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;
