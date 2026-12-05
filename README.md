# Shotik SDK for Swift

In-app support chat and product analytics for iOS and macOS apps that talk to a Shotik server. Users write from your
app and the conversation lands in Shotik's Support inbox on your Mac, where you (or the AI) answer. Analytics records
screens, taps, scroll depth, stalls, crashes and purchases, and draws wireframes for the screens it sees.

- Four SwiftPM libraries, so an app links only what it uses: `ShotikCore` (configure, identity, storage, transport),
  `ShotikSupport` (the chat client), `ShotikSupportUI` (the SwiftUI widget) and `ShotikAnalytics`.
- iOS 15+ and macOS 12+, Swift 6 with strict concurrency, zero dependencies. No fonts, images or third-party code.
- `configure` returns in well under a millisecond. Storage, network and JSON run on one background queue, so nothing
  touches disk or the network on the main thread.
- Automatic capture with no swizzling: one passive gesture recognizer per window, scene notifications, a 500 ms main
  queue watchdog and StoreKit 2 transactions.
- Wire, state and storage compatible with the React Native SDK (`PROTOCOL.md`). Both SDKs read the same keys, so the
  same server accepts both.
- Privacy manifest included (`PrivacyInfo.xcprivacy`, shipped in ShotikCore). There's no IDFA and no fingerprinting.

## 1. Install

**Xcode project.** Go to File → Add Package Dependencies…, paste `https://github.com/rahimwws/shotik-swift` into the search field, keep
"Up to Next Major Version" from `0.1.1`, then add the libraries you want to your app target. Most apps want
`ShotikAnalytics`, `ShotikSupport` and `ShotikSupportUI`.

**Swift package.** In your own `Package.swift`:

```swift
dependencies: [.package(url: "https://github.com/rahimwws/shotik-swift", from: "0.3.0")],
targets: [.target(name: "App", dependencies: [
    .product(name: "ShotikSupportUI", package: "shotik-swift"),
    .product(name: "ShotikAnalytics", package: "shotik-swift"),
])]
```

The package lives in the Shotik repo: its `Package.swift` sits at the repo root and builds `sdk/swift/Sources`.
Releases are the repo's bare semver tags (`0.1.1`).

| You link | You get |
|---|---|
| `ShotikAnalytics` | Analytics only (Core comes with it) |
| `ShotikSupport` | The chat client without UI, for a chat screen of your own |
| `ShotikSupportUI` | The widget (it pulls in Support) |

## 2. Configure

Get the public key (`spk_…`) from Shotik → Support → SDK. It is a public app key, so it is safe to ship in the app.
Call configure once, as early as possible. It starts every module you linked.

```swift
import ShotikCore
import ShotikSupportUI
import SwiftUI

@main
struct MyApp: App {
    init() {
        Shotik.configure(appKey: "spk_…", serverUrl: "https://support.example.com")
    }

    var body: some Scene {
        WindowGroup {
            RootView().shotikSupportSheet()   // presents the widget on ShotikSupport.open() and myapp://support
        }
    }
}
```

**UIKit apps** call configure in `application(_:didFinishLaunchingWithOptions:)` and install the widget once the
window exists:

```swift
func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    // … your window setup
    ShotikSupportWidget.install()   // presents the widget over the top view controller on open()
}
```

`ShotikConfig` has more options: `Shotik.configure(ShotikConfig(appKey:serverUrl:consent:snapshots:flushMs:sessionTimeoutMs:autoCapture:debug:labels:replay:replayWifiOnly:healthTerms:))`.

**Cloud rules.**
- `serverUrl` is optional and defaults to `DEFAULT_SERVER` (`https://ingest.shotik.app`). An empty URL sends nothing and warns once.
- In release builds plain `http` is allowed only for loopback, `*.local`, 10/8, 172.16/12, 192.168/16, 169.254/16 and fc00::/7; any other `http` host sends nothing and warns once. `https` is always allowed, and debug builds allow anything.
- A 429 or 503 with `Retry-After` (seconds or an HTTP date) is waited out, at most one hour; without the header the usual backoff applies.
- A 413 on events halves the next batch (300, 150, … 1); a single event that still gets 413 is dropped, and the batch returns to 300 after a success.
- After redaction, a tap or rage label that contains a health term (built-in English and Russian lexicon) is sent as `[health]`. `healthTerms: ["tarot"]` adds your own terms; the filter cannot be turned off.

| Option | Default | |
|---|---|---|
| `consent` | the persisted choice, else `.granted` | Analytics consent, see 5.7 |
| `snapshots` | `0.2` | Share of sessions that record wireframes (0…1) |
| `flushMs` | `10000` | Analytics upload interval while active |
| `sessionTimeoutMs` | 30 min | Inactivity that starts a new session |
| `autoCapture` | `true` | Taps, screens, stalls, crashes, StoreKit, network. Manual calls work either way |
| `debug` | `false` | Prints every event to the console |
| `labels` | `.a11y` | Tap labels: `.a11y` the element's own accessibility label or its identifier as words, `.visible` also its visible text, `.none` no labels (see 5.4) |
| `replay` | `true` | Wireframe replay (see 5.1). `false` captures and sends none |
| `replayWifiOnly` | `false` | Holds replay uploads while the device isn't on Wi-Fi or Ethernet (`NWPathMonitor`) |

Every call made before `configure` (identify, push token, track) is held and replayed in order once it runs. Analytics
holds up to 500 calls.

## 3. Support

### Open it

```swift
import ShotikSupport

Button("Help") { ShotikSupport.open() }
```

The widget is a system sheet with a conversation list, a thread, receipts (sending, sent, delivered, seen), a typing
indicator while the AI drafts or you type in Shotik, quick-reply chips, "Talk to a person", and photos and screenshots
as attachments. It supports light and dark, Dynamic Type, VoiceOver and RTL. Copy is English or Russian, picked from the
device locale. The widget's views are built on the first open, so nothing exists before then except the launcher.

It also covers retention and refunds (PROTOCOL.md §3.7-3.13). A consent line above the composer asks whether AI may draft
replies. Buttons under your replies show pending, done and failed. "Did this help?" appears once a conversation is resolved.
A "Something wrong? Write to us" chip shows after friction. The home rows are Subscription, Rate {app} and Delete my data.
Subscription leads to an honest cancel: one optional reason with Skip, "Cancel in App Store" on the same screen, then at
most one alternative of yours at equal weight. It also leads to a help-first refund screen with "Request a refund" in view.
"Subscribed by mistake" goes straight to the refund screen. Every element traces to a row in [REFS.md](REFS.md).

Add `.shotikSupportLauncher()` to a view for a floating button with the unread badge. For a badge on your own Help row:

```swift
struct HelpBadge: View {
    @StateObject private var badge = ShotikSupportBadge()
    var body: some View { if badge.unread > 0 { Text("\(badge.unread)") } }
}
```

### Brand it

```swift
RootView().shotikSupportSheet(SupportWidgetOptions(
    title: "Walkito",                          // header (default "Support" / "Поддержка")
    teamName: "Rahim",                         // label above your replies (default "Team" / "Команда")
    quickReplies: ["Billing", "Report a bug"], // chips on a new conversation
    theme: SupportTheme(accent: "#FF5A1F", radius: 18, font: "Inter-Regular", fontBold: "Inter-SemiBold"),
    locale: "ru",                              // default: the device locale; en is the fallback
    appName: "Walkito"                         // the "Rate Walkito" row (default "Rate the app")
))
```

`frictionChip: false` hides the friction chip, so you can place `ShotikSupportFrictionChip(options)` yourself (UIKit apps
host it in a `UIHostingController`).

| `SupportTheme` | Default | |
|---|---|---|
| `accent` | iOS blue | Your bubbles, the send button, the launcher, links |
| `onAccent` | `#FFFFFF` | Text and glyphs on the accent |
| `radius` | `18` | Bubble radius. The sheet, chips and field follow it |
| `font`, `fontBold` | system | Font names for regular and semibold text |
| `scheme` | system | Force `.light` or `.dark` |
| `light`, `dark` | | `ShotikColors` overrides: `bg raised line text sub faint danger ok warn backdrop` |

### Deep link

Add a URL scheme to your target (Info → URL Types, for example `myapp`). Then `myapp://support` opens the chat over
the current screen, from push taps too. `.shotikSupportSheet()` handles it through `onOpenURL`. If your app handles
URLs itself, pass `handleLinks: false` and call `ShotikSupport.handle(url:)` first in your handler (it returns
`true` when the URL was for Support). UIKit apps call it from `scene(_:openURLContexts:)`.

### Identify after sign-in

```swift
ShotikSupport.identify(userId: user.id, name: user.name, email: user.email, attributes: ["plan": "pro"])
ShotikAnalytics.identify(user.id, traits: ["plan": "pro"])
// sign-out: a new anonymous id for Support and Analytics
Shotik.reset()
```

Anonymous users get a persisted id. When they sign in, their chats move to the signed-in user. Every identify sends the
device context: platform, OS version, model, app version and build, locale and time zone.

### Push

```swift
func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    ShotikSupport.setPushToken(deviceToken: deviceToken)
}
```

SwiftUI apps get this callback through `@UIApplicationDelegateAdaptor`. Another provider's token string works too:
`ShotikSupport.setPushToken(token, platform: "ios")`, and `nil` clears it. Every founder or AI reply is recorded as a
push-ready event (`GET /v1/support/events`) with the user's token and a preview.

### Your own chat UI

Link only `ShotikSupport`. `ShotikSupport.observe { state in … }` delivers `SupportState` on the main queue
(conversations, messages, unread, typing, status). `send`, `retry`, `handoff`, `markRead` and `receiptOf` do the
rest. `SupportClient` is the platform-free core and is what the tests drive.

## 4. Support API

| | |
|---|---|
| `Shotik.configure(appKey:serverUrl:)` | Starts every linked module. `ShotikSupport.configure` and `ShotikAnalytics.configure` do the same |
| `ShotikSupport.identify(userId:name:email:attributes:)`, `Shotik.reset()` | Signed-in user, sign-out |
| `ShotikSupport.setPushToken(deviceToken:)`, `setPushToken(_:platform:)` | APNs token (as hex) or any token string; `nil` clears it |
| `ShotikSupport.open(_ conversationId:)`, `close()`, `select(_:)` | Show or hide the widget, pick a conversation |
| `ShotikSupport.state.status` | `idle · identifying · connecting · live · offline · error` |
| `ShotikSupport.send(_:conversationId:attachments:)` | Optimistic and queued while offline. Without an id it starts a new conversation |
| `ShotikSupport.retry(_ localId:)` | Resend a message marked `.failed` |
| `ShotikSupport.handoff(_:)` | "Talk to a person": the conversation goes to your Needs-human list and the AI stops answering it |
| `ShotikSupport.observe(_:)` | State on the main queue; the first call delivers the current state |
| `receiptOf(_:in:conversation:offline:)` | `sending · queued · failed · sent · delivered · seen` for the user's messages |
| `ShotikImage.attachment(from:)` | A JPEG `LocalAttachment` (max 2048 px) from image data, for your own picker |
| `ShotikSupport.configure(appKey:serverUrl:options:)` | `SupportOptions(aiConsent:appStoreId:storeKitSubscription:onAction:openUrl:requestReview:analytics:)`. Hooks run on main; nil ones use the StoreKit built-ins (Manage subscriptions, `AppStore.sync`, offer code sheet, refund request, `SubscriptionStoreView` for `change_plan` on iOS 17+, `AppStore.requestReview`). `storeKitSubscription` (default `false`) reads the subscription from StoreKit 2 |
| `ShotikSupport.setAiConsent(_:)` | AI-drafted replies allowed (`true`) or person only (`false`); `state.aiConsent` is `nil` until the user picks |
| `ShotikSupport.setSubscription(_:)` | `SupportSubscription(status:product:period:price:renewsAt:expiresAt:trialEndsAt:willRenew:store:)` from your billing, shown to you next to the chat; `nil` for none |
| `ShotikSupport.runAction(_:conversationId:_:)` | Runs a button under a message (`message.actions`): `onAction`, else the store link. Reports `done · cancelled · failed` to you |
| `ShotikSupport.canRun(_:value:)` | Whether an action can run here: your `onAction` runs every kind; the built-ins run the store kinds, and `write_review` needs `appStoreId`. The widget shows only the rows that can run |
| `ShotikSupport.track(_:_:conversationId:)` | Widget events: `cancelStarted`, `cancelReason`, `offerShown`, `offerAccepted`, `cancelContinued`, `refundHelp`, `refundRequested` |
| `ShotikSupport.reviewMoment(_:)` | A success moment; asks for a review only when your review rules pass. Never call it from a button |
| `ShotikSupport.friction(_:)`, `openFriction()`, `dismissFriction()` | A failed purchase, rage tap or repeated error shows `state.friction` ("Something wrong? Write to us"), once per session |
| `ShotikSupport.rate(_:score:comment:)` | "Did this help?" on a resolved conversation: `1` or `-1`; `Conversation.csat` keeps it |
| `ShotikSupport.askForOffer(_:)` | The user took the save offer for a cancel reason (`state.widget.offers`, a label only, never the code): a new conversation that goes to you, not the AI. Your reply sends the code or the plan change |
| `await ShotikSupport.deleteMyData()` | Delete my data (Apple 5.1.1(v), GDPR): wipes the device at once (conversations, queue, ids, AI consent, review ledger, push token) and the install's analytics (`options.analytics`, else ShotikAnalytics), then has the server erase the install. `.pending` while offline: the request waits on the device and retries with backoff, after a restart too |

## 5. Analytics

Linking `ShotikAnalytics` and calling `Shotik.configure` is all it takes. Events are batched and uploaded at most
once every 10 seconds while the app is active, and once more when it goes to the background. Uploads are retried
with backoff while offline, and the queue survives restarts.

### 5.1 What is captured automatically

| Signal | How |
|---|---|
| Sessions, open, close | Scene and application notifications. A new session starts after 30 minutes away |
| Screens and time on screen | The top view controller after each transition, named by `.shotikScreen()`, the navigation title, or the class |
| Taps, dead taps, rage taps | One passive gesture recognizer per window (`cancelsTouchesInView = false`, it never recognizes). On touch end it only queues the point, the time, the current screen and the `.shotikTag` under the finger; the element is resolved right after. **UIKit:** automatic, from the hit-test chain: the control's `accessibilityIdentifier` (sent as `id` and as `#id` on `el`), its label and class. **SwiftUI:** the tap, its position, screen and rage are automatic, but the element is only named where you add `.shotikTag` (see 5.3); without it the tap is `el: "View"` with no label and no id, and it is never called dead. Taps in the Support widget count on a "Support" screen |
| Scroll depth | Sampled from the scroll view under a drag when the finger lifts |
| Gestures (`gesture`) | The same recognizer follows each touch to its last finger: a still press over 0.5 s is `long`, a move with no scroll view on its axis a `swipe` (fast) or `pan`, two fingers a `pinch` with its scale. Deltas and durations only, never a position |
| Settled scrolls (`scroll`) | A drag on a `UIScrollView` (SwiftUI's `ScrollView` and `List` included) is read once its offset settles after the momentum: offset, content and visible length, `hz: 1` for horizontal ones and the page of a paging one |
| Replay | Keyframe and diff wireframes of the key window after screen changes, taps, gestures, settled scrolls and state changes (at most one walk per second, never while a finger is down; the diff is built off the main thread). Boxes only: text is a bar, images and web views boxes, inputs, secure fields and masked views one box with nothing inside read. Sampled sessions (`snapshots`) upload as they go; every other session keeps the last 30 s in memory (at most 1 MB) and uploads it only after a rage tap, a dead or unresponsive tap, a failed request right after a tap, an error or a crash (saved and sent on the next launch). A 403 from the server stops replay until the next launch |
| SDK cost | Every `close` carries `perf`: p95 ms of the touch handling, the replay capture and the UI-state walk, and the replay and event bytes uploaded |
| Stalls, slow screens | A background watchdog pings the main queue every 500 ms |
| Crashes | `NSSetUncaughtExceptionHandler`, chained to the previous handler |
| Tap response (`resp`) | Milliseconds from a tap to the next screen change or request start, within 1.5 s. A rage burst where every tap got a response is not rage |
| Failed and slow requests (`net`) | A `URLProtocol` the SDK registers for `URLSession.shared`: status ≥ 400, network errors and calls over 3 s, as method, host, a templated path (`/users/:id`), status and duration. No bodies, headers, query strings or credentials; requests to your Shotik server are skipped. Sessions with their own configuration are not seen |
| UI state (`state`) | A walk of the key window's interactive UIKit views about 0.4 s after a tap (never while a finger is down, at most once per second), hashed into 8 hex characters, so one screen with several steps (a pager, a multi-step paywall) splits into steps. A changed state also counts as the tap's response. SwiftUI counts where UIKit views back it |
| Fields (`field`) | The begin, change and end editing notifications of `UITextField` and `UITextView`: time focused, an edit count (none for secure fields) and whether the field holds text. Never the text or its length |
| Purchases | StoreKit 2 `Transaction.updates` and a scan of `Transaction.all` on foreground. Subscription renewals are `done` with `renew: 1` (revenue, not a new purchase), the first paid period after a trial adds `conv: 1`, and every `done` carries the store's purchase time as `at`. `trial` comes from the bought transaction's offer |
| Release | `sdk` (`swift/<version>`), `tzo` (UTC offset in minutes) and `dev: 1` in Debug builds, next to the app version and build |
| Wireframes | A view hierarchy walk on the sampled sessions, encoded off the main thread |

**Limits of swizzle-free capture.** Scroll depth and settled scrolls start from a drag, so programmatic scrolling is not
tracked at all. Replay sees SwiftUI only through the UIKit views it is made of (scroll views, lists, platform views, colored
backgrounds); content SwiftUI draws in layers alone doesn't appear. Screens are checked after touches end and on scene
activation, so a screen pushed by code without a touch is named on the next touch. Use `.shotikScreen()` or
`ShotikAnalytics.screen` for exact names. Swift runtime traps (`fatalError`, force unwraps) are not Objective-C
exceptions, so they stay with your crash reporter.

### 5.2 Screen names

```swift
PaywallView().shotikScreen("Paywall")   // SwiftUI; wins over automatic names
ShotikAnalytics.screen("Paywall")       // anywhere
```

### 5.3 Element ids in SwiftUI

SwiftUI keeps its accessibility tree empty unless VoiceOver, another assistive technology or UI-test automation is
running, and there is no public API to make it vend the elements. That's why PostHog asks for `.postHogLabel`, and why
Amplitude and PostHog autocapture element interactions only in UIKit. So SwiftUI tap targets get their id from a tag:

```swift
Button("Continue") { next() }
    .shotikTag("continue", label: "Continue")   // el "Tag#continue", id "continue", label "Continue"
```

Tag your CTAs, paywall plans and buttons, onboarding steps and the Help row. The tag adds a passive background marker
(no hit testing, hidden from VoiceOver), and the frames are read at touch time, so scrolling, sheets and navigation need
nothing extra. When tags overlap, the one in the front-most layer wins (a sheet over the screen), then the smallest.
Labels are your own text, so never put personal data in them. `accessibilityIdentifier` alone isn't enough in SwiftUI:
it only reaches the SDK while an assistive technology is running.

### 5.4 Masking

Inputs never send their value. Taps on text fields and secure fields carry `input: 1` and no label, and wireframes draw
them as empty boxes. Taps inside a mask or on a secure field also leave out their position (`x`, `y`, `nx`, `ny`). Labels
follow the `labels` option: by default a button sends its own accessibility label or its `accessibilityIdentifier` as
words (`startTrial` → "Start trial"), never its visible text. A UIKit label equal to the element's own text counts as
text. Labels, error messages, custom event names and string props are redacted on the device (emails, phone numbers,
ids, tokens, long numbers and query strings). To hide anything else from tap labels, wireframes and replay:

```swift
BalanceView().shotikMask()   // SwiftUI
cardView.shotikMasked = true // UIKit, on any view
```

Masking is on by default and can't be turned off: no option unmasks inputs, and replay never reads text from any view,
masked or not. **What replay collects**, for the App Store privacy label (Product Interaction, not linked to the user,
analytics): screen layouts as boxes (kind, position, size, background color, corner radius), the screen name, scroll
offsets, gesture kinds with distances, and the session and install ids. Never text, input values, images, web content
or touch positions. The server keeps replay 30 days unless an insight cites the session.

### 5.5 Custom events

```swift
ShotikAnalytics.track("Plan selected", ["plan": "annual", "step": 3])
ShotikAnalytics.error(error)   // a handled error, with the top stack frames
```

Custom props and identify traits whose key contains `email`, `phone`, `name`, `token`, `password` or `address` are
dropped on the device (with a console line in Debug builds), so `plan_name` is dropped too: call it `plan`. String values
are redacted. Still, never put personal data in props (names, emails, free text the user typed).

### 5.6 Purchases

Purchases made through StoreKit 2 are recorded without any code. To also record the start and the cancel, wrap the
purchase call:

```swift
let result = try await ShotikAnalytics.purchase(product: product) { try await product.purchase() }
```

For another store or RevenueCat, use `ShotikAnalytics.purchase(product: "pro.annual", status: .done, price: 49.99, currency: "USD")`.

### 5.7 Consent

```swift
Shotik.configure(ShotikConfig(appKey: "spk_…", serverUrl: url, consent: .pending)) // hold events on the device
ShotikAnalytics.optIn()    // .granted: upload what was held
ShotikAnalytics.optOut()   // .denied: drop the queue and record nothing
```

The choice is persisted, so later launches can omit `consent`. Support is not affected by analytics consent.

For a user's data deletion request, `await ShotikAnalytics.forget()` drops what is still on the device (queue,
wireframes, replay, a crash-saved replay), has the server delete everything recorded for the install and starts over as
a new anonymous install. It returns `false` when the server can't be reached and keeps the id, so call it again to retry.
Consent doesn't gate it.

## 6. Performance and size

| Budget (PROTOCOL.md §8) | Measured |
|---|---|
| `configure` on main < 5 ms cold, < 1 ms typical | 0.0006 ms median, 0.0019 ms p95, 0.025 ms first call (20 calls, macOS test run). The sample logs it on device |
| Tap handler on main < 0.1 ms p95 | Measured in the sample app (Settings → Tap handler p95); not measured on a device yet |
| Binary: Core + Analytics < 400 KB, everything < 900 KB (arm64, release, stripped) | Stripped file delta over the no-SDK sample: Core + Analytics +354,136 B (345.8 KiB), everything +925,240 B (903.6 KiB). Section bytes without 16 KiB segment padding: 291.4 KiB and 798.9 KiB |

Release builds of the SDK use `-Osize`. Core and Support also drop reflection metadata. The sample app in `Sample/`
has three targets built from the same screens (everything, Core + Analytics, and no SDK), so the size report is a
plain difference. It logs `[shotik-sample] configure_ms=…` and a `Shotik.configure` signpost on launch.

## Troubleshooting

- **Status stays `offline`.** The device can't reach `serverUrl`. The simulator reaches the Mac at
  `http://127.0.0.1:<port>`, but a device needs the Mac's LAN address (`http://192.168.x.x:<port>`) or an HTTPS
  deployment. Check with `curl <serverUrl>/health`.
- **Plain `http://` fails on a device.** App Transport Security blocks it. Use HTTPS, or for development only add
  `NSAppTransportSecurity → NSAllowsLocalNetworking = YES` (LAN and `.local` hosts) or an exception domain for your
  Mac. Don't ship `NSAllowsArbitraryLoads`.
- **Status is `error` with "unknown app key".** The key doesn't belong to this server. Create it again in Shotik.
- **`myapp://support` does nothing.** The URL scheme is missing from the target's URL Types, or the root view has no
  `.shotikSupportSheet()` (UIKit: no `ShotikSupportWidget.install()`, or `handle(url:)` is not called).
- **The widget never opens.** `.shotikSupportSheet()` must sit on a view that is on screen. Put it on the root view
  of the `WindowGroup`, not on a screen inside a navigation stack.
- **No analytics events.** Check that `ShotikAnalytics` is linked into the app target, not only imported somewhere:
  Core finds modules by class name at configure time. Pass `debug: true` to print every event. Consent `.pending`
  or `.denied` also holds uploads.
- **Screens are named after classes such as `UIHostingController<…>`.** SwiftUI screens need `.shotikScreen("Name")`
  or a navigation title.
- **Messages sit at "Sending".** While offline, or while the server is unreachable or answers 5xx/429, they show
  "Will send when you're back online" (clock) and the header counts them; they go out on their own once the server is
  reachable. Only a 4xx answer shows "Not sent · Retry".
- **App Store privacy questions.** The privacy manifest ships in ShotikCore. Xcode merges it into the app's privacy
  report (Product → Archive → Generate Privacy Report).

## Tests

```sh
cd sdk/swift && swift test
```

The suite covers every conformance case in PROTOCOL.md §9 with a manual clock, a fake transport and fake sockets. That
includes the packed wire example byte for byte, the outbox, backoff, the 4003 re-identify, receipts, typing, consent and
the network budget. WidgetFlowTests mirrors server/test/support-widget.test.ts: the cancel flow, the subscription row,
CSAT, action states and the en/ru copy. The replay privacy gate (no typed value in any replay frame or upload) and the mask flag tests
need UIKit, so they run only on an iOS simulator destination (`xcodebuild test`), not under `swift test` on macOS. The live test runs against a real Shotik server when `SHOTIK_LIVE_URL`, `SHOTIK_LIVE_KEY` and
`SHOTIK_LIVE_TOKEN` are set:

```sh
SHOTIK_LIVE_URL=http://127.0.0.1:4590 SHOTIK_LIVE_KEY=spk_… SHOTIK_LIVE_TOKEN=… swift test --filter LiveTests
```
