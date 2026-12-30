#!/bin/sh
set -eu
# A System Events request can wait forever for an automation consent nobody answers (SSH,
# unattended upgrade): give up after N seconds and carry on.
bounded_wait() {
  ( sleep "$2"; kill -TERM "$1" 2>/dev/null; sleep 1; kill -KILL "$1" 2>/dev/null ) >/dev/null 2>&1 &
  watchdog=$!
  wait "$1"; status=$?
  kill "$watchdog" 2>/dev/null
  return "$status"
}
# The language of what this script prints, chosen as the helper chooses it (HostLanguage): the
# first of VIBETERM_LANG, LC_ALL, LC_MESSAGES, LANG that is set (C or POSIX is English, as POSIX
# has it: LC_ALL=C wins over LANG); zh… Chinese, es… Spanish, anything else (or nothing) English.
# say <Chinese> <English> <Spanish>.
lang=en
for value in "${VIBETERM_LANG:-}" "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
  case "$value" in '') continue ;; esac
  case "$value" in [Zz][Hh]*) lang=zh ;; [Ee][Ss]*) lang=es ;; *) lang=en ;; esac
  break
done
say() { case "$lang" in zh) printf '%s\n' "$1" ;; es) printf '%s\n' "$3" ;; *) printf '%s\n' "$2" ;; esac; }

# The System Events login item of a command-line install (Kitestring for Mac removes its own
# SMAppService item itself).
remove_login_item() {
  osa=${VIBETERM_OSASCRIPT:-/usr/bin/osascript}
  if [ "$test_mode" -eq 1 ] && { [ -z "${VIBETERM_OSASCRIPT:-}" ] || [ "$osa" = /usr/bin/osascript ]; }; then
    : # Isolated tests never change real login items.
  elif ! { "$osa" - "$share/vibeterm-start.command" >/dev/null 2>&1 <<'APPLESCRIPT' &
on run argv
  set itemPath to item 1 of argv
  tell application "System Events"
    delete every login item whose path is itemPath
  end tell
end run
APPLESCRIPT
  bounded_wait $! "${VIBETERM_OSASCRIPT_TIMEOUT:-20}"; }; then
    say '提示：登录项移除未获确认（授权被拒绝、超时或系统忙）；请在 系统设置 › 通用 › 登录项 中手动移除 vibeterm-start.command。' \
        'Note: removing the login item was not confirmed (permission denied, timed out or the system was busy); remove vibeterm-start.command yourself in System Settings › General › Login Items.' \
        'Nota: no se confirmó la eliminación del ítem de inicio (permiso denegado, tiempo agotado o sistema ocupado); elimina vibeterm-start.command a mano en Ajustes del Sistema › General › Ítems de inicio.' >&2
  fi
}
usage() {
  say '用法：scripts/uninstall.sh [--prefix-home DIR] [--force-keep-sessions]' \
      'Usage: scripts/uninstall.sh [--prefix-home DIR] [--force-keep-sessions]' \
      'Uso: scripts/uninstall.sh [--prefix-home DIR] [--force-keep-sessions]' >&2
  exit 2
}
prefix_home=${HOME:?}
force=0
test_mode=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix-home) [ "$#" -ge 2 ] || usage; prefix_home=$2; test_mode=1; shift 2 ;;
    --force-keep-sessions) force=1; shift ;;
    *) usage ;;
  esac
done
case "$prefix_home" in /*) ;; *) say 'HOME 必须是绝对路径' 'HOME must be an absolute path' 'HOME debe ser una ruta absoluta' >&2; exit 2 ;; esac
export HOME=$prefix_home
share=$HOME/.local/share/vibeterm
bin=$share/bin/vibe-host
config=$share/tmux.conf
plist=$HOME/Library/LaunchAgents/dev.vibeterm.tmux-server.plist
marker=$share/.installed-by-vibeterm
link=$HOME/.local/bin/vibeterm
managed_install=0
refuse_file() {
  say "拒绝删除非 VibeTerm 文件：$1" "Not removed because it is not a VibeTerm file: $1" "No se eliminó porque no es un archivo de VibeTerm: $1" >&2
  exit 1
}
# Do not let missing search permission make a modern helper look absent
# or a redirected bin directory select an unrelated executable.
for directory in "$share" "$share/bin"; do
  if [ -L "$directory" ] || { [ -e "$directory" ] && { [ ! -d "$directory" ] || [ ! -r "$directory" ] || [ ! -x "$directory" ]; }; }; then
    say "无法核实助手目录，请检查路径和访问权限：$directory" \
        "Could not verify the helper directory. Check the path and permissions: $directory" \
        "No se pudo verificar la carpeta del asistente. Revisa la ruta y los permisos: $directory" >&2
    exit 1
  fi
done
if [ -f "$marker" ] && [ "$(cat "$marker")" = 'VibeTerm install v1' ]; then managed_install=1; fi
if [ -e "$bin" ] || [ -L "$bin" ]; then
  if [ ! -f "$marker" ] || [ "$(cat "$marker")" != 'VibeTerm install v1' ] || [ ! -f "$bin" ] || [ ! -x "$bin" ] || ! printf '%s' "$("$bin" version 2>/dev/null || true)" | /usr/bin/grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    refuse_file "$bin"
  fi
fi
if [ -e "$config" ] || [ -L "$config" ]; then
  if [ ! -f "$config" ] || ! /usr/bin/grep -Eq '^# VibeTerm managed tmux config v[123]$' "$config"; then
    refuse_file "$config"
  fi
fi
if [ -e "$plist" ] || [ -L "$plist" ]; then
  if [ ! -f "$plist" ] || [ "$(/usr/bin/plutil -extract Label raw -o - "$plist" 2>/dev/null || true)" != 'dev.vibeterm.tmux-server' ]; then
    say "拒绝删除非 VibeTerm LaunchAgent：$plist" "Not removed because it is not a VibeTerm LaunchAgent: $plist" \
        "No se eliminó porque no es un LaunchAgent de VibeTerm: $plist" >&2; exit 1
  fi
fi
if [ -e "$link" ] || [ -L "$link" ]; then
  if [ ! -L "$link" ] || [ "$(readlink "$link")" != "$bin" ]; then
    refuse_file "$link"
  fi
fi
can_stop_server=1
if [ -x "$bin" ]; then
  check_status=0
  "$bin" uninstall-check || check_status=$?
  if [ "$check_status" -ne 0 ]; then
    can_stop_server=0
    if [ "$force" -eq 0 ]; then
      if [ "$check_status" -eq 3 ]; then
        say '仍有运行中的受管会话（见上）；请先用 vibeterm close <编号> 关闭，或使用 --force-keep-sessions。' \
            'Managed sessions are still running (see above); close them first with vibeterm close <number>, or use --force-keep-sessions.' \
            'Aún hay sesiones gestionadas en marcha (ver arriba); ciérralas primero con vibeterm close <número> o usa --force-keep-sessions.' >&2
      else
        say '无法确认会话状态（见上面的错误）；可先运行 vibeterm doctor / vibeterm repair，或使用 --force-keep-sessions。' \
            'The state of the sessions could not be confirmed (see the error above); run vibeterm doctor / vibeterm repair first, or use --force-keep-sessions.' \
            'No se pudo confirmar el estado de las sesiones (ver el error de arriba); ejecuta primero vibeterm doctor / vibeterm repair o usa --force-keep-sessions.' >&2
      fi
      exit 1
    fi
  fi
fi
removed_all() {
  say '已卸载助手、配置和专用公钥；状态目录与备份保留以便恢复。' \
      'Removed the Mac helper, its settings and the phone keys; the state folder and backups were kept so they can be restored.' \
      'Se eliminaron el asistente del Mac, su configuración y las claves de los teléfonos; se conservaron la carpeta de estado y las copias de seguridad para poder restaurarlas.'
}
removed_partly() {
  say '已卸载助手和配置，但专用公钥清理未完成；状态目录与备份保留以便恢复。' \
      'Removed the Mac helper and its settings, but not all the phone keys could be removed; the state folder and backups were kept so they can be restored.' \
      'Se eliminaron el asistente del Mac y su configuración, pero no se pudieron eliminar todas las claves de los teléfonos; se conservaron la carpeta de estado y las copias de seguridad para poder restaurarlas.'
}
kept_running() {
  say '受管 tmux 进程没有被终止，会继续存在直到自行退出。' \
      'The managed tmux processes were not stopped; they keep running until they exit on their own.' \
      'Los procesos tmux gestionados no se detuvieron; seguirán en marcha hasta que terminen por sí solos.'
}
key_warning=$(say '警告：未能移除 VibeTerm 专用公钥；请之后手动检查 ~/.ssh/authorized_keys 中带 vibeterm: 标记的行。' \
  'Warning: the phone keys could not be removed; check the lines marked vibeterm: in ~/.ssh/authorized_keys.' \
  'Aviso: no se pudieron eliminar las claves de los teléfonos; revisa las líneas marcadas con vibeterm: en ~/.ssh/authorized_keys.')
# Helper 0.11.0+ removes everything itself (vibe-host uninstall, the code Kitestring for Mac runs):
# it rechecks the sessions under its state lock, stops the server, clears sizing, revokes the
# phones' keys and deletes its files, keeping the state directory. Older helpers: the steps below.
if [ -x "$bin" ] && "$bin" uninstall --probe >/dev/null 2>&1; then
  set --
  [ "$force" -eq 0 ] || set -- --force-keep-sessions
  [ "$test_mode" -eq 0 ] || set -- "$@" --prefix-home "$HOME"
  uninstall_status=0
  "$bin" uninstall "$@" || uninstall_status=$?
  case "$uninstall_status" in
    0) keys_removed=1 ;;
    5) keys_removed=0 ;;
    # 6 (helper 0.11.1+): some files could not be removed; the marker stays, run this again.
    *) exit 1 ;;
  esac
  [ "$managed_install" -eq 0 ] || remove_login_item
  if [ "$keys_removed" -eq 1 ]; then
    removed_all
  else
    removed_partly
  fi
  if [ "$force" -eq 1 ]; then
    kept_running
  fi
  [ "$keys_removed" -eq 1 ]
  exit
fi
# This path predates the bundled helper. A missing helper after an
# interruption does not make a newer install safe for legacy cleanup.
state=${VIBETERM_STATE_DIR:-$HOME/.local/state/vibeterm}
progress=$state/uninstall-in-progress
retry_keys=0
if [ -e "$progress" ] || [ -L "$progress" ]; then
  # The helper may already be gone after an exit 5. Keep the same lock
  # order as Installer, recheck everything under the locks, and restrict
  # this fallback to key cleanup. Never remove a replacement installation.
  [ -x /usr/bin/lockf ] || refuse_file "$progress"
  exec 7>>"$state/install.lock" 8>>"$state/pair.lock" 9>>"$state/keys.lock"
  /usr/bin/lockf -t 0 7 && /usr/bin/lockf -t 0 8 && /usr/bin/lockf -t 0 9 || exit 1
  [ ! -L "$progress" ] && [ -f "$progress" ] && printf 'uninstall-v1\n' | /usr/bin/cmp -s - "$progress" || refuse_file "$progress"
  for pending in "$marker" "$config" "$bin" "$link" "$plist" "$share/.login-item-installed" "$share/claude-hooks.json" "$share/vibeterm-start.command"; do
    if [ -e "$pending" ] || [ -L "$pending" ]; then refuse_file "$pending"; fi
  done
  retry_keys=1
fi
for pending in "$share/bin/tmux" "$share/bin"/tmux-* "$share/.login-item-app" "$share/.app-bundle.json" \
               "$share/.source.json" "$share/update.sh" "$share/source/.kitestring-update-clone" "$share/.install-in-progress"; do
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    say "卸载未完成。请从 Mac App 修复或卸载，仍有 $pending" \
        "Uninstall incomplete. Repair or uninstall in the Mac app. Remaining item: $pending" \
        "Desinstalación incompleta. Repara o desinstala desde la app del Mac. Queda $pending" >&2
    exit 1
  fi
done
[ ! -L "$share/zsh" ] || refuse_file "$share/zsh"
if [ "$force" -eq 0 ] && [ "$can_stop_server" -eq 1 ] && [ -x "$bin" ]; then
  # Recheck under the helper's state lock: a session may have been created since uninstall-check.
  "$bin" stop-server || {
    say '会话服务未能安全停止，卸载已取消；请检查上面的提示。' \
        'The session service could not be stopped safely, so the uninstall was canceled; check the messages above.' \
        'El servicio de sesiones no se pudo detener de forma segura y se canceló la desinstalación; revisa los mensajes de arriba.' >&2
    exit 1
  }
fi
if [ "$force" -eq 0 ] && [ -f "$plist" ] && [ "$test_mode" -eq 0 ] && /bin/launchctl print "gui/$(id -u)/dev.vibeterm.tmux-server" >/dev/null 2>&1; then
  /bin/launchctl bootout "gui/$(id -u)/dev.vibeterm.tmux-server" || {
    say '无法卸载旧 LaunchAgent' 'Could not unload the old LaunchAgent' 'No se pudo descargar el LaunchAgent antiguo' >&2; exit 1
  }
fi
# Fail before removing any helper/configuration/authorization/login item: retrying this same
# uninstall after the lock or tmux recovers must remain possible, with every session intact.
if [ -x "$bin" ]; then
  "$bin" size-reset || {
    say '卸载已取消：尺寸清理未完成，助手、配置与会话已保留；请稍后重新运行本卸载命令。' \
        'Uninstall canceled: the window size cleanup did not finish; the helper, its settings and the sessions were kept. Run this uninstall again later.' \
        'Desinstalación cancelada: la limpieza del tamaño de ventana no terminó; se conservaron el asistente, su configuración y las sesiones. Vuelve a ejecutar esta desinstalación más tarde.' >&2
    exit 1
  }
fi
# Our key lines, as the helper writes them: restrict… with the forced ssh-gate / pair-redeem command
# and the vibeterm:<label> marker, with or without more options (from="…") anywhere in the list.
# The path may be single-quoted (helper 0.10.12+, a HOME with spaces or `$`): …/vibe-host' ssh-gate.
keys_file=${VIBETERM_AUTHORIZED_KEYS:-$HOME/.ssh/authorized_keys}
opt='[a-z-]+(="[^"]*")?'
key_rx="^($opt,)*restrict(,$opt)*,command=\"[^\"]*/vibe-host'? (ssh-gate|pair-redeem)\"(,$opt)* ssh-ed25519 [A-Za-z0-9+/]+=* vibeterm:[A-Za-z0-9_-]+\$"
# Without a helper (deleted or never built) the script removes those lines itself: backup first,
# then an atomic replace; every other line stays byte for byte.
shell_deauthorize() {
  [ -e "$keys_file" ] || [ -L "$keys_file" ] || return 0
  [ -f "$keys_file" ] && [ ! -L "$keys_file" ] || return 1
  grep_status=0
  /usr/bin/grep -E "$key_rx" "$keys_file" > /dev/null || grep_status=$?
  [ "$grep_status" -ne 1 ] || return 0
  [ "$grep_status" -eq 0 ] || return 1
  mkdir -p "$share/backup" || return 1
  cp -p "$keys_file" "$share/backup/authorized_keys-$(date +%s)-$$" || return 1
  tmp_keys="$keys_file.vibeterm-tmp-$$"
  grep_status=0
  /usr/bin/grep -Ev "$key_rx" "$keys_file" > "$tmp_keys" || grep_status=$?
  if [ "$grep_status" -gt 1 ] || ! chmod 600 "$tmp_keys" || ! mv -f "$tmp_keys" "$keys_file"; then
    rm -f "$tmp_keys"; return 1
  fi
  grep_status=0
  /usr/bin/grep -E "$key_rx" "$keys_file" > /dev/null || grep_status=$?
  [ "$grep_status" -eq 1 ]
}
if [ "$retry_keys" -eq 1 ]; then
  case "$keys_file" in /*) ;; *) exit 1 ;; esac
  keys_dir=${keys_file%/*}
  if [ -e "$keys_dir" ] && [ ! -x "$keys_dir" ]; then echo "$key_warning" >&2; exit 1; fi
  rm -f "$state/pairing.json" || exit 1
  shell_deauthorize || { echo "$key_warning" >&2; exit 1; }
  rm -f "$progress" || exit 1
  removed_all
  exit 0
fi
keys_removed=1
if [ -x "$bin" ]; then
  "$bin" deauthorize --all || { keys_removed=0; echo "$key_warning" >&2; }
elif ! shell_deauthorize; then
  keys_removed=0; echo "$key_warning" >&2
fi
if [ "$managed_install" -eq 1 ]; then
  remove_login_item
  rm -f "$share/claude-hooks.json" "$share/vibeterm-start.command" "$share/.login-item-installed"
fi
[ ! -e "$plist" ] || rm "$plist"
[ ! -e "$config" ] || rm "$config"
# Running zsh sessions keep their Enter check only while the helper exists; it falls through without.
rm -f "$share/zsh/.zshenv" "$share/zsh/.zprofile" "$share/zsh/.zshrc" "$share/zsh/.zlogin"
[ ! -d "$share/zsh" ] || rmdir "$share/zsh" 2>/dev/null || true
[ ! -L "$link" ] || rm "$link"
[ ! -e "$bin" ] || rm "$bin"
[ ! -f "$marker" ] || rm "$marker"
if [ "$keys_removed" -eq 1 ]; then
  removed_all
else
  removed_partly
fi
if [ "$force" -eq 1 ]; then
  kept_running
fi

[ "$keys_removed" -eq 1 ]
