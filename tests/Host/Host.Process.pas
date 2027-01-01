unit Host.Process;

interface

uses
  System.SysUtils, System.Classes;

type
  TArgs = TArray<string>;

  TEnvironment = record
  private
    FValues: TArgs;
  public
    function WithValues(const Overrides: array of string): TEnvironment;
    function Get(const Name: string): string;
  end;

  TChild = class
  private
    FPid, FCode: Integer;
    FLog, FName: string;
  public
    constructor Create(const Env: TEnvironment; const Args: array of string; const Log: string;
      const Input: string = '/dev/null'; const Errors: string = '');
    destructor Destroy; override;
    function Running: Boolean;
    procedure Wait(Timeout: Integer; Expected: Integer = 0);
    procedure Await(const Ready: TFunc<Boolean>; Timeout: Integer = 8000);
    procedure AwaitLine(const Pattern: string);
    function Output: string;
  end;

  TDesktop = class
  private
    FBus, FServer: TChild;
    FHome: string;
  public
    Env: TEnvironment;
    constructor Create(const Backend, Logs: string; Scale: Integer = 1);
    destructor Destroy; override;
  end;

  TLibrary = record
    Handle: NativeUInt;
    class function Open(const Name: UTF8String): TLibrary; static;
    function Symbol(const Name: UTF8String): Pointer;
  end;

procedure Require(Condition: Boolean; const Reason: string);
function HostExe: string;
function Bin(const Name: string): string;
function ReadText(const Path: string): string;
procedure WriteText(const Path, Value: string);
function Command(const Env: TEnvironment; const Args: array of string; Timeout: Integer = 6000): string;
procedure AnnounceX11;

implementation

uses
  System.IOUtils, System.Math, System.RegularExpressions, Posix.Base, Posix.Dirent, Posix.Dlfcn, Posix.Fcntl, Posix.Unistd,
  Posix.SysWait, Posix.Signal, Posix.Errno, FireLinux.Posix;

function mkdtemp(Template: PAnsiChar): PAnsiChar; cdecl; external libc;

procedure Require(Condition: Boolean; const Reason: string);
begin
  if not Condition then
    raise Exception.Create(Reason);
end;

function HostExe: string;
begin
  Result := ExpandFileName(ParamStr(0));
end;

function Bin(const Name: string): string;
begin
  Result := ExtractFilePath(HostExe) + Name;
end;

function ReadText(const Path: string): string;
begin
  Result := TFile.ReadAllText(Path, TEncoding.UTF8);
end;

procedure WriteText(const Path, Value: string);
begin
  TFile.WriteAllBytes(Path, TEncoding.UTF8.GetBytes(Value));
end;

class function TLibrary.Open(const Name: UTF8String): TLibrary;
begin
  Result.Handle := dlopen(PAnsiChar(Name), RTLD_NOW);
  if Result.Handle = 0 then
    raise Exception.Create(UTF8ToString(dlerror));
end;

function TLibrary.Symbol(const Name: UTF8String): Pointer;
begin
  Result := dlsym(Handle, PAnsiChar(Name));
  if Result = nil then
    raise Exception.Create(UTF8ToString(dlerror));
end;

function TEnvironment.WithValues(const Overrides: array of string): TEnvironment;
begin
  Result.FValues := Copy(FValues);
  for var Entry in Overrides do
  begin
    var Key := Entry.Split(['='], 2)[0] + '=';
    for var I := High(Result.FValues) downto 0 do
      if Result.FValues[I].StartsWith(Key) then
        Delete(Result.FValues, I, 1);
    // A name without '=' removes the variable, e.g. DISPLAY in the no-server test.
    if Entry.Contains('=') then
      Result.FValues := Result.FValues + [Entry];
  end;
end;

function TEnvironment.Get(const Name: string): string;
begin
  for var Entry in FValues do
    if Entry.StartsWith(Name + '=') then
      Exit(Entry.Substring(Name.Length + 1));
  Result := '';
end;

type
  TStringsForExec = record
    Bytes: TArray<UTF8String>;
    Items: TArray<PAnsiChar>;
    procedure Prepare(const Values: array of string);
  end;

procedure TStringsForExec.Prepare(const Values: array of string);
begin
  SetLength(Bytes, Length(Values));
  SetLength(Items, Length(Values) + 1);
  for var I := 0 to High(Values) do
  begin
    Bytes[I] := UTF8String(Values[I] + #0);
    Items[I] := PAnsiChar(Bytes[I]);
  end;
end;

function InheritedDescriptors(Keep: Integer): TArray<Integer>;
begin
  // WSL and the Delphi runtime can leave pipes and terminal descriptors open across exec.
  Result := nil;
  var Dir := opendir('/proc/self/fd');
  if Dir = nil then
    RaiseLastOSError;
  try
    while True do
    begin
      var Entry := readdir(Dir);
      if Entry = nil then
        Break;
      var Fd := StrToIntDef(UTF8ToString(PAnsiChar(@Entry^.d_name[0])), -1);
      if (Fd > 2) and (Fd <> Keep) and (fcntl(Fd, F_GETFD) = 0) then
        Result := Result + [Fd];
    end;
  finally
    closedir(Dir);
  end;
end;

constructor TChild.Create(const Env: TEnvironment; const Args: array of string; const Log, Input, Errors: string);
var
  Argv, Envp: TStringsForExec;
  Exe, Home: UTF8String;
  InFd, OutFd, ErrFd: Integer;
begin
  inherited Create;
  FLog := Log;
  FName := Args[0];
  Exe := UTF8String(FName);
  if not FName.StartsWith('/') then
    Exe := '/usr/bin/' + Exe;
  Require(access(PAnsiChar(Exe), X_OK) = 0, 'Executable missing or not runnable: ' + string(Exe));
  Home := UTF8String(Env.Get('HOME'));
  Require(Home <> '', 'Missing private HOME');
  Argv.Prepare(Args);
  Envp.Prepare(Env.FValues);
  InFd := -1;
  OutFd := -1;
  ErrFd := -1;
  try
    InFd := __open(PAnsiChar(UTF8String(Input)), O_RDONLY);
    OutFd := __open(PAnsiChar(UTF8String(Log)), O_WRONLY or O_CREAT or O_TRUNC, $180);
    if Errors <> '' then
      ErrFd := __open(PAnsiChar(UTF8String(Errors)), O_WRONLY or O_CREAT or O_TRUNC, $180)
    else
      ErrFd := dup(OutFd);
    if (InFd < 0) or (OutFd < 0) or (ErrFd < 0) then
      RaiseLastOSError;
    var CloseList := InheritedDescriptors(StrToIntDef(Env.Get('WAYLAND_SOCKET'), -1));
    // Prepare all managed data before fork. No shell expansion, inherited display or session bus.
    FPid := fork;
    if FPid < 0 then
      RaiseLastOSError;
    if FPid = 0 then
    begin
      if (setsid < 0) or (__chdir(PAnsiChar(Home)) <> 0) or
        (dup2(InFd, 0) < 0) or (dup2(OutFd, 1) < 0) or (dup2(ErrFd, 2) < 0) then
        _exit(126);
      for var I := 0 to High(CloseList) do
        __close(CloseList[I]);
      execve(PAnsiChar(Exe), @Argv.Items[0], @Envp.Items[0]);
      _exit(127);
    end;
  finally
    CloseFd(InFd);
    CloseFd(OutFd);
    CloseFd(ErrFd);
  end;
end;

function TChild.Running: Boolean;
var
  Status, P: Integer;
begin
  if FPid <= 0 then
    Exit(False);
  repeat
    P := waitpid(FPid, @Status, WNOHANG);
  until (P >= 0) or (errno <> EINTR);
  if P < 0 then
    RaiseLastOSError;
  if P = 0 then
    Exit(True);
  if Status and $7F <> 0 then
    FCode := -(Status and $7F)
  else
    FCode := (Status shr 8) and $FF;
  // A timed-out process may leave workers behind after its own exit.
  kill(-FPid, SIGKILL);
  FPid := 0;
  Result := False;
end;

destructor TChild.Destroy;
begin
  if FPid > 0 then
  begin
    kill(-FPid, SIGTERM);
    var Deadline := MonotonicMs + 1500;
    while Running and (MonotonicMs < Deadline) do
      TThread.Sleep(10);
    if FPid > 0 then
    begin
      kill(-FPid, SIGKILL);
      kill(FPid, SIGKILL); // also cover failure before setsid
      while Running do
        TThread.Sleep(5);
    end;
  end;
  inherited;
end;

function TChild.Output: string;
begin
  Result := ReadText(FLog);
end;

procedure TChild.Wait(Timeout, Expected: Integer);
begin
  var Deadline := MonotonicMs + Timeout;
  while Running do
  begin
    Require(MonotonicMs < Deadline, 'Timeout: ' + FName);
    TThread.Sleep(10);
  end;
  if FCode <> Expected then
  begin
    var Detail := Output.Trim;
    raise Exception.CreateFmt('%s exited with %d: %s', [FName, FCode, Detail.Substring(Max(0, Detail.Length - 400))]);
  end;
end;

procedure TChild.Await(const Ready: TFunc<Boolean>; Timeout: Integer);
begin
  var Deadline := MonotonicMs + Timeout;
  while not Ready() do
  begin
    if not Running or (MonotonicMs >= Deadline) then
      raise Exception.CreateFmt('%s startup failed, see %s', [FName, FLog]);
    TThread.Sleep(20);
  end;
end;

procedure TChild.AwaitLine(const Pattern: string);
begin
  Await(function: Boolean begin Result := TRegEx.IsMatch(Output, Pattern, [roMultiLine]) end);
end;

function Command(const Env: TEnvironment; const Args: array of string; Timeout: Integer): string;
begin
  var Proc := TChild.Create(Env, Args, Env.Get('HOME') + '/command.log');
  try
    Proc.Wait(Timeout);
    Result := Proc.Output.Trim;
  finally
    Proc.Free;
  end;
end;

procedure AnnounceX11;
begin
  Writeln(GetEnvironmentVariable('DISPLAY'), ' ', GetEnvironmentVariable('XAUTHORITY'));
  Flush(Output);
  while True do
    TThread.Sleep(60000);
end;

constructor TDesktop.Create(const Backend, Logs: string; Scale: Integer);
begin
  inherited Create;
  var Template := TEncoding.UTF8.GetBytes('/tmp/firelinux-XXXXXX' + #0);
  if mkdtemp(PAnsiChar(Template)) = nil then
    RaiseLastOSError;
  FHome := UTF8ToString(PAnsiChar(Template));
  Env := Env.WithValues(['HOME=' + FHome, 'XDG_RUNTIME_DIR=' + FHome, 'TMPDIR=' + FHome,
    'PATH=/usr/bin:/bin', 'LANG=C.UTF-8', 'FIRELINUX_BACKEND=' + Backend, 'FIRELINUX_PRIVATE_TEST=1',
    'FIRELINUX_LOG=2', 'FIRELINUX_X11_SCALES=LEFT=2;ABOVE=1.5;INVALID=99', 'FIRELINUX_X11_SCALE=1',
    'LIBGL_ALWAYS_SOFTWARE=1', 'DBUS_SESSION_BUS_ADDRESS=unix:path=' + FHome + '/bus']);
  // Deliberately omit service activation: a fallback test must never open the user's portal.
  WriteText(FHome + '/bus.conf', '<busconfig><type>session</type><listen>unix:path=' + FHome + '/bus</listen>' +
    '<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>' +
    '<allow own="*"/></policy></busconfig>');
  FBus := TChild.Create(Env, ['dbus-daemon', '--nofork', '--config-file', FHome + '/bus.conf'], Logs + Backend + '-bus.log');
  FBus.Await(function: Boolean begin Result := FileExists(FHome + '/bus') end);
  if Backend = 'x11' then
  begin
    FServer := TChild.Create(Env, ['xvfb-run', '-a', '-s', '-screen 0 1440x900x24 -noreset',
      HostExe, '--announce-x11'], Logs + 'Xvfb.log');
    FServer.AwaitLine('^:\d+ /');
    var M := TRegEx.Match(FServer.Output, '^(:\d+) (/.+)$', [roMultiLine]);
    Require(M.Success and M.Groups[2].Value.StartsWith(FHome + '/'), 'Invalid private Xauthority');
    Env := Env.WithValues(['DISPLAY=' + M.Groups[1].Value, 'XAUTHORITY=' + M.Groups[2].Value]);
  end
  else
  begin
    Env := Env.WithValues(['WAYLAND_DISPLAY=private']);
    var Args: TArgs := ['weston'];
    if Command(Env, ['weston', '--help']).Contains('--renderer=') then
      Args := Args + ['--backend=headless', '--renderer=pixman', '--no-config', '--scale=' + Scale.ToString]
    else
    begin
      // Weston 8 accepts --scale on X11 but only the output configuration on headless.
      var Config := FHome + '/weston.ini';
      WriteText(Config, '[output]'#10'name=headless'#10'mode=1440x900'#10'scale=' + Scale.ToString + #10);
      Args := Args + ['--backend=headless-backend.so', '--use-pixman', '--config=' + Config];
    end;
    FServer := TChild.Create(Env, Args + ['--socket=private', '--idle-time=0',
      '--width=1440', '--height=900'], Logs + 'weston-' + Scale.ToString + '.log');
    FServer.Await(function: Boolean begin Result := FileExists(FHome + '/private') end);
  end;
end;

destructor TDesktop.Destroy;
begin
  FServer.Free;
  FBus.Free;
  if FHome <> '' then
    TDirectory.Delete(FHome, True);
  inherited;
end;

end.
