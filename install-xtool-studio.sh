#!/usr/bin/env bash
# Install xTool Studio under Wine for a desktop user (Fedora, run as root).
#
# Usage: install-xtool-studio.sh [-u USER] [-p WINEPREFIX] [INSTALLER.exe]
#   -u USER        target user (default: $SUDO_USER)
#   -p WINEPREFIX  Wine prefix (default: ~USER/.wine)
#   INSTALLER.exe  default: newest ~USER/Downloads/xTool-Studio-*.exe
#
# USER must be logged into a graphical session: its DISPLAY/WAYLAND/XDG variables
# are borrowed so Wine windows and the .desktop launchers work.
#
# Why the powershell mock: the electron-builder NSIS installer checks whether the
# app is running with
#   powershell.exe -C "if ((Get-CimInstance -ClassName Win32_Process | ? {...}).Count -gt 0) { exit 0 } else { exit 1 }"
# Wine's powershell.exe is a stub that always exits 0, so the installer believes
# the app is running, fails to stop it and aborts. The mock answers "not running".
#
# Safe to re-run (updates the prefix, rebuilds the mock, reinstalls the app).
# Refuses to run while xTool Studio is open.
set -euo pipefail

PACKAGES=(wine winetricks mingw64-gcc mingw32-gcc)
APP_NAME="xTool Studio"
PS_REL='WindowsPowerShell/v1.0/powershell.exe'

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
usage() { sed -n '3,7s/^# \{0,1\}//p' "$0"; }

opt_user="" opt_prefix=""
while getopts "u:p:h" opt; do
  case $opt in
    u) opt_user=$OPTARG ;;
    p) opt_prefix=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
(( $# <= 1 )) || { usage >&2; exit 2; }
installer=${1:-}

[[ $EUID -eq 0 ]] || die "must run as root"

target_user=${opt_user:-${SUDO_USER:-}}
[[ -n $target_user && $target_user != root ]] || die "target user unknown: pass -u USER"
id "$target_user" >/dev/null 2>&1 || die "no such user: $target_user"
user_home=$(getent passwd "$target_user" | cut -d: -f6)
prefix=${opt_prefix:-$user_home/.wine}

if [[ -z $installer ]]; then
  installer=$(ls -t "$user_home"/Downloads/xTool-Studio-*.exe 2>/dev/null | head -n1 || true)
  [[ -n $installer ]] || die "no installer given and none found in $user_home/Downloads"
fi
[[ -f $installer ]] || die "installer not found: $installer"
installer=$(realpath "$installer")

tmpdir=""
trap '[[ -z $tmpdir ]] || rm -rf "$tmpdir"' EXIT
if ! runuser -u "$target_user" -- test -r "$installer"; then
  tmpdir=$(mktemp -d)
  install -o "$target_user" -m 0644 "$installer" "$tmpdir/"
  chown "$target_user" "$tmpdir"
  installer=$tmpdir/$(basename "$installer")
fi

# ---------------------------------------------------------------- packages
# RPM scriptlets run in the SELinux domain rpm_script_t. Some shells (sandboxes,
# no_new_privs) may not enter it: every scriptlet then fails with status 127 and
# e.g. /usr/bin/wine (an alternatives symlink) is never created. Probe the
# transition; if blocked, run dnf as a transient systemd service instead.
dnf_cmd=(dnf)
if command -v selinuxenabled >/dev/null && selinuxenabled \
   && [[ $(getenforce) == Enforcing ]] \
   && ! runcon -t rpm_script_t -- /usr/bin/true 2>/dev/null; then
  command -v systemd-run >/dev/null || die "SELinux blocks rpm scriptlets here and systemd-run is unavailable"
  log "SELinux blocks rpm scriptlets from this shell; running dnf via systemd-run"
  dnf_cmd=(systemd-run --wait --pipe --quiet /usr/bin/dnf)
fi
# Piped: systemd-run --pipe fails ("Bad message") when stdout is a regular file.
run_dnf() { "${dnf_cmd[@]}" "$@" | cat; }

log "Installing packages: ${PACKAGES[*]}"
run_dnf install -y "${PACKAGES[@]}"
if [[ ! -e /usr/bin/wine ]]; then
  log "/usr/bin/wine missing (scriptlets of an earlier install failed); reinstalling wine-core"
  run_dnf reinstall -y wine-core
fi
command -v wine >/dev/null || die "wine is still unavailable after installing packages"

# ---------------------------------------------------------- user session env
session_env_of() {
  local pid env
  for pid in $(pgrep -u "$target_user" | sort -rn); do
    env=$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ") || continue
    grep -q '^XDG_CURRENT_DESKTOP=' <<<"$env" || continue
    grep -qE '^(DISPLAY|WAYLAND_DISPLAY)=' <<<"$env" || continue
    grep -E '^(DISPLAY|WAYLAND_DISPLAY|XAUTHORITY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|XDG_CURRENT_DESKTOP|XDG_SESSION_DESKTOP|XDG_SESSION_TYPE|XDG_DATA_DIRS|XDG_CONFIG_DIRS|XDG_MENU_PREFIX|LANG)=' <<<"$env"
    return 0
  done
  return 1
}
mapfile -t session_env < <(session_env_of || true)
(( ${#session_env[@]} )) || die "$target_user has no graphical session; log in on the desktop first"

as_user() {
  (cd "$user_home" && runuser -u "$target_user" -- env -i \
    HOME="$user_home" USER="$target_user" LOGNAME="$target_user" \
    PATH=/usr/local/bin:/usr/bin:/bin "${session_env[@]}" \
    WINEPREFIX="$prefix" WINEDEBUG="${WINEDEBUG:--all}" "$@")
}
# Wait for the prefix's wineserver to go idle, without hanging on a running program.
wait_wine() {
  as_user timeout 120 wineserver -w \
    || die "Wine programs in $prefix still running after 120s (see: pgrep -u $target_user -af '\\.exe')"
}

# The mock tells the installer the app is not running, so it would overwrite a live install.
if pgrep -u "$target_user" -f "$APP_NAME\\.exe" >/dev/null; then
  die "$APP_NAME is running for $target_user; close it and re-run"
fi

# -------------------------------------------------------------- wine prefix
if [[ -e $prefix ]]; then
  [[ $(stat -c %U "$prefix") == "$target_user" ]] || die "$prefix is not owned by $target_user"
  log "Updating Wine prefix $prefix"
else
  log "Creating Wine prefix $prefix"
fi
as_user wineboot -u
wait_wine

# ------------------------------------------------------- powershell.exe mock
mock_dir=$user_home/.local/share/wine-mocks
log "Building powershell.exe mock in $mock_dir"
as_user mkdir -p "$mock_dir"
as_user tee "$mock_dir/powershell-mock.c" >/dev/null <<'EOF'
/*
 * Minimal powershell.exe replacement for Wine (Wine ships a stub that always exits 0).
 *
 * electron-builder NSIS installers (xTool Studio) run:
 *   1. "if (Get-Command Get-CimInstance ...) { exit 0 } else { exit 1 }"         -> want 0
 *   2. "if ((Get-ExecutionPolicy -Scope Process) -eq 'Restricted') { exit 1 } ..." -> want 0
 *   3. "if ((Get-CimInstance -ClassName Win32_Process | ? {...}).Count -gt 0) { exit 0 } else { exit 1 }"
 *      -> want 1 ("app not running"); the stock stub returns 0 and the installer aborts.
 *   4. "Get-CimInstance ... | % { Stop-Process ... }"                              -> no-op, 0
 *
 * Rule: a Win32_Process query that signals "found" via "exit 0" returns 1; everything else returns 0.
 */
#include <windows.h>
#include <wchar.h>

int wmain(void)
{
    const wchar_t *cmd = GetCommandLineW();
    if (wcsstr(cmd, L"Win32_Process") && wcsstr(cmd, L"exit 0"))
        return 1;
    return 0;
}
EOF
as_user x86_64-w64-mingw32-gcc -O2 -s -municode -o "$mock_dir/powershell64.exe" "$mock_dir/powershell-mock.c"
as_user i686-w64-mingw32-gcc -O2 -s -municode -o "$mock_dir/powershell32.exe" "$mock_dir/powershell-mock.c"

ps_paths=()
for spec in 64:system32 32:syswow64; do
  bits=${spec%%:*} sysdir=$prefix/drive_c/windows/${spec#*:}
  [[ -d $sysdir ]] || { [[ $bits == 32 ]] && continue; die "missing $sysdir"; }
  dest=$sysdir/$PS_REL
  # Keep Wine's stub for reverting (wineboot -u leaves a non-placeholder file alone).
  if [[ -f $dest ]] && ! cmp -s "$dest" "$mock_dir/powershell$bits.exe"; then
    as_user cp "$dest" "$mock_dir/powershell$bits.wine-stub.exe"
  fi
  as_user mkdir -p "$(dirname "$dest")"
  as_user cp "$mock_dir/powershell$bits.exe" "$dest"
  ps_paths+=("C:\\windows\\${spec#*:}\\${PS_REL//\//\\}")
done
# Without "native", Wine keeps loading its builtin stub instead of the file on disk.
as_user wine reg add 'HKCU\Software\Wine\DllOverrides' /v powershell.exe /d native /f >/dev/null

running_check="if ((Get-CimInstance -ClassName Win32_Process | ? {\$_.Path}).Count -gt 0) { exit 0 } else { exit 1 }"
policy_check="if ((Get-ExecutionPolicy -Scope Process) -eq 'Restricted') { exit 1 } else { exit 0 }"
for ps in "${ps_paths[@]}"; do
  rc=0; as_user wine "$ps" -C "$running_check" || rc=$?
  [[ $rc -eq 1 ]] || die "mock $ps: running check returned $rc, expected 1"
  rc=0; as_user wine "$ps" -C "$policy_check" || rc=$?
  [[ $rc -eq 0 ]] || die "mock $ps: policy check returned $rc, expected 0"
done
log "Mock verified: ${ps_paths[*]}"

# ------------------------------------------------------------ xTool Studio
log "Running $(basename "$installer") silently"
rc=0; as_user wine "$installer" /S || rc=$?
wait_wine
[[ $rc -eq 0 ]] || die "installer exited with status $rc"
app_dir=$prefix/drive_c/users/$target_user/AppData/Local/Programs/$APP_NAME
[[ -f $app_dir/$APP_NAME.exe ]] || die "installer succeeded but $app_dir/$APP_NAME.exe is missing"

# The installer calls winemenubuilder itself; repeat it so launchers exist even if
# that run lacked the desktop environment variables.
log "Creating desktop launchers"
for rel in "AppData/Roaming/Microsoft/Windows/Start Menu/Programs/$APP_NAME.lnk" "Desktop/$APP_NAME.lnk"; do
  [[ -f $prefix/drive_c/users/$target_user/$rel ]] || continue
  as_user wine winemenubuilder -w "C:\\users\\$target_user\\${rel//\//\\}"
done
as_user wine winemenubuilder -a -r
wait_wine

log "Done: $app_dir"
log "Launch from the application menu, or as $target_user:"
printf '    WINEPREFIX=%q wine %q\n' "$prefix" "C:\\users\\$target_user\\AppData\\Local\\Programs\\$APP_NAME\\$APP_NAME.exe"
