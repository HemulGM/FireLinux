unit FMX.Context.Linux;

interface

uses
  System.Types, System.UITypes, System.Math.Vectors, System.Generics.Collections,
  FMX.Types, FMX.Types3D, FMX.Graphics;

type
  TCustomContextOpenGL = class(TContext3D)
  private
    FTarget, FResolved, FDepth, FColor, FImage: Cardinal;
    FWidthPx, FHeightPx, FSamples, FPrevious: Integer;
    FPrograms: TDictionary<UInt64, Cardinal>;
    FProgram: Cardinal;
    FSamplers: TDictionary<string, Integer>;
    function Uniform(const Name: string): Integer;
    procedure Resolve;
    procedure ApplyState;
  protected
    procedure DoCreateBuffer; override;
    procedure DoFreeBuffer; override;
    procedure DoResize; override;
    procedure DoCopyToBits(const Bits: Pointer; const Pitch: Integer; const Area: TRect); override;
    function DoBeginScene: Boolean; override;
    procedure DoEndScene; override;
    procedure DoClear(const Targets: TClearTargets; const Color: TAlphaColor; const Depth: Single; const Stencil: Cardinal); override;
    procedure DoSetContextState(State: TContextState); override;
    procedure DoSetStencilOp(const Fail, ZFail, ZPass: TStencilOp); override;
    procedure DoSetStencilFunc(const Func: TStencilFunc; Ref, Mask: Cardinal); override;
    procedure DoSetScissorRect(const Bounds: TRectF); override;
    procedure DoDrawPrimitivesBatch(const Kind: TPrimitivesKind; const Vertices, Indices: Pointer;
      const Elements: TVertexDeclaration; const VertexSize, VertexCount, IndexSize, IndexCount: Integer); override;
    class function DoBitmapToTexture(const Bitmap: TBitmap): TTexture; override;
    class procedure DoInitializeTexture(const Texture: TTexture); override;
    class procedure DoFinalizeTexture(const Texture: TTexture); override;
    class procedure DoUpdateTexture(const Texture: TTexture; const Bits: Pointer; const Pitch: Integer); override;
    class procedure DoInitializeShader(const Shader: TContextShader); override;
    class procedure DoFinalizeShader(const Shader: TContextShader); override;
    procedure DoSetShaders(const VertexShader, PixelShader: TContextShader); override;
    procedure DoSetShaderVariable(const Name: string; const Data: array of TVector3D); overload; override;
    procedure DoSetShaderVariable(const Name: string; const Texture: TTexture); overload; override;
    procedure DoSetShaderVariable(const Name: string; const Matrix: TMatrix3D); overload; override;
    function GetIndexBufferSupport: TContext3D.TIndexBufferSupport; override;
  public
    destructor Destroy; override;
    class function Valid: Boolean; override;
    class function MaxTextureSize: Integer; override;
    class function TextureUnitCount: Integer; override;
    class function PixelFormat: TPixelFormat; override;
    class function Style: TContextStyles; override;
  end;

procedure RegisterContextClasses;
procedure UnregisterContextClasses;

implementation

uses
  System.Classes, System.SysUtils, System.Math, Linuxapi.OpenGL, FMX.Platform.Linux,
  FMX.Canvas.GPU, FireLinux.OpenGL;

threadvar
  LocalContext: Pointer;

procedure MakeCurrent;
begin
  if LocalContext = nil then
  begin
    if TThread.CurrentThread.ThreadID = MainThreadID then
      LocalContext := CreateSharedOpenGLContext
    else
      LocalContext := CreateThreadOpenGLContext;
  end;
  MakeOpenGLContextCurrent(LocalContext);
end;

procedure RegisterContextClasses;
begin
  if not Assigned(glGetString) and (InitOpenGL = 0) then
    raise EContext3DException.Create('Could not load libGL.so.1');
  MakeCurrent;
  TContextManager.RegisterContext(TCustomContextOpenGL, True);
end;

procedure UnregisterContextClasses;
begin
  // The driver releases the shared EGL group after destroying its windows.
  LocalContext := nil;
end;

class function TCustomContextOpenGL.Valid: Boolean;
begin
  Result := Assigned(glGetString) and Assigned(glCreateShader) and Assigned(glGenFramebuffersEXT);
end;

class function TCustomContextOpenGL.MaxTextureSize: Integer;
begin
  MakeCurrent;
  glGetIntegerv(GL_MAX_TEXTURE_SIZE, @Result);
end;

class function TCustomContextOpenGL.TextureUnitCount: Integer;
begin
  MakeCurrent;
  glGetIntegerv(GL_MAX_TEXTURE_IMAGE_UNITS, @Result);
end;

class function TCustomContextOpenGL.PixelFormat: TPixelFormat;
begin
  Result := TPixelFormat.BGRA;
end;

class function TCustomContextOpenGL.Style: TContextStyles;
begin
  Result := [TContextStyle.RenderTargetFlipped];
end;

function TCustomContextOpenGL.GetIndexBufferSupport: TContext3D.TIndexBufferSupport;
begin
  Result := TIndexBufferSupport.Int32;
end;

procedure AllocateImage(var Image: Cardinal; W, H: Integer);
begin
  var Previous: Integer;
  glGetIntegerv(GL_TEXTURE_BINDING_2D, @Previous);
  glGenTextures(1, @Image);
  glBindTexture(GL_TEXTURE_2D, Image);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_BGRA, GL_UNSIGNED_BYTE, nil);
  glBindTexture(GL_TEXTURE_2D, Previous);
end;

class function TCustomContextOpenGL.DoBitmapToTexture(const Bitmap: TBitmap): TTexture;
begin
  if (Bitmap <> nil) and Bitmap.CanvasClass.InheritsFrom(TCustomCanvasGpu) then
  begin
    if Bitmap.IsEmpty then
      Exit(nil);
    Exit(TBitmapCtx(Bitmap.Handle).PaintingTexture);
  end;
  Result := inherited;
end;

class procedure TCustomContextOpenGL.DoInitializeTexture(const Texture: TTexture);
begin
  if (Texture.Handle <> 0) or (Texture.Width <= 0) or (Texture.Height <= 0) then
    Exit;
  MakeCurrent;
  var Image: Cardinal;
  AllocateImage(Image, Texture.Width, Texture.Height);
  ITextureAccess(Texture).Handle := TTextureHandle(Image);
end;

class procedure TCustomContextOpenGL.DoFinalizeTexture(const Texture: TTexture);
begin
  var Image := Cardinal(Texture.Handle);
  if Image = 0 then
    Exit;
  MakeCurrent;
  glDeleteTextures(1, @Image);
  ITextureAccess(Texture).Handle := 0;
end;

procedure SetTextureFilters(const Texture: TTexture);
const
  Filters: array[TTextureFilter] of Integer = (GL_NEAREST, GL_LINEAR);
  MipFilters: array[TTextureFilter] of Integer = (GL_NEAREST_MIPMAP_NEAREST, GL_LINEAR_MIPMAP_LINEAR);
begin
  if TTextureStyle.MipMaps in Texture.Style then
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, MipFilters[Texture.MinFilter])
  else
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, Filters[Texture.MinFilter]);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, Filters[Texture.MagFilter]);
end;

class procedure TCustomContextOpenGL.DoUpdateTexture(const Texture: TTexture; const Bits: Pointer; const Pitch: Integer);
var
  Converted: TArray<TAlphaColor>;
begin
  if (Bits = nil) or (Texture.Handle = 0) then
    Exit;
  var PixelSize := PixelFormatBytes[Texture.PixelFormat];
  var Format := GL_BGRA;
  var Data := Bits;
  var Stride := Pitch;
  // FMX uses RGBX/BGRX. A shorter pitch can also describe packed 24-bit rows.
  if (Texture.PixelFormat in [TPixelFormat.RGB, TPixelFormat.BGR]) and
    (Pitch < Int64(Texture.Width) * 4) then
  begin
    PixelSize := 3;
    if Texture.PixelFormat = TPixelFormat.RGB then
      Format := GL_RGB
    else
      Format := GL_BGR;
  end;
  if (PixelSize = 0) or (Pitch < Int64(Texture.Width) * PixelSize) then
    raise EContext3DException.Create('Invalid OpenGL texture row pitch or pixel format');
  if Texture.PixelFormat = TPixelFormat.RGBA then
    Format := GL_RGBA
  else if (PixelSize <> 3) and (Texture.PixelFormat <> TPixelFormat.BGRA) then
  begin
    // In particular, the unused byte of RGBX must not become the alpha channel.
    SetLength(Converted, NativeInt(Texture.Width) * Texture.Height);
    for var Y := 0 to Texture.Height - 1 do
      ScanlineToAlphaColor(PByte(Bits) + NativeInt(Y) * Pitch, @Converted[NativeInt(Y) * Texture.Width],
        Texture.Width, Texture.PixelFormat);
    Data := Pointer(Converted);
    PixelSize := 4;
    Stride := Texture.Width * PixelSize;
  end;
  MakeCurrent;
  var Previous: Integer;
  glGetIntegerv(GL_TEXTURE_BINDING_2D, @Previous);
  glBindTexture(GL_TEXTURE_2D, Texture.Handle);
  glPushClientAttrib(GL_CLIENT_PIXEL_STORE_BIT);
  try
    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
    glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);
    if Stride mod PixelSize = 0 then
    begin
      glPixelStorei(GL_UNPACK_ROW_LENGTH, Stride div PixelSize);
      glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, Texture.Width, Texture.Height, Format, GL_UNSIGNED_BYTE, Data);
    end
    else
    begin
      // GL_UNPACK_ROW_LENGTH counts whole pixels, not bytes of padding.
      glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
      for var Y := 0 to Texture.Height - 1 do
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, Y, Texture.Width, 1, Format, GL_UNSIGNED_BYTE,
          PByte(Data) + NativeInt(Y) * Stride);
    end;
    if TTextureStyle.MipMaps in Texture.Style then
      glGenerateMipmap(GL_TEXTURE_2D);
    SetTextureFilters(Texture);
  finally
    glPopClientAttrib;
    glBindTexture(GL_TEXTURE_2D, Previous);
  end;
end;

procedure TCustomContextOpenGL.DoCreateBuffer;
  procedure Attach(var Buffer: Cardinal; Format, Attachment: Cardinal);
  begin
    glGenRenderbuffersEXT(1, @Buffer);
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, Buffer);
    if FSamples > 1 then
      glRenderbufferStorageMultisampleEXT(GL_RENDERBUFFER_EXT, FSamples, Format, FWidthPx, FHeightPx)
    else
      glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, Format, FWidthPx, FHeightPx);
    glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, Attachment, GL_RENDERBUFFER_EXT, Buffer);
  end;
  procedure CheckBuffer;
  begin
    var Status := glCheckFramebufferStatusEXT(GL_FRAMEBUFFER_EXT);
    if Status <> GL_FRAMEBUFFER_COMPLETE_EXT then
      raise EContext3DException.CreateFmt('Incomplete OpenGL framebuffer: %x', [Status]);
  end;
begin
  if FTarget <> 0 then
    Exit;
  MakeCurrent;
  var OldTarget, OldRender: Integer;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING_EXT, @OldTarget);
  glGetIntegerv(GL_RENDERBUFFER_BINDING_EXT, @OldRender);
  try
    if Texture = nil then
    begin
      FWidthPx := Max(1, Round(Width * Scale));
      FHeightPx := Max(1, Round(Height * Scale));
      AllocateImage(FImage, FWidthPx, FHeightPx);
    end
    else
    begin
      FWidthPx := Texture.Width;
      FHeightPx := Texture.Height;
      if Texture.Handle = 0 then
        Texture.Initialize;
      FImage := Texture.Handle;
    end;
    glGenFramebuffersEXT(1, @FResolved);
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, FResolved);
    glFramebufferTexture2DEXT(GL_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_TEXTURE_2D, FImage, 0);
    CheckBuffer;
    FTarget := FResolved;
    FSamples := 1;
    if (Multisample <> TMultisample.None) and Assigned(glRenderbufferStorageMultisampleEXT) and Assigned(glBlitFramebuffer) then
    begin
      glGetIntegerv(GL_MAX_SAMPLES, @FSamples);
      FSamples := Min(FSamples, 1 shl Ord(Multisample));
    end;
    if FSamples > 1 then
    begin
      glGenFramebuffersEXT(1, @FTarget);
      glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, FTarget);
      Attach(FColor, GL_RGBA8, GL_COLOR_ATTACHMENT0_EXT);
    end;
    if DepthStencil then
    begin
      Attach(FDepth, GL_DEPTH24_STENCIL8_EXT, GL_DEPTH_ATTACHMENT_EXT);
      glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_STENCIL_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, FDepth);
    end;
    CheckBuffer;
  finally
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, OldRender);
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, OldTarget);
  end;
end;

procedure TCustomContextOpenGL.DoFreeBuffer;
begin
  if (FResolved = 0) and (FImage = 0) then
    Exit;
  MakeCurrent;
  if FTarget <> FResolved then
    glDeleteFramebuffersEXT(1, @FTarget);
  glDeleteFramebuffersEXT(1, @FResolved);
  glDeleteRenderbuffersEXT(1, @FColor);
  glDeleteRenderbuffersEXT(1, @FDepth);
  if Texture = nil then
    glDeleteTextures(1, @FImage);
  FTarget := 0;
  FResolved := 0;
  FImage := 0;
  FColor := 0;
  FDepth := 0;
end;

procedure TCustomContextOpenGL.DoResize;
begin
  // SetSize recreates the framebuffer immediately after this notification.
end;

destructor TCustomContextOpenGL.Destroy;
begin
  if FPrograms <> nil then
  begin
    MakeCurrent;
    for var Id in FPrograms.Values do
      glDeleteProgram(Id);
    FPrograms.Free;
  end;
  FSamplers.Free;
  inherited;
end;

function TCustomContextOpenGL.DoBeginScene: Boolean;
begin
  MakeCurrent;
  if (Texture <> nil) and (FImage <> Texture.Handle) then
    DoFreeBuffer;
  if FTarget = 0 then
    DoCreateBuffer;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING_EXT, @FPrevious);
  glPushAttrib(GL_ALL_ATTRIB_BITS);
  glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, FTarget);
  glViewport(0, 0, FWidthPx, FHeightPx);
  glDepthFunc(GL_LEQUAL);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  glFrontFace(GL_CW);
  Result := True;
end;

procedure TCustomContextOpenGL.Resolve;
begin
  if FResolved = FTarget then
    Exit;
  glDisable(GL_SCISSOR_TEST);
  glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, FTarget);
  glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, FResolved);
  glBlitFramebuffer(0, 0, FWidthPx, FHeightPx, 0, 0, FWidthPx, FHeightPx, GL_COLOR_BUFFER_BIT, GL_NEAREST);
end;

procedure TCustomContextOpenGL.DoEndScene;
begin
  Resolve;
  glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, FPrevious);
  if (Texture <> nil) and (TTextureStyle.MipMaps in Texture.Style) then
  begin
    glBindTexture(GL_TEXTURE_2D, FImage);
    glGenerateMipmap(GL_TEXTURE_2D);
    SetTextureFilters(Texture);
  end;
  glPopAttrib;
  if Parent is TLinuxWindowHandle then
    FlushOpenGLBuffer(TLinuxWindowHandle(Parent).Window, FImage);
  inherited;
end;

procedure TCustomContextOpenGL.DoCopyToBits(const Bits: Pointer; const Pitch: Integer; const Area: TRect);
begin
  if (Bits = nil) or (FResolved = 0) then
    Exit;
  var Region := TRect.Intersect(Area, Rect(0, 0, FWidthPx, FHeightPx));
  if Region.IsEmpty or (Pitch < Region.Right * 4) then
    Exit;
  MakeCurrent;
  var Previous: Integer;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING_EXT, @Previous);
  glPushAttrib(GL_SCISSOR_BIT);
  try
    Resolve;
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, FResolved);
    for var Y := Region.Top to Region.Bottom - 1 do
      glReadPixels(Region.Left, FHeightPx - 1 - Y, Region.Width, 1, GL_BGRA, GL_UNSIGNED_BYTE,
        PByte(Bits) + NativeInt(Pitch) * Y + Region.Left * 4);
  finally
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, Previous);
    glPopAttrib;
  end;
end;

procedure Toggle(Cap: Cardinal; Enabled: Boolean);
begin
  if Enabled then
    glEnable(Cap)
  else
    glDisable(Cap);
end;

procedure TCustomContextOpenGL.DoClear(const Targets: TClearTargets; const Color: TAlphaColor; const Depth: Single; const Stencil: Cardinal);
begin
  var Mask: Cardinal := 0;
  // Clear can precede the first draw batch or follow a scissor state change.
  Toggle(GL_SCISSOR_TEST, CurrentStates[TContextState.csScissorOn]);
  glPushAttrib(GL_COLOR_BUFFER_BIT or GL_DEPTH_BUFFER_BIT or GL_STENCIL_BUFFER_BIT);
  if TClearTarget.Color in Targets then
  begin
    glColorMask(1, 1, 1, 1);
    glClearColor(TAlphaColorRec(Color).R / 255, TAlphaColorRec(Color).G / 255,
      TAlphaColorRec(Color).B / 255, TAlphaColorRec(Color).A / 255);
    Mask := Mask or GL_COLOR_BUFFER_BIT;
  end;
  if TClearTarget.Depth in Targets then
  begin
    glDepthMask(1);
    glClearDepth(Depth);
    Mask := Mask or GL_DEPTH_BUFFER_BIT;
  end;
  if TClearTarget.Stencil in Targets then
  begin
    glClearStencil(Stencil);
    Mask := Mask or GL_STENCIL_BUFFER_BIT;
  end;
  glClear(Mask);
  glPopAttrib;
end;

procedure TCustomContextOpenGL.ApplyState;
begin
  Toggle(GL_BLEND, CurrentStates[TContextState.csAlphaBlendOn]);
  Toggle(GL_DEPTH_TEST, DepthStencil and CurrentStates[TContextState.csZTestOn]);
  Toggle(GL_STENCIL_TEST, DepthStencil and CurrentStates[TContextState.csStencilOn]);
  Toggle(GL_SCISSOR_TEST, CurrentStates[TContextState.csScissorOn]);
  glDepthMask(Ord(CurrentStates[TContextState.csZWriteOn]));
  var Write := Ord(not CurrentStates[TContextState.csColorWriteOff]);
  glColorMask(Write, Write, Write, Write);
  Toggle(GL_CULL_FACE, CurrentStates[TContextState.csFrontFace] or CurrentStates[TContextState.csBackFace]);
  if CurrentStates[TContextState.csFrontFace] then
    glCullFace(GL_BACK)
  else
    glCullFace(GL_FRONT);
end;

procedure TCustomContextOpenGL.DoSetContextState(State: TContextState);
begin
  // Each batch applies the complete FMX state, including after a nested scene.
end;

procedure TCustomContextOpenGL.DoSetScissorRect(const Bounds: TRectF);
begin
  var Factor: Single := Scale;
  if Texture <> nil then
    Factor := 1;
  glScissor(Round(Bounds.Left * Factor), FHeightPx - Round(Bounds.Bottom * Factor),
    Max(0, Round(Bounds.Width * Factor)), Max(0, Round(Bounds.Height * Factor)));
end;

procedure TCustomContextOpenGL.DoSetStencilOp(const Fail, ZFail, ZPass: TStencilOp);
const
  Ops: array[TStencilOp] of Cardinal = (GL_KEEP, GL_ZERO, GL_REPLACE, GL_INCR, GL_DECR, GL_INVERT);
begin
  glStencilOp(Ops[Fail], Ops[ZFail], Ops[ZPass]);
end;

procedure TCustomContextOpenGL.DoSetStencilFunc(const Func: TStencilFunc; Ref, Mask: Cardinal);
const
  Tests: array[TStencilFunc] of Cardinal = (GL_NEVER, GL_LESS, GL_LEQUAL, GL_GREATER, GL_GEQUAL, GL_EQUAL, GL_NOTEQUAL, GL_ALWAYS);
begin
  glStencilFunc(Tests[Func], Ref, Mask);
end;

class procedure TCustomContextOpenGL.DoInitializeShader(const Shader: TContextShader);
var
  Status, Size: Integer;
  Error: array[0..2047] of AnsiChar;
begin
  MakeCurrent;
  var Source := Shader.GetSourceByArch(TContextShaderArch.GLSL);
  Size := Length(Source.Code);
  if Size = 0 then
    raise EContext3DException.Create('No GLSL source for ' + Shader.Name);
  var Code := Pointer(Source.Code);
  var Kind := GL_VERTEX_SHADER;
  if Shader.Kind = TContextShaderKind.PixelShader then
    Kind := GL_FRAGMENT_SHADER;
  var Id := glCreateShader(Kind);
  glShaderSource(Id, 1, Pointer(@Code), @Size);
  glCompileShader(Id);
  glGetShaderiv(Id, GL_COMPILE_STATUS, @Status);
  if Status = 0 then
  begin
    glGetShaderInfoLog(Id, SizeOf(Error), nil, @Error[0]);
    glDeleteShader(Id);
    raise EContext3DException.Create(Shader.Name + ': ' + string(UTF8String(PAnsiChar(@Error[0]))));
  end;
  Shader.Handle := TContextShaderHandle(Id);
end;

class procedure TCustomContextOpenGL.DoFinalizeShader(const Shader: TContextShader);
begin
  if Shader.Handle = 0 then
    Exit;
  MakeCurrent;
  glDeleteShader(Shader.Handle);
  Shader.Handle := 0;
end;

procedure TCustomContextOpenGL.DoSetShaders(const VertexShader, PixelShader: TContextShader);
var
  Status: Integer;
  Error: array[0..2047] of AnsiChar;
begin
  if FPrograms = nil then
  begin
    FPrograms := TDictionary<UInt64, Cardinal>.Create;
    FSamplers := TDictionary<string, Integer>.Create;
  end;
  var Key := (UInt64(VertexShader.Handle) shl 32) or UInt64(PixelShader.Handle);
  if not FPrograms.TryGetValue(Key, FProgram) then
  begin
    FProgram := glCreateProgram;
    glAttachShader(FProgram, VertexShader.Handle);
    glAttachShader(FProgram, PixelShader.Handle);
    glBindAttribLocation(FProgram, 0, 'a_Position');
    glBindAttribLocation(FProgram, 1, 'a_Normal');
    glBindAttribLocation(FProgram, 2, 'a_Color');
    glBindAttribLocation(FProgram, 3, 'a_TexCoord0');
    glBindAttribLocation(FProgram, 4, 'a_TexCoord1');
    glLinkProgram(FProgram);
    glGetProgramiv(FProgram, GL_LINK_STATUS, @Status);
    if Status = 0 then
    begin
      glGetProgramInfoLog(FProgram, SizeOf(Error), nil, @Error[0]);
      glDeleteProgram(FProgram);
      raise EContext3DException.Create('GLSL link: ' + string(UTF8String(PAnsiChar(@Error[0]))));
    end;
    FPrograms.Add(Key, FProgram);
  end;
  FSamplers.Clear;
  glUseProgram(FProgram);
end;

function TCustomContextOpenGL.Uniform(const Name: string): Integer;
begin
  // The GLSL generator prefixes both the struct and each field with '_'.
  Result := glGetUniformLocation(FProgram, PAnsiChar(UTF8String('_' + Name.Replace('.', '._'))));
  if Result < 0 then
    Result := glGetUniformLocation(FProgram, PAnsiChar(UTF8String(Name)));
end;

procedure TCustomContextOpenGL.DoSetShaderVariable(const Name: string; const Matrix: TMatrix3D);
begin
  var Location := Uniform(Name);
  if Location < 0 then
    Exit;
  // FMX's GLSL generator represents a matrix as four dot-product vectors.
  var Columns := Matrix.Transpose;
  glUniform4fv(Location, 4, @Columns.m11);
end;

procedure TCustomContextOpenGL.DoSetShaderVariable(const Name: string; const Data: array of TVector3D);
var
  Variable: TContextShaderVariable;
begin
  var Location := Uniform(Name);
  if (Location < 0) or (Length(Data) = 0) then
    Exit;
  if CurrentPixelShader.GetSourceByArch(TContextShaderArch.GLSL).FindVariable(Name, Variable) or
    CurrentVertexShader.GetSourceByArch(TContextShaderArch.GLSL).FindVariable(Name, Variable) then
    case Variable.Kind of
      TContextShaderVariableKind.Float:
        begin
          glUniform1f(Location, Data[0].X);
          Exit;
        end;
      TContextShaderVariableKind.Float2:
        begin
          glUniform2f(Location, Data[0].X, Data[0].Y);
          Exit;
        end;
      TContextShaderVariableKind.Float3:
        begin
          glUniform3f(Location, Data[0].X, Data[0].Y, Data[0].Z);
          Exit;
        end;
    end;
  glUniform4fv(Location, Length(Data), @Data[0].X);
end;

procedure TCustomContextOpenGL.DoSetShaderVariable(const Name: string; const Texture: TTexture);
begin
  var Location := Uniform(Name);
  if Location < 0 then
    Exit;
  var Slot: Integer;
  if not FSamplers.TryGetValue(Name, Slot) then
  begin
    Slot := FSamplers.Count;
    FSamplers.Add(Name, Slot);
  end;
  glActiveTexture(GL_TEXTURE0 + Slot);
  if Texture <> nil then
  begin
    if Texture.Handle = 0 then
      Texture.Initialize;
    glBindTexture(GL_TEXTURE_2D, Texture.Handle);
    SetTextureFilters(Texture);
  end
  else
    glBindTexture(GL_TEXTURE_2D, 0);
  glUniform1i(Location, Slot);
  glActiveTexture(GL_TEXTURE0);
end;

procedure TCustomContextOpenGL.DoDrawPrimitivesBatch(const Kind: TPrimitivesKind; const Vertices, Indices: Pointer;
  const Elements: TVertexDeclaration; const VertexSize, VertexCount, IndexSize, IndexCount: Integer);
const
  Modes: array[TPrimitivesKind] of Cardinal = (GL_POINTS, GL_LINES, GL_TRIANGLES);
  procedure Attribute(Index, Count: Integer; Address: Pointer; Format: Cardinal = GL_FLOAT);
  begin
    glEnableVertexAttribArray(Index);
    glVertexAttribPointer(Index, Count, Format, Ord(Format = GL_UNSIGNED_BYTE), VertexSize, Address);
  end;
begin
  ApplyState;
  glUseProgram(FProgram);
  glBindBuffer(GL_ARRAY_BUFFER, 0);
  glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
  glVertexAttrib4f(2, 1, 1, 1, 1);
  for var Element in Elements do
  begin
    var Address := PByte(Vertices) + Element.Offset;
    case Element.Format of
      TVertexFormat.Vertex:
        Attribute(0, 3, Address);
      TVertexFormat.Normal:
        Attribute(1, 3, Address);
      TVertexFormat.Color0:
        Attribute(2, GL_BGRA, Address, GL_UNSIGNED_BYTE);
      TVertexFormat.ColorF0:
        Attribute(2, 4, Address);
      TVertexFormat.TexCoord0:
        Attribute(3, 2, Address);
      TVertexFormat.TexCoord1:
        Attribute(4, 2, Address);
    end;
  end;
  if (Indices = nil) or (IndexCount = 0) then
    glDrawArrays(Modes[Kind], 0, VertexCount)
  else if IndexSize = 2 then
    glDrawElements(Modes[Kind], IndexCount, GL_UNSIGNED_SHORT, Indices)
  else
    glDrawElements(Modes[Kind], IndexCount, GL_UNSIGNED_INT, Indices);
  for var I := 0 to 4 do
    glDisableVertexAttribArray(I);
end;

end.
