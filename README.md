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

If you don't have a checkout yet, clone this repository:

```zsh
git clone https://github.com/gogrinimish/cc-account-switcher.git
cd cc-account-switcher
```

If you already have a checkout, use the script from the branch you want to test.
Run the commands below from the repository root. Do not download a script into
an existing checkout.

```zsh
/bin/zsh ./ccswitch.sh --help

# Optional installation as ccswitch
mkdir -p "$HOME/.local/bin"
install -m 755 ccswitch.sh "$HOME/.local/bin/ccswitch"
export PATH="$HOME/.local/bin:$PATH"
```

Keep the PATH line in `~/.zshrc` if needed. To upgrade, replace the script and
run `ccswitch --list`. Keep `~/.claude-switch-backup/` and existing Keychain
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
  use. CC Switch does not strip managed settings or override Enterprise policy.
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
`~/.claude.json` fallback. The sequence and full configuration snapshots live
under `~/.claude-switch-backup/`. macOS shared mode uses the legacy
`Claude Code-credentials` Keychain service and numbered backup entries.
It does not manage macOS file-fallback logins. Linux/WSL uses
`~/.claude/.credentials.json` and protected backup files. Treat snapshots as
sensitive. Keep them private and out of version control.

## Verification

Run `/bin/zsh tests/run.zsh` with jq installed. Tests use a temporary home,
mock provider commands and a fake Keychain.

For a live check, record your default identities first. Open two terminals in
the same checkout. Launch Claude team and enterprise separately, sign in with
the intended organizations and compare `/status` and `--resume` histories
after reopening both. Repeat with Codex personal and work using `/status`
and `resume`. Verify the default CLIs still show their original logins. Stop
if a profile unexpectedly inherits another identity or history.

## License

[MIT](LICENSE)
