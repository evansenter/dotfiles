# Brewfile - Homebrew dependencies
# Install: brew bundle
# With existing apps: HOMEBREW_CASK_OPTS="--adopt" brew bundle

# CLI Tools
brew "actionlint"             # GitHub Actions linting (make lint)
brew "bat"                    # Cat with syntax highlighting
brew "btop"                   # System monitor
brew "eza"                    # Modern ls
brew "fd"                     # Fast find alternative
brew "fzf"                    # Fuzzy finder
brew "gh"                     # GitHub CLI
brew "git"                    # Version control
brew "git-delta"              # Better git diffs
brew "helix"                  # Modal text editor
brew "jq"                     # JSON processor
brew "lazygit"                # Git TUI
brew "ripgrep"                # Fast grep
brew "shellcheck"             # Shell script linting
brew "terminal-notifier" if OS.mac?  # macOS notifications
brew "mas" if OS.mac?               # Mac App Store CLI
brew "vim"                    # Text editor
brew "yazi"                   # Terminal file manager
brew "zellij"                 # Terminal workspace
brew "zoxide"                 # Smart cd command
brew "zsh-autosuggestions"    # Suggest commands from history as you type
brew "zsh-syntax-highlighting" # Color commands as you type
brew "atuin"                  # Shell history search/sync
brew "direnv"                 # Directory-specific env vars
brew "glow"                   # Terminal markdown viewer
brew "tlrc"                   # Simplified man pages (tldr client)
brew "watch"                  # Run command periodically

# Languages & Runtimes
brew "go"
brew "node"
brew "rustup"                 # Requires: rustup default stable
brew "uv"                     # Python package manager

# Build Tools
brew "bazelisk"               # Bazel wrapper
brew "cmake"
brew "sccache"                # Compile cache

# Xcode-dependent (skipped if Xcode not installed)
if File.directory?("/Applications/Xcode.app")
  brew "xcodegen"
end

# Python Libraries
brew "numpy"                  # IAP tunnel perf (gcloud)


# Utilities
brew "ffmpeg"
brew "scc"                    # Code line counter

# Casks - Dev Tools
cask "iterm2"                 # Requires: post-install config


# Casks - Apps
cask "google-chrome"
cask "iina"                   # Video player
cask "obsidian"               # Note-taking
cask "spotify"
cask "stats"                  # Menu bar system monitor
cask "steam"
cask "transmission"             # BitTorrent client
cask "whatsapp"

# Gateway-only (mac-mini): same hostname match as is_gateway_host in bootstrap.sh
require "socket"
if Socket.gethostname.split(".").first.match?(/\Amac-mini(-\d+)?\z/)
  cask "jellyfin"             # Media server (http://localhost:8096)
end

# Casks - Fonts
cask "font-jetbrains-mono-nerd-font"


# Casks - Cloud
cask "gcloud-cli"             # Requires: gcloud init

# Mac App Store Apps
mas "Amphetamine", id: 937984704 if OS.mac?
mas "Infuse", id: 1136220934 if OS.mac?
