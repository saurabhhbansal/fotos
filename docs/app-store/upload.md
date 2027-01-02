# From the developer account to TestFlight

`.github/workflows/store.yml` builds, looks into the build, has Apple sign it and sends it. It never sends by itself: only when the owner starts it with the word "upload".
Without a developer account it can only do the first two, which it does whenever something about it changes.

## 1. Account

Join the [Apple Developer Program](https://developer.apple.com/programs/enroll/). The legal name is shown as the seller. Accept the agreements in
[App Store Connect](https://appstoreconnect.apple.com) under Business. The Paid Apps Agreement is not needed for TestFlight, only before the app is sold
([price.md](price.md)).

## 2. Register the IDs, on the first day

Under [Identifiers](https://developer.apple.com/account/resources/identifiers/list), exactly these. **They can't be changed: everybody's data belongs to them.**

1. App Groups: `group.dev.saurabhbansal.fotos`
2. App IDs, each with the capability App Groups and that group chosen:
   `dev.saurabhbansal.fotos`, `dev.saurabhbansal.fotos.share`, `dev.saurabhbansal.fotos.widget`

Not `org.homeroll.drime`: that is the app people have from a signer app ([new-app-id.md](../new-app-id.md)). If one of the new IDs is taken, stop here: it needs a decision before anything else is done.

## 3. The app in App Store Connect

Apps, +, New App: iOS, English, bundle ID `dev.saurabhbansal.fotos`, SKU `fotos`. The name can still be changed before the first release.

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

## 6. Moving from the old app

The app from TestFlight has a new ID, so it lies beside the old one. Everything goes over once, with an export in the old app and an import in the new one: [new-app-id.md](../new-app-id.md).

1. Try it with the list there, on a real iPhone.
2. Make the public link in TestFlight, put it into `AppInfo.newApp` (`App/FotosApp.swift`) and publish that as the last IPA, **with the old ID**. **Move to the New App** then appears in everybody's menu.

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
- **Nothing is paid for TestFlight**, and nothing may be asked for it. The Paid Apps Agreement isn't needed yet.
- **Not needed for TestFlight alone**: the store's pictures, description, keywords, age rating, countries and trader status ([listing.md](listing.md)), and the price ([price.md](price.md)).
- **Needed for external testers**: the demo accounts, Drime's approval, the texts in [review.md](review.md) and the privacy policy.
