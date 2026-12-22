#!/usr/bin/env zsh
set -euo pipefail
unsetopt BG_NICE
cc=${0:A:h:h}/ccswitch.sh
/bin/zsh -n "$cc"
/bin/zsh "${cc:h}/tests/install.zsh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/Test Home" ZDOTDIR="$tmp" USER=test
unset CLAUDE_CONFIG_DIR CODEX_HOME ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
unset OPENAI_API_KEY CODEX_API_KEY OPENAI_BASE_URL ANTHROPIC_BASE_URL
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
    add-generic-password)
        if [[ "$4" == Claude\ Code-credentials && "${FAIL_RESTORE:-}" == "$8" ]]; then
            exit 36
        fi
        print -rn -- "$8" > "$HOME/$4"
        if [[ "$4" == Claude\ Code-credentials && "${EDIT_DURING_WRITE:-}" == "$8" ]]; then
            print -r -- '{"external":true,"oauthAccount":{"emailAddress":"a@example.org","accountUuid":"same","organizationUuid":"fifth"}}' > "$HOME/.claude/.claude.json"
        fi
        if [[ "$4" == Claude\ Code-credentials && -n "${PAUSE_AFTER_WRITE:-}" ]]; then
            : > "$HOME/paused"
            for i in {1..250}; do
                [[ -e "$HOME/resume" ]] && break
                /bin/sleep 0.02
            done
        fi ;;
    find-generic-password)
        [[ "${DENY_READ:-}" != "$3" ]] || exit 36
        [[ -f "$HOME/$3" ]] || exit 44
        cat "$HOME/$3" ;;
    delete-generic-password)
        [[ -z "${DENY_DELETE:-}" ]] || exit 36
        [[ -f "$HOME/$3" ]] || exit 44
        rm "$HOME/$3" ;;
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
mv "$tmp/bin/mv" "$tmp/bin/real-mv"
cat > "$tmp/bin/mv" <<'MOCK'
#!/usr/bin/env zsh
[[ "$2" != "${FAIL_DEST:-}" ]] || exit 1
if [[ "$2" == "${FAIL_COMMIT:-}" ]] && jq -e 'has("pendingAccount") | not' "$1" >/dev/null; then
    exit 1
fi
exec real-mv "$@"
MOCK
chmod +x "$tmp/bin/mv"
# Failed index writes must not destroy an account or leave untracked secrets.
FAIL_DEST="$sequence" expect_failure 1 --remove-account 1 <<< y
[[ -f "$snapshot" && -s "${sequence:h}/credentials/.claude-credentials-1-a@example.org.json" ]]
login scratch
FAIL_DEST="$sequence" expect_failure 1 --add-account scratch
[[ ! -e "${sequence:h}/credentials/.claude-credentials-3-a@example.org.json" ]]
FAIL_COMMIT="$sequence" expect_failure 1 --add-account scratch
jq -e '.pendingAccount == "3"' "$sequence" >/dev/null
expect_failure 1 doctor
expect_failure 1 switch 1
scratch_file="${sequence:h}/credentials/.claude-credentials-3-a@example.org.json"
mv "$scratch_file" saved-secret
: > "$scratch_file"
expect_failure 1 --recover
print -rn -- '{"broken":"private-marker' > "$scratch_file"
expect_failure 1 --recover
[[ "$(<"$tmp/out")" != *private-marker* ]]
mv saved-secret "$scratch_file"
"$cc" --recover
jq -e '.pendingAccount == null and .accounts["3"].alias=="scratch"' "$sequence" >/dev/null
FAIL_COMMIT="$sequence" expect_failure 1 --remove-account scratch <<< y
expect_failure 1 switch 1
"$cc" --recover
jq -e '.pendingAccount == null and .accounts["3"] == null' "$sequence" >/dev/null
[[ "$(<"$credentials")" == fake-scratch ]]
FAIL_DEST="${sequence:h}/credentials/.claude-credentials-3-a@example.org.json" expect_failure 1 --add-account scratch
"$cc" --recover
[[ ! -e "${sequence:h}/configs/.claude-config-3-a@example.org.json" ]]
login enterprise
# Failed replacement must leave the existing Linux credential intact.
FAIL_DEST="$credentials" expect_failure 1 switch 1
[[ "$(<"$credentials")" == fake-enterprise && ! -e "${sequence:h}/pending-switch.json" ]]
jq -e '.oauthAccount.organizationUuid=="enterprise"' "$config" >/dev/null
# A competing writer must fail before reading or updating shared state.
zmodload zsh/system
lock="${sequence:h}/.lock"
: >> "$lock"
zsystem flock -t 0 -f held "$lock"
expect_failure 1 switch 1
expect_failure 1 --add-account conflict
expect_failure 1 --remove-account 1 <<< y
zsystem flock -u "$held"
[[ "$(<"$credentials")" == fake-enterprise ]]
jq -e 'keys == ["oauthAccount"]' "$modern" >/dev/null
# A directory or symlink must not redirect reads, renames or chmod.
mv "$credentials" original-live
ln -s "$PWD/original-live" "$credentials"
expect_failure 1 switch 1
rm "$credentials"
mv original-live "$credentials"
mv "${sequence:h}/credentials" original-store
ln -s "$PWD/original-store" "${sequence:h}/credentials"
expect_failure 1 --add-account conflict
rm "${sequence:h}/credentials"
mv original-store "${sequence:h}/credentials"
mv "$sequence" original-index
print -r -- '{"accounts":{},"sequence":[1]}' > "$sequence"
expect_failure 1 --add-account conflict
mv original-index "$sequence"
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
# A failed read must never overwrite a refreshed live credential.
print -rn -- refreshed-third > "$credentials"
DENY_READ=Claude\ Code-credentials expect_failure 1 switch fourth
[[ "$(<"$credentials")" == refreshed-third ]]
DENY_READ=Claude\ Code-credentials expect_failure 1 switch third
DENY_READ=Claude\ Code-Account-3-a@example.org expect_failure 1 switch fourth
[[ "$(<"$credentials")" == refreshed-third ]]
DENY_DELETE=1 expect_failure 1 --remove-account fourth <<< y
[[ "$("$cc" --list)" == *'[fourth]'* ]]
rm "$HOME/Claude Code-Account-4-a@example.org"
expect_failure 1 switch fourth
[[ "$(<"$credentials")" == refreshed-third ]]
# Simulate a failed config replacement after Keychain activation.
login fifth
"$cc" --add-account fifth
FAIL_DEST="$config" expect_failure 1 switch third
[[ "$(<"$credentials")" == fake-fifth ]]
FAIL_DEST="$sequence" expect_failure 1 switch third
[[ "$(<"$credentials")" == fake-fifth ]]
jq -e '.oauthAccount.organizationUuid=="fifth"' "$config" >/dev/null
marker="${sequence:h}/pending-switch.json"
[[ ! -e "$marker" ]]
# Both the config replacement and credential rollback fail.
FAIL_DEST="$config" FAIL_RESTORE=fake-fifth expect_failure 1 switch third
[[ -f "$marker" && "$(<"$marker")" != *fake-* && "$(<"$credentials")" == refreshed-third ]]
expect_failure 1 --add-account wrong
expect_failure 1 switch fifth
print -rn -- unrelated > "$credentials"
expect_failure 1 --recover
[[ "$(<"$credentials")" == unrelated && -f "$marker" ]]
print -rn -- refreshed-third > "$credentials"
"$cc" --recover
[[ ! -e "$marker" && "$(<"$credentials")" == refreshed-third ]]
jq -e '.oauthAccount.organizationUuid=="third"' "$config" >/dev/null
jq -e '.activeAccountNumber==3' "$sequence" >/dev/null
"$cc" switch fifth
[[ "$(<"$credentials")" == fake-fifth ]]
# A native settings edit during activation must survive rollback and recovery.
EDIT_DURING_WRITE=refreshed-third expect_failure 1 switch third
[[ -f "$marker" && "$(<"$credentials")" == fake-fifth ]]
"$cc" --recover
jq -e '.external and .oauthAccount.organizationUuid=="fifth"' "$config" >/dev/null
# Recovery must refuse ambiguous credentials without modifying the login.
print -r -- '{"from":"3","to":"5"}' > "$marker"
print -rn -- fake-fifth > "$HOME/Claude Code-Account-3-a@example.org"
expect_failure 1 --recover
[[ -f "$marker" && "$(<"$credentials")" == fake-fifth ]]
print -rn -- refreshed-third > "$HOME/Claude Code-Account-3-a@example.org"
"$cc" --recover
# Interrupt only the test process, after the mock Keychain update and
# before config replacement. The kernel must release the writer lock.
PAUSE_AFTER_WRITE=1 "$cc" switch third > interrupted 2>&1 &
writer=$!
for i in {1..250}; do
    [[ -e "$HOME/paused" ]] && break
    /bin/sleep 0.02
done
[[ -e "$HOME/paused" && -f "$marker" ]]
kill -KILL "$writer"
: > "$HOME/resume"
wait "$writer" 2>/dev/null || true
"$cc" switch list > listing 2> errors
[[ "$(<listing)" != *'(active)'* && "$(<errors)" == *--recover* ]]
"$cc" --recover
jq -e '.oauthAccount.organizationUuid=="third"' "$config" >/dev/null
"$cc" switch fifth
[[ "$(<"$credentials")" == fake-fifth ]]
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
expect_failure 1 bind claude fifth
[[ "$(<"$tmp/out")" == *'ccswitch profile add claude'* ]]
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
if [[ "$*" == "auth status" && "${0:t}" == claude ]]; then
    [[ "$dir" == "$HOME/.ccswitch/claude/"* ]] || exit 23
    [[ -z "${WRONG_CONFIG:-}" ]] || dir="$HOME/.claude"
    if [[ -n "${INVALID_STATUS:-}" ]]; then
        print -r -- '{"loggedIn":false}'
    else
        jq -n --arg dir "$dir" '{configDirectory:$dir,loggedIn:true,orgName:"Example",token:"private-marker"}'
    fi
    exit "${MOCK_STATUS:-0}"
elif [[ "$*" == "login status" && "${0:t}" == codex ]]; then
    [[ "$dir" == "$HOME/.ccswitch/codex/"* ]] || exit 23
    print -u2 -- "private-marker"
    exit "${MOCK_STATUS:-0}"
fi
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
ANTHROPIC_API_KEY=private-marker "$cc" launch claude personal --help 2> warnings
[[ "$(<warnings)" == *ANTHROPIC_API_KEY* && "$(<warnings)" != *private-marker* ]]
OPENAI_API_KEY=private-marker "$cc" launch codex personal --help 2> warnings
[[ "$(<warnings)" == *OPENAI_API_KEY* && "$(<warnings)" != *private-marker* ]]
RESULT=37 expect_failure 37 launch codex my-team --help
[[ "$(<"$credentials")" == fake-fifth && "$(<"$HOME/.claude/.credentials.json")" == newer ]]
# Defaults and aliases use the same directory as an explicit launch.
[[ "$("$cc" --version)" == "ccswitch "* ]]
expect_failure 1 launch claude </dev/null
expect_failure 1 launch claude --pick <<< 1
expect_failure 1 launch claude --default
"$cc" profile alias claude my-team corp
"$cc" profile alias codex personal corp
"$cc" profile default claude corp
"$cc" profile default codex corp
[[ "$("$cc" profile default claude)" == my-team ]]
[[ "$("$cc" profile list)" == *'claude my-team (default) [corp]'* ]]
expect_failure 1 profile alias claude personal corp
expect_failure 1 profile alias claude personal my-team
expect_failure 1 profile alias claude corp nested
expect_failure 1 profile add claude corp
expect_failure 1 profile remove claude corp <<< y
expect_failure 1 profile default claude ../else
expect_failure 1 profile unalias claude '.default'
"$cc" launch claude corp --default --pick '' 'two words'
printf '%s\0' --default --pick '' 'two words' > expected
/usr/bin/cmp expected "$root/claude/my-team/args"
"$cc" launch codex --default exec x
printf '%s\0' exec x > expected
/usr/bin/cmp expected "$root/codex/personal/args"
"$cc" launch claude
"$cc" profile unalias claude corp
expect_failure 1 launch claude corp
[[ "$("$cc" profile default claude)" == my-team ]]
"$cc" profile default claude --clear
expect_failure 1 launch claude </dev/null
# Test a real terminal using Zsh's bundled pseudo-terminal module.
zmodload zsh/zpty
zmodload zsh/system
zpty selector 'trap - EXIT; exec "$cc" launch claude --pick --continue'
zpty -w selector 2
while zpty -r selector chunk; do :; done
zpty -d selector
printf '%s\0' --continue > expected
/usr/bin/cmp expected "$root/claude/personal/args"
"$cc" profile alias claude personal home
"$cc" profile default claude home
mapfile_path="$root/claude/.profiles"
FAIL_DEST="$mapfile_path" expect_failure 1 profile default claude my-team
[[ "$("$cc" profile default claude)" == personal ]]
zsystem flock -t 0 -f held "$root/claude/.lock"
expect_failure 1 profile remove claude personal <<< y
zsystem flock -u "$held"
mv "$mapfile_path" original-map
ln -s "$PWD/original-map" "$mapfile_path"
expect_failure 1 launch claude home
rm "$mapfile_path"
print -r -- 'work ../codex/personal' > "$mapfile_path"
expect_failure 1 launch claude work
mv original-map "$mapfile_path"
# A stale alias and default should be removable after external deletion.
mv "$root/claude/personal" moved
expect_failure 1 launch claude home
"$cc" profile unalias claude home
"$cc" profile default claude --clear
mv moved "$root/claude/personal"
"$cc" profile alias claude personal home
"$cc" profile default claude personal
print "Selector tests passed"
# Native status checks must use the selected directory and redact CLI output.
"$cc" status > report 2>&1
[[ "$(<report)" == *'claude my-team'*'Signed in'*'Example'*'codex personal'*'Signed in'* ]]
[[ "$(<report)" != *private-marker* ]]
MOCK_STATUS=1 "$cc" status codex corp > report 2>&1
[[ "$(<report)" == *'codex personal'*'Login unconfirmed'* && "$(<report)" != *private-marker* ]]
MOCK_STATUS=42 "$cc" status claude home > report 2>&1
[[ "$(<report)" == *'Check failed (42)'* && "$(<report)" != *private-marker* ]]
WRONG_CONFIG=1 "$cc" status claude home > report
[[ "$(<report)" != *'Signed in'* ]]
INVALID_STATUS=1 "$cc" status claude home > report
[[ "$(<report)" != *'Signed in'* ]]
expect_failure 1 status claude ../other
expect_failure 1 status bad-provider
expect_failure 1 completion bash
mv "$tmp/bin/codex" saved-cli
[[ "$("$cc" status codex personal)" == *'CLI missing'* ]]
mv saved-cli "$tmp/bin/codex"
rm "$root/claude/link"
# Automatic selection resolves physical, component-bounded directory roots.
project="$PWD"
nested="$project/client [1]*"
mkdir -p "$nested/src" "$project/blocked" "$project-other"
ln -s "$project-other" "$project/outside"
ln -s "$nested" "$project-other/inside"
expect_failure 1 launch codex --auto
expect_failure 1 bind other corp "$project"
expect_failure 1 bind claude
expect_failure 1 bind claude my-team . extra
expect_failure 1 bind claude my-team ''
expect_failure 1 bind claude fifth
[[ "$(<"$tmp/out")" == *'ccswitch profile list'* ]]
[[ ! -e "$root/claude/.bindings" ]]
expect_failure 1 bind codex unknown "$project"
expect_failure 1 bind codex personal "$project/missing"
expect_failure 1 bind codex personal "$project"$'\n'
"$cc" bind codex corp .
"$cc" bind codex my-team "$nested"
"$cc" bind codex --deny "$project/blocked"
"$cc" bind claude --deny
expect_failure 1 launch claude --auto
"$cc" bind claude my-team
[[ "$("$cc" bindings claude)" == "claude my-team ${project:A}" ]]
[[ "$("$cc" bindings codex)" == *"codex personal ${project:A}"* ]]
[[ "$("$cc" bindings)" == *'claude my-team'*'codex personal'* ]]
expect_failure 1 profile remove codex personal <<< y
"$cc" launch codex --auto exec 'hello world' ''
printf '%s\0' exec 'hello world' '' > expected
/usr/bin/cmp expected "$root/codex/personal/args"
"$cc" launch claude
[[ "$(<"$root/claude/my-team/cwd")" == "$PWD" ]]
cd "$nested/src"
"$cc" launch codex
[[ "$(<"$root/codex/my-team/cwd")" == "$PWD" ]]
cd "$project-other"
expect_failure 1 launch codex --auto
expect_failure 1 launch codex </dev/null
# No silent default in an unmatched directory. The first menu item is my-team.
zpty chooser 'trap - EXIT; exec "$cc" launch codex'
zpty -w chooser 1
while zpty -r chooser chunk; do :; done
zpty -d chooser
[[ "$(<"$root/codex/my-team/cwd")" == "$PWD" ]]
cd "$project/outside"
expect_failure 1 launch codex --auto
cd "$project-other/inside"
"$cc" launch codex --auto exec nested
printf '%s\0' exec nested > expected
/usr/bin/cmp expected "$root/codex/my-team/args"
cd "$project/blocked"
expect_failure 1 launch codex </dev/null
expect_failure 1 launch codex --auto
"$cc" launch codex my-team --help
"$cc" bind codex personal .
"$cc" launch codex --auto
[[ "$(<"$root/codex/personal/cwd")" == "$PWD" ]]
cd "$project"
FAIL_DEST="$root/codex/.bindings" expect_failure 1 bind codex my-team .
"$cc" launch codex --auto
[[ "$(<"$root/codex/personal/cwd")" == "$PWD" ]]
"$cc" unbind codex blocked
"$cc" unbind codex "$nested"
"$cc" unbind claude .
mv "$root/codex/.bindings" saved-bindings
ln -s "$PWD/saved-bindings" "$root/codex/.bindings"
expect_failure 1 launch codex --auto
rm "$root/codex/.bindings"
(umask 077; print -r -- "missing ${project:A}" > "$root/codex/.bindings")
expect_failure 1 launch codex
expect_failure 1 doctor
mv saved-bindings "$root/codex/.bindings"
"$cc" doctor > report
"$cc" unbind codex .
expect_failure 1 unbind codex .
expect_failure 1 launch codex --auto
"$cc" launch codex
[[ "$(<"$root/codex/personal/cwd")" == "$PWD" ]]
print "Binding tests passed"

"$cc" doctor > report
if [[ -f "${config:-}" ]]; then
    mv "$config" saved-config
    print -rn -- '{"invalid":' > "$config"
    expect_failure 1 doctor
    mv saved-config "$config"
fi
chmod 755 "$root/codex/personal"
expect_failure 1 doctor
chmod 700 "$root/codex/personal"
print -r -- 'invalid' > "$root/codex/.profiles.bad"
mv "$root/codex/.profiles" saved-map
mv "$root/codex/.profiles.bad" "$root/codex/.profiles"
expect_failure 1 doctor
mv saved-map "$root/codex/.profiles"
# Exercise the generated function with Zsh completion hooks stubbed out.
ln -s "$cc" "$tmp/bin/ccswitch"
"$cc" completion zsh > completion
/bin/zsh -n completion
compdef() { [[ "$*" == "_ccswitch ccswitch" ]] }
compadd() { print -r -- "$@" }
source ./completion
words=(ccswitch launch claude '')
CURRENT=4
[[ "$(_ccswitch)" == *my-team*home* ]]
[[ "$(_ccswitch)" == *--auto* ]]
words=(ccswitch bind codex '')
[[ "$(_ccswitch)" == *personal*--deny* ]]
words=(ccswitch profile unalias codex '')
CURRENT=5
[[ "$(_ccswitch)" == *corp* && "$(_ccswitch)" != *personal* ]]
words=(ccswitch profile remove claude '')
[[ "$(_ccswitch)" == *personal* && "$(_ccswitch)" != *home* ]]
words=(ccswitch switch '')
CURRENT=3
[[ "$(_ccswitch)" == *list* ]]
print "Diagnostic and completion tests passed"


"$cc" profile remove claude personal <<< n
[[ -f "$root/claude/personal/args" ]]
"$cc" profile remove claude personal </dev/null
[[ -f "$root/claude/personal/args" ]]
"$cc" profile remove claude personal <<< y
[[ ! -d "$root/claude/personal" && -f "$root/codex/personal/args" ]]
[[ "$("$cc" profile default claude)" == "No default" ]]
expect_failure 1 launch claude home
print "Profile and launch tests passed"
