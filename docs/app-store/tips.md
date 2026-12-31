# Tips

`App/Collections/TipPage.swift`, only in the App Store build. The Support button in About appears once the App Store returns at least one of these products. A tip unlocks nothing,
nothing is remembered about it, and there is nothing to restore.

Set up in App Store Connect under the app, In-App Purchases, type **Consumable**. The product IDs have to be exactly these; they can't be used again after deleting one.

| Product ID | Reference name | Display name | Description | Price in the tests |
|---|---|---|---|---|
| `dev.saurabhbansal.fotos.tip.small` | Small tip | Small Tip | Supports the development | 0.99 |
| `dev.saurabhbansal.fotos.tip.medium` | Medium tip | Medium Tip | Supports the development | 2.99 |
| `dev.saurabhbansal.fotos.tip.large` | Large tip | Large Tip | Supports the development | 4.99 |
| `dev.saurabhbansal.fotos.tip.huge` | Huge tip | Huge Tip | Supports the development | 9.99 |

The prices are free to choose: the app shows what the App Store says.

- Sign the **Paid Apps Agreement** and enter bank and tax details first. Without it the products don't load, not even for the reviewer.
- Each product needs a screenshot for the review: the page Support (the test makes one, `store-tips`).
- The first products are sent to review **together with a version of the app**.
- Note for the reviewer: "Tips are under the profile picture, About Fotos, Support. They unlock nothing."
- In TestFlight they cost nothing. Nobody pays there, so nothing reaches the developer either. Try each size once, and one with Ask to Buy.

`UITests/StoreTests.swift` buys one with `UITests/Tips.storekit`, without the App Store.

## If Apple objects

The owner keeps the tips as long as Apple allows them (31 December 2026).

- Without a new build: in App Store Connect remove the four products from the version and from sale. The app asks the App Store for them and shows no Support button when it gets none.
  Take the line SUPPORT out of the notes for the reviewer, too.
- For good: delete `TipPage.swift`, `Tips.storekit` and what the compiler then names. Commit 8bfdbff did just that and was taken back; `git cherry-pick 8bfdbff` does it again.
