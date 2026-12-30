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

usage() {
  say '用法：scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]' \
      'Usage: scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]' \
      'Uso: scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]' >&2
  exit 2
}
prefix_home=${HOME:?}
test_mode=0
login_item=1
with_tmux=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix-home) [ "$#" -ge 2 ] || usage; prefix_home=$2; test_mode=1; shift 2 ;;
    --no-login-item) login_item=0; shift ;;
    --with-tmux) [ "$#" -ge 2 ] || usage; with_tmux=$2; shift 2 ;;
    *) usage ;;
  esac
done
case "$prefix_home" in /*) ;; *) say 'HOME 必须是绝对路径' 'HOME must be an absolute path' 'HOME debe ser una ruta absoluta' >&2; exit 2 ;; esac
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export HOME=$prefix_home
export CLANG_MODULE_CACHE_PATH=${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/vibeterm-clang-cache}
# The toolchain's own SDK (xcrun) unless that lookup fails; then the newest Command Line Tools SDK.
if [ -z "${SDKROOT:-}" ] && ! xcrun --show-sdk-path >/dev/null 2>&1; then
  sdk=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX[0-9]*.sdk 2>/dev/null | sort -V | tail -1)
  if [ -n "$sdk" ]; then export SDKROOT=$sdk; fi
fi
cd "$repo"
swift build -c release --package-path mac --disable-sandbox --scratch-path mac/.build --product vibe-host

share=$HOME/.local/share/vibeterm
bin=$share/bin/vibe-host
marker=$share/.installed-by-vibeterm
link=$HOME/.local/bin/vibeterm
upgrading=0
if [ -f "$marker" ] && [ -x "$bin" ]; then upgrading=1; fi
# The files themselves are written by the helper (vibe-host install, 0.11.0+: the same code the
# Kitestring for Mac App runs, no python3). It checks every existing file is ours before writing
# anything. The repository's files are staged the way the App bundle carries them.
stage=$(mktemp -d "${TMPDIR:-/tmp}/vibeterm-install.XXXXXX")
cleanup_stage() { rm -f "$stage/vibe-host" "$stage/tmux" "$stage/vibeterm-start.command" "$stage"/zsh/.z*; rmdir "$stage/zsh" "$stage" 2>/dev/null || true; }
trap cleanup_stage EXIT
cp "$repo/mac/.build/release/vibe-host" "$stage/vibe-host"
cp "$repo/scripts/vibeterm-start.command" "$stage/vibeterm-start.command"
mkdir "$stage/zsh"
for f in .zshenv .zprofile .zshrc .zlogin; do cp "$repo/scripts/zsh/$f" "$stage/zsh/$f"; done
if [ -n "$with_tmux" ]; then cp "$with_tmux" "$stage/tmux"; chmod 755 "$stage/tmux"; fi
if [ "$test_mode" -eq 1 ]; then
  "$stage/vibe-host" install --from-dir "$stage" --prefix-home "$HOME"
else
  "$stage/vibe-host" install --from-dir "$stage"
fi
# 0.16.9 (build 82): what the phone's 「在 Mac 上更新」 needs — this updater beside the helper and
# where the install came from (scripts/update.sh reads it; uninstall removes both).
if [ -f "$repo/scripts/update.sh" ]; then
  cp "$repo/scripts/update.sh" "$share/update.sh.tmp" && chmod 755 "$share/update.sh.tmp" && mv -f "$share/update.sh.tmp" "$share/update.sh"
fi
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
json_repo=$(json_escape "$repo")
# The remote too: a source folder that goes away later (a temporary checkout) still names where to fetch.
origin=$(git -C "$repo" remote get-url origin 2>/dev/null || true)
# Never persist a credential-bearing URL.
case "$origin" in
  https://*@*|*'?'*|*'#'*|http://*) origin= ;;
  https://*|git@*:*|/*) ;;
  *) origin= ;;
esac
json_origin=$(json_escape "$origin")
if [ "$login_item" -eq 1 ]; then json_login=true; else json_login=false; fi
printf '{"repo":"%s","origin":"%s","login_item":%s}\n' "$json_repo" "$json_origin" "$json_login" > "$share/.source.json.tmp" && mv -f "$share/.source.json.tmp" "$share/.source.json"
# System Events login item (command-line install only; Kitestring for Mac uses SMAppService).
if [ "$login_item" -eq 1 ]; then
  # --prefix-home must never reach the real System Events, even when a test forgets a stub.
  osa=${VIBETERM_OSASCRIPT:-/usr/bin/osascript}
  if [ "$test_mode" -eq 1 ] && { [ -z "${VIBETERM_OSASCRIPT:-}" ] || [ "$osa" = /usr/bin/osascript ]; }; then
    say '测试安装：跳过系统登录项。' 'Test install: the login item is skipped.' 'Instalación de prueba: se omite el ítem de inicio.'
  else
    say '正在设置登录项；如有授权弹窗，请在 Mac 上处理。超时会继续安装。' \
        'Setting up the login item; if a permission prompt appears, answer it on the Mac. The install carries on after a timeout.' \
        'Configurando el ítem de inicio; si aparece una solicitud de permiso, respóndela en el Mac. Si se agota el tiempo, la instalación continúa.'
    if { "$osa" - "$share/vibeterm-start.command" >/dev/null 2>&1 <<'APPLESCRIPT' &
on run argv
  set itemPath to item 1 of argv
  tell application "System Events"
    -- An older copy of the same start script (e.g. added by hand from the repository) would open
    -- a second Terminal window at login: the managed copy replaces it.
    delete (every login item whose path ends with "/vibeterm-start.command" and path is not itemPath)
    if not (exists login item whose path is itemPath) then
      make login item at end with properties {path:itemPath, hidden:true}
    else
      set hidden of every login item whose path is itemPath to true
    end if
  end tell
end run
APPLESCRIPT
    bounded_wait $! "${VIBETERM_OSASCRIPT_TIMEOUT:-20}"; }; then
      printf '%s\n' "$share/vibeterm-start.command" > "$share/.login-item-installed"
      say '已设置登录后自动启动会话服务（若有旧的 vibeterm-start.command 登录项，已换成这一份）。' \
          'The session service now starts at login (an older vibeterm-start.command login item, if there was one, was replaced with this one).' \
          'El servicio de sesiones ahora se inicia al iniciar sesión (si había un ítem de inicio vibeterm-start.command antiguo, se sustituyó por este).'
    else
      say "提示：登录项设置未获确认（授权被拒绝、超时或系统忙）；可在 系统设置 › 通用 › 登录项 中添加 $share/vibeterm-start.command。现在可在 Mac 本机终端运行 $link start。" \
          "Note: the login item was not confirmed (permission denied, timed out or the system was busy); you can add $share/vibeterm-start.command in System Settings › General › Login Items. For now, run $link start in a terminal on this Mac." \
          "Nota: no se confirmó el ítem de inicio (permiso denegado, tiempo agotado o sistema ocupado); puedes añadir $share/vibeterm-start.command en Ajustes del Sistema › General › Ítems de inicio. Por ahora, ejecuta $link start en un terminal de este Mac." >&2
    fi
  fi
else
  say '已跳过登录项设置（--no-login-item）；已有登录项保留。登录 Mac 后可在本机终端运行 vibeterm start。' \
      'Skipped the login item (--no-login-item); an existing login item is kept. After you log in to the Mac, run vibeterm start in a terminal on this Mac.' \
      'Se omitió el ítem de inicio (--no-login-item); se conserva el que ya hubiera. Cuando inicies sesión en el Mac, ejecuta vibeterm start en un terminal de este Mac.'
fi
paired=0
# Our key lines: restrict,pty with the forced gate, optionally with more options such as from="…".
# The gate's path may be single-quoted (helper 0.10.12+, a HOME with spaces or `$`): …/vibe-host' ssh-gate.
opt='[a-z-]+(="[^"]*")?'
gate_rx="^($opt,)*restrict,pty(,$opt)*,command=\"[^\"]*/vibe-host'? ssh-gate\"(,$opt)* ssh-ed25519 [A-Za-z0-9+/]+=* vibeterm:[A-Za-z0-9_-]+\$"
if /usr/bin/grep -Eq "$gate_rx" "$HOME/.ssh/authorized_keys" 2>/dev/null; then
  paired=1
fi
case ":$PATH:" in
  *":$HOME/.local/bin:"*) run_hint="vibeterm" ;;
  *)
    run_hint="$link"
    say "提示：$HOME/.local/bin 不在 PATH 中。想直接输入 vibeterm，请运行：" \
        "Note: $HOME/.local/bin is not in PATH. To type just vibeterm, run:" \
        "Nota: $HOME/.local/bin no está en el PATH. Para escribir solo vibeterm, ejecuta:"
    echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zprofile && source ~/.zprofile"
    ;;
esac
if [ "$paired" -eq 1 ]; then
  say "现有手机配对已保留。回到手机即可使用；若提示会话服务未运行，请在 Mac 本机终端运行 $run_hint start。" \
      "The existing phone pairing was kept. Go back to the phone to use it; if it says the session service is not running, run $run_hint start in a terminal on this Mac." \
      "Se conservó la vinculación del teléfono. Vuelve al teléfono para usarlo; si indica que el servicio de sesiones no está en marcha, ejecuta $run_hint start en un terminal de este Mac."
elif [ "$upgrading" -eq 0 ] && [ "$test_mode" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
  say "接下来配对 iPhone：" "Next, pair your iPhone:" "Ahora vincula tu iPhone:"
  cleanup_stage; trap - EXIT
  exec "$link" pair
else
  say "下一步：运行 $run_hint pair，用 iPhone 扫码配对（它会检查 Tailscale 与远程登录，并启动会话服务）。" \
      "Next: run $run_hint pair and scan the code with your iPhone to pair it (it checks Tailscale and Remote Login and starts the session service)." \
      "Siguiente paso: ejecuta $run_hint pair y escanea el código con tu iPhone para vincularlo (comprueba Tailscale y la Sesión remota e inicia el servicio de sesiones)."
fi
