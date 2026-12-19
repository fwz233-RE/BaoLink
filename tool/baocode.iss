; The Windows installer for BaoLink, compiled by tool/build_windows.dart.
;
; Uses its own distinct AppId and {autopf}\BaoLink install directory so
; BaoLink and BaoCode can coexist side-by-side on the same Windows PC.

#ifndef BundleDir
  #error BundleDir is not defined: pass /DBundleDir=<release bundle folder>
#endif
#ifndef AppVersion
  #error AppVersion is not defined: pass /DAppVersion=<version from pubspec.yaml>
#endif
#ifndef OutDir
  #error OutDir is not defined: pass /DOutDir=<folder for the installer>
#endif

#ifndef Edition
  #define Edition ""
#endif

#ifndef Arch
  #define Arch "x64"
#endif

#define VersionNumber Copy(AppVersion, 1, Pos("+", AppVersion) - 1)
#if Pos("+", AppVersion) == 0
  #undef VersionNumber
  #define VersionNumber AppVersion
#endif

[Setup]
AppId={{b4a011e8-7c42-4d9a-9f31-8b2c5e6d10a4}
AppName=BaoLink
AppVersion={#VersionNumber}
AppPublisher=BaoLink Contributors
AppPublisherURL=https://github.com/fwz233-RE/BaoLink
AppSupportURL=https://github.com/fwz233-RE/BaoLink/issues
AppUpdatesURL=https://github.com/fwz233-RE/BaoLink/releases
AppVerName=BaoLink {#VersionNumber}
DefaultDirName={autopf}\BaoLink
DefaultGroupName=BaoLink
UninstallDisplayName=BaoLink
UninstallDisplayIcon={app}\baolink.exe
OutputBaseFilename=BaoLink-{#VersionNumber}-windows-{#Arch}-setup{#Edition}
OutputDir={#OutDir}
VersionInfoVersion={#VersionNumber}.0
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
#if Arch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
RedirectionGuard=no
DisableProgramGroupPage=yes
CloseApplications=force
SetupLogging=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; \
  GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "addtopath"; Description: "Add BaoLink to the PATH"; \
  GroupDescription: "Other:"; Flags: unchecked

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; \
  Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\BaoLink"; Filename: "{app}\baolink.exe"
Name: "{group}\{cm:UninstallProgram,BaoLink}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\BaoLink"; Filename: "{app}\baolink.exe"; Tasks: desktopicon; Check: NeedsDesktopIcon

[Registry]
Root: HKLM; Subkey: "SYSTEM\CurrentControlSet\Control\Session Manager\Environment"; \
  ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; \
  Tasks: addtopath; Check: IsAdminInstallMode and NeedsAddPath(ExpandConstant('{app}'), True)
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; \
  ValueData: "{olddata};{app}"; Tasks: addtopath; \
  Check: (not IsAdminInstallMode) and NeedsAddPath(ExpandConstant('{app}'), False)
Root: HKCU; Subkey: "Software\Microsoft\Windows\Windows Error Reporting\RuntimeExceptionHelperModules"; \
  ValueType: dword; ValueName: "{app}\baocode_wer.dll"; ValueData: 0; \
  Flags: uninsdeletevalue; Check: not IsAdminInstallMode
Root: HKA; Subkey: "Software\Classes\baolink"; ValueType: string; \
  ValueName: ""; ValueData: "URL:BaoLink"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\baolink"; ValueType: string; \
  ValueName: "URL Protocol"; ValueData: ""
Root: HKA; Subkey: "Software\Classes\baolink\DefaultIcon"; ValueType: string; \
  ValueName: ""; ValueData: """{app}\baolink.exe"",0"
Root: HKA; Subkey: "Software\Classes\baolink\shell\open\command"; \
  ValueType: string; ValueName: ""; \
  ValueData: """{app}\baolink.exe"" --baocode-link ""%1"""

[Run]
Filename: "{app}\baolink.exe"; Description: "{cm:LaunchProgram,BaoLink}"; \
  Flags: nowait postinstall skipifsilent
Filename: "{app}\baolink.exe"; Flags: nowait runasoriginaluser; \
  Check: RelaunchRequested

[Code]
const
  SYNCHRONIZE = $00100000;
  WaitPidTimeout = 120000;

function OpenProcess(dwDesiredAccess: DWORD; bInheritHandle: BOOL;
  dwProcessId: DWORD): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(hHandle: THandle; dwMilliseconds: DWORD): DWORD;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(hObject: THandle): BOOL;
  external 'CloseHandle@kernel32.dll stdcall';

procedure WaitForAppToQuit;
var
  I, Pid: Integer;
  Arg: String;
  App: THandle;
begin
  Pid := 0;
  for I := 1 to ParamCount do
  begin
    Arg := ParamStr(I);
    if CompareText(Copy(Arg, 1, 9), '/WAITPID=') = 0 then
    begin
      Pid := StrToIntDef(Copy(Arg, 10, MaxInt), 0);
      Break;
    end;
  end;
  if Pid <= 0 then
    Exit;
  App := OpenProcess(SYNCHRONIZE, False, Pid);
  if App = 0 then
    Exit;
  WaitForSingleObject(App, WaitPidTimeout);
  CloseHandle(App);
end;

function InitializeSetup: Boolean;
begin
  WaitForAppToQuit;
  Result := True;
end;

function RelaunchRequested: Boolean;
var
  I: Integer;
begin
  Result := False;
  if not WizardSilent then
    Exit;
  for I := 1 to ParamCount do
    if CompareText(ParamStr(I), '/RELAUNCH') = 0 then
    begin
      Result := True;
      Exit;
    end;
end;

function NeedsDesktopIcon: Boolean;
var
  RootKey: Integer;
  PrevDir: String;
begin
  if RelaunchRequested then
  begin
    Result := False;
    Exit;
  end;
  if not FileExists(ExpandConstant('{autodesktop}\BaoLink.lnk')) then
  begin
    Result := True;
    Exit;
  end;
  if IsAdminInstallMode then
    RootKey := HKEY_LOCAL_MACHINE
  else
    RootKey := HKEY_CURRENT_USER;
  if not RegQueryStringValue(RootKey,
    'Software\Microsoft\Windows\CurrentVersion\Uninstall\' +
    '{b4a011e8-7c42-4d9a-9f31-8b2c5e6d10a4}_is1',
    'Inno Setup: App Path', PrevDir) then
  begin
    Result := True;
    Exit;
  end;
  Result := CompareText(RemoveBackslashUnlessRoot(PrevDir),
    RemoveBackslashUnlessRoot(ExpandConstant('{app}'))) <> 0;
end;

function NeedsAddPath(Param: string; Machine: Boolean): Boolean;
var
  Path: String;
  Subkey: String;
  RootKey: Integer;
begin
  if Machine then
  begin
    RootKey := HKEY_LOCAL_MACHINE;
    Subkey := 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment';
  end
  else
  begin
    RootKey := HKEY_CURRENT_USER;
    Subkey := 'Environment';
  end;

  if not RegQueryStringValue(RootKey, Subkey, 'Path', Path) then
  begin
    Result := True;
    Exit;
  end;
  Result := Pos(';' + Uppercase(Param) + ';', ';' + Uppercase(Path) + ';') = 0;
end;
