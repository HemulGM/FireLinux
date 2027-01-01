program InputChecks;

uses
  System.StartUpCopy, System.Classes, System.SysUtils, System.Types, System.UITypes,
  System.IOUtils, FMX.Platform.Linux, FMX.Forms, FMX.Types, FMX.Platform, FMX.Clipboard,
  FMX.Edit, FMX.StdCtrls, FireLinux.Api, FireLinux.Backend, FireLinux.Input, FireLinux.Keys,
  CheckSupport,
  DUnitX.TestFramework, CheckRunner;

type
  [TestFixture]
  TInputTests = class
  public
    [Test]
    procedure KeysPointerAndFocus;
  end;

  [TestFixture]
  TTouchTests = class
  public
    [Test]
    procedure GesturesAndCancellation;
  end;

  [TestFixture]
  TZoomTests = class
  private
    FStart, FUpdate, FFinish: Integer;
    FFinished: Boolean;
    procedure OnGesture(Sender: TObject; const Info: TGestureEventInfo; var Handled: Boolean);
  public
    [Test]
    procedure ContactDistance;
  end;

  TReceiver = class
    F6Down, F6Up, Clicks, Wheel, PhysicalDown, PhysicalUp: Integer;
    procedure Down(Sender: TObject; var Key: Word; var C: Char; Shift: TShiftState);
    procedure Up(Sender: TObject; var Key: Word; var C: Char; Shift: TShiftState);
    procedure Physical(Code: Word; Pressed: Boolean);
    procedure Click(Sender: TObject);
    procedure Scroll(Sender: TObject; Shift: TShiftState; Delta: Integer; var Handled: Boolean);
  end;

procedure TReceiver.Down(Sender: TObject; var Key: Word; var C: Char; Shift: TShiftState);
begin
  if (Key = vkF6) and (ssShift in Shift) then
    Inc(F6Down);
end;

procedure TReceiver.Up(Sender: TObject; var Key: Word; var C: Char; Shift: TShiftState);
begin
  if Key = vkF6 then
    Inc(F6Up);
end;

procedure TReceiver.Physical(Code: Word; Pressed: Boolean);
begin
  if Code = 64 then // Linux KEY_F6
    if Pressed then
      Inc(PhysicalDown)
    else
      Inc(PhysicalUp);
end;

procedure TReceiver.Click(Sender: TObject);
begin
  Inc(Clicks);
end;

procedure TReceiver.Scroll(Sender: TObject; Shift: TShiftState; Delta: Integer; var Handled: Boolean);
begin
  Inc(Wheel, Delta);
  Handled := True;
end;

procedure TypeKey(Key: Cardinal; Ch: Char; Shift: TShiftState = []);
begin
  var State := FmuxShiftStateToState(Shift);
  Assert.IsTrue(FmuxGenKeyDown(Key, Ch, State), 'Key down rejected: ' + IntToStr(Key));
  Assert.IsTrue(FmuxGenKeyUp(Key, Ch, State), 'Key up rejected: ' + IntToStr(Key));
end;

procedure TInputTests.KeysPointerAndFocus;
var
  Keyboard: IFireLinuxPhysicalKeyboard;
begin
  for var Key := vkF1 to vkF24 do
    Assert.IsTrue(KeyToVirtualKey(VirtualKeySym(Key, #0), 0) = Key, 'Function key mapping');
  Assert.IsTrue(KeyToVirtualKey($06C6, 30) = vkA, 'Cyrillic physical shortcut');
  Assert.IsTrue(VirtualKeySym(0, '界') = $0100754C, 'Unicode keysym');
  Assert.IsTrue(not FmuxGenKeyDown(High(Cardinal), #0, 0), 'Invalid virtual key');
  var R := TReceiver.Create;
  var Form := TForm.CreateNew(nil);
  try
    Form.SetBounds(100, 100, 420, 250);
    Form.OnKeyDown := R.Down;
    Form.OnKeyUp := R.Up;
    Form.OnMouseWheel := R.Scroll;
    var Button := TButton.Create(Form);
    Button.Parent := Form;
    Button.SetBounds(20, 20, 180, 40);
    Button.OnClick := R.Click;
    var Edit := TEdit.Create(Form);
    Edit.Parent := Form;
    Edit.SetBounds(20, 80, 270, 40);
    Form.Show;
    Pump(120);
    Driver.ActivateWindow(FormToWnd(Form));
    Pump(60);
    var P := Form.ClientToScreen(PointF(50, 40));
    Assert.IsTrue(FmuxGenMouseMove(P.X, P.Y), 'Move');
    Assert.IsTrue(FmuxGenMouseDown(1) and FmuxGenMouseUp(1), 'Click');
    WaitFor(function: Boolean begin Result := R.Clicks = 1 end, 'one button click');
    P := Form.ClientToScreen(PointF(300, 160));
    Assert.IsTrue(FmuxGenMouseMove(P.X, P.Y) and FmuxGenMouseWheel(0, 1), 'Wheel');
    WaitFor(function: Boolean begin Result := R.Wheel = 120 end, 'wheel units');
    Assert.IsTrue(TPlatformServices.Current.SupportsPlatformService(IFireLinuxPhysicalKeyboard, Keyboard), 'Physical keyboard');
    Keyboard.Subscribe(R.Physical);
    try
      TypeKey(vkF6, #0, [ssShift]);
      WaitFor(function: Boolean begin Result := (R.F6Down = 1) and (R.F6Up = 1) end, 'Shift+F6');
      if not Driver.IsWayland then
        Assert.IsTrue((R.PhysicalDown = 1) and (R.PhysicalUp = 1), 'X11 physical press and release');
    finally
      Keyboard.Unsubscribe(R.Physical);
    end;
    Edit.SetFocus;
    Assert.IsTrue(Edit.IsFocused, 'Edit focus');
    var Expected := 'aA';
    if ParamStr(1) = 'ru' then
      Expected := 'фФ'
    else if Driver.IsWayland then
      Expected := 'aAф中';
    for var Ch in Expected do
      TypeKey(0, Ch);
    WaitFor(function: Boolean begin Result := Edit.Text = Expected end, 'layout text: ' + Expected);
    TypeKey(vkA, #0, [ssCtrl]);
    WaitFor(function: Boolean begin Result := Edit.SelLength = Length(Expected) end, 'Ctrl+A');
    TypeKey(vkBack, #0);
    WaitFor(function: Boolean begin Result := Edit.Text = '' end, 'Backspace removes selection');
    Assert.IsTrue(R.Clicks = 1, 'No duplicate clicks');
  finally
    Form.Free;
    R.Free;
  end;
end;

type
  [TestFixture]
  TClipboardTests = class
  public
    [Test]
    procedure ReadSelection;
  end;

procedure TClipboardTests.ReadSelection;
var
  Clip: IFMXExtendedClipboardService;
begin
  Assert.IsTrue(TPlatformServices.Current.SupportsPlatformService(IFMXExtendedClipboardService, Clip), 'Clipboard');
  var Value := Clip.GetText;
  Assert.IsTrue(Value <> '', 'Empty selection from xclip');
  TFile.WriteAllText(ParamStr(2), Value, TEncoding.UTF8);
end;

// The test host terminates this owner once xclip has received the selection.
procedure ServeClipboard;
var
  Clip: IFMXExtendedClipboardService;
begin
  Assert.IsTrue(TPlatformServices.Current.SupportsPlatformService(IFMXExtendedClipboardService, Clip), 'Clipboard');
  Clip.SetText(TFile.ReadAllText(ParamStr(2), TEncoding.UTF8));
  System.Writeln('ready');
  Flush(Output);
  Pump(15000);
end;

var
  Began, Ended, Cancelled, Moves, Clicks: Integer;
  Gestures: array[TInteractiveGesture, TGesturePhase] of Integer;

procedure Touch(Data: Pointer; Action: TContactAction; X, Y: Single; Id: NativeInt);
begin
  case Action of
    TContactAction.TouchBegin: Inc(Began);
    TContactAction.TouchUpdate: Inc(Moves);
    TContactAction.TouchEnd: Inc(Ended);
    TContactAction.Cancel: Inc(Cancelled);
  end;
end;

procedure Motion(Data: Pointer; Action: TPointerAction; X, Y: Single; Modifiers: Integer);
begin
  if Action = TPointerAction.Up then
    Inc(Clicks);
end;

procedure Gesture(Data: Pointer; Kind: TInteractiveGesture; Phase: TGesturePhase; var Delta: TGestureDelta);
begin
  Inc(Gestures[Kind, Phase]);
end;

procedure PaintTouch(Data, Context: Pointer; const Dirty: TRectF);
begin
  // The backend can attach its first buffer only when the client provides a paint handler.
end;

procedure TZoomTests.OnGesture(Sender: TObject; const Info: TGestureEventInfo; var Handled: Boolean);
begin
  if Info.GestureID <> igiZoom then
    Exit;
  Handled := True;
  if TInteractiveGestureFlag.gfBegin in Info.Flags then
    FStart := Info.Distance
  else if TInteractiveGestureFlag.gfEnd in Info.Flags then
  begin
    FFinish := Info.Distance;
    FFinished := True;
  end
  else
    FUpdate := Info.Distance;
end;

procedure TZoomTests.ContactDistance;
begin
  var Form := TForm.CreateNew(nil);
  try
    Form.SetBounds(0, 0, 320, 220);
    Form.OnGesture := OnGesture;
    Form.Show;
    AddGestureRecognizer(FormToWnd(Form), Ord(TInteractiveGesture.Zoom));
    WaitFor(function: Boolean begin Result := FFinished end, 'zoom end');
    // The first contact stays at x=40. The second moves from 100 to 160 and then 70.
    Assert.AreEqual(120, FStart, 'Zoom start');
    Assert.AreEqual(30, FUpdate, 'Zoom inwards');
    Assert.AreEqual(30, FFinish, 'Zoom end');
  finally
    Form.Free;
  end;
end;

procedure TTouchTests.GesturesAndCancellation;
begin
  var Info := Default(TWindowBinding);
  Info.Title := 'Touch input';
  Info.Bounds := RectF(0, 0, 320, 220);
  Info.Touch := Touch;
  Info.Paint := PaintTouch;
  Info.Motion := Motion;
  Info.Gesture := Gesture;
  var W := Driver.CreateWindow(Info);
  try
    for var G := Low(TInteractiveGesture) to High(TInteractiveGesture) do
      AddGestureRecognizer(W, Ord(G));
    Driver.ShowWindow(W, True);
    WaitFor(function: Boolean begin Result := Cancelled = 1 end, 'touch cancel');
    Assert.IsTrue((Began = Ended + Cancelled) and (Moves >= 4), 'Balanced contacts');
    Assert.IsTrue(Clicks = 2, 'Only single-finger taps synthesize clicks');
    for var G in [TInteractiveGesture.Pan, TInteractiveGesture.Zoom, TInteractiveGesture.Rotate, TInteractiveGesture.LongTap] do
      Assert.IsTrue((Gestures[G, TGesturePhase.Start] = 1) and (Gestures[G, TGesturePhase.Finish] = 1),
        'Unbalanced continuous gesture ' + IntToStr(Ord(G)));
    Assert.IsTrue(Gestures[TInteractiveGesture.DoubleTap, TGesturePhase.Finish] = 1, 'Double tap');
    Assert.IsTrue(Gestures[TInteractiveGesture.TwoFingerTap, TGesturePhase.Finish] = 1, 'Two finger tap');
  finally
    Driver.DestroyWindow(W);
  end;
end;

begin
  StartChecks;
  RequirePrivateDisplay;
  if ParamStr(1) = 'write' then
    ServeClipboard
  else if ParamStr(1) = 'read' then
    RunFixture(TClipboardTests)
  else if ParamStr(1) = 'touch' then
    RunFixture(TTouchTests)
  else if ParamStr(1) = 'zoom' then
    RunFixture(TZoomTests)
  else
    RunFixture(TInputTests);
end.
