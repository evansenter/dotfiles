#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Uninstall Script - Remove Dotfiles
# ==============================================================================

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Find all symlinks pointing to this repo
SYMLINKS=()
while IFS= read -r link; do
    SYMLINKS+=("$link")
done < <(find ~ -maxdepth 4 -type l \( -lname "$DOTFILES_DIR/home/*" -o -lname "$DOTFILES_DIR/vendor/*" \) 2>/dev/null)

if [[ ${#SYMLINKS[@]} -eq 0 ]]; then
    echo "No dotfile symlinks found pointing to this repo."
    exit 0
fi

# LaunchAgents are copies, not symlinks. Left behind, they keep trying to run
# scripts that this uninstall removes. Collected only now that we know this
# checkout owns the installed links: a second clone or worktree must not stop the
# main install's agents.
AGENTS=()
for plist in "$DOTFILES_DIR"/LaunchAgents/*.plist; do
    installed="$HOME/Library/LaunchAgents/$(basename "$plist")"
    [[ -f "$installed" ]] && AGENTS+=("$installed")
done

echo "This will remove the following symlinks:"
for link in "${SYMLINKS[@]}"; do
    echo "  $link -> $(readlink "$link")"
done
if [[ ${#AGENTS[@]} -gt 0 ]]; then
    echo ""
    echo "And stop and remove these LaunchAgents:"
    printf '  %s\n' "${AGENTS[@]}"
fi
echo ""
echo "The original files in the repo will not be affected."
echo ""

read -p "Are you sure you want to uninstall? (y/n) " -n 1
echo ""

if [[ $REPLY =~ ^[Yy]$ ]]; then
    echo "Removing symlinks..."

    # Stop the agents before removing the scripts they run
    for agent in ${AGENTS[@]+"${AGENTS[@]}"}; do
        launchctl bootout "gui/$(id -u)/$(basename "$agent" .plist)" 2>/dev/null || true
        rm "$agent" && echo "Removed: $agent"
    done

    for link in "${SYMLINKS[@]}"; do
        rm "$link" && echo "Removed: $link"
    done

    # Clean up empty .gemini directories if left behind
    rmdir ~/.gemini/config 2>/dev/null || true
    rmdir ~/.gemini 2>/dev/null || true

    echo ""
    echo "Dotfile symlinks removed successfully."
    echo ""
    echo "Note: This did not remove:"
    echo "  - ~/.zsh_history (your command history)"
    echo "  - ~/.tmux/ directory (tmux plugins)"
    echo "  - Empty directories that contained symlinks"
else
    echo "Uninstall cancelled."
fi
