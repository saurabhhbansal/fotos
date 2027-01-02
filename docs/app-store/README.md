# TestFlight and the App Store

What is prepared, and what only the owner can do. Nothing here publishes anything by itself. Apple's rules were read on 29 and 31 December 2026; read them again before submitting.

| Page | What for |
|---|---|
| [upload.md](upload.md) | From the developer account to a build in TestFlight, step by step |
| [encryption.md](encryption.md) | The answer about encryption, and why |
| [privacy.md](privacy.md) | The answers under App Privacy, the same as in `PrivacyInfo.xcprivacy` and the privacy policy |
| [price.md](price.md) | The one price in the App Store, and what it takes |
| [review.md](review.md) | Notes for the reviewer, demo accounts, texts for testers |
| [listing.md](listing.md) | The entry in the App Store, age questions, screenshots |

## Two builds from one code

| | IPA for signer apps (`build-ipa.sh`) | App Store build (`scripts/store-build.sh`) |
|---|---|---|
| Swift condition | none | `APPSTORE` (`FOTOS_STORE` in `project.yml`) |
| Look for a new version | yes, at GitHub | not compiled in |
| Support and price | free, Support opens the website | one price in the App Store, or free at the start ([price.md](price.md)); no donations and no tips |
| Link to the source code in About | yes | no |
| Privacy policy | the page on the website | the same text on a plain page, `/app/privacy/` |
| App ID | `org.homeroll.drime` (`--new-id`: the new one) | `dev.saurabhbansal.fotos` |
| Move to the new app | exports, once the new app is installed or `AppInfo.newApp` has the link | imports ([new-app-id.md](../new-app-id.md)) |

`scripts/check-store-build.sh` looks for the addresses that must not be in the finished App Store build, and that both builds say the same about encryption.

## Only the owner can do this

For TestFlight alone the name, trader status and price can wait: [upload.md](upload.md), step 7.

- [ ] Join the Apple Developer Program and accept its agreements
- [ ] Register the App IDs and the app group early (upload.md, step 2)
- [x] Confirm the answer about encryption (encryption.md; confirmed on 31 December 2026)
- [ ] Make the two demo accounts at Drime, and get Drime's approval in writing (review.md)
- [ ] Declare the trader status for the EU, choose countries (listing.md)
- [ ] Replace the sentence search model (#282). Before a price is set, sign the Paid Apps Agreement (price.md)
- [ ] Put the pages `/app/privacy/` and `/app/support/` online before the first review, together with the next version (pull requests 2 and 3 in fotos-website)
- [ ] Confirm the name in the App Store, at most 30 characters (draft in listing.md), and reserve it in App Store Connect
- [ ] Put the TestFlight link into `AppInfo.newApp`, so that the last IPA offers the move
- [ ] Try the move from the old app to the new one on a real iPhone (new-app-id.md)
- [ ] Before a store build lists pCloud or OneDrive: the marks shown for them are our own drawings that resemble theirs, made
      without their consent. Ask pCloud and Microsoft, or have the marks looked at again (the store build lists only Drime today)
