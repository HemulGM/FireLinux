{ FireLinux entry point for FMX.Platform. }
unit FMX.Platform.Linux;

interface

uses
  // FMX.Forms can initialize FMX.Platform before our implementation uses are visited.
  // The Wayland protocol descriptors must exist before RegisterCorePlatformServices connects.
  FireLinux.Wayland.Platform, FMX.Types, FMX.Forms;

type
  TLinuxWindowHandle = class(TWindowHandle)
  private
    FWindow: Pointer;
    FOwner: TCommonCustomForm;
    FContacts: TTouches;
    FChangingState: Boolean;
    function NativeWindow: Pointer;
  protected
    function GetScale: Single; override;
  public
    constructor Create(Form: TCommonCustomForm);
    destructor Destroy; override;
    property Window: Pointer read FWindow;
    property NativeHandle: Pointer read NativeWindow;
    property NativeDrawingArea: Pointer read NativeWindow;
  end;

function FormToHandle(const Form: TCommonCustomForm): TLinuxWindowHandle;
function FormToWnd(const Form: TCommonCustomForm): Pointer;
procedure RegisterCorePlatformServices;

implementation

uses
  System.Classes, System.SysUtils, System.Types, System.UITypes, System.Messaging,
  FMX.Platform, FMX.Graphics, FMX.Canvas.Linux, FMX.Controls.Linux,
  FireLinux.Backend, FireLinux.Backend.Factory, FireLinux.Input, FireLinux.Menus,
  FireLinux.Platform, FireLinux.Display, FireLinux.DialogService, FireLinux.Ime, FireLinux.Vulkan;

type
  TFormAccess = class(TCommonCustomForm);

  TWindowService = class(TInterfacedObject, IFMXWindowService, IFMXFullScreenWindowService,
    IFMXGestureRecognizersService, IFMXCanvasService)
  private
    FMainChanged: TMessageSubscriptionId;
    procedure MainChanged(const Sender: TObject; const Message: System.Messaging.TMessage);
  public
    constructor Create;
    destructor Destroy; override;
    function CreateWindow(const Form: TCommonCustomForm): TWindowHandle;
    procedure DestroyWindow(const Form: TCommonCustomForm);
    procedure ReleaseWindow(const Form: TCommonCustomForm);
    function FindForm(const Handle: TWindowHandle): TCommonCustomForm;
    procedure ShowWindow(const Form: TCommonCustomForm);
    procedure HideWindow(const Form: TCommonCustomForm);
    function CanShowModal: Boolean;
    function ShowWindowModal(const Form: TCommonCustomForm): TModalResult;
    procedure SetWindowCaption(const Form: TCommonCustomForm; const Caption: string);
    procedure SetWindowState(const Form: TCommonCustomForm; const State: TWindowState);
    procedure Activate(const Form: TCommonCustomForm);
    procedure BringToFront(const Form: TCommonCustomForm);
    procedure SendToBack(const Form: TCommonCustomForm);
    procedure SetFullScreen(const Form: TCommonCustomForm; const Value: Boolean);
    function GetFullScreen(const Form: TCommonCustomForm): Boolean;
    procedure SetShowFullScreenIcon(const Form: TCommonCustomForm; const Value: Boolean);
    procedure SetWindowRect(const Form: TCommonCustomForm; Bounds: TRectF);
    function GetWindowRect(const Form: TCommonCustomForm): TRectF;
    procedure SetClientSize(const Form: TCommonCustomForm; const Size: TPointF);
    function GetClientSize(const Form: TCommonCustomForm): TPointF;
    function GetWindowScale(const Form: TCommonCustomForm): Single;
    function ClientToScreen(const Form: TCommonCustomForm; const Point: TPointF): TPointF;
    function ScreenToClient(const Form: TCommonCustomForm; const Point: TPointF): TPointF;
    procedure SetCapture(const Form: TCommonCustomForm);
    procedure ReleaseCapture(const Form: TCommonCustomForm);
    procedure AddRecognizer(const Kind: TInteractiveGesture; const Form: TCommonCustomForm);
    procedure RemoveRecognizer(const Kind: TInteractiveGesture; const Form: TCommonCustomForm);
    procedure InvalidateWindowRect(const Form: TCommonCustomForm; Rect: TRectF);
    procedure InvalidateImmediately(const Form: TCommonCustomForm);
    procedure RegisterCanvasClasses;
    procedure UnregisterCanvasClasses;
  end;

function FormToHandle(const Form: TCommonCustomForm): TLinuxWindowHandle;
begin
  if (Form <> nil) and (Form.Handle is TLinuxWindowHandle) then
    Exit(TLinuxWindowHandle(Form.Handle));
  Result := nil;
end;

function FormToWnd(const Form: TCommonCustomForm): Pointer;
begin
  var Handle := FormToHandle(Form);
  if Handle = nil then
    Exit(nil);
  Result := Handle.Window;
end;

procedure PaintForm(Data, Context: Pointer; const Dirty: TRectF);
begin
  var Form := TFormAccess(Data);
  var Previous := Form.ContextHandle;
  Form.SetContextHandle(THandle(Context));
  try
    Form.PaintRects([Dirty]);
  finally
    Form.SetContextHandle(Previous);
  end;
end;

procedure MoveForm(Data: Pointer; Bounds: TRectF);
begin
  TCommonCustomForm(Data).SetBoundsF(Bounds);
end;

procedure ChangeState(Data: Pointer; State: TWindowState);
begin
  var Form := TCommonCustomForm(Data);
  var Handle := FormToHandle(Form);
  if Handle = nil then
    Exit;
  // A compositor notification must not issue another maximize/restore request.
  Handle.FChangingState := True;
  try
    Form.WindowState := State;
  finally
    Handle.FChangingState := False;
  end;
end;

procedure FocusForm(Data: Pointer; Active: Boolean);
begin
  if Active then
    TCommonCustomForm(Data).Activate
  else
    TCommonCustomForm(Data).Deactivate;
end;

procedure CloseForm(Data: Pointer);
begin
  TCommonCustomForm(Data).Close;
end;

procedure SendKey(Data: Pointer; Action: TKeyAction; Key: Word; Ch: Char; Modifiers: Integer);
begin
  var Form := TFormAccess(Data);
  var Shift := InputModifiers(Modifiers);
  if Action = TKeyAction.Down then
    Form.KeyDown(Key, Ch, Shift)
  else
    Form.KeyUp(Key, Ch, Shift);
end;

procedure SendPointer(Data: Pointer; Action: TPointerAction; X, Y: Single; Modifiers: Integer);
begin
  var Form := TFormAccess(Data);
  var Shift := InputModifiers(Modifiers);
  if Action = TPointerAction.Scroll then
  begin
    var Handled := False;
    Form.MouseWheel(Shift, Round(Y), Handled);
    Exit;
  end;
  var P := Form.ScreenToClient(PointF(X, Y));
  case Action of
    TPointerAction.Move:
      Form.MouseMove(Shift, P.X, P.Y);
    TPointerAction.Down:
      Form.MouseDown(InputButton(Modifiers), Shift, P.X, P.Y);
    TPointerAction.Up:
      Form.MouseUp(InputButton(Modifiers), Shift, P.X, P.Y);
  end;
end;

procedure SendContact(Data: Pointer; Action: TContactAction; X, Y: Single; Id: NativeInt);
const
  Actions: array[TContactAction] of TTouchAction = (TTouchAction.Down, TTouchAction.Move, TTouchAction.Up, TTouchAction.Cancel);
begin
  var Form := TFormAccess(Data);
  var Handle := FormToHandle(Form);
  if Handle = nil then
    Exit;
  var Index := 0;
  while (Index < Length(Handle.FContacts)) and (Handle.FContacts[Index].Id <> Id) do
    Inc(Index);
  if Index = Length(Handle.FContacts) then
  begin
    if Action <> TContactAction.TouchBegin then
      Exit;
    SetLength(Handle.FContacts, Index + 1);
  end;
  Handle.FContacts[Index].Id := Id;
  Handle.FContacts[Index].Location := Form.ScreenToClient(PointF(X, Y));
  Handle.FContacts[Index].Action := Actions[Action];
  var Points := Copy(Handle.FContacts);
  if Action in [TContactAction.TouchEnd, TContactAction.Cancel] then
    Delete(Handle.FContacts, Index, 1);
  Form.MultiTouch(Points, Actions[Action]);
end;

procedure SendGesture(Data: Pointer; Kind: TInteractiveGesture; Phase: TGesturePhase; var Delta: TGestureDelta);
var
  Hit, Target: IGestureControl;
begin
  var Form := TFormAccess(Data);
  var Handle := FormToHandle(Form);
  if (Handle = nil) or (Length(Handle.FContacts) = 0) then
    Exit;
  var Event := Default(TGestureEventInfo);
  Event.GestureID := igiZoom + Ord(Kind);
  Event.Location := Handle.FContacts[0].Location;
  Event.TapLocation := Handle.FContacts[High(Handle.FContacts)].Location;
  Event.Angle := Delta.Angle;
  // FMX reports the current separation, while Delta.Offset is relative to touch-down.
  if Length(Handle.FContacts) = 2 then
    Event.Distance := Round(Event.Location.Distance(Event.TapLocation));
  if Kind in [TInteractiveGesture.DoubleTap, TInteractiveGesture.TwoFingerTap, TInteractiveGesture.PressAndTap] then
    Event.Flags := [TInteractiveGestureFlag.gfBegin, TInteractiveGestureFlag.gfEnd]
  else if Phase = TGesturePhase.Start then
    Include(Event.Flags, TInteractiveGestureFlag.gfBegin)
  else if Phase = TGesturePhase.Finish then
    Include(Event.Flags, TInteractiveGestureFlag.gfEnd);
  if Supports(Form.ObjectAtPoint(Form.ClientToScreen(Event.Location)), IGestureControl, Hit) and
    Supports(Hit.GetFirstControlWithGesture(Kind), IGestureControl, Target) then
    Target.CMGesture(Event)
  else
    Form.CMGesture(Event);
end;

constructor TLinuxWindowHandle.Create(Form: TCommonCustomForm);
begin
  inherited Create;
  FOwner := Form;
  var Binding := Default(TWindowBinding);
  Binding.Data := Form;
  Binding.Title := Form.Caption;
  Binding.Bounds := Form.BoundsF;
  Binding.BorderStyle := Form.BorderStyle;
  Binding.SystemMenuIcon := TBorderIcon.biSystemMenu in Form.BorderIcons;
  Binding.MaximizeIcon := TBorderIcon.biMaximize in Form.BorderIcons;
  Binding.MinimizeIcon := TBorderIcon.biMinimize in Form.BorderIcons;
  Binding.GPUSurface := TWindowStyle.GPUSurface in Form.WindowStyle;
  Binding.Popup := Form.FormStyle = TFormStyle.Popup;
  Binding.StayOnTop := Form.FormStyle = TFormStyle.StayOnTop;
  Binding.Transparent := Form.Transparency;
  Binding.Paint := PaintForm;
  Binding.BoundsChanged := MoveForm;
  Binding.StateChanged := ChangeState;
  Binding.Activate := FocusForm;
  Binding.Close := CloseForm;
  Binding.Key := SendKey;
  Binding.Motion := SendPointer;
  Binding.Touch := SendContact;
  Binding.Gesture := SendGesture;
  FWindow := Driver.CreateWindow(Binding);
  if FWindow = nil then
    raise EInvalidOperation.Create('Could not create a Linux window');
end;

destructor TLinuxWindowHandle.Destroy;
begin
  if FWindow <> nil then
    Driver.DestroyWindow(FWindow);
  inherited;
end;

function TLinuxWindowHandle.NativeWindow: Pointer;
begin
  Result := Driver.GetWindowNativeHandle(Window);
end;

function TLinuxWindowHandle.GetScale: Single;
begin
  Result := Driver.GetWindowScale(Window);
end;

constructor TWindowService.Create;
begin
  inherited;
  FMainChanged := TMessageManager.DefaultManager.SubscribeToMessage(TMainFormChangedMessage, MainChanged);
end;

destructor TWindowService.Destroy;
begin
  TMessageManager.DefaultManager.Unsubscribe(TMainFormChangedMessage, FMainChanged);
  inherited;
end;

procedure TWindowService.MainChanged(const Sender: TObject; const Message: System.Messaging.TMessage);
begin
  Driver.SetMainWindow(FormToWnd(TMainFormChangedMessage(Message).Value));
end;

function TWindowService.CreateWindow(const Form: TCommonCustomForm): TWindowHandle;
begin
  Result := TLinuxWindowHandle.Create(Form);
end;

procedure TWindowService.DestroyWindow(const Form: TCommonCustomForm);
begin
  // FMX frees the handle immediately afterwards. Detach while Form.Handle is still valid.
  var Handle := FormToHandle(Form);
  if (Handle <> nil) and (Handle.Window <> nil) then
  begin
    var Window := Handle.Window;
    Handle.FWindow := nil;
    Driver.DestroyWindow(Window);
  end;
end;

procedure TWindowService.ReleaseWindow(const Form: TCommonCustomForm);
begin
  // ReleaseForm queues destruction; callbacks may still be unwinding.
  if Form.Handle <> nil then
    HideWindow(Form);
end;

function TWindowService.FindForm(const Handle: TWindowHandle): TCommonCustomForm;
begin
  if Handle is TLinuxWindowHandle then
    Exit(TLinuxWindowHandle(Handle).FOwner);
  Result := nil;
end;

procedure TWindowService.ShowWindow(const Form: TCommonCustomForm);
begin
  Driver.ShowWindow(FormToWnd(Form), True);
  if Form.WindowState <> TWindowState.wsNormal then
    SetWindowState(Form, Form.WindowState);
end;

procedure TWindowService.HideWindow(const Form: TCommonCustomForm);
begin
  Driver.ShowWindow(FormToWnd(Form), False);
end;

function TWindowService.CanShowModal: Boolean;
begin
  Result := True;
end;

procedure CheckModal(Data: Pointer; var Value: Integer);
begin
  var Form := TCommonCustomForm(Data);
  if Form.ModalResult <> mrNone then
    Form.CloseModal;
  Value := Form.ModalResult;
end;

function TWindowService.ShowWindowModal(const Form: TCommonCustomForm): TModalResult;
begin
  Form.ModalResult := mrNone;
  Form.Show;
  try
    Result := Driver.ShowModal(FormToWnd(Form), CheckModal);
    if Result = mrNone then
      Result := mrCancel;
  finally
    Form.Hide;
  end;
end;

procedure TWindowService.SetWindowCaption(const Form: TCommonCustomForm; const Caption: string);
begin
  Driver.SetWindowTitle(FormToWnd(Form), PChar(Caption));
end;

procedure TWindowService.SetWindowState(const Form: TCommonCustomForm; const State: TWindowState);
begin
  var Handle := FormToHandle(Form);
  if (Handle <> nil) and not Handle.FChangingState then
    Driver.SetWindowState(Handle.Window, State);
end;

procedure TWindowService.Activate(const Form: TCommonCustomForm);
begin
  Driver.ActivateWindow(FormToWnd(Form));
end;

procedure TWindowService.BringToFront(const Form: TCommonCustomForm);
begin
  Driver.WindowBringToFront(FormToWnd(Form));
end;

procedure TWindowService.SendToBack(const Form: TCommonCustomForm);
begin
  Driver.WindowSendToBack(FormToWnd(Form));
end;

procedure TWindowService.SetFullScreen(const Form: TCommonCustomForm; const Value: Boolean);
begin
  Driver.SetWindowFullScreen(FormToWnd(Form), Value);
end;

function TWindowService.GetFullScreen(const Form: TCommonCustomForm): Boolean;
begin
  Result := Driver.GetWindowFullScreen(FormToWnd(Form));
end;

procedure TWindowService.SetShowFullScreenIcon(const Form: TCommonCustomForm; const Value: Boolean);
begin
  // Neither xdg-shell nor EWMH provides a fullscreen caption button hint.
end;

procedure TWindowService.SetWindowRect(const Form: TCommonCustomForm; Bounds: TRectF);
begin
  Driver.SetWindowRect(FormToWnd(Form), Bounds);
end;

function TWindowService.GetWindowRect(const Form: TCommonCustomForm): TRectF;
begin
  Result := TRectF.Create(PointF(Form.Left, Form.Top), Form.Width, Form.Height);
  if Form.Handle <> nil then
    Driver.GetWindowRect(FormToWnd(Form), Result);
end;

procedure TWindowService.SetClientSize(const Form: TCommonCustomForm; const Size: TPointF);
begin
  Driver.SetClientSize(FormToWnd(Form), Size);
end;

function TWindowService.GetClientSize(const Form: TCommonCustomForm): TPointF;
begin
  Result := PointF(Form.Width, Form.Height);
  if Form.Handle <> nil then
    Driver.GetClientSize(FormToWnd(Form), Result);
end;

function TWindowService.GetWindowScale(const Form: TCommonCustomForm): Single;
begin
  if Form.Handle = nil then
    Exit(Driver.GetScreenScale);
  Result := Form.Handle.Scale;
end;

function TWindowService.ClientToScreen(const Form: TCommonCustomForm; const Point: TPointF): TPointF;
begin
  Result := Driver.ClientToScreen(FormToWnd(Form), Point);
end;

function TWindowService.ScreenToClient(const Form: TCommonCustomForm; const Point: TPointF): TPointF;
begin
  Result := Driver.ScreenToClient(FormToWnd(Form), Point);
end;

procedure TWindowService.SetCapture(const Form: TCommonCustomForm);
begin
  Driver.SetCapture(FormToWnd(Form));
end;

procedure TWindowService.ReleaseCapture(const Form: TCommonCustomForm);
begin
  Driver.ReleaseCapture(FormToWnd(Form));
end;

procedure TWindowService.AddRecognizer(const Kind: TInteractiveGesture; const Form: TCommonCustomForm);
begin
  AddGestureRecognizer(FormToWnd(Form), Ord(Kind));
end;

procedure TWindowService.RemoveRecognizer(const Kind: TInteractiveGesture; const Form: TCommonCustomForm);
begin
  RemoveGestureRecognizer(FormToWnd(Form), Ord(Kind));
end;

procedure TWindowService.InvalidateWindowRect(const Form: TCommonCustomForm; Rect: TRectF);
begin
  Driver.InvalidateRect(FormToWnd(Form), Rect);
end;

procedure TWindowService.InvalidateImmediately(const Form: TCommonCustomForm);
begin
  Driver.ProcessUpdates(FormToWnd(Form));
end;

procedure TWindowService.RegisterCanvasClasses;
begin
  RegisterLinuxCanvas;
end;

procedure TWindowService.UnregisterCanvasClasses;
begin
  UnregisterLinuxCanvas;
end;

procedure RegisterCorePlatformServices;
begin
  OpenDisplay;
  InstallDefault3D;
  RegisterApplicationServices;
  RegisterDisplayServices;
  RegisterDialogService;
  RegisterTextInput;
  RegisterInputService;
  var Windows := TWindowService.Create;
  var Services := TPlatformServices.Current;
  Services.AddPlatformService(IFMXWindowService, Windows);
  Services.AddPlatformService(IFMXFullScreenWindowService, Windows);
  Services.AddPlatformService(IFMXGestureRecognizersService, Windows);
  Services.AddPlatformService(IFMXCanvasService, Windows);
  InstallWaylandMenuService;
end;

end.
