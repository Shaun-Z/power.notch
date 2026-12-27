# macOS Live Activities follow-up

Notes for maintainers on how powerNotch adapts to the Now Playing Live Activity that macOS 27.3 shows in the menu bar. Go through the checklist below after every macOS 27.x release or beta. Start by recording `sw_vers` (version and build) and `xcodebuild -version`. How a moved notch joins the Dock is covered under [Dock integration](#dock-integration).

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

## Dock integration

A separate topic: a moved notch can rest on the inner edge of the Dock. Go through this list after every macOS update as well.

powerNotch uses no private calls to locate the Dock:

- **Inner edge**: the public `NSScreen.visibleFrame`. Less than 16 pt of space counts as no Dock.
- **Ends**: with Accessibility access that the user has already granted, `powerNotch/managers/DockEndsObserver.swift` reads the rect of the Dock's icon list. It never asks for access. Without access, or when a reading fails its checks, `MediaCore/DockSpan.swift` works out a length the Dock has at least from the Dock's preferences.
- **No Dock**: with auto-hide on, or while the display shows a full-screen Space, the notch rests on the screen edge instead.

The outline that joins the Dock stays within the Dock's ends. Where it does not fit, the notch turns into a rounded shape 6 pt off the Dock.

Baselines are macOS 27.3.1 (26C91) unless noted. **[hosted]** means observed once on GitHub-hosted virtual machines (15.8.3, 26.7.3, 27.0.1). The other tags are the same as above. D7 and D8 also rest on weaker evidence, so each has a fallback.

| # | Item | Baseline | How to check | What triggers a change |
|---|---|---|---|---|
| D1 | Inner edge from `visibleFrame` | The visible panel starts 0.7–2 pt further towards the screen edge than the `visibleFrame` line, at the bottom, left and right [measured]. About 2 pt at the bottom on the three older systems [hosted]. The flat side is pushed 3 pt past the line to cover this. | Print the insets with the command below, then screenshot the notch resting on each edge. *Changes Dock settings — restore afterwards.* | A gap or a bright line between the notch and the Dock → adjust `NotchDisplayArea.dockOverlap` (3 pt) or `dockTuck` (2 pt, where the ears end). |
| D2 | Following the Dock | `didChangeScreenParameters` arrives when the Dock changes edge or thickness, or when auto-hide is toggled. While the Dock is being resized it publishes nothing until the change ends [measured]. | Change the edge, drag the size slider and release it, toggle auto-hide. *Changes Dock settings — restore afterwards.* | The notch stays misplaced after the Dock settles → check whether the notification still arrives. |
| D3 | Seam material and gradient | The Dock is Liquid Glass. The notch's dark tint fades to nothing at the Dock's edge, which hides the seam in dark appearance [measured in a prototype]. On macOS 27 light glass follows the Dock's light appearance; on 26 it does not, because the 26.7.3 Dock is clearly darker than the 27.0.1 one [hosted]. | Screenshot the seam in light and dark appearance, over a light and a dark background. | A visible step in brightness → retune the gradient in `DockSeam`. |
| D4 | Window levels | The Dock is at level 20. The notch is normally at 27, above it, and drops to 19 to go behind it. At 19, macOS assigns clicks in the overlap to the Dock [measured by hit testing, without real clicks]. | Turn on magnification, move the pointer along the icons under the notch and click one. | Icons are covered or do not respond → review `NotchDockLayer`. |
| D5 | Auto-hide | With auto-hide on, the notch rests on the screen edge and stays behind the Dock. A window at level 19 or 27 on that edge does not stop the pointer from revealing the Dock [hosted, bottom edge]. Third-party reports on macOS 27 say `visibleFrame` can keep space for a hidden Dock, so that space is ignored while auto-hide is on. | Turn on auto-hide, then reveal and dismiss the Dock a few times over the notch. *Changes Dock settings — restore afterwards.* | The Dock no longer appears, slides behind the notch, or the notch moves → review `DockLayering`. |
| D6 | Dock preferences | `autohide`, `magnification`, `largesize`, `orientation`, `tilesize`, `persistent-apps`, `persistent-others` and `static-only` in the `com.apple.dock` domain can be read without permission [measured]. Apple does not document them as an interface. D4, D5 and D8 depend on them. Of the two lists, powerNotch keeps only the kind of each tile. | `defaults read com.apple.dock <key>` before and after changing each setting. A key can be missing until its setting is first changed. | A key is renamed, removed or changes type → update `DockObserver`. |
| D7 | Exact ends through Accessibility | The Dock's process has an `AXList` child. The app read it with access once: the rect was exactly centered and passed every check [measured, bottom Dock]. A notch moved to either end lined up with the visible Dock [checked by eye, not in pixels]. Apple does not document this structure. Left and right Docks: *unknown*. A rect that is off the Dock's edge by more than 12 pt or off its center by more than 4 pt is not used. | With Accessibility access, look at `/usr/bin/log show --last 5m --predicate 'subsystem == "com.powernotch.app" AND category == "dock-ends"'`: `problem=none` and `ends=` with the Dock's ends. Then move the notch along the Dock to both ends. | `problem=` names another reason all the time, or the notch sticks out → review `DockListReader` and `DockRect`. |
| D8 | Minimum length without access | Finder, the Trash and the kept tiles (spacers count half) times the icon size, which is `tilesize` or the Dock's thickness ÷ 1.5, whichever is smaller. The Dock is centered on its edge, and its corner radius is about 0.3 of its thickness [measured on one Mac]. The real Dock is longer than this: 1274 pt against 728 pt in the one comparison [measured]; that this always holds is an [inference], medium-high confidence. When the Dock shows only running apps (hidden preference `static-only`) no length is known. | Without access, move the notch along the Dock to both ends, with small and large icons. *Changes Dock settings — restore afterwards.* | The notch sticks out past the Dock → review `DockTiles` and `DockSpan.cornerRatio`. |
| D9 | Full screen | `visibleFrame` keeps the Dock's space during full screen, and `didChangeScreenParameters` does not arrive. `activeSpaceDidChange` arrives about 0.3–0.8 s after the switch begins; the state of the Space is up to date by then [measured on one display, bottom Dock]. | Set "Full screen behavior" to "Never hide", rest the notch on the Dock and switch to a full-screen app and back. | The notch floats at the height of the missing Dock → check `FullscreenMediaDetector.anyFullscreenStatus`. `visibleFrame` starts to give the space back → the rule can go. |

**Known limits**

- Without Accessibility access the notch only joins the middle part of the Dock and comes off before the Dock ends.
- Granting or revoking access takes effect at the next occasion to read the ends, for example when an app opens or quits, unless "Replace system HUD" is on.
- Minimizing a window changes the Dock's length without such an occasion, so the ends can be off for a while.
- When entering full screen the notch stays at the Dock's height for a moment. When leaving, the Dock appears first (D9).

**Not verified.** Exact ends of a Dock at the left or right, more than one display, and the look on macOS 15 and 26, which was never checked on a real Mac.

This prints the space each side of the primary display loses to the Dock and the menu bar:

```sh
swift -e 'import AppKit; let s = NSScreen.screens[0], f = s.frame, v = s.visibleFrame; print("bottom", v.minY - f.minY, "left", v.minX - f.minX, "right", f.maxX - v.maxX, "top", f.maxY - v.maxY)'
```

## Apple sources

- Live Activities on Mac (support article): https://support.apple.com/en-us/120684
- macOS 27.3 release notes: https://developer.apple.com/documentation/macos-release-notes/macos-27_3-release-notes
- ActivityKit: https://developer.apple.com/documentation/activitykit
- ActivityAuthorizationInfo: https://developer.apple.com/documentation/activitykit/activityauthorizationinfo
- `isDynamicIslandLimitedInWidth`: https://developer.apple.com/documentation/swiftui/environmentvalues/isdynamicislandlimitedinwidth
- Human Interface Guidelines, Live Activities: https://developer.apple.com/design/human-interface-guidelines/live-activities

Documentation pages render with JavaScript. Their text is available as JSON at `https://developer.apple.com/tutorials/data/<path>.json`, for example `https://developer.apple.com/tutorials/data/documentation/macos-release-notes/macos-27_3-release-notes.json`.
