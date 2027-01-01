unit Host.Suite;

interface

function RunSuite: Integer;

implementation

uses
  System.SysUtils, System.IOUtils, System.Math, System.StrUtils, System.RegularExpressions,
  FireLinux.Posix, Host.Process, Host.Results, Host.Desktop, Host.Wayland, Host.Payloads;

type
  TScenario = (ProgramCheck, WaylandCheck, DesktopCheck);
  TSuite = class
  private
    FAssets, FLogs, FStyles: string;
    FMatch: TRegEx;
    FSkia, FSkipGpu, FStress: Boolean;
    FResults: TResults;
    FEnv: TEnvironment;
    FBackend: string;
    FScenes: array[0..2] of TBytes;
    procedure CheckOutput(const Name, Tag, LabelText, Log: string; const Args: TArgs);
    procedure Run(const Name: string; const Args: TArgs = nil; const Tag: string = '';
      const Extra: TArgs = nil; Kind: TScenario = ProgramCheck; Portal: Integer = 0);
    procedure Skip(const Name, Reason: string);
    procedure Demo;
    procedure Common;
    procedure Scenes;
    procedure X11;
    procedure Wayland;
    procedure Desktop(const Backend: string; Scale: Integer);
  public
    constructor Create;
    destructor Destroy; override;
    function Execute: Integer;
  end;

constructor TSuite.Create;
begin
  inherited Create;
  Require(ParamCount > 0, 'Usage: FireLinuxTests <Hello assets> [--skia] [--stress] [--skip-gpu] [--style-dir path] [--match regex]');
  FAssets := IncludeTrailingPathDelimiter(ExpandFileName(ParamStr(1)));
  FLogs := Bin('results/');
  ForceDirectories(FLogs);
  var Pattern := '.*';
  var I := 2;
  while I <= ParamCount do
  begin
    var Option := ParamStr(I);
    if Option = '--skia' then
      FSkia := True
    else if Option = '--stress' then
      FStress := True
    else if Option = '--skip-gpu' then
      FSkipGpu := True
    else if (Option = '--style-dir') or (Option = '--match') then
    begin
      Inc(I);
      Require(I <= ParamCount, 'Missing value for ' + Option);
      if Option = '--style-dir' then
        FStyles := IncludeTrailingPathDelimiter(ExpandFileName(ParamStr(I)))
      else
        Pattern := ParamStr(I);
    end
    else
      raise EArgumentException.Create('Unknown option: ' + Option);
    Inc(I);
  end;
  FMatch := TRegEx.Create(Pattern);
  FResults := TResults.Create(FLogs);
end;

destructor TSuite.Destroy;
begin
  FResults.Free;
  inherited;
end;

procedure TSuite.CheckOutput(const Name, Tag, LabelText, Log: string; const Args: TArgs);
  procedure Expect(const Patterns: array of string);
  begin
    for var Pattern in Patterns do
      Require(TRegEx.IsMatch(Log, Pattern), 'Missing: ' + Pattern);
  end;
begin
  Require(not TRegEx.IsMatch(Log, '\[hello\] exception|Unhandled FMX exception|FireLinux: error:', [roIgnoreCase]),
    'Runtime error in log');
  if Name = 'Hello' then
  begin
    Expect(['drop-down open True', 'drop-down closed True', 'maximized True', 'selftest: done', '\[hello\] destroyed']);
    if Tag = '-titlebar' then
    begin
      Expect(['frame: service found', 'decorated False, form 760x480, client 760x480', 'restored True',
        'decorations on: decorated True', 'decorations off: decorated False',
        'size from code: form 800x500, client 800x500', 'size from code again: form 760x480, client 760x480']);
      if FBackend = 'wayland' then
        Expect(['buffer 760x480, scale 1\.00']);
    end
    else
      Expect(['synchronize from a thread, on the main thread True', 'queue from a thread, on the main thread True',
        'selftest clipboard', 'second form freed', 'restored [1-9]\d*x[1-9]\d*', 'modal result 4']);
  end
  else if Name = 'Form3DChecks' then
  begin
    var Prefix := IfThen(Args[0] = 'vulkan', 'Vulkan WSI: ', 'OpenGL: EGL window ');
    var Direct := TRegEx.IsMatch(Log, Prefix + '\d+x\d+');
    if Tag.EndsWith('0') then
      Require(not Direct, 'Unexpected direct presentation in raster mode')
    else if not Direct then
    begin
      Require(Log.Contains('using raster presentation for Mesa Wayland'), 'Direct presentation unavailable');
      FResults.RecordResult(LabelText + '-EGL', 'SKIP', 'Mesa Wayland with mapped page zero; tested raster fallback');
    end;
  end
  else if Name = 'SceneChecks' then
  begin
    var Index := IndexStr(Args[0], ['cairo', 'skia', 'vulkan']);
    if Index < 0 then
      Exit;
    case Index of
      0: Expect(['Renderer: TLinuxCanvas']);
      1: Expect(['Renderer: TSkRasterCanvas']);
      2: Expect(['Renderer: TVulkanCanvas']);
    end;
    var Pixels := ReadPixels(Args[1], 320, 220);
    if FScenes[Index] = nil then
      FScenes[Index] := Pixels
    else
      Require(CompareMem(Pointer(Pixels), Pointer(FScenes[Index]), Length(Pixels)),
        'Client pixels differ between Wayland and X11');
  end;
end;

procedure TSuite.Run(const Name: string; const Args: TArgs; const Tag: string; const Extra: TArgs;
  Kind: TScenario; Portal: Integer);
begin
  var Backend := FBackend;
  if (Kind = DesktopCheck) and MatchStr(Args[0], ['keyboard', 'clipboard']) then
    Backend := 'wayland'; // nested Weston inside Xvfb
  var LabelText := Backend + '-' + Name + Tag;
  if not FMatch.IsMatch(LabelText) then
    Exit;
  var Log := FLogs + LabelText + '.log';
  var Reports := FEnv.Get('HOME') + '/' + LabelText;
  var Started := MonotonicMs;
  var State := 'PASS';
  var Reason := '';
  var ExpectCases := (Name <> 'Hello') and not ((Kind = DesktopCheck) and (Args[0] = 'disconnect'));
  try
    WriteText(Log, '');
    TDirectory.CreateDirectory(Reports);
    var Settings := FEnv.WithValues(Extra).WithValues(['FIRELINUX_DUNITX_XML=' + Reports + '/result.xml']);
    var Cmd := TArgs.Create(Bin(Name)) + Args;
    var Service: TChild := nil;
    try
      if Portal > 0 then
      begin
        Service := TChild.Create(Settings, [HostExe, '--portal', Portal.ToString], FLogs + LabelText + '.portal.log');
        Service.AwaitLine('^ready');
      end;
      case Kind of
        DesktopCheck:
          begin
            RunDesktopCase(Settings, FLogs + LabelText + '/', Args);
            WriteText(Log, 'Desktop fixture passed. Client logs: ' + LabelText + '/' + sLineBreak);
          end;
        WaylandCheck:
          RunWayland(Settings, Tag.Substring(1), Log, Cmd);
        ProgramCheck:
          begin
            var Timeout := 30000;
            if Name = 'Hello' then
              Timeout := 60000
            else if Name = 'ResourceLeakChecks' then
              Timeout := System.Math.IfThen(FStress, 400000, 150000);
            var Proc := TChild.Create(Settings, Cmd, Log);
            try
              Proc.Wait(Timeout);
            finally
              Proc.Free;
            end;
          end;
      end;
      CheckOutput(Name, Tag, LabelText, ReadText(Log), Args);
      if Service <> nil then
      begin
        Require(Service.Running and not Service.Output.Contains('Invalid request:'), 'Portal fixture failed');
        if Name = 'DialogChecks' then
          Require(TRegEx.Matches(Service.Output, '^Close /', [roMultiLine]).Count = 1, 'Expected one cancelled request');
      end;
    finally
      Service.Free;
    end;
  except
    on E: Exception do
    begin
      State := 'FAIL';
      Reason := E.Message;
      if (Kind = DesktopCheck) or not FileExists(Log) or (TFile.GetSize(Log) = 0) then
        WriteText(Log, Reason);
    end;
  end;
  FResults.RecordResult(LabelText, State, Reason, MonotonicMs - Started, Reports, ExpectCases);
end;

procedure TSuite.Skip(const Name, Reason: string);
begin
  var LabelText := FBackend + '-' + Name;
  if FMatch.IsMatch(LabelText) then
    FResults.RecordResult(LabelText, 'SKIP', Reason);
end;

procedure TSuite.Demo;
begin
  Run('WindowLifecycleChecks', ['--stack'], '-stack');
  Run('Hello', ['--selftest']);
  Run('Hello', ['--own-titlebar', '--size=700x420', '--size-after=760x480', '--selftest'], '-titlebar');
end;

procedure TSuite.Scenes;
const
  Fonts = '/usr/share/fonts/truetype/dejavu/';
begin
  var Common := TArgs.Create('LD_LIBRARY_PATH=' + ExtractFileDir(HostExe));
  Run('SceneChecks', ['fonts', Fonts + 'DejaVuSans.ttf', Fonts + 'DejaVuSerif.ttf'], '-fonts', Common);
  if FStyles <> '' then
    Run('SceneChecks', ['styles', FStyles + 'ImpressiveDark_Linux.style', FStyles + 'ImpressiveLight_Linux.style'],
      '-styles', Common)
  else
    Skip('SceneChecks-styles', 'enable --style-dir');
  for var Renderer in TArgs.Create('cairo', 'skia', 'vulkan') do
  begin
    if ((Renderer = 'skia') and not FSkia) or ((Renderer = 'vulkan') and FSkipGpu) then
      Continue;
    var Extra := Common;
    if Renderer = 'vulkan' then
      Extra := Extra + ['FIRELINUX_CANVAS=vulkan', 'FIRELINUX_3D_BACKEND=vulkan'];
    Run('SceneChecks', [Renderer, FLogs + FBackend + '-' + Renderer + '.png'], '-' + Renderer, Extra);
  end;
end;

procedure TSuite.Common;
begin
  for var Name in TArgs.Create('PlatformChecks', 'WindowLifecycleChecks', 'InputChecks', 'MainMenuChecks',
    'LegacyMenuChecks', 'CairoChecks', 'FMXFileDialogChecks', 'ComponentChecks') do
    Run(Name);
  Scenes;
  Run('ResourceLeakChecks', [IfThen(FStress, '10000', '1000')], '', ['FIRELINUX_LOG=0']);
  Run('ResourceLeakChecks', ['--load'], '-load');
  Run('PeerChecks', ['startup'], '-startup', nil, DesktopCheck);
  Run('PeerChecks', ['disconnect'], '-disconnect', nil, DesktopCheck);
  Run('CameraChecks', [FAssets + 'landscape.jpg']);
  Run('HelloDemoChecks', [FAssets + 'landscape.png']);
  Run('DisplayChecks', ['1']);
  Run('DBusChecks', nil, '', nil, ProgramCheck, 4);
  Run('DialogChecks', nil, '', nil, ProgramCheck, 4);
  Run('DialogChecks', ['--shutdown'], '-shutdown', nil, ProgramCheck, 4);
  Run('FMXFileDialogChecks', ['--fallback-no-bus'], '-no-bus');
  Run('FMXFileDialogChecks', ['--fallback-missing'], '-missing');
  Run('FMXFileDialogChecks', ['--fallback-version2'], '-version2', nil, ProgramCheck, 2);
  if FSkia then
    Run('CanvasCheck', ['--quit-after=2'], '', ['LD_LIBRARY_PATH=' + ExtractFileDir(HostExe)])
  else
    Skip('CanvasCheck', 'enable --skia');
  if FSkipGpu then
    Skip('GPU', '--skip-gpu')
  else
    for var Renderer in TArgs.Create('OpenGL', 'Vulkan') do
    begin
      var Api := Renderer.ToLower;
      var Options := TArgs.Create('FIRELINUX_3D_BACKEND=' + Api);
      Run(Renderer + 'Checks', nil, '', Options);
      Options := Options + ['FIRELINUX_CANVAS=' + IfThen(Api = 'vulkan', 'vulkan', 'cairo')];
      for var Present in TArgs.Create('0', '1') do
        Run('Form3DChecks', [Api], '-' + Api + '-present' + Present, Options + ['FIRELINUX_GPU_PRESENT=' + Present]);
    end;
end;

procedure TSuite.X11;
begin
  for var Direction in TArgs.Create('send', 'receive') do
    for var Payload in TArgs.Create('files', 'text') do
      Run('PeerChecks', ['xdnd', Direction, Payload], '-xdnd-' + Direction + '-' + Payload, nil, DesktopCheck);
  for var Mode in TArgs.Create('shift', 'repeat', 'focus', 'layout', 'compose', 'altgr') do
    Run('PeerChecks', ['keyboard', Mode], '-keyboard-' + Mode, nil, DesktopCheck);
  for var Mode in TArgs.Create('text', 'files', 'png') do
    Run('PeerChecks', ['clipboard', Mode], '-clipboard-' + Mode, nil, DesktopCheck);
  Run('DisplayChecks', ['1.5'], '-fractional', ['FIRELINUX_X11_SCALE=1.5']);
  Run('InputChecks', ['xclip'], '-clipboard', nil, DesktopCheck);
  if FMatch.IsMatch('x11-Hello') or FMatch.IsMatch('x11-Hello-titlebar') or FMatch.IsMatch('x11-WindowLifecycleChecks-stack') then
  try
    var WM := TChild.Create(FEnv, ['openbox', '--sm-disable'], FLogs + 'openbox.log');
    try
      WM.Await(function: Boolean
        begin
          Result := Command(FEnv, ['xprop', '-root', '_NET_SUPPORTING_WM_CHECK'], 3000).Contains('window id');
        end);
      Demo;
    finally
      WM.Free;
    end;
  except
    on E: Exception do
      FResults.RecordResult('x11-openbox', 'FAIL', E.Message);
  end;
  if FMatch.IsMatch('x11-InputChecks-ru') then
  try
    Command(FEnv, ['setxkbmap', 'ru']);
    Run('InputChecks', ['ru'], '-ru');
  except
    on E: Exception do
      FResults.RecordResult('x11-setxkbmap', 'FAIL', E.Message);
  end;
  // RandR changes the private root window size; no subsequent test should inherit it.
  Run('DisplayChecks', ['randr'], '-randr', nil, DesktopCheck);
end;

procedure TSuite.Wayland;
begin
  Demo;
  Run('FMXWindowChecks');
  Run('PlatformChecks', ['--wayland-remap'], '-remap');
  Run('DisplayChecks', ['1', 'layout'], '-layout', nil, WaylandCheck);
  Run('InputChecks', ['touch'], '-touch', nil, WaylandCheck);
  Run('InputChecks', ['zoom'], '-zoom', nil, WaylandCheck);
  for var Mode in TArgs.Create('old', 'modern') do
    Run('WindowChecks', nil, '-' + Mode, ['FMX_TEST_WM_MODE=' + Mode], WaylandCheck);
  Run('TextInputChecks', nil, '-batches', nil, WaylandCheck);
  for var Mode in TArgs.Create('edit', 'memo', 'password', 'readonly', 'v1') do
    Run('FMXImeChecks', nil, '-' + Mode, ['FMX_TEST_IME_MODE=' + Mode], WaylandCheck);
  for var Mode in TArgs.Create('text', 'files', 'move', 'legacy', 'no-grab', 'outgoing', 'internal',
    'internal-cancel', 'cancel', 'sourcegone', 'automatic') do
    Run('DragDropChecks', nil, '-' + Mode, ['FMX_TEST_DRAG_MODE=' + Mode], WaylandCheck);
end;

procedure TSuite.Desktop(const Backend: string; Scale: Integer);
begin
  try
    var Session := TDesktop.Create(Backend, FLogs, Scale);
    try
      FBackend := Backend;
      FEnv := Session.Env;
      if Scale = 2 then
        Run('DisplayChecks', ['2'], '-hidpi')
      else
      begin
        Common;
        if Backend = 'x11' then
          X11
        else
          Wayland;
      end;
    finally
      Session.Free;
    end;
  except
    on E: Exception do
      FResults.RecordResult(Backend + '-' + Scale.ToString + '-setup', 'FAIL', E.Message);
  end;
end;

function TSuite.Execute: Integer;
begin
  Desktop('wayland', 1);
  Desktop('x11', 1);
  if FMatch.IsMatch('wayland-DisplayChecks-hidpi') then
    Desktop('wayland', 2);
  Result := FResults.Finish;
end;

function RunSuite: Integer;
begin
  var Suite := TSuite.Create;
  try
    Result := Suite.Execute;
  finally
    Suite.Free;
  end;
end;

end.
