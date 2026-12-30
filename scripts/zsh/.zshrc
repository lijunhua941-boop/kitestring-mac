ZDOTDIR=$VIBETERM_USER_ZDOTDIR
# /etc/zshrc ran with our ZDOTDIR: its default history file belongs in the user's.
[[ $HISTFILE == $_vibeterm_zdot/.zsh_history ]] && HISTFILE=$ZDOTDIR/.zsh_history
[[ -f $ZDOTDIR/.zshrc ]] && source "$ZDOTDIR/.zshrc"
ZDOTDIR=$_vibeterm_zdot

# Enter runs the phone's command rules on the typed line (vibe-host shell-check): copy damage
# and Chinese-input punctuation are tidied, a line that can never be meant (an unclosed quote) is
# held for editing; Enter again on the same held line runs it as it is. A tidy that adds shell
# operators (；→; ｜→|) shows the tidied line and waits for a second Enter. Continuation lines and an
# unavailable helper fall through to the ordinary Enter.
_vibeterm_check_bin=${_vibeterm_zdot:h}/bin/vibe-host
_vibeterm_held=
_vibeterm_accept_line() {
  emulate -L zsh
  local out code
  if [[ -z $PREBUFFER && $BUFFER == *[^[:space:]]* && $BUFFER != $_vibeterm_held && -x $_vibeterm_check_bin ]]; then
    # --full (helper 0.14.0): the helper words the whole notice in the session's language.
    out=$(print -rn -- "$BUFFER" | "$_vibeterm_check_bin" shell-check --full 2>/dev/null); code=$?
    if (( code == 3 )) && [[ $out == *$'\0'* ]]; then
      BUFFER=${out#*$'\0'}; CURSOR=$#BUFFER
      _vibeterm_notice=${out%%$'\0'*}   # printed once the line is accepted (preexec), never mid-line
    elif (( code == 5 )) && [[ $out == *$'\0'* ]]; then
      # Tidying added shell operators (full-width ；｜＞ typed with a Chinese input method): show the
      # tidied line, run nothing; Enter again on it runs it.
      BUFFER=${out#*$'\0'}; CURSOR=$#BUFFER
      _vibeterm_held=$BUFFER
      zle -M "${out%%$'\0'*}"
      return 0
    elif (( code == 4 )); then
      _vibeterm_held=$BUFFER
      zle -M "$out"
      return 0
    fi
  fi
  _vibeterm_held=
  if (( $+widgets[_vibeterm_previous_accept_line] )); then zle _vibeterm_previous_accept_line
  else zle .accept-line; fi
}
# The notice goes below the accepted line, before the command's output: printed from inside the
# line editor it would land in the middle of a wrapped line on a narrow screen.
_vibeterm_notice=
_vibeterm_preexec() { [[ -n $_vibeterm_notice ]] && print -r -- "$_vibeterm_notice" >&2; _vibeterm_notice= }
autoload -Uz add-zsh-hook && add-zsh-hook preexec _vibeterm_preexec
[[ ${widgets[accept-line]} == user:* ]] && zle -A accept-line _vibeterm_previous_accept_line
zle -N accept-line _vibeterm_accept_line
