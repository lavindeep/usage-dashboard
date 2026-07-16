# Usage Dashboard

A native macOS dashboard and WidgetKit extension for viewing remaining subscription usage from Claude Code and Codex.

## Status

This project targets macOS 27 and is still experimental. The `main` branch is reserved for production releases.

Cursor support is represented in the interface as coming soon while its public CLI usage surface is finalized.

## Privacy

Usage Dashboard has no telemetry or backend. It runs supported provider CLIs locally, keeps only normalized usage limits and preferences in its app group, and does not read Documents, Desktop, Downloads, browser data, or Keychain credentials. Provider CLIs may contact their own services when fetching account usage.

## Development

Open `UsageDashboard.xcodeproj` in Xcode 27 or newer and select your Apple Development team before building. The project includes the macOS app, small and medium widgets, and focused provider, process, persistence, and presentation tests.
