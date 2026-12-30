ZDOTDIR=$VIBETERM_USER_ZDOTDIR
[[ -f $ZDOTDIR/.zlogin ]] && source "$ZDOTDIR/.zlogin"
# Startup is over: from here on the session's ZDOTDIR is the user's own, as in any other terminal.
[[ $ZDOTDIR == $HOME ]] && unset ZDOTDIR
unset VIBETERM_USER_ZDOTDIR _vibeterm_zdot
