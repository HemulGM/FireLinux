{ Single-client compositor for deterministic protocol tests. libwayland-server owns the wire format,
  resource IDs, file descriptor passing, registry, sync callbacks and shared memory pools. }
unit Host.Wayland;

interface

uses Host.Process;

procedure RunWayland(const Env: TEnvironment; const Mode, Log: string; const Args: TArgs);

implementation

uses
  System.SysUtils, System.Classes, System.Math, System.RegularExpressions, System.Generics.Collections,
  Posix.Unistd, Posix.Fcntl, Posix.SysSocket, Posix.Errno, FireLinux.Posix, Host.Payloads,
  FireLinux.Wayland.Client, FireLinux.Wayland.Protocol.Wayland, FireLinux.Wayland.Protocol.XdgShell,
  FireLinux.Wayland.Protocol.TextInputUnstableV1, FireLinux.Wayland.Protocol.TextInputUnstableV3;

{$POINTERMATH ON}

var
  DisplayCreate: function: Pointer; cdecl;
  DisplayDestroy, DestroyClients, FlushClients: procedure(Display: Pointer); cdecl;
  InitShm: function(Display: Pointer): Integer; cdecl;
  EventLoop: function(Display: Pointer): Pointer; cdecl;
  DispatchLoop: function(Loop: Pointer; Timeout: Integer): Integer; cdecl;
  NewClient: function(Display: Pointer; Fd: Integer): Pointer; cdecl;
  NewGlobal: function(Display: Pointer; Kind: Pwl_interface; Version: Integer; Data, Bind: Pointer): Pointer; cdecl;
  RemoveGlobal: procedure(Global: Pointer); cdecl;
  NewResource: function(Client: Pointer; Kind: Pwl_interface; Version: Integer; Id: Cardinal): Pointer; cdecl;
  DestroyResource: procedure(Resource: Pointer); cdecl;
  ResourceVersion: function(Resource: Pointer): Integer; cdecl;
  ResourceType: function(Resource: Pointer): Pwl_interface; cdecl;
  SetDispatcher: procedure(Resource, Dispatcher, Instance, Data, Destroy: Pointer); cdecl;
  PostEvent: procedure(Resource: Pointer; Opcode: Cardinal; Args: Pwl_argument); cdecl;

procedure LoadServer;
begin
  if Assigned(DisplayCreate) then
    Exit;
  var Lib := TLibrary.Open('libwayland-server.so.0');
  DisplayDestroy := Lib.Symbol('wl_display_destroy');
  DestroyClients := Lib.Symbol('wl_display_destroy_clients');
  FlushClients := Lib.Symbol('wl_display_flush_clients');
  InitShm := Lib.Symbol('wl_display_init_shm');
  EventLoop := Lib.Symbol('wl_display_get_event_loop');
  DispatchLoop := Lib.Symbol('wl_event_loop_dispatch');
  NewClient := Lib.Symbol('wl_client_create');
  NewGlobal := Lib.Symbol('wl_global_create');
  RemoveGlobal := Lib.Symbol('wl_global_remove');
  NewResource := Lib.Symbol('wl_resource_create');
  DestroyResource := Lib.Symbol('wl_resource_destroy');
  ResourceVersion := Lib.Symbol('wl_resource_get_version');
  ResourceType := Lib.Symbol('wl_resource_get_user_data');
  SetDispatcher := Lib.Symbol('wl_resource_set_dispatcher');
  PostEvent := Lib.Symbol('wl_resource_post_event_array');
  DisplayCreate := Lib.Symbol('wl_display_create');
end;

type
  TServer = class;
  TBinding = class
    Server: TServer;
    Kind: Pwl_interface;
    Global: Pointer;
    Left: Boolean;
  end;

  TServer = class
  private
    FDisplay, FClient, FSurface, FRole, FTop, FInput, FKeyboard, FPointer, FTouch, FDevice, FSource: Pointer;
    FMainOutput, FLeftOutput, FLeftGlobal: Pointer;
    FBindings: TObjectList<TBinding>;
    FFrames, FBuffers: TDictionary<Pointer, Pointer>;
    FMode, FError: string;
    FConfigured, FStarted, FComplete, FEnabled, FHasText, FHasMime, FHasPoints: Boolean;
    FConfigures, FSerial, FStep, FCursor, FAnchor, FHint, FPurpose: Integer;
    FX, FY, FSourceX, FSourceY: Integer;
    FText, FMime, FInternal: UTF8String;
    function Advertise(Kind: Pwl_interface; Version: Integer; Left: Boolean = False): Pointer;
    function Resource(Kind: Pwl_interface; Version: Integer; Id: Cardinal): Pointer;
    procedure Bound(Binding: TBinding; Version, Id: Cardinal);
    procedure Request(Obj: Pointer; Msg: Pwl_message; A: Pwl_argument);
    procedure Commit(Obj: Pointer);
    procedure ReadSignals(const Log: string);
    procedure TextV1(const Name: string; A: Pwl_argument);
    procedure TextV3(const Name: string; A: Pwl_argument);
    procedure Touch;
    procedure StartDrag;
    procedure Offer(const Mime: UTF8String);
    procedure DragSource(A: Pwl_argument);
    procedure DragOffer(Obj: Pointer; const Name: string; A: Pwl_argument);
    procedure Verify;
  public
    constructor Create(const Mode: string);
    destructor Destroy; override;
    procedure Run(const Env: TEnvironment; const Log: string; const Args: TArgs);
  end;

// Match event names against the same protocol descriptors as the client bindings.
procedure Send(Obj: Pointer; const Name: UTF8String; const Args: array of const);
var
  Values: array[0..9] of Twl_argument;
  Strings: array[0..9] of UTF8String;
begin
  Require(Obj <> nil, 'Missing resource for ' + string(Name));
  var Kind := ResourceType(Obj);
  var N := 0;
  while (N < Kind.event_count) and (UTF8String(Kind.events[N].name) <> Name) do
    Inc(N);
  Require(N < Kind.event_count, 'Unknown event ' + string(Name));
  FillChar(Values, SizeOf(Values), 0);
  for var I := 0 to High(Args) do
    case Args[I].VType of
      vtInteger: Values[I].i := Args[I].VInteger;
      vtPointer: Values[I].o := Args[I].VPointer;
      vtAnsiString: Values[I].s := PAnsiChar(Args[I].VAnsiString);
      vtWideChar:
        begin
          Strings[I] := UTF8String(string(Args[I].VWideChar));
          Values[I].s := PAnsiChar(Strings[I]);
        end;
      vtUnicodeString:
        begin
          Strings[I] := UTF8String(string(Args[I].VUnicodeString) + #0);
          Values[I].s := PAnsiChar(Strings[I]);
        end;
    else
      raise Exception.Create('Invalid argument for ' + string(Name));
    end;
  PostEvent(Obj, N, @Values[0]);
end;

procedure Bind(Client, Data: Pointer; Version, Id: Cardinal); cdecl;
begin
  var Binding := TBinding(Data);
  try
    Binding.Server.Bound(Binding, Version, Id);
  except
    on E: Exception do
      Binding.Server.FError := E.Message;
  end;
end;

function DispatchRequest(Instance, Obj: Pointer; Opcode: Cardinal; Msg: Pwl_message; A: Pwl_argument): Integer; cdecl;
begin
  Result := 0;
  var Server := TServer(Instance);
  try
    if Server.FError = '' then
      Server.Request(Obj, Msg, A);
  except
    on E: Exception do
      Server.FError := UTF8ToString(Msg.name) + ': ' + E.Message;
  end;
end;

function TServer.Advertise(Kind: Pwl_interface; Version: Integer; Left: Boolean): Pointer;
begin
  var Binding := TBinding.Create;
  FBindings.Add(Binding);
  Binding.Server := Self;
  Binding.Kind := Kind;
  Binding.Left := Left;
  Binding.Global := NewGlobal(FDisplay, Kind, Version, Binding, @Bind);
  Require(Binding.Global <> nil, 'Cannot advertise ' + UTF8ToString(Kind.name));
  Result := Binding.Global;
end;

constructor TServer.Create(const Mode: string);
begin
  inherited Create;
  LoadServer;
  FMode := Mode;
  FBindings := TObjectList<TBinding>.Create;
  FFrames := TDictionary<Pointer, Pointer>.Create;
  FBuffers := TDictionary<Pointer, Pointer>.Create;
  FDisplay := DisplayCreate();
  Require((FDisplay <> nil) and (InitShm(FDisplay) = 0), 'Wayland display and shared memory');
  Advertise(@wl_compositor_interface, 4);
  Advertise(@xdg_wm_base_interface, IfThen(Mode = 'old', 4, 5));
  Advertise(@wl_output_interface, 3);
  Advertise(@wl_subcompositor_interface, 1);
  if Mode = 'layout' then
    FLeftGlobal := Advertise(@wl_output_interface, 3, True)
  else if (Mode <> 'old') and (Mode <> 'modern') then
  begin
    if TRegEx.IsMatch(Mode, '^(batches|edit|memo|readonly|password)$') then
      Advertise(@zwp_text_input_manager_v3_interface, 1);
    Advertise(@wl_seat_interface, 5);
    if Mode = 'v1' then
      Advertise(@zwp_text_input_manager_v1_interface, 1)
    else if not TRegEx.IsMatch(Mode, '^(batches|edit|memo|readonly|password|touch|zoom)$') then
      Advertise(@wl_data_device_manager_interface, IfThen(Mode = 'legacy', 1, 3));
  end;
end;

destructor TServer.Destroy;
begin
  if FDisplay <> nil then
  begin
    DestroyClients(FDisplay);
    DisplayDestroy(FDisplay);
  end;
  FBindings.Free;
  FFrames.Free;
  FBuffers.Free;
  inherited;
end;

function TServer.Resource(Kind: Pwl_interface; Version: Integer; Id: Cardinal): Pointer;
begin
  Result := NewResource(FClient, Kind, Min(Version, Kind.version), Id);
  Require(Result <> nil, 'Resource creation: ' + UTF8ToString(Kind.name));
  SetDispatcher(Result, @DispatchRequest, Self, Kind, nil);
end;

procedure TServer.Bound(Binding: TBinding; Version, Id: Cardinal);
begin
  var Obj := Resource(Binding.Kind, Version, Id);
  if Binding.Kind = @wl_output_interface then
  begin
    if Binding.Left then
      FLeftOutput := Obj
    else
      FMainOutput := Obj;
    Send(Obj, 'geometry', [IfThen(Binding.Left, -960, 0), 0, 500, 300, 0, 'Test', 'Virtual', 0]);
    Send(Obj, 'mode', [3, 1920, 1080, 60000]);
    Send(Obj, 'scale', [IfThen(Binding.Left, 2, 1)]);
    Send(Obj, 'done', []);
  end
  else if Binding.Kind = @wl_seat_interface then
  begin
    var Caps := 1;
    if (FMode = 'touch') or (FMode = 'zoom') then
      Caps := 4
    else if FMode = 'v1' then
      Caps := 2
    else if TRegEx.IsMatch(FMode, '^(batches|edit|memo|readonly|password)$') then
      Caps := 0;
    Send(Obj, 'capabilities', [Caps]);
  end;
end;

procedure TServer.Request(Obj: Pointer; Msg: Pwl_message; A: Pwl_argument);
begin
  var Name := UTF8ToString(Msg.name);
  var Kind := ResourceType(Obj);
  if (Name = 'destroy') or (Name = 'release') then
  begin
    if Kind = @wl_surface_interface then
    begin
      FFrames.Remove(Obj);
      FBuffers.Remove(Obj);
    end;
    DestroyResource(Obj);
    Exit;
  end;
  // All constructors used by this fixture take a typed new_id as their first argument.
  var Sig := Msg.signature;
  while Sig^ in ['0'..'9'] do
    Inc(Sig);
  if Sig^ = 'n' then
  begin
    var Child := Resource(Msg.types^, ResourceVersion(Obj), A[0].n);
    if Name = 'get_xdg_surface' then
    begin
      FRole := Child;
      FSurface := A[1].o;
      FConfigured := False;
    end
    else if Name = 'get_toplevel' then
      FTop := Child
    else if Name = 'frame' then
      FFrames.AddOrSetValue(Obj, Child)
    else if Name = 'get_pointer' then
      FPointer := Child
    else if Name = 'get_keyboard' then
      FKeyboard := Child
    else if Name = 'get_touch' then
      FTouch := Child
    else if Name = 'get_data_device' then
      FDevice := Child
    else if (Name = 'get_text_input') or (Name = 'create_text_input') then
      FInput := Child
    else if (Name = 'create_surface') and (FMode = 'batches') then
    begin
      FSurface := Child;
      Send(FInput, 'enter', [Child]);
    end;
    Exit;
  end;
  if Name = 'attach' then
    FBuffers.AddOrSetValue(Obj, A[0].o)
  else if (Kind = @wl_surface_interface) and (Name = 'commit') then
    Commit(Obj)
  else if Kind = @zwp_text_input_v1_interface then
    TextV1(Name, A)
  else if Kind = @zwp_text_input_v3_interface then
    TextV3(Name, A)
  else if Kind = @wl_data_offer_interface then
    DragOffer(Obj, Name, A)
  else if (Kind = @wl_data_source_interface) and (Name = 'offer') then
  begin
    var Mime := UTF8String(A[0].s);
    if Mime = TextMime then
      FHasMime := True;
    if string(Mime).StartsWith('application/x-firelinux-') then
      FInternal := Mime;
  end
  else if Name = 'start_drag' then
    DragSource(A);
end;

procedure TServer.Commit(Obj: Pointer);
var
  Buffer, Callback: Pointer;
  States: Twl_array;
begin
  var Attached := FBuffers.TryGetValue(Obj, Buffer);
  FBuffers.Remove(Obj);
  if Obj = FSurface then
  begin
    if Attached and (Buffer = nil) then
      FConfigured := False
    else if not FConfigured then
    begin
      Inc(FConfigures);
      States := Default(Twl_array);
      var Value: Cardinal := 2; // wm_capabilities: maximize only
      States.size := SizeOf(Value);
      States.data := @Value;
      if FMode = 'modern' then
        Send(FTop, 'wm_capabilities', [@States]);
      Value := 4; // activated
      Send(FTop, 'configure', [0, IfThen((FMode = 'old') or (FMode = 'modern'), 240, 0), @States]);
      Send(FRole, 'configure', [FConfigures]);
      FConfigured := True;
    end
    else if Attached and not FStarted then
    begin
      FStarted := True;
      if FMode = 'v1' then
      begin
        States := Default(Twl_array);
        Send(FKeyboard, 'enter', [2, Obj, @States]);
      end
      else if FInput <> nil then
        Send(FInput, 'enter', [Obj])
      else if (FMode = 'touch') or (FMode = 'zoom') then
        Touch
      else if FMode = 'layout' then
        Send(Obj, 'enter', [FMainOutput])
      else if FHasPoints then
        StartDrag;
    end;
  end;
  if Attached and (Buffer <> nil) then
    PostEvent(Buffer, 0, nil); // wl_buffer.release for a libwayland-owned shm buffer
  if FFrames.TryGetValue(Obj, Callback) then
  begin
    FFrames.Remove(Obj);
    Send(Callback, 'done', [1]);
    DestroyResource(Callback);
  end;
end;

procedure TServer.ReadSignals(const Log: string);
begin
  if FMode = 'layout' then
  begin
    var Lines := ReadText(Log);
    if (FStep = 0) and TRegEx.IsMatch(Lines, '^ready$', [roMultiLine]) then
    begin
      Send(FSurface, 'enter', [FLeftOutput]);
      Send(FSurface, 'leave', [FMainOutput]);
      FStep := 1;
    end
    else if (FStep = 1) and TRegEx.IsMatch(Lines, '^scaled$', [roMultiLine]) then
    begin
      RemoveGlobal(FLeftGlobal); // no leave event for the unplugged output
      FComplete := True;
    end;
  end
  else if not FHasPoints and (FDevice <> nil) then
  begin
    var Match := TRegEx.Match(ReadText(Log), '^points (\d+) (\d+) (\d+) (\d+)$', [roMultiLine]);
    if not Match.Success then
      Exit;
    FHasPoints := True;
    FX := Match.Groups[1].Value.ToInteger * 256;
    FY := Match.Groups[2].Value.ToInteger * 256;
    FSourceX := Match.Groups[3].Value.ToInteger * 256;
    FSourceY := Match.Groups[4].Value.ToInteger * 256;
    if FStarted then
      StartDrag;
  end;
end;

procedure TServer.TextV1(const Name: string; A: Pwl_argument);
begin
  if Name = 'activate' then
  begin
    Require(A[1].o = FSurface, 'IME focus surface');
    Send(FInput, 'enter', [FSurface]);
  end
  else if Name = 'set_surrounding_text' then
  begin
    FText := UTF8String(A[0].s);
    FCursor := A[1].i;
    FAnchor := A[2].i;
  end
  else if (Name = 'commit_state') and not FComplete then
  begin
    var Serial := A[0].i;
    if (FStep = 0) and (FText = 'AB') and (FCursor = 1) and (FAnchor = 1) then
    begin
      Send(FInput, 'preedit_cursor', [2]);
      Send(FInput, 'preedit_string', [Serial, 'ni', '']);
      FStep := 1;
    end
    else if FStep = 1 then
    begin
      Send(FInput, 'commit_string', [Serial, '你好😀']);
      FStep := 2;
    end
    else if (FStep = 2) and (string(FText) = 'A你好😀B') and (FCursor = 11) and (FAnchor = 11) then
    begin
      Send(FInput, 'delete_surrounding_text', [-4, 5]);
      Send(FInput, 'commit_string', [Serial, '界']);
      FComplete := True;
    end;
  end;
end;

procedure TServer.TextV3(const Name: string; A: Pwl_argument);
begin
  if (Name = 'enable') or (Name = 'disable') then
  begin
    FEnabled := Name = 'enable';
    FHasText := False;
    FHint := 0;
    FPurpose := 0;
  end
  else if Name = 'set_content_type' then
  begin
    FHint := A[0].i;
    FPurpose := A[1].i;
  end
  else if Name = 'set_surrounding_text' then
  begin
    Require((FMode <> 'readonly') and (FMode <> 'password'), 'Private editor published surrounding text');
    FHasText := True;
    FText := UTF8String(A[0].s);
    FCursor := A[1].i;
    FAnchor := A[2].i;
  end
  else if Name = 'commit' then
  begin
    Inc(FSerial);
    if not FEnabled or FComplete then
      Exit;
    Require(FMode <> 'readonly', 'Read-only edit activated IME');
    if FMode = 'password' then
    begin
      Require(not FHasText and (FHint and $C0 = $C0) and (FPurpose = 8), 'Password privacy hints');
      FComplete := True;
      Exit;
    end;
    if not FHasText then
      Exit;
    case FStep of
      0:
        begin
          if not string(FText).EndsWith('AB') or (FCursor <> Length(FText) - 1) or (FAnchor <> FCursor) then
            Exit;
          Send(FInput, 'preedit_string', ['ni', 2, 2]);
        end;
      1:
        begin
          Send(FInput, 'commit_string', ['你好😀']);
          Send(FInput, 'preedit_string', ['新', 3, 3]);
        end;
      2:
        begin
          if not string(FText).EndsWith('A你好😀B') then
            Exit;
          Require(FCursor = Length(FText) - 1, 'Selection after emoji');
          Send(FInput, 'delete_surrounding_text', [4, 1]);
          Send(FInput, 'commit_string', ['界']);
          FComplete := FMode <> 'batches';
        end;
      3:
        begin
          Require(string(FText) = 'A你好界', 'UTF-8 deletion');
          Send(FInput, 'commit_string', ['文']);
          Send(FInput, 'done', [FSerial - 1]);
          Send(FInput, 'commit_string', ['字']);
        end;
      4:
        begin
          Require(string(FText) = 'A你好界文字', 'Stale publication');
          Send(FInput, 'commit_string', ['甲']);
        end;
      5:
        begin
          Require(FText = 'Q', 'Target switch');
          Send(FInput, 'commit_string', ['old']);
          Send(FInput, 'done', [FSerial - 2]);
          Send(FInput, 'commit_string', ['新']);
        end;
    else
      Require(string(FText) = 'Q新', 'Unexpected new target text');
      Send(FInput, 'leave', [FSurface]);
      FComplete := True;
      Exit;
    end;
    Inc(FStep);
    Send(FInput, 'done', [FSerial]);
  end;
end;

procedure TServer.Touch;
  procedure Contact(const Name: UTF8String; const Args: array of const);
  begin
    Send(FTouch, Name, Args);
    Send(FTouch, 'frame', []);
  end;

  procedure Down(Id: Integer);
  begin
    Contact('down', [1, 0, FSurface, Id, (40 + 60 * Id) * 256, 50 * 256]);
  end;

  procedure Up(Id: Integer);
  begin
    Contact('up', [2, 1, Id]);
  end;

begin
  if FMode = 'zoom' then
  begin
    Down(0);
    Down(1);
    Contact('motion', [1, 1, 160 * 256, 50 * 256]);
    Contact('motion', [2, 1, 70 * 256, 50 * 256]);
    Up(1);
    Up(0);
    FComplete := True;
    Exit;
  end;
  for var I := 1 to 2 do
  begin
    Down(0);
    Up(0);
  end;
  Down(0);
  Contact('motion', [1, 0, 80 * 256, 50 * 256]);
  Contact('motion', [2, 0, 90 * 256, 50 * 256]);
  Up(0);
  for var I := 0 to 2 do
  begin
    Down(0);
    Down(1);
    if I = 1 then
      Contact('motion', [1, 1, 160 * 256, 50 * 256])
    else if I = 2 then
      Contact('motion', [1, 1, 40 * 256, 110 * 256]);
    Up(1);
    Up(0);
  end;
  Down(0);
  FlushClients(FDisplay);
  TThread.Sleep(750); // hold through the driver's long-press timer
  Up(0);
  Down(0);
  Contact('cancel', []);
  FComplete := True;
end;

procedure TServer.StartDrag;
begin
  if FMode = 'no-grab' then
    FComplete := True
  else if TRegEx.IsMatch(FMode, '^(outgoing|internal|internal-cancel|cancel|sourcegone|automatic)$') then
  begin
    Send(FPointer, 'enter', [10, FSurface, FSourceX, FSourceY]);
    Send(FPointer, 'button', [11, 1000, $110, 1]);
    Send(FPointer, 'frame', []);
    if FMode = 'automatic' then
    begin
      Send(FPointer, 'motion', [1020, FSourceX + 24 * 256, FSourceY]);
      Send(FPointer, 'frame', []);
    end;
  end
  else if FMode = 'files' then
    Offer(UriMime)
  else
    Offer(TextMime);
end;

procedure TServer.Offer(const Mime: UTF8String);
begin
  Require(Mime <> '', 'Missing drag MIME type');
  FMime := Mime;
  var Obj := Resource(@wl_data_offer_interface, ResourceVersion(FDevice), 0);
  Send(FDevice, 'data_offer', [Obj]);
  Send(Obj, 'offer', [FMime]);
  if FMode <> 'legacy' then
    Send(Obj, 'source_actions', [3]);
  Send(FDevice, 'enter', [17, FSurface, FX, FY, Obj]);
end;

procedure TServer.DragSource(A: Pwl_argument);
var
  Fds: array[0..1] of Integer;
  Wait: TPollFd;
  Bytes: array[0..16383] of Byte;
  Expected: UTF8String;
begin
  FSource := A[0].o;
  Require((A[1].o = FSurface) and (A[3].u = 11) and (FMode <> 'no-grab'), 'Drag origin and pointer serial');
  Send(FPointer, 'leave', [12, FSurface]);
  Send(FPointer, 'frame', []);
  if FMode.StartsWith('internal') then
  begin
    Offer(FInternal);
    Exit;
  end;
  if (FMode = 'cancel') or (FMode = 'sourcegone') then
  begin
    if FMode = 'sourcegone' then
      TThread.Sleep(600); // the client frees the source after 300 ms
    Send(FSource, 'cancelled', []);
  end
  else
  begin
    Require(FHasMime, 'Missing text offer');
    if FMode = 'automatic' then
      Expected := UTF8String(DragPrefix)
    else
      Expected := DragText;
    Require(pipe2(@Fds[0], FireLinux.Posix.O_CLOEXEC) = 0, 'Drag pipe');
    try
      Send(FSource, 'send', [TextMime, Fds[1]]);
      CloseFd(Fds[1]);
      FlushClients(FDisplay);
      Wait.fd := Fds[0];
      Wait.events := POLLIN;
      var Offset := 0;
      repeat
        Require(poll(@Wait, 1, 3000) > 0, 'Outgoing transfer stalled');
        var N := __read(Fds[0], @Bytes[0], SizeOf(Bytes));
        if N = 0 then
          Break;
        Require((N > 0) and (Offset + N <= Length(Expected)) and
          CompareMem(@Bytes[0], PAnsiChar(Expected) + Offset, N), 'Outgoing drag bytes');
        Inc(Offset, N);
      until False;
      Require(Offset = Length(Expected), 'Short drag transfer');
    finally
      CloseFd(Fds[0]);
      CloseFd(Fds[1]);
    end;
    Send(FSource, 'action', [1]);
    Send(FSource, 'dnd_drop_performed', []);
    Send(FSource, 'dnd_finished', []);
  end;
  FComplete := True;
end;

procedure TServer.DragOffer(Obj: Pointer; const Name: string; A: Pwl_argument);
var
  Data: UTF8String;
begin
  if Name = 'receive' then
  begin
    var Fd := A[1].h;
    try
      Require(UTF8String(A[0].s) = FMime, 'Unexpected transfer type');
      if FMode = 'files' then
        Data := FileUris
      else
        Data := DragText;
      Require(WriteAll(Fd, PAnsiChar(Data), Length(Data)), 'Cannot deliver drag payload');
    finally
      CloseFd(Fd);
    end;
    FStep := 1;
  end
  else if (Name = 'set_actions') and (A[0].u <> 0) then
  begin
    if FMode = 'internal-cancel' then
    begin
      Send(FDevice, 'leave', []);
      Send(FSource, 'cancelled', []);
      FComplete := True;
      Exit;
    end;
    var Action := IfThen(FMode = 'move', 2, 1);
    Require((A[0].i = Action) and (A[1].i = Action), 'Incorrect drag action');
    Send(Obj, 'action', [Action]);
    if FMode = 'internal' then
      Send(FSource, 'action', [Action]);
    Send(FDevice, 'drop', []);
  end
  else if (Name = 'accept') and (FMode = 'legacy') and (FStep = 1) and (A[1].s <> nil) then
  begin
    Send(FDevice, 'drop', []);
    FComplete := True;
  end
  else if Name = 'finish' then
  begin
    if FMode = 'internal' then
    begin
      Send(FSource, 'dnd_drop_performed', []);
      Send(FSource, 'dnd_finished', []);
    end;
    FComplete := True;
  end;
end;

procedure TServer.Verify;
begin
  if (FMode = 'old') or (FMode = 'modern') then
    Require(FConfigures = 40, 'Expected 20 windows and 20 remaps')
  else if (FMode = 'readonly') or (FMode = 'password') then
    Require(FStarted and (not FEnabled or FComplete), 'Private editor input state')
  else
    Require(FComplete, 'Incomplete Wayland fixture: ' + FMode);
end;

procedure TServer.Run(const Env: TEnvironment; const Log: string; const Args: TArgs);
var
  Fds: array[0..1] of Integer;
begin
  Require(socketpair(AF_UNIX, SOCK_STREAM, 0, @Fds[0]) = 0, 'Wayland socket pair');
  try
    Require(fcntl(Fds[0], F_SETFD, FD_CLOEXEC) = 0, 'Socket close on exec');
    FClient := NewClient(FDisplay, Fds[0]);
    Require(FClient <> nil, 'Wayland client');
    Fds[0] := -1;
    var Private := Env.WithValues(['WAYLAND_SOCKET=' + Fds[1].ToString, 'WAYLAND_DISPLAY=fixture-only']);
    var Child := TChild.Create(Private, Args, Log);
    try
      CloseFd(Fds[1]);
      var Deadline := MonotonicMs + 30000;
      while Child.Running do
      begin
        Require(MonotonicMs < Deadline, 'Wayland fixture timeout: ' + FMode);
        if not FComplete then
          ReadSignals(Log);
        FlushClients(FDisplay);
        Require(DispatchLoop(EventLoop(FDisplay), 10) >= 0, 'Wayland dispatch failed');
        Require(FError = '', FError);
      end;
      Child.Wait(0);
      Verify;
    finally
      Child.Free;
    end;
  finally
    CloseFd(Fds[0]);
    CloseFd(Fds[1]);
  end;
end;

procedure RunWayland(const Env: TEnvironment; const Mode, Log: string; const Args: TArgs);
begin
  var Server := TServer.Create(Mode);
  try
    Server.Run(Env, Log, Args);
  finally
    Server.Free;
  end;
end;

end.
