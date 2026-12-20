# cc-switch

Save several Claude accounts under short names and switch a running Claude Code session
between them with `/switch`, for example when your personal plan runs out of usage and
you want to carry on with your work one.

```
> /switch
Switch Claude account  (↑/↓ or 1-2, Enter to switch, Esc to keep the current one)
  1. personal     you@example.com  (current)
› 2. work         you@company.com
```

The session closes, the login is swapped, and the same conversation reopens in the same
terminal pane under the other account. Every account stays logged in: no `/logout` and
`/login` round trips, and no separate config folders.

## How it works

Claude Code keeps one login: a token in the macOS Keychain (`~/.claude/.credentials.json`
on Linux) and the account's profile in `~/.claude.json`. cc-switch:

1. **Saves** each login under a name you choose: in the Keychain (service `cc-switch`) on
   macOS, or in `~/.config/cc-switch/secrets/` with mode 600 on Linux.
2. **Switches** by closing Claude Code, putting the chosen account's token and profile in
   place, and running `claude --resume <session>` in the shell that started it.

Only the Claude account login changes. Sessions, history, settings, `CLAUDE.md`, MCP
servers and their logins, plugins and skills stay exactly as they are, so there is nothing
to link or copy between accounts.

`/switch` runs as a local command before anything is sent to the model, so it works even
after an account has hit its usage limit.

## Install

```sh
claude plugin marketplace add advtszn/cc-switch
claude plugin install cc-switch@cc-switch
```

Requires `jq`, and on macOS the built-in `security` and `xxd` tools.

## Set up your accounts

In Claude Code, save the account you are logged in to, then log in to the next one and
save it too:

```
/switch save personal
/login                     ← sign in with your other account
/switch save work
```

## Use

| Command | What it does |
|---|---|
| `/switch` | Open the account picker, then resume this session with the chosen account |
| `/switch NAME` | Switch straight to NAME |
| `/switch save NAME` | Save the account you're logged in to as NAME (also renames it) |
| `/switch list` | List saved accounts; `*` marks the active one |
| `/switch rm NAME` | Forget a saved account |

The active account is shown at the right of the prompt footer, as `account: NAME`, in every
session (it follows a switch within about 30 seconds).

In the picker: ↑/↓ (or j/k) and Enter, a number key to pick directly, Esc to resume with
the current account unchanged.

The same commands work from a shell with `bash path/to/cc-switch.sh …`, plus
`use NAME` to swap the login while Claude Code is closed.

## Terminals

Reopening the session automatically needs a terminal that can type into a pane:

- [Rex](https://rex.sh) (`REX_BLOCK`)
- tmux (`TMUX_PANE`)
- WezTerm (`WEZTERM_PANE`)

In any other terminal, `/switch` prints the command to run (and copies it on macOS and
Wayland): exit Claude Code and paste it. The picker then opens in your shell.

Start Claude Code from a shell. If a pane runs `claude` directly, the pane closes along
with it and there is no shell to type into.

## Things to know

- **The switch applies to every Claude Code session on the machine.** Claude Code re-reads
  the saved login at least every 30 seconds, so other open sessions start using the new
  account on their next request. They don't switch it back: before renewing a token,
  Claude Code re-reads the saved login and adopts it if it changed. The picker says how
  many other sessions are open. (Their `/status` may show the old email until they restart.)
- **Switching waits for token renewals.** cc-switch holds the same lock Claude Code takes
  while renewing (`~/.claude.lock`), so a renewal in another session can't land in the
  middle of a switch.
- **Two accounts can't be active at the same time.** For that, run one of them with its own
  `CLAUDE_CONFIG_DIR` instead.
- **Tokens stay fresh.** Before switching away, cc-switch saves the active login's
  current tokens, since Claude Code rotates them.
- **Unsaved logins are kept.** If you switch away from an account you never saved, it is
  saved under a name made from its email.
- Switching mid-reply stops the reply. The conversation up to that point is kept.
- cc-switch manages the default config only, so it refuses to run with a custom
  `CLAUDE_CONFIG_DIR`.
- It relies on how Claude Code stores its login today. If that format changes, cc-switch
  stops with an error rather than writing anything.

## License

MIT
