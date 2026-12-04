# Sourced inside the recorded shell while the recording is hidden.
# DEMO_ROOT is the docs/demo directory (set by generate.sh).
export HOME=/Users/quentin
export PATH="${DEMO_ROOT:?}/sandbox-bin:/usr/bin:/bin"
export DEMO_STATE="${DEMO_ROOT}/state"
export USER=quentin LOGNAME=quentin LANG=en_US.UTF-8
# shellcheck disable=SC2016  # the prompt is assigned, not expanded here
export PS1='\[\e[1;34m\]\w\[\e[0m\] $ '
unset PROMPT_COMMAND
cd "$HOME/dev" || return
clear
