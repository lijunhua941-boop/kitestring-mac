# Kitestring shell sessions start zsh with ZDOTDIR here: each file runs the user's own file of the
# same name (from their ZDOTDIR, or HOME), then comes back here for the next one. .zshrc adds the
# Enter check; .zlogin hands ZDOTDIR back to the user. Never edits the user's files.
_vibeterm_zdot=$ZDOTDIR
ZDOTDIR=${VIBETERM_USER_ZDOTDIR:-$HOME}
[[ -f $ZDOTDIR/.zshenv ]] && source "$ZDOTDIR/.zshenv"
VIBETERM_USER_ZDOTDIR=$ZDOTDIR   # .zshenv may itself move ZDOTDIR
ZDOTDIR=$_vibeterm_zdot
