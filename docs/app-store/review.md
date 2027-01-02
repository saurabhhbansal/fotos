# For the reviewer and for testers

No passwords here: the repository is public. They are entered only in App Store Connect.

## To prepare

- [ ] **Demo account 1** at Drime, only for the review: about 60 free photos and videos with no recognisable people, some with a place, two hidden, a few Live Photos.
- [ ] **Demo account 2**: owns a shared album "Lake Weekend" with account 1 in it, with two likes and a comment.
- [ ] Sign in to both on a freshly erased iPhone, in another network than usual. Drime's sign-in can show a check for robots; if it does, give the reviewer an access token as well
      (setup, "Use an Access Token").
- [ ] **Drime's approval in writing**, for the app and for the optional server for assistants. Apple asks for it "upon request" (5.2.2). Attach it under App Review Information.
- [ ] A phone number and mail address where somebody answers during the review.
- [ ] The accounts stay as they are until the review is over, and the plan at Drime runs on.

## Notes for the review

> Fotos is a photo library for the iPhone and iPad. It shows the photos in Apple Photos and, if the person connects their own account at the storage service Drime (drime.cloud),
> backs them up there. It is a client for that account: the developer receives no photos or account data. Only a problem report the person sends themselves (About Fotos,
> Report a Problem, or the question after a crash) reaches the developer, as a mail passed on by the developer's website.
>
> WITHOUT AN ACCOUNT: tap "Not now" on the backup question. Library, albums, search, people, memories, editor, widgets and the share extension's page work with the photos on the device.
>
> WITH THE DEMO ACCOUNT: profile picture at the top right, Sign in with Drime. The password is in the sign-in fields of this page.
> 1. Backup: "Back Up to Drime". New photos follow in the background. iOS decides when; it also runs while charging.
> 2. Shared albums: Collections, Shared Albums, "Lake Weekend". Likes and comments are under the thumb. Report and Block: "…" beside a comment or an album.
> 3. Free Up Space: profile picture, Storage. It removes photos from the iPhone only after Drime has confirmed their checksum, and iOS asks before deleting.
> 4. Hidden: Collections, Hidden. Opens with Face ID or the passcode.
> 5. Delete Drime Account: profile picture, near the end. The account belongs to Drime; the page explains what is lost and opens Drime's own page for it.
>
> FULL ACCESS TO PHOTOS is asked for because the app is the person's photo library: it shows, sorts and backs up all of it. With selected photos it works with those.
>
> CONTACTS are optional and asked for only when naming people: the app compares contact pictures with the faces in the photos, on the device. Apple's contact picker gives one contact
> at a time and can't do that. The picker is used where one contact is enough. The address book is never sent anywhere.
>
> PEOPLE: no face is looked for before the person agrees on a page of its own. Saving people in their Drime is a second, separate switch.
>
> AI EDITING needs a key of the person's own from Google, OpenAI or OpenRouter. Before the first picture is sent, the app names the receiver and what is sent, and asks. Without a key
> Clean Up works on the device.
>
> AI ASSISTANTS let an assistant the person already uses read their library, on their own network or through a server in their own Cloudflare account. Off until they set it up; it can't be
> tried without such an account. Deleting always waits for the person in the app.
>
> PAYMENTS: at most the price of the app itself. No in-app purchases, no subscriptions, no donations.

Add what is new in this version, one line for each feature.

## TestFlight

**Beta description**

> Fotos shows all your photos in one library and backs them up to your own Drime account. Free up space on your iPhone, hide photos behind Face ID, share albums, and find people, places
> and text, all analyzed on your device. Backup and shared albums need an account at Drime. Everything else works without one.

**What to test**

> The first backup and backup in the background. Free Up Space. Search and People. Shared albums with a second account. If you come from the app you installed with a signer app: did settings,
> captions and names come along, and was nothing uploaded twice?

**Feedback address**: the address in About, Contact. **Privacy policy**: `https://fotos.saurabhbansal.dev/app/privacy/`
