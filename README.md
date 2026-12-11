# Encore SDK for iOS

[![Swift Version](https://img.shields.io/badge/Swift-5.5+-orange.svg)](https://swift.org)
[![Platform](https://img.shields.io/badge/Platform-iOS%2014.0+-lightgrey.svg)](https://developer.apple.com/ios/)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A lightweight, non-invasive SDK for presenting targeted retention offers and managing promotional entitlements in iOS apps.

---

## Overview

Encore helps you reduce churn by presenting personalized retention offers (free trials, discounts, credits) at critical moments like cancellation flows or feature paywalls. The SDK provides:

- ✅ **SwiftUI-native** presentation methods
- ✅ **Automatic user ID generation** - zero boilerplate
- ✅ **Real-time entitlement tracking** with Combine publishers
- ✅ **Type-safe attributes** for personalized targeting
- ✅ **Crash-safe design** - SDK errors never crash your app
- ✅ **Robust error handling** with comprehensive error types

---

## Components

Tell Encore where a gift button and a claim reminder sit; Encore decides the look, what happens
after a claim, and counts views and taps.

```swift
import Encore

Encore.shared.identify(userId: user.uid)

GiftsButton(placement: "talk_milestone")

ClaimReminder(placement: "discover_reminder")
    .headline("60 min talking today!")
```

- **Text:** `.headline(_:)`, `.subheadline(_:)` and `.cta(_:)` set your own copy over the look's
  (UIKit: the `headline`, `subheadline` and `cta` properties). A blank value keeps the look's text.
- **Sheet text:** `.sheetHeadline(_:)` and `.sheetSubheadline(_:)` set the headline and subheadline of
  the sheet a tap opens (UIKit and `EncoreClaim`: the `sheetHeadline` and `sheetSubheadline` properties; `Encore.claim(...)` takes both too).
  `.headline(_:)` styles only the component and never reaches the sheet.
- **Colours:** pass `appearance:` to style the component; the sheet it opens takes only its `accentColor` and that accent's `onAccentColor`.
- **Width:** a look keeps its design width on wide screens, centred; `alignment:` moves it to the
  leading or trailing edge, in your app's layout direction.
- **Opening by itself:** Encore may test a look that opens the sheet once by itself. Pass
  `autoOpen: .off` to forbid it.
- **Your app's state:** `GiftsButton(...).hostState(.locked(progress: 0.5))` keeps a gift locked
  until something in your app happens: a tap opens nothing and the look hints. Pass steps instead
  with `.locked(completed: 3, of: 4)`. Switch to `.ready`
  (then `.done`) to let it open (UIKit: the `hostState` property). It is in no request; events
  carry its status, never the progress.
- **When it draws nothing:** `.onShowingChange { showing in ... }` tells you whether a look is
  drawn, so you can draw your own view in its place (UIKit: the `onShowingChange` property).
- **Popups and the slot (2.8.0):** Encore may draw a look over the screen instead of in its slot. The
  slot is then 0 pt; after the popup closes it shows its inline look, stays empty, or had the card
  under the popup all along, as Encore set the look's slot rules. Give the slot no fixed height.
- **Gift days:** the Gifts Button sends the device's local date with every request (`localDate`), and
  Encore keeps the user's gift day count to pick the day's design. Nothing is counted on the device.

### Your own view

When the components don't fit your design, draw your own and let Encore drive it:

```swift
@StateObject private var claim = Encore.claim(placement: "streak")

var body: some View {
    switch claim.state {
    case .gifts(let gifts), .thanks(let gifts): MyGiftButton(count: gifts.offerCount).encoreClaim(claim)
    case .reminder(let reminder): MyReminder(reminder).encoreClaim(claim)
    case .hidden: EmptyView()
    }
}
```

What it shows after a claim or a completion is set by Encore per placement, like a look. UIKit
views attach with `let unbind = claim.bind(view)` (call `unbind()` when the view goes).

Only need to show or hide one entry? Put the placement on it. Encore draws it only while there is
something to open, takes the tap, and the entry takes no space otherwise. Use a plain view, not a
`Button`: a control with its own tap action competes with the modifier for the tap.

```swift
MyGiftRow().encoreClaim(placement: "streak")
```

Opening the sheet from your own flow instead (the end of a level, a menu item)? Ask once, as you decide:

```swift
let reward = Encore.placement("level_end").useCase(.rewardUsers)
if await reward.hasOffers() { await reward.show() }
```

A button that stays on screen should use `Encore.claim`: it checks again when the app returns to the
foreground or the user's attributes change, and a tap on expired offers checks before it opens.
`hasOffers()` on a placement answers once.

### Offer rows in your screen

Draw the offers of the user's reward sheet as rows in your own screen (iOS 17 and later; earlier
versions draw nothing). A list stays a list and a grid stays a grid, in the variant's own look:

```swift
ScrollView {
    MySettings()
    EncoreOfferRows(placement: "rewards_tab")
        .onResult { outcome in /* .claimed, .openedSheet, or .failed when the search fails */ }
}
```

- **Size:** 3 rows and 40% of the next by default; `.maxVisibleRows(2.5)` shows half of the third
  (a fraction is clamped to 0.3 to 0.6), and `.maxHeight(_:)` caps the scrolling rows in points. Rows that fit take
  their full height and do not scroll.
- **Overflow:** `.overflow(.scroll)` (default) scrolls inside and hands the drag to your page at the
  ends. `.seeAll(.expandInPlace)` or `.seeAll(.openSheet)` cut after the whole rows and add a
  "See all (N)" row. `.grow` takes the full height and lets your page scroll.
- **Look:** `.rowContainer(.transparent)` drops each row's card so the rows sit on your background;
  pass `.hostBackground(_:)` and rows whose text would read under 4.5:1 on it keep their card.
  `.colorScheme(_:)` overrides the scheme. A grid can draw as one row of cards: `.gridStyle(.carousel)`.
- **Taps:** a row taps as it does in the sheet. When rows select and a button claims, a tap selects
  the row and claims it, or opens the sheet if the variant's button moves to another screen.
- **UIKit:** `EncoreOfferRowsView(placement:)` with `configure { $0.maxVisibleRows(2) }`, `onResult` and
  `onHeightChange`; its intrinsic height follows the rows.
- **No offers:** the view is 0 pt tall.
- **Behind a dropdown:** `.display(.dropdown(header: .default))` draws one line (the title, the offer
  count and a chevron) and keeps the rows closed until it is tapped; `.headerTitle(_:)` sets the
  title (default "Offers") and `.initiallyExpanded()` starts it open. To open it from your own
  control, pass a binding and drop our header:

  ```swift
  @State private var open = false

  Button(open ? "Hide perks" : "Show perks") { open.toggle() }
  EncoreOfferRows(placement: "rewards_tab", expanded: $open)
      .display(.dropdown(header: .none))
  ```

  In UIKit, set `display` through `configure`, then drive `expanded` and read `onExpandedChange`; the
  height callback fires on each open and close, so a table calls `performBatchUpdates`. Closed rows
  count no impressions. The default, `.inline`, always shows the rows and ignores `expanded`.
- **Users:** after `identify()` or `reset()` the rows drop the last user's offers and load the new user's. Rows
  mounted before `configure()` load once it runs.

---

## Privacy

The SDK ships `PrivacyInfo.xcprivacy` in every distribution (SwiftPM, XCFramework, CocoaPods).
Xcode folds it into your app's privacy report when you archive.

**The manifest lists what the SDK *can* collect. Your App Store label only needs what your
integration actually sends.** Out of the box that is a random per-install identifier, offer and
app-lifecycle events, and purchase links. Everything else arrives only when you pass it.

| If your integration | Declare |
|:--|:--|
| Any use of the SDK | Identifiers > Device ID; Usage Data > Product Interaction; Usage Data > Advertising Data |
| Leaves `transactionLinking` on (default) | Purchases > Purchase History |
| Calls `identify()` / `setUserAttributes()` | Identifiers > User ID, plus the attribute types you pass (email, name, phone, address, location, age) |

Data the SDK collects on its own is declared **not linked to the user**: it carries a random
per-install identifier and, when `transactionLinking` is on, Apple's app-account identifier,
neither of which tells us anything about the person. Data you pass through `identify()` is
declared linked, because you supplied the identity. Offer surfaces and the attributes used to
pick offers also carry Apple's **Third-Party Advertising** purpose, since the offers come from
third-party brands. That purpose is not tracking: see below.

Four things worth knowing before you fill the label in:

- **`transactionLinking: false`** stops the StoreKit history scan, the transaction-chain
  uploads, and the read of Apple's app transaction id: no copy is stored, and events carry no
  `app_account_id`. NCL cohorts then hash the user id. While it is on, the linked purchases
  include purchases made outside Encore (organic, renewals, restores), because lift measurement
  needs the control group. With the flag off and no Encore IAP offers, omit Purchase History
  from your label. If you run Encore IAP offers through your purchase controller, the funnel
  events still carry the product id and its listed price.
- **`reset()`** clears the user id, attributes and cached entitlements on device. When linking
  is on, it does not clear Apple's app transaction identifier, which is Apple-Account-scoped and
  survives reinstall by design.
- **`UserAttributes.age`** is whole years, 0 to 120; any other value is dropped with a warning.
  If you hold only a range, pass its lowest end (`13-17` is 13). **`dateOfBirth`** is kept on
  the device and sent only as the whole-year age it gives that day, the lower one if `age` is set too.
- **`UserAttributes.custom`** is free-form, so the SDK cannot classify it. Whatever you put
  there, declare under the matching Apple data type.
- **Nothing is used for tracking.** `NSPrivacyTracking` is `false`, there are no tracking
  domains, and the SDK never reads the advertising identifier, so no ATT prompt is required.

The SDK's only required-reason API is `UserDefaults` (reason `CA92.1`, its own container).

---

## Support

- **Documentation**: [docs.encore.com/ios](https://docs.encorekit.com)
- **Email**: sdk-bot@encorekit.com


