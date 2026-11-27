# Claude Usage Widget

A small desktop widget for macOS that shows the Claude plan limits. Made by João Matos.

![Large](docs/widget-large.png) ![Medium](docs/widget-medium.png) ![Small](docs/widget-small.png)

*Screenshots use made-up numbers (`--snapshot docs/widget.png --demo`).*


It shows:

- SESSION: the 5-hour session limit, with the time until it resets
- WEEK: the weekly limit for all models
- one row per model with its own weekly limit (for example FABLE)
- EXTRA USAGE: off, or the amount spent on usage credits

## Requirements

- macOS 14 or later
- Swift compiler from the Command Line Tools (`xcode-select --install`); Xcode is not needed
- [Hermes Agent](https://hermes-agent.nousresearch.com) signed in to Anthropic with a Claude account (OAuth)

## How it works

One Swift file, built with the Swift compiler that ships with the Command Line Tools. No other installs.

- The widget is a borderless window that sits on the desktop, behind all other windows, on every Space.
- Every 5 minutes it asks `https://api.anthropic.com/api/oauth/usage` for the limits, using the Claude login that Hermes keeps in `~/.hermes/auth.json`. This is the same request `hermes usage` makes.
- It never refreshes or stores that login. When the token has expired it runs `hermes usage --json`, and Hermes refreshes its own credential.
- If the full request fails, it falls back to what `hermes usage --json` returns (session and week only).
- It behaves like Apple's desktop widgets: the same three sizes (small 164 x 164, medium 344 x 164, large 344 x 344 points), the same 180-point grid, the same window level and rounded corners.
- When you drop it next to Apple's widgets, it snaps into line with them (their grid, wherever that group starts) and never lands on top of one. Away from them it uses a grid 8 points from the screen edges. The spot is remembered per display, measured from the nearest edges, so after you dock or undock it goes back to the same corner and lines up again.
- macOS can drop desktop-level windows after display sleep or a screen change, or leave them on a display that is gone. Every 10 seconds, and after wake or a Space or display change, the widget puts itself back in front and on its cell.
- If it ever crashes, the login item starts it again (Quit from its menu stays quit).
- Files: `ClaudeUsageWidget.swift` (the whole app), `Info.plist` (app bundle settings), `build.sh` (build, install, uninstall).

## Use

- Drag it anywhere; it snaps to the grid. The position is remembered.
- Right-click: Refresh now, Open usage on claude.ai, Small / Medium / Large, Quit widget.
- Can't find it? Open "Claude Usage Widget" from Spotlight. That brings it back on screen (and starts it if it was quit).
- A value turns red from 80%.
- The time in the top right corner is the last successful update. An error (for example `offline`) shows there instead.

## Build, install, remove

    ./build.sh             # build, install the login item, start
    ./build.sh uninstall   # stop and remove everything

Installed files:

- `~/Applications/Claude Usage Widget.app`
- `~/Library/LaunchAgents/pt.joaomatos.claude-usage-widget.plist` (starts the widget at login)

Self-test without showing the widget (prints the values and renders all three sizes to /tmp/widget-small.png, -medium.png, -large.png; add `--demo` for made-up numbers):

    "$HOME/Applications/Claude Usage Widget.app/Contents/MacOS/ClaudeUsage" --snapshot /tmp/widget.png
