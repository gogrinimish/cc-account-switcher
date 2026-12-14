#!/usr/bin/env zsh

# CC Switch

set -euo pipefail

# Configuration
readonly BACKUP_DIR="$HOME/.claude-switch-backup"
readonly SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

# Container detection
is_running_in_container() {
    # Check for Docker environment file
    if [[ -f /.dockerenv ]]; then
        return 0
    fi

    # Check cgroup for container indicators
    if [[ -f /proc/1/cgroup ]] && grep -q 'docker\|lxc\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; then
        return 0
    fi

    # Check mount info for container filesystems
    if [[ -f /proc/self/mountinfo ]] && grep -q 'docker\|overlay' /proc/self/mountinfo 2>/dev/null; then
        return 0
    fi

    # Check for common container environment variables
    if [[ -n "${CONTAINER:-}" ]] || [[ -n "${container:-}" ]]; then
        return 0
    fi

    return 1
}

# Platform detection
detect_platform() {
    case "$(uname -s)" in
        Darwin) echo "macos" ;;
        Linux)
            if [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
                echo "wsl"
            else
                echo "linux"
            fi
            ;;
        *) echo "unknown" ;;
    esac
}

# Get Claude configuration file path with fallback
get_claude_config_path() {
    local primary_config="$HOME/.claude/.claude.json"
    local fallback_config="$HOME/.claude.json"

    # Check primary location first
    if [[ -f "$primary_config" ]]; then
        # Verify it has valid oauthAccount structure
        if jq -e '.oauthAccount' "$primary_config" >/dev/null 2>&1; then
            print -r -- "$primary_config"
            return
        fi
    fi

    # Fallback to standard location
    print -r -- "$fallback_config"
}

fail() {
    print -ru2 -- "Error: $*"
    exit 1
}

# Names are single path components. Reserve numbers and 'list' only for aliases.
valid_name() {
    [[ "$1" =~ '^[a-zA-Z0-9][a-zA-Z0-9_-]*$' ]]
}

confirm() {
    local answer
    print -rn -- "$1 [y/N] "
    read -r answer && [[ "$answer" == [yY] ]]
}

profile_command() {
    local action="$1" provider="${2:-}" name="${3:-}"
    local root="$HOME/.ccswitch" base dir
    shift
    [[ "$HOME" == /* && ! -L "$root" ]] || fail "Unsafe profile root: $root"
    if [[ "$action" == list ]]; then
        (( $# == 0 )) || fail "Usage: ccswitch profile list"
        for provider in claude codex; do
            base="$root/$provider"
            [[ ! -L "$base" ]] || fail "Unsafe provider directory: $base"
            for dir in "$base"/*(N/); do
                valid_name "${dir:t}" && print -r -- "$provider ${dir:t}"
            done
        done
        return 0
    fi

    [[ "$provider" == claude || "$provider" == codex ]] || fail "Expected claude or codex"
    valid_name "$name" || fail "Invalid profile name"
    shift 2
    [[ "$action" == launch || $# == 0 ]] || fail "Unexpected profile arguments"
    base="$root/$provider"
    dir="$base/$name"
    [[ ! -L "$base" && ! -L "$dir" ]] || fail "Refusing a symlinked profile path"
    if [[ "$action" == add ]]; then
        umask 077
        mkdir -p "$base"
        chmod 700 "$root" "$base"
        mkdir "$dir" || fail "Could not create profile $dir"
        print -r -- "Created $dir"
        return
    fi

    [[ -d "$dir" ]] || fail "Unknown profile. Create it with: ccswitch profile add $provider $name"
    # Use the exact spelling even on case-insensitive filesystems (Keychain keys).
    local entry
    for entry in "$base"/*(N/); do
        [[ "$entry" == "$dir" ]] && break
    done
    [[ "${entry:-}" == "$dir" ]] || fail "Use the exact profile name from profile list"
    if [[ "$action" == remove ]]; then
        if confirm "Permanently delete $dir and all its contents?"; then
            [[ ! -L "$root" && ! -L "$base" && ! -L "$dir" ]] || fail "Profile path changed"
            rm -rf -- "$dir"
        else
            print "Cancelled"
        fi
        return
    fi

    if ! whence -p "$provider" >/dev/null; then
        print -ru2 -- "Error: $provider executable not found in PATH"
        exit 127
    fi
    case "$provider" in
        claude) export CLAUDE_CONFIG_DIR="$dir" ;;
        codex) export CODEX_HOME="$dir" ;;
    esac
    exec "$provider" "$@"
}

resolve_account_identifier() {
    local matches
    [[ -n "$1" ]] || fail "Missing account identifier"
    matches=$(jq -r --arg id "$1" '
        .accounts | to_entries[] |
        select(.key == $id or .value.email == $id or .value.alias == $id) | .key
    ' "$SEQUENCE_FILE")
    [[ -n "$matches" ]] || fail "Unknown account: $1"
    [[ "$matches" == <-> ]] || fail "Ambiguous account: $1. Use a number or alias."
    print -r -- "$matches"
}

# Safe JSON write with validation
write_json() {
    local file="$1"
    local content="$2"
    local temp_file
    temp_file=$(mktemp "${file}.XXXXXX") || return 1
    # Explicitly propagate failures even when invoked from an if condition.
    if ! print -r -- "$content" > "$temp_file" ||
       ! jq -se 'length == 1 and (.[0] | type == "object")' "$temp_file" >/dev/null ||
       ! chmod 600 "$temp_file" ||
       ! mv "$temp_file" "$file"; then
        rm -f "$temp_file"
        return 1
    fi
}

# Check dependencies
check_dependencies() {
    for cmd in jq; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: Required command '$cmd' not found"
            echo "Install with: apt install $cmd (Linux) or brew install $cmd (macOS)"
            exit 1
        fi
    done
}

# Setup backup directories
setup_directories() {
    mkdir -p "$BACKUP_DIR"/{configs,credentials}
    chmod 700 "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"/{configs,credentials}
}

# Read the actual login, since native login can invalidate activeAccountNumber.
load_login() {
    config_file=$(get_claude_config_path)
    [[ -f "$config_file" ]] || return 0
    # Extract only the login once. Listing never needs the full config in Zsh.
    local login filter='select(length == 1 and (.[0] | type == "object")) |
        .[0].oauthAccount // {}'
    if [[ "$action" == --list && -f "$SEQUENCE_FILE" ]]; then
        login=$(jq -ecs "$filter" "$config_file") || fail "Invalid Claude configuration"
    else
        current_config=$(cat "$config_file")
        login=$(jq -ecs "$filter" <<< "$current_config") || fail "Invalid Claude configuration"
    fi
    current_email=$(jq -r '.emailAddress // empty' <<< "$login")
    [[ -n "$current_email" ]] || return 0
    validate_email_path "$current_email"
    current_uuid=$(jq -r '.accountUuid // ""' <<< "$login")
    current_org=$(jq -r '.organizationUuid // ""' <<< "$login")
    [[ -f "$SEQUENCE_FILE" ]] || return 0

    # Listing can identify modern accounts from the index. Mutating operations
    # still verify snapshots before backing up or restoring a login.
    local num saved candidates
    candidates=$(jq -r --arg action "$action" --arg email "$current_email" \
        --arg uuid "$current_uuid" --arg org "$current_org" '
        .accounts | to_entries[] | select(.value.email == $email) |
        if (.key | test("^[0-9]+$") | not) then error("Invalid account number")
        elif $action == "--list" and .value.organizationUuid != null and .value.uuid != null
        then select(.value.uuid == $uuid and .value.organizationUuid == $org) | "active-" + .key
        else .key end
    ' "$SEQUENCE_FILE")
    for num in ${(f)candidates}; do
        if [[ "$num" == active-<-> ]]; then
            [[ -z "$current_number" ]] || fail "Multiple backups match this login"
            current_number="${num#active-}"
            continue
        fi
        [[ "$num" == <-> ]] || fail "Invalid account number"
        # Older sequence files omit the organization. Read the original snapshot.
        if ! saved=$(read_account_config "$num" "$current_email"); then
            [[ "$action" == --list || "$action" == --remove-account ]] && continue
            fail "Cannot safely identify the current account"
        fi
        [[ -n "$saved" ]] || continue
        if matches_login "$saved"; then
            [[ -z "$current_number" ]] || fail "Multiple backups match this login"
            current_number="$num"
        fi
    done
}

validate_email_path() {
    [[ -n "$1" && "$1" != */* && "$1" != *[[:cntrl:]]* ]] || fail "Invalid account email"
}

matches_login() {
    jq -e --arg uuid "$current_uuid" --arg org "$current_org" --arg email "$current_email" '
        .oauthAccount | .emailAddress == $email and
        (.accountUuid // "") == $uuid and (.organizationUuid // "") == $org
    ' <<< "$1" >/dev/null
}

# Read credentials based on platform
read_credentials() {
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null || echo ""
            ;;
        linux|wsl)
            if [[ -f "$HOME/.claude/.credentials.json" ]]; then
                cat "$HOME/.claude/.credentials.json"
            else
                echo ""
            fi
            ;;
    esac
}

# Write credentials based on platform
write_credentials() {
    local credentials="$1"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            security add-generic-password -U -s "Claude Code-credentials" -a "$USER" -w "$credentials" 2>/dev/null
            ;;
        linux|wsl)
            mkdir -p "$HOME/.claude"
            printf '%s' "$credentials" > "$HOME/.claude/.credentials.json"
            chmod 600 "$HOME/.claude/.credentials.json"
            ;;
    esac
}

# Read account credentials from backup
read_account_credentials() {
    local account_num="$1"
    local email="$2"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            security find-generic-password -s "Claude Code-Account-${account_num}-${email}" -w 2>/dev/null || echo ""
            ;;
        linux|wsl)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            if [[ -f "$cred_file" ]]; then
                cat "$cred_file"
            else
                echo ""
            fi
            ;;
    esac
}

# Write account credentials to backup
write_account_credentials() {
    local account_num="$1"
    local email="$2"
    local credentials="$3"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            security add-generic-password -U -s "Claude Code-Account-${account_num}-${email}" -a "$USER" -w "$credentials" 2>/dev/null
            ;;
        linux|wsl)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            printf '%s' "$credentials" > "$cred_file"
            chmod 600 "$cred_file"
            ;;
    esac
}

# Read account config from backup
read_account_config() {
    local account_num="$1"
    local email="$2"
    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    [[ -f "$config_file" ]] || return 0
    # Only oauthAccount is used. Never merge history or settings from a snapshot.
    if jq -ecs 'select(length == 1) | .[0] | {oauthAccount}' "$config_file" 2>/dev/null; then
        return
    fi

    # Old Zsh echo expanded JSON escapes. Scan once, tracking quoted strings
    # across lines and skipping escaped quotes. Only jq decides if the result
    # is valid. Never write repaired data to disk or log snapshot contents.
    if ! LC_ALL=C awk '
        BEGIN {
            for (i = 1; i < 32; i++)
                escape[sprintf("%c", i)] = sprintf("\\u%04x", i)
        }
        {
            line = $0
            while (match(line, /\\.|"|[\001-\037]/)) {
                token = substr(line, RSTART, RLENGTH)
                printf "%s", substr(line, 1, RSTART - 1)
                if (token == "\"") quoted = !quoted
                printf "%s", (quoted && token in escape) ? escape[token] : token
                line = substr(line, RSTART + RLENGTH)
            }
            printf "%s%s", line, quoted ? "\\n" : "\n"
        }
    ' "$config_file" | jq -ecs 'select(length == 1) | .[0] | {oauthAccount}' 2>/dev/null; then
        print -ru2 -- "Warning: Cannot read Claude backup $config_file. Verify the saved JSON."
        return 1
    fi
}

# Write account config to backup
write_account_config() {
    local account_num="$1"
    local email="$2"
    local config="$3"
    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    write_json "$config_file" "$config"
}

# Initialize sequence.json if it doesn't exist
init_sequence_file() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        local init_content='{
  "activeAccountNumber": null,
  "lastUpdated": "'$(date -u +%Y-%m-%dT%H:%M:%SZ)'",
  "sequence": [],
  "accounts": {}
}'
        write_json "$SEQUENCE_FILE" "$init_content"
    fi
}

# Get next account number
get_next_account_number() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "1"
        return
    fi

    local max_num
    max_num=$(jq -r '.accounts | keys | map(tonumber) | max // 0' "$SEQUENCE_FILE")
    echo $((max_num + 1))
}

cmd_add_account() {
    local label="${1:-}" account_num="$current_number" current_creds updated_sequence
    [[ -n "$current_email" ]] || fail "No active Claude account found. Please log in first."
    setup_directories
    init_sequence_file
    if (( $# )); then
        valid_name "$label" && [[ "$label" != <-> && "$label" != list ]] || fail "Invalid alias"
        if jq -e --arg label "$label" --arg num "$account_num" '
            .accounts | to_entries | any(.key != $num and .value.alias == $label)
        ' "$SEQUENCE_FILE" >/dev/null; then
            fail "Alias already in use: $label"
        fi
    elif [[ -n "$account_num" ]]; then
        print -r -- "Account $current_email is already managed."
        return
    fi

    [[ -n "$account_num" ]] || account_num=$(get_next_account_number)
    current_creds=$(read_credentials)
    [[ -n "$current_creds" ]] || fail "No credentials found for current account"
    updated_sequence=$(jq --arg num "$account_num" --arg email "$current_email" \
        --arg uuid "$current_uuid" --arg org "$current_org" --arg label "$label" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        if .accounts[$num] == null then
            .sequence += [$num | tonumber] | .accounts[$num] = {added: $now}
        else . end |
        .accounts[$num] += {email: $email, uuid: $uuid, organizationUuid: $org, alias: $label} |
        .activeAccountNumber = ($num | tonumber) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")
    write_account_credentials "$account_num" "$current_email" "$current_creds"
    write_account_config "$account_num" "$current_email" "$current_config"
    write_json "$SEQUENCE_FILE" "$updated_sequence"
    current_number="$account_num"
    print -r -- "Saved Account $account_num: $current_email"
}

# Remove account
cmd_remove_account() {
    local account_num email
    account_num=$(resolve_account_identifier "$1")
    email=$(jq -r --arg num "$account_num" '.accounts[$num].email' "$SEQUENCE_FILE")
    validate_email_path "$email"
    if [[ "$current_number" == "$account_num" ]]; then
        print "Warning: Account-$account_num is currently active"
    fi
    if ! confirm "Permanently remove Account-$account_num ($email)?"; then
        print "Cancelled"
        return
    fi

    # Remove backup files
    local platform
    platform=$(detect_platform)
    case "$platform" in
        macos)
            security delete-generic-password -s "Claude Code-Account-${account_num}-${email}" 2>/dev/null || true
            ;;
        linux|wsl)
            rm -f "$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            ;;
    esac
    rm -f "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    # Update sequence.json
    local updated_sequence
    updated_sequence=$(jq --arg num "$account_num" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        del(.accounts[$num]) |
        if .activeAccountNumber == ($num | tonumber) then .activeAccountNumber = null else . end |
        .sequence = (.sequence | map(select(. != ($num | tonumber)))) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")

    write_json "$SEQUENCE_FILE" "$updated_sequence"

    echo "Account-$account_num ($email) has been removed"
}

cmd_list() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        local response
        [[ -n "$current_email" ]] || fail "No accounts are managed yet. Please log in first."
        print -rn -- "Add current account ($current_email) to managed list? [Y/n] "
        read -r response || return 1
        [[ "$response" != [nN] ]] || return 1
        cmd_add_account
        return
    fi
    print "Accounts:"
    jq -r --arg active "$current_number" '
        .sequence[] as $num | .accounts[($num | tostring)] |
        "  \($num): \(.email)" +
        (if (.alias // "") != "" then " [\(.alias)]" else "" end) +
        (if (.organizationUuid // "") != "" then " org=\(.organizationUuid)" else "" end) +
        (if ($num | tostring) == $active then " (active)" else "" end)
    ' "$SEQUENCE_FILE"
}

cmd_switch() {
    local target
    if (( $# )); then
        target=$(resolve_account_identifier "$1")
    else
        [[ -n "$current_email" ]] || fail "No active Claude account found"
        if [[ -z "$current_number" ]]; then
            cmd_add_account
            print "Added unmanaged login. Run switch again to rotate."
            return
        fi
        target=$(jq -er --argjson active "$current_number" '
            .sequence | index($active) as $i |
            if $i != null then .[($i + 1) % length] else empty end
        ' "$SEQUENCE_FILE")
    fi
    [[ "$target" == <-> ]] || fail "Invalid target"
    if [[ "$target" == "$current_number" && -n "$(read_credentials)" ]]; then
        print "Account-$target is already active."
        return
    fi

    local email creds saved merged updated previous
    email=$(jq -er --arg num "$target" '.accounts[$num].email' "$SEQUENCE_FILE")
    validate_email_path "$email"
    creds=$(read_account_credentials "$target" "$email")
    saved=$(read_account_config "$target" "$email")
    [[ -n "$creds" && -n "$saved" ]] || fail "Missing backup data for Account-$target"
    # Validate before touching the live login. Older accounts lack organizationUuid.
    jq -e --arg num "$target" --argjson oauth "$(jq -c '.oauthAccount' <<< "$saved")" '
        .accounts[$num] |
        .email == $oauth.emailAddress and
        ((.uuid == null or .uuid == "null") or .uuid == ($oauth.accountUuid // "")) and
        (.organizationUuid == null or .organizationUuid == ($oauth.organizationUuid // ""))
    ' "$SEQUENCE_FILE" >/dev/null || fail "Invalid login backup for Account-$target"
    merged=$(jq -es 'if length != 2 then error("Invalid backup") else . end |
        .[0].oauthAccount = .[1].oauthAccount | .[0]' <<< "$current_config
$saved")
    previous=$(read_credentials)
    if [[ -n "$current_email" && -z "$current_number" ]]; then
        cmd_add_account
    elif [[ -n "$current_number" && -n "$previous" ]]; then
        write_account_credentials "$current_number" "$current_email" "$previous"
        write_account_config "$current_number" "$current_email" "$current_config"
    fi
    updated=$(jq --arg num "$target" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .activeAccountNumber = ($num | tonumber) | .lastUpdated = $now
    ' "$SEQUENCE_FILE")
    print -u2 "Changing shared Claude authentication may affect other active sessions."
    write_credentials "$creds"
    if ! write_json "$config_file" "$merged"; then
        [[ -z "$previous" ]] || write_credentials "$previous"
        fail "Could not update Claude configuration. Verify your login."
    fi
    write_json "$SEQUENCE_FILE" "$updated"
    print -r -- "Switched to Account-$target ($email)"
    current_number="$target"
    cmd_list
    print "Restart Claude Code and verify your account and organization with /status."
}

show_usage() {
    cat <<'HELP'
CC Switch
  ccswitch switch [list|number|email|alias]   List, select or rotate shared Claude logins
  ccswitch --add-account [alias]             Save or label the current Claude login
  ccswitch --remove-account <number|email|alias>
  ccswitch --list | --switch | --switch-to <account>
  ccswitch profile list
  ccswitch profile add|remove <claude|codex> <name>
  ccswitch launch <claude|codex> <name> [native arguments...]
  ccswitch --help

Switch changes shared authentication and can affect active sessions.
Launch uses the selected profile's configuration and native authentication.
HELP
}

main() {
    if [[ $EUID -eq 0 ]] && ! is_running_in_container; then
        fail "Do not run this script as root (unless running in a container)"
    fi
    local action="${1:-}"
    case "$action" in
        --help|"") show_usage; return ;;
        launch) profile_command "$@"; return ;;
        profile)
            shift
            case "${1:-}" in
                list|add|remove) profile_command "$@" ;;
                *) fail "Expected profile list, add or remove" ;;
            esac
            return ;;
        switch|--switch|--switch-to|--list|--add-account|--remove-account) shift ;;
        *) fail "Unknown command: $action (see --help)" ;;
    esac

    umask 077
    check_dependencies
    local current_email="" current_number="" current_uuid="" current_org=""
    local current_config="{}" config_file
    (( $# <= 1 )) || fail "Too many arguments (see --help)"
    if [[ "$action" == switch && "${1:-}" == list ]]; then
        action=--list
    fi
    load_login
    case "$action" in
        --add-account) cmd_add_account "$@" ;;
        --list) cmd_list ;;
        *)
            [[ -f "$SEQUENCE_FILE" ]] || fail "No accounts are managed yet"
            case "$action" in
                --remove-account|--switch-to)
                    (( $# )) || fail "Usage: ccswitch $action <number|email|alias>" ;;
                --switch) (( $# == 0 )) || fail "Use --switch-to <account>" ;;
            esac
            if [[ "$action" == --remove-account ]]; then
                cmd_remove_account "$@"
            else
                cmd_switch "$@"
            fi ;;
    esac
}

if [[ $ZSH_EVAL_CONTEXT != *:file* ]]; then
    main "$@"
fi
