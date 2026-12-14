#!/usr/bin/env zsh
set -euo pipefail
cc=${0:A:h:h}/ccswitch.sh
/bin/zsh -n "$cc"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/Test Home" ZDOTDIR="$tmp" USER=test
unset CLAUDE_CONFIG_DIR CODEX_HOME
mkdir -p "$HOME/.claude" "$tmp/bin" "$tmp/project dir"
cd "$tmp/project dir"
ln -s "$(command -v jq)" "$tmp/bin/jq"
ln -s "$(command -v zsh)" "$tmp/bin/zsh"
# No real CLI or Keychain commands on PATH, even if a mock is missing.
for app in awk cat chmod mkdir mktemp mv rm date ln; do
    ln -s "$(whence -p "$app")" "$tmp/bin/$app"
done
export PATH="$tmp/bin" CONTAINER=test PLATFORM=Linux
cat > "$tmp/bin/uname" <<'MOCK'
#!/usr/bin/env zsh
print "$PLATFORM"
MOCK
cat > "$tmp/bin/security" <<'MOCK'
#!/usr/bin/env zsh
set -eu
case "$1" in
    add-generic-password) print -rn -- "$8" > "$HOME/$4" ;;
    find-generic-password) cat "$HOME/$3" ;;
    delete-generic-password) rm "$HOME/$3" ;;
    *) exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/"{uname,security}

expect_failure() {
    local expected="$1" result=0
    shift
    "$cc" "$@" > "$tmp/out" 2>&1 || result=$?
    if (( result != expected )); then
        cat "$tmp/out"
        print -u2 "Expected $expected, got $result from $*"
        exit 1
    fi
}

config="$HOME/.claude.json"
credentials="$HOME/.claude/.credentials.json"
sequence="$HOME/.claude-switch-backup/sequence.json"
login() {
    print -r -- '{"theme":"dark","oauthAccount":{"emailAddress":"a@example.org","accountUuid":"same","organizationUuid":"'$1'"}}' > "$config"
    print -rn -- "fake-$1" > "$credentials"
}
login team
"$cc" --add-account
# Simulate the original format and add another organization under the same email.
jq 'del(.accounts["1"].alias,.accounts["1"].organizationUuid)' "$sequence" > old
mv old "$sequence"
# The old Zsh writer used echo, expanding JSON escapes into literal controls.
snapshot="$HOME/.claude-switch-backup/configs/.claude-config-1-a@example.org.json"
legacy=$(jq '.history = "line one\nline two\twith \"quotes\""' "$snapshot")
echo "$legacy" > "$snapshot"
cat "$snapshot" > original
"$cc" switch list > listing 2> errors
[[ ! -s errors && "$(<listing)" == *'(active)'* ]]
/usr/bin/cmp original "$snapshot"
# Unrecoverable JSON should produce a filename, never the snapshot contents.
print -r -- '{"history":"private-marker' > "$snapshot"
"$cc" --list > listing 2> errors
[[ "$(<listing)" == *'a@example.org'* && "$(<errors)" == *"$snapshot"* ]]
[[ "$(<errors)" != *private-marker* ]]
expect_failure 1 switch 1
[[ "$(<"$credentials")" == fake-team ]]
cat original > "$snapshot"
login enterprise
"$cc" --add-account corp
# Listing modern entries must not read their snapshots, even with a legacy
# entry sharing the email. Switching must still check the actual backup.
modern="$HOME/.claude-switch-backup/configs/.claude-config-2-a@example.org.json"
mv "$modern" saved-modern
print -r -- '{"truncated":' > "$modern"
"$cc" switch list > listing 2> errors
[[ ! -s errors && "$(<listing)" == *'org=enterprise (active)'* ]]
expect_failure 1 switch 1
mv saved-modern "$modern"
expect_failure 1 --switch-to ""
expect_failure 1 switch a@example.org
expect_failure 1 --remove-account a@example.org
expect_failure 1 --add-account 2
"$cc" --switch-to 1
[[ "$(<"$credentials")" == fake-team ]]
"$cc" --add-account team
expect_failure 1 --add-account corp
print -rn -- refreshed > "$credentials"
"$cc" --switch
[[ "$(<"$credentials")" == fake-enterprise ]]
[[ "$("$cc" switch list)" == *'org=enterprise (active)'* ]]
"$cc" switch team
[[ "$(<"$credentials")" == refreshed ]]
"$cc" switch
"$cc" --switch-to team
# A native login changed the active organization without updating sequence.json.
login enterprise
print -rn -- newer > "$credentials"
"$cc" switch 1
[[ "$(<"$credentials")" == refreshed ]]
"$cc" switch corp
[[ "$(<"$credentials")" == newer ]]
"$cc" --remove-account team <<< n
[[ "$("$cc" --list)" == *'[team]'* ]]
"$cc" --remove-account team <<< y
"$cc" --switch-to a@example.org
[[ "$("$cc" --list)" != *'[team]'* ]]
# Primary config fallback, mocked Keychain and preference preservation.
export PLATFORM=Darwin
config="$HOME/.claude/.claude.json"
credentials="$HOME/Claude Code-credentials"
login third
"$cc" --add-account third
login fourth
"$cc" --add-account fourth
jq '.theme="light"' "$config" > updated
mv updated "$config"
"$cc" switch third
[[ "$(<"$credentials")" == fake-third ]]
jq -e '.theme=="light" and .oauthAccount.organizationUuid=="third"' "$config" >/dev/null
rm "$HOME/Claude Code-Account-4-a@example.org"
expect_failure 1 switch fourth
[[ "$(<"$credentials")" == fake-third ]]
# Simulate a failed config replacement after Keychain activation.
mv "$tmp/bin/mv" "$tmp/bin/real-mv"
cat > "$tmp/bin/mv" <<'MOCK'
#!/usr/bin/env zsh
[[ "$2" != "$HOME/.claude/.claude.json" ]] || exit 1
exec real-mv "$@"
MOCK
chmod +x "$tmp/bin/mv"
login fifth
"$cc" --add-account fifth
expect_failure 1 switch third
[[ "$(<"$credentials")" == fake-fifth ]]
jq -e '.oauthAccount.organizationUuid=="fifth"' "$config" >/dev/null
print "Account tests passed"

root="$HOME/.ccswitch"
for bad in '' .. . ../outside /tmp 'a/b' 'two words' '-bad' '*' 'one..two'; do
    expect_failure 1 profile add claude "$bad"
    expect_failure 1 launch codex "$bad"
    expect_failure 1 profile remove claude "$bad"
done
expect_failure 1 profile add other x
expect_failure 1 launch other x
expect_failure 1 launch claude missing
for provider in claude codex; do
    "$cc" profile add "$provider" my-team
    "$cc" profile add "$provider" personal
    expect_failure 1 profile add "$provider" personal
    expect_failure 127 launch "$provider" my-team
    cat > "$tmp/bin/$provider" <<'MOCK'
#!/usr/bin/env zsh
set -eu
case "${0:t}" in
    claude) dir="$CLAUDE_CONFIG_DIR" ;;
    codex) dir="$CODEX_HOME" ;;
esac
print -r -- "$PWD" > "$dir/cwd"
printf '%s\0' "$@" > "$dir/args"
exit "${RESULT:-0}"
MOCK
    chmod +x "$tmp/bin/$provider"
done
[[ "$("$cc" profile list)" == *'claude my-team'*'codex personal'* ]]
ln -s "$HOME" "$root/claude/link"
expect_failure 1 launch claude link
expect_failure 1 profile remove claude link <<< y
check_launch() {
    local dir="$root/$1/$2"
    "$cc" launch "$@"
    shift 2
    printf '%s\0' "$@" > expected
    /usr/bin/cmp expected "$dir/args"
    [[ "$(<"$dir/cwd")" == "$PWD" ]]
}
check_launch claude my-team --resume 'id one' '' '*' 'a\b' '--help'
check_launch codex my-team exec 'Review this code'
check_launch codex personal resume --last
check_launch claude personal update
RESULT=37 expect_failure 37 launch codex my-team --help
[[ "$(<"$credentials")" == fake-fifth && "$(<"$HOME/.claude/.credentials.json")" == newer ]]
"$cc" profile remove claude personal <<< n
[[ -f "$root/claude/personal/args" ]]
"$cc" profile remove claude personal </dev/null
[[ -f "$root/claude/personal/args" ]]
"$cc" profile remove claude personal <<< y
[[ ! -d "$root/claude/personal" && -f "$root/codex/personal/args" ]]
print "Profile and launch tests passed"
