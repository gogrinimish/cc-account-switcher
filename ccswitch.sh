#!/usr/bin/env zsh

# CC Switch

set -euo pipefail

# Configuration
readonly CC_VERSION="1.0.0-dev"
readonly BACKUP_DIR="$HOME/.claude-switch-backup"
readonly PENDING="$BACKUP_DIR/pending-switch.json"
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
        jq -se 'length == 1 and (.[0] | type == "object")' "$primary_config" >/dev/null ||
            fail "Invalid primary Claude configuration"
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

# One private map per provider. Keys are aliases or the reserved .default.
# Values always name a real directory, never another alias.
load_profiles() {
    local dir key value line
    safe_file "$map_file" || fail "Unsafe profile metadata for $provider"
    for dir in "$base"/*(N/); do
        valid_name "${dir:t}" || continue
        [[ -O "$dir" && ! -L "$dir" ]] || fail "Unsafe profile directory"
        profiles+=("${dir:t}")
    done
    [[ -f "$map_file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        key="${line%% *}"
        value="${line#* }"
        [[ "$key" == .default ]] || valid_name "$key" || fail "Invalid alias metadata"
        valid_name "$value" && [[ "$line" == "$key $value" ]] || fail "Invalid profile metadata"
        [[ -z "${links[$key]-}" && ${profiles[(Ie)$key]} == 0 ]] || fail "Conflicting profile alias"
        # Broken references can be cleared, but never rebound by recreating
        # a missing directory while the stale name is still configured.
        if [[ "$op" != unalias && ! ( "$op" == default && "$name" == --clear ) ]]; then
            (( ${profiles[(Ie)$value]} )) || fail "Missing profile for $key"
        fi
        links[$key]="$value"
    done < "$map_file"
}

save_profiles() {
    local key content=""
    for key in ${(ok)links}; do
        content+="$key ${links[$key]}"$'\n'
    done
    atomic_write "$map_file" "$content" || fail "Could not save profile metadata"
}

profile_details() {
    local key
    [[ "${links[.default]-}" != "$1" ]] || print -rn -- " (default)"
    for key in ${(ok)links}; do
        if [[ "$key" != .default && "${links[$key]}" == "$1" ]]; then
            print -rn -- " [$key]"
        fi
    done
}

pick_profile() {
    local answer item i=0
    (( $#profiles )) || fail "No $provider profiles. Use ccswitch profile add $provider <name>"
    [[ -t 0 ]] || fail "Specify a profile or set a default when input is not a terminal"
    for item in "${profiles[@]}"; do
        print -ru2 -- "  $((++i)). $item$(profile_details "$item")"
    done
    print -rnu2 -- "Choose $provider profile (Enter cancels): "
    IFS= read -r answer || fail "Cancelled"
    [[ -n "$answer" ]] || fail "Cancelled"
    for (( i=1; i <= $#profiles; i++ )); do
        if [[ "$answer" == "$i" ]]; then
            name="$profiles[$i]"
            return
        fi
    done
    fail "Invalid selection"
}

# Bindings are data in a private provider file. Never source project files.
# Split only at the first space so directory names can include spaces.
load_bindings() {
    local line target directory
    safe_file "$binding_file" || fail "Unsafe binding file for $provider"
    [[ -e "$binding_file" ]] || return 0
    check_private "$binding_file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        target="${line%% *}"
        directory="${line#* }"
        [[ "$target" == --deny ]] || valid_name "$target" || fail "Invalid binding for $provider"
        [[ "$directory" == /* && "$directory" != *[[:cntrl:]]* &&
           "$directory" == "${directory:a}" ]] || fail "Invalid binding directory"
        (( ! ${roots[(Ie)$directory]} )) || fail "Duplicate directory binding"
        roots+=("$directory")
        targets+=("$target")
    done < "$binding_file" || fail "Cannot read $provider bindings"
}

update_binding() {
    local directory="$1" target="${2-}" content="" i
    [[ -n "$directory" && "$directory" != *[[:cntrl:]]* ]] || fail "Expected a directory"
    if [[ -n "$target" ]]; then
        [[ -d "$directory" ]] || fail "Directory does not exist: $directory"
        directory="${directory:A}"
        [[ "$directory" != *[[:cntrl:]]* ]] || fail "Unsupported directory name"
        i=${roots[(Ie)$directory]}
        (( i )) || i=$(( $#roots + 1 ))
        roots[i]="$directory"
        targets[i]="$target"
    else
        # Allow removing a stored absolute path after a directory disappears.
        i=${roots[(Ie)${directory:a}]}
        (( i )) || i=${roots[(Ie)${directory:A}]}
        (( i )) || fail "No binding for that directory"
        targets[i]=""
    fi
    for (( i=1; i <= $#roots; i++ )); do
        [[ -n "$targets[i]" ]] || continue
        content+="$targets[i] $roots[i]"$'\n'
    done
    atomic_write "$binding_file" "$content" || fail "Cannot save $provider bindings"
}

resolve_binding() {
    local here="${PWD:A}" best="" i
    [[ "$here" -ef . ]] || fail "Cannot determine the current directory"
    selected=""
    for (( i=1; i <= $#roots; i++ )); do
        if [[ "$here/" == "${roots[i]%/}/"* && ${#roots[i]} -gt ${#best} ]]; then
            best="$roots[i]"
            selected="$targets[i]"
        fi
    done
    [[ "$selected" != --deny ]] || fail "Automatic $provider launch disabled for $best"
    if [[ -n "$selected" ]]; then
        (( ${profiles[(Ie)$selected]} )) || fail "Bound profile missing: $selected"
    fi
}

select_launch_profile() {
    local selected
    load_bindings
    resolve_binding
    if [[ -n "$selected" ]]; then
        name="$selected"
    elif [[ "$name" == --auto ]]; then
        fail "No $provider binding for this directory"
    elif (( $#roots == 0 )) && [[ -n "${links[.default]-}" ]]; then
        name="${links[.default]}"
    else
        pick_profile
    fi
}

warn_overrides() {
    local key
    local -a overrides
    case "$1" in
        claude) overrides=(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
            ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY) ;;
        codex) overrides=(OPENAI_API_KEY CODEX_API_KEY OPENAI_BASE_URL) ;;
    esac
    for key in "${overrides[@]}"; do
        if [[ -n "${(P)key:-}" ]]; then
            print -ru2 -- "Warning: inherited $key may override profile authentication or routing."
        fi
    done
}

# Never echo native diagnostic output. Codex may include a partial API key.
profile_status() {
    check_profile_directory "$base/$1"
    local item="$1" response org="" state rc=0
    if ! whence -p "$provider" >/dev/null; then
        state="CLI missing"
    else
        case "$provider" in
            claude)
                response=$(CLAUDE_CONFIG_DIR="$base/$item" claude auth status </dev/null 2>/dev/null) || rc=$?
                if (( rc == 0 )); then
                    if ! whence -p jq >/dev/null; then
                        state="CLI reports login (install jq to check details)"
                    elif ! org=$(jq -ers --arg dir "$base/$item" '
                        select(length == 1) | .[0] |
                        select(.loggedIn == true and (.configDirectory // $dir) == $dir) |
                        (.orgName // .orgId // "") | strings | gsub("[[:cntrl:]]"; "") | .[:100]
                    ' <<< "$response" 2>/dev/null); then
                        state="Login unconfirmed (check native status and profile path)"
                        org=""
                    fi
                fi ;;
            codex)
                CODEX_HOME="$base/$item" codex login status </dev/null >/dev/null 2>&1 || rc=$? ;;
        esac
        case "$rc" in
            0) state="${state:-Signed in}" ;;
            1) state="Login unconfirmed" ;;
            *) state="Check failed ($rc)" ;;
        esac
    fi
    print -r -- "$provider $item$(profile_details "$item")  $state${org:+  $org}"
}

# Use provider-local variables so list/status can visit both independently.
provider_command() {
    local op="$1" provider="$2" name="${3-}" key item dir lock_fd
    shift 2
    local base="$root/$provider" map_file="$root/$provider/.profiles"
    local binding_file="$base/.bindings"
    local -a profiles=() roots=() targets=()
    local -A links=()
    [[ "$provider" == claude || "$provider" == codex ]] || fail "Expected claude or codex"
    safe_directory "$base" || fail "Unsafe provider directory"
    if [[ "$op" == add ]]; then
        valid_name "$name" && (( $# == 1 )) || fail "Usage: ccswitch profile add <provider> <name>"
        mkdir -p "$base"
        chmod 700 "$root" "$base"
    elif [[ "$op" == bind ]]; then
        (( $# == 1 || $# == 2 )) || fail "Usage: ccswitch bind <provider> <profile|--deny> [directory]"
        local binding_dir="${2-.}"
    fi
    case "$op" in
        add|remove|alias|unalias|default|bind|unbind)
            [[ -d "$base" ]] || fail "No $provider launch profiles. Use ccswitch profile add $provider <name>"
            take_lock "$base/.lock" ;;
    esac
    case "$op" in
        bindings)
            (( $# == 0 )) || fail "Usage: ccswitch bindings [provider]"
            load_bindings
            local i
            for (( i=1; i <= $#roots; i++ )); do
                print -r -- "$provider $targets[i] $roots[i]"
            done
            return 0 ;;
        unbind)
            (( $# == 1 )) || fail "Usage: ccswitch unbind <provider> <directory>"
            load_bindings
            update_binding "$name"
            return ;;
        bind)
            load_bindings
            if [[ "$name" == --deny ]]; then
                update_binding "$binding_dir" --deny
                return
            fi ;;
    esac
    load_profiles
    case "$op" in
        check-bindings)
            load_bindings
            local i
            for (( i=1; i <= $#roots; i++ )); do
                [[ -d "$roots[i]" && "${roots[i]:A}" == "$roots[i]" ]] ||
                    fail "Missing or changed binding directory: $roots[i]"
                [[ "$targets[i]" == --deny ]] || (( ${profiles[(Ie)$targets[i]]} )) ||
                    fail "Missing bound profile: $targets[i]"
            done
            return 0 ;;
        choices)
            if [[ "$name" != unalias ]]; then
                for item in "${profiles[@]}"; do print -r -- "$item"; done
            fi
            if [[ "$name" != remove && "$name" != alias ]]; then
                for item in ${(ok)links}; do
                    [[ "$item" == .default ]] || print -r -- "$item"
                done
            fi
            return 0 ;;
        list)
            for item in "${profiles[@]}"; do
                print -r -- "$provider $item$(profile_details "$item")"
            done
            return 0 ;;
        status)
            (( $# <= 1 )) || fail "Usage: ccswitch status [provider [name]]"
            warn_overrides "$provider"
            if (( $# == 0 )); then
                if (( ! $#profiles )); then
                    print -r -- "$provider  No profiles"
                fi
                for item in "${profiles[@]}"; do profile_status "$item"; done
                return 0
            fi ;;
        add)
            [[ -z "${links[$name]-}" ]] || fail "Name already used by an alias"
            mkdir "$base/$name" || fail "Could not create profile"
            print -r -- "Created $base/$name"
            return ;;
        default)
            if (( $# == 0 )); then
                print -r -- "${links[.default]:-No default}"
                return
            elif [[ "$name" == --clear && $# == 1 ]]; then
                unset 'links[.default]'
                save_profiles
                return
            fi ;;
        unalias)
            valid_name "$name" && [[ $# == 1 && -n "${links[$name]-}" ]] || fail "Unknown alias"
            unset "links[$name]"
            save_profiles
            return ;;
        launch)
            if (( $# == 0 )); then
                select_launch_profile
            else
                shift
            fi
            case "$name" in
                --auto) select_launch_profile ;;
                --pick) pick_profile ;;
                --default) name="${links[.default]-}"
                    [[ -n "$name" ]] || fail "No default for $provider" ;;
            esac ;;
    esac

    valid_name "$name" || fail "Invalid profile name"
    case "$op" in
        bind|launch|status|default) name="${links[$name]:-$name}" ;;
    esac
    (( ${profiles[(Ie)$name]} )) || fail "Unknown $provider profile. See ccswitch profile list"
    dir="$base/$name"
    check_profile_directory "$dir"
    case "$op" in
        bind) update_binding "$binding_dir" "$name" ;;
        alias)
            key="${2-}"
            (( $# == 2 )) && valid_name "$key" || fail "Usage: ccswitch profile alias <provider> <name> <alias>"
            [[ -z "${links[$key]-}" && ! -e "$base/$key" && ! -L "$base/$key" ]] || fail "Name already used"
            links[$key]="$name"
            save_profiles ;;
        default)
            (( $# == 1 )) || fail "Expected one default profile"
            links[.default]="$name"
            save_profiles ;;
        remove)
            (( $# == 1 )) || fail "Expected one profile"
            load_bindings
            (( ! ${targets[(Ie)$name]} )) || fail "Unbind this profile first. See ccswitch bindings $provider"
            zmodload zsh/stat
            local -A before after
            zstat -H before "$dir"
            if confirm "Permanently delete $dir and all its contents?"; then
                check_profile_directory "$dir"
                zstat -H after "$dir"
                [[ "$before[device]:$before[inode]" == "$after[device]:$after[inode]" ]] ||
                    fail "Profile changed during confirmation"
                for key in ${(k)links}; do
                    if [[ "${links[$key]}" == "$name" ]]; then unset "links[$key]"; fi
                done
                save_profiles
                rm -rf -- "$dir"
            else
                print "Cancelled"
            fi ;;
        status) profile_status "$name" ;;
        launch)
            if ! whence -p "$provider" >/dev/null; then
                print -ru2 -- "Error: $provider executable not found in PATH"
                exit 127
            fi
            case "$provider" in
                claude) export CLAUDE_CONFIG_DIR="$dir" ;;
                codex) export CODEX_HOME="$dir" ;;
            esac
            warn_overrides "$provider"
            exec "$provider" "$@" ;;
    esac
}

profile_command() {
    local root="$HOME/.ccswitch" op="$1"
    shift
    [[ "$HOME" == /* ]] && safe_directory "$root" || fail "Unsafe profile root"
    [[ "$op" == launch ]] || umask 077
    if [[ "$op" == list || ( ( "$op" == status || "$op" == bindings ) && $# == 0 ) ]]; then
        (( $# == 0 )) || fail "Unexpected arguments"
        provider_command "$op" claude
        provider_command "$op" codex
    else
        (( $# )) || fail "Missing provider"
        provider_command "$op" "$@"
    fi
}

check_profile_directory() {
    safe_directory "$root" && safe_directory "$base" && safe_directory "$1" && [[ -d "$1" ]] ||
        fail "Unsafe or missing profile directory"
}

safe_directory() {
    [[ ! -L "$1" && ( ! -e "$1" || ( -d "$1" && -O "$1" ) ) ]]
}

take_lock() {
    safe_file "$1" || fail "Unsafe lock file"
    : >> "$1"
    zmodload zsh/system || fail "Zsh system module required for locking"
    zsystem flock -t 0 -f lock_fd "$1" || fail "Store busy or lock unavailable"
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
    jq -se 'length == 1 and (.[0] | type == "object")' <<< "$2" >/dev/null || return 1
    atomic_write "$1" "$2"$'\n'
}

atomic_write() {
    local file="$1" content="$2"
    safe_file "$file" || return 1
    local temp_file
    temp_file=$(mktemp "${file}.XXXXXX") || return 1
    # Explicitly propagate failures even when invoked from an if condition.
    if ! print -rn -- "$content" > "$temp_file" ||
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

# Restrict shared account state to ordinary files owned by this user.
safe_file() {
    [[ ! -L "$1" && ( ! -e "$1" || ( -f "$1" && -O "$1" ) ) ]]
}

prepare_store() {
    local dir
    [[ "$HOME" == /* ]] || fail "Expected an absolute home directory"
    for dir in "$BACKUP_DIR" "$BACKUP_DIR"/{configs,credentials} "$HOME/.claude"; do
        safe_directory "$dir" ||
            fail "Unsafe account directory: $dir"
    done
    for dir in "$SEQUENCE_FILE" "$HOME/.claude.json" "$HOME/.claude/.claude.json"; do
        safe_file "$dir" || fail "Unsafe account file: $dir"
    done
    if [[ "$action" != doctor && ( "$action" != --list || ! -f "$SEQUENCE_FILE" ) ]]; then
        setup_directories
        # Keep this inode stable. The OS releases the lock even on SIGKILL.
        take_lock "$BACKUP_DIR/.lock"
    fi
    safe_file "$PENDING" || fail "Unsafe recovery marker"
    if [[ -e "$PENDING" && "$action" != --recover ]]; then
        if [[ "$action" == --list && -f "$SEQUENCE_FILE" ]]; then
            print -u2 "Warning: switch incomplete. Active account unknown. Run ccswitch --recover."
        else
            fail "Pending switch. Close Claude and run ccswitch --recover."
        fi
    fi
    [[ -f "$SEQUENCE_FILE" ]] || return 0
    jq -es '
        length == 1 and (.[0] |
            (.accounts | type == "object") and (.sequence | type == "array") and
            (.sequence | all(type == "number" and . > 0 and . == floor)) and
            (.accounts | to_entries | all(
                (.key | test("^[1-9][0-9]*$")) and
                (.value.email | type == "string" and length > 0 and
                    (test("[/[:cntrl:]]") | not)))) and
            (.pendingAccount == null or
                (.pendingAccount | type == "string") and .accounts[.pendingAccount] != null) and
            ((.sequence | map(tostring) | sort) == (.accounts | keys)))
    ' "$SEQUENCE_FILE" >/dev/null || fail "Invalid account index. Restore sequence.json from a trusted backup."
    pending_account=$(jq -r '.pendingAccount // empty' "$SEQUENCE_FILE")
    if [[ -n "$pending_account" ]]; then
        [[ ! -e "$PENDING" ]] || fail "Conflicting recovery records"
        case "$action" in
            --recover) ;;
            --list) print -u2 "Warning: incomplete account change. Run ccswitch --recover." ;;
            *) fail "Incomplete account change. Run ccswitch --recover." ;;
        esac
    fi
}

# Setup backup directories
setup_directories() {
    mkdir -p "$BACKUP_DIR"/{configs,credentials}
    chmod 700 "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"/{configs,credentials}
}

# Read the actual login, since native login can invalidate activeAccountNumber.
load_login() {
    config_file=$(get_claude_config_path) || fail "Cannot identify the Claude configuration"
    [[ -f "$config_file" ]] || return 0
    had_config=1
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
            validate_snapshot "$num" "$saved"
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

# An absent item (errSecItemNotFound, shell status 44) is distinct from
# denial, a locked Keychain or an unavailable credential store.
read_secret() {
    local service="$1" file="$2" value rc
    case "$platform" in
        macos)
            value=$(security find-generic-password -s "$service" -w 2>/dev/null) || {
                rc=$?
                (( rc == 44 )) && return 0
                print -u2 "Cannot read macOS Keychain. Check access and unlock it before retrying."
                return 1
            } ;;
        linux|wsl)
            safe_file "$file" || return 1
            [[ -e "$file" ]] || return 0
            value=$(cat "$file") || return 1 ;;
        *) return 1 ;;
    esac
    # Keep legacy opaque credentials, but reject empty or truncated JSON
    # without exposing the payload to diagnostics or a process argument.
    if [[ "$value" != *[![:space:]]* ]] ||
       { [[ "$value" =~ '^[[:space:]]*[\[{]' ]] &&
         ! jq -es 'length == 1 and (.[0] | type == "object" and length > 0)' \
            <<< "$value" >/dev/null 2>&1; }; then
        print -u2 "Empty or invalid saved credential. Verify the login before continuing."
        return 1
    fi
    print -rn -- "$value"
}

write_secret() {
    local service="$1" file="$2" secret="$3"
    [[ -n "$secret" ]] || return 1
    case "$platform" in
        macos)
            security add-generic-password -U -s "$service" -a "$USER" -w "$secret" 2>/dev/null || {
                print -u2 "Cannot write macOS Keychain."
                return 1
            } ;;
        linux|wsl)
            mkdir -p "${file:h}" || return 1
            atomic_write "$file" "$secret" ;;
        *) return 1 ;;
    esac
}

read_credentials() {
    read_secret "Claude Code-credentials" "$HOME/.claude/.credentials.json"
}

write_credentials() {
    write_secret "Claude Code-credentials" "$HOME/.claude/.credentials.json" "$1"
}

read_account_credentials() {
    read_secret "Claude Code-Account-$1-$2" "$BACKUP_DIR/credentials/.claude-credentials-$1-$2.json"
}

write_account_credentials() {
    local stored
    write_secret "Claude Code-Account-$1-$2" "$BACKUP_DIR/credentials/.claude-credentials-$1-$2.json" "$3" ||
        fail "Cannot save credential backup for Account-$1"
    stored=$(read_account_credentials "$1" "$2") || fail "Cannot read back credential backup"
    [[ "$stored" == "$3" ]] || fail "Credential backup verification failed for Account-$1"
}

delete_secret() {
    local rc
    case "$platform" in
        macos)
            security delete-generic-password -s "$1" 2>/dev/null || {
                rc=$?
                (( rc == 44 )) || return 1
            } ;;
        linux|wsl) rm -f "$2" ;;
        *) return 1 ;;
    esac
}

# Read account config from backup
read_account_config() {
    local account_num="$1"
    local email="$2"
    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    safe_file "$config_file" || return 1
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

    local snapshot
    snapshot=$(jq -ce 'select(.oauthAccount | type == "object") | {oauthAccount}' <<< "$config")
    write_json "$config_file" "$snapshot"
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
    check_live_config
    if [[ -z "$current_number" ]]; then
        local existing staged
        existing=$(read_account_credentials "$account_num" "$current_email") ||
            fail "Cannot verify new backup location"
        [[ -z "$existing" && ! -e "$BACKUP_DIR/configs/.claude-config-$account_num-$current_email.json" ]] ||
            fail "Found an unindexed backup. Refusing to overwrite it."
        staged=$(jq --arg n "$account_num" '.pendingAccount = $n' <<< "$updated_sequence")
        write_json "$SEQUENCE_FILE" "$staged" || fail "Cannot reserve new account"
    fi
    write_account_config "$account_num" "$current_email" "$current_config"
    write_account_credentials "$account_num" "$current_email" "$current_creds"
    write_json "$SEQUENCE_FILE" "$updated_sequence" || fail "Cannot finish saving account. Run ccswitch --recover."
    current_number="$account_num"
    print -r -- "Saved Account $account_num: $current_email"
}

# Remove account
cmd_remove_account() {
    local account_num email index_before
    index_before=$(cat "$SEQUENCE_FILE")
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

    safe_directory "$BACKUP_DIR" && safe_directory "$BACKUP_DIR/configs" &&
        safe_directory "$BACKUP_DIR/credentials" &&
        [[ "$(<"$SEQUENCE_FILE")" == "$index_before" ]] || fail "Account store changed during confirmation"
    # Reserve the change before deleting anything. The credential store is
    # the source of truth if an interruption leaves the index in progress.
    local staged
    staged=$(jq --arg n "$account_num" '.pendingAccount = $n' <<< "$index_before")
    write_json "$SEQUENCE_FILE" "$staged" || fail "Cannot reserve account removal"
    if ! delete_secret "Claude Code-Account-${account_num}-${email}" \
        "$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"; then
        write_json "$SEQUENCE_FILE" "$index_before" || fail "Run ccswitch --recover"
        fail "Credential deletion failed. Account retained."
    fi
    finish_removal "$account_num" "$email"
}

finish_removal() {
    local account_num="$1" email="$2"
    rm -f "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json" ||
        fail "Could not remove snapshot. Run ccswitch --recover."

    local updated_sequence
    updated_sequence=$(jq --arg num "$account_num" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        del(.accounts[$num], .pendingAccount) |
        if .activeAccountNumber == ($num | tonumber) then .activeAccountNumber = null else . end |
        .sequence = (.sequence | map(select(. != ($num | tonumber)))) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")

    write_json "$SEQUENCE_FILE" "$updated_sequence" || fail "Cannot finalize removal. Run ccswitch --recover."
    print -r -- "Account-$account_num ($email) has been removed"
}

recover_account() {
    local num="$1" email stored saved updated
    email=$(jq -er --arg n "$num" '.accounts[$n].email' "$SEQUENCE_FILE")
    validate_email_path "$email"
    stored=$(read_account_credentials "$num" "$email") || fail "Cannot verify stored credential"
    if [[ -z "$stored" ]]; then
        finish_removal "$num" "$email"
        return
    fi
    saved=$(read_account_config "$num" "$email") || fail "Cannot read account snapshot"
    [[ -n "$saved" ]] || fail "Missing snapshot. Stored credentials left untouched."
    validate_snapshot "$num" "$saved"
    updated=$(jq 'del(.pendingAccount)' "$SEQUENCE_FILE")
    write_json "$SEQUENCE_FILE" "$updated"
    print "Retained Account-$num with its stored credentials."
}

cmd_list() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        [[ -n "${lock_fd:-}" ]] || fail "Account index changed. Retry."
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

validate_snapshot() {
    # Validate before touching the live login. Older accounts lack organizationUuid.
    jq -e --arg num "$1" --slurpfile index "$SEQUENCE_FILE" '
        .oauthAccount as $oauth | $index[0].accounts[$num] |
        .email == $oauth.emailAddress and
        ((.uuid == null or .uuid == "null") or .uuid == ($oauth.accountUuid // "")) and
        (.organizationUuid == null or .organizationUuid == ($oauth.organizationUuid // ""))
    ' <<< "$2" >/dev/null || fail "Invalid login backup for Account-$1"
}

# The caller supplies local email, creds, saved, merged and updated variables.
load_target() {
    local target="$1"
    email=$(jq -er --arg num "$target" '.accounts[$num].email' "$SEQUENCE_FILE")
    validate_email_path "$email"
    creds=$(read_account_credentials "$target" "$email")
    saved=$(read_account_config "$target" "$email")
    [[ -n "$creds" && -n "$saved" ]] || fail "Missing backup data for Account-$target"
    validate_snapshot "$target" "$saved"
    merged=$(jq -es 'if length != 2 then error("Invalid backup") else . end |
        .[0].oauthAccount = .[1].oauthAccount | .[0]' <<< "$current_config
$saved")
}

prepare_index() {
    local target="$1"
    updated=$(jq --arg num "$target" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .activeAccountNumber = ($num | tonumber) | .lastUpdated = $now
    ' "$SEQUENCE_FILE")
}

config_unchanged() {
    safe_file "$config_file" || return 1
    if (( had_config )); then
        [[ -f "$config_file" && "$(<"$config_file")" == "$current_config" ]]
    else
        [[ ! -e "$config_file" ]]
    fi
}

check_live_config() {
    config_unchanged || fail "Claude configuration changed. Retry."
}

verify_live() {
    local actual
    actual=$(read_credentials) && [[ "$actual" == "$1" ]]
}

rollback_switch() {
    local live
    live=$(read_credentials) || return 1
    if [[ "$live" != "$previous" ]]; then
        [[ "$live" == "$creds" ]] || return 1
        if [[ -n "$previous" ]]; then
            write_credentials "$previous" || return 1
        else
            delete_secret "Claude Code-credentials" "$HOME/.claude/.credentials.json" || return 1
        fi
        verify_live "$previous" || return 1
    fi
    if (( had_config )) && [[ ! -f "$config_file" ]]; then
        return 1
    fi
    if ! config_unchanged; then
        safe_file "$config_file" || return 1
        [[ "$(<"$config_file")" == "$merged" ]] || return 1
        if (( had_config )); then
            write_json "$config_file" "$current_config" || return 1
        else
            rm -f "$config_file" || return 1
        fi
    fi
    return 0
}

# Reconcile metadata with the exact credential still in the native store.
# Never guess based on email or replace a third login during recovery.
cmd_recover() {
    [[ -f "$PENDING" ]] || fail "No pending switch"
    local from to live target="" num email creds saved merged updated
    jq -es 'length == 1 and (.[0] |
        (.from | test("^([1-9][0-9]*)?$")) and (.to | test("^[1-9][0-9]*$")) and
        .from != .to)' "$PENDING" >/dev/null || fail "Invalid recovery marker"
    from=$(jq -r .from "$PENDING")
    to=$(jq -r .to "$PENDING")
    live=$(read_credentials) || fail "Cannot check live credentials"
    if [[ -z "$from$current_email$live" ]]; then
        rm -f "$PENDING"
        print "No login was activated."
        return
    fi
    if [[ -n "$current_email" && ( -z "$current_number" ||
          ( "$current_number" != "$from" && "$current_number" != "$to" ) ) ]]; then
        fail "Unrelated login detected. Recovery stopped."
    fi
    for num in "$from" "$to"; do
        [[ -n "$num" ]] || continue
        email=$(jq -er --arg num "$num" '.accounts[$num].email' "$SEQUENCE_FILE")
        validate_email_path "$email"
        creds=$(read_account_credentials "$num" "$email") || fail "Cannot check backup"
        if [[ -n "$live" && "$live" == "$creds" ]]; then
            [[ -z "$target" ]] || fail "Ambiguous credentials. Recovery stopped."
            target="$num"
        fi
    done
    [[ -n "$target" ]] || fail "Live credential does not match either backup. No changes made."
    load_target "$target"
    prepare_index "$target"
    [[ "$creds" == "$live" ]] && verify_live "$live" || fail "Login changed. Recovery stopped."
    check_live_config
    write_json "$config_file" "$merged"
    write_json "$SEQUENCE_FILE" "$updated"
    rm -f "$PENDING"
    print "Recovered Account-$target. Verify the organization with /status."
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
    local email creds saved merged updated previous
    previous=$(read_credentials) || fail "Cannot back up the live login. Switch cancelled."
    if [[ -n "$current_email" && -z "$previous" ]]; then
        fail "Live credentials missing. Verify the default Claude login before switching."
    fi
    if [[ -z "$current_email" && -n "$previous" ]]; then
        fail "Live credentials have no matching Claude account. Verify your login."
    fi
    if [[ "$target" == "$current_number" ]]; then
        print "Account-$target is already active."
        return
    fi

    load_target "$target"
    check_live_config
    if [[ -n "$current_email" && -z "$current_number" ]]; then
        cmd_add_account
    elif [[ -n "$current_number" && -n "$previous" ]]; then
        write_account_credentials "$current_number" "$current_email" "$previous"
        write_account_config "$current_number" "$current_email" "$current_config"
    fi
    prepare_index "$target"
    # Record only account numbers. A killed process may leave any of the
    # three stores ahead of the others. No subsequent switch may snapshot
    # such a mixed state under the wrong identity.
    local marker latest
    marker=$(jq -n --arg from "$current_number" --arg to "$target" '{from:$from,to:$to}')
    latest=$(read_credentials) || fail "Cannot recheck active credentials"
    [[ "$latest" == "$previous" ]] || fail "Login changed during switch. Retry."
    check_live_config
    write_json "$PENDING" "$marker"
    print -u2 "Changing shared Claude authentication may affect other active sessions."
    if ! write_credentials "$creds" || ! verify_live "$creds" ||
       ! config_unchanged || ! write_json "$config_file" "$merged" ||
       ! write_json "$SEQUENCE_FILE" "$updated"; then
        if rollback_switch; then
            rm -f "$PENDING"
            fail "Switch failed. Previous login preserved."
        fi
        fail "Switch incomplete. Close Claude and run ccswitch --recover."
    fi
    rm -f "$PENDING"
    print -r -- "Switched to Account-$target ($email)"
    current_number="$target"
    cmd_list
    print "Restart Claude Code and verify your account and organization with /status."
}

check_private() {
    local -A info
    [[ -e "$1" ]] || return 0
    zmodload zsh/stat || fail "Zsh stat module unavailable"
    zstat -H info "$1" || fail "Cannot inspect permissions"
    (( (info[mode] & 63) == 0 )) || fail "Restrict group and other permissions on $1"
}

doctor_profiles() (
    local base="$HOME/.ccswitch/$1" entry
    profile_command check-bindings "$1"
    check_private "$HOME/.ccswitch"
    check_private "$base"
    check_private "$base/.profiles"
    for entry in "$base"/*(N); do
        [[ ! -L "$entry" ]] || fail "Symlink found in $1 profiles"
        if [[ -d "$entry" ]]; then check_private "$entry"; fi
    done
)

# Run read-only validation in a subshell so an unsafe path is reported
# without skipping the remaining independent checks.
doctor_shared() (
    local action=doctor pending_account="" config_file current_config="{}" had_config=0
    local current_email="" current_number="" current_org="" current_uuid=""
    local num email saved
    prepare_store
    check_private "$BACKUP_DIR"
    check_private "$BACKUP_DIR/configs"
    check_private "$BACKUP_DIR/credentials"
    check_private "$SEQUENCE_FILE"
    load_login
    [[ -f "$SEQUENCE_FILE" ]] || return 0
    for num in $(jq -r '.sequence[]' "$SEQUENCE_FILE"); do
        email=$(jq -r --arg n "$num" '.accounts[$n].email' "$SEQUENCE_FILE")
        saved=$(read_account_config "$num" "$email") || fail "Cannot read snapshot $num"
        [[ -n "$saved" ]] || fail "Missing snapshot $num"
        validate_snapshot "$num" "$saved"
        check_private "$BACKUP_DIR/configs/.claude-config-$num-$email.json"
        if [[ "$platform" != macos ]]; then
            local file="$BACKUP_DIR/credentials/.claude-credentials-$num-$email.json"
            safe_file "$file" && [[ -s "$file" ]] || fail "Missing or unsafe credentials for account $num"
            check_private "$file"
        fi
    done
)

doctor() {
    local platform provider result=0 cmd
    platform=$(detect_platform)
    zmodload zsh/stat || fail "Zsh stat module unavailable"
    print -r -- "CC Switch $CC_VERSION  Zsh $ZSH_VERSION  $platform"
    for cmd in jq claude codex; do
        if whence -p "$cmd" >/dev/null; then
            print -r -- "OK  $cmd found"
        else
            print -r -- "WARN  $cmd missing"
        fi
    done
    if ! zmodload zsh/system; then
        print "FAIL  zsh/system unavailable"
        result=1
    fi
    if [[ "$platform" == macos ]] && ! whence -p security >/dev/null; then
        print "FAIL  security missing"
        result=1
    fi
    for provider in claude codex; do
        warn_overrides "$provider"
        if doctor_profiles "$provider"; then
            print -r -- "OK  $provider profile metadata"
        else
            print -r -- "FAIL  $provider profile metadata"
            result=1
        fi
    done
    if ! whence -p jq >/dev/null; then
        print "SKIP  shared account checks require jq"
        [[ ! -e "$SEQUENCE_FILE" && ! -e "$PENDING" ]] || result=1
    elif doctor_shared; then
        print "OK  shared account files (Keychain not queried)"
    else
        print "FAIL  shared account files"
        result=1
    fi
    return "$result"
}

completion_zsh() {
    cat <<'COMPLETION'
# Load after compinit with: source <(ccswitch completion zsh)
_ccswitch() {
    emulate -L zsh
    local -a choices
    local provider
    case "$CURRENT:${words[2]}:${words[3]-}" in
        2:*) choices=(launch profile bind bindings unbind status doctor switch completion --list --switch
            --switch-to --add-account --remove-account --recover --help --version) ;;
        3:profile:*) choices=(add remove list default alias unalias) ;;
        3:completion:*) choices=(zsh) ;;
        3:(launch|status|bind|bindings|unbind):*|4:profile:(add|remove|default|alias|unalias)) choices=(claude codex) ;;
        5:bind:*|4:unbind:*) _directories; return ;;
        4:(launch|status|bind):*|5:profile:(remove|default|alias|unalias))
            provider="${words[CURRENT-1]}"
            [[ "$provider" == claude || "$provider" == codex ]] || return 1
            choices=("${(@f)$(ccswitch __choices "$provider" "$words[3]" 2>/dev/null)}")
            [[ "$words[2]" != launch ]] || choices+=(--auto --pick --default)
            [[ "$words[2]" != bind ]] || choices+=(--deny)
            [[ "$words[3]" != default ]] || choices+=(--clear) ;;
        3:(switch|--switch-to|--remove-account):*)
            choices=("${(@f)$(ccswitch __accounts 2>/dev/null)}")
            [[ "$words[2]" != switch ]] || choices+=(list) ;;
        *) return 1 ;;
    esac
    compadd -- "${choices[@]}"
}
compdef _ccswitch ccswitch
COMPLETION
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
  ccswitch profile default <provider> [name|--clear]
  ccswitch profile alias <provider> <name> <alias>
  ccswitch profile unalias <provider> <alias>
  ccswitch bind <provider> <profile|--deny> [directory]   Defaults to the current directory
  ccswitch unbind <provider> <directory>
  ccswitch bindings [provider]
  ccswitch launch <claude|codex> [name|--auto|--pick|--default] [native arguments...]
  ccswitch status [provider [name]]
  ccswitch doctor
  ccswitch completion zsh
  ccswitch --version
  ccswitch --recover                         Recover an interrupted account change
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
        --version) print -r -- "ccswitch $CC_VERSION"; return ;;
        doctor) (( $# == 1 )) || fail "Usage: ccswitch doctor"; doctor; return ;;
        completion)
            [[ $# == 2 && "${2:-}" == zsh ]] || fail "Usage: ccswitch completion zsh"
            completion_zsh; return ;;
        __choices) profile_command choices "${2:-}" "${3:-}"; return ;;
        __accounts)
            safe_directory "$BACKUP_DIR" && safe_file "$SEQUENCE_FILE" && [[ -f "$SEQUENCE_FILE" ]] || return 1
            jq -r '.accounts | to_entries[] | (.key, .value.alias // empty, .value.email) |
                strings | select(test("^[a-zA-Z0-9_.+@-]+$"))' "$SEQUENCE_FILE"; return ;;
        launch|status|bind|unbind|bindings) profile_command "$@"; return ;;
        profile)
            shift
            case "${1:-}" in
                list|add|remove|default|alias|unalias) profile_command "$@" ;;
                *) fail "Expected profile list, add or remove" ;;
            esac
            return ;;
        switch|--switch|--switch-to|--recover|--list|--add-account|--remove-account) shift ;;
        *) fail "Unknown command: $action (see --help)" ;;
    esac

    umask 077
    check_dependencies
    local platform
    platform=$(detect_platform)
    local current_email="" current_number="" current_uuid="" current_org=""
    local current_config="{}" config_file had_config=0
    (( $# <= 1 )) || fail "Too many arguments (see --help)"
    if [[ "$action" == switch && "${1:-}" == list ]]; then
        action=--list
    fi
    local lock_fd pending_account=""
    prepare_store
    if [[ -n "$pending_account" && "$action" == --recover ]]; then
        (( $# == 0 )) || fail "Usage: ccswitch --recover"
        recover_account "$pending_account"
        return
    fi
    load_login
    case "$action" in
        --add-account) cmd_add_account "$@" ;;
        --recover)
            (( $# == 0 )) || fail "Usage: ccswitch --recover"
            cmd_recover ;;
        --list)
            [[ ! -e "$PENDING" && -z "$pending_account" ]] || current_number=""
            cmd_list ;;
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
