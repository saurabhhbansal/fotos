# The entry in the App Store

A draft. Every sentence was checked against what the app does on 31 December 2026; check it again with the version that is submitted. No prices, no names of other companies' products
in name, subtitle or keywords (2.3.7).

| Field | Text |
|---|---|
| Name (30) | Fotos: Cloud Viewer & Backup *(draft; "Fotos: Multicloud Backup" once there are several clouds)* |
| Subtitle (30) | Keep all photos, free up space |
| Category | Photo & Video, second: Utilities |
| Keywords (100) | gallery,album,storage,picture,widget,memories,editor,hide,face,search,shared,cleaner,video,timeline |
| Support | `https://fotos.saurabhbansal.dev/app/support/` |
| Marketing address | *leave empty:* the website is about the version for signer apps |
| Privacy policy | `https://fotos.saurabhbansal.dev/app/privacy/` |
| Copyright | year and legal name |

**Promotional text (170)**

> Back up every photo to your own Drime account and free up space on your iPhone, with everything still in one library. Analyzed on your device.

**Description**

> Fotos backs up your photos to your own Drime storage, frees up space on your iPhone, and shows what is on the device and in the cloud in one library.
>
> BACK UP
> Photos and videos go to your Drime account in full quality, also in the background. Choose which albums, and whether only on Wi-Fi or while charging.
>
> FREE UP SPACE
> Remove what is safely backed up from your iPhone. Drime confirms each file first, and the photos stay in your library.
>
> FIND EVERYTHING
> Search for things, places and text in pictures. Group people if you like. It is worked out on your device.
>
> HIDE
> Hidden photos leave Apple Photos and open only with Face ID or your passcode.
>
> SHARE
> Albums with friends and family, with likes and comments. Report and block are built in.
>
> EDIT
> Light, color, crop, portrait light, and Clean Up on your device. Edits can be undone.
>
> WIDGETS AND SHARING FROM OTHER APPS
> Put your photos and the state of your backup on your Home Screen. From the share sheet of any app, send pictures and videos to Fotos, and they are backed up.
>
> GOOD TO KNOW
> Backup, freeing up space and shared albums need an account at Drime, a storage service of another company. AI editing needs your own key from an AI service. AI assistants need an
> assistant, and on the go a Cloudflare account of your own. Everything else works without an account.
> Files at Drime are not end-to-end encrypted.
> Fotos is made by one developer and has nothing to do with Apple or Drime.

## Age questions

| Question | Answer |
|---|---|
| Violence, sexual content, drugs, gambling, horror, medical | None |
| Unrestricted web access | No |
| User-generated content | **Yes**: shared albums, seen by the people invited or who have the link |
| Messaging and chat | **Yes**: comments under photos in shared albums |
| Advertising | No |
| Parental controls, age assurance | No |
| Made for Kids | No |

Apple works out the rating from it.

## Trader status, countries

With tips the app earns something, and the EU wants to know whether the developer acts as a trader. A trader's address, phone number and mail address are shown in the EU.
**The owner decides this**; it is not needed for TestFlight alone. Countries: all, unless there is a reason not to.

## Screenshots

Real pictures of the app, made by `.github/workflows/screenshots.yml` ("Run workflow"): free photos, no prices, no other platforms. App Store Connect scales the largest size
down to the others.

| Device | Pixels |
|---|---|
| iPhone, 6.9 inch | 1320 × 2868 |
| iPad, 13 inch | 2064 × 2752 |

The trial of 31 December 2026 gave library, photo, editor and collections. Library and editor are good as they are; on the iPad the fourth picture shows the years. Collections looks empty without albums, so give it some with invented names
before the final pictures (`UITests/StoreScreenshots.swift`), or leave that picture out.

First in the entry comes a picture of the backup or of the freed space, then the library.

Before using them: does each show the version that is submitted? No people without their consent, no real names or addresses in them.
