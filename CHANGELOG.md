# Changelog

All notable changes to UseMac are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). Versions below 1.0 may still change how agents talk to UseMac.

## [Unreleased]

## [1.6.0] - 2026-12-31

### Added

- **Native 2-wave CDP Accessibility observation & Swift AX compactor.** `browser_observe`, `browser_open` and `browser_act` now use parallel `DOMSnapshot.captureSnapshot` + `Accessibility.getFullAXTree` (automatically scaling Retina device coordinates to CSS pixels, stripping closed shadow roots and `<usemac-tab-indicator>`, and keeping viewport-first ordering with offscreen counts). A native Swift `BrowserAXCompactor` (`<1 ms` on 500 nodes, zero WASM) normalizes roles, preserves Chrome `@bN` refs verbatim via stable `(targetId, backendNodeId)` keys, and produces compact plain-text `axOutline` snapshots and gated incremental diffs (`>= 1 KB` and `>= 30%` savings), cutting dense-page MCP payloads by up to 90%+.
- **Compound `extract` step & deferred batch settling.** `browser_act` and `browser_open` `steps[]` now accept `{ "action": "extract", "mode": "text" | "tables" | "kpis" | "network" | "auto" | "console" }` (with full `TargetRules` and console sanitization) and `deferSettle` so multi-step workflows finish in fewer LLM turns.
- **Additive protocol & CLI options.** Added optional `includeOffscreen`, `includeDiff`, `preferCdpAx`, `deferSettle`, `captureSemanticTargets` and `axDiffMode` on browser requests, `backendNodeId` on observed elements, `axOutline` / `axOutlineIsDiff` on `WindowSnapshot`, and `--compact-json` on the CLI. Protocol version stays `1`.

### Changed

- **Event-driven page load & AX settling.** `waitForTabLoad` now resolves on CDP lifecycle events (`domContentEventFired`, `loadEventFired`, `navigatedWithinDocument`, `firstContentfulPaint`) and event-driven `waitForAXQuiet`, replacing slow `tabs.onUpdated` waits and the 450 ms `innerText` stall. `Emulation.setFocusEmulationEnabled` keeps background-tab focus reliable without stealing OS focus, and unused `Network`/`DOM` domains are no longer enabled on OOPIFs.
- **True 1-turn `browser_open` with synced site rules.** The daemon now syncs `TargetRules` (`site_rules`) and initial tab URLs (`tabs_snapshot`) with the extension so `browser_open` with `autoDismissOverlays`, `emulation` or `steps` runs in one round trip on allowed sites while still enforcing `denied`, `readOnly`, `ask` and redirect checks defense-in-depth.
- **Parallel multi-tab opens & per-target socket pipelining.** Narrowed `openQueue` to tab creation only, bumped concurrent attached tabs to 8, replaced single-socket global FIFO ordering in `UnixSocketServer` with per-target queues (`tabId` / `app` / `taskId` with true barriers for global policy and `task_complete`), and made `MCPStdioServer` non-blocking with lock-free reconnect checks.
- **Faster actions, cached fallback & native scaled screenshots.** Gated `synthesizeDomTargetInFrame` to active recording only, added `backendNodeId` targeting (`DOM.getContentQuads` / `DOM.resolveNode`), merged click probes/evals, switched `setValue` to single-eval virtual paste, batched same-frame `fillForm` fields, cached the JS observer runtime (`__usemacDomRuntimeV1`), parallelized iframe discovery and `browser_extract`, and switched screenshots to 1-shot `Page.startScreencast` + native CDP `clip.scale` instead of Service Worker JPEG transcoding.
- **Zero preview & MainActor contention during actions.** Paused the background preview capture pump while commands execute, throttled screencast frames (`everyNthFrame: 3`), moved preview decoding and screenshot disk writes off the serial `ChromeExtensionBridge.queue`, added per-tab latest-frame coalescing, and moved `AppState` status refreshes off `@MainActor`.

### Fixed

- **No hidden Apple Vision OCR on observation-free actions.** Fixed `domUnchanged` triggering synchronous `computeDirtyRegion` and Apple Vision OCR when `returnObservation: false` or `observationMode: "none"`, stripped `base64Data` when `returnImageContent: false`, eliminated double Ask prompts on direct `browser_open` to `askSites`, and made `browser_act` `serverLatencyMs` cover post-action processing accurately.

## [1.5.0] - 2026-12-08

### Added

- **Answer Chrome's permission prompts.** When a site asks for a permission, Chrome shows its own prompt ("flow.google.com wants to · Download multiple files" with Block and Allow) outside the page, where agents couldn't reach it: a page's second and later downloads just never arrived. The new `browser_permission` method (CLI `usemac browser permission`, MCP `usemac_act` with `permission`) reads the prompt for a tab and presses Allow, Block, the close button or any button by its label. Chrome shows a prompt only on the active tab, so UseMac brings a background tab forward in its window to reveal it and switches back afterwards. Allowing gives the site a permission, so in Ask mode it waits for your OK, and Block sensitive mode refuses it.

### Fixed

- **Chrome no longer steals your focus.** While an agent opens or works in a Chrome tab, a page or Chrome itself could jump to the front and pull you out of the app you were using. UseMac now puts you back in that app when a Chromium browser comes forward without you clicking or typing in it, and the extension puts back the tab you were looking at if a page switches tabs while Chrome is in the background. UseMac's own tab switches are left alone, and the guard steps aside during native `act`, `human_handoff` and `skill_run`. Each restoration is logged under `focus_guard` and comes back to the agent as a warning.
- **Stacked previews stopped flickering.** The cards behind the front preview, one per background tab, no longer shimmer or jump in size while it streams: they are drawn sharper, the blur that sat over them is gone, and small rounding differences between preview frames and screenshots no longer resize them. A real window resize still takes effect at once.

## [1.4.0] - 2026-12-03

### Changed

- **A steady live preview.** A Chrome preview card now follows the agent's whole piece of work on a tab instead of each command. Consecutive commands keep one card, and it stays live while the agent thinks between calls. It leaves 0.8 s after `task_complete`, after 30 s without commands (90 s for a task started with `usemac start`), or at once on a stop, a pause, a handoff, a closed tab or a lost connection.
- **The tab pill no longer blinks.** The live preview stopped hiding the pill in Chrome to take its pictures, so the pill stays put while the preview streams. The preview card now shows the pill, and agents' screenshots still never do. The pill is also redrawn after a navigation and recovers from a page that misses one update, and it leaves a tab the agent stopped using once that tab's preview times out.
- **Go to the tab from the preview.** The preview's close button is now a button that brings up the tab or app the preview shows and keeps the preview open. Closing it used to leave the preview gone with no way back while the agent kept working. The double-click on the preview, which did the same and then closed it, is gone. ⌥Space still hides the preview.
- **Put the preview wherever you like.** The preview can be dragged from anywhere on it, tabs and buttons included, and stays where you drop it, also after a restart. It no longer jumps back to its corner while the agent works, grows away from the nearest screen edges when tabs stack up, and snaps into a corner when dropped close to one. Picking a corner in Settings puts it back there.
- **The Chrome bridge moved to port 23222.** The old port, 49222, is in the range macOS hands out to any app that asks for a free port, so another app (a `cloudflared` tunnel, for one) could take it while UseMac was not running. Chrome then could not reach UseMac. The extension now dials 23222 first and falls back to 49222. UseMac listens on both ports for now, so older extensions keep working until they update.

### Fixed

- **Tasks work with two Chrome profiles connected.** A task's commands without `--profile` failed with `EXTENSION_NOT_CONNECTED` once more than one Chrome profile was connected. They now reach the profile where the task opened its tab.
- **A taken bridge port is no longer silent.** When another process holds a bridge port, UseMac keeps trying it every 5 seconds. It says so in `usemac status`, `usemac browser status`, the error agents get and Settings → Chrome Extension, naming the process holding the port when it can.

## [1.3.0] - 2026-12-02

### Changed

- **A calmer live preview.** A Chrome preview card whose action has ended now stays at least 1.6 s on screen, and 1.2 s after the action ends, so quick actions no longer make the preview open and close at once. A run of quick actions keeps one steady card. A stop, a pause, a private or reserved tab and a lost connection still remove it immediately. The preview also fades in a little slower (0.18 s) and out slower (0.30 s), and when it closes by itself it fades with the page still on it instead of leaving a blank card behind.
- **A smaller Larger preview.** With Larger preview on, the preview is now 200 pt tall instead of 240 pt (320 pt wide instead of 384 pt when it has no page to follow).

## [1.2.0] - 2026-12-01

### Changed

- Browser previews show up to three tabs in a cascade. Each page fills its card edge to edge at its own aspect ratio. Click an exposed card or use the next-preview control to choose which tab stays in front.
- Chrome groups new work tabs by task and window, using the task’s short summary as the group title. Finishing the task removes its group and keeps delivered results open. Separate tasks can use the same title.
- The in-tab indicator identifies the agent and shows whether it is working or waiting for input.

On older Chromium versions that lock saved groups, Chrome may keep the group and its tabs open. After updating UseMac, reload the Browser Bridge from **Settings → Chrome Extension**.

## [1.1.1] - 2026-11-29

### Fixed

- Agents can reuse a temporary Chrome work tab within a task instead of opening a tab for each URL.
- UseMac cleans up task-owned tabs after a tracked MCP connection closes or a task expires, when their browser profile can verify ownership. It preserves personal tabs, tabs the user took over, and tabs with work or downloads in progress.
- Tabs explicitly kept at completion stay out of later cleanup.
- Background screenshot and preview checks stop before touching ScreenCaptureKit when this copy of UseMac lacks Screen Recording permission.

## [1.1.0] - 2026-11-28

### Changed

- The Chrome live preview is a compact, fixed-size window. It fits the whole viewport, shows the agent's pointer and clicks, and reveals controls on hover. Use the preview controls to switch between tabs when more than one operation is active.
- Approval and human handoff prompts share a simpler layout.

### Fixed

- The Chrome bridge shows a preview only for a verified tab with an active or blocked operation. Previews clear when operations finish or the tab disconnects.
- The Chrome tab indicator offers **Resume** only when an operation is blocked and waiting for the user.

## [1.0.0] - 2026-11-28

UseMac 1.0. It includes everything in 1.0.0-rc.1 and 1.0.0-rc.2 below. The agent protocol is version `1`, and within
1.x it follows the [compatibility policy](docs/COMPATIBILITY.md).

### Added

- **Brazilian Portuguese for the new screens:** the human handoff card and pill, the live preview's handoff and recording states, **Settings → Skills**, **Save as Skill…** in History and the skill recorder's notices. The Chrome extension's own text (its popup and the pill inside a tab) is still in English.

## [1.0.0-rc.2] - 2026-11-28

The second release candidate for 1.0. The agent protocol stays at version `1`: the new method and fields are additive.

### Added

- **Human handoff:** an agent can hand a Chrome tab or a native window to you with `usemac wait-human "<reason>"`, the `human_handoff` socket method, MCP `usemac_session` with `action: "human_handoff"`, or a `waitForHuman` step in a batch or saved skill. A card floats over the live preview with the task's tag, what to do and the time left. **Open tab** takes you to the tab, where a "Your turn" pill has **Done** and **Cancel**; a native window keeps a small pill with **Done** in UseMac. The handoff can also resume by itself when a URL, text, title or selector condition matches. While it runs, the target is reserved for you (`TARGET_BUSY` for agents), its preview pauses and its window can't be captured. A cancelled handoff fails with `HANDOFF_CANCELLED` (CLI exit code 4) and an expired one with `HANDOFF_TIMEOUT` (exit code 5).
- **Skills in Settings:** a **Skills** section lists the saved skills and runs, edits or deletes them. **Record Chrome Skill…** in the menu bar records what you do in a tab (never the text you type) and opens the steps for review, with parameters and validation, before saving. **Save as Skill…** in a History session's menu turns that session into a draft.
- **Chrome console logs:** `usemac browser extract console --tab <id> [--level error]` (MCP `usemac_browser_extract` `mode: "console"`) returns the page's recent console entries, and action results can include `consoleErrors`. Treat them as untrusted page data.
- **Color scheme and touch emulation:** `--color-scheme dark|light|system`, `--touch` and `--emulate reset` on `browser open`, `browser act` and `browser batch` (the `emulation` field), on UseMac-owned background tabs only.

### Security

- **UseMac never changes a tab's viewport.** Emulation can't set a width, height, scale or device preset: those fields and the `--viewport`, `--scale` and `--dpr` flags are refused with `INVALID_ARGUMENT` instead of being ignored.
- **Done in the tab** answers only the handoff on screen, only from a real pointer click in that tab's pill, and only on that exact tab and extension. Cancel there ends that handoff, never the emergency stop.

### Fixed

- `wait-human` with a short `--timeout-ms` returned `pending` with exit code 0 when the wait and the handoff ended together. It now reports `timed_out` with exit code 5.

## [1.0.0-rc.1] - 2026-11-28

The first release candidate for 1.0. Within 1.x, the agent protocol follows the [compatibility policy](docs/COMPATIBILITY.md).

### Added

- **Locked screen:** while the Mac's screen is locked, steps that need real keyboard or mouse input and foreground bursts fail with the new `SCREEN_LOCKED` error (CLI exit code 6) before anything is sent, so typed text can't land in the password field. Background steps and the Chrome tools keep working. A native capture that fails while the screen is locked also returns `SCREEN_LOCKED`, and `status` reports `screenLocked`.
- **Approval notifications:** when an agent waits for an Ask approval, UseMac posts a macOS notification that says which agent wants to do what and where, and replaces it with a "request expired" notice if nobody answers in time. The notification never answers the prompt; clicking it only brings the prompt forward. Turn it off in **Settings → General → Safety**.
- **Protocol version and capabilities:** the `status` socket result and `usemac status --json` report `protocolVersion` (now `1`) and `capabilities`, the sorted socket methods the daemon answers. The text status of the CLI and MCP shows the protocol version and the number of methods. `usemac status` prints one line when the CLI and the daemon speak different protocol versions and says which side is older. A status from an older daemon still decodes. [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) says what stays stable within a major version, how additive and breaking changes are made, and that the legacy MCP tool names are accepted throughout 1.x.
- **Brazilian Portuguese (#21):** the app's interface follows the system language, in English or Brazilian Portuguese. Agent-facing text (CLI output, error codes, hints, the agent prompts and the audit log) stays in English.
- **Quick Setup:** connect GitHub Copilot (VS Code and Copilot CLI), Gemini CLI, Zed, and LM Studio, too. UseMac now edits only its own entry, so the order and formatting of the rest of a config stay as they were, and it keeps the file's permissions. A config with comments or trailing commas, such as most Zed settings, is left untouched, and Quick Setup shows the entry to paste instead. **Disconnect** removes UseMac's MCP entry and backs up the config first; the skill stays installed.
- **Other Chromium browsers (#18):** the extension also works in Brave, Microsoft Edge, Arc and Chrome Beta or Canary. It reports its browser when it connects, `browser_status` shows each profile's `browserName` and `browserBundleId` (Google Chrome when UseMac can't tell), and restricted-page hints, the live preview and Settings use that browser instead of assuming Google Chrome. The setup guide and Settings name `brave://extensions` and `edge://extensions`. A profile you haven't named is called after its browser (Brave, Edge), so unnamed profiles in two browsers no longer share the name Chrome.

### Changed

- Split the largest Swift sources (`AXIndexer.swift`, `AppState.swift`, `ChromeExtensionBridge.swift` and `Models.swift`) into smaller files without changing their behaviour.

### Security

- **Block rules for other browsers (#18):** blocking a browser's bundle ID in the app and site rules (for example `com.brave.Browser`) now also blocks the browser tools on the profiles paired in that browser, with `TARGET_BLOCKED` naming it. Blocking Google Chrome still blocks every profile. UseMac can't always tell Chrome's Beta, Dev and Canary builds, Arc or Chromium apart from Google Chrome, so to keep agents out of a browser reliably, don't pair the extension there.

## [0.11.0] - 2026-11-27

### Added

- **Quick Setup:** connect Claude Code, Claude Desktop, Cursor, Codex, and Antigravity from UseMac Settings. UseMac backs up existing client configurations before updating them.
- **App and site rules:** choose Allow, Ask, Read-only, or Block per target. UseMac keeps existing rules when upgrading.
- **Drag and save:** drag inside native apps or Chrome, and save to an explicit path in a native Save dialog. Existing files are not replaced unless the caller opts in.
- **Chrome dialogs:** handle alerts, confirmations, prompts, and before-unload dialogs. Agents can supply an answer when appropriate and read what Chrome did.
- **Tab and window leases:** agents can wait in order for a busy target instead of starting a retry loop.
- **Homebrew:** a repository cask for the signed Apple Silicon DMG and the bundled CLI.

### Changed

- Split the largest Chrome extension and Swift sources into smaller modules without changing the existing command names.

### Fixed

- Chrome opens new scriptable tabs without adding the temporary blank page to their navigation history.

## [0.10.0] - 2026-11-27

The stable Apple Silicon download is signed with Developer ID and notarized by Apple. If you are upgrading from 0.5.0, install the new DMG manually: the previous stable download did not include the Sparkle update key.

### Added

- **Chrome work indicators (#57):** the native overlay marks visible Chromium windows only while the agent uses native fallback on a restricted page. Typing or clicking in the main document or a same-origin iframe of an agent-controlled tab pauses the agent there and shows a Resume control.

### Changed

- **Neutral live preview:** removed the per-task color bands and tinted cards. The preview keeps its card stack and automatic task switching, without extra space above the picture.
- **Wide pages in the fixed live preview (#89):** wide pages are centered horizontally. The preview crops both sides equally and keeps the top aligned.
- **Chromium site rules (#54):** site rules now apply to native observe, act, screenshot, app menu, and `vision_query` calls, including display captures that contain Chromium windows. If site rules are active and UseMac can't confirm the Chromium site, it blocks access.

### Fixed

- **Saved Chrome groups:** finishing a task in its own window no longer leaves another closed UseMac group on the bookmarks bar. Cleanup ungroups its tabs before closing them, while still preserving kept tabs, visible tabs, other tasks' tabs and active downloads.
- **Restricted Chrome pages (#52):** recovery hints now call out the need for a visible Chrome window and explain how to briefly focus the pinned window when native observe shows only the toolbar or a field ignores a background write.
- **Chrome clicks (#53):** recheck the target after page reflow. If a DOM target is fully covered, skip the click and report why instead of clicking the covering element. The step reports its effect and warns when the click didn't reach the page or a link produced no observable effect. Clicks aren't automatically retried.
- **Task isolation and reloads (#55):** window pins are per task. The HUD keeps separate cards for different windows of the same app and uses the task ID when no window ID is available. Finishing a task leaves other tasks' cards alone. The daemon restores the extension's owned-tab list when it reconnects after a reload.
- **Native uploads (#56):** background uploads restore the previous focus if opening the file activates the app. The foreground Go to Folder fallback stops without confirming if it can't find the path field and waits for the Open button before using it.
- **Native Accessibility:** untitled window controls expose their role descriptions again. The background scroll fallback finds offscreen targets on demand, and `usemac observe --include-offscreen` lets callers request them explicitly.

## [0.9.0-beta.1] - 2026-11-26

### Added

- **5 new SOTA RPC methods (29 methods total):**
  - `app_menu`: search or invoke native macOS app menu bar items via `kAXMenuBarAttribute` in the background without stealing focus.
  - `browser_batch`: open and `observe` or `extract` multiple URLs concurrently in background Chrome tabs under full site-rule governance.
  - `skill_save`, `skill_run`, `skill_list`: persist and deterministically replay reusable, parameterized `{{param}}` workflows through the full governed execution pipeline (`SkillStore`).
- **Zero-ceremony piggybacked task lifecycle:** any RPC request accepts inline `taskStart` and `taskComplete` (MCP: inline `task` / `completeTask`) to eliminate standalone ceremony turns.
- **Resilient compound action steps (`act` and `browser_act`):** `optional: true` (skip missing targets without aborting a batch), `assert` (`expectText`, `expectNotText`, `expectUrl`, `expectTitle`, `match`, `gone`; fails with `ASSERTION_FAILED`), `scrollUntil` (bounded local scroll loop), `fillForm` (inputs, `<select>`, checkboxes, ARIA comboboxes, validation error surfacing; fails with `FORM_FILL_FAILED`), `menuAction` (direct background menu bar click), and live `match` resolution in Chrome.
- **One-turn Chrome navigation (`browser_open`):** supports `autoDismissOverlays: true` and inline `steps` so agents open, dismiss modals, act, and receive the settled snapshot in a single turn.
- **Passive CDP network capture & vertical table scanning:** `browser_extract(mode: "network", urlFilter: "...")` reads captured XHR/Fetch JSON directly from an in-memory CDP ring buffer; `browser_extract(mode: "tables")` adds `scanVertical: true` for vertically virtualized tables; `eval` adds `frameIndex`; `browser_act` surfaces `4xx`/`5xx` `networkErrors`; `browser_observe` discovers WebMCP tools (`webMcpTools`).
- **Observation & screenshot compression:** `observationMode` (`auto`, `delta`, `interactive`, `full`, `none`), server-side `filter` (`role`, `text`, `selector`, `viewportOnly`), viewport-first sorting with `includeOffscreen: false` default (`offscreenCount`), compact short-role lines (`btn`, `input`, `link`, …), and `16×10` tile dirty-rect `diffCrop: true` screenshots.
- **Native Apple Vision OCR fusion & negation-safe `verify`:** automatic `@v1..@vN` OCR node fusion on AX-blind native windows, negation-safe on-device OCR `verify` on both native `act` and `browser_act`, and `<20 ms` dirty-rect OCR deltas (`visualDeltaOCR`).
- **SOTA benchmark suite:** `scripts/bench-sota.py` and realistic local SPA fixture `scripts/bench/spa-fixture.html` measuring MCP schema + skill context tax, IPC/AX/menu/skill/OCR latencies, SPA compression & network extraction, and an Amdahl end-to-end wall-clock/token model with `--compare`.
- **CLI SOTA subcommands & flags:** `usemac menu`, `usemac browser batch`, `usemac skill list|save|run`, plus `--diff-crop`, `--mode`, `--filter-role`, `--filter-text`, `--url-filter`, `--scan-vertical`, `--auto-dismiss`, and `--foreground-fallback`.

### Changed

- **MCP schema diet (9 tools + legacy aliases):** consolidated MCP `tools/list` into 9 compact, orthogonal tools (`usemac_observe`, `usemac_act`, `usemac_browser_open`, `usemac_browser_extract`, `usemac_screenshot`, `usemac_discover`, `usemac_vision`, `usemac_skill`, `usemac_session`) while preserving all legacy tool names as backwards-compatible `tools/call` aliases.
- **Skill context diet:** slimmed `.agents/skills/usemac/SKILL.md` from ~45 KB to a ≤ 5.5 KB high-signal core guide with full reference details moved to `.agents/skills/usemac/references/REFERENCE.md`.
- **Batched native AX & event-driven waits:** `AXIndexer` batches attribute reads via `AXUIElementCopyMultipleAttributeValues`, moves `AXObserver` onto a background runloop for millisecond `waitForChange` wakes, sets `AXManualAccessibility` for Electron/Chromium windows, and ignores sub-5 px frame jitter in diffs. Chrome `observeTab` keeps stable `@bN` refs via a per-document `WeakMap` and runs event-driven `MutationObserver` `waitFor`.
- **Unix socket concurrent pipelining:** replaced blocking per-connection semaphore serialization with concurrent async dispatch and serialized reply writes over persistent connections.
- **Inline MCP `.image` support & diff/maxElements fixes:** `usemac_observe`, `usemac_act`, and `usemac_screenshot` now return inline image blocks for both native apps and Chrome, and `maxElements` / `returnDiffOnly` are honored across MCP and CLI formatters.
- **Fewer spurious retries:** softened same-window `STALE_SNAPSHOT` with per-element liveness checks, added opt-in `foregroundFallback` and `waitForIdleMs`, reported reformatted `setValue` changes as `effect: changed`, and fixed the spurious `browser_act` auto-reflex trigger on small UI clicks.

### Removed

- **Python / MLX sidecar and `vision_install`:** removed `vision_install`, `INVALID_MODEL`, and `scripts/usemac-vision-worker.py` in favor of instant, zero-setup on-device Apple Vision OCR (`VNRecognizeTextRequest`) and dirty-rect diff cropping.

### Fixed

- **Chrome downloads:** `browser_extract(mode: "downloads")` returns recent downloads for the selected profile without needing a tab. Downloads in progress keep their originating task tab open on completion, including downloads started in a popup or new tab; unrelated tabs still close. Profile-wide download reads no longer create an extra preview card.
- **SPA network tracking:** captured XHR/Fetch responses survive same-document navigation, while full navigations clear the old document's responses. Downloads and captured network data remain filtered by app and site rules.

## [0.8.0-beta.1] - 2026-11-26

### Changed

- **Element and full-page screenshots no longer make Chrome enlarge the page.** They only capture what is on screen,
  so the page scrolls while they are taken and goes back to where it was afterwards, also when the capture fails. An
  element is scrolled into view only if it isn't fully visible; one bigger than the tab comes back as the part on
  screen, from its top-left corner. A full page is stitched from one capture per viewport at the tab's width, up to
  16384 CSS px (it was 6000); fixed or sticky headers show in every viewport. When the image doesn't show everything,
  the result has `truncated: true` and MCP and the CLI print a `Truncated:` line.

- **Local Vision's on-device model is opt-in and loads only when it is used.** Most tasks don't need it: UseMac
  reads apps and pages as text, and Apple Vision OCR reads the rest; a model only adds icons, colors and greyed-out
  buttons. So Apple Vision OCR answers until you install a model and turn it on, and the setup guide now says the model
  is optional and starts on **Text only**. A model found in the Hugging Face
  cache no longer turns it on by itself. The model no longer loads when a task starts: it loads on the first visual
  check that needs it and unloads after 5 idle minutes, so a task that never asks costs no memory. Only the UseMac app
  (and `usemac serve`) loads it, one copy shared by every agent; with the app closed, or with `--standalone`,
  `vision_query` answers with Apple Vision OCR instead of each agent loading its own copy (about 3 GB each).

### Security

- **UseMac notices safety settings changed outside it.** The execution mode, the Emergency stop and Debug capture
  are now saved with a seal whose key is in your login Keychain. If another process changes them (for example with
  `defaults write app.usemac …`) and UseMac relaunches, it starts Paused with Debug capture off, records it in
  History, and says so in the menu bar menu and **Settings → Safety**. Only you resume. The first launch of this
  version seals your current settings and turns Debug capture off; turn it on again in **Settings → Developer** if
  you use it.
- **The app and site rules and Record typed text are sealed too.** They are saved with the same seal, and UseMac no
  longer reads Record typed text from its preferences while it runs. If they are changed outside UseMac (for example
  an emptied list of blocked apps, which would let agents reach your password manager), UseMac starts Paused with the
  default rules and Record typed text off. Updating seals your current rules as they are and turns Record typed text
  off; turn it on again in **Settings → General → History** if you use it.

## [0.7.0-beta.1] - 2026-11-26

### Added

- **Debug capture**, for developing UseMac itself: once you turn it on in **Settings → General → Developer**, agents
  can save PNGs of UseMac's own windows (the live preview, Settings, the setup guide) and of the screen around the
  preview, one capture or a short burst to see an animation (`debug_capture`, CLI `usemac debug capture`). It only
  takes screenshots: agents still can't click or type in UseMac's windows. It is off by default, and only your own
  click on **Turn On** in the confirmation turns it on; no method, MCP tool or CLI command can. While it is on, the
  menu bar menu says "Debug Capture: On" and can turn it off. While it is off, agents get `DEBUG_CAPTURE_OFF` (CLI
  exit code 4).

### Changed

- **The live preview is a stack that shuffles itself.** With several agents at once, up to two cards sit behind the
  front one, each with a 7 pt edge showing and no picture, title, icon or click target. Every 5 s the front card goes
  to the back and the next card with new work comes forward. It doesn't shuffle while the pointer is over the preview
  or automation is stopped, and with Reduce Motion the switch is a short fade. When an agent behind clicks, types or
  scrolls, its card's edge brightens for a moment. The panel grows by 7 pt per card behind (14 pt at most) instead of
  46 pt, plus the front card's 7 pt task tag. The thumbnail strip, the title chip and the blue ring of a switch are
  gone.
- **Each task has its own color in the preview.** It shows as a soft pastel tag along the top of the front card and
  on the edges of the cards behind; the page itself is never tinted. The click ripple uses it too. Two sessions of the
  same agent are two tasks, so they get two colors, and a task's tabs share one. Green, amber and red stay reserved
  for done, paused and stopped. Live activity items carry the `taskId` they belong to.
- **The preview has a fixed size.** It no longer grows or shrinks with the page or window it shows: the picture fills
  it from the top-left corner and whatever doesn't fit is cut off. The agent's cursor and highlights follow the same
  crop.
- **The preview has no Stop or Resume.** It only shows what is happening. Stop and resume from the UseMac menu or
  with ⌘⇧⎋. A stopped preview keeps its red border, and the collapsed pill says "Stopped".
- **A softer shadow.** The preview draws its own light shadow instead of the macOS window shadow.
- **Agents no longer resize Chrome tabs.** A tab used to be laid out at 1280×800 while UseMac thought it was in the
  background, or when an agent asked for a viewport size, so a tab you were watching could show the page in a
  1280×800 area inside a wider window. Now every tab keeps the size Chrome gives it, and the preview shows the page
  at that real size. `browser_observe` ignores `viewportWidth`, `viewportHeight` and `deviceScaleFactor`;
  `browser_screenshot` scales its image down to fit `viewportWidth` × `viewportHeight` (CLI `--width`/`--height`)
  and ignores `deviceScaleFactor` (`--scale`).

## [0.6.0-beta.3] - 2026-11-26

### Added

- **Report a problem from your agent**: after a failure that looks like a UseMac bug, an agent can ask UseMac for a
  problem report (`report_prepare`, MCP `usemac_report_prepare`, CLI `usemac report`). UseMac builds it from the
  agent's description, the app, extension and macOS versions, the execution mode, and the task's activity and error
  codes. It removes typed text, emails, tokens and keys, your home folder, URL query strings, long numbers and your
  name, and shows the result in a **Review problem report** window, where you can edit it. Once you check that it
  has no personal or sensitive data, **Open issue on GitHub** opens a prefilled issue that you submit yourself.
  Agents never see the report or your decision, and only your own click sends it. One report shows at a time
  (`REPORT_IN_REVIEW`).
- A **How to contribute** section in the README: reporting a problem, what a report contains and what is removed,
  building and testing, and opening a pull request.
- The menu bar shows the execution mode while it isn't Autonomous: an eye badge for Read-only, the tooltip names the
  mode, and a "Mode: …" line in the menu opens Settings at Safety.
- Refusals caused by the execution mode, a pause or the emergency stop carry an `error.hint` that names it and tells
  the agent to ask you to change it in Settings → Safety. The CLI and MCP show it as the `Next:` line.
- **Ask mode**: a new execution mode between Autonomous and Block sensitive. An upload, a ⌘/⌃ shortcut or a page
  script waits until you click **Allow once** or **Deny** in a prompt next to the live preview; nobody answering
  within 45 s denies it. For shortcuts and page scripts you can also allow the rest of the task. Agents get
  `APPROVAL_DENIED` or `APPROVAL_TIMEOUT` (CLI exit code 4).
- App and site rules in **Settings → General**: block apps (by bundle ID) and sites (by host) that agents may never
  see, control or capture, or allow only the ones you list. Password managers, Keychain Access and password-manager
  web vaults are blocked by default. Blocked apps and tabs are hidden from `list_apps` and `browser_tabs` and left
  out of the preview and display screenshots, and requests that would reach them fail with `TARGET_BLOCKED` (CLI
  exit code 4). The rules can only be changed in the app.
- Several agents can run at once without colliding. Any request can carry the `taskId` from `task_start` (top-level
  `taskId`, CLI `--task` or `USEMAC_TASK`, automatic over MCP). A task's browser requests without `tabId` go to its
  own last tab, and the windows and tabs it acts in are its own until it finishes: another task's action there
  fails with `TARGET_BUSY` (CLI exit code 6, wait and retry). Reads keep working, and callers that don't use tasks
  are never refused.
- The live preview names the agent on each card (`task_start` `agent`, CLI `usemac start --agent`; MCP clients show
  their own name). `task_complete` returns a `taskSummary` (requests, actions, blocked steps, tabs, duration), and
  `usemac done` prints it.
- The audit log is kept on disk and survives restarts: one JSON Lines file per day in `~/Library/Application
  Support/UseMac/audit/`, kept for 30 days by default (**Settings → General → History**). Each entry names its
  task. **Settings → History** filters by task, app and result and exports JSON Lines or CSV. `audit_log` takes
  `limit`, `sinceMs` and `taskId`, and `usemac audit` prints the log.
- While an agent works in a Chrome tab you're looking at, the tab shows a blue border and a pill: "UseMac is
  controlling this tab", the current step and a **Stop** button that stops the agent like Stop in the HUD. Agents
  never see them in observations, screenshots or vision results.
- **Settings → Chrome Extension** and the extension popup show each profile's extension version and where Chrome
  loads it from, flag an extension older than the app's copy or loaded from another folder, and **Reload** it with
  no trip to `chrome://extensions`. `browser_status` reports the same (`extensionSource`, `extensionOutdated`, …),
  and `browser_reload_extension` (CLI `usemac browser reload-extension`) reloads it and waits until it pairs again
  (new errors: `EXTENSION_RELOAD_UNSUPPORTED`, `EXTENSION_RELOAD_TIMEOUT`, `BROWSER_BUSY`).
- The setup guide offers **Add from Chrome Web Store** first once the app knows the store ID, with **Load it
  unpacked instead** as the fallback. `scripts/package-extension.sh` checks the manifest version against the app
  and keeps dev files out of the store zip.
- `scripts/smoke.sh`, a live smoke run to use before releases (see `docs/SMOKE.md`), and `scripts/bench.sh`, a
  reproducible benchmark for local IPC latency and snapshot vs. screenshot tokens.
- Continuous integration: every pull request and push to `main` runs the Swift and Chrome extension tests on an
  Apple Silicon runner.

### Changed

- **Settings → History** folds repeated entries into one row with a count and a time range, so an agent listing
  tabs twice a second no longer floods it. Click the row to see each entry. Actions are marked apart from
  observations, and failures in red. A new **Observations** switch hides observations, so you see what agents
  changed. What is stored and exported is unchanged.
- `POLICY_BLOCKED` messages name the mode the way Settings does ("UseMac is in Read-only mode, …"), and the live
  preview caption says which mode blocked the action.
- The app icon's drop shadow is lighter and tighter, like the system's own icons, instead of a dark halo.
- The live preview's caption says which step failed and why, in plain words (for example "Couldn't click “Open”",
  "needs the app in front"), instead of "Batch failed", with a failure mark instead of a spinner.
- The CLI and the MCP server wait 75 s longer for `act`, `browser_act` and `browser_extract`, which can now wait
  for your answer in Ask mode, and `usemac act` waits up to 60 s for a step like MCP does.
- The agent guide, the skill and the README list every socket method and error code UseMac returns, and a test
  keeps them in sync with the code.
- Building from source: the CLI product is now `usemac-cli`, so it no longer overwrites the app on case-insensitive
  volumes. The app still installs it as `Contents/Helpers/usemac`.
- Website: the performance numbers are measured with `scripts/bench.sh` and linked to a README "Benchmarks"
  section, the unbacked "−97% vision tokens" and "0.5 s on-device MLX" claims are gone, and the hero demo shows a
  generic agent.
- Bridge protocol (still v2): `hello` carries an optional `extensionId`, `ready` may carry `extensionStatus`, and
  new `tab_control` / `stop_requested` messages drive the tab indicator.
- Native `pressKey` takes the same key names as Chrome: `home`, `end`, `pageup`, `pagedown`, `forwarddelete`,
  `f1`–`f12` and punctuation, and an unknown key's error lists the names it takes.

### Fixed

- Settings → Safety: the execution mode picker is a list with each mode's full name and a one-line description,
  instead of five cut-off segments ("Au… Ask Bl… Re… P…").
- The Setup guide offers the same execution modes as Settings, Ask included, with the same names and descriptions.
  Paused stays in Settings.
- Agents no longer fail with no visible reason when the mode isn't Autonomous. A test pins Autonomous as the mode a
  new install starts in.
- `usemac audit --task <id>` filters by task again.
- With several agents working at once, the preview no longer jumps between their cards every second. The card in
  front stays until you pick another one, it goes away or its task finishes. The others keep updating in the
  filmstrip, and their captions, cursor and clicks no longer show up on the card you are watching.
- A Chrome tab no longer changes size when you switch away from it while an agent works there. In the
  background it keeps the size it had on screen instead of jumping to 1280×800, so the page doesn't reflow and
  the agent's clicks land where it measured them.
- When several agents work at once, one finishing no longer closes the other's Chrome tabs. `task_start` returns a
  `taskId`; pass it to `browser_open` and `task_complete` (CLI `--task`) and only that task's tabs close and only its
  preview cards are marked done. A finished agent's card now leaves the filmstrip after its check even while others
  keep working, and the preview closes only when every task is done.
- Real mouse input and keys only go to the window UseMac works in. With the app in front but that window covered,
  `scroll` and `hover` run in the background, and coordinate clicks, `type` and `pressKey` fail with
  `TARGET_NOT_FRONTMOST` instead of landing in the window on top, which could be yours.
- Native `scroll` on a web page that ignores the wheel now scrolls it in real Chrome, `setValue` no longer brings a
  covered window forward or reports `effect: none` for a value Chrome took, and clicks on a tall element aim at its
  visible part.
- Chrome no longer ends up with several "UseMac" tab groups in one window when agents use tabs at the same time;
  existing duplicates are merged the next time UseMac uses a tab there.
- Finishing a task no longer closes a tab another task opened just before the cleanup, closed tabs are forgotten,
  and a `taskId` naming a finished task no longer finishes another one.
- The live preview no longer keeps grey placeholder cards with busy dots that never stop, and keeps the selected
  card's picture instead of only a spinner when its window can't be streamed.
- The live preview of a Chrome tab no longer freezes when its window is covered by other windows.
- A native file picker step for a file in `/tmp`, `$TMPDIR` or a hidden folder answers at once with
  `TARGET_NOT_FRONTMOST` and says how to get the file in, instead of searching for 12 s and failing with "element
  not found".
- Builds with a Chrome Web Store ID still accept the extension loaded unpacked from UseMac.app, and
  `usemac.bridge.allowedExtensionIds` lets them accept a copy loaded from another folder.
- Checking whether the local vision runtime is installed no longer scans every file of it.
- A Chrome `setValue` step with no field (`elementId`, `selector` or a point) is refused with `INVALID_REQUEST`
  instead of typing into whatever field had focus.

### Security

- The live preview only shows UseMac's own Chrome tabs and apps an agent named. A screenshot, observe or action
  that names no app (so it falls back to the app in front, usually your own) no longer makes the preview show that
  app, and a failed step on a closed tab no longer leaves an empty card.
- Agents can no longer observe or act on UseMac's own windows, such as Settings. Requests that name UseMac
  return `SELF_TARGET_BLOCKED`, and `list_apps` no longer lists it.
- The audit log no longer copies what agents typed: typed text, `setValue` values, `eval` scripts and OCR results
  are kept only as their length unless you turn on **Record typed text**, and URLs lose their credentials and
  secret-looking query values.
- Only a physical click answers an Ask prompt: clicks posted by any process and Accessibility actions are ignored,
  UseMac refuses to send real input onto the prompt, and no socket method or MCP tool can answer it.
- Every spelling of ⌘ and ⌃ (`meta`, `command`, `control`, …) counts as a shortcut for Block sensitive and Ask
  mode. Before, a Chrome `pressKey` with `meta` was pressed as ⌘ without being blocked or held.

## [0.6.0-beta.2] - 2026-11-25

Fixes from the first days of the beta, mostly in Chrome and the live preview.

This beta is not notarized yet: the first time, open it with right-click > Open, or allow it in
System Settings > Privacy & Security ("Open Anyway"). If you installed 0.6.0-beta.1, it updates itself.

### Fixed

- A Chrome tab UseMac controls now keeps its real width and no longer flickers while you are looking at it.
- The Resume button in the HUD's "Stopped" pill no longer wraps onto two lines.
- The preview filmstrip no longer shows the same Chrome tab twice when an agent does not name the Chrome profile.
- Activity that names no app (for example after pressing Resume) no longer makes the preview show whatever app is in front, such as your own screen; native work in a window showing a UseMac tab uses that tab's card.
- The Chrome extension reports its real version to the app instead of a fixed "0.5.0".

## [0.6.0-beta.1] - 2026-11-25

A reliability pass on everything agents do in the background, and a new live preview.

This beta is not notarized yet: the first time, open it with right-click > Open, or allow it in
System Settings > Privacy & Security ("Open Anyway").

### Added

- **Semantic targets.** Steps can name an element by what it is (`match`: role, title, value or text)
  instead of an id from an earlier observe. `usemac find` shows what a match would hit.
- **New steps:** `scrollIntoView`, `axAction` (any accessibility action, such as `AXOpen`) and `waitFor`
  (until an element appears or goes away).
- **Effect reporting.** Each step says whether anything changed (`effect`), with a warning when it did not,
  instead of a silent "ok".
- **Foreground bursts** (`"foreground": true`): when real keyboard or mouse input is unavoidable, UseMac brings
  the app forward, runs the steps and gives the screen back. It refuses while you are typing (`USER_ACTIVE`).
- **Window targeting** (`window`): observe and act in a window that is not focused, such as a Chrome window
  UseMac opened in the background.
- **Chrome restricted pages.** Pages Chrome does not let extensions script (Chrome Web Store, `chrome://`)
  answer `RESTRICTED_PAGE` right away, with a hybrid flow that switches to native accessibility.
  `browser_open` gains `activate` and `newWindow`.
- **Tab cleanup.** About two seconds after `task_complete`, UseMac closes the Chrome tabs it opened. It never
  closes your own tabs, the tab you are looking at, or tabs with a running download; agents can keep tabs with
  `keepTabIds` or `keepTabs`.
- **Filmstrip preview.** With several tabs or apps, the preview shows the active one large and live thumbnails
  of the others, and makes it clear when another one comes to the front.
- Per-command help in the CLI (`usemac help <command>`), new error codes with exit codes, and the new fields in
  the MCP tools and agent guides.
- **Beta updates.** A "Beta updates" switch in Settings > Software Updates (on by default in beta builds).
  Pre-releases are published in Sparkle's beta channel, so stable installs are never moved to a beta.
  Updates are now signed with an EdDSA key.

### Changed

- **Element ids are stable** across observes, and elements scrolled out of view are listed as `(offscreen)` and
  scrolled into view before UseMac acts on them.
- **Background scrolling** moves native scroll views through their scroll bars and pages web content by
  scrolling the next offscreen element into view, with no events and no focus change.
- **File pickers** are driven without focus: UseMac browses to the file or searches for it, selects it and
  presses Open.
- The live preview and screenshots follow the exact window being worked on (by window id) and stay on it.
- The preview's element highlight is drawn on screen only where the target window is actually visible;
  otherwise it appears inside the preview.

### Fixed

- The preview could show another window of the same app (for example a different Chrome window), flicker
  between windows and resize unexpectedly.
- Screenshots and local vision could use a tiny helper window and answer confidently from it; they now refuse
  (`CAPTURE_TOO_SMALL`).
- Steps reported success when nothing happened (background scrolls, clicks posted to an inactive app).
- A tab that only lost its live stream disappeared from the preview, and a tab brought forward after reading it
  showed a stale, half-loaded frame.

### Security and privacy

- Real keyboard and mouse input is only sent when the target app is in front (`TARGET_NOT_FRONTMOST`), so it can
  never land in the app you are using.
- A batch refuses to run when the window changed since the last observe (`STALE_SNAPSHOT`), instead of acting on
  the wrong page.
- The preview never shows your own Chrome tabs: native work on a tab that is not UseMac's does not open the
  preview, and Chrome windows only appear when they show a UseMac tab.

## [0.5.0] - 2026-11-25

First public release.

### Added

- UseMac app for macOS 15+ on Apple Silicon with a background control daemon, the `usemac` CLI and an MCP server.
- Native accessibility control of Mac apps without stealing focus, and the UseMac Browser Bridge extension for
  Chrome with a paired, local-only connection.
- Execution modes (autonomous, block sensitive, read only, paused), the ⇧⌘⎋ kill switch and an audit log.
- Live preview HUD, on-device vision (Apple Vision OCR and a local MLX model) and a first-run setup guide.
- Sparkle 2 updates and a drag-to-Applications DMG.

[Unreleased]: https://github.com/diegosquid/usemac/compare/v1.2.0...HEAD
[1.2.0]: https://github.com/diegosquid/usemac/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/diegosquid/usemac/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/diegosquid/usemac/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/diegosquid/usemac/compare/v0.11.0...v1.0.0
[1.0.0-rc.2]: https://github.com/diegosquid/usemac/compare/v1.0.0-rc.1...v1.0.0-rc.2
[1.0.0-rc.1]: https://github.com/diegosquid/usemac/compare/v0.11.0...v1.0.0-rc.1
[0.11.0]: https://github.com/diegosquid/usemac/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/diegosquid/usemac/compare/v0.9.0-beta.1...v0.10.0
[0.9.0-beta.1]: https://github.com/diegosquid/usemac/compare/v0.8.0-beta.1...v0.9.0-beta.1
[0.8.0-beta.1]: https://github.com/diegosquid/usemac/compare/v0.7.0-beta.1...v0.8.0-beta.1
[0.7.0-beta.1]: https://github.com/diegosquid/usemac/compare/v0.6.0-beta.3...v0.7.0-beta.1
[0.6.0-beta.3]: https://github.com/diegosquid/usemac/compare/v0.6.0-beta.2...v0.6.0-beta.3
[0.6.0-beta.2]: https://github.com/diegosquid/usemac/compare/v0.6.0-beta.1...v0.6.0-beta.2
[0.6.0-beta.1]: https://github.com/diegosquid/usemac/compare/v0.5.0...v0.6.0-beta.1
[0.5.0]: https://github.com/diegosquid/usemac/releases/tag/v0.5.0
