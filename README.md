# CC Switch

A lightweight CLI utility for switching Claude accounts and launching isolated Claude Code and Codex CLI profiles.

| Operation | What changes | When to use it |
| --- | --- | --- |
| `ccswitch switch team` | Replaces the shared Claude login and leaves the CLI closed | You want to keep using your default Claude settings and history |
| `ccswitch launch claude team` | Starts Claude with a separate configuration directory | You want different logins open at the same time |
| `ccswitch launch codex work` | Starts Codex with a separate home directory | You want separate personal and work sessions in the same checkout |

Account aliases and profile names are independent. Adding an account never populates a profile.

## Installation and migration

Use Zsh (the bundled macOS shell works) and install the CLIs you plan to launch on your PATH.
Shared Claude account commands also require `jq` (`brew install jq` on macOS or
`sudo apt install zsh jq` on Ubuntu/Debian and WSL).

### Install or upgrade

For a first install, clone the repository and run the installer as your user.

```zsh
git clone https://github.com/gogrinimish/cc-account-switcher.git
cd cc-account-switcher
./install.sh
```

**Open a new Zsh terminal**, run `ccswitch --help`, then type `ccswitch lau`
and press Tab. It should complete to `ccswitch launch`.

For an existing checkout on `main`, run these commands from the repository
root, then open a new terminal.

```zsh
git pull --ff-only
./install.sh
```

The installer copies the current checkout's script to `~/.local/bin/ccswitch`
and writes `~/.local/share/ccswitch/init.zsh`. It adds one line to the end of
`~/.zshrc` (or `$ZDOTDIR/.zshrc` when exported) to load that file. The file
puts `~/.local/bin` first on PATH and enables Tab completion, reusing your
shell's completion system if it is already active. The installer backs up
an existing startup file before changing it and prints the backup path.
Running it again refreshes the installed files without duplicating the line.

If you manage your own dotfiles or use a symlinked `.zshrc`, run
`./install.sh --no-zshrc` and add the line it prints after your shell
framework. You can also run `./ccswitch.sh --help` directly from a checkout.

### Migrating existing accounts

Keep `~/.claude-switch-backup/` and existing Keychain
entries in place. Old account numbers, sequence order and backup names still
work. No credentials are migrated to launch profiles. To label an existing login,
verify the active organization in Claude, close Claude and run `ccswitch --add-account team`.

## Launch with native authentication

Create profiles once. Choose names starting with a letter or digit, followed by
letters, digits, underscores or hyphens. Use the exact spelling shown by `profile list`.

```zsh
ccswitch profile add claude personal
ccswitch profile add claude team
ccswitch profile add claude enterprise
ccswitch profile add codex personal
ccswitch profile add codex work
ccswitch profile list
```

Each new directory starts empty with owner-only access. Launch uses
`CLAUDE_CONFIG_DIR=$HOME/.ccswitch/claude/<name>` for Claude and
`CODEX_HOME=$HOME/.ccswitch/codex/<name>` for Codex. It sets the selected
variable only for the launched process. It never copies credentials, MCP
configuration, or settings from another profile or edits the default login.

```zsh
ccswitch launch claude personal
ccswitch launch claude team
ccswitch launch claude enterprise
ccswitch launch codex personal login
ccswitch launch codex work login
ccswitch launch codex work
```

Follow the native login prompts in each profile. For Claude, use `/login` if
needed and choose the intended organization through the approved sign-in flow.
Follow any SSO or device requirements. Check `/status` before working.

Everything after the profile is passed directly to the CLI. Launch uses
`exec`, preserving the working directory, terminal, signals and exit status.
A missing executable returns 127.

```zsh
ccswitch launch claude enterprise --resume
ccswitch launch claude enterprise --resume "session-id"
ccswitch launch claude enterprise --continue
ccswitch launch claude enterprise --model opus
ccswitch launch claude enterprise update
ccswitch launch codex work resume --last
ccswitch launch codex personal --help
ccswitch launch codex work exec "Review this code"
```

Native commands retain their normal side effects. For example, an update can
change a shared CLI installation.

### Choose a profile by directory

Bind a project or parent directory once. Omit the directory to bind the
current folder. Use a launch profile or alias from `ccswitch profile list`.
Shared Claude logins from `ccswitch switch list` are separate. If you only
have a shared login, create a profile with `ccswitch profile add claude team`
and sign in through Claude on first launch.

```zsh
# From the project folder
ccswitch bind claude team
ccswitch bindings claude
ccswitch launch claude
```

The binding applies to `ccswitch launch` in this folder and its subfolders.
Running `claude` or `codex` directly bypasses CC Switch. Each provider has
its own mappings. You can also specify directories explicitly.

```zsh
ccswitch bind codex personal "$HOME/PersonalProjects"
ccswitch bind claude team "$HOME/PersonalProjects/client"
ccswitch bind codex --deny "$HOME/Work"
ccswitch bindings
ccswitch bindings codex

cd "$HOME/PersonalProjects"
ccswitch launch codex                       # uses personal
ccswitch launch codex --auto resume --last  # require a match and forward arguments
ccswitch launch codex --pick                # choose a profile explicitly

# Replace a block when the work profile is ready, or remove a binding
ccswitch bind codex work "$HOME/Work"
ccswitch unbind codex "$HOME/Work"
```

- The most specific matching directory wins. Paths are resolved physically,
  so a symlink to a different project follows the destination. A binding
  applies to the launch directory, even if native arguments later change it.
- When a provider has bindings, an unmatched directory opens the picker in
  a terminal. It never silently selects a default. `--auto` requires a
  matching binding and never prompts.
- A `--deny` binding stops automatic selection, including the picker fallback.
  A more specific binding can override it. Explicit names, `--pick` and
  `--default` still work. Unbinding a directory can expose a parent binding.
- These rules apply only to CC Switch. Direct `codex` and `claude` commands
  bypass them. No provider shell functions or project files are required.

CC Switch stores each provider's bindings in `~/.ccswitch/<provider>/.bindings`.
Aliases resolve to the profile's original name when binding. Repeating
`bind` on the same directory replaces its mapping. Unbind a profile's
directories before removing it. Use the stored absolute path to unbind a
directory that has moved. `ccswitch doctor` checks for stale mappings.

### Defaults, aliases and interactive selection

For providers without bindings, `ccswitch launch claude` and
`ccswitch launch codex` use the saved default. With no default, a numbered
menu opens in a terminal.
Press Enter to cancel. A noninteractive launch with no selection fails
without consuming stdin. Use an explicit name or `--default` in scripts.

```zsh
ccswitch profile alias claude enterprise corp
ccswitch launch claude corp --resume
ccswitch profile default claude corp
ccswitch profile default codex work
ccswitch profile list
ccswitch launch claude
ccswitch launch codex --default exec "Review this code"
ccswitch launch claude --pick --continue
ccswitch profile default claude          # show the current default
ccswitch profile default claude --clear
ccswitch profile unalias claude corp
```

`--pick` always opens the menu. Everything after a name, alias, `--auto`, `--pick` or
`--default` goes to the CLI. Defaults only affect `ccswitch launch`. Running
`claude` or `codex` directly still uses the CLI's ordinary configuration.

Each provider keeps its aliases and default in a private `.profiles` file
beside its profile directories. Aliases use the same naming rules as profiles.
Use the original directory name to add an alias or remove a profile. Multiple
aliases can refer to a profile. To change an alias, add the new one and
remove the old one. This keeps the directory, Keychain path and history intact.
The default refers to the directory and survives alias removal. Deleting a
profile also clears its aliases and default. If a directory is moved outside
CC Switch, remove stale aliases and clear its default before reusing the name.

### Status and diagnostics

```zsh
ccswitch --version
ccswitch status                  # all launch profiles
ccswitch status claude           # one provider
ccswitch status codex work       # one profile or alias
ccswitch doctor
```

Status runs [Claude's `auth status`](https://code.claude.com/docs/en/cli-reference)
or [Codex's `login status`](https://developers.openai.com/codex/cli/reference/)
inside each selected profile. This can invoke the native credential store.
It suppresses raw CLI output. With jq, it checks Claude's login JSON and
configuration directory when reported and displays the organization if available.
Codex reports login presence. A positive result does not verify server access,
billing, remaining quota or organization membership. An inherited credential
can affect the result. The command reports individual failures in its output.
Use `ccswitch switch list` for shared Claude accounts.

Doctor checks CLI availability, Zsh support, profile mappings, permissions,
the shared index, snapshots, file-backed credential presence and pending
operations. It does not launch providers, query Keychain or change settings.
Missing optional CLIs produce warnings. Failed checks return a nonzero status.
An empty installation needs no setup before running doctor.

### Zsh tab completion

The [installer](#install-or-upgrade) sets up completion automatically.
If Tab does nothing or a new command is missing, check the active shell.

```zsh
whence -va ccswitch
print -r -- "${_comps[ccswitch]-missing}"
```

With the installer, the first result should point to `~/.local/bin/ccswitch`
and the second should print `_ccswitch`. An old alias or shell function can
take precedence. If you are moving to the installed copy, remove the old
`ccswitch` alias or function and any manual `source <(ccswitch completion zsh)`
line from your startup file. Keep the installer line after your shell
framework and open a new terminal. If you prefer a checkout function,
keep it and load `source <(ccswitch completion zsh)` after `compinit`.

Type `ccswitch lau` and press Tab. Completion suggests commands, providers,
binding directories, applicable profile names and aliases, and shared account selectors. It reads local metadata only. It stops at the
provider's native arguments.

### Remove a profile

Close sessions and use the profile's native logout first if you want to clear
stored credentials (`/logout` in Claude or `ccswitch launch codex work logout`).
Back up anything you want to keep. `ccswitch profile remove codex work`
permanently deletes that directory, including local history and settings,
only after you enter `y` or `Y`. Removal leaves external credential stores
alone. Reusing a profile path may find an earlier Keychain entry.

### Isolation and macOS Keychain

- [Claude's authentication guide](https://code.claude.com/docs/en/authentication#credential-management)
  documents separate macOS Keychain entries per `CLAUDE_CONFIG_DIR`. Linux
  and macOS file fallback use a credentials file under that directory.
  Older versions may behave differently.
- [Codex local state and history](https://developers.openai.com/codex/config-advanced/)
  follow `CODEX_HOME`. [Codex authentication](https://developers.openai.com/codex/auth/)
  can use a file or an OS credential store. The current
  [direct keyring implementation](https://github.com/openai/codex/blob/main/codex-rs/login/src/auth/storage.rs)
  derives its key from the canonical home path. Other versions and backends can differ.
- Profiles separate CLI state within one OS account. They share the checkout,
  project configuration, shell environment, browser sign-in, and access to OS
  services. Environment credentials, credential helpers, MCP servers, project
  settings and native overrides can select shared resources. Check these before
  use. Launch warns on stderr about common inherited authentication and routing
  variables, showing only their names. The CLI still receives those variables.
  CC Switch does not strip managed settings or override Enterprise policy.
  Use your organization's required environment for confidential work.

## Switch the shared Claude account

**Changing authentication may affect every active session sharing the default
configuration.** Close those sessions first. Run one switch at a time. These
commands always target the default Claude locations, even if your shell sets
`CLAUDE_CONFIG_DIR`.

1. Sign in to the default Claude Code session. Verify the account and organization
   with `/status`, then exit and run `ccswitch --add-account team`.
2. Repeat using the other authorized login and `ccswitch --add-account enterprise`.
3. Switch, restart Claude manually, and verify `/status` again.

```zsh
ccswitch switch list                 # also --list
ccswitch switch                      # also --switch, rotates to the next account
ccswitch switch team                 # also --switch-to team
ccswitch --switch-to 2
ccswitch --switch-to user@example.com
ccswitch --add-account               # alias optional
ccswitch --remove-account team       # confirms before removing the backup
```

Aliases follow profile naming rules, must be unique and cannot be all digits
or `list`. Repeating `--add-account <alias>` updates the current login's label
and snapshot. Use a number or alias when an email matches multiple accounts.
Rotation saves an unmanaged active login first. Run switch again to rotate.

CC Switch compares email, account UUID and organization UUID from local
`oauthAccount` data, including older snapshots. It restores the saved credentials
and merges only `oauthAccount` into the current configuration. The active marker
reflects local metadata. **It cannot confirm server-side organization selection.**
If Claude exposes identical metadata for two organizations, aliases cannot
distinguish them. Use separate launch profiles and verify native login instead.
Expired or revoked credentials require native reauthentication. Follow managed
sign-in requirements and use launch if shared credential restoration is disallowed.

Shared mode retains the original `~/.claude/.claude.json` lookup with
`~/.claude.json` fallback. The index and snapshots live under
`~/.claude-switch-backup/`. New snapshots contain only `oauthAccount`.
Existing full snapshots remain readable and are reduced when next saved.
macOS shared mode uses the legacy
`Claude Code-credentials` Keychain service and numbered backup entries.
It does not manage macOS file-fallback logins. Linux/WSL uses
`~/.claude/.credentials.json` and protected backup files. Treat snapshots as
sensitive. Keep them private and out of version control.

### If switching fails

CC Switch uses the Zsh `zsh/system` module to lock shared account changes.
The OS releases the lock when the process exits. Leave the `.lock` file in
place. Claude itself does not participate in this lock. Close shared sessions
before switching. CC Switch rejects symlinks in shared account storage and
checks that the current user owns the files and directories it manages.

A denied credential read or failed backup verification stops the switch.
Unlock the Keychain or resolve file permissions before retrying. New file
writes use private temporary files and same-directory renames. Updating the
Keychain, Claude configuration and account index still takes separate steps.

If a write fails, CC Switch attempts to restore the previous login. An
interrupted switch or failed rollback can leave `pending-switch.json`, which
holds only the two account numbers. While it exists, shared changes are
blocked and the account list suppresses the active marker.

1. Close default Claude sessions. Avoid logging in again or changing credentials.
2. Run `ccswitch --recover`. It compares the live credential with the two saved
   backups. On a unique match it updates the configuration and index to match
   that login, which can be the previous or the requested account.
3. Run `ccswitch switch list`, then verify the organization in Claude with `/status`.

If credentials have changed or the match is ambiguous, recovery stops.
Keep the marker and backups private. Restore a known consistent backup if
available. Do not paste credentials into an issue or delete the marker to
force a switch. Isolated launch profiles remain usable during recovery.

An interrupted addition or confirmed removal uses a separate `pendingAccount`
field in `sequence.json`. Run `ccswitch --recover` after fixing any access
problem. It retains a complete backup if its credential and matching snapshot
are present. If the credential is absent, it drops the incomplete record.
It leaves the live login alone. A failed removal that retained the account
can be retried with `--remove-account`.

## Verification

Run `/bin/zsh tests/run.zsh` with jq installed. Tests use a temporary home,
mock provider commands and a fake Keychain. They exercise denied reads,
competing writers, failed replacements, failed rollback and a forced exit
between credential activation and configuration replacement. The suite
also tests a terminal picker with `zsh/zpty`, profile metadata failures,
redacted status responses, doctor checks and completion candidates.
It also tests repeat installation, startup file backups and real Tab
completion in a fresh interactive Zsh with a temporary home.

For a live check, record your default identities first. Open two terminals in
the same checkout. Launch Claude team and enterprise separately, sign in with
the intended organizations and compare `/status` and `--resume` histories
after reopening both. Repeat with Codex personal and work using `/status`
and `resume`. Verify the default CLIs still show their original logins. Stop
if a profile unexpectedly inherits another identity or history.

## License

[MIT](LICENSE)
