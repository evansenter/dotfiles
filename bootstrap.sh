#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Bootstrap Script - Install Dotfiles
# ==============================================================================

# Capture our own absolute path and argv before the cd below, so pull_latest can
# re-exec us after a pull rewrites this file. Resolve with `pwd -P` so a run via
# a symlink still points at the physical script.
BOOTSTRAP_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
BOOTSTRAP_ARGS=("$@")

# Change to the dotfiles directory
cd "$(dirname "${BASH_SOURCE[0]}")";

# ==============================================================================
# Constants
# ==============================================================================

GATEWAY_HOST="mac-mini.tailac7b3c.ts.net"
# Whether to install AI assistant packages and wire up the Claude Code / agy
# config. Honour an inherited value so non-interactive callers (CI, an agent
# tool call, anything piping our output) can opt in without a TTY -- a bare
# `export INSTALL_AI=""` here would clobber it before prompt_ai_install reads it.
# Only "true"/"false" are meaningful; anything else is treated as unset so a
# typo prompts instead of silently skipping every AI-gated step.
export INSTALL_AI="${INSTALL_AI:-}"
if [[ -n "$INSTALL_AI" && "$INSTALL_AI" != "true" && "$INSTALL_AI" != "false" ]]; then
	echo "Warning: ignoring INSTALL_AI='$INSTALL_AI' (expected 'true' or 'false')." >&2
	export INSTALL_AI=""
fi
export INSTALL_TAILSCALE="${INSTALL_TAILSCALE:-}"
if [[ -n "$INSTALL_TAILSCALE" && "$INSTALL_TAILSCALE" != "true" && "$INSTALL_TAILSCALE" != "false" ]]; then
	echo "Warning: ignoring INSTALL_TAILSCALE='$INSTALL_TAILSCALE' (expected 'true' or 'false')." >&2
	export INSTALL_TAILSCALE=""
fi

# Set up Homebrew environment variables
if [[ "$(uname)" == "Darwin" ]]; then
	if [[ -f "/opt/homebrew/bin/brew" ]]; then
		eval "$(/opt/homebrew/bin/brew shellenv)"
	elif [[ -f "/usr/local/bin/brew" ]]; then
		eval "$(/usr/local/bin/brew shellenv)"
	fi
fi


# ==============================================================================
# Functions
# ==============================================================================

is_steamos() {
	[[ -f /etc/os-release ]] && grep -q '^ID=steamos' /etc/os-release
}

# Returns 0 on the gateway host (mac-mini). Tolerates the macOS Bonjour "-N"
# LocalHostName suffix appended on mDNS name collisions (e.g. "mac-mini-2"),
# which a bare `== "mac-mini"` match would silently fail. See event-bus gotcha-4099.
is_gateway_host() {
	[[ "${HOSTNAME%%.*}" =~ ^mac-mini(-[0-9]+)?$ ]]
}

set_default_shell() {
	local zsh_path
	zsh_path="$(command -v zsh 2>/dev/null)" || return 0

	# Skip if already using zsh (getent on Linux, dscl on macOS)
	local current_shell
	if command -v getent >/dev/null 2>&1; then
		current_shell="$(getent passwd "$(whoami)" | cut -d: -f7)"
	elif command -v dscl >/dev/null 2>&1; then
		current_shell="$(dscl . -read /Users/"$(whoami)" UserShell | awk '{print $2}')"
	else
		current_shell=""
	fi
	if [[ "$current_shell" == "$zsh_path" ]]; then
		return 0
	fi

	# chsh requires manual password entry on macOS unless run as root.
	# Skip in non-interactive sessions to avoid hanging.
	if [[ ! -t 0 ]]; then
		echo "Warning: Cannot change default shell to zsh automatically in non-interactive mode."
		echo "  Please run manually: chsh -s $zsh_path"
		return 0
	fi

	echo "Setting default shell to zsh..."
	if chsh -s "$zsh_path" 2>/dev/null; then
		echo "Default shell set to zsh"
	elif sudo -n chsh -s "$zsh_path" "$(whoami)" 2>/dev/null; then
		echo "Default shell set to zsh (via sudo)"
	elif sudo -n usermod -s "$zsh_path" "$(whoami)" 2>/dev/null; then
		echo "Default shell set to zsh (via usermod)"
	else
		echo "Warning: Could not set default shell to zsh"
		echo "  Run manually: chsh -s $zsh_path"
	fi
}

# Install a pre-built binary from a GitHub release tarball to ~/.local/bin
# Usage: install_github_binary "owner/repo" "binary_name" "tarball_pattern" ["strip_components"]
install_github_binary() {
	local repo="$1"
	local binary="$2"
	local pattern="$3"
	local strip="${4:-0}"

	if command -v "$binary" >/dev/null 2>&1; then
		return 0
	fi

	# Use GITHUB_TOKEN if available to avoid API rate limits (60/hr unauthenticated)
	local auth_header=()
	if [[ -n "${GITHUB_TOKEN:-}" ]]; then
		auth_header=(-H "Authorization: token $GITHUB_TOKEN")
	fi

	local version
	version=$(curl -fsSL "${auth_header[@]}" "https://api.github.com/repos/$repo/releases/latest" | grep -Po '"tag_name": "\K[^"]*') || {
		echo "  Warning: Failed to fetch latest version for $repo"
		return 1
	}

	local url="https://github.com/$repo/releases/download/$version/$pattern"
	# Substitute {version} and {version_no_v} in pattern
	local version_no_v="${version#v}"
	url="${url//\{version\}/$version}"
	url="${url//\{version_no_v\}/$version_no_v}"

	echo "Installing $binary $version..."
	local tmp
	tmp=$(mktemp -d)

	mkdir -p "$tmp/extracted"
	if [[ "$url" == *.zip ]]; then
		curl -fsSL "$url" -o "$tmp/archive.zip" || { echo "  Warning: Download failed for $binary"; rm -rf "$tmp"; return 1; }
		unzip -q "$tmp/archive.zip" -d "$tmp/extracted"
	elif [[ "$url" == *.tar.xz ]] || [[ "$url" == *.txz ]]; then
		curl -fsSL "$url" -o "$tmp/archive.tar.xz" || { echo "  Warning: Download failed for $binary"; rm -rf "$tmp"; return 1; }
		tar xf "$tmp/archive.tar.xz" -C "$tmp/extracted" --strip-components="$strip"
	elif [[ "$url" == *.tar.gz ]] || [[ "$url" == *.tgz ]]; then
		curl -fsSL "$url" -o "$tmp/archive.tar.gz" || { echo "  Warning: Download failed for $binary"; rm -rf "$tmp"; return 1; }
		tar xf "$tmp/archive.tar.gz" -C "$tmp/extracted" --strip-components="$strip"
	elif [[ "$url" == *.tbz ]] || [[ "$url" == *.tar.bz2 ]]; then
		curl -fsSL "$url" -o "$tmp/archive.tbz" || { echo "  Warning: Download failed for $binary"; rm -rf "$tmp"; return 1; }
		tar xf "$tmp/archive.tbz" -C "$tmp/extracted" --strip-components="$strip"
	else
		echo "  Warning: Unknown archive format for $url"
		rm -rf "$tmp"
		return 1
	fi

	# Find and install the binary
	local found
	found=$(find "$tmp/extracted" -name "$binary" -type f 2>/dev/null | head -1)
	if [[ -n "$found" ]]; then
		chmod +x "$found"
		mv "$found" "$HOME/.local/bin/$binary"
	else
		echo "  Warning: $binary not found in archive"
		rm -rf "$tmp"
		return 1
	fi

	rm -rf "$tmp"
}

symlink_dotfiles() {
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

	# Find all files in home/ directory and create symlinks
	# Exclude .claude/{hooks,commands,contrib,agents,skills}/ since we symlink those directories separately
	while IFS= read -r -d '' src_file; do
		# Get relative path from home/
		local rel_path="${src_file#"$dotfiles_dir"/home/}"
		local dest_file="$HOME/$rel_path"

		# Create parent directory if needed, then resolve through symlinks to detect
		# when a parent dir is symlinked back into the repo
		local dest_parent
		dest_parent="$(dirname "$dest_file")"
		mkdir -p "$dest_parent"
		local dest_dir
		dest_dir="$(cd "$dest_parent" && pwd -P)" || {
			echo "  Warning: cannot resolve $dest_parent, skipping ~/$rel_path"
			continue
		}
		local resolved_dest
		resolved_dest="$dest_dir/$(basename "$dest_file")"

		# Skip if destination resolves back to the source (parent dir is symlinked into repo)
		if [[ "$resolved_dest" == "$src_file" ]]; then
			echo "Skipped: ~/$rel_path (parent dir symlinked into repo)"
			continue
		fi

		# Skip if already correctly symlinked
		if [[ -L "$dest_file" && "$(readlink "$dest_file")" == "$src_file" ]]; then
			continue
		fi

		# Remove existing file/symlink if present
		if [[ -e "$dest_file" || -L "$dest_file" ]]; then
			rm -f "$dest_file"
		fi

		# Create symlink
		ln -s "$src_file" "$dest_file"
		echo "Linked: ~/$rel_path"
	done < <(find "$dotfiles_dir/home" -type f -not -name ".DS_Store" -not -path "*/.claude/hooks/*" -not -path "*/.claude/commands/*" -not -path "*/.claude/contrib/*" -not -path "*/.claude/agents/*" -not -path "*/.claude/skills/*" -print0)
}

symlink_claude_dir() {
	local dir_name="$1"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local src_dir="$dotfiles_dir/home/.claude/$dir_name"
	local dest_dir="$HOME/.claude/$dir_name"

	if [[ ! -d "$src_dir" ]]; then
		return 0
	fi

	mkdir -p "$HOME/.claude"

	# Skip if already correctly symlinked
	if [[ -L "$dest_dir" && "$(readlink "$dest_dir")" == "$src_dir" ]]; then
		return 0
	fi

	# Replace an old symlink, but keep a real directory: on a machine that ran
	# Claude Code before bootstrap it holds the user's own skills or commands.
	if [[ -L "$dest_dir" ]]; then
		rm -f "$dest_dir"
	elif [[ -e "$dest_dir" ]]; then
		local backup
		backup="$dest_dir.pre-dotfiles-$(date +%Y%m%d%H%M%S)"
		mv "$dest_dir" "$backup"
		echo "Moved existing ~/.claude/$dir_name/ to $backup"
	fi

	ln -s "$src_dir" "$dest_dir"
	echo "Linked: ~/.claude/$dir_name/"
}

# Install an npm package globally with graceful error handling
# Usage: install_npm_package "package-name" "Display Name" ["package@version"]
install_npm_package() {
	local package="$1"
	local display_name="${2:-$package}"
	local install_spec="${3:-$package}"

	if ! command -v npm >/dev/null 2>&1; then
		echo "Skipping $display_name (npm not installed)"
		return 0
	fi

	# Check if already installed
	if command -v "$package" >/dev/null 2>&1; then
		return 0
	fi

	echo "Installing $display_name..."
	# Clean up stale npm temp directories that cause install failures
	local npm_prefix
	npm_prefix="$(npm config get prefix 2>/dev/null)"
	if [[ -n "$npm_prefix" && -d "$npm_prefix/lib/node_modules" ]]; then
		find "$npm_prefix/lib/node_modules" -maxdepth 1 -name ".${package}-*" -type d -mmin +60 -exec rm -rf {} + 2>/dev/null || true
	fi
	# Use explicit registry to avoid custom registry misconfigurations
	if ! npm install -g --registry https://registry.npmjs.org/ "$install_spec" 2>&1; then
		echo ""
		echo "Warning: Failed to install $display_name"
		echo "  This may be due to npm authentication issues."
		echo "  To fix, run:"
		echo "    npm login --registry https://registry.npmjs.org/"
		echo "    npm install -g $install_spec"
		echo ""
		return 0  # Continue bootstrap despite failure
	fi
}

configure_claude_local_settings() {
	# On remote clients, Claude Code's tracked settings.json has localhost MCP URLs
	# (correct for mac-mini gateway host). Override with Tailscale URLs in the
	# untracked settings.local.json so remote machines reach services over the network.
	local settings_local="$HOME/.claude/settings.local.json"

	# Skip if this is the gateway host (services run locally)
	if is_gateway_host; then
		return 0
	fi

	# Skip if settings.local.json already has MCP URLs configured
	if [[ -f "$settings_local" ]] && grep -q "AGENT_EVENT_BUS_URL" "$settings_local" 2>/dev/null; then
		return 0
	fi

	mkdir -p "$HOME/.claude"

	if [[ -f "$settings_local" ]]; then
		# Merge env into existing settings.local.json
		if command -v jq &>/dev/null; then
			local tmp
			tmp=$(mktemp)
			if jq --arg bus "https://${GATEWAY_HOST}/agent-event-bus/mcp" \
			   --arg analytics "https://${GATEWAY_HOST}/agent-session-analytics/mcp" \
			   '.env = (.env // {}) + {"AGENT_EVENT_BUS_URL": $bus, "AGENT_SESSION_ANALYTICS_URL": $analytics}' \
			   "$settings_local" > "$tmp" 2>/dev/null; then
				mv "$tmp" "$settings_local"
				echo "Updated: ~/.claude/settings.local.json (remote MCP URLs)"
			else
				rm -f "$tmp"
				echo "Warning: Failed to merge into settings.local.json (invalid JSON?)"
				echo "  Manually add AGENT_EVENT_BUS_URL and AGENT_SESSION_ANALYTICS_URL"
			fi
		else
			echo "Warning: jq not found, cannot update settings.local.json"
			echo "  Manually add AGENT_EVENT_BUS_URL and AGENT_SESSION_ANALYTICS_URL"
		fi
	else
		# Create new settings.local.json
		cat > "$settings_local" << EOF
{
  "env": {
    "AGENT_EVENT_BUS_URL": "https://${GATEWAY_HOST}/agent-event-bus/mcp",
    "AGENT_SESSION_ANALYTICS_URL": "https://${GATEWAY_HOST}/agent-session-analytics/mcp"
  }
}
EOF
		echo "Created: ~/.claude/settings.local.json (remote MCP URLs)"
	fi
}

install_tmux_plugin_manager() {
	local tpm_dir="$HOME/.tmux/plugins/tpm"

	if [[ -e "$tpm_dir" ]]; then
		return 0
	fi

	echo "Installing tmux plugin manager..."
	mkdir -p "$tpm_dir"
	git clone https://github.com/tmux-plugins/tpm "$tpm_dir"

	# Source tmux config if tmux is installed and running
	if command -v tmux >/dev/null 2>&1 && tmux info &>/dev/null && [[ -e "$HOME/.tmux.conf" ]]; then
		tmux source "$HOME/.tmux.conf" || true
	fi
}

install_launch_agent() {
	local plist="$1"
	local label="${plist%.plist}"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local launch_agents_dir="$HOME/Library/LaunchAgents"

	mkdir -p "$launch_agents_dir"
	mkdir -p "$HOME/.local/log"

	local new_plist_content
	new_plist_content=$(sed "s|__HOME__|$HOME|g" "$dotfiles_dir/LaunchAgents/$plist")
	local dest_plist="$launch_agents_dir/$plist"

	# Only update and reload if plist content changed
	local tmp_plist
	tmp_plist=$(mktemp)
	echo "$new_plist_content" > "$tmp_plist"

	if [[ ! -f "$dest_plist" ]] || ! cmp -s "$tmp_plist" "$dest_plist"; then
		echo "Installing LaunchAgent: $plist"
		mv "$tmp_plist" "$dest_plist"

		# Reload the agent
		launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
		launchctl bootstrap "gui/$(id -u)" "$dest_plist" || true
	else
		rm -f "$tmp_plist"
	fi
}

install_launch_agents() {
	# LaunchAgents are macOS-only
	if [[ "$(uname)" != "Darwin" ]]; then
		return 0
	fi

	# Install cargo-sweep LaunchAgent (only if cargo is installed)
	if command -v cargo >/dev/null 2>&1; then
		install_launch_agent "com.user.cargo-sweep.plist"
	fi

	# Install Obsidian MCP LaunchAgent (only on gateway host where the server runs)
	if is_gateway_host && command -v obsidian-mcp-server >/dev/null 2>&1; then
		install_launch_agent "com.evansenter.obsidian-mcp.plist"
	fi

	# Install Jellyfin server LaunchAgent (gateway host, from the jellyfin cask)
	if is_gateway_host && [[ -x /Applications/Jellyfin.app/Contents/MacOS/jellyfin ]]; then
		install_launch_agent "com.evansenter.jellyfin.plist"
	fi

	# Install Tailscale LaunchAgent (gateway host, from the tailscale-app cask)
	# Opens the Standalone app at login so the gateway's tailnet services come
	# back after a reboot. The app can't run before login (only the open-source
	# tailscaled can, and the two don't coexist); with FileVault on, nothing
	# runs before the first unlock anyway. Overlaps the app's own "Launch at
	# login" toggle on purpose: that lives in app prefs and is lost on reinstall,
	# while this is tracked here and restored by bootstrap (a double `open` is a no-op).
	if is_gateway_host && [[ -d /Applications/Tailscale.app ]]; then
		install_launch_agent "com.evansenter.tailscale.plist"
	fi

	# Install sysload writer LaunchAgent (only if zellij is installed)
	# Caches `top` output to ~/.cache/sysload every 10s so the zjstatus
	# sysload widget can read it without spawning `top` per-tab-per-redraw.
	if command -v zellij >/dev/null 2>&1; then
		install_launch_agent "com.evansenter.sysload.plist"
	fi
}

# Remove dangling symlinks left behind when this repo drops a file or its clone
# moves. Only reclaims links this repo created: a link whose target still exists
# is in use, and a dangling link that points anywhere else belongs to the user.
sweep_dangling_symlinks() {
	local dotfiles_dir repo_name
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	repo_name="$(basename "$dotfiles_dir")"

	# Look in ~ itself, then in the directories this repo links into. .openclaw and
	# .hermes are no longer mirrored under home/, but older machines have them.
	local roots=() dir
	for dir in .bin .claude .config .gemini .hermes .local/bin .openclaw .ssh .vim; do
		[[ -d "$HOME/$dir" && ! -L "$HOME/$dir" ]] && roots+=("$HOME/$dir")
	done

	local link target rel
	while IFS= read -r -d '' link; do
		[[ -e "$link" ]] && continue
		target="$(readlink "$link")"
		rel="${link#"$HOME"/}"
		case "$target" in
			# This checkout.
			"$dotfiles_dir"/home/*|"$dotfiles_dir"/vendor/*) ;;
			# A clone that has since moved: the link records its old location. For
			# home/ the path must mirror the link's own, so an unreachable user
			# path (a detached volume, say) isn't mistaken for one of ours.
			*/"$repo_name"/home/"$rel") ;;
			*/"$repo_name"/vendor/*-catppuccin/*) ;;
			*) continue ;;
		esac
		echo "Removing dangling symlink: $link"
		rm -f "$link"
		# Drop the directory too if that emptied it; a no-op otherwise.
		dir="$(dirname "$link")"
		[[ "$dir" == "$HOME" ]] || rmdir "$dir" 2>/dev/null || true
	done < <(
		find "$HOME" -maxdepth 1 -type l -print0 2>/dev/null
		[[ ${#roots[@]} -eq 0 ]] || find "${roots[@]}" -maxdepth 4 -type l -print0 2>/dev/null
	)
}

cleanup_legacy_configs() {
	# The iTerm2 dynamic profile, dropped in #320 along with the hook that created
	# it. Its link pointed into preferences/, which sweep_dangling_symlinks doesn't
	# cover. Only remove it when it's dangling, so a dynamic profile someone
	# deliberately put here later survives.
	local iterm_dynamic_profile="$HOME/Library/Application Support/iTerm2/DynamicProfiles/dotfiles-profile.json"
	if [[ -L "$iterm_dynamic_profile" && ! -e "$iterm_dynamic_profile" ]]; then
		echo "Removing legacy iTerm2 dynamic profile symlink: $iterm_dynamic_profile"
		rm -f "$iterm_dynamic_profile"
	fi

	# Drop legacy binaries installed by previous bootstrap versions.
	# whisper-cli was built from source on Linux only (the apt path); on macOS
	# /usr/local/bin/whisper-cli is a Homebrew symlink — leave it for brew.
	if [[ "$(uname)" == "Linux" ]] && [[ -f "/usr/local/bin/whisper-cli" && ! -L "/usr/local/bin/whisper-cli" ]]; then
		sudo -n rm -f "/usr/local/bin/whisper-cli" 2>/dev/null || true
	fi
}

cleanup_legacy_cron() {
	# cargo-sweep is handled by LaunchAgent (com.user.cargo-sweep.plist)
	# Remove legacy cron entry if present
	if crontab -l 2>/dev/null | grep -qF "cargo-sweep-all"; then
		echo "Removing legacy cargo-sweep cron job (now a LaunchAgent)..."
		crontab -l 2>/dev/null | grep -vF "cargo-sweep-all" | crontab -
	fi
}

# Pull, then restart if the pull rewrote this script.
#
# Bash reads a script lazily, by byte offset, as it executes. `git pull` rewrites
# bootstrap.sh in place whenever an update touches it, which shifts the
# interpreter's next read into unrelated content — the run then derails silently,
# with no error and no exit code. Observed on 2026-08-02: a `-p` run stopped right
# after `brew bundle` and never reached sync_dotfiles, even though the brew call is
# wrapped in `|| echo "...(continuing)"` that never printed. The code still
# executing was not the code on disk.
#
# Re-exec'ing hands the rest of the run to a fresh interpreter reading the new
# file from byte zero. It happens inside this function, which bash has already
# parsed in full, so we get out before the corrupted read can occur.
pull_latest() {
	if [[ -n "${DOTFILES_BOOTSTRAP_REEXECED:-}" ]]; then
		# Done its job — drop it so it doesn't ride along into brew, npm,
		# launchctl, .macos, or any nested bootstrap run.
		unset DOTFILES_BOOTSTRAP_REEXECED
		echo "Already pulled before restarting; skipping."
		return 0
	fi

	echo "Pulling latest changes from origin/main..."
	local before after
	before="$(cksum < "$BOOTSTRAP_SCRIPT")"
	git pull origin main
	after="$(cksum < "$BOOTSTRAP_SCRIPT")"

	if [[ "$before" != "$after" ]]; then
		echo "bootstrap.sh was updated by the pull — restarting with the new version..."
		export DOTFILES_BOOTSTRAP_REEXECED=1
		exec "$BOOTSTRAP_SCRIPT" ${BOOTSTRAP_ARGS[@]+"${BOOTSTRAP_ARGS[@]}"}
	fi
}

prompt_ai_install() {
	# Ask once whether to install AI assistant packages (Claude, Antigravity).
	# Result is cached in INSTALL_AI for the rest of the run.
	if [[ -n "$INSTALL_AI" ]]; then
		return 0
	fi

	# Skip prompt if Claude or AGY is already installed (treat as an AI machine)
	# (command -v doesn't execute the binary, so Santa won't block it)
	if command -v claude >/dev/null 2>&1 || command -v agy >/dev/null 2>&1; then
		export INSTALL_AI=true
		return 0
	fi

	# Non-interactive with no other signal: default to skip, but say so. This gate
	# also controls the Claude Code symlinks and MCP registration, so a silent skip
	# makes a partial install indistinguishable from a full one.
	if [[ ! -t 0 ]]; then
		export INSTALL_AI=false
		echo "Non-interactive shell: skipping AI assistant setup (Claude/agy symlinks, MCP servers, Brewfile.ai, pip packages)." >&2
		echo "  To include it, re-run with INSTALL_AI=true." >&2
		return 0
	fi

	echo ""
	echo "AI assistant setup (Claude, Antigravity, MCP servers):"
	echo "  1) Install (default)"
	echo "  2) Skip"
	read -p "Choose [1/2]: " -n 1 -r ai_choice
	echo ""

	if [[ "$ai_choice" == "2" ]]; then
		export INSTALL_AI=false
	else
		export INSTALL_AI=true
	fi
}

prompt_tailscale_install() {
	# Ask once whether to install Tailscale.
	# Result is cached in INSTALL_TAILSCALE for the rest of the run.
	if [[ -n "$INSTALL_TAILSCALE" ]]; then
		return 0
	fi

	# Skip prompt if already installed
	if command -v tailscale >/dev/null 2>&1; then
		export INSTALL_TAILSCALE=true
		return 0
	fi

	# Non-interactive: default to skip (install script may not support this distro)
	if [[ ! -t 0 ]]; then
		export INSTALL_TAILSCALE=false
		echo "Non-interactive shell: skipping Tailscale setup (set INSTALL_TAILSCALE=true to include)." >&2
		return 0
	fi

	echo ""
	echo "Tailscale setup (VPN/mesh networking):"
	echo "  1) Install (default)"
	echo "  2) Skip"
	read -p "Choose [1/2]: " -n 1 -r ts_choice
	echo ""

	if [[ "$ts_choice" == "2" ]]; then
		export INSTALL_TAILSCALE=false
	else
		export INSTALL_TAILSCALE=true
	fi
}

install_steamos_packages() {
	# SteamOS has an immutable filesystem — no sudo, no pacman (wiped on updates).
	# Install pre-built binaries to ~/.local/bin instead.
	echo "Installing packages for SteamOS..."
	mkdir -p "$HOME/.local/bin"

	# GitHub release binaries (tarballs/zips)
	install_github_binary "cli/cli" "gh" "gh_{version_no_v}_linux_amd64.tar.gz" 1
	install_github_binary "jesseduffield/lazygit" "lazygit" "lazygit_{version_no_v}_Linux_x86_64.tar.gz"
	install_github_binary "dandavison/delta" "delta" "delta-{version_no_v}-x86_64-unknown-linux-musl.tar.gz" 1
	install_github_binary "sharkdp/bat" "bat" "bat-{version}-x86_64-unknown-linux-musl.tar.gz" 1
	install_github_binary "eza-community/eza" "eza" "eza_x86_64-unknown-linux-musl.tar.gz"
	install_github_binary "BurntSushi/ripgrep" "rg" "ripgrep-{version}-x86_64-unknown-linux-musl.tar.gz" 1
	install_github_binary "sharkdp/fd" "fd" "fd-{version}-x86_64-unknown-linux-musl.tar.gz" 1
	install_github_binary "koalaman/shellcheck" "shellcheck" "shellcheck-{version}.linux.x86_64.tar.xz" 1
	install_github_binary "ajeetdsouza/zoxide" "zoxide" "zoxide-{version_no_v}-x86_64-unknown-linux-musl.tar.gz"
	install_github_binary "aristocratos/btop" "btop" "btop-x86_64-unknown-linux-musl.tbz" 2
	install_github_binary "charmbracelet/glow" "glow" "glow_{version_no_v}_Linux_x86_64.tar.gz"
	install_github_binary "boyter/scc" "scc" "scc_Linux_x86_64.tar.gz"
	install_github_binary "helix-editor/helix" "hx" "helix-{version}-x86_64-linux.tar.xz" 1
	install_github_binary "sxyazi/yazi" "yazi" "yazi-x86_64-unknown-linux-musl.zip"
	install_github_binary "zellij-org/zellij" "zellij" "zellij-x86_64-unknown-linux-musl.tar.gz"

	# Raw binaries (single file downloads, not archives)
	if ! command -v jq >/dev/null 2>&1; then
		echo "Installing jq..."
		curl -fsSL "https://github.com/jqlang/jq/releases/latest/download/jq-linux-amd64" -o "$HOME/.local/bin/jq"
		chmod +x "$HOME/.local/bin/jq"
	fi
	if ! command -v direnv >/dev/null 2>&1; then
		echo "Installing direnv..."
		curl -fsSL "https://github.com/direnv/direnv/releases/latest/download/direnv.linux-amd64" -o "$HOME/.local/bin/direnv"
		chmod +x "$HOME/.local/bin/direnv"
	fi

	# Install Tailscale (static binary + system service)
	prompt_tailscale_install
	if [[ "$INSTALL_TAILSCALE" == true ]] && ! command -v tailscale >/dev/null 2>&1; then
		echo "Installing Tailscale..."
		local ts_version
		ts_version=$(curl -fsSL "https://pkgs.tailscale.com/stable/" | grep -oP 'tailscale_\K[0-9.]+(?=_amd64\.tgz)' | head -1 || true)
		if [[ -n "$ts_version" ]]; then
			curl -fsSL "https://pkgs.tailscale.com/stable/tailscale_${ts_version}_amd64.tgz" -o /tmp/tailscale.tgz
			tar xf /tmp/tailscale.tgz -C /tmp
			cp "/tmp/tailscale_${ts_version}_amd64/tailscale" "$HOME/.local/bin/tailscale"
			cp "/tmp/tailscale_${ts_version}_amd64/tailscaled" "$HOME/.local/bin/tailscaled"
			chmod +x "$HOME/.local/bin/tailscale" "$HOME/.local/bin/tailscaled"
			rm -rf /tmp/tailscale.tgz "/tmp/tailscale_${ts_version}_amd64"
			echo "  Tailscale installed. Run: sudo tailscaled & && sudo tailscale up"
		else
			echo "  Warning: Failed to fetch Tailscale version, skipping Tailscale install"
		fi
	fi

	# Install Go to ~/.local (not /usr/local)
	if ! command -v go >/dev/null 2>&1; then
		echo "Installing Go..."
		local go_version
		go_version=$(curl -fsSL "https://go.dev/VERSION?m=text" | head -1)
		if [[ -n "$go_version" ]]; then
			curl -fsSL "https://go.dev/dl/${go_version}.linux-amd64.tar.gz" -o /tmp/go.tar.gz
			rm -rf "$HOME/.local/go"
			tar -C "$HOME/.local" -xzf /tmp/go.tar.gz
			rm /tmp/go.tar.gz
			# Symlink go binaries to ~/.local/bin
			ln -sf "$HOME/.local/go/bin/go" "$HOME/.local/bin/go"
			ln -sf "$HOME/.local/go/bin/gofmt" "$HOME/.local/bin/gofmt"
		else
			echo "Warning: Failed to fetch Go version, skipping Go install"
		fi
	fi

	# Node.js via nvm (no system access needed)
	if ! command -v node >/dev/null 2>&1; then
		echo "Installing Node.js via nvm..."
		export NVM_DIR="$HOME/.nvm"
		if [[ ! -d "$NVM_DIR" ]]; then
			curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh | bash
		fi
		# shellcheck disable=SC1091
		[[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
		nvm install --lts
	fi

	# Install JetBrains Mono Nerd Font (user-local)
	if command -v fc-list >/dev/null 2>&1 && ! fc-list | grep -qi "JetBrainsMono Nerd Font"; then
		echo "Installing JetBrains Mono Nerd Font..."
		mkdir -p ~/.local/share/fonts
		curl -fLo /tmp/JetBrainsMono.zip "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.zip"
		unzip -o /tmp/JetBrainsMono.zip -d ~/.local/share/fonts/
		rm /tmp/JetBrainsMono.zip
		fc-cache -f
	fi
}

install_apt_packages() {
	echo "Installing packages via apt..."
	local packages=(
		bat btop cmake delta direnv eza fd ffmpeg fontconfig
		gh git jq python3-numpy ripgrep shellcheck testdisk
		tmux unzip vim watch xclip zoxide
	)
	local to_install=()
	for pkg in "${packages[@]}"; do
		local apt_pkg="$pkg"
		case "$pkg" in
			delta) apt_pkg="git-delta" ;;
			fd) apt_pkg="fd-find" ;;
		esac
		if ! dpkg -s "$apt_pkg" &>/dev/null; then
			to_install+=("$apt_pkg")
		fi
	done

	if [[ ${#to_install[@]} -gt 0 ]]; then
		echo "Installing: ${to_install[*]}"
		sudo apt-get update
		sudo apt-get install -y "${to_install[@]}"
	else
		echo "All apt packages already installed"
	fi

	# Install Tailscale via official apt repo
	prompt_tailscale_install
	if [[ "$INSTALL_TAILSCALE" == true ]] && ! command -v tailscale >/dev/null 2>&1; then
		echo "Installing Tailscale..."
		curl -fsSL https://tailscale.com/install.sh | sh || echo "  Warning: Failed to install Tailscale (unsupported OS or network issue?)"
	fi

	# Install Node.js 22 via NodeSource
	if ! command -v node >/dev/null 2>&1; then
		echo "Installing Node.js 22..."
		curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
		sudo apt-get install -y nodejs
	fi

	# snap packages
	if command -v snap >/dev/null 2>&1; then
		if ! command -v hx >/dev/null 2>&1; then
			echo "Installing Helix..."
			sudo snap install helix --classic
		fi
		if ! command -v yazi >/dev/null 2>&1; then
			echo "Installing Yazi..."
			sudo snap install yazi --classic
		fi
		if ! command -v zellij >/dev/null 2>&1; then
			echo "Installing Zellij..."
			sudo snap install zellij --classic
		fi
		if ! command -v scc >/dev/null 2>&1; then
			echo "Installing scc..."
			sudo snap install scc
		fi
		if ! command -v gradle >/dev/null 2>&1; then
			echo "Installing gradle..."
			sudo snap install gradle --classic
		fi
	fi

	# Install lazygit
	if ! command -v lazygit >/dev/null 2>&1; then
		echo "Installing lazygit..."
		LAZYGIT_VERSION=$(curl -s "https://api.github.com/repos/jesseduffield/lazygit/releases/latest" | grep -Po '"tag_name": "v\K[^"]*')
		curl -Lo /tmp/lazygit.tar.gz "https://github.com/jesseduffield/lazygit/releases/latest/download/lazygit_${LAZYGIT_VERSION}_Linux_x86_64.tar.gz"
		sudo tar xf /tmp/lazygit.tar.gz -C /usr/local/bin lazygit
		rm /tmp/lazygit.tar.gz
	fi

	# Install Go
	if ! command -v go >/dev/null 2>&1; then
		echo "Installing Go..."
		local go_version
		go_version=$(curl -fsSL "https://go.dev/VERSION?m=text" | head -1)
		if [[ -n "$go_version" ]]; then
			curl -fsSL "https://go.dev/dl/${go_version}.linux-amd64.tar.gz" -o /tmp/go.tar.gz
			sudo rm -rf /usr/local/go
			sudo tar -C /usr/local -xzf /tmp/go.tar.gz
			rm /tmp/go.tar.gz
		else
			echo "Warning: Failed to fetch Go version, skipping Go install"
		fi
	fi

	# Install glow (terminal markdown viewer)
	if ! command -v glow >/dev/null 2>&1; then
		echo "Installing glow..."
		sudo mkdir -p /etc/apt/keyrings
		curl -fsSL https://repo.charm.sh/apt/gpg.key | sudo gpg --yes --dearmor -o /etc/apt/keyrings/charm.gpg
		echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" | sudo tee /etc/apt/sources.list.d/charm.list
		sudo apt-get update
		sudo apt-get install -y glow
	fi

	# Install bazelisk
	install_npm_package "bazelisk" "bazelisk" "@bazel/bazelisk"

	# Create fd alias (Debian/Ubuntu installs as fdfind)
	if command -v fdfind >/dev/null 2>&1 && ! command -v fd >/dev/null 2>&1; then
		sudo ln -sf "$(which fdfind)" /usr/local/bin/fd
	fi

	# Install JetBrains Mono Nerd Font
	if ! fc-list | grep -qi "JetBrainsMono Nerd Font"; then
		echo "Installing JetBrains Mono Nerd Font..."
		mkdir -p ~/.local/share/fonts
		curl -fLo /tmp/JetBrainsMono.zip "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.zip"
		unzip -o /tmp/JetBrainsMono.zip -d ~/.local/share/fonts/
		rm /tmp/JetBrainsMono.zip
		fc-cache -fv
	fi

}

# Packages common to all Linux distros (user-local installs, no sudo)
install_linux_common_packages() {
	# Install Rust via rustup
	if ! command -v rustup >/dev/null 2>&1; then
		echo "Installing Rust via rustup..."
		if curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable; then
			# shellcheck disable=SC1091
			[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
		else
			echo "  Warning: Failed to install Rust (network issue?)"
		fi
	fi

	# Install uv (Python package manager)
	if ! command -v uv >/dev/null 2>&1; then
		echo "Installing uv..."
		curl -LsSf https://astral.sh/uv/install.sh | sh || echo "  Warning: Failed to install uv (network issue?)"
	fi
	# The uv installer only edits shell rc files; expose ~/.local/bin to this run so
	# update_packages can find uv (and the tools it installs) on a first bootstrap.
	[[ -d "$HOME/.local/bin" && ":$PATH:" != *":$HOME/.local/bin:"* ]] && export PATH="$HOME/.local/bin:$PATH"

	# Install atuin (shell history)
	if ! command -v atuin >/dev/null 2>&1; then
		echo "Installing atuin..."
		curl --proto '=https' --tlsv1.2 -LsSf https://setup.atuin.sh | sh || echo "  Warning: Failed to install atuin (network issue?)"
	fi

	# Install tldr
	install_npm_package "tldr" "tldr"

	# Install sccache (requires a C compiler for cargo build)
	if ! command -v sccache >/dev/null 2>&1; then
		if command -v cargo >/dev/null 2>&1 && command -v cc >/dev/null 2>&1; then
			echo "Installing sccache..."
			cargo install sccache --locked
		else
			echo "Skipping sccache (requires cargo and cc)"
		fi
	fi

	# Install fzf from git (distro versions are often too old)
	if [[ ! -d "$HOME/.fzf" ]]; then
		echo "Installing fzf from git..."
		git clone --depth 1 https://github.com/junegunn/fzf.git "$HOME/.fzf"
		"$HOME/.fzf/install" --all --no-bash --no-fish
	elif [[ -d "$HOME/.fzf/.git" ]]; then
		echo "Updating fzf..."
		git -C "$HOME/.fzf" pull --ff-only
		"$HOME/.fzf/install" --all --no-bash --no-fish
	fi

	# Configure npm to use user-owned global directory (avoids permission issues)
	# Skip if using nvm (nvm manages its own prefix)
	if command -v npm >/dev/null 2>&1 && [[ -z "${NVM_DIR:-}" ]]; then
		mkdir -p "$HOME/.npm-global"
		npm config set prefix "$HOME/.npm-global"
	fi
}

install_packages() {
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

	if [[ "$(uname)" == "Darwin" ]]; then
		# macOS - use Homebrew
		if ! command -v brew >/dev/null 2>&1; then
			echo "Installing Homebrew..."
			/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
			if [[ -f "/opt/homebrew/bin/brew" ]]; then
				eval "$(/opt/homebrew/bin/brew shellenv)"
			elif [[ -f "/usr/local/bin/brew" ]]; then
				eval "$(/usr/local/bin/brew shellenv)"
			fi
		else
			echo "Updating Homebrew..."
			brew update
		fi

		install_brew_packages
		run_brew_hooks

	else
		# Linux
		if is_steamos; then
			install_steamos_packages
		elif command -v apt-get >/dev/null 2>&1; then
			install_apt_packages
		else
			echo "Skipping package installation (unsupported Linux distro)"
		fi

		install_linux_common_packages
	fi
}

update_packages() {
	if [[ "$(uname)" == "Darwin" ]]; then
		if command -v softwareupdate >/dev/null 2>&1; then
			echo "Checking for macOS software updates..."
			softwareupdate --list
		fi
	else
		if is_steamos; then
			echo "SteamOS packages are static binaries. Re-run with -i to reinstall."
		elif command -v apt-get >/dev/null 2>&1; then
			echo "Updating apt packages..."
			sudo apt-get update
			sudo apt-get upgrade -y
			sudo apt-get autoremove -y

			if command -v snap >/dev/null 2>&1; then
				echo "Refreshing snap packages..."
				sudo snap refresh
			fi
		fi

		# Update fzf if installed from git
		if [[ -d "$HOME/.fzf/.git" ]]; then
			echo "Updating fzf..."
			git -C "$HOME/.fzf" pull --ff-only
			"$HOME/.fzf/install" --all --no-bash --no-fish
		fi
	fi

	# Update global npm packages
	if command -v npm >/dev/null 2>&1; then
		echo "Updating global npm packages..."
		npm update -g --registry https://registry.npmjs.org/ || true
	fi

	# Update cargo packages
	if command -v cargo >/dev/null 2>&1; then
		if cargo install --list 2>/dev/null | grep -q '^[a-z]'; then
			echo "Updating cargo packages..."
			cargo install-update -a 2>/dev/null || echo "  Tip: install cargo-update for automatic updates (cargo install cargo-update)"
		fi
	fi

	# Install/upgrade piper-tts (text-to-speech) as an isolated uv tool, pinned to
	# Python 3.13. A pip install into the system Python breaks whenever Homebrew
	# bumps python@3: the old interpreter is removed (leaving a dangling `piper`
	# shebang) and onnxruntime lags new Python releases by months, so the
	# reinstall has no wheels to resolve. uv fetches a managed 3.13 if needed.
	prompt_ai_install
	if [[ "$INSTALL_AI" == true ]]; then
		if command -v uv >/dev/null 2>&1; then
			echo "Installing/updating piper-tts..."
			# --force: take over a `piper` entrypoint left by an earlier pip --user install
			uv tool install --upgrade --force --python 3.13 piper-tts || echo "  Warning: Failed to install piper-tts"
		else
			echo "Skipping piper-tts (uv not installed)"
		fi
	fi

	echo "Package updates complete."
}

init_submodules() {
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

	# Check if any submodule is missing
	if [[ -d "$dotfiles_dir/vendor/btop-catppuccin/themes" ]] && \
	   [[ -d "$dotfiles_dir/vendor/bat-catppuccin/themes" ]] && \
	   [[ -d "$dotfiles_dir/vendor/eza-catppuccin/themes" ]] && \
	   [[ -d "$dotfiles_dir/vendor/glamour-catppuccin/themes" ]] && \
	   [[ -d "$dotfiles_dir/vendor/iterm-catppuccin/colors" ]]; then
		return 0
	fi

	if ! command -v git >/dev/null 2>&1; then
		echo "Skipping submodules (git not installed)"
		return 0
	fi

	echo "Initializing submodules..."
	if ! git -C "$dotfiles_dir" submodule update --init; then
		echo "Warning: Failed to initialize submodules"
		echo "  Run manually: git submodule update --init"
	fi
}

install_btop_themes() {
	local btop_themes_dir="$HOME/.config/btop/themes"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local vendor_theme="$dotfiles_dir/vendor/btop-catppuccin/themes/catppuccin_mocha.theme"

	if [[ ! -f "$vendor_theme" ]]; then
		echo "Skipping btop themes (submodule not initialized)"
		return 0
	fi

	mkdir -p "$btop_themes_dir"

	local dest="$btop_themes_dir/catppuccin_mocha.theme"

	if [[ -L "$dest" && "$(readlink "$dest")" == "$vendor_theme" ]]; then
		return 0
	fi

	echo "Symlinking btop theme..."
	ln -sf "$vendor_theme" "$dest"
}


install_bat_themes() {
	local bat_themes_dir="$HOME/.config/bat/themes"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local vendor_theme="$dotfiles_dir/vendor/bat-catppuccin/themes/Catppuccin Mocha.tmTheme"

	if [[ ! -f "$vendor_theme" ]]; then
		echo "Skipping bat themes (submodule not initialized)"
		return 0
	fi

	mkdir -p "$bat_themes_dir"

	local dest="$bat_themes_dir/Catppuccin Mocha.tmTheme"

	if [[ -L "$dest" && "$(readlink "$dest")" == "$vendor_theme" ]]; then
		return 0
	fi

	echo "Symlinking bat theme..."
	ln -sf "$vendor_theme" "$dest"

	# Rebuild bat cache if bat is installed (batcat on Debian/Ubuntu)
	local bat_cmd=""
	if command -v bat >/dev/null 2>&1; then
		bat_cmd="bat"
	elif command -v batcat >/dev/null 2>&1; then
		bat_cmd="batcat"
	fi

	if [[ -n "$bat_cmd" ]]; then
		echo "Rebuilding bat theme cache..."
		$bat_cmd cache --build
	fi
}

install_brew_packages() {
	if ! command -v brew >/dev/null 2>&1; then
		echo "Skipping Homebrew packages (brew not installed)"
		echo "  Install from: https://brew.sh"
		return 0
	fi

	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local brewfile="$dotfiles_dir/Brewfile"

	if [[ ! -f "$brewfile" ]]; then
		return 0
	fi

	# Prompt early so INSTALL_AI is available for Brewfile.ai and hooks
	prompt_ai_install

	local temp_pip_conf=false
	# Check if we need to temporarily override pip.conf to bypass corporate mirror issues for gcloud-cli
	if [[ "$(uname)" == "Darwin" ]] && [[ -f "/Library/Application Support/pip/pip.conf" ]]; then
		if [[ ! -f "$HOME/.config/pip/pip.conf" ]]; then
			echo "Temporarily configuring PyPI mirror for Homebrew Python dependencies..."
			mkdir -p "$HOME/.config/pip"
			echo -e "[global]\nindex-url = https://pypi.org/simple" > "$HOME/.config/pip/pip.conf"
			temp_pip_conf=true
			# Guarantee cleanup even if a brew bundle below aborts under set -euo
			# pipefail. A leftover temp file would otherwise mask the corporate
			# pip.conf on every subsequent run (the guard above skips re-creating
			# it once $HOME/.config/pip/pip.conf exists).
			trap 'rm -f "$HOME/.config/pip/pip.conf"' EXIT
		fi
	fi

	echo "Installing Homebrew packages..."
	# Use --adopt to take ownership of existing apps instead of erroring.
	# Tolerate a non-zero exit (e.g. a `mas` entry failing because the machine
	# isn't signed into the App Store) so Phase 1 doesn't abort before
	# sync_dotfiles runs — brew bundle already reports which packages failed.
	HOMEBREW_CASK_OPTS="--adopt" brew bundle --file="$brewfile" \
		|| echo "  Warning: some Homebrew packages failed to install (continuing)."

	# Conditionally install AI assistant packages (Claude, agent CLI tools)
	prompt_ai_install
	if [[ "$INSTALL_AI" == true ]]; then
		local ai_brewfile="$dotfiles_dir/Brewfile.ai"
		if [[ -f "$ai_brewfile" ]]; then
			echo "Installing AI assistant packages..."
			HOMEBREW_CASK_OPTS="--adopt" brew bundle --file="$ai_brewfile" \
				|| echo "  Warning: some AI Homebrew packages failed to install (continuing)."
		fi
	fi

	# Remove the temporary pip.conf on the success path and clear the
	# safety-net trap (cleanup only ran via the trap on an early abort).
	if [[ "$temp_pip_conf" == true ]]; then
		rm -f "$HOME/.config/pip/pip.conf"
		trap - EXIT
		echo "Removed temporary PyPI mirror override."
	fi
}

run_brew_hooks() {
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local hooks_dir="$dotfiles_dir/brew-hooks"

	if [[ ! -d "$hooks_dir" ]]; then
		return 0
	fi

	for hook in "$hooks_dir"/*.sh; do
		if [[ -f "$hook" && -x "$hook" ]]; then
			"$hook"
		fi
	done
}

install_eza_theme() {
	local eza_config_dir="$HOME/.config/eza"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local vendor_theme="$dotfiles_dir/vendor/eza-catppuccin/themes/mocha/catppuccin-mocha-mauve.yml"

	if [[ ! -f "$vendor_theme" ]]; then
		echo "Skipping eza theme (submodule not initialized)"
		return 0
	fi

	mkdir -p "$eza_config_dir"

	local dest="$eza_config_dir/theme.yml"

	if [[ -L "$dest" && "$(readlink "$dest")" == "$vendor_theme" ]]; then
		return 0
	fi

	echo "Symlinking eza theme..."
	ln -sf "$vendor_theme" "$dest"
}

install_glamour_theme() {
	local glamour_dir="$HOME/.config/glamour"
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local vendor_theme="$dotfiles_dir/vendor/glamour-catppuccin/themes/catppuccin-mocha.json"

	if [[ ! -f "$vendor_theme" ]]; then
		echo "Skipping glamour theme (submodule not initialized)"
		return 0
	fi

	mkdir -p "$glamour_dir"

	local dest="$glamour_dir/catppuccin-mocha.json"

	if [[ -L "$dest" && "$(readlink "$dest")" == "$vendor_theme" ]]; then
		return 0
	fi

	echo "Symlinking glamour theme..."
	ln -sf "$vendor_theme" "$dest"
}

install_yazi_flavor() {
	local ya_cmd=""
	if command -v ya >/dev/null 2>&1; then
		ya_cmd="ya"
	elif command -v yazi.ya >/dev/null 2>&1; then
		ya_cmd="yazi.ya"
	else
		return 0
	fi

	# Install catppuccin-mocha flavor if not present
	if ! $ya_cmd pkg list 2>/dev/null | grep -q "catppuccin-mocha"; then
		echo "Installing yazi catppuccin-mocha flavor..."
		$ya_cmd pkg add yazi-rs/flavors:catppuccin-mocha || true
	fi
}

install_zellij_plugins() {
	local plugins_dir="$HOME/.config/zellij/plugins"

	mkdir -p "$plugins_dir"

	# Install zellij-autolock if not present
	if [[ ! -f "$plugins_dir/zellij-autolock.wasm" ]]; then
		echo "Installing zellij-autolock plugin..."
		curl -fsSL "https://github.com/fresh2dev/zellij-autolock/releases/latest/download/zellij-autolock.wasm" \
			-o "$plugins_dir/zellij-autolock.wasm"
	fi

	# Install zellij-forgot if not present
	if [[ ! -f "$plugins_dir/zellij-forgot.wasm" ]]; then
		echo "Installing zellij-forgot plugin..."
		curl -fsSL "https://github.com/karimould/zellij-forgot/releases/latest/download/zellij_forgot.wasm" \
			-o "$plugins_dir/zellij-forgot.wasm"
	fi

	# Install zjstatus if not present
	if [[ ! -f "$plugins_dir/zjstatus.wasm" ]]; then
		echo "Installing zjstatus plugin..."
		curl -fsSL "https://github.com/dj95/zjstatus/releases/latest/download/zjstatus.wasm" \
			-o "$plugins_dir/zjstatus.wasm"
	fi
}

install_claude_mcp_servers() {
	if ! command -v claude >/dev/null 2>&1; then
		echo "Skipping MCP servers (claude not installed)"
		return 0
	fi

	# Test that claude can actually execute (may be blocked by security software)
	local mcp_list
	if ! mcp_list=$(claude mcp list 2>/dev/null); then
		echo "Skipping MCP servers (claude blocked or not working)"
		return 0
	fi

	# Install GitHub MCP server if not configured
	# Official remote server (the old npx @modelcontextprotocol/server-github
	# package is deprecated/archived). ${GITHUB_TOKEN} is single-quoted so it's
	# stored literally — Claude Code expands env placeholders at request time.
	# Replace that old package where it's still registered. Needs GITHUB_TOKEN,
	# since the old entry may hold the only working token.
	if echo "$mcp_list" | grep -q '^github:.*server-github'; then
		if [[ -n "${GITHUB_TOKEN:-}" ]]; then
			echo "Removing deprecated GitHub MCP server..."
			claude mcp remove -s user github && mcp_list="$(echo "$mcp_list" | grep -v '^github:' || true)"
		else
			echo "  Warning: deprecated GitHub MCP server kept; set GITHUB_TOKEN in ~/.extra and re-run to replace it."
		fi
	fi
	if ! echo "$mcp_list" | grep -q '^github:'; then
		echo "Installing GitHub MCP server..."
		# shellcheck disable=SC2016
		claude mcp add --transport http -s user github https://api.githubcopilot.com/mcp/ --header 'Authorization: Bearer ${GITHUB_TOKEN}'

		if [[ -z "${GITHUB_TOKEN:-}" ]]; then
			echo "  Warning: GITHUB_TOKEN not set. Add to ~/.extra:"
			echo "    export GITHUB_TOKEN=\"ghp_your_token_here\""
		fi
	fi

	# Install Obsidian MCP server if not configured
	if ! echo "$mcp_list" | grep -q '^obsidian:'; then
		if is_gateway_host; then
			install_npm_package "obsidian-mcp-server" "Obsidian MCP Server"
			claude mcp add --transport http -s user obsidian http://localhost:3010/mcp

			if [[ -z "${OBSIDIAN_API_KEY:-}" ]]; then
				echo "  Warning: OBSIDIAN_API_KEY not set. Add to ~/.extra:"
				echo "    export OBSIDIAN_API_KEY=\"your-api-key-here\""
			fi
		else
			claude mcp add --transport http -s user obsidian "https://${GATEWAY_HOST}/obsidian-mcp/mcp"
		fi
	fi
}

symlink_agy_configs() {
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	local target_claude_md="$dotfiles_dir/home/.claude/CLAUDE.md"

	# Symlink global GEMINI.md to dotfiles CLAUDE.md for single source of truth
	# Target is directly under dotfiles home/ so uninstall.sh reclaims it automatically
	if [[ -f "$target_claude_md" ]]; then
		mkdir -p "$HOME/.gemini"
		local dest_gemini="$HOME/.gemini/GEMINI.md"
		if [[ ! -L "$dest_gemini" || "$(readlink "$dest_gemini")" != "$target_claude_md" ]]; then
			rm -f "$dest_gemini"
			ln -s "$target_claude_md" "$dest_gemini"
			echo "Linked: ~/.gemini/GEMINI.md -> $target_claude_md"
		fi
	fi
}

install_agy_mcp_servers() {
	if ! command -v agy >/dev/null 2>&1; then
		echo "Skipping agy MCP servers (agy not installed)"
		return 0
	fi

	local mcp_list
	if ! mcp_list=$(agy mcp list 2>/dev/null); then
		echo "Skipping agy MCP servers (agy mcp list failed)"
		return 0
	fi

	# Install GitHub MCP server if not configured
	# ${GITHUB_TOKEN} is single-quoted so it's stored literally — expanded per request
	if ! echo "$mcp_list" | grep -q "github"; then
		echo "Installing agy GitHub MCP server..."
		# shellcheck disable=SC2016
		agy mcp add --header 'Authorization: Bearer ${GITHUB_TOKEN}' github https://api.githubcopilot.com/mcp/ || echo "  Warning: agy mcp add github failed"

		if [[ -z "${GITHUB_TOKEN:-}" ]]; then
			echo "  Warning: GITHUB_TOKEN not set. Add to ~/.extra:"
			echo "    export GITHUB_TOKEN=\"ghp_your_token_here\""
		fi
	fi

	# Install Obsidian MCP server if not configured
	if ! echo "$mcp_list" | grep -q "obsidian"; then
		echo "Installing agy Obsidian MCP server..."
		if is_gateway_host; then
			install_npm_package "obsidian-mcp-server" "Obsidian MCP Server"
			agy mcp add obsidian http://localhost:3010/mcp || echo "  Warning: agy mcp add obsidian failed"

			if [[ -z "${OBSIDIAN_API_KEY:-}" ]]; then
				echo "  Warning: OBSIDIAN_API_KEY not set. Add to ~/.extra:"
				echo "    export OBSIDIAN_API_KEY=\"your-api-key-here\""
			fi
		else
			agy mcp add obsidian "https://${GATEWAY_HOST}/obsidian-mcp/mcp" || echo "  Warning: agy mcp add obsidian failed"
		fi
	fi
}

configure_npm_registry() {
	# Require gcloud and npm to be installed
	if ! command -v gcloud >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
		return 0
	fi

	# Check if user has an active gcloud account
	local active_account
	active_account=$(gcloud config get-value account 2>/dev/null) || return 0
	if [[ -z "$active_account" ]]; then
		return 0
	fi

	local settings
	if settings=$(gcloud artifacts print-settings npm --project=artifact-foundry-prod --repository=ah-3p-staging-npm --location=us 2>/dev/null); then
		echo "Configuring NPM registry credentials via gcloud..."

		# Remove old/expired artifact-foundry-prod lines if present
		if [[ -f "$HOME/.npmrc" ]]; then
			local tmp_npmrc
			tmp_npmrc=$(mktemp)
			grep -v "artifact-foundry-prod" "$HOME/.npmrc" > "$tmp_npmrc" || true
			mv "$tmp_npmrc" "$HOME/.npmrc"
		fi

		# Strip the deprecated always-auth line. Prepend a newline so the first
		# appended line can't concatenate onto an existing ~/.npmrc entry.
		{ printf '\n'; echo "$settings" | { grep -v "always-auth" || true; }; } >> "$HOME/.npmrc"
		echo "NPM registry credentials configured in ~/.npmrc"
	fi
}

sync_dotfiles() {
	# Set default shell to zsh
	set_default_shell

	# Symlink dotfiles from home/ directory to ~
	symlink_dotfiles

	# AI assistant setup (Claude dirs, MCP servers)
	prompt_ai_install
	if [[ "$INSTALL_AI" == true ]]; then
		# Symlink Claude Code directories
		symlink_claude_dir "hooks"
		symlink_claude_dir "commands"
		symlink_claude_dir "contrib"
		symlink_claude_dir "agents"
		symlink_claude_dir "skills"

		# Install Claude Code MCP servers
		install_claude_mcp_servers

		# Configure settings.local.json with remote MCP URLs (skipped on gateway host)
		configure_claude_local_settings

		# Configure Antigravity (AGY) bridge configs & MCP servers
		symlink_agy_configs
		install_agy_mcp_servers
	fi

	# Install tmux plugin manager if needed
	install_tmux_plugin_manager

	# Initialize submodules if needed
	init_submodules

	# Install btop themes from submodule
	install_btop_themes

	# Install bat themes from submodule
	install_bat_themes

	# Install eza theme from submodule
	install_eza_theme

	# Install glamour theme from submodule
	install_glamour_theme

	# Install yazi flavor
	install_yazi_flavor

	# Install zellij plugins
	install_zellij_plugins

	# Install LaunchAgents (macOS) or cron jobs (Linux)
	install_launch_agents
	cleanup_legacy_cron
	cleanup_legacy_configs
	sweep_dangling_symlinks

	# Configure NPM registry auth if authenticated with gcloud
	configure_npm_registry

	# Reload zsh configuration
	if [[ -n "${ZSH_VERSION:-}" ]]; then
		# shellcheck disable=SC1090
		source ~/.zshrc 2>/dev/null || echo "Restart your terminal or run: source ~/.zshrc"
	fi
}

# ==============================================================================
# Main Execution
# ==============================================================================

# Tests source this file to exercise individual functions. `return` is legal at
# the top level of a sourced script and stops here, before any install work.
#
# The BASH_SOURCE test keeps this to genuinely-sourced runs. `return` from an
# *executed* script is an error that set -e turns into an abort, so without it a
# stray BOOTSTRAP_SOURCE_ONLY=1 in the environment would break a normal install —
# including the re-exec'd process in pull_latest, which inherits the environment.
if [[ "${BOOTSTRAP_SOURCE_ONLY:-}" == "1" && "${BASH_SOURCE[0]}" != "$0" ]]; then
	return 0
fi

# Parse arguments
FORCE=false
PULL=false
for arg in "$@"; do
	case "$arg" in
		--force|-f) FORCE=true ;;
		--pull|-p) PULL=true ;;
		--help|-h)
			echo "Usage: ./bootstrap.sh [OPTIONS]"
			echo ""
			echo "Sync dotfiles (symlink home/ to ~)"
			echo ""
			echo "Options:"
			echo "  -f, --force    Skip confirmation prompt"
			echo "  -p, --pull     Also pull latest and install/update packages"
			echo "  -h, --help     Show this help message"
			echo ""
			echo "Environment:"
			echo "  INSTALL_AI=true|false         Opt in/out of AI assistant setup (Claude/agy"
			echo "                                symlinks, MCP servers, Brewfile.ai) without a"
			echo "                                TTY. Unset prompts, or skips on a non-TTY stdin."
			echo "  INSTALL_TAILSCALE=true|false  Opt in/out of Tailscale setup on Linux/SteamOS"
			echo "                                without a TTY. Unset prompts, or skips on a non-TTY stdin."
			exit 0
			;;
	esac
done

# Apply macOS system defaults (faithful snapshot in home/.macos). Only on a full
# `-p` install — it restarts Dock/Finder, so we don't run it on routine `-f` syncs.
apply_macos_defaults() {
	[[ "$(uname)" == "Darwin" ]] || return 0
	local dotfiles_dir
	dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
	if [[ -x "$dotfiles_dir/home/.macos" ]]; then
		bash "$dotfiles_dir/home/.macos" || echo "Warning: some macOS defaults failed to apply"
	fi
}

# Pull, install, and update packages if requested
if [[ "$PULL" == true ]]; then
	pull_latest
	install_packages
	update_packages
fi

# Run with or without confirmation
if [[ "$FORCE" == true ]]; then
	sync_dotfiles
else
	read -p "This will replace existing dotfiles with symlinks. Are you sure? (y/n) " -n 1 -r
	echo ""
	if [[ $REPLY =~ ^[Yy]$ ]]; then
		sync_dotfiles
	fi
fi

# Apply macOS system defaults on a full install only (after symlinks are in place).
if [[ "$PULL" == true ]]; then
	apply_macos_defaults
fi
