<# Build the Linux64 tests with Delphi, then run them on private displays in WSL. #>
[CmdletBinding()]
param(
  [string]$Sdk = $env:FIRELINUX_SDK,
  [string]$Bds = $env:BDS,
  [string]$Distro = 'Ubuntu-26.04',
  [ValidateSet('Debug','Release')][string]$Config = 'Release',
  [string]$BuildDir,
  [string]$StyleDir,
  [string]$Match,
  [string]$FmxLinux = $env:FIRELINUX_FMXLINUX,
  [switch]$BuildOnly,
  [switch]$RunOnly,
  [switch]$SkipGpu,
  [switch]$Skia,
  [switch]$Stress,
  [switch]$WSLg
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
if (!$BuildDir) { $BuildDir = Join-Path $repo "out\tests\$Config" }
$BuildDir = [IO.Path]::GetFullPath($BuildDir)
if ($RunOnly -and $BuildOnly) { throw 'Choose either -BuildOnly or -RunOnly' }

if (!$RunOnly) {
  if (!$Bds) { $Bds = (Get-ItemProperty 'HKCU:\Software\Embarcadero\BDS\37.0').RootDir }
  if (!$Sdk) { throw 'Pass -Sdk <Linux sysroot> or set FIRELINUX_SDK' }
  $Sdk = (Resolve-Path -LiteralPath $Sdk).Path
  $gcc = Get-ChildItem -LiteralPath "$Sdk\usr\lib\gcc\x86_64-linux-gnu" -Directory |
    Where-Object { Test-Path "$($_.FullName)\libgcc.a" } | Sort-Object { [int]($_.Name -replace '\D.*','') } | Select-Object -Last 1
  if (!$gcc -or !(Test-Path "$Sdk\usr\lib\x86_64-linux-gnu\libc.so.6")) { throw "Incomplete Linux64 SDK: $Sdk" }
  $lib = "$Bds\lib\linux64\$Config"
  # --no-config omits the GetIt library path configured in RAD Studio.
  $fmxLib = $lib
  if ($FmxLinux -or !(Test-Path -LiteralPath "$lib\FMX.Forms.dcu")) {
    if (!$FmxLinux) {
      $common = $env:BDSCOMMONDIR
      if (!$common) { $common = Join-Path ([Environment]::GetFolderPath('CommonDocuments')) 'Embarcadero\Studio\37.0' }
      $FmxLinux = Join-Path $common 'CatalogRepository\FmxLinux\1.82'
    }
    $fmxLib = Join-Path $FmxLinux "lib\$Config"
    if (!(Test-Path -LiteralPath "$fmxLib\FMX.Forms.dcu" -PathType Leaf)) {
      throw "Missing $fmxLib\FMX.Forms.dcu. Pass -FmxLinux <FmxLinux package directory>."
    }
    $fmxLib = (Resolve-Path -LiteralPath $fmxLib).Path
  }
  $dcc = "$Bds\bin\dcclinux64.exe"
  $src = "$repo\src"
  $paths = @($src, "$src\Compatibility", "$src\Backends\Wayland", "$src\Backends\Wayland\Protocols",
    "$src\Backends\X11", "$src\Rendering", "$src\Dialogs", "$repo\samples\Hello", $PSScriptRoot,
    "$PSScriptRoot\Host")
  if ($fmxLib -ne $lib) { $paths += $fmxLib }
  $defines = @('FRAMEWORK_FMX', $Config.ToUpperInvariant())
  New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
  # Never reuse a DCU from a different checkout, SDK, test define or build mode.
  $cache = Join-Path $BuildDir ([guid]::NewGuid().ToString('N'))
  $oldPath = $env:PATH
  $oldBds = $env:BDS
  try {
    $env:BDS = $Bds
    $env:PATH = "$Bds\bin;$Bds\bin64;$oldPath"
    $programs = @('FireLinuxTests', 'PlatformChecks', 'WindowLifecycleChecks', 'ResourceLeakChecks', 'InputChecks',
      'DisplayChecks', 'MainMenuChecks', 'LegacyMenuChecks', 'CairoChecks', 'FMXWindowChecks',
      'HelloDemoChecks', 'DialogChecks', 'FMXFileDialogChecks', 'DBusChecks', 'TextInputChecks',
      'FMXImeChecks', 'DragDropChecks', 'WindowChecks', 'PeerChecks', 'ComponentChecks', 'SceneChecks', 'Hello', 'CameraChecks')
    if (!$SkipGpu) { $programs += 'OpenGLChecks','VulkanChecks','Form3DChecks' }
    if ($Skia) { $programs += 'CanvasCheck' }
    foreach ($name in $programs) {
      $project = switch ($name) {
        'FireLinuxTests' { "$PSScriptRoot\Host\FireLinuxTests.dpr" }
        'Hello' { "$repo\samples\Hello\Hello.dpr" }
        'CanvasCheck' { "$PSScriptRoot\CanvasCheck\CanvasCheck.dpr" }
        default { "$PSScriptRoot\$name.dpr" }
      }
      $symbols = $defines
      if ($Skia -and $name -eq 'SceneChecks') { $symbols += 'FIRELINUX_TEST_SKIA' }
      $dcu = "$cache\common"
      if ($name -eq 'FireLinuxTests') { $dcu = "$cache\host" }
      if ($name -eq 'CameraChecks') {
        $symbols += 'FIRELINUX_CAMERA_TEST'
        $dcu = "$cache\camera"
      }
      $search = (@($dcu) + $paths + $lib) -join ';'
      $flags = @('--no-config','-Q',"-D$($symbols -join ';')",'-NSSystem;Xml;Data;Datasnap;Web;Soap;FMX;Posix;Linuxapi',
        "-E$BuildDir", "-NU$dcu", "-U$search", "-I$search", "-R$search", "--syslibroot:$Sdk",
        "--libpath:$lib;$Sdk\usr\lib\x86_64-linux-gnu;$($gcc.FullName)")
      if ($Config -eq 'Release') { $flags += '-$O+','-$D-' } else { $flags += '-$O-','-$D+' }
      if ($name -eq 'PlatformChecks') { $flags += '-GD' }
      if (!(Test-Path $dcu)) {
        New-Item -ItemType Directory -Force -Path $dcu | Out-Null
        $flags += '-B'
      }
      Write-Host "Building $name ($Config)"
      $log = & $dcc @flags $project 2>&1
      $result = $LASTEXITCODE
      $log | Set-Content -Encoding UTF8 "$BuildDir\$name.build.log"
      if ($result -ne 0 -or !(Test-Path "$BuildDir\$name")) {
        $log | Where-Object { "$_" -notlike 'Linker command*' } | Select-Object -Last 20 | Write-Host
        throw "Failed to build $name. See $BuildDir\$name.build.log"
      }
      if ($name -eq 'PlatformChecks') {
        $map = [IO.File]::ReadAllText("$BuildDir\PlatformChecks.map")
        if ($map -match 'FireLinux\.FmuxLoad\.o|[\\/]FMX\.Linux\.o|[\\/]FMUX\.o') { throw 'Legacy FMUX loader linked' }
        foreach ($unit in 'FMX.Platform.Linux','FireLinux.Backend.Factory','FireLinux.Api') {
          if (!$map.Contains("$unit.o")) { throw "Missing FireLinux object: $unit" }
        }
      }
    }
    if ($Skia) { Copy-Item "$Bds\Redist\linux64\libsk4d.so" $BuildDir -Force }
  } finally {
    $env:PATH = $oldPath
    $env:BDS = $oldBds
    if (Test-Path $cache) { Remove-Item -LiteralPath $cache -Recurse -Force }
  }
}
if ($BuildOnly) { return }
if (!(Test-Path -LiteralPath "$BuildDir\FireLinuxTests" -PathType Leaf)) {
  throw "Missing FireLinuxTests in $BuildDir. Build the suite before using -RunOnly."
}
function WslPath([string]$path) {
  $value = & wsl.exe -d $Distro --exec wslpath -a ($path.Replace('\','/'))
  if ($LASTEXITCODE -ne 0) { throw "Cannot convert $path for $Distro" }
  return $value.Trim()
}
$bin = WslPath $BuildDir
$assets = WslPath "$repo\samples\Hello\assets"
$options = @()
if ($SkipGpu) { $options += '--skip-gpu' }
if ($Skia) { $options += '--skia' }
if ($Stress) { $options += '--stress' }
if ($StyleDir) { $options += '--style-dir', (WslPath (Resolve-Path -LiteralPath $StyleDir).Path) }
if ($Match) { $options += '--match', $Match }
& wsl.exe -d $Distro --exec "$bin/FireLinuxTests" $assets @options
$failed = $LASTEXITCODE -ne 0
if ($WSLg) {
  $timer = [Diagnostics.Stopwatch]::StartNew()
  $status = 'PASS'
  $detail = ''
  try {
    & "$PSScriptRoot\wslg-check.ps1" -Distro $Distro -Executable "$bin/WindowLifecycleChecks" |
      Tee-Object -FilePath "$BuildDir\results\wslg.log"
  } catch {
    $failed = $true
    $status = 'FAIL'
    $detail = $_.Exception.Message
  }
  Write-Host "$status WSLg $detail"
  $summary = "$BuildDir\results\summary.json"
  $rows = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($summary))
  $rows = @($rows) + [pscustomobject]@{name='WSLg'; status=$status; seconds=$timer.Elapsed.TotalSeconds; detail=$detail}
  [IO.File]::WriteAllText($summary, (ConvertTo-Json -InputObject $rows))
  $report = "$BuildDir\results\junit.xml"
  $xml = New-Object System.Xml.XmlDocument
  $xml.Load($report)
  $root = $xml.DocumentElement
  $suite = $root.AppendChild($xml.CreateElement('testsuite'))
  $suite.SetAttribute('name', 'WSLg')
  $suite.SetAttribute('tests', '1')
  $suite.SetAttribute('errors', [string][int]($status -eq 'FAIL'))
  $case = $suite.AppendChild($xml.CreateElement('testcase'))
  $case.SetAttribute('classname', 'FireLinux.Host')
  $case.SetAttribute('name', 'WSLg')
  $case.SetAttribute('time', $timer.Elapsed.TotalSeconds.ToString('F3', [Globalization.CultureInfo]::InvariantCulture))
  $root.SetAttribute('tests', [string]([int]$root.GetAttribute('tests') + 1))
  if ($status -eq 'FAIL') {
    $case.AppendChild($xml.CreateElement('error')).SetAttribute('message', $detail)
    $root.SetAttribute('errors', [string]([int]$root.GetAttribute('errors') + 1))
  }
  $xml.Save($report)
}
if ($failed) { throw "Linux64 tests failed. See $BuildDir\results" }
