# Linux64 regression tests with DUnitX

Run the suite from PowerShell in the repository root:

```powershell
.\tests\run.ps1 -Sdk D:\LinuxSDK\ubuntu-22.04 -Distro Ubuntu-26.04
```

`-Sdk` points to the local Linux64 sysroot with `usr\lib\x86_64-linux-gnu\libc.so.6`
and `usr\lib\gcc\x86_64-linux-gnu\<version>\libgcc.a`. You can also set `FIRELINUX_SDK`.
The script uses `BDS` or the Delphi 13 registry entry. Override it with `-Bds` if necessary.
If the Delphi Linux64 library lacks `FMX.Forms.dcu`, the script looks for the GetIt package
`CatalogRepository\FmxLinux\1.82` under `BDSCOMMONDIR` or the standard Delphi 13 public documents
directory. Pass `-FmxLinux <package directory>` or set `FIRELINUX_FMXLINUX` for another location.
The package must contain `lib\<Config>\FMX.Forms.dcu` and the matching Linux resources.
Use the installed Delphi Linux64 compiler, framework units and resources. The Linux64 library path must
include `DUnitX.TestFramework`, `DUnitX.Filters` and `DUnitX.Loggers.XML.JUnit` (included with Delphi 13).
The runner leaves Delphi sources in the local installation. DUnitX is only needed for the test projects.

## How tests run

Each DUnitX project defines `[TestFixture]` classes and `[Test]` or `[TestCase]` methods.
[CheckRunner.pas](CheckRunner.pas) runs the selected fixtures with DUnitX and fails the process if a test
fails, no test is selected, or a method runs without assertions. `[Setup]` and `[TearDown]` manage per-test
resources. For example, [FMXFileDialogChecks](FMXFileDialogChecks.dpr) creates a fresh directory for each case.
[CairoChecks](CairoChecks.dpr) reports each repaint scale and image codec separately.

PowerShell builds the Linux64 programs and starts [FireLinuxTests](Host/FireLinuxTests.dpr) in WSL.
This Delphi console program starts a fresh process for each backend and scenario. This isolates process-wide FMX
initialization, the display connection, renderer choice and application shutdown. The sample `Hello`,
intentional display disconnections and Windows visibility checks are verified by the host. Protocol peers
and desktop tools check behavior outside the application. The clipboard writer and `--observe` modes are
helper processes, so they do not depend on reaching the end of a DUnitX run.

## WSL dependencies

In addition to the [runtime libraries](../README.md#requirements), install these packages in the test distribution:

```sh
sudo apt install dbus-daemon libglib2.0-0t64 libgtk-3-0t64 libgdk-pixbuf-2.0-0 \
  weston libwayland-server0 wl-clipboard xvfb xauth xclip openbox x11-utils \
  xdotool fonts-dejavu-core \
  x11-xkb-utils x11-xserver-utils xkb-data libxtst6 libegl1 libgl1-mesa-dri \
  libvulkan1 mesa-vulkan-drivers fonts-noto-core fonts-noto-cjk adwaita-icon-theme shared-mime-info
```

These package names apply to Ubuntu 26.04 with Weston 14. On Ubuntu 20.04 use `dbus`, `libglib2.0-0`,
`libgtk-3-0` and `libgdk-pixbuf2.0-0` for the first four packages. Weston 8 reads the headless display
scale from a private `weston.ini` and runs the nested input tests with desktop-shell.
The [Wayland fixture](Host/Host.Wayland.pas) uses libwayland-server with the protocol
descriptors already in `src`. The nested input tests use Weston's X11 backend with the Pixman renderer
and, on newer versions, kiosk-shell. The host starts the [GDBus portal](Host/Host.Portal.pas) and [GTK 3 XDND peer](Host/Host.Gtk.pas)
in separate processes. These test services do not add dependencies to FireLinux applications.

## Options and results

| Option | Effect |
| --- | --- |
| `-Config Debug` | Use debug libraries and disable optimization. The default is Release. |
| `-BuildDir D:\Temp\FireLinux` | Change the output directory from `out\tests\<Config>`. Choose a drive mounted in WSL with execute permission. |
| `-BuildOnly` / `-RunOnly` | Split compilation and execution. For `-RunOnly`, use the same build directory and renderer options. |
| `-Match 'CairoChecks\|DialogChecks'` | Select scenario labels using a regular expression. Use `-RunOnly` to reuse compiled executables. |
| `-SkipGpu` | Skip the dedicated OpenGL, Vulkan and 3D form projects. The sample still needs its runtime dependencies. |
| `-Skia` | Build CanvasCheck and copy the installed `Redist\linux64\libsk4d.so` into the build directory. |
| `-Stress` | Increase window stress from 1,000 to 10,000 cycles per backend. |
| `-StyleDir <directory>` | Use `ImpressiveDark_Linux.style` and `ImpressiveLight_Linux.style` from the local Delphi Linux style directory. The test loads these files in place. |
| `-WSLg` | Also show a uniquely titled form on the real WSLg desktop and check Windows `RAIL_WINDOW` visibility after show, hide, close, repeated remapping and destruction. Requires an interactive Windows session. |

Each build starts with fresh DCUs. CameraChecks uses its own DCUs with `FIRELINUX_CAMERA_TEST`.
The PlatformChecks link map must contain the FireLinux driver factory, platform and API objects and exclude
the old FMUX loader. Compilation logs and the map are in the build directory.

The runner uses temporary home and runtime directories, a session bus with no service activation, Xvfb with
Xauthority and headless Weston. Only `-WSLg` opens a window on the host desktop. The private sessions own
the synthetic keyboard and pointer events and the clipboard. **Do not set `FIRELINUX_PRIVATE_TEST=1` on your desktop.**

`results/summary.json` records PASS, FAIL or SKIP and elapsed seconds per scenario. Publish
`results/junit.xml` in CI to see each DUnitX test case. The combined XML prefixes class names with the
scenario label, including the backend. `FireLinux.Host` covers external checks, skipped scenarios and errors
outside test methods, including timeouts and missing reports. One scenario can run several tests, so the
JSON and XML counts differ. The process returns a nonzero exit code on failure.

Inspect `results/<label>.log` for individual runs, including Hello's self-test events. PeerChecks also
writes a directory for each case with the individual client and server logs. SceneChecks saves the
transparent client frames as PNG files.

To repeat selected cases from WSL after a build, run the Delphi host from the repository root.
The first argument points to the sample images. The host looks for test programs next to its executable.

```sh
out/tests/Release/FireLinuxTests samples/Hello/assets --match 'WindowLifecycle|DisplayChecks|InputChecks'
out/tests/Release/FireLinuxTests samples/Hello/assets --match 'PeerChecks|ComponentChecks|ResourceLeakChecks' --stress
```

Each invocation replaces both summaries. Keep separate build directories to retain independent reports.

To run a single DUnitX case directly, use its full name from the process log. For example, after a Release
build, from the repository root in WSL:

```sh
xvfb-run -a env FIRELINUX_BACKEND=x11 FIRELINUX_PRIVATE_TEST=1 \
  FIRELINUX_DUNITX_TEST=CairoChecks.TCairoTests.PartialRepaint.Fractional \
  FIRELINUX_DUNITX_XML="$PWD/out/tests/Release/fractional.xml" \
  out/tests/Release/CairoChecks
```

Both variables are optional for direct execution. Omit `FIRELINUX_DUNITX_TEST` to run the whole selected
fixture. The project keeps its original scenario arguments. Use `FireLinuxTests` with `--match` for tests that need a
mock portal, a protocol server or another client.
For example, to include both installed FMX styles and the longer stress run from Windows:

```powershell
.\tests\run.ps1 -Sdk $env:FIRELINUX_SDK -Skia -Stress `
  -StyleDir "$env:PUBLIC\Documents\Embarcadero\Studio\37.0\Styles\Linux"
```

For native heap diagnostics on a machine with Valgrind, run a small number of cycles on a private X server:

```sh
xvfb-run -a env FIRELINUX_BACKEND=x11 FIRELINUX_PRIVATE_TEST=1 \
  valgrind --leak-check=full --show-leak-kinds=definite out/tests/Release/ResourceLeakChecks 100
```

Valgrind changes process memory consumption. Compare leak records with an uninstrumented stress run and
with the system libraries' own initialization costs. Delphi's memory manager may group multiple allocations
inside a single native block.

## Coverage and limits

- Both backends: FMX services, nested modal loops, close actions, timers, thread dispatch, destruction during
  callbacks, native menu popups, clipboard formats, file dialogs, D-Bus cancellation, PDF and the Hello sample.
- PeerChecks verifies automatic selection with both servers, fallback to X11, forced and invalid backends,
  and startup without a server. The disconnect test shuts down a disposable second server with an open
  client and expects a diagnostic and exit code 1. It does not expect automatic reconnection.
- WindowLifecycleChecks checks which overlapping form receives a click after raising, lowering, capturing
  and hiding windows. It frees an owner with two visible owned forms. On Wayland, stacking here is the
  client's local input order; compositor-wide stacking is controlled by the desktop.
- ComponentChecks exercises selection, resizing, remapping, Unicode and leap dates in TStringGrid, TListView,
  TTreeView, TMemo and TCalendar. SceneChecks registers fonts from a file and memory and renders mixed RTL text.
- After a warm-up, 1,000 window cycles per backend check FMX forms, native window counts, open descriptors
  and resident memory. Growth beyond one descriptor or 32 MiB fails the check. This detects sustained growth;
  it cannot prove the absence of small leaks. A second process invalidates 32 windows on a 20 ms timer,
  records the longest gap, then measures process CPU time during 1.5 seconds of idle operation.
- X11: XTEST with US and Russian layouts, bidirectional large UTF-8 transfers with xclip, fractional DPI,
  a live RandR resize, and Openbox for the sample's window management checks. A GTK 3 peer sends and
  receives local file URIs and UTF-8 text larger than 1 MiB via XDND.
- Wayland: Weston at scales 1 and 2, generated input within the client, lifetime of published surfaces,
  and a socket-pair fixture for moving a window to a 2× output and unplugging it, xdg-shell capabilities,
  touch gestures including the distance delivered to an FMX form during a pinch, text-input v1/v3,
  password privacy, Unicode deletion, drag sources, targets, cancellation and transfers larger than 1 MiB.
- A separate Weston inside Xvfb delivers `wl_keyboard` events for repeat, modifier release, loss of focus,
  Compose, AltGr and live US/Russian layout changes. `wl-copy` and `wl-paste` exchange text, PNG pixels
  and URI lists with a focused FireLinux client in both directions.
- Rendering: Cairo/Pango, PNG and JPEG, pixel readback, moving 3D meshes, multisampling,
  OpenGL RGB and BGR uploads, scissored clears and mipmap filters, Vulkan partial
  updates, fullscreen transitions and direct versus raster presentation. Each renderer checks rounded
  corners, transparent padding and translucent pixels, then compares its Wayland and X11 frames byte for byte.
  The runner requests software GL. On Mesa with a mapped
  zero page, the direct Wayland EGL case is marked SKIP and the raster fallback is checked.
- The V4L2 driver and touch contacts are simulated. No physical camera, touchscreen, printer or hardware
  GPU is required or certified by these tests. Printing uses the file device only.
