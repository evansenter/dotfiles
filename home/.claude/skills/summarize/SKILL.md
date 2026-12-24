---
name: summarize
description: "Summarize URLs, articles, PDFs, YouTube videos, and audio with the `summarize` CLI when it's installed. Use when the user asks for a summary, TLDR, or the gist of a link or media file."
---

# Summarize

## Summarize CLI (Preferred for URLs/Media)

If the `summarize` CLI is installed, use it for URLs, YouTube, PDFs, and audio:

```bash
# Install
brew install summarize

# Summarize a URL (cli/claude/sonnet = the current Sonnet, through Claude Code)
summarize "https://example.com/article" --model cli/claude/sonnet

# Summarize a PDF
summarize "/path/to/file.pdf" --model cli/claude/sonnet

# Summarize a YouTube video
summarize "https://youtu.be/dQw4w9WgXcQ" --youtube auto

# Control output length
summarize "https://example.com" --length short    # short/medium/long/xl/xxl
summarize "https://example.com" --length 500      # character count

# Extract content without summarizing
summarize "https://example.com" --extract-only

# JSON output
summarize "https://example.com" --json
```

**Configuration:** `~/.summarize/config.json` for default model/preferences.

**Recommended model:** `cli/claude/sonnet`. It runs through the `claude` CLI, so it follows the `sonnet` alias to the current version and needs no API key. Other providers need their own key: ANTHROPIC_API_KEY (with a full `anthropic/<model-id>`), GEMINI_API_KEY, OPENAI_API_KEY, or XAI_API_KEY.

CLI models can't read a PDF or image from a URL. Download it first and pass the local path.

**Set default model:** Add to `~/.summarize/config.json`:
```json
{"model": "cli/claude/sonnet"}
```

## Without the CLI

For code, git history, issues, PRs, and anything the CLI can't reach, read the content directly and summarize it yourself. Lead with what matters most to the reader, keep specific names, numbers, and dates, and size the summary to the material and the question — a PR summary should cover status, key decisions, and blockers.
