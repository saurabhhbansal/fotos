# How People works, and how good it is

## Apple's People cannot be read by other apps

There is no public API for the people Photos has found, on iOS 26 or in the iOS 27 documentation:

- [`PHAssetCollectionSubtype`](https://developer.apple.com/documentation/photos/phassetcollectionsubtype) has no People album. `albumSyncedFaces` is only for Faces albums synced from an old Mac.
- `PHAsset` has no person, face or name property.
- The iPhone owner's own contact card (`unifiedMeContactWithKeys`) can only be read on macOS.

So the app follows the design Apple published ([Recognizing People in Photos](https://machinelearning.apple.com/research/recognizing-people-photos)) with its own code and an openly licensed face model.

| Apple's published method | Here |
| --- | --- |
| Faces and upper bodies found, unclear faces filtered | Faces in the whole picture (2560 px), then in four overlapping parts for groups, small faces or more bodies than faces. Blurred, tiny and covered faces are left out by the length of the model's vector. Bodies are only counted, **not used to recognise somebody from behind**. |
| Own face model | GhostFaceNetV1, SFace as fallback |
| Cautious first groups, then agglomerative clustering (median linkage) | Agglomerative clustering with average linkage (`FaceGrouping`), strongest pairs first, two faces of one photo never together |
| Several examples per person | Several "looks" per person (`PeopleClusterer.Look`) |
| Overnight on the charger | Same. On battery at most 300 photos a day get new face vectors |
| Names suggested from contacts | `ContactNaming`: contact photos are compared on the iPhone |

## The model

[GhostFaceNetV1 1.3-1](https://github.com/HamadYA/GhostFaceNets) (ArcFace), weights from the project's own release under the MIT licence, 4.1 million parameters, 8.5 MB as Core ML. The vector is the sum of the face's and its mirror image's (512 numbers). `scripts/face-model.py` downloads it with a fixed checksum and converts it.

It was trained on MS1MV3, photos of celebrities from the web, as other open models are. The MIT licence covers the weights; the photos behind them were never licensed one by one.

Looked at and not used: AuraFace (Apache-2.0, 261 MB, no better than SFace here), ArcFace R100 from the ONNX Zoo (as good, 30 times the size), AdaFace, EdgeFace and InsightFace's own weights (not for commercial use).

## Measured

3,571 faces from three public sets: LFW (everyday press photos), AgeDB (the same people decades apart) and CPLFW (turned heads). All pictures are of celebrities, some of whom are probably in the training data of **both** models. Read the numbers as a comparison between old and new, not as a promise for a family library. Relatives and small children are harder, and no such set was tested.

**Is it the same person?** Share of same-person pairs recognised when 1 in 1,000 pairs of strangers is mistaken:

| | SFace (before) | GhostFaceNet (now) |
| --- | --- | --- |
| LFW | 97.7 % | **98.7 %** |
| AgeDB | 75.2 % | **88.2 %** |
| CPLFW | 65.6 % | **75.9 %** |

**Grouping**, with the app's own `FaceStore` and `PeopleClusterer`. Precision: of all pairs put together, how many belong together. Recall: of all pairs that belong together, how many are. Largest album: share of a person's photos in their biggest album. The thresholds were chosen on other people than the first three rows; the last row contains those too.

| Set | | Precision | Recall | Largest album |
| --- | --- | --- | --- | --- |
| LFW | before | 99.3 % | 94.0 % | 95.2 % |
| | now | 99.3 % | **97.3 %** | **98.4 %** |
| AgeDB | before | 100 % | 62.1 % | 73.4 % |
| | now | 100 % | **86.9 %** | **92.2 %** |
| All three, photos arriving in batches | before | 99.7 % | 74.3 % | 77.6 % |
| | now | 99.7 % | **89.4 %** | **89.8 %** |
| All 3,571 faces, in batches | before | 99.6 % | 76.7 % | 76.1 % |
| | now | 99.5 % | **90.2 %** | **89.1 %** |

The gain is in completeness: fewer people split over several albums. Mistakes stayed as rare as before, not rarer: in the last row 9 of 1,984 grouped faces are with the wrong person, before it was 5 of 1,792. Most of the gain comes from the model. The new grouping with the old model reaches 75.7 % recall in the third row instead of 74.3 %.

**Small and bad pictures** (300 LFW faces, compared with the good picture of the same person): recognised 97 % at full size, 97 % at 40 px, 96 % at 28 px, 90 % at 20 px, 65 % at 14 px. Faces below 20 px are therefore not grouped. Strongly blurred: 46 %.

**Names from contacts** (109 people, one contact photo each, compared with their groups): 88 % got the right name, none a wrong one. When the right contact was taken away nobody was named after somebody else at the threshold used (0.42 and 0.08 ahead of the next contact); at 0.30 it would have been 0.7 %. Weaker matches are only asked: "Is this …?".

Not measured: how many faces Vision finds, and speed and battery on an iPhone. Both need a device.

### Measuring again

`VisionCheck/bench/bench.swift` describes its input and builds with `DetectedFace`, `FaceStore`, `FaceGrouping` and `PeopleClusterer`. `VisionCheck/clustering.swift` holds the pass/fail checks; both also run on Linux with stand-ins for Accelerate and SQLite's module map. `vision-check.yml` runs the checks and both face models on macOS.

## Contacts stay on the iPhone

Contact photos are read only after access to Contacts was allowed, compared on the iPhone and never uploaded. Their vectors are in `Application Support/Drime/contact-faces.json`, left out of iCloud backups. The analysis copy in Drime contains no contact identifiers and no automatic name nobody confirmed. A name that was typed or confirmed is in that copy, as before.

## Correction safety

Previously, automatic merging could move a manually confirmed face or skip a face that rejected the destination, then delete its source person anyway. The latter left a dangling ID, so the face was neither displayed correctly nor unassigned for the next run.

The new guard checks **all** stored faces before absorbing a group, including those outside the current library. It keeps the group intact if a member was manually assigned, a member rejected the destination, or deleting the source ID would invalidate a rejection elsewhere. This conservative rule can leave more duplicates for manual review. It does not repair old records, reset people, change thresholds or trigger reanalysis.

`VisionCheck/people.swift` exercises these conflicts and an ordinary successful merge with identical vectors. The old implementation failed the three correction checks. The updated code passed all 15 synthetic clustering and import checks in a temporary Linux Swift harness using in-memory SQLite and scalar substitutes for Accelerate. The [native macOS check](https://github.com/saurabhhbansal/homeroll-drime/actions/runs/48988103684) also passed using Accelerate, Vision and Core ML.

## How to decide

Use consented, locally labelled photos spanning different events, relatives, singletons, profiles, motion blur, varied appearances and multiple people per frame. Separate calibration and evaluation by identity. Keep crops and bursts together. Compare cold indexing, incremental batches, import and repeated runs with different orders. Keep media, vectors and identifiers out of public logs.

Measure detection precision and recall against labelled boxes, usable-vector yield, and the share of people with at least three visible photos who appear. For grouping, count correct same-person pairs divided by all grouped pairs (precision) and by all true same-person pairs (recall). Include missed and unassigned faces in end-to-end recall. Report splits, mixed groups, correction failures, runtime, peak memory and network bytes separately. Require zero lost corrections and dangling IDs in fixtures, then improve recall at equal or better held-out precision before rolling out.
