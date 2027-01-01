# The price in the App Store

Fotos is sold once in the App Store: no tips, no donations, no subscriptions and no in-app purchases (owner, 2 January 2027). The aim is to cover what it costs to publish the app, not
to earn from it. Apple's rules were read on 1 and 2 January 2027; read them again before submitting. Nothing here is legal advice.

## Paid download, not an unlock inside the app

Proposed, and what the rest of these pages assume: a price on the app itself (App Store Connect, Pricing and Availability).

- Nothing to build: no StoreKit, no locked features, nothing to restore.
- The other way, a free app with one in-app purchase, would allow a free trial. It needs a purchase page, a restore button, a check at every start and its own review.
- There is no trial and no free edition in the App Store this way: Apple takes no demos or trial versions there (guideline 2.2).
- If it is ever changed to an unlock, those who already paid keep everything (`AppTransaction.originalAppVersion`; in TestFlight it always says 1.0).

## What only the owner can do

- [ ] Sign the **Paid Apps Agreement** and enter bank and tax details. Without it the app can't be sold.
- [ ] Enrol in the [Small Business Program](https://developer.apple.com/app-store/small-business-program/): Apple then keeps 15% instead of the standard share.
- [ ] Choose the price. The membership is 99 US$ a year. At 2.99 US$ about 2.50 US$ arrive per copy before taxes, so about 40 to 50 new buyers a year cover it. Buyers pay once, the
      membership is paid every year.
- [ ] Keep Apple's standard licence agreement (don't upload an own one). The Terms of Use on the website apply beside it.
- [ ] Decide the trader status for the EU. Apple counts a paid app as one sign of a trader, and also says that a hobbyist who doesn't mean to commercialise it may not be one. A
      trader's address (a P.O. box with proof is possible), phone number and mail address are shown on the app's page in the EU.
- [ ] Ask Drime for the written approval ([review.md](review.md)) and say that the app is sold.

## Good to know

- **TestFlight stays free.** Apple doesn't allow asking anything for it (guideline 2.2).
- **Whoever installed the app with a signer app pays too** after moving to the App Store version. Promo codes give single people a free download.
- **Refunds are Apple's**, at [reportaproblem.apple.com](https://reportaproblem.apple.com). The developer can't give them.
- No price in the app's name, subtitle, screenshots or previews (guideline 2.3.7). The app and its texts must not lead to a donation page.
- The website and README say "Free". That is about the version for signer apps. They need other words if that version ever stops being free.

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

## To settle before the app is sold

**The licence of the sentence search model.** `scripts/clip-model.sh` takes Apple's Core ML version of MobileCLIP-S0, labelled `apple-ascl` on Hugging Face. The link behind that label
no longer leads to a text, and Apple's page for the original weights now shows a licence for [research only](https://huggingface.co/apple/MobileCLIP-S0/blob/main/LICENSE), which rules
out use in a commercial product. Either get Apple's word that the Core ML version may be sold, or use a model with a clear licence, or leave sentence search out of the store build.
