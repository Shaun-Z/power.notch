# Multi-Machine Trends over SSH

The Mac running PowerNotch is the hub. It pulls usage over system SSH and combines each machine’s local usage in the widget. The large widget can also show **This Mac** or a single peer. Each enabled remote is checked at most every 15 minutes, and **Pull Now** starts a manual pull. The hub keeps the last good snapshot on disk so its data is available while the remote is offline.

## Set up access

1. Make sure the hub can reach the remote over SSH. On Tailscale, use the remote’s MagicDNS name or tailnet address, just as you would in Terminal. On a peer Mac, enable **System Settings → General → Sharing → Remote Login** for your account.
2. Run `ssh user@host` in Terminal on the hub, verify the host’s fingerprint, and accept the host key. PowerNotch uses strict host-key checking. If a host key changes, verify the change before reconnecting.
3. Configure a key or agent for noninteractive sign-in. PowerNotch uses macOS `/usr/bin/ssh` and your SSH configuration, including aliases and `IdentityAgent` settings for agents such as 1Password. It cannot enter a password, approve an agent prompt for you, or complete a browser sign-in.
4. On each peer Mac, open **PowerNotch → Settings → AI Usage → Multi-Machine Trends** and enable **Allow other Macs to pull this Mac’s usage**. Keep PowerNotch running there to refresh the export. Only the peer Mac’s own usage is exported. Turning off the toggle removes the export.
5. On Linux, make sure `python3` (3.9 or newer) is on the remote SSH session’s PATH. PowerNotch streams the bundled collector to Python on stdin and reads the JSON from stdout. There is nothing to install for the collector.
6. On the hub, add the remote under **Multi-Machine Trends**. Enter the SSH alias or target used in Terminal and an optional display name. Use **Test Connection** to check that the machine returns a supported snapshot, then **Pull Now** to refresh its trends immediately.

Tailscale SSH policies with check mode can require browser authentication. Complete the check in a Terminal SSH session before pulling again. Periodic pulls can fail when authorization expires until you complete another check.

## Data and device identity

Each response contains UTC-hour aggregates for tokens, requests, and estimated USD cost by provider, plus a device ID, display name, platform, and timestamp. Prompts, transcripts, file paths, credentials, and account balances are excluded. PowerNotch opens no listening port and stores no SSH credentials. On peer Macs, the existing SSH service reads the opt-in export file.

A configured name takes precedence over the remote’s name. The widget uses generic names when **Hide account emails** is enabled. The **All devices** view includes every eligible device and account-wide balance costs. Single-device charts show local USD estimates only. At most seven peers appear in the device switcher.

PowerNotch derives its Mac device ID from the hardware UUID. If it cannot determine an ID, set a stable, unique override on that Mac and relaunch PowerNotch:

```sh
defaults write com.powernotch.app aiUsageSyncDeviceIDOverride my-stable-mac-id
```

UTC-hour buckets are shown in the hub’s local timezone. In half-hour-offset timezones, usage can appear up to 30 minutes away from its actual local hour.
