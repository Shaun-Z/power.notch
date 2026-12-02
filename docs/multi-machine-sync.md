# Multi-Machine Trends over SSH

The Mac running PowerNotch is the hub. It pulls usage over system SSH and combines each machine’s local usage in the widget. The large widget can also show **This Mac** or a single peer. Each enabled remote is checked at most every 15 minutes, and **Pull Now** starts a manual pull. PowerNotch can keep each SSH connection open for 20 minutes between pulls, using a private control socket on the hub. The hub keeps the last good snapshot on disk so its data is available while the remote is offline.

## Set up access

1. Make sure the hub can reach the remote over SSH. On Tailscale, use the remote’s MagicDNS name or tailnet address, just as you would in Terminal. On a peer Mac, enable **System Settings → General → Sharing → Remote Login** for your account.
2. Run `ssh user@host` in Terminal on the hub, verify the host’s fingerprint, and accept the host key. PowerNotch uses strict host-key checking. If a host key changes, verify the change before reconnecting.
3. Configure a key or agent for noninteractive sign-in. PowerNotch uses macOS `/usr/bin/ssh` and your SSH configuration, including aliases and `IdentityAgent` settings for agents such as 1Password. It cannot enter a password, approve an agent prompt for you, or complete a browser sign-in.
4. On each peer Mac, open **PowerNotch → Settings → AI Usage → Multi-Machine Trends** and enable **Allow other Macs to pull this Mac’s usage**. Keep PowerNotch running there to refresh the export. While enabled, PowerNotch refreshes the export every 10 minutes, including with quota refresh set to **Manual only** or with no quota providers enabled. The export contains the peer Mac’s own usage. Turning off the toggle removes the export.
5. On Linux, make sure `python3` (3.9 or newer) is on the remote SSH session’s PATH. PowerNotch streams the bundled collector to Python on stdin and reads the JSON from stdout. There is nothing to install for the collector.
6. On the hub, add the remote under **Multi-Machine Trends**. Enter the SSH alias or target used in Terminal and an optional display name. Use **Test Connection** to check that the machine returns a supported snapshot, then **Pull Now** to refresh its trends immediately.

Tailscale SSH policies with check mode can require browser authentication. Complete the check in a Terminal SSH session before pulling again. Periodic pulls can fail when authorization expires until you complete another check.

## Data and device identity

Each response contains UTC-hour aggregates for tokens, requests, and estimated USD cost by provider, plus a device ID, display name, platform, and timestamp. Prompts, transcripts, file paths, credentials, and account balances are excluded. PowerNotch opens no listening port and stores no SSH credentials. On peer Macs, the existing SSH service reads the opt-in export file.

A configured name takes precedence over the remote’s name. The widget always uses opaque device IDs. **Hide account emails and usernames** switches to generic device names without changing the selected device. The **All devices** view includes every eligible device and account-wide balance costs. Single-device charts show local USD estimates only. The switcher takes up to seven peers with recent data by cache receipt time, then lists this Mac first and the selected peers by name. Peers without data in the last 30 days retain their cache and appear in Settings as **No recent data**.

Settings shows **Last pull** for the hub’s most recent successful pull and **Data from** for the source snapshot’s timestamp. If a Mac’s export was already at least an hour old when the hub received it, Settings prompts you to check that PowerNotch and allow-pull are active on that Mac. Linux creates a snapshot on demand and does not get an export-age warning. The hub chooses between duplicate snapshots by local cache receipt time. For equal receipt times, it uses a source timestamp within five minutes of receipt as a tie-break and disregards timestamps outside that tolerance.

Linux device IDs use `linux-` followed by the first 16 hex digits of the SHA-256 of the machine ID. The collector tries `/etc/machine-id` and then `/var/lib/dbus/machine-id`. On systems with neither, it generates a random ID once and stores it in `$XDG_STATE_HOME/powernotch/device-id` (default `~/.local/state/powernotch/device-id`). The ID file uses mode `0600` for the file and `0700` for its directory. The hostname remains a display name. `POWERNOTCH_DEVICE_ID` supplies an explicit override. Each target’s next successful pull replaces its old cache with the new ID. Offline legacy caches age out of the trends window.

The collector caches per-file UTC-hour totals for Codex, Copilot, and Pi in `$XDG_STATE_HOME/powernotch/scan-cache-v1.json` (default `~/.local/state/powernotch/scan-cache-v1.json`). It rereads Claude logs on each run. The private cache contains local paths, file metadata, and numeric totals. It stays on the peer. It is safe to delete the cache file. The next pull will rescan the logs and rebuild it.

For testing or overriding the machine-ID source, set `POWERNOTCH_MACHINE_ID_FILE` to the file to read. An empty or unreadable file uses the persisted random ID.

Cloned Linux VMs or containers can share a machine ID. When two targets report the same ID, Settings warns that only one is counted. For distinct machines, set a unique `POWERNOTCH_DEVICE_ID` in one collector’s environment, or regenerate the machine ID on one of the clones with `sudo systemd-machine-id-setup` after removing `/etc/machine-id`.

PowerNotch derives its Mac device ID from the hardware UUID. If it cannot determine an ID, set a stable, unique override on that Mac and relaunch PowerNotch:

```sh
defaults write com.powernotch.app aiUsageSyncDeviceIDOverride my-stable-mac-id
```

Normal pulls from a Mac read the app’s export. If you run the Python collector directly on a Mac with an app override, set `POWERNOTCH_DEVICE_ID` to the same value.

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

Replace `user@host` with the Settings target. If PowerNotch is installed elsewhere, adjust the path to the bundled collector. This command uses the app’s fixed remote command and direct-connection options. It reads the collector on stdin and prints the aggregate snapshot to your Terminal on success.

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
| `70` | The remote collector could not create its device ID. Check the permissions on its PowerNotch state directory. |
| `255` | The SSH client reported a connection, authentication, or host-key failure. Check the Terminal diagnostic. |
