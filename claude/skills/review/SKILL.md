---
name: review
description: Start a turn-based review of your changes that the user runs from Neovim. Use when the user asks to review your diff in Neovim.
argument-hint: "[base revision]"
---

Call `mcp__nvim-review__review` with action `start`, passing `$ARGUMENTS` as `base` if there is one. Tell the user what it answered, then stop.
