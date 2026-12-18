# Exercise the real completion system inside a pseudo-terminal, using a ZLE
# widget to read the edited buffer without executing any completed command.
emulate -L zsh
setopt errexit
zmodload zsh/zpty

zpty editor zsh -fi
trap 'zpty -d editor' EXIT
zpty -w editor "
  TMOUT=5
  fpath=(${(q)${1:h}} \"\${fpath[@]}\")
  autoload -Uz compinit
  compinit -D -u || exit 1
  bindkey -e
  show_buffer() { print -r -- :BUFFER:\$BUFFER:END:; }
  zle -N show_buffer
  bindkey '^X^A' show_buffer
  print -r -- :REA''DY:
"
zpty -r editor output '*:READY:*'

check_completion() {
  local input=$1 expected=$2 output
  zpty -w -n editor $'\C-u'"${input}"$'\t\C-x\C-a'
  zpty -r editor output '*:BUFFER:*:END:*'
  if [[ $output != *":BUFFER:$expected:END:"* ]]; then
    print -u2 -r -- "Expected ${(qq)expected} after completing ${(qq)input}; received ${(qq)output}"
    return 1
  fi
}

check_completion 'tm-exclusions --des' 'tm-exclusions --desktop-report '
check_completion 'tm-exclusions --lang f' 'tm-exclusions --lang fr '
check_completion 'tm-exclusions --lang=e' 'tm-exclusions --lang=en '
check_completion 'tm-exclusions --export-brewfile tar' 'tm-exclusions --export-brewfile target\ with\ spaces '
check_completion 'tm-exclusions --export-brewfile=tar' 'tm-exclusions --export-brewfile=target\ with\ spaces '
check_completion 'tm-exclusions --add pru' 'tm-exclusions --add prune '
check_completion 'tm-exclusions --add path tar' 'tm-exclusions --add path target\ with\ spaces '
check_completion 'tm-exclusions --add keep tar' 'tm-exclusions --add keep target\ with\ spaces '
check_completion 'tm-exclusions --add prune tar' 'tm-exclusions --add prune target\ with\ spaces '
check_completion 'tm-exclusions --add pattern tar' 'tm-exclusions --add pattern tar'
check_completion 'tm-exclusions --add path target\ with\ spaces tar' 'tm-exclusions --add path target\ with\ spaces tar'
print '  PASS zsh completes options, languages, rule types and quoted paths'
