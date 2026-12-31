# From the developer account to TestFlight

`.github/workflows/store.yml` builds, looks into the build, has Apple sign it and sends it. It never sends by itself: only when the owner starts it with the word "upload".
Without a developer account it can only do the first two, which it does whenever something about it changes.

## 1. Account

Join the [Apple Developer Program](https://developer.apple.com/programs/enroll/). The legal name is shown as the seller. Accept the agreements in
[App Store Connect](https://appstoreconnect.apple.com) under Business; the Paid Apps Agreement is needed only for tips.

## 2. Register the IDs, on the first day

Under [Identifiers](https://developer.apple.com/account/resources/identifiers/list), exactly these. **They can't be changed: everybody's data belongs to them.**

1. App Groups: `group.org.homeroll.drime`
2. App IDs, each with the capability App Groups and that group chosen:
   `org.homeroll.drime`, `org.homeroll.drime.share`, `org.homeroll.drime.widget`

Signer apps register IDs in the accounts of whoever signs. If one of these is taken, stop here: it needs a decision before anything else is done.

## 3. The app in App Store Connect

Apps, +, New App: iOS, English, bundle ID `org.homeroll.drime`, SKU `fotos`. The name can still be changed before the first release.

## 4. Key and secrets

1. App Store Connect, Users and Access, Integrations, App Store Connect API, Team Keys: a new key with the role **Admin**. (Apple makes certificate and profiles in the cloud
   only for that role.) Download the `.p8` file; it is offered once.
2. GitHub, this repository, Settings, Environments, New environment **`app-store`**. Tick Required reviewers and enter yourself, and allow only the branch `main`.
3. In this environment, not in the repository's general secrets:

| Secret | What |
|---|---|
| `TEAM_ID` | ten characters, under Membership details |
| `ASC_KEY_ID` | the key's ID |
| `ASC_ISSUER_ID` | above the list of keys |
| `ASC_KEY` | the whole text of the `.p8` file |

Never put them anywhere else, not in an issue or a log either. If one gets out: revoke the key in App Store Connect and make a new one.

## 5. Send a build

Actions, App Store build, Run workflow, branch `main`, type `upload`, then approve it. About an hour later it is under TestFlight. The number is
`<CURRENT_PROJECT_VERSION>.<number of the run>`, so each is higher than the last. `FotosBeta` and the version come from `project.yml` as for the IPA.

- Internal testers (people in App Store Connect) get it without a review.
- External testers need the texts in [review.md](review.md) and a short review of the first build.
- **A build ends after 90 days.** Send a new one well before; put a reminder at 60 days.

If the app group is lost while signing, the script stops before anything is sent. Then step 2 is not complete.

## 6. Moving from the IPA

iOS puts no app over one with another signature. The IPA has to be deleted, and its data goes with it.

1. Make the public link in TestFlight, put it into `AppInfo.testFlight` (`App/FotosApp.swift`) and publish that as the last IPA. The page **Move to TestFlight** then appears in the menu.
2. The page saves settings, captions, favorites, album folders, smart albums, pins and, if wanted, people with corrections in the person's Drime
   ([devices-format.md](../devices-format.md), section 6).
3. The build from TestFlight offers "Continue from …" when it asks about the backup, takes the old folder over, and uploads nothing twice.

What has to be made again: previews, the analysis on iOS 27, the consents, connections to AI services and assistants, and the pictures behind AI edits (the edited photos themselves
stay; an AI edit can no longer be changed step by step).

**Try it first on a device that isn't needed.** Some signer apps change the app's ID; then both apps can lie side by side, and the old one can be deleted afterwards.

- [ ] photos, albums, hidden photos, freed photos and captions as before
- [ ] names and corrections of people after the analysis (iOS 27 and iOS 26)
- [ ] settings, pins, album folders, smart albums
- [ ] the backup says that nothing is left to upload, and Drime's space hasn't grown

## 7. Running on TestFlight

What to keep up while the app is on TestFlight, however long that is ([Apple's page](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/), read on 31 December 2026):

| | Internal testers | External testers |
|---|---|---|
| Who | people with access in App Store Connect | anybody with an invitation or the public link |
| How many | 100 | 10,000 |
| Review by Apple | no | the first build, later ones if a lot changed, by the same guidelines as in the App Store |

- **Every build stops after 90 days.** Send a new one every two months, also when nothing changed. If one runs out, the app no longer opens; its data stays on the device and in Drime,
  and the next build goes on with it. Nobody should delete the app meanwhile.
- **The membership** in the Developer Program is paid each year. When it ends, so do the builds.
- **Tips bring no money here**: Apple doesn't charge testers. As long as the products aren't made in App Store Connect the app shows no Support button, and the Paid Apps Agreement isn't needed.
- **Not needed for TestFlight alone**: the store's pictures, description, keywords, age rating, countries and trader status ([listing.md](listing.md)), and the tips.
- **Needed for external testers**: the demo accounts, Drime's approval, the texts in [review.md](review.md) and the privacy policy.
