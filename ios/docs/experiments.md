# Experiments

Unfinished features ship behind **Settings › Experimental** (a row on the Settings root), off by
default, so they can be tried on a phone before deciding whether to ship them.

## Adding an experiment

- Add a case to `ExperimentalFeature` (`OpenCode/Settings/Experimental/ExperimentalFeature.swift`),
  `case hideModels = "hide-models"`, and its line in `row`: title, group, symbol, and a
  summary of at most six words only when it adds something the title doesn't say. The cases
  are the one list: Settings shows each group's experiments in case order.
  `correct-check.py` fails on a case nothing else reads.
- It's a per-phone switch in `AppStorage` (`experimental-<name>`), read with
  `@Dependency(\.experimentalFeatures)` or `@Shared(.experimental(.name))`.
- Experiments are separate from Developer Mode (which lives in **Settings ›
  Developer** and uploads diagnostics).
- DEBUG lab runs turn them on with `OPENCODE_LAB_EXPERIMENTS=name,…`.
- Off must be exactly the shipped behaviour. Every experiment starts off; tests keep them
  all off (`ExperimentalFeatures.testValue`).
- A switch can leave Experimental for another Settings page with no group (`nil` in its
  `row`; `ExperimentalGroup.features` skips it, All Experiments leaves it alone). It keeps its
  case and `experimental-<name>` key, so saved choices and test overrides carry over.
- An experiment that ships for everyone loses its case and switch; its key goes in
  `ExperimentalFeature.retiredKeys`, which launch clears (`removeRetiredSwitches`).

## Settings

Settings › Experimental (`ExperimentalSettingsView`, OC-475, D-113) leads with **All
Experiments** in its own section, then one open section per `ExperimentalGroup`, in order:
**Composer**, **Calls**, **Drawer**, and **Transcript**. There's no catch-all group: each
experiment goes in the area it changes. A group with one row has no header. Rows are a stock `Toggle` with the symbol in a tinted
rounded tile (`SettingsIcon`), the title, and the summary on one line when there is one.
Headers are the group's name alone. The Settings root row shows “N On”, or “All On” while All
Experiments is on.

The App Store build (`APP_STORE`, docs/releasing.md#app-store-build) has no Experimental
page: every experiment reads off there, and Background Call, Share Screen with Agents and
the in-app browser's routing are compiled out, as is Call Memory's `recall_calls` tool.

### All Experiments (p217)

**All Experiments** (`experimental-all`, `AllExperiments.swift`) has no summary; its footer
reads “Turns on new experiments as they arrive, but not ones that see your screen or listen
in the background.”

- **It writes the single switches.** Nothing else reads it: every `@Shared(.experimental(…))`
  and `ExperimentalFeatures.liveValue` read sees the experiment's own switch.
- **On** saves each switch (`experimental-all-saved-<name>`) and turns on every experiment
  that joins (`ExperimentalFeature.joiningAll`) and isn't skipped.
- **One switch off while it's on** is a skip (`experimental-all-skip-<name>`), kept for the
  next time it turns on; switching it back on clears the skip. Switches aren't locked.
- **Off** puts back each saved switch and forgets what was saved; skips stay.
- **New experiments:** at launch while it's on, an experiment with nothing saved arrived since,
  so it's saved and turned on unless skipped (`adoptNewExperimentsIntoAll`).
- **Left out** (`joinsAll: false` in its `row`): experiments that ask for a permission
  or share data, so nobody gets a prompt just for trying everything. Today that's Background
  Action Button Call, which starts the microphone in the background, and Share Screen with
  Agents, which sends the agent a picture of the app. Switches outside the pane never join.
- **Side effects:** each switch it changes is sent as `HomeSettingsFeature`'s
  `experimentalFeatureApplied`, which does what flipping it by hand does: Sound Effects
  preloads, and Home ends a Session Live Activity switched off.
- **Conflicts:** none left. The exclusive menus are gone (below).
- `AllExperimentsTests` pins on, skip, restore, new experiments, launch with it off, and the
  Live Activity ending.

There are no style menus: every experiment is one switch. Two menus were folded away (p217):

- **Model Picker** became the **One Picker** switch, and One Picker then shipped for
  everyone (below). Sheet and Grow from Composer were deleted.
- **Call Style** became the **Living Orb** switch (p217), and Living Orb then shipped for
  everyone (below). Call Tray and the standard call bar were deleted.

## Current experiments

| Case | What it does | Spec |
| --- | --- | --- |
| `inAppBrowser` | Opens public web links in a page pushed over the session | Below |
| `nativeMermaid` | Streams and draws Mermaid diagrams natively with Rune’s engine (`RuneMermaidKit` + CoreGraphics `Canvas` + vector PDF viewer), replacing Pele/`WKWebView` while on | [transcript.md](transcript.md#mermaid-mermaidrenderer--experimental-nativemermaidcard) |
| `compactImagePreviews` | Images on servers with `media_blob` load as copies sized for the screen, once near it and after the text; on a slow link or in Low Data Mode they wait for a tap; the viewer, Save, Share and drags take the original | [media.md](media.md#compact-image-previews-experimental-compactimagepreviews) |
| `hideModels` | Settings › Models chooses which of this server’s models One Picker lists, with Show All at its foot (OC-510) | [composer.md](composer.md#hide-unused-models-experimental-hidemodels-oc-510) |
| `shareSheetDictation` | The composer's dictation in `OpenCodeShare`: the same mic (hold to talk and let go to send, slide up to lock, slide left or × to cancel, tap for hands-free), the warm-pearl `DotScopeView` bar, and on-device `SpeechAnalyzer` words kept out of the draft until Stop or Send; mirrored to the App Group defaults (`ShareDictationSettings`) | [system-integrations.md](system-integrations.md#share-extension-opencodeshare-d-38) |
| `backgroundCallIntent` | The Background Call App Shortcut (Action button) starts the call with the app left in the background, in the Dynamic Island and Lock Screen; off, it opens the app like Start Voice Call | [system-integrations.md](system-integrations.md#intents-and-quick-actions) |
| `quickSessionOpening` | A session tapped in the drawer is answered in the tap's own frame: the drawer closes on the render server, the header names the session, and its cached rows follow on the next frame, before the rest of its screen is built | [drawer-and-settings.md](drawer-and-settings.md#quick-session-opening-experimental-quicksessionopening) |
| `sessionLiveActivity` | A send from this phone starts a Live Activity for its run: Working with the agent's step and a timer, Needs your input, then Done with the reply's opening line or Failed, ending 4 minutes after it settles; tapping opens the session (OC-576) | [system-integrations.md](system-integrations.md#session-live-activity-experimental-oc-576) |
| `soundEffects` | Soft Glass sounds (D-142, OC-588) beside the haptics: Reply Done, Needs Input, Catch Up Done, Error, and an optional Send; Volume and Send Sound beneath the switch | [Below](#sound-effects-oc-588-d-142) |
| `voiceSessionDelegator` | Settings › Voice › Delegator lets GPT-Live calls (on the phone's key or a server's) steer delegations straight into an OpenCode session on the connected server (**Automatic** `"Voice"` session, **Viewed Session**, or a picked session) instead of the stateless `/v1/responses` delegator, with live tool captions and `ios_voice_*` phone-side tool effects | [voice-gpt-live.md](voice-gpt-live.md#opencode-session-delegator-experimental-voicesessiondelegator) |
| `shareScreenWithAgents` | During a call, agents in its directory get `ios_voice_request_screen` on the phone's `ios` client MCP server: during a call it shows a Share / Not Now card, and Share returns a picture of the app's window as the tool's image | [system-integrations.md](system-integrations.md#client-tools-and-share-screen-with-agents-experimental) |
| `voiceCallMemory` | Calls start from earlier calls on this phone: a call back within 30 minutes carries on from both sides of the last one and opens by saying where it left off, an older one names what the user said last, and other recently called sessions are listed; the delegator gets `recall_calls`, a keyword search over every saved call on the server. Off, calls start as before | [voice-resume.md](voice-resume.md#call-memory-experimental) |

## Graduated features

These shipped to everyone, so their Experimental cases, switches and off branches are
gone; `ExperimentalFeature.retiredKeys` clears their saved keys at launch.

- **Pickers:** One Picker is the model picker: the plain Model sheet, its Thinking menu
  and the Model Picker menu (including New and Custom Model Picker) are deleted.
  Composer Autocomplete, the New Plus Menu and Project Icons ship too.
- **Transcript and media:** Logo Loading is the always-on delayed, still mark and
  crossfade; Drag from Transcript, Edit Messages, Image Previews, Image Link Previews,
  Link Icons, the New Messages Divider and Open Links in Apps ship for everyone.
- **Launch, dictation and sync:** Cold Launch (replacing Launch Bloom), Match Playing
  Audio for Dictation, Keep Dictation Audio Ready (now Smart Dictation Audio), Server
  Flow and Media References are always on; the app always sends
  `X-OpenCode-Capabilities: experimental-media-uri`.
- **Calls:** Server Voice, Living Orb, Open Links from Calls and Audio in Calls ship for
  everyone; the standard call bar, its scrolling captions, Call Tray and the call-style
  migration are removed. OpenCode Console voice was removed too.
- **Now a normal setting:** Agent Selection is in Settings › Sessions, off by default
  (`agent-selection`, [composer.md](composer.md#agent-selection-oc-511)). It starts on for
  anyone who had the experiment on (`removeRetiredSwitches`).
- **Moved or retired:** The Onboarding Playground lives in Settings › Developer › Playgrounds
  ([tuning.md](tuning.md#playgrounds-no-server-needed)); Server Details is a Settings › Developer
  row; Welcome Preview (`welcome-preview`) was retired after Resonance shipped.
  Inbox Sidebar (`inbox-sidebar`) was retired with its list and selection; Archive and the
  [Archived page](drawer-and-settings.md#archived-page) stay.

## Sound Effects (OC-588, D-142)

`sound-effects`, **Sound Effects**, is off by default under Drawer. It plays D-142's
**Soft Glass** sounds: soft sines with a breath of air, in G major like the call cues, rendered
offline by `scripts/render-sound-effects.mjs` into 24 kHz 16-bit CAFs in `OpenCode/Core/Sounds`
(about −30 dBFS, under 1.1 s each). A sound never carries meaning alone; each plays on the
reducer path, and the frame, of its haptic or notice:

| Sound | When | Beside |
| --- | --- | --- |
| Reply Done | A Done In-App Notice (another session's reply finished) | the notice, no haptic |
| Needs Input | A request docks in the open session, or a Needs your input notice | `.attention` |
| Catch Up Done | Catch Up's 0 becomes a check | `.success` |
| Error | A send fails after it left the composer | `.error` |
| Send | A send leaves the composer, only with **Send Sound** on (off by default) | `.tap` |

Beneath the switch, while it's on: **Volume** (0–100% of the rendered level; a change plays
Reply Done as a sample) and **Send Sound**.

Policy (`SoundEffectsClient.swift`, `SoundEffectsPlayback.swift`): reducers play only with the
experiment on and no call (`callOwnsAudio`, Home's live call); notices and request docks keep
their own rules (front window, no backlog on launch or reconnect, nothing for the session on
screen). A docked request plays Needs Input only when it arrived live, after the screen's first
request snapshot since it opened or reconnected (`requestArrivalsAreLive`); what was already
waiting gets its haptic but no sound. Playback then checks once, under `AudioSessionOwner.withIdleState`'s lock, right before it
activates: the app is active (tracked from its notifications) and no call, dictation or media holds
the audio session, so a play queued as the app leaves stays silent.
Preloading reads the sounds into memory and never touches the session. Right before a permitted
sound it sets `.ambient` (the silent switch mutes it; it mixes with music, never interrupting it)
and activates; as the sound ends it deactivates with `.notifyOthersOnDeactivation`. A holder
activating (`onHolderActivating`) stops the sound first and keeps the session; going to the
background or a route change stops it and gives the session back; an interruption stops it. One
sound per 1 s burst: inside it only a more urgent one plays (Needs Input › Error › Catch Up Done ›
Reply Done › Send). Simulators stay silent unless `OPENCODE_SIMULATOR_SOUNDS=1`.
`SoundEffectsTests` pins the events, the gates and the throttle; `SoundEffectsPlaybackTests` the
session handling.

## In-App Browser (D-40, Push In)

- A public `http(s)` link in a reply (`BrowserLinkPolicy`: never private-network hosts,
  credentials, signed links, or other schemes) opens `BrowserPage`, pushed onto the
  session's page stack (`SessionPageStack`) like a subagent screen. Other links open as
  before. Holding a web link offers Open in Safari, Open in App, Copy Link, Share (`LinkMenu`).
- The page is edge to edge with a glass back button where the drawer button sits and a
  Liquid Glass bar at the bottom: Back, Forward, the title over its host (tap scrolls to
  top), Share, Open in Safari, and Ask.
- Going back from the first page closes it: the back button, the stack's back swipe, or
  VoiceOver escape. While the page has history, the web view's own edge swipe goes back
  through it first (`SessionStackPage.yieldsBackSwipe`), so there's only one back gesture.
- **Ask** raises a composer over the bar. The question goes to the session with the page
  attached; a capsule above the bar shows the reply's progress (`browserPeek`) and, once
  it lands, goes back to the session to read it. A pending request is answered in the
  session.
- `BrowserFeature` (in `SessionFeature.browser`) owns the visit; the `WKWebView` lives in
  `BrowserWebViews`, keyed by `pageID`, so a rebuilt view keeps history and scroll.
  Leaving or replacing the session discards the page (`HomeFeature`'s `browser.pageID`
  change).
- Navigation (`BrowserNavigationPolicy`): only public pages load, frames included; a
  tapped link to anything else goes to the system; script or redirect navigations to
  it are cancelled; downloads go to the system.
- Privacy: one non-persistent `WKWebsiteDataStore` per app run (signed out by default,
  nothing on disk or shared with Safari). Media waits for a tap.
- The page is read only at send (`PageReaderClient`, a private `WKContentWorld`): URL,
  title, selection (never from a form field), visible text capped at 4 KB, scroll. It
  travels in the message as a `<page url title selection>` block plus
  `metadata.page` and `metadata.displayText` (`PromptPageContext`, a task-local like
  `PromptNotification`). Clients strip the block when `metadata.page` is present.
- A call hears the open page ([voice.md](voice.md#browser-pages)).
- Lab: the `browser` checkpoint links local `/lab/page/*` pages
  (`OPENCODE_LAB_BROWSER_LOOPBACK=1` allows loopback in DEBUG). `BrowserLabTests` covers
  push and back through history, Ask with the reply capsule, and the link menu.

## Media Carousel (`media-carousel`)

Off by default in **Settings › Experimental › Transcript** (`ExperimentalFeature.mediaCarousel`, `joinsAll: true`). Gates the inline horizontal peeking carousel only; when off, multi-image tool outputs and agent image galleries keep their shipped mosaic/bento layouts. The fullscreen bottom filmstrip scrubber (`MediaFilmstripScrubber`) is now shipped for everyone whenever `FullscreenViewer` has `>= 2` pages (see [media.md](media.md)).

- **Inline horizontal carousel (`MediaCarouselStrip`, `OpenCode/Media/MediaCarousel.swift`):** When enabled and a `ToolImageMosaic` or `AgentImageGallery` batch has `>= 2` images (single images keep their normal layout), images render in a lazy full-bleed horizontal `ScrollView` (keyed by a stable `stripID` so reused cells never inherit another carousel's scroll offset) aligned flush to `TranscriptMetrics.contentGutter` on card 1 while subsequent cards peek edge-to-edge. Every card shares a uniform height (`260 pt` default, tunable via `MediaCarouselTunables`), with width derived from aspect ratio clamped to `[140 pt, min(viewportWidth * 0.78, 300 pt)]`, `12 pt` continuous corners, subtle hairline border, `960 px` tool-card thumbnail decodes, no `+N` truncation, and full native zoom-flight transitions into `FullscreenViewer`. Horizontal scrolling notifies `AgentImageVisibility.shared.setNeedsUpdate()` so off-screen agent images scrolling in from the right wake up and load immediately.
- **Fullscreen bottom filmstrip scrubber (graduated; `MediaFilmstripScrubber`, `OpenCode/Media/MediaFilmstripScrubber.swift`):** In `FullscreenViewer` with `>= 2` pages and controls visible (including while pinch-zoomed), a centered horizontal thumbnail filmstrip floats above the bottom bar. The active thumbnail centers with a crisp white outline and extra side breathing gaps; swiping pages, tapping thumbnails, or scrubbing directly across the strip stays in two-way sync, playing `.selection` haptics via `@Dependency(\.haptics)` on both filmstrip taps (`filmstripTapped`) and deduplicated scrub boundary crossings (`filmstripScrubbed`). Thumbnails prefer compact memory-cached thumbnails (`MediaReferenceResolver.cachedThumbnail`, `SessionMediaTileLoader.cached`, `AgentImagePreviews`) before falling back to `page.image`, and run off-main-actor thumbnail decoding or in-project `SessionMediaTileLoader.load` only while idle (`!isScrubbing`). `MediaFilmstripTouchView` restricts hit-testing via `point(inside:with:)` to the rendered thumbnail extent so empty side margins pass taps and dismiss/zoom drags through, while `MediaPresentation.swift` (`gestureRecognizer(_:shouldReceive:)`) excludes filmstrip touches from `dismissPan`.

## Cold Launch (OC-525; replaces Launch Bloom, OC-427)

The launch treatment is shipped, not experimental. Cached sessions and ready home
screens appear in the first app frame. A genuine wait starts on the same blank
`LaunchBackground` as `UILaunchScreen.UIColorName` and stays exactly that, with no
logo, until content is ready (or `launch.timeout`, 1.5 s, passes), then cuts to it (`launch.fade.duration`, at most 120 ms,
default 0). No snapshot, zoom, blur, glow or wireframe; Reduce Motion is the same cut.
Background launches, foreground returns, playgrounds and deep-link handoffs skip
it. Backgrounding or detaching a scene removes its cover immediately. The old
`LaunchBloomController` name remains for existing cancellation and replay callers.
