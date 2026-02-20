#!/usr/bin/env bash
# install.sh — Install the Claude Code worktree workflow
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$HOME/.config/cc-workflow"

echo ""
echo "  Installing Claude Code Worktree Workflow"
echo "  ─────────────────────────────────────────"
echo ""

# Create config directory and copy shell functions
mkdir -p "$CONFIG_DIR"
cp "$SCRIPT_DIR/cc-worktrees.sh" "$CONFIG_DIR/cc-worktrees.sh"
echo "  ✓ Shell functions → $CONFIG_DIR/cc-worktrees.sh"

# Backup and install tmux.conf
if [[ -f "$HOME/.tmux.conf" ]]; then
  cp "$HOME/.tmux.conf" "$HOME/.tmux.conf.backup.$(date +%s)"
  echo "  ✓ Backed up existing ~/.tmux.conf"
fi
cp "$SCRIPT_DIR/tmux.conf" "$HOME/.tmux.conf"
echo "  ✓ Tmux config → ~/.tmux.conf"

# Install tpm if not present
if [[ ! -d "$HOME/.tmux/plugins/tpm" ]]; then
  echo "  → Installing tmux plugin manager..."
  git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm" --quiet
  echo "  ✓ tpm installed"
else
  echo "  ✓ tpm already installed"
fi

# Detect shell and add source line
SHELL_RC=""
if [[ -f "$HOME/.zshrc" ]]; then
  SHELL_RC="$HOME/.zshrc"
elif [[ -f "$HOME/.bashrc" ]]; then
  SHELL_RC="$HOME/.bashrc"
fi

if [[ -n "$SHELL_RC" ]]; then
  SOURCE_LINE="source $CONFIG_DIR/cc-worktrees.sh"
  if ! grep -q "cc-worktrees.sh" "$SHELL_RC" 2>/dev/null; then
    echo "" >> "$SHELL_RC"
    echo "# Claude Code worktree workflow" >> "$SHELL_RC"
    echo "$SOURCE_LINE" >> "$SHELL_RC"
    echo "  ✓ Added source line to $SHELL_RC"
  else
    echo "  ✓ Already sourced in $SHELL_RC"
  fi
fi

# Check for fzf
if ! command -v fzf &>/dev/null; then
  echo ""
  echo "  ⚠ fzf not found — session switching won't work without it"
  echo "    Install: https://github.com/junegunn/fzf#installation"
fi

echo ""
echo "  Done! Reload your shell and you're set."
echo ""
echo "  Quick reference:"
echo "    ccn <branch>     Create worktree + session + Claude Code"
echo "    ccs              Switch between sessions (fzf)"
echo "    ccl              List all worktrees and their session status"
echo "    ccrm [branch]    Remove worktree + session"
echo "    ccj              Jump to a worktree directory"
echo "    cca [layout]     Add pane layout (dev|wide|minimal)"
echo "    ccall <cmd>      Run command in all sessions"
echo "    ccstatus         Overview of everything"
echo ""
echo "  Tmux bindings:"
echo "    Alt + ]          Next session (no prefix needed)"
echo "    Alt + [          Previous session (no prefix needed)"
echo "    prefix + w       Fuzzy session switcher"
echo "    prefix + L       Toggle last two sessions"
echo "    prefix + |       Vertical split"
echo "    prefix + -       Horizontal split"
echo "    prefix + S       Toggle pane sync"
echo ""
