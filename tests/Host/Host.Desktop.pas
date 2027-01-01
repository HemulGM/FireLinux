unit Host.Desktop;

interface

uses Host.Process;

procedure RunDesktopCase(const Env: TEnvironment; const Dir: string; const Args: TArgs);
procedure SwitchLayout;

implementation

uses
  System.SysUtils, System.Classes, System.IOUtils, System.RegularExpressions, System.StrUtils,
  FireLinux.Posix, FireLinux.X11.Xlib, Host.Payloads;

type
  TNestedWeston = class
  private
    FHost: TEnvironment;
    FServer: TChild;
  public
    Env: TEnvironment;
    constructor Create(const Host: TEnvironment; const Dir, Layout: string);
    destructor Destroy; override;
  end;

constructor TNestedWeston.Create(const Host: TEnvironment; const Dir, Layout: string);
const
  Options = 'grp:alt_shift_toggle,compose:menu';
begin
  inherited Create;
  Require((Host.Get('DISPLAY') <> '') and (Host.Get('XAUTHORITY') <> ''), 'Missing private X server');
  FHost := Host;
  Command(Host, ['setxkbmap', '-layout', Layout, '-option', '', '-option', Options]);
  var Config := Dir + 'weston.ini';
  WriteText(Config, '[keyboard]'#10'keymap_layout=' + Layout + #10'keymap_options=' + Options +
    #10'repeat-delay=250'#10'repeat-rate=25'#10);
  // XTEST drives the private X server; the application sees a real Wayland seat and keyboard.
  var Args: TArgs := ['weston'];
  if Command(Host, ['weston', '--help']).Contains('--renderer=') then
    Args := Args + ['--backend=x11', '--renderer=pixman', '--shell=kiosk-shell.so']
  else
    // Weston 8 on Ubuntu 20.04 predates kiosk-shell.
    Args := Args + ['--backend=x11-backend.so', '--use-pixman', '--shell=desktop-shell.so'];
  FServer := TChild.Create(Host, Args + ['--socket=nested', '--width=900', '--height=700',
    '--idle-time=0', '--config=' + Config], Dir + 'weston.log');
  FServer.Await(function: Boolean
    begin
      Result := FileExists(Host.Get('HOME') + '/nested') and FServer.Output.Contains('window id ');
    end);
  var Window := TRegEx.Match(FServer.Output, 'window id (\d+)').Groups[1].Value;
  Command(Host, ['xdotool', 'windowfocus', Window, 'mousemove', '--window', Window, '200', '150']);
  Env := Host.WithValues(['WAYLAND_DISPLAY=nested', 'FIRELINUX_BACKEND=wayland']);
end;

destructor TNestedWeston.Destroy;
begin
  FServer.Free;
  if FHost.Get('DISPLAY') <> '' then
    Command(FHost, ['setxkbmap', '-layout', 'us', '-option', '']);
  inherited;
end;

function WithReport(const Env: TEnvironment; const Name: string): TEnvironment;
begin
  Result := Env.WithValues(['FIRELINUX_DUNITX_XML=' + ExtractFilePath(Env.Get('FIRELINUX_DUNITX_XML')) + Name + '.xml']);
end;

procedure Startup(const Env: TEnvironment; const Dir: string);
  procedure Probe(const Base: TEnvironment; const Mode, Driver: string; const Error: string = '');
  begin
    var Settings := Base.WithValues(['FIRELINUX_BACKEND=' + Mode]);
    if Driver <> '' then
      Settings := WithReport(Settings, Mode + '-' + Driver);
    var Proc := TChild.Create(Settings, [Bin('PeerChecks'), 'probe'], Dir + Mode + '-' + Driver + '.log');
    try
      Proc.Wait(6000, Ord(Error <> ''));
      var Log := Proc.Output;
      if Error <> '' then
        Require(Log.Contains(Error) and not Log.Contains('ready '), 'Unexpected startup error: ' + Log)
      else
        Require(Log.Contains('ready ' + Driver) and Log.Contains('Peer checks passed'), 'Wrong backend: ' + Log);
    finally
      Proc.Free;
    end;
  end;
begin
  if Env.Get('FIRELINUX_BACKEND') = 'wayland' then
  begin
    Probe(Env, 'auto', 'TWaylandDriver');
    Probe(Env, 'x11', '', 'cannot connect to X11');
    Exit;
  end;
  var Nested := TNestedWeston.Create(Env, Dir, 'us');
  try
    Probe(Nested.Env, 'auto', 'TWaylandDriver');
    Probe(Nested.Env, 'x11', 'TX11Driver');
  finally
    Nested.Free;
  end;
  var Missing := Env.WithValues(['WAYLAND_DISPLAY=missing']);
  Probe(Missing, 'auto', 'TX11Driver');
  Probe(Missing, 'wayland', '', 'cannot connect to a Wayland compositor');
  Probe(Missing, 'unknown', '', 'FIRELINUX_BACKEND must be');
  Probe(Missing.WithValues(['DISPLAY']), 'auto', '', 'cannot connect to X11');
end;

procedure Disconnect(const Env: TEnvironment; const Dir: string);
begin
  var Kind := Env.Get('FIRELINUX_BACKEND');
  var Peer: TChild := nil;
  try
    var Desktop := TDesktop.Create(Kind, Dir);
    try
      Peer := TChild.Create(Desktop.Env, [Bin('PeerChecks'), 'disconnect'], Dir + 'peer.log');
      Peer.AwaitLine('^ready ');
    finally
      Desktop.Free;
    end;
    Peer.Wait(5000, 1);
    var Pattern := IfThen(Kind = 'wayland', 'connection to the Wayland compositor is broken',
      'X11 connection lost|X connection to .* broken|XIO:.*error');
    Require(TRegEx.IsMatch(Peer.Output, Pattern) and not Peer.Output.Contains('Access violation'),
      'Unexpected disconnect: ' + Peer.Output);
  finally
    Peer.Free;
  end;
end;

procedure Xdnd(const Env: TEnvironment; const Dir, Direction, Payload: string);
begin
  var Other := IfThen(Direction = 'send', 'receive', 'send');
  var Gtk := TChild.Create(Env.WithValues(['GDK_BACKEND=x11', 'NO_AT_BRIDGE=1']),
    [HostExe, '--gtk', Other, Payload], Dir + 'gtk.log');
  try
    Gtk.AwaitLine('^ready');
    var Peer := TChild.Create(Env, [Bin('PeerChecks'), 'drag', Direction, Payload], Dir + 'peer.log');
    try
      Peer.AwaitLine('^ready');
      var Source := 200;
      var Target := 760;
      if Direction = 'receive' then
      begin
        Source := 760;
        Target := 200;
      end;
      Command(Env, ['xdotool', 'mousemove', Source.ToString, '160', 'mousedown', '1']);
      try
        for var Step := 1 to 12 do
        begin
          TThread.Sleep(40);
          var X := Source + (Target - Source) * Step div 12;
          Command(Env, ['xdotool', 'mousemove', X.ToString, '160']);
        end;
        TThread.Sleep(300);
      finally
        Command(Env, ['xdotool', 'mouseup', '1']);
      end;
      Peer.Wait(13000);
      Gtk.Wait(13000);
      Require(Gtk.Output.Contains('GTK transfer passed') and Peer.Output.Contains('Peer checks passed'), 'Incomplete XDND');
    finally
      Peer.Free;
    end;
  finally
    Gtk.Free;
  end;
end;

procedure SwitchLayout;
var
  LockGroup: function(Display: Pointer; Device, Group: Cardinal): Integer; cdecl;
  FakeKey: function(Display: Pointer; Key: Cardinal; Pressed: Integer; Delay: NativeUInt): Integer; cdecl;
  Sync: function(Display: Pointer; Discard: Integer): Integer; cdecl;
begin
  LoadXlib;
  var X11 := TLibrary.Open('libX11.so.6');
  var Xtst := TLibrary.Open('libXtst.so.6');
  LockGroup := X11.Symbol('XkbLockGroup');
  Sync := X11.Symbol('XSync');
  FakeKey := Xtst.Symbol('XTestFakeKeyEvent');
  var Display := XOpenDisplay(nil);
  Require(Display <> nil, 'Private XKB display');
  try
    for var Group in TArray<Cardinal>.Create(0, 1, 0) do
    begin
      Require(LockGroup(Display, $100, Group) <> 0, 'XkbLockGroup');
      Sync(Display, 0);
      // Use the physical key. xdotool key a would temporarily switch to US.
      Require((FakeKey(Display, 38, 1, 25) <> 0) and (FakeKey(Display, 38, 0, 25) <> 0), 'XTEST KEY_A');
      Sync(Display, 0);
    end;
  finally
    XCloseDisplay(Display);
  end;
end;

procedure Keyboard(const Env: TEnvironment; const Dir, Mode: string);
const
  Modes: array[0..5] of string = ('repeat', 'focus', 'layout', 'shift', 'altgr', 'compose');
  Layouts: array[0..5] of string = ('us', 'us', 'us,ru', 'us', 'de', 'us');
  Expected: array[0..5] of string = ('repeat', 'focus', 'aфa', 'Aa', '@a', 'éa');
begin
  var Index := IndexStr(Mode, Modes);
  Require(Index >= 0, 'Invalid keyboard mode');
  var Nested := TNestedWeston.Create(Env, Dir, Layouts[Index]);
  try
    var Peer := TChild.Create(Nested.Env.WithValues(['FIRELINUX_LOG=3', 'WAYLAND_DEBUG=client']),
      [Bin('PeerChecks'), 'keys', Expected[Index]], Dir + 'peer.log');
    try
      Peer.AwaitLine('^ready');
      case Index of
        0:
          Command(Env, ['xdotool', 'keydown', 'a', 'sleep', '0.85', 'keyup', 'a']);
        1:
          begin
            var Weston := Command(Env, ['xdotool', 'getwindowfocus']);
            var Other := TChild.Create(Env, ['xmessage', '-title', 'OutsidePeer', 'Keyboard focus'], Dir + 'outside.log');
            try
              var Outside := Command(Env, ['xdotool', 'search', '--sync', '--onlyvisible', '--name', '^OutsidePeer$']);
              Command(Env, ['xdotool', 'windowfocus', Weston, 'keydown', 'Shift_L', 'keydown', 'a', 'sleep', '0.65',
                'windowfocus', Outside, 'sleep', '0.1', 'keyup', 'a', 'keyup', 'Shift_L', 'sleep', '0.3',
                'windowfocus', Weston, 'sleep', '0.1', 'key', 'a']);
            finally
              Other.Free;
            end;
          end;
        2:
          Command(Env, [HostExe, '--layout']);
        3:
          Command(Env, ['xdotool', 'key', '--delay', '80', 'Shift_L+a', 'a']);
        4:
          Command(Env, ['xdotool', 'key', '--delay', '80', 'ISO_Level3_Shift+q', 'a']);
        5:
          Command(Env, ['xdotool', 'key', '--delay', '80', 'Multi_key', 'apostrophe', 'e', 'a']);
      end;
      Peer.Wait(7000);
    finally
      Peer.Free;
    end;
  finally
    Nested.Free;
  end;
end;

procedure CheckTransfer(const Env: TEnvironment; const Args: TArgs; const Dir, Path: string; Png: Boolean);
begin
  var Received := Dir + 'received';
  var Reader := TChild.Create(Env, Args, Received, '/dev/null', Dir + 'reader.log');
  try
    Reader.Wait(8000);
    if Png then
      CheckPng(Received)
    else
    begin
      var Sent := TFile.ReadAllBytes(Path);
      var Actual := TFile.ReadAllBytes(Received);
      Require((Length(Actual) = Length(Sent)) and CompareMem(Pointer(Actual), Pointer(Sent), Length(Sent)),
        'Clipboard payload mismatch');
    end;
  finally
    Reader.Free;
  end;
end;

procedure Clipboard(const Env: TEnvironment; const Dir, Mode: string);
begin
  var Nested := TNestedWeston.Create(Env, Dir, 'us');
  try
    var Settings := Nested.Env;
    var Path := Settings.Get('HOME') + '/data-' + Mode;
    var Mime := TextMime;
    if Mode = 'png' then
    begin
      Mime := 'image/png';
      TFile.WriteAllBytes(Path, SamplePng);
    end
    else if Mode = 'files' then
    begin
      Mime := UriMime;
      WriteText(Path, FileUris);
    end
    else
      WriteText(Path, DupeString('Clipboard: Привет 你好 😀'#10, 50000));
    var Source := TChild.Create(WithReport(Settings, 'send'),
      [Bin('PeerChecks'), 'clipboard', 'send', Mime, Path], Dir + 'send.log');
    try
      Source.AwaitLine('^ready');
      CheckTransfer(Settings, ['wl-paste', '--no-newline', '--type', Mime], Dir, Path, Mode = 'png');
      WriteText(Path + '.done', '');
      Source.Wait(3000);
    finally
      Source.Free;
    end;
    var Owner := TChild.Create(Settings, ['wl-copy', '--foreground', '--type', Mime], Dir + 'copy.log', Path);
    try
      Owner.Await(function: Boolean
        begin
          var Probe := TChild.Create(Settings, ['wl-paste', '--list-types'], Dir + 'types.log');
          try
            var Deadline := MonotonicMs + 3000;
            while Probe.Running and (MonotonicMs < Deadline) do
              TThread.Sleep(10);
            Result := MatchStr(Mime, Probe.Output.Split([#10]));
          finally
            Probe.Free;
          end;
        end, 5000);
      var Dest := TChild.Create(Settings, [Bin('PeerChecks'), 'clipboard', 'receive', Mime, Path], Dir + 'receive.log');
      try
        Dest.Wait(8000);
      finally
        Dest.Free;
      end;
    finally
      Owner.Free;
    end;
  finally
    Nested.Free;
  end;
end;

procedure XClipboard(const Env: TEnvironment; const Dir: string);
begin
  var Path := Dir + 'source.txt';
  var Dest := Dir + 'from-xclip.txt';
  WriteText(Path, DupeString('Native X11: Привет ✓'#10, 80000));
  var Writer := TChild.Create(Env, [Bin('InputChecks'), 'write', Path], Dir + 'writer.log');
  try
    Writer.AwaitLine('^ready');
    CheckTransfer(Env, ['xclip', '-selection', 'clipboard', '-out', '-target', 'UTF8_STRING'], Dir, Path, False);
  finally
    Writer.Free;
  end;
  var Owner := TChild.Create(Env, ['xclip', '-selection', 'clipboard', '-in', '-quiet', Path], Dir + 'xclip.log');
  try
    Owner.AwaitLine('Waiting for selection requests');
    var Reader := TChild.Create(Env, [Bin('InputChecks'), 'read', Dest], Dir + 'read.log');
    try
      Reader.Wait(8000);
      Require(ReadText(Path) = ReadText(Dest), 'Text from xclip differs');
    finally
      Reader.Free;
    end;
  finally
    Owner.Free;
  end;
end;

procedure ResizeScreen(const Env: TEnvironment; const Dir: string);
begin
  var Peer := TChild.Create(Env, [Bin('DisplayChecks'), 'screen-watch'], Dir + 'screen.log');
  try
    Peer.AwaitLine('^ready');
    var Before := Command(Env, ['xrandr', '--query']);
    WriteText(Dir + 'before.txt', Before);
    var M := TRegEx.Match(Before, '^(\S+) connected\b', [roMultiLine]);
    Require(M.Success, 'No connected test output');
    Command(Env, ['xrandr', '--output', M.Groups[1].Value, '--off', '--fb', '1024x768']);
    Peer.Wait(6000);
    Require(Peer.Output.Contains('screen changed 1024x768'), 'Missing RandR screen change');
  finally
    Peer.Free;
  end;
end;

procedure RunDesktopCase(const Env: TEnvironment; const Dir: string; const Args: TArgs);
begin
  Require(Env.Get('FIRELINUX_PRIVATE_TEST') = '1', 'Requires private desktop');
  ForceDirectories(Dir);
  case IndexStr(Args[0], ['startup', 'disconnect', 'xdnd', 'keyboard', 'clipboard', 'xclip', 'randr']) of
    0: Startup(Env, Dir);
    1: Disconnect(Env, Dir);
    2: Xdnd(Env, Dir, Args[1], Args[2]);
    3: Keyboard(Env, Dir, Args[1]);
    4: Clipboard(Env, Dir, Args[1]);
    5: XClipboard(Env, Dir);
    6: ResizeScreen(Env, Dir);
  else
    raise Exception.Create('Unknown desktop scenario: ' + Args[0]);
  end;
end;

end.
