# The price in the App Store

Fotos is sold once in the App Store: no tips, no donations, no subscriptions and no in-app purchases. The price is **4.99 US$** (or 5.00, if App Store Connect offers it). The owner
may change it, or start free (all decided on 2 January 2027). The aim is to cover what it costs to publish the app, not to earn from it. The build for signer apps stays free and keeps
its donation button. Apple's rules were read on 1 and 2 January 2027; read them again before submitting. Nothing here is legal advice.

## Paid download, not an unlock inside the app

The price is on the app itself (App Store Connect, Pricing and Availability).

- Nothing to build: no StoreKit, no locked features, nothing to restore.
- There is no trial and no free edition beside it: Apple takes no demos or trial versions in the App Store (guideline 2.2).
- If it is ever changed to an unlock inside the app, those who already paid can be recognised (`AppTransaction.originalAppVersion`; in TestFlight it always says 1.0).

## Starting free

- The price can be changed at any time, without a new version. Who got the app free [keeps it and its updates](https://developer.apple.com/forums/thread/687999); only new people pay.
- The Paid Apps Agreement, bank and tax details are needed only before a price is set.
- The store pages and the website's texts are written so that they stay true while the price is zero.

## What only the owner can do

- [ ] Before setting a price: sign the **Paid Apps Agreement** and enter bank and tax details.
- [ ] Before setting a price: enrol in the [Small Business Program](https://developer.apple.com/app-store/small-business-program/), so that Apple keeps 15% instead of the standard share.
- [ ] Set the price. At 4.99 US$ about 4.24 US$ arrive per copy before taxes, so about 25 to 30 new buyers a year cover the membership of 99 US$. Buyers pay once, the membership is paid
      every year.
- [ ] Keep Apple's standard licence agreement (don't upload an own one). The Terms of Use on the website apply beside it.
- [ ] Decide the trader status for the EU. Apple counts a paid app as one sign of a trader, and also says that a hobbyist who doesn't mean to commercialise it may not be one. A
      trader's address (a P.O. box with proof is possible), phone number and mail address are shown on the app's page in the EU.
- [ ] Ask Drime for the written approval ([review.md](review.md)) and say that the app is sold.

## Good to know

- **TestFlight stays free.** Apple doesn't allow asking anything for it (guideline 2.2).
- **Whoever installed the app with a signer app pays like anybody else** when moving to the App Store version. Promo codes give single people a free download.
- **Refunds are Apple's**, at [reportaproblem.apple.com](https://reportaproblem.apple.com). The developer can't give them.
- No price in the app's name, subtitle, screenshots or previews (guideline 2.3.7). The app and its texts must not lead to a donation page.
- The website and README say "Free". That stays true for the version for signer apps; what they say about the App Store changes once the app is there (#280).

## Google Play

Not decided. An app that was once free on Google Play [can't be made paid](https://support.google.com/googleplay/android-developer/answer/6334373) under the same package name, so the
price is decided before the first release there. A new personal developer account also has to run a [closed test](https://support.google.com/googleplay/android-developer/answer/14151465)
before it may publish. Fotos for Android is built on Immich and stays under the AGPL-3.0: it may be sold, but whoever gets it may copy and change it.

## The source code

The app can stay readable and nothing more: `LICENSE` is "all rights reserved" and allows reading. GitHub's own terms let others view and fork a public repository on GitHub.
Versions up to 1.2 stay under the GPL-3.0.

**Open: the server for AI assistants says two things.** `LICENSE`, `worker/README.md` and `worker/package.json` reserve all rights, but `worker/LICENSE` is still the GPL-3.0, and
`worker/scripts/app-bundle.mjs` still writes a GPL-3.0 notice into `Resources/agent-server.js`, which the app ships. Fotos for Android copied that file on 26 December 2026, when
everything here was under the GPL. That copy is fine: the GPL-3.0 may be combined with the AGPL-3.0 (section 13), and what was given under it can't be taken back.

Proposed: leave the server (`worker/` and `Resources/agent-server.js`) under the GPL-3.0 and say so in `LICENSE` and the READMEs. Nothing changes until the owner has decided.

## Before the app goes to the App Store

**Replace the sentence search model** (#282, the owner does it). Apple's page for the weights of MobileCLIP-S0 shows a licence for
[research only](https://huggingface.co/apple/MobileCLIP-S0/blob/main/LICENSE). This holds for a free app too.
