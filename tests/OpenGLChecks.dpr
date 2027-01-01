program OpenGLChecks;

uses
  System.StartUpCopy, System.SysUtils, System.Types, System.UITypes, System.Classes,
  FMX.Forms, FMX.Types, FMX.Types3D, FMX.Graphics, Linuxapi.OpenGL,
  FireLinux.OpenGL, FireLinux.Vulkan, FMX.Context.Linux,
  HelloMain,
  HelloWindow,
  CheckSupport, DUnitX.TestFramework, CheckRunner;

type
  [TestFixture]
  TOpenGLTests = class
  public
    [SetupFixture]
    procedure SelectRenderer;
    [Test]
    procedure RenderTarget;
    [Test]
    procedure TextureRows;
    [Test]
    procedure MipmapFilters;
    [Test]
    procedure ScissorClear;
    [Test]
    procedure SharedTextures;
    [Test]
    procedure Viewport;
  end;

procedure TOpenGLTests.SharedTextures;
var
  Main: Pointer;
  Texture: Cardinal;
  Worker: TThread;
  WorkerError: string;
  SharedTexture: Boolean;
begin
  Main := CreateSharedOpenGLContext;
  Assert.IsTrue(Main <> nil, 'shared desktop OpenGL context');
  System.Writeln('OpenGL: ', string(PAnsiChar(glGetString(GL_VERSION))));
  glGenTextures(1, @Texture);
  glBindTexture(GL_TEXTURE_2D, Texture);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, nil);
  glFinish;
  SharedTexture := False;
  Worker := TThread.CreateAnonymousThread(
    procedure
    begin
      try
        MakeOpenGLContextCurrent(CreateThreadOpenGLContext);
        SharedTexture := glIsTexture(Texture) <> 0;
        MakeOpenGLContextCurrent(nil);
      except on E: Exception do WorkerError := E.Message; end;
    end);
  Worker.FreeOnTerminate := False;
  try
    Worker.Start;
    Worker.WaitFor;
  finally
    Worker.Free;
  end;
  MakeOpenGLContextCurrent(Main);
  glDeleteTextures(1, @Texture);
  Assert.IsTrue(WorkerError = '', 'worker context: ' + WorkerError);
  Assert.IsTrue(SharedTexture, 'textures shared between main and worker contexts');
end;

procedure TOpenGLTests.RenderTarget;
var
  Texture: TTexture;
  Context: TContext3D;
  Pixels: array[0..1023] of Cardinal;
begin
  Assert.IsTrue(TContextManager.DefaultContextClass = TCustomContextOpenGL, 'OpenGL context selected');
  Texture := TTexture.Create;
  try
    Texture.Style := [TTextureStyle.RenderTarget];
    Texture.SetSize(32, 32);
    Context := TContextManager.CreateFromTexture(Texture, TMultisample.None, True);
    try
      Assert.IsTrue(Context.BeginScene, 'FBO with depth/stencil');
      try
        Context.Clear([TClearTarget.Color, TClearTarget.Depth, TClearTarget.Stencil],
          $FF336699, 1, 0);
      finally Context.EndScene; end;
      Context.CopyToBits(@Pixels[0], 32 * 4, Rect(0, 0, 32, 32));
      Assert.IsTrue((Pixels[0] = $FF336699) and (Pixels[1023] = $FF336699),
        'BGRA readback matches clear color');
    finally Context.Free; end;
  finally Texture.Free; end;
end;

procedure TOpenGLTests.TextureRows;
const
  PackedRGB: array[0..11] of Byte = (255,0,0, 0,255,0, 0,0,255, 255,255,255);
  PaddedBGR: array[0..13] of Byte = (0,0,255, 0,255,0, 42, 255,0,0, 255,255,255, 42);
  RGBX: array[0..15] of Byte = (255,0,0,0, 0,255,0,1, 0,0,255,2, 255,255,255,3);
  Expected: array[0..3] of Cardinal = ($FFFF0000, $FF00FF00, $FF0000FF, $FFFFFFFF);

  procedure Check(Format: TPixelFormat; Data: Pointer; Pitch: Integer);
  var
    Actual: array[0..3] of Cardinal;
  begin
    var Texture := TTexture.Create;
    try
      Texture.Style := [TTextureStyle.Dynamic];
      Texture.PixelFormat := Format;
      Texture.SetSize(2, 2);
      Texture.UpdateTexture(Data, Pitch);
      glBindTexture(GL_TEXTURE_2D, Texture.Handle);
      glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, @Actual[0]);
      Assert.IsTrue(CompareMem(@Expected[0], @Actual[0], SizeOf(Actual)), 'Texture pitch ' + Pitch.ToString);
    finally
      Texture.Free;
    end;
  end;
begin
  Check(TPixelFormat.RGB, @PackedRGB[0], 6);
  Check(TPixelFormat.BGR, @PaddedBGR[0], 7);
  Check(TPixelFormat.RGB, @RGBX[0], 8);
  try
    Check(TPixelFormat.RGB, @PackedRGB[0], 5);
    Assert.Fail('Accepted a pitch shorter than a packed RGB row');
  except
    on E: EContext3DException do
      Assert.IsTrue(E.Message.Contains('pitch'), E.Message);
  end;
end;

procedure TOpenGLTests.MipmapFilters;
var
  Pixels: array[0..255] of Cardinal;
  MinFilter, LevelWidth: Integer;
begin
  FillChar(Pixels, SizeOf(Pixels), $FF);
  var Texture := TTexture.Create;
  try
    Texture.Style := [TTextureStyle.MipMaps];
    Texture.PixelFormat := TPixelFormat.BGRA;
    Texture.SetSize(16, 16);
    for var Filter in [TTextureFilter.Linear, TTextureFilter.Nearest] do
    begin
      Texture.MinFilter := Filter;
      Texture.UpdateTexture(@Pixels[0], 16 * 4);
      glBindTexture(GL_TEXTURE_2D, Texture.Handle);
      glGetTexLevelParameteriv(GL_TEXTURE_2D, 1, GL_TEXTURE_WIDTH, @LevelWidth);
      glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, @MinFilter);
      Assert.AreEqual(8, LevelWidth, 'First mip level');
      if Filter = TTextureFilter.Linear then
        Assert.IsTrue(MinFilter = GL_LINEAR_MIPMAP_LINEAR, 'Trilinear minification')
      else
        Assert.IsTrue(MinFilter = GL_NEAREST_MIPMAP_NEAREST, 'Nearest mip level');
    end;
  finally
    Texture.Free;
  end;
end;

procedure TOpenGLTests.ScissorClear;
var
  Pixels: array[0..255] of Cardinal;
begin
  var Texture := TTexture.Create;
  try
    Texture.Style := [TTextureStyle.RenderTarget];
    Texture.SetSize(16, 16);
    var Context := TContextManager.CreateFromTexture(Texture, TMultisample.None, True);
    try
      Assert.IsTrue(Context.BeginScene);
      try
        Context.SetScissorRect(RectF(0, 0, 8, 16));
        Context.SetContextState(TContextState.csScissorOn);
        Context.Clear($FF0000FF);
        Context.SetContextState(TContextState.csScissorOff);
        Context.Clear($FFFF0000);
        Context.SetContextState(TContextState.csScissorOn);
        Context.Clear($FF00FF00);
      finally
        Context.EndScene;
      end;
      Context.CopyToBits(@Pixels[0], 16 * 4, Rect(0, 0, 16, 16));
      Assert.IsTrue(Pixels[7] = $FF00FF00, 'Inside scissor');
      Assert.IsTrue(Pixels[8] = $FFFF0000, 'Outside scissor');
    finally
      Context.Free;
    end;
  finally
    Texture.Free;
  end;
end;

procedure TOpenGLTests.Viewport;
var
  Form: THelloForm;
  Before, After: TBitmap;
  A, B: TBitmapData;
  Changed, Shapes, X, Y: Integer;

  procedure Capture(Bitmap: TBitmap);
  begin
    Bitmap.SetSize(Round(Form.Viewport3D1.Width), Round(Form.Viewport3D1.Height));
    Assert.IsTrue(Bitmap.Canvas.BeginScene, 'Cairo capture');
    try Form.Viewport3D1.PaintTo(Bitmap.Canvas, Bitmap.BoundsF);
    finally Bitmap.Canvas.EndScene; end;
  end;

begin
  Form := THelloForm.Create(nil);
  Before := TBitmap.Create;
  After := TBitmap.Create;
  try
    Form.SceneSpin.IsChecked := False;
    Form.DemoTabs.ActiveTab := Form.TabItem3D;
    Form.Show;
    for X := 1 to 20 do begin Application.ProcessMessages; TThread.Sleep(10); end;
    Capture(Before);
    Assert.IsTrue(Form.Viewport3D1.Context <> nil, 'real TViewport3D creates context');
    Form.SceneCube.RotationAngle.Y := Form.SceneCube.RotationAngle.Y + 65;
    Capture(After);
    Assert.IsTrue(Before.Map(TMapAccess.Read, A), 'first frame map');
    try
      Assert.IsTrue(After.Map(TMapAccess.Read, B), 'second frame map');
      try
        Changed := 0; Shapes := 0;
        for Y := 0 to Before.Height - 1 do
          for X := 0 to Before.Width - 1 do
          begin
            if A.GetPixel(X, Y) <> $FF192331 then Inc(Shapes);
            if A.GetPixel(X, Y) <> B.GetPixel(X, Y) then Inc(Changed);
          end;
        Assert.IsTrue(Shapes > 1000, 'lit meshes rendered through Cairo readback');
        Assert.IsTrue(Changed > 100, 'rotation changes actual rendered pixels');
      finally After.Unmap(B); end;
    finally Before.Unmap(A); end;
    Form.Viewport3D1.Multisample := TMultisample.None;
    Form.ClientWidth := 760;
    Application.ProcessMessages;
    Capture(After);
    Assert.IsTrue(After.Width = Round(Form.Viewport3D1.Width), 'resize and MSAA recreation');
    Form.Viewport3D1.Multisample := TMultisample.FourSamples;
    Capture(After);
    Assert.IsTrue(Form.Viewport3D1.Context.BeginScene, 'restored multisample context');
    Form.Viewport3D1.Context.EndScene;
  finally
    After.Free; Before.Free; Form.Free;
  end;
end;

procedure TOpenGLTests.SelectRenderer;
begin
  RegisterOpenGLContext;
end;

begin
  StartChecks;
  RunFixture(TOpenGLTests);
end.
