#!/bin/zsh -l
# Login Item: starts the VibeTerm session service from Terminal so that
# managed agents inherit Terminal's Keychain and folder-access context.
# Nobody asked just now: a service the owner stopped stays stopped.
VIBETERM_AUTOMATIC_START=1 "$HOME/.local/bin/vibeterm" start
start_result=$?
if [[ $start_result != 0 ]]; then
  # In the language the helper and install.sh would pick (HostLanguage): the first of VIBETERM_LANG,
  # LC_ALL, LC_MESSAGES, LANG that is set; zh… Chinese, es… Spanish, anything else English.
  start_lang=en
  for value in "${VIBETERM_LANG:-}" "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
    [[ -z $value ]] && continue
    case $value in [Zz][Hh]*) start_lang=zh ;; [Ee][Ss]*) start_lang=es ;; *) start_lang=en ;; esac
    break
  done
  case $start_lang in
    zh) failed='会话服务未能启动。请在 Mac 终端运行 vibeterm doctor，按提示处理后再运行 vibeterm start。'
        press='按回车结束此启动窗口。' ;;
    es) failed='El servicio de sesiones no se pudo iniciar. Ejecuta vibeterm doctor en un terminal del Mac, sigue sus indicaciones y luego ejecuta vibeterm start.'
        press='Pulsa Intro para cerrar esta ventana de inicio.' ;;
    *)  failed='The session service could not start. Run vibeterm doctor in a terminal on the Mac, follow what it says, then run vibeterm start.'
        press='Press Return to close this startup window.' ;;
  esac
  print -u2 -- "$failed"
  # Even Terminal's "always close" preference must leave a failed login launch readable.
  if [[ -t 0 && -t 1 ]]; then
    print -- "$press"
    read -r
  fi
  exit $start_result
fi
# Close only our own, finished, single-tab window. Never quit Terminal or close another tab.
# Disown the cleanup so the .command exits first and Terminal does not ask to kill its shell.
if [[ $start_result == 0 && ${TERM_PROGRAM:-} == Apple_Terminal && -t 0 ]]; then
  start_tty=$(/usr/bin/tty)
  "${VIBETERM_OSASCRIPT:-/usr/bin/osascript}" - "$start_tty" </dev/null >/dev/null 2>&1 <<'APPLESCRIPT' &!
on run argv
  set targetTTY to item 1 of argv
  repeat 20 times
    delay 0.2
    tell application "/System/Applications/Utilities/Terminal.app"
      repeat with w in windows
        if (count of tabs of w) is 1 then
          set t to first tab of w
          if tty of t is targetTTY and not busy of t and (count of processes of t) is 0 then
            close w
            return
          end if
        end if
      end repeat
    end tell
  end repeat
end run
APPLESCRIPT
fi
exit $start_result
