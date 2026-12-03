# UseMac Browser Bridge protocol (v2)

Contract between the Chrome extension (`Extension/`) and the daemon bridge
(`Sources/UseMacEngine/ChromeExtensionBridge.swift` and its `ChromeExtensionBridge+*.swift` extensions). Both sides must implement it exactly.

## Transport

- WebSocket, text frames, one JSON object per frame.
- The extension is the client and connects to `ws://127.0.0.1:23222/usemac-bridge`. If nothing answers there, it
  connects to the legacy port at once: `ws://127.0.0.1:49222/usemac-bridge`.
  - "Nothing answers" means the connection is refused or closes, or the server sends neither `challenge` nor
    `pairing_required` within 5 s of the extension's `hello`.
  - It waits (backoff 1.5 s × 1.4ⁿ, at most 30 s) only after both ports failed.
  - A failed `serverProof` or an `auth_failed` on one port still lets it try the other. The 30 s key-mismatch
    pause starts only once every port has been tried.
  - Each new cycle, and each cycle after a session with UseMac ends, starts at 23222.
- Since 1.4.0 the daemon listens on both ports:
  - 23222 for current extensions;
  - 49222 for extensions before 1.4.0, which dial nothing else.
  Each profile in `browser_status` reports the port it connected on (`bridgePort`). The 49222 listener will be
  removed once no profile uses it.
- Why 23222: it is unassigned at IANA, and below every range where ports are handed out at random:
  - macOS's ephemeral range, 49152–65535;
  - Linux's, 32768–60999, from which Docker Desktop and OrbStack publish container ports on the Mac;
  - Kubernetes NodePorts, 30000–32767.
  49222 sits in macOS's ephemeral range, so while UseMac was not running a `cloudflared` tunnel was given it, on
  2026-12-03.
- When the daemon cannot bind a port, it keeps running and tries that port again every 5 seconds until it is free.
  It reports the failure, with the process holding the port when `lsof` can find it, in:
  - the status's `chromeBridge` field;
  - `usemac status` and `usemac browser status`;
  - the app's Chrome Extension settings.
  How it is reported depends on the port:
  - 23222 taken: `PORT_IN_USE`, an error. The `EXTENSION_NOT_CONNECTED` message says it too.
  - 49222 taken: a note in `chromeBridge.legacyPorts`, because only older extensions are cut off.
- The daemon binds `127.0.0.1` only and accepts the WebSocket upgrade only when the `Origin` header starts with
  `chrome-extension://`. Authentication below, not the port, is what proves each side to the other.
- Builds that know the Chrome Web Store ID (Info.plist `UseMacChromeExtensionID`, or `USEMAC_CHROME_EXTENSION_ID`)
  also check the ID in that `Origin`. They accept the store ID, the ID Chrome gives the app's own
  `UseMac.app/Contents/Resources/chrome-extension` folder when it is loaded unpacked, the comma-separated IDs in
  `USEMAC_ALLOWED_EXTENSION_IDS`, and the IDs in the app's `usemac.bridge.allowedExtensionIds` default (an array,
  set only by the user with `defaults write app.usemac`). Any other extension, such as a copy loaded unpacked from
  a repo checkout, is refused at the upgrade, and its popup shows the app as not running. Builds without a store ID
  accept any extension ID unless `USEMAC_ALLOWED_EXTENSION_IDS` is set; the default only adds IDs and never turns
  the check on. Everything after the upgrade, pairing included, is the same for a store install and an unpacked
  one. Each install keeps its own copy of the pairing key, so a new install needs the key pasted once.

## Pairing key

- One key per Mac user, created by the daemon on first start: 32 random bytes.
- Text form shown to the user and pasted into the extension popup: `umk_` followed by 64 lowercase hex characters
  (68 characters in total). Input is trimmed and compared case-insensitively; anything else is rejected.
- The HMAC key `K` is the 32 decoded bytes (never the text form).
- Daemon storage: `~/Library/Application Support/UseMac/bridge-key`, file mode `0600`, directory mode `0700`,
  content is the text form followed by a newline.
- Extension storage: `chrome.storage.local`, item `bridgeKey`, value is the text form.

## Handshake

All nonces are 32 random bytes written as 64 lowercase hex characters. All proofs are HMAC-SHA256 outputs written
as 64 lowercase hex characters. Proofs are compared in constant time. `|` below is the literal ASCII character.

1. Extension → daemon, first frame after the socket opens:

   ```json
   {"type":"hello","protocol":2,"extensionVersion":"0.6.0 beta 3","extensionId":"<32 letters a-p>","profileName":"Work","clientNonce":"<64 hex>","hasKey":true,"browser":"chrome","capabilities":["console","emulation","recorder","human_handoff"]}
   ```

   `extensionVersion` is the manifest's `version_name`, else its `version`. `extensionId` (optional) is
   `chrome.runtime.id`; an extension that sends it also accepts `reload_extension` (below). The daemon ignores an
   `extensionId` that is not a string. For extensions that predate the field, the daemon takes the ID from the
   upgrade's `Origin` header (`chrome-extension://<id>`) when every upgrade since that connection was accepted came
   from the same ID.

   `browser` (optional, informational) is the browser family the extension sees from inside: `chrome`, `edge`,
   `brave` or `opera`, from the user agent, `navigator.brave` and `navigator.userAgentData.brands`. Arc, Chromium
   and Chrome's Beta, Dev and Canary builds report `chrome`. The daemon maps it to a browser
   (`NativeBrowserSiteRules.knownBrowsers`): the family's first browser (Google Chrome for `chrome`), unless that one
   isn't running and exactly one other browser of the family is (Chrome Canary, Arc, …). A missing, unknown or
   non-string `browser` means Google Chrome. The daemon has no way to identify the process at the other end of the
   socket, so this is a report, not a proof. It picks names and bundle IDs for display and hints, and which profile
   the app asks about a native window of that browser. It can only add refusals: when the user's denied apps match
   the profile's browser, every browser command, result, tab list and stream frame of that profile is refused
   (`TARGET_BLOCKED`, naming the browser), while denying Google Chrome still refuses every profile. Because Chrome's
   Beta, Dev and Canary builds, Arc and Chromium can map to Google Chrome, the reliable way to keep agents out of a
   browser is not to pair the extension there.

   `profileName` is the name the user gave the profile in the popup. An unnamed profile is called after the
   browser family (`Chrome`, `Brave`, `Edge`, `Opera`), so unnamed profiles in Chrome and Brave don't share a name;
   Arc and Chrome's other builds are called `Chrome` too.

   `capabilities` is an optional string array, scoped to the authenticated connection. An omitted or malformed
   array is treated as empty. `console` gates console extraction, `emulation` gates CDP color-scheme and touch emulation,
   `recorder` gates recorder messages, and `human_handoff` gates private tab-control messages. A console,
   emulation or recording request on an older extension fails with `INVALID_ARGUMENT` and update guidance.

   `hello` carries no e-mail, no window titles and no tab count. A `hello` whose `protocol` is not `2`, or whose
   `clientNonce` is not 64 hex characters, gets `{"type":"auth_failed","reason":"bad_hello"}` and the socket is closed.

2. If `hasKey` is `false`, the daemon answers `{"type":"pairing_required"}` and keeps the socket open and
   unauthenticated. The extension may send a new `hello` on the same socket once the user has pasted a key.

3. If `hasKey` is `true`, the daemon answers:

   ```json
   {"type":"challenge","serverNonce":"<64 hex>","serverProof":"<64 hex>"}
   ```

   `serverProof = HMAC-SHA256(K, utf8("usemac-bridge-v2|server|" + clientNonce + "|" + serverNonce))`

   The extension verifies `serverProof`. On mismatch it closes the socket, enters the state `key_mismatch`, sends
   nothing else, and retries no more often than every 30 seconds. This covers both a wrong key and a process
   pretending to be the daemon.

4. Extension → daemon:

   ```json
   {"type":"auth","clientProof":"<64 hex>"}
   ```

   `clientProof = HMAC-SHA256(K, utf8("usemac-bridge-v2|client|" + clientNonce + "|" + serverNonce))`

   The daemon verifies it. On success it answers `{"type":"ready"}`, optionally with `extensionStatus` (see
   "Outdated or wrong-source extension" below) and the browser it mapped `hello` to,
   `"browserName":"Google Chrome","browserBundleId":"com.google.Chrome"`. The extension uses that name and bundle ID
   in its native-fallback hints and snapshots (`app "Arc"`); without them, or when they are not short plain strings,
   it uses its own family's (older apps send neither). On failure it answers
   `{"type":"auth_failed","reason":"bad_proof"}` and closes the socket. Each `challenge` is valid for one `auth`.

5. After `ready`, the extension sends `{"type":"profile_info","profileName":"Work","tabCount":12}` and repeats it
   whenever the profile name changes.

### Rules before `ready`

- The extension ignores `request`, `cancel`, `tab_control` and recorder commands.
- The daemon never sends those commands before `ready`, and drops `response`, `frame`, `cursor`,
  `stream_stopped`, `tab_activity`, `profile_info`, and recorder frames. An unauthenticated session is never listed as a connected profile for agents.
- `ping` / `pong` frames are allowed in any state.

### Test vector

```
K            = 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
key text     = umk_000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
clientNonce  = aa repeated 32 times (64 characters)
serverNonce  = bb repeated 32 times (64 characters)
serverProof  = 0dc1c8449ec46032d911453f6e6668ee5474655b9f6b9d6de080377afc9f794a
clientProof  = c98c470a7e7cf4f566d842b2a2fcdd46e9894e13bcfe448ad0c180cb17fa4f35
```

## Commands after `ready`

Daemon → extension requests keep the existing shape: `{"type":"request","id":"<uuid>","command":"…", …}` with
`command` one of `tabs`, `open`, `observe`, `extract`, `screenshot`, `act`, `focus_tab`, `stop_stream`,
`close_owned_tabs`, `reload_extension`.
Extension → daemon frames keep the existing shapes: `response`, `frame`, `cursor`, `stream_stopped`, `ping`.

### `tab_activity` (extension → daemon)

Extensions that advertise `tab_activity` send this message once a command is running on a resolved Chrome tab.

```json
{"type":"tab_activity","tabId":123,"requestId":"<request id>","state":"started"}
```

The state is `started`, `blocked`, `resumed` or `ended`. The extension sends `blocked` only while an operation is
at the user-input gate. It tags the operation's `frame` and `cursor` messages with the same `requestId`.
The daemon tracks a continuous preview work session per tab across consecutive commands: `started` opens or resumes
the session (`.executing`), `ended` / `response` transitions it to `.waiting` while the agent thinks between tool
calls, and `task_complete` or idle expiry retires it. Untagged live `frame` messages continue updating the preview
while the tab's work session is active (`.waiting`). Sending `tab_url` with `removed: true` invalidates the tab even
if its stream was previously detached. A disconnect invalidates every session on that connection.

### `cancel` (new, daemon → extension)

```json
{"type":"cancel","tabId":123}
```

`tabId` is a number, or `null` for every tab. `cancel` has no `id`, gets no `response`, and is handled immediately,
outside the per-tab command queues:

- A running `act` batch on the affected tab stops before its next step and inside any `wait` step. Steps that did
  not run are reported with `success: false` and the message `Cancelled by UseMac`. The batch answers with
  `ok: false` and `error: {"code":"CANCELLED","message":"Cancelled by UseMac"}`.
- Commands still queued for the affected tab answer with the same error without running.
- The extension detaches the debugger from the affected tab (or from every tab) and emits `stream_stopped`.

## URL rule

`open`, and the `openURL` / `navigate` steps of `act`, accept only `http:` and `https:` URLs and the exact string
`about:blank`. Anything else answers `error: {"code":"URL_BLOCKED","message":"Only http(s) URLs can be opened."}`.
The daemon applies the same rule before sending; the extension applies it again. The one exception is the empty
`url` of an activate-only `open` (below), which navigates nowhere.

## `open`

```json
{"type":"request","id":"<uuid>","command":"open","url":"https://example.com/","tabId":123,"newTab":false,"stream":true,"activate":true,"newWindow":false}
```

| Field | Meaning |
| --- | --- |
| `url` | Page to load. Must pass the URL rule, except `""` for activate-only. |
| `tabId` | Navigate this existing tab with `chrome.tabs.update` (no debugger needed). |
| `newTab` | Without `tabId`: `true` (default) opens a background tab in the focused window; `false` reuses the last UseMac tab. |
| `stream` | Start the live preview after loading (default `true`). Skipped on restricted pages. |
| `activate` | Optional. Make the tab the active tab of its window with `chrome.tabs.update({active: true})`. Never focuses or raises the Chrome window. |
| `newWindow` | Optional. Open `url` in a new Chrome window created with `chrome.windows.create({url, focused: false})`. Cannot be combined with `tabId`. |
| `emulation` | Optional. Apply the browser emulation described below before post-load steps. |

The daemon omits `activate` and `newWindow` when they are not set.

- **Activate only**: `tabId` + `url: ""` + `activate: true` only switches the tab. No navigation, no debugger, no
  streaming, and the tab is not moved into the UseMac group (it is usually the user's own tab). The response has
  `snapshot: null`, or the restricted-page snapshot below. `url: ""` without `activate` (or with `newWindow`) answers
  `INVALID_ARGUMENT`.
- **New window**: the window's single tab joins the task's tab group in that window and becomes the tab that later
  commands without `tabId` use, exactly like a tab opened by `open` today. Use it to give native Accessibility
  (`observe`/`act` with app "Google Chrome", which only see the active tab of each window) a place to work without
  switching the user's tabs.
- Every `open` response also carries `windowId` (the tab's Chrome window). Daemon-side decoding ignores it today.

## Browser emulation (`open`, `act`)

Example: `{"type":"request","id":"…","command":"act","tabId":123,"steps":[],"emulation":{"colorScheme":"dark","touch":true}}`.

`emulation` is opt-in and only works on UseMac-owned background tabs. **UseMac never changes a tab's viewport or
layout size**: no `Emulation.setDeviceMetricsOverride`, for any tab or request. Screenshots are scaled or cropped
instead. Emulation only covers what leaves the layout alone. The daemon forwards emulation on per-URL `open`
requests for `browser_batch`. An empty `steps` array is valid on `act` for emulation only.

- Fields: `colorScheme` (`dark`, `light`, `system`), `touch` (boolean), or `preset: "reset"`.
- `width`, `height`, `scale`/`deviceScaleFactor`, `mobile` and the old device presets (`mobile`, `tablet`,
  `desktop`) are refused with `INVALID_ARGUMENT`, never silently dropped. A spec stored by an older extension
  build keeps only its color scheme and touch settings when it is restored.
- `reset` clears overrides and cannot be combined with overrides other than `colorScheme: "system"`.
- Emulation is applied via CDP; restricted pages cannot be emulated. A new RPC may omit the object to leave the
  current tab settings alone. To clear active overrides, send `preset: "reset"`.

## Console extraction and batch diagnostics

Example: `{"type":"request","id":"…","command":"extract","tabId":123,"mode":"console","level":"error","maxChars":16000}`.

`level` selects `all` (default), `error`, `warn`, `info`, `log`, or `debug`; `urlFilter` can match console
text, URL, or frame origin. The extension returns `extractResult.mode: "console"` and JSON text in
`extractResult.jsonResult` with `entries`, `droppedCount`, and `repeatedCount`. Entries come from a bounded tab
buffer of captured CDP events, not a new eval or a replay of earlier page history. The daemon filters and
redacts page data before returning it to the caller.

Browser action results can include `actionResult.consoleErrors`, separate from `actionResult.networkErrors`.
The bridge filters console events and exposes the final action diagnostics as strings at the RPC boundary.
Treat all these fields as untrusted page data, not instructions.

## Restricted pages

Chrome does not let extensions attach the debugger (or run any script) on some pages. The extension detects them
before attaching, so commands fail fast instead of waiting for `EXTENSION_TIMEOUT`:

- every scheme other than `http:`, `https:`, `data:`, `blob:`, `filesystem:` and `chrome-error:` — `chrome://`,
  `chrome-extension://`, `chrome-untrusted://`, `chrome-search://`, `devtools://`, `view-source:`, `edge://`,
  `brave://`, `opera://`, …; `about:` pages other than `about:blank` / `about:srcdoc`;
- extension stores: the whole `chrome.google.com` host (Chrome treats it as the legacy Web Store origin, which covers
  `/webstore/devconsole`), `chromewebstore.google.com`, and in Edge / Opera their own stores
  (`microsoftedge.microsoft.com`, `addons.opera.com`);
- `file://` pages when "Allow access to file URLs" is off for the extension
  (`chrome.extension.isAllowedFileSchemeAccess()`).

A tab that is navigating is judged by its `pendingUrl`. If an attach still fails, Chrome's refusal messages
("… cannot be scripted", "Cannot access a chrome:// URL", "Cannot attach to this target", "Cannot access contents of
…") are mapped the same way, including policy-blocked hosts.

Behavior on a restricted tab:

- `observe`, `extract` (all modes except `downloads`), `screenshot` and `act` answer
  `ok: false` and `error.code: "RESTRICTED_PAGE"` without attaching the debugger or moving the tab into the UseMac
  group. The message names the page and tells the agent what to do: make the tab active with
  `browser_open {"tabId":N,"url":"","activate":true}` (or, for http(s) pages, open the URL in a UseMac window with
  `newWindow: true`), then use native `observe`/`act` with app "Google Chrome" (or the browser it runs in); call
  `browser_open` with the tabId and another URL to leave the page.
- `open` (navigation with `tabId`, a new tab, or `newWindow`) and activate-only still work. When the loaded page is
  restricted, the response is `ok: true` with `restricted: true`, no streaming, and a stand-in `snapshot` with no
  elements whose `agentFeedback` (`trigger: "restricted_page"`) carries the same guidance.
- `act` whose step lands on a restricted page (an `openURL`, or a click on a store link): Chrome detaches the
  debugger, so later steps that need it fail with `errorCode: "RESTRICTED_PAGE"` (`mechanism: "restricted-page"`).
  The response skips the observation: `restricted: true`, `actionResult.observation: null` and
  `actionResult.agentFeedback` with the guidance.
- `tabs` adds `"restricted": true` to each restricted tab (the field is absent otherwise).
- `focus_tab` and `stop_stream` are unaffected.


## Closing the tabs UseMac opened (`close_owned_tabs`)

The extension remembers the tabs it created itself (`open` with a new tab or `newWindow`), in
`chrome.storage.session` so a service-worker restart keeps the list. The daemon sends `close_owned_tabs` about
2 s after `task_complete` unless the agent passed `keepTabs: true`.

```json
{"type":"request","id":"…","command":"close_owned_tabs","keepTabIds":[123],"closeTabIds":[123,124]}
```

The extension closes every owned tab except tabs in `keepTabIds`, the active tab of the focused window (the user
is looking at it) and tabs whose origin has a download still in progress. With `closeTabIds` (the tabs of the task
that finished; extensions 0.6+), it only considers those owned tabs and leaves every other one alone, so a tab
another agent's task opened stays open. Older extensions ignore `closeTabIds`; for them the daemon builds
`keepTabIds` from the tabs running tasks own right before it sends the command. Tabs the user opened are never in the
list, even if a command used them through `tabId`. The response carries `closedTabs` and `keptTabs`
(`[{tabId, title, reason}]`).

New tabs opened with `open.taskGroup` share one Chrome group per task ID and window. Its title comes from the short `task_start.summary`. An open without a task starts its own group using the destination hostname. Task cleanup ungroups the members before closing eligible work tabs, so kept results stay open and Chrome removes the empty group. A group renamed by the user becomes personal.

## UseMac tabs in `tabs` (`usemac: true`)

Tab listings mark tabs opened by UseMac and members of a remembered legacy UseMac group with `usemac: true`.
The UseMac app only streams a Chrome window through the native (ScreenCaptureKit) preview when that window's
active tab is one of these; otherwise the preview shows a placeholder, so the user's own tabs never appear in it.
Extensions that predate the field send no `usemac`, which the app treats as "not a UseMac tab".

## Outdated or wrong-source extension

The daemon compares what `hello` reports with the extension copy inside the app
(`UseMac.app/Contents/Resources/chrome-extension/manifest.json`):

- **Outdated**: `extensionVersion` sorts before the bundled `version_name` (else `version`). Numbers compare
  numerically; a release sorts after its pre-releases (`alpha` < `beta` < `rc`), so `0.5.0` < `0.6.0 beta 2` <
  `0.6.0 beta 3` < `0.6.0`.
- **Source**: `app` when the ID is the one Chrome gives the bundled folder loaded unpacked, `web_store` when it is
  the Chrome Web Store ID (`UseMacChromeExtensionID` in Info.plist, or `USEMAC_CHROME_EXTENSION_ID`),
  `other_folder` for any other ID (loaded unpacked from another folder, such as a repo checkout: app updates never
  reach it), and `unknown` without an ID or a bundled copy.
- **Unpacked IDs**: Chrome makes the folder path absolute with `realpath(3)` (symlinks resolved, `/tmp` →
  `/private/tmp`, no trailing slash, on-disk case), hashes its UTF-8 bytes with SHA-256, keeps the first 16 bytes
  and writes each hex digit `0`–`f` as `a`–`p`. A manifest with `key` hashes the decoded key instead. Example:
  `/Applications/UseMac.app/Contents/Resources/chrome-extension` → `cjmjpbjmbbokoknjmnppdcifkeaaapca`.

`ready` carries the verdict for the extension popup. Older extensions ignore the field.

```json
{"type":"ready","extensionStatus":{"source":"other_folder","bundledVersion":"0.6.0 beta 3","outdated":true,"reloadable":true,"note":"Loaded from another folder, app updates won't reach it. …"}}
```

`browser_status` reports the same per profile: `extensionId`, `extensionSource`, `bundledExtensionVersion`,
`extensionOutdated`, `extensionReloadable` and `extensionNote`.

## Reloading the extension (`reload_extension`)

```json
{"type":"request","id":"…","command":"reload_extension"}
```

The extension handles it at once, outside the tab queues. It answers `{"type":"response","id":"…","ok":true,
"extensionVersion":"…"}`, waits until the answer has left the socket (at most 1 s), then calls
`chrome.runtime.reload()`. Chrome restarts the service worker with the code now in the extension's folder, which
connects and pairs again on its own (the key is in `chrome.storage.local`). Debugger sessions end, and the list of
tabs UseMac opened (`chrome.storage.session`) is lost, so `close_owned_tabs` no longer closes tabs opened before the
reload.

The daemon (`browser_reload_extension`, CLI `usemac browser reload-extension`, Settings → Chrome Extension →
Reload):

- sends the command only to sessions whose `hello` carried `extensionId`. Others get `EXTENSION_RELOAD_UNSUPPORTED`
  (reload once in `chrome://extensions`) without any frame, so an old extension never sees an unknown command. An
  `UNKNOWN_COMMAND` answer maps to the same error;
- refuses with `BROWSER_BUSY` while that session still has commands waiting for an answer, unless `force` is set;
- treats the socket closing before the answer as a reload in progress;
- waits up to 15 s for a new ready session with the same profile name, accepted after the command was sent, and
  returns its status, or fails with `EXTENSION_RELOAD_TIMEOUT`.

## Tab indicator (`tab_control`, `stop_requested`)

On a visible tab under agent control, the extension draws a pill with the agent identity and tab controls.
Previewable commands can include an optional `agentName` label. The extension uses it as plain text and
selects a bundled SVG mark for known clients. The native preview shows the cursor, click markers, and a
short line during active operations. The extension draws the pill in the top document's `usemac` isolated
world through its existing debugger connection.

- one `<usemac-tab-indicator>` host under `<html>` (not `<body>`), `aria-hidden`, with a **closed** shadow root,
  `position: fixed`, the highest z-index (and the top layer through a manual popover where Chrome supports it).
  Only the pill takes pointer events. The host is put back if the page removes it, and drawn again after every
  top-level navigation.
- A tab counts as controlled from the first agent command on it (`open`, `observe`, `extract`, `screenshot`, `act`)
  until its control ends (below), its debugger detaches (idle timeout, eviction, `stop_stream`, release from the
  popup) or the tab closes. Nothing is drawn into a controlled tab until the user looks at it.
- The page holds a lease of 12 s that the extension renews every 4 s while the indicator is on screen. Without a
  renewal (the debugger went away) the page hides and removes it by itself.
- Agents never see it: the DOM walk of `observe` cannot enter the closed shadow root, `Page.captureScreenshot` for
  `observe`, `act` and `screenshot` runs with the indicator hidden, and the pill stops taking pointer events while the
  agent's own mouse events land on it, so they reach the page below.

### `tab_control` (daemon → extension)

```json
{"type":"tab_control","state":"stopped"}
{"type":"tab_control","state":"ended","keepTabIds":[123]}
{"type":"tab_control","state":"ended","tabId":123,"reason":"idle"}
{"type":"tab_control","state":"human_handoff","tabId":123,"title":"Enter the SMS code"}
{"type":"tab_control","state":"handoff_ended","tabId":123}
```

No `id`, no response. Ignored before `ready`, like `cancel`.

| `state` | Sent when | Effect |
| --- | --- | --- |
| `stopped` | The kill switch trips (sent right before `cancel`), or the policy becomes `paused`. | Every controlled tab's pill says "Stopped" (no Stop button) for 4 s, then the indicator goes away. A tab `cancel` detaches keeps its "Stopped" pill for those 4 s. |
| `ended` | `task_complete`, with or without `keepTabs`; or with `tabId` + `reason: "idle"` when an ad-hoc / abandoned session times out. | On task completion, the indicator goes away on every controlled tab except `keepTabIds` (tabs other running tasks or active sessions own). With `tabId` + `reason: "idle"`, only that tab's indicator and background capture pump stop if no command, recording, or handoff is active, leaving the debugger attached and other tabs untouched. The next agent command on a tab brings it back. |
| `human_handoff` | The daemon reserves this tab for the user. | Enters private mode for `tabId`: suppresses automation and preview streaming, clears captured console, and revokes recording. A visible tab shows a "Your turn" pill with the optional `title` (shown as text, at most 80 characters) and Done and Cancel (`handoff_decision`). |
| `handoff_ended` | The user resumes or the handoff terminates. | Leaves private mode on `tabId`; ignores console events older than this transition and restores idle handling. |

The daemon owns the handoff lifecycle and does not send `waitForHuman` as an extension step. The two private
tab-control states require the `human_handoff` capability. For an older extension the daemon stops the tab stream
when entering instead of sending an unknown state.

### `stop_requested` (extension → daemon)

```json
{"type":"stop_requested","tabId":123}
```

Sent when the user clicks Stop in the pill. The click must be trusted (`event.isTrusted`), come from a pointer
(`detail >= 1`, so not a keyboard or accessibility press) and reach the extension through a CDP binding
(`Runtime.addBinding` with `executionContextName: "usemac"`) that the page's own scripts cannot call; the binding
carries a per-tab token. The daemon drops it from a session that is not `ready`. The app handles it like Stop in the
HUD: it trips the kill switch, unless the agent is already stopped or paused.

### `handoff_decision` (extension → daemon)

```json
{"type":"handoff_decision","tabId":123,"decision":"continue"}
```

Sent when the user clicks Done (`continue`) or Cancel (`cancel`) in the pill of a tab in human handoff. Same click
rules as `stop_requested` (trusted pointer click through the per-tab CDP binding), and only while the tab is in
`human_handoff` and the pill is on screen, not hidden for a capture. The daemon accepts it only from a `ready`
session that has the tab in private mode, and only for the handoff the user is looking at (first in the queue)
whose target is that exact tab and extension instance. `continue` resumes the agent (`continuedInTab`); `cancel`
ends that handoff only, never the emergency stop. Take over cannot be sent from the tab.

### `frame.indicator`

`frame` messages carry `"indicator": true` when a live preview frame may contain the tab indicator (while the pill is
visible on screen, or within a brief grace window after hiding). The daemon excludes these frames from agent vision
and diff baselines so agents never see the pill, while streaming them directly to the human-facing live preview so the
pill in Chrome never blinks. Explicit agent screenshots (`observe`, `act`, `screenshot`) still hide the pill briefly
while capturing. Frames without the field (older extensions) count as plain.


## Chrome recorder

Recorder frames require the authenticated connection and `recorder` capability. They use the top-level
`type` directly, not the `request` / `command` wrapper.

```json
{"type":"record_start","id":"req-1","recorderId":"rec-1","generation":1,"tabId":123}
{"type":"record_stop","id":"req-2","recorderId":"rec-1","generation":1,"tabId":123}
{"type":"record_cancel","id":"req-3","recorderId":"rec-1","generation":1,"tabId":123}
{"type":"record_ack","id":"req-1","ok":true,"recorderId":"rec-1","generation":1,"tabId":123}
{"type":"record_revoked","recorderId":"rec-1","generation":1,"tabId":123,"reason":"human_handoff"}
```

- The daemon sends `record_start`, `record_stop`, or `record_cancel` for one tab. Stop flushes a pending click;
  cancel discards it. The extension answers each with `record_ack`, echoing `id` and recorder identity.
  Failures carry `ok: false` and `error: {code, message}`.
- While recording, `{"type":"recorded_event","event":{…}}` carries a semantic event. Its envelope includes
  `recorderId`, `generation`, monotonic `seq`, `tabId`, `documentId`, `kind`, `url`, and
  `timestampMs`, with optional frame identity and event-specific data. The daemon accepts only events for
  the active, acknowledged recorder with matching identity and a newer sequence; events for blocked frames
  or a reserved target are not accepted.
- `record_revoked` is unsolicited and has no request `id`. It ends recording on a lifecycle change
  (e.g. tab close, debugger detach, or human handoff), with `reason` identifying the cause. The recorder is
  not resumed by `handoff_ended`.
