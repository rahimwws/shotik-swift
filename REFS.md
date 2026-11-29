# Support widget (Swift): references

The SwiftUI widget in `Sources/ShotikSupportUI` is a port of the React Native widget, element for element. The sheet,
header, list, bubbles, receipts, typing dots, chips, composer, attachments and launcher follow the rows in
[../react-native/REFS.md](../react-native/REFS.md) (sizes, colours and motion tokens as in `Theme.swift`'s `Motion`).
The v1.1 elements below are copied from that file row for row, with the same refs and authors. Each one is drawn in
`Screens.swift`, `Thread.swift` and `Parts.swift`, and nothing here is drawn without a row.

Swift differences that change no decision: "hitSlop to 44" is the pill drawn at its height inside a 44 pt tappable frame;
"native driver" is a SwiftUI `TimelineView`; the reveal is `Motion.reveal` (200 ms on the bubble curve, y 6 → 0), and
under Reduce Motion it fades only.

## Protocol v1.1 elements (§3.7-3.13)

Searched through the marked MCP (search_explore) and the Mobbin MCP (search_screens). None of the marked motion refs below
has a motion analysis on marked (static posters only), so their timing reuses this file's existing tokens, as noted.

| Element | Decision | Ref | Author | Motion |
|---|---|---|---|---|
| AI consent line | Raised banner above the composer (radius − 4, 12×10 padding): one 13/18 line, then "Only a person" and "Allow" as two identical 32 pt outlined pills at the end (hitSlop to 44). Hidden once state.aiConsent is not null | https://marked.dev/ref/01ebeda4-ce03-50af-85ca-804271e95cd2 ("Issue created" banner over the composer with its pill button) + https://mobbin.com/screens/b39a216d-dea7-4857-9563-3d25c31a1529 (chatbot notice inside the chat) | Kevin @keviduk; DoorDash | Reveal: 200 ms fade + y 6 → 0 (chips token); Reduce Motion: fade only |
| Action buttons under a message | Up to 3 outlined 34 pt pills under a founder or AI bubble (same pill as quick replies, 6 apart), label 15, a trailing state mark | https://mobbin.com/screens/84f71518-4225-42a7-894d-9415d1c1f779 (outlined action inside the assistant answer) | Muse | — |
| Action pending → done / failed | While running: a 16×3 track with a 6 pt bar sliding; then a Hugeicons tick in ok, or an alert mark in danger with a danger-tinted outline (tap again to retry); cancelled goes back to idle | https://marked.dev/ref/dee68144-60c3-5b5a-b5a1-2157af6f602d (button loads, then lands on a check) | withAnimation @withAnimationUI | bar: 900 ms ease-in-out loop (typing-dots period), translateX 0 → 10 → 0, native driver; Reduce Motion: static bar |
| Friction chip | Non-modal pill at the bottom centre (above the launcher when it shows): page fill, hairline, soft shadow, 44 tall, radius 22, text 15 opens support, 32 pt raised close circle ("Not now") | https://marked.dev/ref/77f37af3-693a-5111-8286-8f0b79fa7846 (small feedback pill) + https://marked.dev/ref/d2671762-c195-5e5b-ab6d-999c016769a1 (toast with its own close) | Max Podgorski @maximepodgorski; Elia @eliakuratli | Reveal: 200 ms fade + y 6 → 0; Reduce Motion: fade only |
| CSAT prompt | Centred 12 sub "Did this help?" with two outlined 34 pt pills, thumb glyph + Yes / No, at the end of a resolved thread | https://mobbin.com/screens/d9e7cad9-2a29-4fef-91c4-d270abe6fba4 ("Was this helpful?" 👍 Yes 👎 No) + https://mobbin.com/screens/e2f1e5cc-ff6f-4bcc-9a4d-fadb97e0758f (thumbs after an AI support chat) | Wolt; AllTrails | Reveal |
| CSAT comment after 👎 | One-line field in the composer's shape (radius + 4, 32 pt accent send), "What went wrong? (optional)" | https://mobbin.com/screens/460424b9-d3ed-465a-b353-dd49f8ea4c3a (thumbs + "Add some feedback…" field) | WHOOP | — |
| CSAT thanks | Centred 12 sub system line "Thanks for the feedback" | https://mobbin.com/screens/d42c6e48-b2ac-46e0-9181-d3d59f6a8241 ("You rated the chat as good") | AllTrails | Reveal |
| Home rows (Subscription, Rate {app}) | Grouped card (1 pt line, radius − 4) at the top of the list and under the starter chips: Subscription row = 12 sub label, plan 15/600, "price · Renews date" 13 sub, chevron; "Rate {app}" row opens write_review | https://mobbin.com/screens/3bced168-cb15-41cf-a072-4921b674f1ca ("Subscription details · Annual" row) + https://mobbin.com/screens/2875c5df-450d-4ee8-8b58-6affb421b00e (settings rows with chevrons) | Headspace | — |
| Subscription screen | Title 20/600, a summary card (plan 17/600, price and date 13 sub), then rows: Manage subscription, Restore purchases, Redeem code (each only when the host can run it), Request a refund, Cancel subscription in danger text | https://mobbin.com/screens/52559370-febf-42af-b123-cd4209c83fc6 (current plan, renews date, red "Cancel subscription") + https://mobbin.com/screens/83edcde1-3c47-43ea-bff3-6af53b8d6c0b (grouped label/value rows) + https://mobbin.com/screens/43f40246-83dd-4187-b6fa-10b7cae2936c (Manage plan rows) | AllTrails; Stardust; Citi Bike | — |
| Cancel reason | "Why are you cancelling?", five outlined 48 pt rows (radius − 4, 8 apart); a tap picks and moves on; Skip and "Cancel in App Store" (Google Play on Android) as an equal pair under them | https://mobbin.com/screens/bd9aeca7-e1bc-4814-afaa-7bbde1cbfe7c (outlined reason rows) + https://mobbin.com/screens/1c9bdd40-86bb-4859-88c0-485b4ca57a74 ("manage and cancel in Apple App Store") | Ro; Lifesum | — |
| One alternative | "Another option", the founder's offer label and "Continue to cancel" as two identical 46 pt raised pills stacked full width; no countdown, no loss copy | https://mobbin.com/screens/c995f167-095b-40b4-b8e1-13e2a3c54cc1 (offer with "Continue with cancellation" at the same size) + https://marked.dev/ref/b904b978-ee85-5383-8cad-cc8110cb5ac0 (equal confirm / cancel pair) | Headspace; Nitish Khagwal @nitishkmrk | pressed: fill → line colour |
| Refund, help first | Title, one 14 sub line, rows Restore purchases and Chat with us, then "Request a refund" right under them (no scrolling needed) | https://mobbin.com/screens/d9e7cad9-2a29-4fef-91c4-d270abe6fba4 (help first with "Chat with a person") + https://mobbin.com/screens/117b73f4-e5e1-421d-96ec-933ccd5f220d ("I want to request a refund") | Wolt; talabat | — |
| Delete my data row (§3.13) | Always the last home row, in danger text, in the same grouped card as Subscription and Rate | https://mobbin.com/screens/3bced168-cb15-41cf-a072-4921b674f1ca ("Delete Account" as the last account row) + https://mobbin.com/screens/52559370-febf-42af-b123-cd4209c83fc6 (destructive row in red text) | Headspace; AllTrails | — |
| Delete confirm | Inline screen inside the sheet, not a system alert: 56 pt danger circle with a white trash glyph, the §3.13 question centred 20/600, then Cancel (raised) and Delete (danger fill, white text) side by side at the bottom, 46 pt each | https://mobbin.com/screens/56b93f16-76b3-40f6-af0d-65199c9ddf0b (in-sheet remove confirm: red trash circle, centred title, Cancel + red Remove) + https://mobbin.com/screens/1b5cc64d-5331-4869-929b-cbb080b2754c (trash mark, "cannot be undone", red delete with Cancel) | Phantom; Insight Timer | Reveal 200 ms fade + y 6 → 0; while deleting, Delete shows the sliding bar and Cancel dims |
| Data deleted | 56 pt ok circle with a white tick, "Your data is deleted." centred 20/600, one Close pill | https://mobbin.com/screens/cef31531-5241-40fd-96f1-b5129eb516cc (tick in a circle, "Your account has been deleted", one Done) + https://mobbin.com/screens/febe3fc7-b449-4911-b081-3c748bb26608 (tick ring, "has been deleted") | Fresha; WHOOP | Reveal |
| Deletion pending (offline) | Same layout with a raised circle and the clock glyph: "We'll finish deleting when you're back online.", one Close | https://mobbin.com/screens/667f7173-0607-4605-8562-549082d27666 ("Your deletion request has been received", finishes later) | Shop | Reveal |

## Glyphs (SF Symbols)

The Swift SDK uses SF Symbols, so it adds no font or asset. Each one stands in for the Hugeicons glyph that the React Native
widget draws for the same row.

| SF Symbol | Hugeicons glyph (React Native) | Used for |
|---|---|---|
| chevron.backward | ArrowLeft01Icon | Back to the list, or the previous step of the cancel flow |
| xmark | Cancel01Icon | Close the sheet; the friction chip's "Not now"; remove a pending attachment |
| arrow.up | ArrowUp02Icon | Send; send the CSAT comment |
| plus | PlusSignIcon | Attach; New message |
| clock | Clock01Icon | Queued receipt; deletion pending |
| diamond.fill | SparklesIcon | AI author mark and AI avatar |
| ellipsis.bubble.fill | BubbleChatIcon | Floating launcher |
| chevron.forward | ArrowRight01Icon | Row chevron (mirrored in RTL) |
| checkmark | Tick02Icon | Action done; data deleted |
| exclamationmark.circle | AlertCircleIcon | Action failed |
| hand.thumbsup / hand.thumbsdown | ThumbsUpIcon / ThumbsDownIcon | CSAT Yes / No |
| trash | Delete02Icon | Delete my data confirm |
