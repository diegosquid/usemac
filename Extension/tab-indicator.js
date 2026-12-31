// The tab indicator: a pill naming the agent and offering tab controls on a tab
// an agent is controlling, while the user can see that tab. Loaded by background.js with importScripts; the
// functions below use its globals (state, sendWS, isTabVisibleToUser) when they run, never at load time.
//
// - It is drawn through the debugger connection UseMac already has, in the "usemac" isolated world, so it needs no
//   new permission. One host element with a closed shadow root, in the top layer when the page supports popovers.
//   Only the pill takes pointer events. The page script below puts the host back if the page removes it.
// - The page script holds a lease: without a renewal from the extension (debugger gone, extension restarted) it
//   hides itself, through a CSS animation even if its JavaScript is gone.
// - Stop and Resume accept only trusted pointer clicks. They share an isolated-world binding with user input.
// - The agent never sees it: observe's DOM walk cannot enter a closed shadow root and the host is outside <body>,
//   agent screenshots hide it while they capture, frames that show it are flagged so the app's vision does not
//   reuse them, and the pill stops taking pointer events while the agent's own pointer passes over it.

const TAB_INDICATOR_WORLD = "usemac";
const TAB_INDICATOR_BINDING = "__usemacTabIndicatorStop";
// Timings (the tests shorten some of them).
const TAB_INDICATOR_TIMING = {
  leaseMs: 12000, // the page hides the indicator unless the extension renews it within this time
  heartbeatMs: 4000, // renewal interval while an indicator is on screen
  stoppedLingerMs: 4000, // how long "Stopped" stays before the indicator goes away
  pointerGraceMs: 1000, // the pill ignores pointers this long after the agent's pointer was over it
  agentInputGraceMs: 80, // CDP input can arrive as trusted DOM events even after the command returns
  cdpTimeoutMs: 1500
};
const TAB_INDICATOR_POINTER_MARGIN = 8;
const TAB_INDICATOR_POINTER_METHODS = new Set([
  "Input.dispatchMouseEvent",
  "Input.dispatchDragEvent",
  "Input.dispatchTouchEvent"
]);
const tabIndicatorKeyboardMethods = new Set([
  "Input.dispatchKeyEvent",
  "Input.insertText",
  "DOM.setFileInputFiles" // Chromium dispatches trusted input/change for this DOM command too
]);

let tabIndicatorHeartbeat = null;

// --- Page script ----------------------------------------------------------------------------------------------------
// Runs in the "usemac" isolated world of the top document through Runtime.callFunctionOn. It must stay
// self-contained: it is sent as source text.
function usemacTabIndicatorPage(cmd) {
  const KEY = "__usemacTabIndicator";
  const VERSION = 10;
  let ctl = globalThis[KEY];
  if (!ctl || ctl.version !== VERSION) {
    if (ctl && typeof ctl.destroy === "function") {
      try {
        ctl.destroy();
      } catch (_) {}
    }
    ctl = createController();
    globalThis[KEY] = ctl;
  }
  return ctl.apply(cmd || {});

  function createController() {
    const doc = document;
    const SVG_NS = "http://www.w3.org/2000/svg";
    // Vector marks from https://openai.com/brand/ and https://claude.ai/favicon.svg.
    // Crop the OpenAI asset's export padding so both marks have the same optical size at 16px.
    const agentIcons = {
      openai: {"viewBox": "166 166 384 384", "path": "M508.749 317.399C516.777 287.314 508.991 253.884 485.389 230.282C461.788 206.681 428.36 198.895 398.273 206.923C376.231 184.928 343.39 174.956 311.148 183.596C278.906 192.234 255.45 217.292 247.36 247.361C217.291 255.451 192.233 278.91 183.595 311.149C174.957 343.391 184.927 376.232 206.924 398.274C198.896 428.359 206.683 461.789 230.284 485.391C253.885 508.992 287.313 516.779 317.401 508.75C339.442 530.745 372.286 540.717 404.525 532.079C436.767 523.441 460.223 498.384 468.313 468.315C498.383 460.224 523.44 436.766 532.078 404.526C540.716 372.285 530.747 339.443 508.749 317.402V317.399ZM470.899 244.776C486.892 260.77 493.488 282.601 490.687 303.412L415.577 260.046C412.411 258.218 408.509 258.218 405.345 260.046L317.401 310.82V277.526C317.401 275.191 318.652 273.005 320.676 271.837L387.644 233.174C414.178 218.353 448.346 222.223 470.901 244.776H470.899ZM357.837 311.144L398.275 334.491V381.185L357.837 404.532L317.398 381.185V334.491L357.837 311.144ZM264.776 269.693C265.207 239.305 285.644 211.649 316.453 203.393C338.3 197.54 360.505 202.744 377.127 215.573L302.014 258.937C298.848 260.764 296.898 264.144 296.898 267.798V369.346L268.065 352.699C266.043 351.531 264.776 349.353 264.776 347.017V269.691V269.693ZM203.391 316.454C209.244 294.608 224.854 277.978 244.276 269.999V356.73C244.276 360.384 246.226 363.763 249.392 365.591L337.337 416.365L308.503 433.013C306.481 434.181 303.961 434.188 301.939 433.02L234.971 394.357C208.868 378.789 195.138 347.261 203.391 316.454ZM244.775 470.9C228.781 454.906 222.186 433.075 224.986 412.264L300.096 455.63C303.263 457.457 307.164 457.457 310.328 455.63L398.273 404.856V438.149C398.273 440.485 397.022 442.671 394.997 443.839L328.029 482.502C301.495 497.322 267.327 493.452 244.772 470.9H244.775ZM450.897 445.982C450.466 476.371 430.029 504.027 399.22 512.283C377.373 518.136 355.168 512.932 338.547 500.102L413.659 456.738C416.826 454.911 418.775 451.532 418.775 447.877V346.329L447.609 362.977C449.631 364.145 450.897 366.323 450.897 368.659V445.985V445.982ZM512.282 399.221C506.429 421.068 490.819 437.697 471.397 445.676V358.946C471.397 355.292 469.448 351.912 466.281 350.085L378.336 299.311L407.17 282.663C409.192 281.495 411.712 281.487 413.734 282.655L480.702 321.318C506.805 336.887 520.536 368.415 512.282 399.221Z"},
      claude: {"viewBox": "0 0 248 248", "path": "M52.4285 162.873L98.7844 136.879L99.5485 134.602L98.7844 133.334H96.4921L88.7237 132.862L62.2346 132.153L39.3113 131.207L17.0249 130.026L11.4214 128.844L6.2 121.873L6.7094 118.447L11.4214 115.257L18.171 115.847L33.0711 116.911L55.485 118.447L71.6586 119.392L95.728 121.873H99.5485L100.058 120.337L98.7844 119.392L97.7656 118.447L74.5877 102.732L49.4995 86.1905L36.3823 76.62L29.3779 71.7757L25.8121 67.2858L24.2839 57.3608L30.6515 50.2716L39.3113 50.8623L41.4763 51.4531L50.2636 58.1879L68.9842 72.7209L93.4357 90.6804L97.0015 93.6343L98.4374 92.6652L98.6571 91.9801L97.0015 89.2625L83.757 65.2772L69.621 40.8192L63.2534 30.6579L61.5978 24.632C60.9565 22.1032 60.579 20.0111 60.579 17.4246L67.8381 7.49965L71.9133 6.19995L81.7193 7.49965L85.7946 11.0443L91.9074 24.9865L101.714 46.8451L116.996 76.62L121.453 85.4816L123.873 93.6343L124.764 96.1155H126.292V94.6976L127.566 77.9197L129.858 57.3608L132.15 30.8942L132.915 23.4505L136.608 14.4708L143.994 9.62643L149.725 12.344L154.437 19.0788L153.8 23.4505L150.998 41.6463L145.522 70.1215L141.957 89.2625H143.994L146.414 86.7813L156.093 74.0206L172.266 53.698L179.398 45.6635L187.803 36.802L193.152 32.5484H203.34L210.726 43.6549L207.415 55.1159L196.972 68.3492L188.312 79.5739L175.896 96.2095L168.191 109.585L168.882 110.689L170.738 110.53L198.755 104.504L213.91 101.787L231.994 98.7149L240.144 102.496L241.036 106.395L237.852 114.311L218.495 119.037L195.826 123.645L162.07 131.592L161.696 131.893L162.137 132.547L177.36 133.925L183.855 134.279H199.774L229.447 136.524L237.215 141.605L241.8 147.867L241.036 152.711L229.065 158.737L213.019 154.956L175.45 145.977L162.587 142.787H160.805V143.85L171.502 154.366L191.242 172.089L215.82 195.011L217.094 200.682L213.91 205.172L210.599 204.699L188.949 188.394L180.544 181.069L161.696 165.118H160.422V166.772L164.752 173.152L187.803 207.771L188.949 218.405L187.294 221.832L181.308 223.959L174.813 222.777L161.187 203.754L147.305 182.486L136.098 163.345L134.745 164.2L128.075 235.42L125.019 239.082L117.887 241.8L111.902 237.31L108.718 229.984L111.902 215.452L115.722 196.547L118.779 181.541L121.58 162.873L123.291 156.636L123.14 156.219L121.773 156.449L107.699 175.752L86.304 204.699L69.3663 222.777L65.291 224.431L58.2867 220.768L58.9235 214.27L62.8713 208.48L86.304 178.705L100.44 160.155L109.551 149.507L109.462 147.967L108.959 147.924L46.6977 188.512L35.6182 189.93L30.7788 185.44L31.4156 178.115L33.7079 175.752L52.4285 162.873Z"},
      generic: {"viewBox": "0 0 16 16", "path": "M3 3.5h10a1 1 0 0 1 1 1v7a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1v-7a1 1 0 0 1 1-1Zm2 3 1.5 1.5L5 9.5M8.5 9.5H11"}
    };
    const HOST_CSS =
      "all: initial !important; position: fixed !important; inset: 0 !important; width: auto !important;" +
      " height: auto !important; margin: 0 !important; padding: 0 !important; border: 0 !important;" +
      " background: transparent !important; overflow: visible !important; z-index: 2147483647 !important;" +
      " pointer-events: none !important; contain: layout style !important; color-scheme: light dark !important;";
    const CSS = `
      .frame { position: fixed; inset: 0; pointer-events: none; visibility: visible;
        animation-duration: var(--lease, 12000ms); animation-timing-function: linear; animation-fill-mode: forwards; }
      .frame[data-lease="a"] { animation-name: usemac-lease-a; }
      .frame[data-lease="b"] { animation-name: usemac-lease-b; }
      @keyframes usemac-lease-a { 0%, 99% { visibility: visible; } 100% { visibility: hidden; } }
      @keyframes usemac-lease-b { 0%, 99% { visibility: visible; } 100% { visibility: hidden; } }
      .edge { display: none; position: absolute; }
      .edge.top { top: 0; left: 0; right: 0; height: 3px; }
      .edge.bottom { bottom: 0; left: 0; right: 0; height: 3px; }
      .edge.left { top: 0; bottom: 0; left: 0; width: 3px; }
      .edge.right { top: 0; bottom: 0; right: 0; width: 3px; }
      .pill { position: absolute; top: 10px; left: 50%; transform: translateX(-50%); box-sizing: border-box;
        display: flex; align-items: center; gap: 8px; height: 30px; max-width: calc(100vw - 32px);
        padding: 0 4px 0 12px; border-radius: 15px; background: #202124; color: #fff;
        font: 500 12.5px/1 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
        letter-spacing: 0; white-space: nowrap; box-shadow: 0 2px 10px rgba(0, 0, 0, 0.22);
        pointer-events: auto; user-select: none; -webkit-user-select: none; cursor: default; }
      .dot { flex: none; width: 7px; height: 7px; border-radius: 50%; background: #fff; }
      .text { overflow: hidden; text-overflow: ellipsis; }
      .stop, .resume, .human-step { all: unset; flex: none; box-sizing: border-box; height: 22px; padding: 0 10px; border-radius: 11px;
        background: #fff; color: #174ea6; cursor: pointer;
        font: 600 12px/22px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
      .stop:hover { background: #e8f0fe; }
      .stop[hidden], .resume[hidden], .human-step[hidden] { display: none; }
      .frame.human_handoff .edge { display: block; background: #111; box-shadow: 0 0 10px 2px rgba(0, 0, 0, 0.12); }
      .frame.human_handoff .edge.top, .frame.human_handoff .edge.bottom { height: 2px; }
      .frame.human_handoff .edge.left, .frame.human_handoff .edge.right { width: 2px; }
      .frame.human_handoff .pill { top: 14px; height: 38px; gap: 10px; padding: 0 5px 0 14px; border-radius: 19px;
        background: #fff; color: #111; border: 0.5px solid rgba(0, 0, 0, 0.14);
        box-shadow: 0 10px 28px rgba(0, 0, 0, 0.14), 0 2px 6px rgba(0, 0, 0, 0.06); font-size: 13px; }
      .frame.human_handoff .dot { width: 8px; height: 8px; background: #d97706;
        box-shadow: 0 0 0 3px rgba(217, 119, 6, 0.18); }
      .frame.human_handoff .text { color: #555; }
      .lead { flex: none; color: #111; font-weight: 600; }
      .lead[hidden] { display: none; }
      .frame.human_handoff .stop, .done { height: 28px; padding: 0 14px; border-radius: 14px;
        font: 500 12.5px/28px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
      .frame.human_handoff .stop { background: transparent; color: #555; }
      .frame.human_handoff .stop:hover { background: #f2f2f2; color: #111; }
      .done { all: unset; flex: none; box-sizing: border-box; height: 28px; padding: 0 14px; border-radius: 14px;
        background: #111; color: #fff; cursor: pointer;
        font: 500 12.5px/28px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
      .done:hover { background: #333; }
      .done[hidden] { display: none; }
      .frame.recording .pill {
        width: max-content; max-width: calc(100vw - 24px); height: auto; min-height: 30px;
        flex-wrap: wrap; padding: 4px 8px; white-space: normal; line-height: 1.2; }
      .frame.recording .edge, .frame.recording .pill { background: #a21caf; }
      .frame.recording .edge { display: block; }
      .human-step { color: #86198f; }
      .resume { color: #92400e; }
      .resume:hover { background: #fef3c7; }
      .frame.stopped .edge { background: #80868b; box-shadow: none; }
      .frame.stopped .pill { background: #3c4043; padding-right: 12px; }
      .frame.stopped .dot { background: #f28b82; }
      .frame.inert .pill { pointer-events: none; }
      .frame[data-brand] {
        --pill-text: light-dark(#23252b, #ededef);
        --pill-secondary: light-dark(#535762, #b7b9c1);
        --pill-divider: light-dark(#dddfe4, #44464d);
        --pill-hover: light-dark(rgb(0 0 0 / 7%), rgb(255 255 255 / 10%));
        --brand-color: light-dark(#000, #fff);
      }
      .frame[data-brand="claude"] { --brand-color: #d97757; }
      .frame[data-brand="generic"] { --brand-color: var(--pill-secondary); }
      .frame[data-brand] .pill {
        gap: 6px; height: 32px; padding: 3px 5px 3px 9px; border-radius: 16px;
        background: light-dark(rgb(255 255 255 / 92%), rgb(32 33 36 / 92%));
        color: var(--pill-text); border: 1px solid var(--pill-divider);
        backdrop-filter: blur(8px); box-shadow: 0 3px 8px rgb(0 0 0 / 13%);
      }
      .agent-icon { display: block; flex: none; width: 16px; height: 16px; color: var(--brand-color); }
      .agent-icon svg { display: block; width: 100%; height: 100%; }
      .agent-divider { flex: none; width: 1px; height: 13px; margin-inline: 2px 0; background: var(--pill-divider); }
      .agent-icon[hidden], .agent-divider[hidden], .frame[data-brand] .dot { display: none; }
      .frame[data-brand] .text { font-weight: 600; }
      .frame[data-brand] .stop, .frame[data-brand] .resume {
        display: inline-flex; align-items: center; justify-content: center; gap: 4px;
        font-weight: 500; height: 23px; padding: 0 6px;
      }
      .frame[data-brand] .stop { background: transparent; color: var(--pill-secondary); }
      .frame[data-brand] .stop:hover, .frame[data-brand] .stop:active {
        background: var(--pill-hover); color: var(--pill-text);
      }
      .frame[data-brand] .stop::before {
        content: ""; width: 7px; height: 7px; border: 1px solid currentColor; border-radius: 1px;
      }
      .frame[data-brand] .resume {
        padding-inline: 9px; color: light-dark(#6c420e, #ffe0a7);
        background: light-dark(#fff0d3, #59421e);
      }
      .frame[data-brand] .resume:hover { background: light-dark(#f9e5b6, #6a5028); }
      .frame[data-brand] .stop[hidden], .frame[data-brand] .resume[hidden] { display: none; }
      @media (prefers-reduced-transparency: reduce) {
        .frame[data-brand] .pill { background: light-dark(#fff, #202124); backdrop-filter: none; }
      }
      @media (pointer: coarse) {
        .frame[data-brand] .pill { height: 44px; border-radius: 22px; }
        .frame[data-brand] .stop, .frame[data-brand] .resume { height: 36px; padding-inline: 9px; }
      }
    `;

    let host = null;
    let frameEl = null;
    let pillEl = null;
    let textEl = null;
    let iconEl = null;
    let dividerEl = null;
    let renderedBrand = null;
    let stopEl = null;
    let resumeEl = null;
    let humanStepEl = null;
    let doneEl = null;
    let leadEl = null;
    let observer = null;
    let leaseTimer = null;
    let leaseFlip = false;
    let wanted = false;
    let shown = false;
    let captureHidden = false;
    let captureTimer = null;
    let inert = false;
    let mode = "active";
    let step = "";
    let agentName = "";
    let inPortuguese = false;
    let token = "";
    let binding = "";
    const userInputEvents = ["pointerdown", "mousedown", "keydown", "input"];
    const inputDocuments = new Set();
    const readds = [];

    function build() {
      host = doc.createElement("usemac-tab-indicator");
      host.setAttribute("aria-hidden", "true");
      if (typeof host.showPopover === "function") host.setAttribute("popover", "manual");
      const shadow = host.attachShadow({ mode: "closed" });
      const style = doc.createElement("style");
      style.textContent = CSS;
      frameEl = doc.createElement("div");
      if (captureHidden) frameEl.style.setProperty("opacity", "0");
      for (const side of ["top", "right", "bottom", "left"]) {
        const edge = doc.createElement("div");
        edge.className = "edge " + side;
        frameEl.appendChild(edge);
      }
      pillEl = doc.createElement("div");
      pillEl.className = "pill";
      const dot = doc.createElement("span");
      dot.className = "dot";
      iconEl = doc.createElement("span");
      iconEl.className = "agent-icon";
      iconEl.setAttribute("aria-hidden", "true");
      dividerEl = doc.createElement("span");
      dividerEl.className = "agent-divider";
      dividerEl.setAttribute("aria-hidden", "true");
      leadEl = doc.createElement("span");
      leadEl.className = "lead";
      leadEl.textContent = "Your turn";
      textEl = doc.createElement("span");
      textEl.className = "text";
      stopEl = doc.createElement("button");
      stopEl.className = "stop";
      stopEl.setAttribute("type", "button");
      stopEl.setAttribute("tabindex", "-1");
      stopEl.textContent = "Stop";
      resumeEl = doc.createElement("button");
      resumeEl.className = "resume";
      resumeEl.setAttribute("type", "button");
      resumeEl.setAttribute("tabindex", "-1");
      resumeEl.textContent = "Resume";
      humanStepEl = doc.createElement("button");
      humanStepEl.className = "human-step";
      humanStepEl.setAttribute("type", "button");
      humanStepEl.setAttribute("tabindex", "-1");
      humanStepEl.textContent = "Add Human Step";
      doneEl = doc.createElement("button");
      doneEl.className = "done";
      doneEl.setAttribute("type", "button");
      doneEl.setAttribute("tabindex", "-1");
      doneEl.textContent = "Done";
      pillEl.appendChild(dot);
      pillEl.appendChild(iconEl);
      pillEl.appendChild(leadEl);
      pillEl.appendChild(textEl);
      pillEl.appendChild(dividerEl);
      pillEl.appendChild(resumeEl);
      pillEl.appendChild(humanStepEl);
      pillEl.appendChild(stopEl);
      pillEl.appendChild(doneEl);
      frameEl.appendChild(pillEl);
      shadow.appendChild(style);
      shadow.appendChild(frameEl);
      for (const type of ["pointerdown", "pointerup", "mousedown", "mouseup", "click", "dblclick", "auxclick", "contextmenu"]) {
        pillEl.addEventListener(type, onPillEvent);
      }
    }

    // Clicks on the pill never reach the page, and pressing it does not move the page's focus.
    function onPillEvent(event) {
      event.stopPropagation();
      if (event.type === "mousedown" || event.type === "contextmenu") event.preventDefault();
      if (event.type !== "click") return;
      event.preventDefault();
      // A real pointer click only: not a script (isTrusted), not a keyboard or accessibility press (detail 0).
      if (!event.isTrusted || !(event.detail >= 1)) return;
      if (inert || !shown) return;
      if (mode === "human_handoff") {
        // Done resumes the agent; Cancel ends only this handoff (not the emergency stop).
        if (event.target === doneEl) reportAction("handoff_done");
        else if (event.target === stopEl) reportAction("handoff_cancel");
      } else if (event.target === stopEl && mode !== "stopped") {
        reportAction("stop");
      } else if (event.target === resumeEl && mode === "user_paused") {
        reportAction("resume");
      } else if (event.target === humanStepEl && mode === "recording") {
        reportAction("add_human_step");
      }
    }

    function onUserInput(event) {
      if (!event.isTrusted || !shown || (mode !== "active" && mode !== "idle") || doc.visibilityState === "hidden") return;
      if (event.target === host || pillEl.contains(event.target) || event.composedPath?.().includes(host)) return;
      reportAction("user_input", event.type);
    }

    function onFrameLoad(event) {
      if (event.target?.localName === "iframe") syncInputDocuments();
    }

    function syncInputDocuments() {
      const current = new Set([doc]);
      for (const inputDoc of current) {
        for (const iframe of inputDoc.querySelectorAll("iframe")) {
          try {
            const child = iframe.contentDocument;
            if (child) current.add(child);
          } catch (_) {}
        }
        if (inputDocuments.has(inputDoc)) continue;
        for (const type of userInputEvents) inputDoc.addEventListener(type, onUserInput, true);
        inputDoc.addEventListener("load", onFrameLoad, true);
        inputDocuments.add(inputDoc);
      }
      for (const inputDoc of inputDocuments) {
        if (!current.has(inputDoc)) unwatchInputDocument(inputDoc);
      }
    }

    function unwatchInputDocument(inputDoc) {
      for (const type of userInputEvents) inputDoc.removeEventListener(type, onUserInput, true);
      inputDoc.removeEventListener("load", onFrameLoad, true);
      inputDocuments.delete(inputDoc);
    }

    function reportAction(action, eventType) {
      const report = globalThis[binding];
      if (typeof report === "function") {
        try {
          report(JSON.stringify({ token, action, eventType }));
        } catch (_) {}
      }
    }

    function mount() {
      if (!host) build();
      const parent = doc.documentElement;
      if (parent && !host.isConnected) {
        // Hosts left by an older world (another controller) would stack up: keep only this one.
        for (const stale of Array.from(doc.querySelectorAll("usemac-tab-indicator"))) {
          if (stale !== host) stale.remove();
        }
        parent.appendChild(host);
      }
      watch();
      syncInputDocuments();
    }

    // Put the host back when the page removes it (or replaces <html>), but do not fight a page that keeps doing it.
    function watch() {
      if (observer || typeof MutationObserver !== "function") return;
      observer = new MutationObserver(() => {
        if (!wanted || !host || host.isConnected) return;
        const now = Date.now();
        while (readds.length && now - readds[0] > 10000) readds.shift();
        if (readds.length >= 20) {
          unmount();
          return;
        }
        readds.push(now);
        mount();
        paint();
        if (doc.documentElement && observer) {
          observer.observe(doc.documentElement, { childList: true });
        }
      });
      observer.observe(doc, { childList: true });
      if (doc.documentElement) observer.observe(doc.documentElement, { childList: true });
    }

    function updateAgentIcon(brand) {
      if (renderedBrand === brand) return;
      renderedBrand = brand;
      iconEl.textContent = "";
      if (!brand) {
        frameEl.removeAttribute("data-brand");
        return;
      }
      frameEl.setAttribute("data-brand", brand);
      const mark = agentIcons[brand];
      const svg = doc.createElementNS(SVG_NS, "svg");
      svg.setAttribute("viewBox", mark.viewBox);
      svg.setAttribute("focusable", "false");
      const path = doc.createElementNS(SVG_NS, "path");
      path.setAttribute("d", mark.path);
      path.setAttribute("fill", brand === "generic" ? "none" : "currentColor");
      if (brand === "generic") {
        path.setAttribute("stroke", "currentColor");
        path.setAttribute("stroke-width", "1.3");
        path.setAttribute("stroke-linecap", "round");
        path.setAttribute("stroke-linejoin", "round");
      }
      svg.appendChild(path);
      iconEl.appendChild(svg);
    }

    // Writes only what changed: the host's style attribute is visible to the page's mutation observers.
    function paint() {
      if (!host) return;
      const hostCss = HOST_CSS + (shown ? " display: block !important;" : " display: none !important;");
      if (host.getAttribute("style") !== hostCss) host.setAttribute("style", hostCss);
      if (shown && host.isConnected && typeof host.showPopover === "function") {
        try {
          if (!host.matches(":popover-open")) host.showPopover();
        } catch (_) {}
      }
      const frameClass = "frame " + mode + (inert ? " inert" : "");
      if (frameEl.className !== frameClass) frameEl.className = frameClass;
      const showsAgent = ["active", "idle", "user_paused"].includes(mode);
      const brand = !showsAgent ? null
        : /\b(?:claude|anthropic)\b/i.test(agentName) ? "claude"
        : /\b(?:codex|openai|chatgpt|gpt)\b/i.test(agentName) ? "openai" : "generic";
      updateAgentIcon(brand);
      iconEl.toggleAttribute("hidden", !showsAgent);
      dividerEl.toggleAttribute("hidden", !showsAgent);
      let text = agentName || "UseMac";
      if (mode === "stopped") text = inPortuguese ? "Parado" : "Stopped";
      if (mode === "recording") text = inPortuguese ? "Gravando skill" : "Recording skill";
      if (mode === "human_handoff") text = step ? "· " + step : "";
      if (textEl.textContent !== text) textEl.textContent = text;
      leadEl.toggleAttribute("hidden", mode !== "human_handoff");
      const leadLabel = inPortuguese ? "Sua vez" : "Your turn";
      const stopLabel = mode === "human_handoff" ? (inPortuguese ? "Cancelar" : "Cancel") : (inPortuguese ? "Parar" : "Stop");
      const resumeLabel = inPortuguese ? "Retomar" : "Resume";
      const doneLabel = inPortuguese ? "Concluir" : "Done";
      const humanStepLabel = inPortuguese ? "Adicionar etapa manual" : "Add Human Step";
      if (leadEl.textContent !== leadLabel) leadEl.textContent = leadLabel;
      if (stopEl.textContent !== stopLabel) stopEl.textContent = stopLabel;
      if (resumeEl.textContent !== resumeLabel) resumeEl.textContent = resumeLabel;
      if (doneEl.textContent !== doneLabel) doneEl.textContent = doneLabel;
      if (humanStepEl.textContent !== humanStepLabel) humanStepEl.textContent = humanStepLabel;
      doneEl.toggleAttribute("hidden", mode !== "human_handoff");
      stopEl.toggleAttribute("hidden", mode === "stopped");
      resumeEl.toggleAttribute("hidden", mode !== "user_paused");
      humanStepEl.toggleAttribute("hidden", mode !== "recording");
    }

    // Restarting the CSS lease animation means switching between two identical keyframes (no reflow needed).
    function lease(ms) {
      const leaseMs = Math.max(1000, Number(ms) || 12000);
      if (leaseTimer) clearTimeout(leaseTimer);
      leaseTimer = setTimeout(unmount, leaseMs + 250);
      leaseFlip = !leaseFlip;
      frameEl.style.setProperty("--lease", leaseMs + "ms");
      frameEl.setAttribute("data-lease", leaseFlip ? "a" : "b");
    }

    function unmount() {
      wanted = false;
      shown = false;
      if (leaseTimer) clearTimeout(leaseTimer);
      leaseTimer = null;
      if (observer) observer.disconnect();
      observer = null;
      for (const inputDoc of inputDocuments) unwatchInputDocument(inputDoc);
      if (host) host.remove();
    }

    // Single frame (capped at 35 ms), so the capture that follows paints without the indicator. A hidden page paints nothing anyway.
    function settle() {
      if (doc.visibilityState !== "visible" || typeof requestAnimationFrame !== "function") return Promise.resolve();
      return new Promise((resolve) => {
        let done = false;
        let timer = null;
        const finish = () => {
          if (!done) {
            done = true;
            clearTimeout(timer);
            resolve();
          }
        };
        requestAnimationFrame(finish);
        timer = setTimeout(finish, 35);
      });
    }

    function report() {
      const mounted = Boolean(host && host.isConnected);
      const visible = mounted && shown;
      let pill = null;
      if (visible) {
        const r = pillEl.getBoundingClientRect();
        pill = { x: r.left, y: r.top, width: r.width, height: r.height };
      }
      return { mounted, shown: visible, captureHidden, pill };
    }

    function setCaptureHidden(hidden, preview = false) {
      clearTimeout(captureTimer);
      captureHidden = hidden;
      // Keep the hit targets and popover mounted while only its pixels are suppressed.
      if (frameEl) frameEl.style.setProperty("opacity", hidden ? "0" : "1");
      if (hidden && preview) captureTimer = setTimeout(() => setCaptureHidden(false), 500);
    }

    function apply(command) {
      switch (command.op) {
        case "render":
          token = String(command.token || "");
          binding = String(command.binding || "");
          mode = ["idle", "stopped", "user_paused", "human_handoff", "recording"].includes(command.mode) ? command.mode : "active";
          step = String(command.step || "").slice(0, 80);
          agentName = String(command.agentName || "").trim().slice(0, 80);
          inPortuguese = /^pt(?:-|$)/i.test(command.locale || "");
          shown = Boolean(command.show);
          if (command.inert !== undefined) inert = Boolean(command.inert);
          wanted = true;
          mount();
          paint();
          if (shown) lease(command.lease);
          else if (leaseTimer) {
            clearTimeout(leaseTimer);
            leaseTimer = null;
          }
          break;
        case "capture": {
          const wasCaptureHidden = captureHidden;
          setCaptureHidden(Boolean(command.hidden), command.preview);
          if (captureHidden) return settle().then(report);
          return { ...report(), wasCaptureHidden };
        }
        case "inert":
          inert = Boolean(command.inert);
          if (host) paint();
          break;
        case "remove":
          unmount();
          break;
        default:
          break;
      }
      return report();
    }

    return { version: VERSION, apply, destroy: unmount };
  }
}

const TAB_INDICATOR_PAGE_SOURCE = usemacTabIndicatorPage.toString();
// Tiny dispatcher used once TAB_INDICATOR_PAGE_SOURCE has bootstrapped __usemacTabIndicator in a contextId.
const TAB_INDICATOR_FAST_CALL_SOURCE =
  "function(cmd){const c=globalThis.__usemacTabIndicator;return c&&c.version===10?c.apply(cmd||{}):{__usemacUnbootstrapped:true};}";

// --- Extension side -------------------------------------------------------------------------------------------------

function tabIndicatorState(session) {
  if (!session.tabIndicator) {
    const bytes = new Uint8Array(16);
    crypto.getRandomValues(bytes);
    session.tabIndicator = {
      controlled: false, // an agent command used this tab since its control last ended
      stopped: false, // the kill switch or Pause stopped the agent: "Stopped" for a few seconds
      userPaused: false,
      humanHandoff: false,
      recording: false,
      userPausedWaiters: [],
      agentPointerDepth: 0,
      suppressPointerUntil: 0,
      agentKeyboardDepth: 0,
      suppressKeyboardUntil: 0,
      stoppedTimer: null,
      inert: false,
      inertTimer: null,
      mainFrameId: null,
      contextId: null, // the "usemac" isolated world of the current top document
      bootstrappedContextId: null, // contextId where TAB_INDICATOR_PAGE_SOURCE was already evaluated
      bindingAdded: false,
      mounted: false,
      everMounted: false,
      shown: false,
      lastHiddenAt: 0,
      renderInFlight: false,
      renderingVisible: false,
      renderRetryTimer: null,
      pill: null,
      token: Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join(""),
      renderQueued: false,
      renderChain: Promise.resolve(),
      captureChain: Promise.resolve()
    };
  }
  return session.tabIndicator;
}

function beginTabIndicatorAgentInput(tabId, kind = "all") {
  const ind = state.tabSessions.get(tabId)?.tabIndicator;
  if (!ind) return null;
  if (kind !== "keyboard") ind.agentPointerDepth += 1;
  if (kind !== "pointer") ind.agentKeyboardDepth += 1;
  return ind;
}

function endTabIndicatorAgentInput(tabId, kind = "all", ind = state.tabSessions.get(tabId)?.tabIndicator) {
  if (!ind || state.tabSessions.get(tabId)?.tabIndicator !== ind) return;
  const until = Date.now() + TAB_INDICATOR_TIMING.agentInputGraceMs;
  if (kind !== "keyboard") {
    ind.agentPointerDepth -= 1;
    ind.suppressPointerUntil = until;
  }
  if (kind !== "pointer") {
    ind.agentKeyboardDepth -= 1;
    ind.suppressKeyboardUntil = until;
  }
}

function clearTabIndicatorUserPause(ind, cancelled = false) {
  ind.userPaused = false;
  for (const finish of ind.userPausedWaiters.splice(0)) finish(cancelled);
}

function clearAllTabIndicatorUserPauses(cancelled = false) {
  for (const [tabId, { tabIndicator: ind }] of state.tabSessions) {
    if (!ind || (!ind.userPaused && ind.userPausedWaiters.length === 0)) continue;
    clearTabIndicatorUserPause(ind, cancelled);
    scheduleTabIndicatorRender(tabId);
  }
}

function cancelTabIndicatorUserPause(tabId, ind) {
  if (!ind?.userPaused) return;
  // The running step may not have reached the pause gate yet. Cancel its token as well as any current waiters.
  state.tabCancelGeneration.set(tabId, getTabCancelGen(tabId) + 1);
  clearTabIndicatorUserPause(ind, true);
}

function resumeTabIndicatorUserPause(tabId) {
  const ind = state.tabSessions.get(tabId)?.tabIndicator;
  if (!ind?.userPaused) return;
  clearTabIndicatorUserPause(ind);
  scheduleTabIndicatorRender(tabId);
}

async function waitIfTabUserPaused(tabId, cancelToken) {
  const ind = state.tabSessions.get(tabId)?.tabIndicator;
  while (ind?.userPaused && !isCancelled(tabId, cancelToken)) {
    let finish;
    let cancelTimer;
    try {
      const stopped = await new Promise((resolve) => {
        finish = resolve;
        ind.userPausedWaiters.push(finish);
        setTabActivityBlocked(tabId, true);
        if (cancelToken) {
          cancelTimer = setInterval(() => {
            if (isCancelled(tabId, cancelToken)) finish(true);
          }, CANCEL_POLL_SLICE_MS);
        }
      });
      if (stopped) throw CANCELLED_ERROR;
    } finally {
      clearInterval(cancelTimer);
      const index = ind.userPausedWaiters.indexOf(finish);
      if (index !== -1) ind.userPausedWaiters.splice(index, 1);
      if (ind.userPausedWaiters.length === 0) setTabActivityBlocked(tabId, false);
    }
  }
  if (state.tabSessions.get(tabId)?.privateHandoff || isCancelled(tabId, cancelToken)) throw CANCELLED_ERROR;
}

function clearTabIndicatorTimers(ind) {
  for (const key of ["stoppedTimer", "inertTimer", "renderRetryTimer"]) {
    if (ind[key]) clearTimeout(ind[key]);
    ind[key] = null;
  }
}

// Called for every agent command on a tab (resetIdleTimer): the tab is controlled until the task ends. A "Stopped"
// pill keeps its few seconds even if a batch that was already running goes on under Pause.
function markTabControlled(tabId) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached) return;
  const ind = tabIndicatorState(session);
  if (ind.controlled || ind.stopped) return;
  ind.controlled = true;
  if (session.streaming) applyCapturePump(tabId, session);
  scheduleTabIndicatorRender(tabId);
}

// Daemon -> extension `tab_control` (docs/BRIDGE-PROTOCOL.md): "stopped" when the kill switch or Pause stops the
// agent, "ended" when a task completes (keepTabIds: tabs other running tasks still own).
function handleTabControlMessage(msg) {
  if ((msg?.state === "human_handoff" || msg?.state === "handoff_ended") && Number.isInteger(msg.tabId)) {
    const tabId = msg.tabId;
    const session = msg.state === "human_handoff" ? getOrCreateTabSession(tabId) : state.tabSessions.get(tabId);
    if (!session) return;
    const ind = tabIndicatorState(session);
    const entering = msg.state === "human_handoff";
    if (entering && !session.privateHandoff) {
      state.tabCancelGeneration.set(tabId, getTabCancelGen(tabId) + 1);
      session.networkPending.clear();
    }
    session.privateHandoff = entering;
    session.handoffEpoch += 1;
    ind.humanHandoff = entering;
    ind.handoffTitle = entering && typeof msg.title === "string" ? msg.title.slice(0, 80) : null;
    ind.controlled = true;
    ind.stopped = false;
    clearTabIndicatorTimers(ind);
    ind.inert = false;
    clearTabIndicatorUserPause(ind, entering);
    if (entering) {
      clearIdleTimer(session);
      clearCapturedConsole(session);
      revokeRecorder(tabId, "human_handoff");
    } else {
      session.handoffEndedAt = Date.now();
      resetIdleTimer(tabId);
    }
    scheduleTabIndicatorRender(tabId);
    return;
  }
  if (msg?.state === "stopped") {
    for (const [tabId, session] of state.tabSessions) {
      const ind = session.tabIndicator;
      if (!ind?.controlled) continue;
      ind.stopped = true;
      cancelTabIndicatorUserPause(tabId, ind);
      if (ind.stoppedTimer) clearTimeout(ind.stoppedTimer);
      ind.stoppedTimer = setTimeout(() => {
        ind.stoppedTimer = null;
        if (!ind.stopped) return;
        ind.stopped = false;
        ind.controlled = false;
        scheduleTabIndicatorRender(tabId);
      }, TAB_INDICATOR_TIMING.stoppedLingerMs);
      scheduleTabIndicatorRender(tabId);
    }
    return;
  }
  if (msg?.state === "ended") {
    // Targeted idle end for a single tab: remove the pill and pause background polling without disturbing other tabs,
    // an active command, a recording, a human handoff, or CDP emulation.
    if (Number.isInteger(msg.tabId) && msg.reason === "idle") {
      const tabId = msg.tabId;
      const session = state.tabSessions.get(tabId);
      if (!session || session.activity || session.privateHandoff || state.recorder?.tabId === tabId) return;
      const ind = session.tabIndicator;
      stopCapturePump(session);
      if (!ind || (!ind.controlled && !ind.stopped)) return;
      ind.controlled = false;
      ind.stopped = false;
      cancelTabIndicatorUserPause(tabId, ind);
      clearTabIndicatorTimers(ind);
      scheduleTabIndicatorRender(tabId);
      return;
    }
    const keep = new Set((Array.isArray(msg.keepTabIds) ? msg.keepTabIds : []).map(Number));
    clearEndedTabEmulations(keep).catch(() => {});
    for (const [tabId, session] of state.tabSessions) {
      if (keep.has(tabId)) continue;
      const ind = session.tabIndicator;
      revokeRecorder(tabId, "ended");
      if (session.privateHandoff) {
        session.privateHandoff = false;
        session.handoffEndedAt = Date.now();
        session.handoffEpoch += 1;
        resetIdleTimer(tabId);
      }
      if (ind) ind.humanHandoff = false;
      if (!session.activity && !session.privateHandoff && state.recorder?.tabId !== tabId) {
        stopCapturePump(session);
      }
      if (!ind || (!ind.controlled && !ind.stopped)) continue;
      ind.controlled = false;
      ind.stopped = false;
      cancelTabIndicatorUserPause(tabId, ind);
      clearTabIndicatorTimers(ind);
      scheduleTabIndicatorRender(tabId);
    }
  }
}

// Renders run one at a time per tab, and events that arrive meanwhile collapse into one more render.
function scheduleTabIndicatorRender(tabId) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached) return;
  const ind = tabIndicatorState(session);
  if (ind.renderQueued) return;
  ind.renderQueued = true;
  ind.renderChain = ind.renderChain
    .then(async () => {
      ind.renderQueued = false;
      // While a render runs the page may already paint (or still show) the pill before its report comes back:
      // captures wait for it and frames count as possibly showing the indicator.
      ind.renderInFlight = true;
      try {
        await renderTabIndicatorNow(tabId, session);
      } finally {
        ind.renderInFlight = false;
      }
    })
    .catch(() => {});
}

function refreshTabIndicators() {
  for (const [tabId, session] of state.tabSessions) {
    const ind = session.tabIndicator;
    if (session.attached && ind && (ind.controlled || ind.stopped || ind.recording || ind.mounted)) {
      scheduleTabIndicatorRender(tabId);
    }
  }
}

async function renderTabIndicatorNow(tabId, session) {
  const current = () => state.tabSessions.get(tabId) === session && session.attached;
  if (!current()) return;
  const ind = tabIndicatorState(session);
  const wanted = ind.controlled || ind.stopped || ind.recording;
  const visible = wanted ? await isTabVisibleToUser(tabId) : false;
  if (!current()) return;
  if (!wanted) {
    if (ind.renderRetryTimer) {
      clearTimeout(ind.renderRetryTimer);
      ind.renderRetryTimer = null;
    }
    const wasShown = ind.shown;
    if (ind.mounted) await callTabIndicatorPage(tabId, session, { op: "remove" }, { create: false });
    // The grace window starts once the removal has reached the page, not when it was requested.
    if (wasShown) ind.lastHiddenAt = Date.now();
    ind.mounted = false;
    ind.shown = false;
    ind.pill = null;
  } else if (!visible && !ind.mounted) {
    // Never drawn into a page the user has not looked at while it was controlled.
    ind.shown = false;
    ind.pill = null;
  } else {
    ind.renderingVisible = visible;
    let result;
    try {
      result = await callTabIndicatorPage(tabId, session, {
        op: "render",
        show: visible,
        mode: ind.stopped ? "stopped" : ind.humanHandoff ? "human_handoff"
          : ind.recording ? "recording" : session.activity?.blocked ? "user_paused" : session.activity ? "active" : "idle",
        step: ind.humanHandoff ? ind.handoffTitle || "" : "",
        agentName: session.agentName || "",
        locale: chrome.i18n?.getUILanguage?.() || "",
        lease: ind.stopped ? TAB_INDICATOR_TIMING.stoppedLingerMs : TAB_INDICATOR_TIMING.leaseMs,
        binding: TAB_INDICATOR_BINDING,
        token: ind.token,
        inert: ind.inert
      });
    } finally {
      ind.renderingVisible = false;
    }
    applyTabIndicatorReport(ind, result, { expectVisible: visible });
    if (visible && !ind.shown && !ind.stopped && !ind.renderRetryTimer) {
      // A busy page or early navigation commit can reject one render call: retry quickly so the pill never vanishes.
      ind.renderRetryTimer = setTimeout(() => {
        ind.renderRetryTimer = null;
        if (state.tabSessions.get(tabId) === session && session.attached && (ind.controlled || ind.recording) && !ind.stopped) {
          scheduleTabIndicatorRender(tabId);
        }
      }, 250);
    } else if (ind.shown && ind.renderRetryTimer) {
      clearTimeout(ind.renderRetryTimer);
      ind.renderRetryTimer = null;
    }
  }
  updateTabIndicatorHeartbeat();
}

function applyTabIndicatorReport(ind, result, { expectVisible = false } = {}) {
  if (!result) {
    // Keep the previous shown/mounted state on a transient timeout while the tab is still expected to be visible,
    // so the heartbeat keeps running and renews the lease on the next tick instead of letting the pill expire.
    if (!expectVisible) {
      if (ind.shown) ind.lastHiddenAt = Date.now();
      ind.shown = false;
      ind.pill = null;
    }
    return;
  }
  const wasShown = ind.shown;
  ind.mounted = Boolean(result.mounted);
  if (ind.mounted) ind.everMounted = true;
  ind.shown = Boolean(result.shown);
  if (wasShown && !ind.shown) ind.lastHiddenAt = Date.now();
  ind.pill = result.pill || null;
}

// While an indicator is on screen, renew its lease (and re-check that the user still sees it).
function updateTabIndicatorHeartbeat() {
  let any = false;
  for (const session of state.tabSessions.values()) {
    const ind = session.tabIndicator;
    if (session.attached && ind?.shown && !ind.stopped && (ind.controlled || ind.recording)) {
      any = true;
      break;
    }
  }
  if (any && !tabIndicatorHeartbeat) {
    tabIndicatorHeartbeat = setInterval(() => {
      for (const [tabId, session] of state.tabSessions) {
        const ind = session.tabIndicator;
        if (session.attached && ind?.shown && !ind.stopped && (ind.controlled || ind.recording)) {
          scheduleTabIndicatorRender(tabId);
        }
      }
      updateTabIndicatorHeartbeat();
    }, TAB_INDICATOR_TIMING.heartbeatMs);
  } else if (!any && tabIndicatorHeartbeat) {
    clearInterval(tabIndicatorHeartbeat);
    tabIndicatorHeartbeat = null;
  }
}

// CDP for the indicator bypasses sendCDP (and its pointer hook), and never waits long on a stuck page.
async function tabIndicatorCDP(tabId, method, params, sessionId = null) {
  let timer = null;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("Tab indicator CDP timeout")), TAB_INDICATOR_TIMING.cdpTimeoutMs);
  });
  try {
    const target = sessionId ? { tabId, sessionId } : { tabId };
    return await Promise.race([chrome.debugger.sendCommand(target, method, params), timeout]);
  } finally {
    clearTimeout(timer);
  }
}

async function ensureTabIndicatorContext(tabId, ind) {
  if (!ind.bindingAdded) {
    // Exposed only in contexts named "usemac": the page's own scripts cannot call it.
    await tabIndicatorCDP(tabId, "Runtime.addBinding", {
      name: TAB_INDICATOR_BINDING,
      executionContextName: TAB_INDICATOR_WORLD
    });
    ind.bindingAdded = true;
  }
  if (ind.contextId != null) return ind.contextId;
  if (!ind.mainFrameId) {
    const tree = await tabIndicatorCDP(tabId, "Page.getFrameTree", {});
    ind.mainFrameId = tree?.frameTree?.frame?.id || null;
  }
  if (!ind.mainFrameId) return null;
  const world = await tabIndicatorCDP(tabId, "Page.createIsolatedWorld", {
    frameId: ind.mainFrameId,
    worldName: TAB_INDICATOR_WORLD,
    grantUniveralAccess: false
  });
  ind.contextId = world?.executionContextId ?? null;
  ind.bootstrappedContextId = null;
  return ind.contextId;
}

async function callTabIndicatorPage(tabId, session, cmd, { create = true } = {}) {
  const ind = tabIndicatorState(session);
  for (let attempt = 0; attempt < 2; attempt++) {
    let contextId = null;
    try {
      contextId = create ? await ensureTabIndicatorContext(tabId, ind) : ind.contextId;
    } catch (_) {
      return null;
    }
    if (contextId == null) return null;
    if (cmd.op === "render" && cmd.show) ind.everMounted = true;
    try {
      const useFastCall = ind.bootstrappedContextId === contextId;
      let res = await tabIndicatorCDP(tabId, "Runtime.callFunctionOn", {
        functionDeclaration: useFastCall ? TAB_INDICATOR_FAST_CALL_SOURCE : TAB_INDICATOR_PAGE_SOURCE,
        executionContextId: contextId,
        arguments: [{ value: cmd }],
        returnByValue: true,
        awaitPromise: true,
        silent: true
      });
      if (res?.exceptionDetails) return null;
      let val = res?.result?.value ?? null;
      if (useFastCall && val && val.__usemacUnbootstrapped === true) {
        ind.bootstrappedContextId = null;
        res = await tabIndicatorCDP(tabId, "Runtime.callFunctionOn", {
          functionDeclaration: TAB_INDICATOR_PAGE_SOURCE,
          executionContextId: contextId,
          arguments: [{ value: cmd }],
          returnByValue: true,
          awaitPromise: true,
          silent: true
        });
        if (res?.exceptionDetails) return null;
        val = res?.result?.value ?? null;
      }
      if (!res?.exceptionDetails) {
        ind.bootstrappedContextId = contextId;
      }
      return val;
    } catch (err) {
      if (/timeout/i.test(String(err?.message || ""))) return null;
      // The document changed under us (a navigation): make a new world, once.
      if (ind.contextId === contextId) {
        ind.contextId = null;
        ind.bootstrappedContextId = null;
      }
      if (!create) return null;
    }
  }
  return null;
}

// stopStreamingAndDetach runs this before the debugger goes away: there is no way to reach the page after that.
// A "Stopped" pill is painted and left for its linger (its lease hides and removes it); anything else is removed.
async function tabIndicatorBeforeDetach(tabId, session) {
  const ind = session?.tabIndicator;
  if (!ind) return;
  try {
    await ind.renderChain;
  } catch (_) {}
  clearTabIndicatorTimers(ind);
  if (ind.stopped && ind.controlled) {
    const visible = await isTabVisibleToUser(tabId);
    if (visible || ind.mounted) {
      await callTabIndicatorPage(tabId, session, {
        op: "render",
        show: visible,
        mode: "stopped",
        step: "",
        lease: TAB_INDICATOR_TIMING.stoppedLingerMs,
        binding: TAB_INDICATOR_BINDING,
        token: ind.token
      });
    }
  } else if (ind.mounted) {
    await callTabIndicatorPage(tabId, session, { op: "remove" }, { create: false });
  }
  ind.controlled = false;
  ind.stopped = false;
  ind.mounted = false;
  ind.shown = false;
  ind.pill = null;
  clearTabIndicatorUserPause(ind, true);
  updateTabIndicatorHeartbeat();
}

// Serialize explicit agent screenshot captures that hide the overlay. Only hides when the pill is actually shown on screen.
async function withTabIndicatorHidden(tabId, capture, { requireClean = false } = {}) {
  const session = state.tabSessions.get(tabId);
  const ind = session?.tabIndicator;
  if (!ind) return await capture();
  // Fast-path immediately when the pill is neither mounted nor shown — never block on ind.renderChain
  // queued 1 ms earlier by startTabActivity on hidden tabs! Only wait for an in-flight/queued render when
  // the tab is actually visible (so an in-flight visible render can't paint the pill into an agent capture).
  if (!ind.mounted && !ind.shown) {
    const visibleRenderPending = Boolean((session?.visibleToUser || ind.renderingVisible) && (ind.renderQueued || ind.renderInFlight));
    if (!visibleRenderPending) return await capture();
  }
  // `renderQueued` drops back to false when a render starts, so an in-flight render must also wait for the chain.
  if (!ind.shown && !ind.renderQueued && !ind.renderInFlight && !(requireClean && ind.mounted)) {
    return await capture();
  }
  const pending = ind.captureChain.then(async () => {
    await ind.renderChain;
    if (state.tabSessions.get(tabId) !== session || !session.attached || session.privateHandoff) throw CANCELLED_ERROR;
    if (!ind.shown && (!requireClean || !ind.mounted)) return capture();
    if (!requireClean && !ind.mounted && ind.contextId == null) return capture();
    const hidden = await callTabIndicatorPage(tabId, session, {
      op: "capture", hidden: true, preview: requireClean
    }, { create: requireClean });
    let result;
    let restored;
    try {
      if (!requireClean || hidden?.captureHidden) result = await capture();
    } finally {
      restored = await callTabIndicatorPage(tabId, session, { op: "capture", hidden: false }, { create: false });
    }
    // If the preview timeout already restored the pixels, the screenshot may contain the overlay.
    return !requireClean || restored?.wasCaptureHidden ? result : null;
  });
  ind.captureChain = pending.catch(() => {});
  return pending;
}

// sendCDP calls this before the agent's own pointer events. One that lands on (or near) the pill would hit it
// instead of the page, so the pill stops taking pointer events until the agent's pointer has been away for a second.
async function tabIndicatorBeforeAgentPointer(tabId, method, params) {
  const session = state.tabSessions.get(tabId);
  const ind = session?.tabIndicator;
  if (!ind?.shown || !ind.pill) return;
  const point = method === "Input.dispatchTouchEvent" ? params?.touchPoints?.[0] : params;
  const x = Number(point?.x);
  const y = Number(point?.y);
  if (!Number.isFinite(x) || !Number.isFinite(y)) return;
  const m = TAB_INDICATOR_POINTER_MARGIN;
  const r = ind.pill;
  if (x < r.x - m || x > r.x + r.width + m || y < r.y - m || y > r.y + r.height + m) return;
  if (ind.inertTimer) clearTimeout(ind.inertTimer);
  ind.inertTimer = setTimeout(() => {
    ind.inertTimer = null;
    ind.inert = false;
    if (state.tabSessions.get(tabId) === session && session.attached) {
      callTabIndicatorPage(tabId, session, { op: "inert", inert: false }, { create: false }).catch(() => {});
    }
  }, TAB_INDICATOR_TIMING.pointerGraceMs);
  if (ind.inert) return;
  ind.inert = true;
  await callTabIndicatorPage(tabId, session, { op: "inert", inert: true }, { create: false });
}

// Screencast frames can arrive slightly after an overlay hides. Flag frames while the pill is shown (or within
// a brief grace window after hiding) so agent vision/diff never reuses pixels that might contain the pill,
// without ever hiding the pill during live preview streaming.
const TAB_INDICATOR_HIDE_GRACE_MS = 250;
function tabIndicatorFrameFlag(tabId) {
  const ind = state.tabSessions.get(tabId)?.tabIndicator;
  if (!ind) return undefined;
  if (ind.shown || ind.renderInFlight) return true;
  if (ind.lastHiddenAt && Date.now() - ind.lastHiddenAt < TAB_INDICATOR_HIDE_GRACE_MS) return true;
  return undefined;
}

function handleTabIndicatorBinding(tabId, session, params) {
  const ind = session.tabIndicator;
  if (ind.contextId == null || params.executionContextId !== ind.contextId) return;
  let payload = null;
  try {
    payload = JSON.parse(params.payload);
  } catch (_) {}
  if (!payload || payload.token !== ind.token) return;
  if (payload.action === "handoff_done" || payload.action === "handoff_cancel") {
    // Only while this tab is in human handoff and the pill is really on screen (not hidden for a capture).
    if (!ind.humanHandoff || !ind.shown || ind.inert) return;
    sendWS({ type: "handoff_decision", tabId, decision: payload.action === "handoff_done" ? "continue" : "cancel" });
    return;
  }
  if ((!ind.controlled && !ind.recording) || ind.stopped || !ind.shown) return;
  if (payload.action === "user_input") {
    if (ind.humanHandoff || ind.recording || ind.userPaused) return;
    const { eventType } = payload;
    const now = Date.now();
    if (eventType === "pointerdown" || eventType === "mousedown") {
      if (ind.agentPointerDepth > 0 || now < ind.suppressPointerUntil) return;
    } else if (eventType === "keydown" || eventType === "input") {
      if (ind.agentKeyboardDepth > 0 || now < ind.suppressKeyboardUntil) return;
    } else {
      return;
    }
    // Arm the input guard now. The pill changes only when an operation reaches the gate.
    ind.userPaused = true;
  } else if (ind.inert) {
    return;
  } else if (payload.action === "add_human_step") {
    if (ind.recording) recordHumanStep(tabId);
  } else if (payload.action === "resume") {
    if (session.activity?.blocked && ind.userPausedWaiters.length > 0) resumeTabIndicatorUserPause(tabId);
  } else if (payload.action === "stop" || payload.action == null) {
    if (ind.recording) {
      revokeRecorder(tabId, "stopped_by_user");
      return;
    }
    sendWS({ type: "stop_requested", tabId });
    // Cancel the waiting batch and keep queued work paused until the daemon acknowledges Stop.
    for (const finish of ind.userPausedWaiters.splice(0)) finish(true);
  }
}

chrome.debugger.onEvent.addListener((source, method, params) => {
  if (!source || source.tabId == null || source.sessionId) return;
  const session = state.tabSessions.get(source.tabId);
  const ind = session?.tabIndicator;
  if (!session?.attached || !ind) return;
  if (method === "Page.frameNavigated" && params?.frame && !params.frame.parentId) {
    // A new top document: draw into it again if the tab is still controlled (or clean up a restored one).
    ind.mainFrameId = params.frame.id || ind.mainFrameId;
    ind.contextId = null;
    ind.bootstrappedContextId = null;
    ind.mounted = false;
    ind.shown = false;
    ind.pill = null;
    if (ind.controlled || ind.stopped || ind.everMounted) scheduleTabIndicatorRender(source.tabId);
    return;
  }
  if (method === "Runtime.executionContextDestroyed" && params?.executionContextId === ind.contextId) {
    ind.contextId = null;
    ind.bootstrappedContextId = null;
    return;
  }
  if (method === "Runtime.executionContextsCleared") {
    ind.contextId = null;
    ind.bootstrappedContextId = null;
    return;
  }
  if (method === "Runtime.bindingCalled" && params?.name === TAB_INDICATOR_BINDING) {
    handleTabIndicatorBinding(source.tabId, session, params);
  }
});

// Switching tabs, or focusing, minimizing or restoring a window, shows or hides indicators at once, outside the tab
// command queues (a running command must not delay them).
chrome.tabs.onActivated?.addListener(() => refreshTabIndicators());
chrome.windows?.onFocusChanged?.addListener(() => refreshTabIndicators());
