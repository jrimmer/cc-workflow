#!/usr/bin/env bash
# cc-worktrees.sh — Tmux + Git Worktree + Claude Code workflow
# Source this from .bashrc or .zshrc:
#   source ~/.config/cc-workflow/cc-worktrees.sh

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
# Where worktrees get created — sibling directories to the main repo.
# e.g., ~/projects/tapcheck-main → ~/projects/tapcheck-feature-auth
# Override with CC_WORKTREE_DIR_STYLE="subdirectory" to use .worktrees/ inside the repo.
CC_WORKTREE_DIR_STYLE="${CC_WORKTREE_DIR_STYLE:-sibling}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
_cc_repo_root() {
  git rev-parse --show-toplevel 2>/dev/null
}

_cc_repo_name() {
  basename "$(_cc_repo_root)"
}

_cc_worktree_path() {
  local branch="$1"
  local root="$(_cc_repo_root)"
  local name="$(_cc_repo_name)"

  if [[ "$CC_WORKTREE_DIR_STYLE" == "subdirectory" ]]; then
    echo "${root}/.worktrees/${branch}"
  else
    echo "$(dirname "$root")/${name}-${branch}"
  fi
}

_cc_session_name() {
  # Sanitize branch name for tmux (no dots or colons)
  echo "$1" | tr './:' '-'
}

# ---------------------------------------------------------------------------
# Core commands
# ---------------------------------------------------------------------------

# ccn — Create new worktree + tmux session + Claude Code
# Usage: ccn <branch> [base-branch]
# Example: ccn feature-auth main
ccn() {
  local branch="$1"
  local base="${2:-main}"

  if [[ -z "$branch" ]]; then
    echo "Usage: ccn <branch> [base-branch]"
    return 1
  fi

  local root="$(_cc_repo_root)"
  if [[ -z "$root" ]]; then
    echo "Error: not in a git repository"
    return 1
  fi

  local wt_path="$(_cc_worktree_path "$branch")"
  local session="$(_cc_session_name "$branch")"

  # Create worktree — try new branch first, fall back to existing
  if ! git worktree add -b "$branch" "$wt_path" "$base" 2>/dev/null; then
    if ! git worktree add "$wt_path" "$branch" 2>/dev/null; then
      echo "Error: could not create worktree for '$branch'"
      return 1
    fi
  fi

  # Install dependencies if needed
  if [[ -f "$wt_path/package.json" && ! -d "$wt_path/node_modules" ]]; then
    echo "Installing dependencies..."
    (cd "$wt_path" && npm install --silent 2>/dev/null) &
  fi

  # Create tmux session (detached) and launch Claude Code
  if tmux has-session -t "$session" 2>/dev/null; then
    echo "Session '$session' already exists, switching to it"
  else
    tmux new-session -d -s "$session" -c "$wt_path"
    tmux send-keys -t "$session" "claude" Enter
  fi

  # Switch to the session (or attach if not in tmux)
  if [[ -n "$TMUX" ]]; then
    tmux switch-client -t "$session"
  else
    tmux attach-session -t "$session"
  fi
}

# ccs — Switch between worktree sessions (fzf picker)
ccs() {
  local sessions
  sessions=$(tmux list-sessions -F '#S  #{session_path}  (#{session_windows} windows)' 2>/dev/null)

  if [[ -z "$sessions" ]]; then
    echo "No tmux sessions running"
    return 1
  fi

  local selected
  selected=$(echo "$sessions" | fzf \
    --height 40% \
    --reverse \
    --prompt="Switch to session: " \
    --preview='tmux capture-pane -t {1} -p 2>/dev/null | tail -20' \
    | awk '{print $1}')

  [[ -z "$selected" ]] && return

  if [[ -n "$TMUX" ]]; then
    tmux switch-client -t "$selected"
  else
    tmux attach-session -t "$selected"
  fi
}

# ccl — List all worktree sessions with status
ccl() {
  echo ""
  printf "  %-25s %-12s %s\n" "SESSION" "STATUS" "PATH"
  printf "  %-25s %-12s %s\n" "-------" "------" "----"

  local wt_list
  wt_list=$(git worktree list 2>/dev/null)

  if [[ -z "$wt_list" ]]; then
    echo "  (not in a git repository)"
    return
  fi

  while IFS= read -r line; do
    local path branch
    path=$(echo "$line" | awk '{print $1}')
    branch=$(echo "$line" | grep -o '\[.*\]' | tr -d '[]')
    local session="$(_cc_session_name "$branch")"

    if tmux has-session -t "$session" 2>/dev/null; then
      printf "  %-25s %-12s %s\n" "$session" "● active" "$path"
    else
      printf "  %-25s %-12s %s\n" "$branch" "○ no session" "$path"
    fi
  done <<< "$wt_list"
  echo ""
}

# ccrm — Remove a worktree + its tmux session
ccrm() {
  local target="$1"

  # If no argument, use fzf to pick
  if [[ -z "$target" ]]; then
    local wt_list
    wt_list=$(git worktree list 2>/dev/null | grep -v "$(git rev-parse --show-toplevel) ")

    if [[ -z "$wt_list" ]]; then
      echo "No worktrees to remove (only main worktree exists)"
      return
    fi

    target=$(echo "$wt_list" | fzf \
      --height 40% \
      --reverse \
      --prompt="Remove worktree: " \
      | grep -o '\[.*\]' | tr -d '[]')

    [[ -z "$target" ]] && return
  fi

  local session="$(_cc_session_name "$target")"
  local wt_path="$(_cc_worktree_path "$target")"

  # Confirm
  read -r -p "Remove worktree '$target' and kill session '$session'? [y/N] " confirm
  [[ "$confirm" != [yY] ]] && return

  # Kill tmux session if it exists
  if tmux has-session -t "$session" 2>/dev/null; then
    tmux kill-session -t "$session"
    echo "Killed session: $session"
  fi

  # Remove worktree (force to skip dirty-tree checks)
  git worktree remove --force "$wt_path" 2>/dev/null \
    && echo "Removed worktree: $wt_path" \
    || echo "Warning: could not remove worktree at $wt_path"
}

# ccj — Jump to a worktree directory without tmux (for quick file checks)
ccj() {
  local selected
  selected=$(git worktree list 2>/dev/null | fzf \
    --height 40% \
    --reverse \
    --prompt="Jump to worktree: " \
    | awk '{print $1}')

  [[ -n "$selected" ]] && cd "$selected"
}

# cca — Attach a pane layout to current session for monitoring
# Adds a right pane for logs/tests and a bottom pane for git/shell
cca() {
  local layout="${1:-dev}"

  case "$layout" in
    dev)
      # Main left (Claude Code), right top (logs/tests), right bottom (shell)
      tmux split-window -h -p 35
      tmux split-window -v -p 40
      tmux select-pane -t 0
      ;;
    wide)
      # Main top (Claude Code), bottom split for logs and shell
      tmux split-window -v -p 30
      tmux split-window -h -p 50
      tmux select-pane -t 0
      ;;
    minimal)
      # Just Claude Code + one shell below
      tmux split-window -v -p 25
      tmux select-pane -t 0
      ;;
    *)
      echo "Layouts: dev (default), wide, minimal"
      ;;
  esac
}

# ccall — Send a command to all Claude Code sessions
# Usage: ccall "git pull origin main"
ccall() {
  local cmd="$1"
  if [[ -z "$cmd" ]]; then
    echo "Usage: ccall <command>"
    return 1
  fi

  local sessions
  sessions=$(tmux list-sessions -F '#S' 2>/dev/null)

  for session in $sessions; do
    echo "→ $session: $cmd"
    tmux send-keys -t "$session" "$cmd" Enter
  done
}

# ccstatus — Quick overview of all sessions
ccstatus() {
  echo ""
  echo "  WORKTREE SESSIONS"
  echo "  ─────────────────"
  ccl

  local count
  count=$(tmux list-sessions 2>/dev/null | wc -l | tr -d ' ')
  echo "  Total active sessions: ${count:-0}"
  echo ""
}
