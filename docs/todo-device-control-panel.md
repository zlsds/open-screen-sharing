# Feature Request / Future TODO: Inline Device Control Panel (`DeviceConnectionSheet`)

> Status: **Approved UI & Architecture Spec** (ready to implement in a dedicated follow-up after `v248` / Plan A stabilization; **not** rushed into `v248`).

## 1. Entry Point, Liquid Glass Consistency & Native Controls

- **Location**: `OpenScreenSharing/Home/DeviceConnectionSheet.swift`, directly **above `transferActionRow` ("File Transfer")** (order from top to bottom: `This Connection` -> **`Control`** -> `File Transfer` -> pinned `Connect Screen`).
- **Visual Consistency**:
  - Every row, card, button, and tile inside the Control Panel **must use native iOS 27 Liquid Glass** (`sheetGlassSurface(..., interactive: true)`, `.glassEffect(...)`, `.buttonStyle(.glass)` / `.glassProminent`) matching `DeviceConnectionSheet` pixel-for-pixel.
  - **Brightness & Volume Sliders**: **must use native SwiftUI / UIKit iOS 27 `Slider` / `UISlider`** (native iOS 27 Liquid Glass slider styling, thumb, haptics, and accessibility — no custom hand-drawn slider bars).
- **Inline Replacement Transition (NO new modal/sheet)**:
  - Tapping **Control** toggles `@State private var showsControlPanel` with `.spring(duration: 0.32, bounce: 0.12)` (falling back to `.opacity` when Reduce Motion is on), replacing `routePickerSection` ("This Connection") + `transferActionRow` ("File Transfer") **in place**.
  - Top inline bar has `< This Connection` glass back pill + live transport indicator (`Relay · <ms>` green vs `SSH · <ms>` blue).
  - Bottom `Connect Screen` capsule CTA stays pinned at all times.

## 2. Finalized Controls, Live Mac State Detection & Safety Rules (NO Shutdown)

| Control | Behavior & Native UI | Live Mac State Detection | Confirmation |
|---|---|---|---|
| **Screen Brightness** | Native iOS 27 `Slider` (0–100%, debounced 80–120ms + commit on release) | Live read via `oss-relayd` (`DisplayServicesGetBrightness` built-in / `m1ddc` external); graceful disabled state on pure SSH without helper | None |
| **System Volume** | Native iOS 27 `Slider` (0–100%) + native glass Mute toggle | Live read via `oss-relayd` (`CoreAudio`) or SSH (`osascript -e 'get volume settings'`) | None |
| **Display Off ↔ Display On** | Bi-directional glass tile: sleeps display when awake (`Display Off`), **wakes display when tapped again (`Display On`)** with clear visual state & feedback | Detect live display state via `CGDisplayIsAsleep(CGMainDisplayID())` in `oss-relayd` or `ioreg -n IODisplayWrangler` (`CurrentPowerState`) over SSH; sleep via `pmset displaysleepnow`, wake via `IOPMAssertionDeclareUserActivity(kIOPMUserActiveLocal)` (`oss-relayd`) or `caffeinate -u -t 2` (SSH) | None (instantly reversible via Display On) |
| **Caffeinate / Decaffeinate** | Glass toggle tile with explicit active highlight + collapsed-row `Caffeinated` badge | **Must detect the Mac's real system-wide caffeinate state** (not only OSS's own PID): check `pgrep -x caffeinate` + `pmset -g assertions` (`PreventUserIdleSystemSleep` / `PreventUserIdleDisplaySleep`) + `oss-relayd` `IOPMAssertion`. Clearly indicate `"Active (OSS)"` vs `"Active (Mac)"` (external process/assertion) vs `"Off"`. | None |
| **Restart** (NO Shutdown!) | Destructive-tinted glass tile (`arrow.clockwise.circle.fill`) — **Shutdown intentionally omitted** | — | **Serious native modal `.alert` pop-up** (not a light bottom sheet), explicitly naming the host (`Restart “<displayName>”?`), warning about unsaved apps & ~30–60s disconnect, with destructive `Restart` + `Cancel` |

## 3. Hybrid Backend Architecture & Multi-Mac Deployment

1. **Primary (`oss-relayd` native control endpoint)**:
   - Reuses the authenticated PSK control channel on `:5902` -> `<5 ms` slider response, native Apple Silicon built-in brightness (`DisplayServices.framework`, MIT reference: MonitorControl) + external DDC/CI (`m1ddc`), native `CoreAudio`, `CGDisplayIsAsleep` + `IOPMAssertionDeclareUserActivity` (Display On/Off & Caffeinate without spawning subprocesses), and Lock-Screen / LoginWindow-capable Restart when installed as LaunchDaemon.
2. **Automatic Fallback (Persistent SSH via `libsharing/remote_apps_ssh.go`)**:
   - Reuses existing saved Mac credentials over one persistent SSH session while the panel is open (~15–40ms per command).
   - Supports Volume, Display Off/On (`pmset displaysleepnow` / `caffeinate -u -t 2` + `ioreg` state), real Mac Caffeinate detection/toggle (`pgrep -x caffeinate` + `pmset -g assertions` + detached `caffeinate -dimsu`), and GUI Restart (`osascript -e 'tell application "System Events" to restart'`).
3. **Target Deployment (after Plan A / `oss-relayd` ships)**:
   - Install and verify `oss-relayd` on **both** Macs: **Mac mini** and **MacBook Pro** (`surge-mbp`).
