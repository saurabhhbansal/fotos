# App privacy

The answers for App Store Connect, App Privacy. `Resources/PrivacyInfo.xcprivacy` and the privacy policy say the same; change all three together.

**What counts.** Apple: data is collected when it leaves the device so that the developer *or a partner* can access it for longer than the request takes. The developer of Fotos
receives only what somebody sends themselves: a problem report (*Report a Problem*, or the question after a crash), or a mail. A report also holds an e-mail address if the
person typed one to get an answer. But Drime keeps the person's photos and can read them, and services the person connects receive what they are sent. Whether a person's own account at Drime is
a partner of the developer is not said in Apple's text. This table takes the careful side and names it.

**Tracking: no.** No advertising, no analytics, no identifiers for other companies.

| Apple's category | What | Where it goes | When |
|---|---|---|---|
| Photos or Videos | originals, edited versions, small copies for assistants | the person's Drime; the AI service or assistant they connect | after connecting Drime; for AI only when they start it |
| Email Address, Name | the account at Drime (read from it); addresses of people invited to an album | Drime | connecting Drime; inviting |
| User ID | the number of the Drime account, in the app's own files | the person's Drime | shared albums, moving to another install |
| Device ID | a random number for this device, made by the app, and the model and name of the device | the person's Drime | with the first look at the library |
| Other User Content | captions, album names, comments, labels and text found in pictures, settings saved for a move | the person's Drime; the assistant they connect | as they are written; settings only when they save them |
| Contacts | names and birthdays the person gave or confirmed for people | the person's Drime | only with "Keep People in Drime" or "Include People" |
| Precise Location | the place inside of photos | the person's Drime; assistants if allowed | part of the original files |
| Sensitive Info | places and numerical descriptions of faces, and who they belong to | the person's Drime | only with "Keep People in Drime" or, without the numbers, "Include People" |
| Customer Support | what somebody writes in a problem report or a mail, and a log they attach | the developer, by mail | only when they send it |
| Crash Data, Other Diagnostic Data | iOS' reports of crashes and freezes, how the app stands and its log, in a problem report | the developer: the website passes it on as a mail and keeps nothing | only when they tap Send |

For each: **linked to the person** yes, **used for tracking** no, purpose **App Functionality** only.

Not collected, because it stays on the device: Face ID, the address book, analysis without Drime, searches, and the log and iOS' crash reports unless the person sends them. What Apple itself collects
(crash reports of TestFlight, the purchase of the app) is Apple's and is described in the policy.

**Interfaces with a reason** (`NSPrivacyAccessedAPITypes`): the reasons stand beside them in the manifest. The free space of the iPhone is no longer in the list for assistants:
Apple's reason 85F4.1 doesn't let it leave the device.

Check before each submission: does a new feature send something that isn't here?
