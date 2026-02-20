#!/usr/bin/env bash
# provision.sh — Set up a remote Ubuntu box for Claude Code + Worktree workflow
#
# Usage:
#   ssh your-box 'bash -s' < provision.sh
#   — or —
#   scp provision.sh your-box: && ssh your-box ./provision.sh
#
# What this does:
#   1. Installs system packages (tmux, fzf, git, mosh, build tools)
#   2. Installs Node.js (via nvm) and Claude Code CLI
#   3. Installs the cc-workflow tmux + worktree toolkit
#   4. Configures shell, SSH, and tmux for remote development
#   5. Sets up clipboard passthrough (OSC 52) for copy over SSH
#
# Assumes: Ubuntu 22.04+ with a non-root sudo user.
# Idempotent — safe to re-run. Checks state before every mutation.

set -euo pipefail

# ---------------------------------------------------------------------------
# Config — adjust these if needed
# ---------------------------------------------------------------------------
NODE_VERSION="22"                          # LTS
CLAUDE_CODE_PKG="@anthropic-ai/claude-code"
CC_WORKFLOW_DIR="$HOME/.config/cc-workflow"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { echo -e "\n  \033[1;34m→\033[0m $1"; }
ok()   { echo -e "  \033[1;32m✓\033[0m $1"; }
skip() { echo -e "  \033[1;90m·\033[0m $1 (no change)"; }
warn() { echo -e "  \033[1;33m⚠\033[0m $1"; }
fail() { echo -e "  \033[1;31m✗\033[0m $1"; exit 1; }

command_exists() { command -v "$1" &>/dev/null; }

# Write a file only if its content has changed. Returns 0 if written, 1 if skipped.
write_if_changed() {
  local target="$1"
  local content="$2"
  local label="${3:-$target}"

  if [[ -f "$target" ]] && echo "$content" | diff -q - "$target" &>/dev/null; then
    skip "$label already up to date"
    return 1
  else
    local dir
    dir=$(dirname "$target")
    [[ -d "$dir" ]] || mkdir -p "$dir"
    echo "$content" > "$target"
    ok "$label installed"
    return 0
  fi
}

# Append a block to a file only if a marker string isn't already present.
append_if_missing() {
  local file="$1"
  local marker="$2"
  local block="$3"
  local label="${4:-$marker}"

  if grep -qF "$marker" "$file" 2>/dev/null; then
    skip "$label already in $(basename "$file")"
  else
    echo "$block" >> "$file"
    ok "Added $label to $(basename "$file")"
  fi
}

# Set a git config value only if unset or different.
git_config_if_unset() {
  local key="$1" value="$2"
  local current
  current=$(git config --global "$key" 2>/dev/null || true)
  if [[ "$current" == "$value" ]]; then
    skip "git $key = $value"
  elif [[ -z "$current" ]]; then
    git config --global "$key" "$value"
    ok "git $key set to $value"
  else
    skip "git $key = $current (not overwriting)"
  fi
}

# ---------------------------------------------------------------------------
# System packages
# ---------------------------------------------------------------------------
log "Checking system packages"

PACKAGES=(
  tmux fzf mosh git curl wget unzip build-essential jq htop ripgrep
)

MISSING=()
for pkg in "${PACKAGES[@]}"; do
  if ! dpkg -s "$pkg" &>/dev/null; then
    MISSING+=("$pkg")
  fi
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  log "Installing missing packages: ${MISSING[*]}"
  sudo apt-get update -qq
  sudo apt-get install -y -qq "${MISSING[@]}"
  ok "Packages installed: ${MISSING[*]}"
else
  skip "All system packages already installed"
fi

# ---------------------------------------------------------------------------
# Node.js via nvm
# ---------------------------------------------------------------------------
export NVM_DIR="$HOME/.nvm"

if [[ ! -d "$NVM_DIR" ]]; then
  log "Installing nvm"
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
  ok "nvm installed"
else
  skip "nvm already installed"
fi

# Source nvm for this script
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"

if ! nvm ls "$NODE_VERSION" &>/dev/null; then
  log "Installing Node.js $NODE_VERSION"
  nvm install "$NODE_VERSION"
  nvm alias default "$NODE_VERSION"
  ok "Node.js $(node --version) installed"
else
  nvm use "$NODE_VERSION" &>/dev/null
  skip "Node.js $(node --version) already installed"
fi

# ---------------------------------------------------------------------------
# Claude Code CLI
# ---------------------------------------------------------------------------
if ! command_exists claude; then
  log "Installing Claude Code CLI"
  npm install -g "$CLAUDE_CODE_PKG"
  ok "Claude Code installed"
else
  skip "Claude Code already installed ($(claude --version 2>/dev/null || echo 'unknown version'))"
fi

# ---------------------------------------------------------------------------
# cc-workflow toolkit
# ---------------------------------------------------------------------------
log "Checking cc-workflow toolkit"
mkdir -p "$CC_WORKFLOW_DIR"

# --- cc-worktrees.sh (shell functions) ---
read -r -d '' CC_WORKTREES_CONTENT << 'SHELL_FUNCTIONS' || true
#!/usr/bin/env bash
# cc-worktrees.sh — Tmux + Git Worktree + Claude Code workflow

CC_WORKTREE_DIR_STYLE="${CC_WORKTREE_DIR_STYLE:-sibling}"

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
  echo "$1" | tr './:' '-'
}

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

  if ! git worktree add -b "$branch" "$wt_path" "$base" 2>/dev/null; then
    if ! git worktree add "$wt_path" "$branch" 2>/dev/null; then
      echo "Error: could not create worktree for '$branch'"
      return 1
    fi
  fi

  if [[ -f "$wt_path/package.json" && ! -d "$wt_path/node_modules" ]]; then
    echo "Installing dependencies..."
    (cd "$wt_path" && npm install --silent 2>/dev/null) &
  fi

  if tmux has-session -t "$session" 2>/dev/null; then
    echo "Session '$session' already exists, switching to it"
  else
    tmux new-session -d -s "$session" -c "$wt_path"
    tmux send-keys -t "$session" "claude" Enter
  fi

  if [[ -n "$TMUX" ]]; then
    tmux switch-client -t "$session"
  else
    tmux attach-session -t "$session"
  fi
}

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

ccrm() {
  local target="$1"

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

  read -r -p "Remove worktree '$target' and kill session '$session'? [y/N] " confirm
  [[ "$confirm" != [yY] ]] && return

  if tmux has-session -t "$session" 2>/dev/null; then
    tmux kill-session -t "$session"
    echo "Killed session: $session"
  fi

  git worktree remove --force "$wt_path" 2>/dev/null \
    && echo "Removed worktree: $wt_path" \
    || echo "Warning: could not remove worktree at $wt_path"
}

ccj() {
  local selected
  selected=$(git worktree list 2>/dev/null | fzf \
    --height 40% \
    --reverse \
    --prompt="Jump to worktree: " \
    | awk '{print $1}')

  [[ -n "$selected" ]] && cd "$selected"
}

cca() {
  local layout="${1:-dev}"

  case "$layout" in
    dev)
      tmux split-window -h -p 35
      tmux split-window -v -p 40
      tmux select-pane -t 0
      ;;
    wide)
      tmux split-window -v -p 30
      tmux split-window -h -p 50
      tmux select-pane -t 0
      ;;
    minimal)
      tmux split-window -v -p 25
      tmux select-pane -t 0
      ;;
    *)
      echo "Layouts: dev (default), wide, minimal"
      ;;
  esac
}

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
SHELL_FUNCTIONS

write_if_changed "$CC_WORKFLOW_DIR/cc-worktrees.sh" "$CC_WORKTREES_CONTENT" "Shell functions"
chmod +x "$CC_WORKFLOW_DIR/cc-worktrees.sh"

# --- tmux.conf ---
read -r -d '' TMUX_CONF_CONTENT << 'TMUX_CONF' || true
# tmux.conf — Claude Code + Worktree workflow (remote-optimized)

# General
set -g default-terminal "tmux-256color"
set -ag terminal-overrides ",xterm-256color:RGB"
set -g mouse on
set -g history-limit 50000
set -g escape-time 0
set -g focus-events on
set -g set-clipboard on
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on

# Allow OSC 52 clipboard passthrough (copy to local clipboard over SSH)
set -g allow-passthrough on
set -s set-clipboard on

# Session / worktree navigation
bind w run-shell "tmux list-sessions -F '#S' | fzf-tmux -p 60%,40% --reverse --prompt='session: ' | xargs -r tmux switch-client -t"
bind W choose-tree -sZ
bind N command-prompt -p "Branch name:" "run-shell 'source ~/.config/cc-workflow/cc-worktrees.sh && ccn %1'"
bind L switch-client -l

# Session cycling
bind -r ) switch-client -n
bind -r ( switch-client -p
bind -n M-] switch-client -n
bind -n M-[ switch-client -p

# Pane management
bind | split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"
bind c new-window -c "#{pane_current_path}"

# Vim-style pane navigation
bind h select-pane -L
bind j select-pane -D
bind k select-pane -U
bind l select-pane -R

# Pane resizing
bind -r H resize-pane -L 5
bind -r J resize-pane -D 5
bind -r K resize-pane -U 5
bind -r L resize-pane -R 5

# Sync panes
bind S set-window-option synchronize-panes \; \
  display-message "Pane sync: #{?synchronize-panes,ON,OFF}"

# Copy mode (vi-style)
setw -g mode-keys vi
bind v copy-mode
bind -T copy-mode-vi v send -X begin-selection
bind -T copy-mode-vi y send -X copy-pipe-and-cancel "tmux save-buffer - | base64 | xargs -0 printf '\033]52;c;%s\a' > /dev/tty"

# Status bar
set -g status-position top
set -g status-interval 5
set -g status-style "bg=default,fg=#888888"

set -g status-left-length 30
set -g status-left "#[fg=#7aa2f7,bold] ⎇ #S #[fg=#555555]│ "

set -g status-right-length 50
set -g status-right "#[fg=#555555]│ #[fg=#888888]%H:%M #[fg=#555555]│ #[fg=#888888]#h #[fg=#555555]│ #[fg=#555555]#{?client_prefix,#[fg=#e0af68]PREFIX,} "

setw -g window-status-current-format "#[fg=#7aa2f7,bold] #I:#W "
setw -g window-status-format "#[fg=#555555] #I:#W "

set -g pane-border-style "fg=#333333"
set -g pane-active-border-style "fg=#7aa2f7"

# Plugins
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'tmux-plugins/tmux-resurrect'
set -g @plugin 'tmux-plugins/tmux-continuum'

set -g @resurrect-capture-pane-contents 'on'
set -g @continuum-save-interval '10'
set -g @continuum-restore 'on'

run '~/.tmux/plugins/tpm/tpm'
TMUX_CONF

write_if_changed "$HOME/.tmux.conf" "$TMUX_CONF_CONTENT" "Tmux config"

# ---------------------------------------------------------------------------
# tmux plugin manager
# ---------------------------------------------------------------------------
if [[ ! -d "$HOME/.tmux/plugins/tpm" ]]; then
  log "Installing tmux plugin manager"
  git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" --quiet
  ok "tpm installed"
else
  skip "tpm already installed"
fi

# ---------------------------------------------------------------------------
# Shell configuration
# ---------------------------------------------------------------------------
log "Checking shell configuration"

# Detect shell rc file
SHELL_RC=""
if [[ -f "$HOME/.zshrc" ]]; then
  SHELL_RC="$HOME/.zshrc"
elif [[ -f "$HOME/.bashrc" ]]; then
  SHELL_RC="$HOME/.bashrc"
else
  SHELL_RC="$HOME/.bashrc"
  touch "$SHELL_RC"
fi

append_if_missing "$SHELL_RC" "cc-worktrees.sh" "
# Claude Code worktree workflow
source ~/.config/cc-workflow/cc-worktrees.sh" "cc-workflow source"

append_if_missing "$SHELL_RC" "NVM_DIR" '
# nvm
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"' "nvm source"

append_if_missing "$SHELL_RC" "auto-attach tmux" '
# auto-attach tmux on SSH login (skip for non-interactive, scp, vscode remote, etc.)
if [[ -n "$SSH_CONNECTION" && -z "$TMUX" && -z "$VSCODE_IPC_HOOK_CLI" && $- == *i* ]]; then
  tmux attach-session 2>/dev/null || tmux new-session -s main
fi' "tmux auto-attach"

# ---------------------------------------------------------------------------
# SSH server hardening for remote dev
# ---------------------------------------------------------------------------
log "Checking SSH server configuration"

SSHD_CONF="/etc/ssh/sshd_config.d/90-devbox.conf"
SSHD_CONTENT="# Keep connections alive — critical for long Claude Code sessions
ClientAliveInterval 30
ClientAliveCountMax 10

# Allow mosh UDP ports
# (mosh uses UDP 60000-61000, ensure firewall allows these)"

if [[ ! -f "$SSHD_CONF" ]]; then
  echo "$SSHD_CONTENT" | sudo tee "$SSHD_CONF" > /dev/null
  sudo systemctl reload sshd 2>/dev/null || sudo systemctl reload ssh 2>/dev/null || true
  ok "SSH keepalive configured"
elif echo "$SSHD_CONTENT" | diff -q - "$SSHD_CONF" &>/dev/null; then
  skip "SSH dev config already up to date"
else
  echo "$SSHD_CONTENT" | sudo tee "$SSHD_CONF" > /dev/null
  sudo systemctl reload sshd 2>/dev/null || sudo systemctl reload ssh 2>/dev/null || true
  ok "SSH dev config updated"
fi

# ---------------------------------------------------------------------------
# Firewall — open mosh ports if ufw is active
# ---------------------------------------------------------------------------
if command_exists ufw && sudo ufw status | grep -q "active"; then
  if sudo ufw status | grep -q "60000:61000/udp"; then
    skip "Mosh UDP ports already open"
  else
    sudo ufw allow 60000:61000/udp comment "mosh" 2>/dev/null
    ok "Mosh UDP ports opened"
  fi
fi

# ---------------------------------------------------------------------------
# Git defaults (sensible for worktree usage)
# ---------------------------------------------------------------------------
log "Checking git configuration"

git_config_if_unset "init.defaultBranch" "main"
git_config_if_unset "pull.rebase" "true"

if [[ -z "$(git config --global user.name 2>/dev/null)" ]]; then
  warn "git user.name not set — run: git config --global user.name 'Your Name'"
fi
if [[ -z "$(git config --global user.email 2>/dev/null)" ]]; then
  warn "git user.email not set — run: git config --global user.email 'you@example.com'"
fi

# ---------------------------------------------------------------------------
# Project directory
# ---------------------------------------------------------------------------
mkdir -p "$HOME/projects"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "  ┌─────────────────────────────────────────────────┐"
echo "  │       Claude Code Dev Box — Ready                │"
echo "  └─────────────────────────────────────────────────┘"
echo ""
echo "  Installed:"
echo "    Node.js     $(node --version 2>/dev/null || echo 'pending shell reload')"
echo "    npm         $(npm --version 2>/dev/null || echo 'pending shell reload')"
echo "    tmux        $(tmux -V 2>/dev/null)"
echo "    fzf         $(fzf --version 2>/dev/null | head -1)"
echo "    mosh        $(mosh --version 2>/dev/null | head -1 || echo 'installed')"
echo "    git         $(git --version)"
echo "    claude      $(claude --version 2>/dev/null || echo 'pending shell reload')"
echo ""
echo "  Next steps:"
echo ""
echo "    1. Log out and back in (or: source $SHELL_RC)"
echo "       You'll auto-attach to tmux on next SSH login."
echo ""
echo "    2. Install tmux plugins — once in tmux, press:"
echo "       Ctrl-b  then  Shift-I"
echo ""
echo "    3. Authenticate Claude Code:"
echo "       claude auth"
echo ""
echo "    4. Clone a project and start working:"
echo "       cd ~/projects"
echo "       git clone <your-repo>"
echo "       cd <your-repo>"
echo "       ccn feature-something"
echo ""
echo "  Connecting from your laptop:"
echo ""
echo "    # Add to ~/.ssh/config on your LOCAL machine:"
echo "    Host dev"
echo "        HostName <this-server-ip>"
echo "        User $USER"
echo "        ServerAliveInterval 30"
echo "        ServerAliveCountMax 5"
echo "        ControlMaster auto"
echo "        ControlPath ~/.ssh/sockets/%r@%h-%p"
echo "        ControlPersist 600"
echo ""
echo "    # Then connect with:"
echo "    ssh dev          # standard SSH (auto-attaches to tmux)"
echo "    mosh dev         # resilient connection (recommended)"
echo ""
