#!/usr/bin/env bash
# cc-switch: save Claude Code logins under aliases and switch between them.
#
#   cc-switch save NAME            save the account you're logged in to as NAME
#   cc-switch list                 list saved accounts (* marks the active one)
#   cc-switch rm NAME              forget a saved account
#   cc-switch use NAME             make NAME the active login (Claude Code must be closed)
#   cc-switch pick SESSION [NAME]  choose an account (menu if no NAME); the caller then resumes
#   cc-switch skill SESSION [ARGS] entry point for the /switch command
#
# Saved logins live in the macOS Keychain (service "cc-switch"), or on Linux in
# ~/.config/cc-switch/secrets with mode 600. Only the Claude account login is switched:
# sessions, settings, MCP servers and their logins stay shared.

set -u

VERSION="0.3.0"
ME="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
STATE_DIR="${CC_SWITCH_STATE_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/cc-switch}"
INDEX="$STATE_DIR/index"            # NAME<TAB>ACCOUNT_UUID<TAB>EMAIL
LIVE_SERVICE="${CC_SWITCH_LIVE_SERVICE:-Claude Code-credentials}"
STORE_SERVICE="${CC_SWITCH_STORE_SERVICE:-cc-switch}"
CLAUDE_JSON="${CC_SWITCH_CLAUDE_JSON:-$HOME/.claude.json}"
CREDS_FILE="$HOME/.claude/.credentials.json"
# Claude Code takes this lock (among others) while renewing its token; holding it keeps a
# renewal in another session from overwriting the login while it is being swapped.
REFRESH_LOCK="${CC_SWITCH_LOCK:-$HOME/.claude.lock}"
STDIN_LIMIT=1900                     # bytes `security -i` accepts on one line, with margin

die() { echo "cc-switch: $*" >&2; exit 1; }
is_mac() { [ "$(uname -s)" = Darwin ]; }

preflight() {
  command -v jq >/dev/null || die "jq is required (brew install jq / apt install jq)."
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ "${CLAUDE_CONFIG_DIR%/}" != "$HOME/.claude" ]; then
    die "CLAUDE_CONFIG_DIR is set to $CLAUDE_CONFIG_DIR; cc-switch only manages the default config (~/.claude)."
  fi
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
  touch "$INDEX"
}

valid_name() {
  case "$1" in ""|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

# --- secret storage -----------------------------------------------------------

kc_account() { # the account name Claude Code uses for its own Keychain item
  security find-generic-password -s "$LIVE_SERVICE" 2>/dev/null |
    sed -n 's/^ *"acct"<blob>="\(.*\)"$/\1/p' | head -1
}

kc_read() { security find-generic-password -s "$1" -a "$2" -w 2>/dev/null; }

kc_write() { # service account data  (writes like Claude Code: stdin, argv when too long)
  local hex
  hex="$(printf '%s' "$3" | xxd -p | tr -d '\n')"
  if [ "${#3}" -le "$STDIN_LIMIT" ]; then
    printf 'add-generic-password -U -a "%s" -s "%s" -X "%s"\n' "$2" "$1" "$hex" |
      security -i >/dev/null 2>&1
  else
    security add-generic-password -U -a "$2" -s "$1" -X "$hex" >/dev/null 2>&1
  fi
  [ "$(kc_read "$1" "$2")" = "$3" ] || die "couldn't write the Keychain item '$1'."
}

write_file_600() { # path data
  local tmp
  mkdir -p "$(dirname "$1")"
  tmp="$(mktemp "$1.XXXXXX")" || exit 1
  chmod 600 "$tmp" && printf '%s' "$2" >"$tmp" && mv "$tmp" "$1"
}

live_read() {
  if is_mac; then kc_read "$LIVE_SERVICE" "$(kc_account)"; else cat "$CREDS_FILE" 2>/dev/null; fi
}

live_write() {
  if is_mac; then kc_write "$LIVE_SERVICE" "$(kc_account)" "$1"; else write_file_600 "$CREDS_FILE" "$1"; fi
}

store_read() {
  if is_mac; then kc_read "$STORE_SERVICE" "$1"; else cat "$STATE_DIR/secrets/$1.json" 2>/dev/null; fi
}

store_write() {
  if is_mac; then kc_write "$STORE_SERVICE" "$1" "$2"; else write_file_600 "$STATE_DIR/secrets/$1.json" "$2"; fi
}

store_delete() {
  if is_mac; then security delete-generic-password -s "$STORE_SERVICE" -a "$1" >/dev/null 2>&1
  else rm -f "$STATE_DIR/secrets/$1.json"; fi
}

# --- the live login -------------------------------------------------------------

# The live credentials JSON, checked to be in the plain format cc-switch understands.
live_creds() {
  local raw
  raw="$(live_read)"
  [ -n "$raw" ] || die "Claude Code isn't logged in. Run claude and /login first."
  printf '%s' "$raw" | jq -e '.claudeAiOauth.accessToken' >/dev/null 2>&1 ||
    die "Claude Code stored its login in a format cc-switch doesn't handle; nothing was changed."
  printf '%s' "$raw"
}

live_uuid() { live_creds | jq -r '.claudeAiOauth.accountUuid // empty'; }

# Snapshot of the live login: the token and the account profile from ~/.claude.json.
live_snapshot() {
  local creds profile
  creds="$(live_creds)" || exit 1
  profile="$(jq -c '.oauthAccount // null' "$CLAUDE_JSON" 2>/dev/null || echo null)"
  jq -nca --argjson c "$creds" --argjson p "$profile" '{claudeAiOauth: $c.claudeAiOauth, oauthAccount: $p}'
}

# --- index ----------------------------------------------------------------------

index_lookup() { awk -F'\t' -v n="$1" '$1==n' "$INDEX"; }
index_name_for_uuid() { awk -F'\t' -v u="$1" '$2==u{print $1; exit}' "$INDEX"; }

index_put() { # name uuid email
  local tmp
  tmp="$(mktemp "$INDEX.XXXXXX")" || exit 1
  # update in place so the menu order stays stable; drop other names for the same account
  awk -F'\t' -v OFS='\t' -v n="$1" -v u="$2" -v e="$3" '
    $1==n { if (!done) print n, u, e; done=1; next }
    $2==u { next }
    { print }
    END { if (!done) print n, u, e }' "$INDEX" >"$tmp"
  mv "$tmp" "$INDEX"
}

index_remove() {
  local tmp
  tmp="$(mktemp "$INDEX.XXXXXX")" || exit 1
  awk -F'\t' -v n="$1" '$1!=n' "$INDEX" >"$tmp" && mv "$tmp" "$INDEX"
}

# --- commands -------------------------------------------------------------------

cmd_save() {
  [ $# -eq 1 ] || die "usage: cc-switch save NAME"
  valid_name "$1" || die "names may use letters, digits, '.', '_' and '-'."
  local snap uuid email old
  snap="$(live_snapshot)" || exit 1
  uuid="$(printf '%s' "$snap" | jq -r '.claudeAiOauth.accountUuid // empty')"
  email="$(printf '%s' "$snap" | jq -r '.oauthAccount.emailAddress // "?"')"
  [ -n "$uuid" ] || die "the live login has no account ID; log in again with /login."
  old="$(index_name_for_uuid "$uuid")"
  if [ -n "$old" ] && [ "$old" != "$1" ]; then store_delete "$old"; fi
  store_write "$1" "$snap"
  index_put "$1" "$uuid" "$email"
  echo "Saved $email as '$1'."
}

cmd_list() {
  local cur
  cur="$(live_uuid 2>/dev/null)"
  [ -s "$INDEX" ] || { echo "No saved accounts. Log in, then: /switch save NAME"; return 0; }
  while IFS="$(printf '\t')" read -r name uuid email; do
    if [ "$uuid" = "$cur" ]; then printf '* %-12s %s\n' "$name" "$email"
    else printf '  %-12s %s\n' "$name" "$email"; fi
  done <"$INDEX"
  if [ -n "$cur" ] && [ -z "$(index_name_for_uuid "$cur")" ]; then
    echo "  (the active login isn't saved yet: /switch save NAME)"
  fi
}

cmd_rm() {
  [ $# -eq 1 ] || die "usage: cc-switch rm NAME"
  [ -n "$(index_lookup "$1")" ] || die "no saved account named '$1'."
  store_delete "$1"; index_remove "$1"
  echo "Removed '$1'. The active login wasn't changed."
}

# Keep the saved copy of the active account fresh (tokens rotate), or save it under a
# name made from its email so switching away never loses it.
refresh_current() {
  local snap uuid name email
  snap="$(live_snapshot 2>/dev/null)" || return 0
  uuid="$(printf '%s' "$snap" | jq -r '.claudeAiOauth.accountUuid // empty')"
  [ -n "$uuid" ] || return 0
  name="$(index_name_for_uuid "$uuid")"
  email="$(printf '%s' "$snap" | jq -r '.oauthAccount.emailAddress // "?"')"
  if [ -z "$name" ]; then
    name="$(printf '%s' "${email%%@*}" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-24)"
    valid_name "$name" || name="account"
    while [ -n "$(index_lookup "$name")" ]; do name="$name-2"; done
    echo "Saved the current login ($email) as '$name'."
  fi
  store_write "$name" "$snap"
  index_put "$name" "$uuid" "$email"
}

lock_refresh() {
  local i=0 age
  while ! mkdir "$REFRESH_LOCK" 2>/dev/null; do
    if is_mac; then age=$(( $(date +%s) - $(stat -f %m "$REFRESH_LOCK" 2>/dev/null || date +%s) ))
    else age=$(( $(date +%s) - $(stat -c %Y "$REFRESH_LOCK" 2>/dev/null || date +%s) )); fi
    [ "$age" -gt 60 ] && { rmdir "$REFRESH_LOCK" 2>/dev/null; continue; }   # stale, like Claude Code's rule
    i=$((i + 1)); [ "$i" -gt 50 ] && die "another Claude Code session is renewing its login; try again in a moment."
    sleep 0.2
  done
  trap 'rmdir "$REFRESH_LOCK" 2>/dev/null' EXIT
}

unlock_refresh() { rmdir "$REFRESH_LOCK" 2>/dev/null; trap - EXIT; }

# Other Claude Code processes on this machine (they pick up a switch within ~30 seconds).
other_sessions() {
  local p n=0
  for p in $(pgrep -x claude 2>/dev/null); do [ "$p" != "${CC_SWITCH_SELF_PID:-}" ] && n=$((n + 1)); done
  echo "$n"
}

cmd_use() {
  [ $# -eq 1 ] || die "usage: cc-switch use NAME"
  local saved live new profile tmp mode
  [ -n "$(index_lookup "$1")" ] || die "no saved account named '$1'. Saved: $(cut -f1 "$INDEX" | tr '\n' ' ')"
  lock_refresh
  refresh_current
  saved="$(store_read "$1")"
  [ -n "$saved" ] || die "the login saved as '$1' is missing; log in to it and run: cc-switch save $1"
  live="$(live_creds)" || exit 1
  new="$(jq -nca --argjson l "$live" --argjson s "$saved" '$l + {claudeAiOauth: $s.claudeAiOauth}')"
  live_write "$new"

  profile="$(printf '%s' "$saved" | jq -c '.oauthAccount')"
  if [ "$profile" != "null" ] && [ -f "$CLAUDE_JSON" ]; then
    if is_mac; then mode="$(stat -f %Lp "$CLAUDE_JSON")"; else mode="$(stat -c %a "$CLAUDE_JSON")"; fi
    tmp="$(mktemp "$CLAUDE_JSON.XXXXXX")" || exit 1
    jq --argjson p "$profile" '.oauthAccount = $p' "$CLAUDE_JSON" >"$tmp" &&
      chmod "$mode" "$tmp" && mv "$tmp" "$CLAUDE_JSON" || { rm -f "$tmp"; die "couldn't update $CLAUDE_JSON"; }
  fi
  unlock_refresh
  echo "Active login: '$1' ($(index_lookup "$1" | cut -f3))."
  local others; others="$(other_sessions)"
  [ "$others" -gt 0 ] && echo "Note: $others other Claude Code session(s) running here will use this account within about 30 seconds."
  return 0
}

# Arrow-key menu on the terminal. Prints the chosen name; returns 1 if cancelled.
menu() {
  local cur cur_i="" names=() emails=() i sel=0 n key rest name uuid email
  cur="$(live_uuid 2>/dev/null)"
  while IFS="$(printf '\t')" read -r name uuid email; do
    names+=("$name"); emails+=("$email")
    [ "$uuid" = "$cur" ] && cur_i=${#names[@]}
  done <"$INDEX"
  n=${#names[@]}
  [ "$n" -gt 0 ] || return 1
  sel=$(( ${cur_i:-0} % n ))           # start on the account after the active one

  exec 3<>/dev/tty || return 1
  printf '\033[?25l' >&3
  printf 'Switch Claude account  (↑/↓ or 1-%d, Enter to switch, Esc to keep the current one)\n' "$n" >&3
  local others; others="$(other_sessions)"
  [ "$others" -gt 0 ] && printf '\033[2mThe login is shared: %s other Claude Code session(s) open here will switch too.\033[0m\n' "$others" >&3
  while :; do
    for ((i = 0; i < n; i++)); do
      local mark="  " tag=""
      [ "$i" -eq "$sel" ] && mark="› "
      [ -n "${cur_i:-}" ] && [ "$i" -eq $((cur_i - 1)) ] && tag="  (current)"
      if [ "$i" -eq "$sel" ]; then
        printf '\033[2K\033[1m%s%d. %-12s %s%s\033[0m\n' "$mark" $((i + 1)) "${names[i]}" "${emails[i]}" "$tag" >&3
      else
        printf '\033[2K%s%d. %-12s %s%s\n' "$mark" $((i + 1)) "${names[i]}" "${emails[i]}" "$tag" >&3
      fi
    done
    IFS= read -rsn1 key <&3 || { printf '\033[?25h' >&3; return 1; }
    if [ "$key" = $'\033' ]; then
      IFS= read -rsn2 -t 1 rest <&3 || rest=""
      key="$key$rest"
    fi
    case "$key" in
      $'\033[A'|k) sel=$(( (sel - 1 + n) % n )) ;;
      $'\033[B'|j) sel=$(( (sel + 1) % n )) ;;
      "") printf '\033[?25h' >&3; echo "${names[sel]}"; return 0 ;;
      [1-9]) [ "$key" -le "$n" ] && { printf '\033[?25h' >&3; echo "${names[key - 1]}"; return 0; } ;;
      $'\033'|q) printf '\033[?25h' >&3; return 1 ;;
    esac
    printf '\033[%dA' "$n" >&3
  done
}

cmd_pick() {
  [ $# -ge 1 ] || die "usage: cc-switch pick SESSION [NAME]"
  local sid="$1" name="${2:-}"
  if [ -z "$name" ]; then
    refresh_current
    name="$(menu)" || name=""
  fi
  if [ -n "$name" ]; then ( cmd_use "$name" ) || echo "Keeping the current login."; fi
  # The shell that typed this command resumes the session next (`; claude --resume`), so
  # the person's own alias or function for claude, and its flags, apply.
  return 0
}

# --- /switch: close Claude Code and run the picker in its shell -----------------

find_claude_pid() {
  local p=$$ args
  while [ "${p:-0}" -gt 1 ]; do
    args="$(ps -o args= -p "$p" 2>/dev/null)" || break
    case "$args" in
      claude|claude\ *|*/claude|*/claude\ *|*claude-code/cli.js*) echo "$p"; return 0 ;;
    esac
    p="$(ps -o ppid= -p "$p" | tr -d ' ')"
  done
  return 1
}

detach() {
  if command -v setsid >/dev/null; then setsid "$@" </dev/null >/dev/null 2>&1 &
  elif command -v perl >/dev/null; then perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$@" </dev/null >/dev/null 2>&1 &
  else nohup "$@" </dev/null >/dev/null 2>&1 &
  fi
}

restart_into() { # command to type into the shell once Claude Code has exited
  local cmd="$1" pid terminal copied=""
  pid="${CC_SWITCH_PID:-$(find_claude_pid)}" || pid=""
  if [ -n "${REX_BLOCK:-}" ] && command -v rex >/dev/null; then terminal=rex
  elif [ -n "${TMUX_PANE:-}" ] && command -v tmux >/dev/null; then terminal=tmux
  elif [ -n "${WEZTERM_PANE:-}" ] && command -v wezterm >/dev/null; then terminal=wezterm
  else terminal=""
  fi

  if [ -z "$terminal" ] || [ -z "$pid" ]; then
    if command -v pbcopy >/dev/null; then printf '%s' "$cmd" | pbcopy; copied=" (copied to the clipboard)"
    elif command -v wl-copy >/dev/null; then printf '%s' "$cmd" | wl-copy; copied=" (copied to the clipboard)"
    fi
    echo "This terminal can't be switched automatically. Exit Claude Code, then run$copied:"
    echo "  $cmd"
    return 0
  fi

  detach /bin/bash -c '
    pid=$1 terminal=$2 cmd=$3
    sleep 1
    kill -TERM "$pid" 2>/dev/null
    i=0
    while kill -0 "$pid" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
    kill -0 "$pid" 2>/dev/null && kill -KILL "$pid"
    sleep 0.7
    case "$terminal" in
      rex)     rex send -b "$REX_BLOCK" "$cmd" && rex send-key -b "$REX_BLOCK" enter ;;
      tmux)    tmux send-keys -t "$TMUX_PANE" -l "$cmd" && tmux send-keys -t "$TMUX_PANE" Enter ;;
      wezterm) wezterm cli send-text --pane-id "$WEZTERM_PANE" --no-paste "$cmd"$'"'"'\r'"'"' ;;
    esac
  ' _ "$pid" "$terminal" "$cmd"
  echo "Closing this session to switch accounts…"
}

cmd_skill() {
  [ $# -ge 1 ] && [ -n "$1" ] || die "no session ID was given"
  local sid="$1"; shift
  case "${1:-}" in
    save|list|ls|rm|help) local sub="$1"; shift; main "$sub" "$@"; return ;;
  esac
  if [ -n "${1:-}" ]; then
    [ -n "$(index_lookup "$1")" ] || die "no saved account named '$1'. Saved: $(cut -f1 "$INDEX" | tr '\n' ' ')"
    [ "$(index_lookup "$1" | cut -f2)" = "$(live_uuid)" ] && die "'$1' is already the active login."
  fi
  [ -s "$INDEX" ] || die "no saved accounts yet. Run /switch save NAME for the account you're on, /login to another, and /switch save NAME again."
  restart_into "bash '$ME' pick $sid${1:+ $1}; claude --resume $sid"
}

main() {
  case "${1:-}" in
    save) shift; preflight; cmd_save "$@" ;;
    list|ls) preflight; cmd_list ;;
    rm) shift; preflight; cmd_rm "$@" ;;
    use) shift; preflight; cmd_use "$@" ;;
    pick) shift; preflight; cmd_pick "$@" ;;
    skill) shift; preflight; cmd_skill "$@" ;;
    -v|--version|version) echo "cc-switch $VERSION" ;;
    ""|-h|--help|help) sed -n '2,13p' "$ME" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command '$1'. Run: cc-switch help" ;;
  esac
}

main "$@"
