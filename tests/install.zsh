#!/usr/bin/env zsh
set -euo pipefail
unsetopt BG_NICE
installer=${0:A:h:h}/install.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/Test Home" ZDOTDIR="$tmp/Shell Config" CONTAINER=test
mkdir -p "$HOME" "$ZDOTDIR"
cd "$tmp"
rc="$ZDOTDIR/.zshrc"
bin="$HOME/.local/bin/ccswitch"

# A custom startup file is preserved byte for byte in a private backup.
print -rn -- 'export KEEP_ME=yes' > original
cp original "$rc"
"$installer" --no-zshrc > log
cmp original "$rc"
[[ -x "$bin" && ! -e "$HOME/.zshrc" ]]
"$installer" > log
backups=("$rc".before-ccswitch.*(N))
(( $#backups == 1 ))
cmp original "$backups[1]"
cp "$rc" first-install
print -r -- 'stale copy' > "$bin"
"$installer" > log
cmp first-install "$rc"
cmp "${installer:h}/ccswitch.sh" "$bin"
"$bin" profile add claude test-team > log

# Use the real line editor. Capture the completed buffer without running it.
cat >> "$rc" <<'ZSH'
PROMPT="> "
RPROMPT=
unsetopt prompt_cr prompt_sp
bindkey -e
zle-line-init() { zle -U $'ccswitch bind clau\ttest-\t\r' }
capture_line() {
    print -r -- "$KEEP_ME" "$(whence -p ccswitch)" "$BUFFER" > "$HOME/result"
    BUFFER=exit
    zle .accept-line
}
zle -N zle-line-init
zle -N accept-line capture_line
ZSH
zmodload zsh/zpty
zpty shell 'trap - EXIT; stty rows 24 cols 80; exec env -i HOME="$HOME" ZDOTDIR="$ZDOTDIR" TERM=xterm PATH=/usr/bin:/bin CONTAINER=test /bin/zsh -i'
for i in {1..100}; do
    [[ ! -s "$HOME/result" ]] || break
    sleep 0.05
done
zpty -d shell
[[ -s "$HOME/result" && "$(<"$HOME/result")" == "yes $bin ccswitch bind claude test-team"* ]] ||
    { print -ru2 -- 'Interactive Zsh completion failed'; exit 1; }

# Do not silently edit a linked startup file.
mv "$rc" linked
ln -s "$PWD/linked" "$rc"
if "$installer" > log 2>&1; then exit 1; fi
[[ -L "$rc" && "$(<log)" == *--no-zshrc* ]]
print 'Installation and interactive completion tests passed'
