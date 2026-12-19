# xTool Studio on Fedora (Wine)

One root script that installs [xTool Studio](https://www.xtool.com/pages/software) (Windows build) under Wine for a desktop user on Fedora. It works around the installer check that otherwise fails under Wine.

The procedure the script automates was tested with Fedora 45, Wine 11.23 (Staging, Fedora package), xTool Studio 1.12.8 (`xTool-Studio-x64-1.12.8.exe`), and KDE Plasma on Wayland.

## Usage

1. Download the Windows installer from xTool's website into `~/Downloads`.
2. Stay logged into your desktop session and make sure xTool Studio is not running.
3. Run:

```sh
sudo ./install-xtool-studio.sh
```

Options:

```
install-xtool-studio.sh [-u USER] [-p WINEPREFIX] [INSTALLER.exe]
  -u USER        target user (default: $SUDO_USER)
  -p WINEPREFIX  Wine prefix (default: ~USER/.wine)
  INSTALLER.exe  default: newest ~USER/Downloads/xTool-Studio-*.exe
```

When it finishes, xTool Studio is in the application menu and on the desktop. You can also launch it with:

```sh
WINEPREFIX=~/.wine wine 'C:\users\<user>\AppData\Local\Programs\xTool Studio\xTool Studio.exe'
```

The script can be run again, for example to install a newer xTool Studio version.

## What it does

1. Installs `wine`, `winetricks`, `mingw64-gcc` and `mingw32-gcc` with dnf.
2. Copies the display, D-Bus and XDG variables from the user's running desktop session, then runs every Wine command as that user (never as root).
3. Creates or updates the Wine prefix (`wineboot -u`).
4. Builds a small replacement `powershell.exe` (64-bit and 32-bit), installs it in the prefix's `system32` and `syswow64`, sets the DLL override `powershell.exe=native`, and checks that it returns the expected exit codes.
5. Runs the xTool Studio installer silently (`/S`) and checks the app's executable exists.
6. Creates the `.desktop` launchers with `winemenubuilder`.

## Why a fake `powershell.exe`

The installer (electron-builder NSIS) checks whether xTool Studio is already running with:

```
powershell.exe -C "if ((Get-CimInstance -ClassName Win32_Process | ? {$_.Path -and $_.Path.StartsWith('C:\users\<user>\AppData\Local\Programs\xTool Studio', 'CurrentCultureIgnoreCase')}).Count -gt 0) { exit 0 } else { exit 1 }"
```

Wine's `powershell.exe` is a stub that always exits 0. The installer then believes the app is running, tries to stop it, and aborts with exit code 2 without installing anything.

The replacement (source embedded in the script, written to `~/.local/share/wine-mocks/powershell-mock.c`) returns 1 ("not running") for any command that queries `Win32_Process` and contains `exit 0`, and 0 for everything else.

Because of this, the installer can no longer detect a running xTool Studio. The script checks it itself and refuses to run while the app is open.

## SELinux and dnf

RPM package scripts run in the SELinux domain `rpm_script_t`. Some shells (sandboxed or restricted ones) can't switch to it. Then every package script fails with status 127, dnf reports "Transaction failed", and for example `/usr/bin/wine` is never created. The script tests this switch (`runcon -t rpm_script_t`) and, if it is blocked, runs dnf through `systemd-run` instead. In a normal root terminal, dnf runs directly.

## Files created

| Path | Content |
| --- | --- |
| `~/.wine` (or `-p`) | Wine prefix, xTool Studio in `drive_c/users/<user>/AppData/Local/Programs/xTool Studio` |
| `~/.local/share/wine-mocks/` | Mock source, mock executables, and Wine's original stubs (`powershell{32,64}.wine-stub.exe`) |
| `~/.local/share/applications/wine/Programs/xTool Studio.desktop` | Menu launcher |
| `~/Desktop/xTool Studio.desktop` | Desktop launcher |

## Reverting the mock

```sh
cp ~/.local/share/wine-mocks/powershell64.wine-stub.exe ~/.wine/drive_c/windows/system32/WindowsPowerShell/v1.0/powershell.exe
cp ~/.local/share/wine-mocks/powershell32.wine-stub.exe ~/.wine/drive_c/windows/syswow64/WindowsPowerShell/v1.0/powershell.exe
wine reg delete 'HKCU\Software\Wine\DllOverrides' /v powershell.exe /f
```

## License

[MIT](LICENSE)
