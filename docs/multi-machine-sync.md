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

## Diagnostics

Stream the pull and export events while you click **Test Connection** or **Pull Now**:

```sh
log stream --level debug --predicate 'subsystem == "com.powernotch.app" AND category BEGINSWITH "remote"'
```

To inspect retained events from the past hour:

```sh
log show --last 1h --info --debug --predicate 'subsystem == "com.powernotch.app" AND category BEGINSWITH "remote"'
```

- **Started** identifies a pull or connection test by machine ID. **Received snapshot** reports the elapsed time, byte count, reported device ID, number of providers, and whether the cache write succeeded, failed, or was skipped.
- **Failed** reports elapsed time, the SSH exit code when available, and the same failure category used to choose the Settings message. A recognized SSH diagnostic may be included from the first line of stderr. Other stderr text is withheld because it may contain credentials or authentication links.
- **Skipped** explains why a machine was disabled, busy, or not due, or why an in-flight reply was dropped after editing or removing the machine.
- **History** counts cached peer snapshots read, distinct peers used after validation and deduplication, and ignored payloads. Cache and export filesystem errors report only the error domain and code.
- **Export written**, **Export skipped**, and **Export removed** describe changes to the opt-in export. A skipped write means the data is unchanged and the write interval has not elapsed.

The SSH target and stderr fields are marked private and appear as `<private>` unless private data logging is enabled. Stdout and snapshot contents are excluded from the logs. Some debug and info events may be available only in the live stream.

### Reproduce the pull in Terminal

Replace `user@host` with the Settings target. If PowerNotch is installed elsewhere, adjust the path to the bundled collector. This command uses the app’s exact SSH options and fixed remote command. It reads the collector on stdin and prints the aggregate snapshot to your Terminal on success.

```sh
target='user@host'
collector='/Applications/powerNotch.app/Contents/Resources/powernotch-usage-sync.py'
remote_command=$(cat <<'SSH_COMMAND'
sh -c 'if [ "$(uname -s)" = Darwin ]; then path="$HOME/Library/Application Support/powerNotch/export/device-snapshot.json"; [ -f "$path" ] || exit 66; exec cat "$path"; fi; command -v python3 >/dev/null 2>&1 || exit 69; export PYTHONDONTWRITEBYTECODE=1; exec python3 - --stdout'
SSH_COMMAND
)

/usr/bin/ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes \
  -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -- "$target" "$remote_command" < "$collector"
printf 'Exit status: %s\n' "$?"
```

| Exit status | Meaning |
| --- | --- |
| `0` | The remote command finished. PowerNotch still validates the JSON before caching it. |
| `66` | The peer Mac’s export is missing. Enable **Allow other Macs to pull this Mac’s usage** there. |
| `69` | Python 3 is missing from the Linux SSH session’s PATH. |
| `255` | The SSH client reported a connection, authentication, or host-key failure. Check the Terminal diagnostic. |
