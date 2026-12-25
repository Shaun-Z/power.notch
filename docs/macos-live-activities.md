# macOS Live Activities follow-up

Notes for maintainers on how powerNotch adapts to the Now Playing Live Activity that macOS 27.3 shows in the menu bar. Go through the checklist below after every macOS 27.x release or beta. Start by recording `sw_vers` (version and build) and `xcodebuild -version`.

Evidence tags: **[Apple]** Apple documentation (see [Apple sources](#apple-sources)), **[measured]** observed on macOS 27.3.1 (26C91) with Xcode 27.3, **[inference]** reasoned from observations, with a confidence level. Items marked *unknown* have not been established. Only [Apple] and [measured] facts back the current behavior.

## How powerNotch decides

`powerNotch/managers/SystemNowPlayingCapsuleMonitor.swift` gathers the signals and `MediaCore/ClosedNowPlayingPolicy.swift` decides. For each screen, `SystemNowPlayingCapsuleDetection.state(for:)` checks in order, first match wins:

1. Running macOS is older than 27.3 → `.absent`. The check uses the runtime version, which is reported correctly by binaries linked against older SDKs [measured].
2. Music is outside its playback window (`!(isPlaying || !isPlayerIdle)`) → `.absent`.
3. The Now Playing switch reads `0` → `.absent` on every screen. Source: `AppAuthorizationRecords["com.apple.MediaRemoteUIService"]` in the `com.apple.liveactivitiesd` domain (private, read-only, no permission needed) [measured].
4. The screen shows a full-screen Space, `com.apple.controlcenter` `AutoHideMenuBarOption` is `2`, and the global `AppleMenuBarVisibleInFullscreen` is missing or `0` → `.absent` on that screen only [measured].
5. The switch reads `1` → `.present`. Anything else (missing key, unexpected type or value) → `.unknown`, which is treated as `.present`.

The switch is re-read on play, pause, resume and track changes, and every 4 seconds while duplicates may be hidden. The menu bar preferences are re-read when a screen enters or leaves full screen.

`ClosedNowPlayingPolicy.decide(_:)` drops the artwork and visualizer wings only when the capsule is not `.absent`, the "Hide artwork and visualizer while macOS shows Now Playing" setting is on, and the music live activity is shown. Lyrics, the inline sneak peek and AI Usage keep working. With `.absent` the closed notch is the same as before macOS 27.3. No 27.x SDK symbol is used, so the code does not need the 27.3 SDK; CI builds it with Xcode 26.6.

Known blind spot: after the user turns Now Playing off and on again, macOS may not show the capsule for a while (T7) although the switch reads `1`. The settings footer tells users to turn the setting off if Now Playing doesn't appear in the menu bar.

## Checklist

Baselines are macOS 27.3.1 (26C91) unless noted.

| # | Item | Baseline | How to check | What triggers a change |
|---|---|---|---|---|
| T1 | Capsule while the screen is locked | *Unknown*. System Settings has "Show Live Activities when locked" (key `ShowLiveActivitiesAtLockScreen`, domain unknown) [measured]. powerNotch keeps hiding duplicates while locked. | Lock the screen during playback, then check `/usr/bin/log show --last 5m --predicate 'process == "MenuBarAgent" AND category == "liveActivities"'` for a new scene, or photograph the lock screen. | Confirmed not shown while locked → treat the lock screen as `.absent`. |
| T2 | Private Now Playing switch | `defaults read com.apple.liveactivitiesd AppAuthorizationRecords` → `com.apple.MediaRemoteUIService` is `0` (off) or `1` (on); updates within about 0.4 s; with `0` no capsule is drawn even if an activity is created [measured]. | Read the key, turn Now Playing off and on in System Settings › Menu Bar › Live Activities, read again. *Changes system settings — restore afterwards.* | Key, bundle ID or values change → detection falls back to `.unknown`; update `SystemNowPlayingCapsuleDetection`. |
| T3 | Menu bar auto-hide mapping | Only *In Full Screen Only* is confirmed: `com.apple.controlcenter AutoHideMenuBarOption = 2`, with `_HIHideMenuBar = 0` and `AppleMenuBarVisibleInFullscreen = 0` [measured]. Other options: *unknown*. | Switch through the four options of "Automatically hide and show the menu bar", reading the three keys after each. *Changes system settings — restore afterwards.* | Keys or values change → the full-screen rule stops matching and duplicates stay hidden; update the mapping. |
| T4 | Capsule position on notched screens | Right of the notch in the status-item area, about 127 pt from the right edge of powerNotch with wings, and about 140 pt from a Dynamic Island–mode pill on the same screen [measured]. Collapses into a double chevron when space runs out [Apple]; the threshold is *unknown*. | Screenshot the built-in display's menu bar on a normal desktop; add status items and watch whether the capsule moves left or collapses. | Capsule reaches the notch wings → review wing widths. |
| T5 | Expanded capsule | A left click opens a card of about 286×157 pt below the capsule: artwork, title, artist, small waveform, progress, previous / play-pause / next. No lyrics [measured]. | Click the capsule during playback and screenshot. | Lyrics appear → revisit keeping lyrics in the notch; new controls (volume, output) → revisit scope. |
| T6 | Playback sources | Capsule shown for Apple Music, NetEase Cloud Music 3.1.15, VLC and Safari (source reported as `com.apple.WebKit.GPU`); a placeholder icon replaces missing artwork [measured]. Chrome and Spotify: *unknown*. | Play from each source, run `/usr/bin/perl mediaremote-adapter/mediaremote-adapter.pl "$PWD/mediaremote-adapter/MediaRemoteAdapter.framework" get` from the repository root (the framework path must be absolute) to see the reported source, screenshot the menu bar. | A source without a capsule → add a source signal to `SystemNowPlayingCapsuleDetection.Signals`. |
| T7 | Rebuild after turning Now Playing back on | Not rebuilt on its own: `mediaremoteagent` keeps the stale activity; after it ends that activity, the next playback creates a new one [measured, single run]. It seems to end it after playback has fully stopped for about 30 s [inference, medium-low confidence]. Pressing play in the Music window: *unknown*. | Turn off → on → keep playing 5 min (expect no capsule) → quit the player, wait 60 s → reopen and play. Watch `/usr/bin/log show --predicate 'process == "liveactivitiesd" AND (eventMessage CONTAINS "Ending activity" OR eventMessage CONTAINS "Created activity")'`. *Changes system settings — restore afterwards.* | Capsule returns as soon as the switch is on → blind spot gone; update the settings footer and test assumptions. |
| T8 | Per-app switches vs. system Now Playing | Known gap: only the system Now Playing row is read. | User reports. | Frequent reports → reassess. |
| T9 | OLED MacBook Pro with Dynamic Island | Not supported. Live Activities appear around the camera there [Apple], overlapping the notch area. | Watch Apple's Live Activities support article and new hardware. | Decision to support the model → separate task. |
| T10 | Public APIs | No public API reports whether, where or for which app the system capsule is shown [measured: SDK interfaces; Apple docs]. ActivityKit and WidgetKit Live Activity / `DynamicIsland` APIs are available on macOS from 27.3 [Apple; measured] and need the 27.3 SDK, which Xcode 26.6 lacks. | Read the release notes for the new version (search "Live Activit", "Now Playing", "menu bar"), the support article and the HIG. In the new SDK, grep the `ActivityKit`, `WidgetKit`, `NowPlaying` and `AppKit` interfaces for the new macOS version. | A public query API → replace the private signal. CI moving to a 27.x SDK → reassess adopting ActivityKit. |
| T11 | System components and settings link | Created by `mediaremoteagent`, drawn by `/System/Library/CoreServices/MediaRemoteUIService.app` (`LSMinimumSystemVersion` 27.3), hosted by `MenuBarAgent`, managed by `liveactivitiesd` [measured]. `x-apple.systempreferences:com.apple.ControlCenter-Settings.extension?LiveActivities` opens the Live Activities section [measured]; powerNotch's settings button uses it. | `ps` for the processes, `plutil -p` the app's `Info.plist`, `open` the link. | Link no longer lands on Live Activities → update the settings button. Components change → recheck T2 and T7. |
| T12 | Basic behavior and version check | Collapsed capsule shows artwork and a live waveform only, no text, about 58×24 pt, on every screen's menu bar; hides about 5–6 s after pausing (the activity stays) and reappears within 0.5 s of resuming; hides with the menu bar in full screen [measured]. `#available(macOS 27.3, *)` and `ProcessInfo` report the real version in binaries linked against SDK 15.5, 26.0 and 26.6 [measured]. | Screenshot the menu bar while playing and pausing. Build a small probe with the CI Xcode that prints both version checks. | Text in the collapsed capsule → reassess what to hide. Different hide timing → recheck the paused behavior. Wrong version reported → read `sysctl kern.osproductversion`. |
| T13 | Privacy indicator (separate topic) | powerNotch appears in the privacy indicator that macOS 27.3 adds to the menu bar [measured; Apple release notes]. Which access triggers it is *unknown*. | Click the privacy indicator and look for powerNotch; read the Privacy & Security section of the release notes. | Decision to address it, or Apple changing the indicator rules → separate task. |

## Apple sources

- Live Activities on Mac (support article): https://support.apple.com/en-us/120684
- macOS 27.3 release notes: https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes
- ActivityKit: https://developer.apple.com/documentation/activitykit
- ActivityAuthorizationInfo: https://developer.apple.com/documentation/activitykit/activityauthorizationinfo
- `isDynamicIslandLimitedInWidth`: https://developer.apple.com/documentation/swiftui/environmentvalues/isdynamicislandlimitedinwidth
- Human Interface Guidelines, Live Activities: https://developer.apple.com/design/human-interface-guidelines/live-activities

Documentation pages render with JavaScript. Their text is available as JSON at `https://developer.apple.com/tutorials/data/<path>.json`, for example `https://developer.apple.com/tutorials/data/documentation/macos-release-notes/macos-27_3-release-notes.json`.
