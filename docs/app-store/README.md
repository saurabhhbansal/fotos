# TestFlight and the App Store

What is prepared, and what only the owner can do. Nothing here publishes anything by itself. Apple's rules were read on 29 and 31 December 2026; read them again before submitting.

| Page | What for |
|---|---|
| [upload.md](upload.md) | From the developer account to a build in TestFlight, step by step |
| [encryption.md](encryption.md) | The answer about encryption, and why |
| [privacy.md](privacy.md) | The answers under App Privacy, the same as in `PrivacyInfo.xcprivacy` and the privacy policy |
| [tips.md](tips.md) | The tips to set up in App Store Connect |
| [review.md](review.md) | Notes for the reviewer, demo accounts, texts for testers |
| [listing.md](listing.md) | The entry in the App Store, age questions, screenshots |

## Two builds from one code

| | IPA for signer apps (`build-ipa.sh`) | App Store build (`scripts/store-build.sh`) |
|---|---|---|
| Swift condition | none | `APPSTORE` (`FOTOS_STORE` in `project.yml`) |
| Look for a new version | yes, at GitHub | not compiled in |
| Support | opens the website | tips through the App Store, hidden until the App Store has them |
| Link to the source code in About | yes | no |
| Privacy policy | the page on the website | the same text on a plain page, `/app/privacy/` |
| Move to TestFlight | once `AppInfo.testFlight` has the link | takes over what was saved |

`scripts/check-store-build.sh` looks for the addresses that must not be in the finished App Store build, and that both builds say the same about encryption.

## Only the owner can do this

For TestFlight alone the name, trader status and tips can wait: [upload.md](upload.md), step 7.

- [ ] Join the Apple Developer Program and accept its agreements
- [ ] Register the App IDs and the app group early (upload.md, step 2)
- [x] Confirm the answer about encryption (encryption.md; confirmed on 31 December 2026)
- [ ] Make the two demo accounts at Drime, and get Drime's approval in writing (review.md)
- [ ] Declare the trader status for the EU, choose countries (listing.md)
- [ ] Put the pages `/app/privacy/` and `/app/support/` online before the first review, together with the next version (pull requests 2 and 3 in fotos-website)
- [ ] Confirm the name in the App Store, at most 30 characters (draft in listing.md), and reserve it in App Store Connect
- [ ] Put the TestFlight link into `AppInfo.testFlight`, so that the last IPA offers the move
- [ ] Try the move from IPA to TestFlight on a real iPhone (upload.md, step 6)
