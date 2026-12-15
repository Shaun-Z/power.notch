# Distribution notes

Notes for maintainers on how powerNotch builds are signed, shared with the widget, and numbered. Users installing the app only need the [Installation](../README.md#installation) section of the README.

## Desktop widgets in ad-hoc builds

The app and widget prefer the team-prefixed App Group when configured. Builds signed by `.github/scripts/sign_adhoc.py` remove the provisioned group and share a snapshot at `~/Library/Application Support/powerNotch/widget/ai-usage-widget-state.json` instead. Only the app writes this file; the sandboxed widget has a read-only exception for that specific directory. It contains display data, never API keys or OAuth tokens. The directory is created with owner-only access.

Provider-page, chart-metric, and trend-range selections use the widget's own preferences when no App Group is configured. The last snapshot remains readable after the app quits; fetching new usage with the refresh button requires the app to be running. No local HTTP server is used.

Ad-hoc signing and file access do not guarantee WidgetKit registration, rendering, or AppIntent button delivery on every macOS release. Those behaviors need testing with the installed distribution build; upgrades may require re-adding the widget.

## Published build numbers

GitHub assigns each published build a number above both the project setting and previously distributed builds. After a successful stable release, the workflow saves the actual shipped version and build number back to `main` and `dev`. Beta releases update `dev` only; nightly releases save their actual number to `dev` with the nightly appcast. Pull the updated branch to use those numbers in local Xcode builds.

Synchronization changes only version settings, never increments the shipped number again, and preserves newer development versions/build numbers. Concurrent branch changes are retained; a rejected stable/beta push is retried on the latest head without force. If synchronization fails after publication, rerun the failed job rather than publishing the same release again.
