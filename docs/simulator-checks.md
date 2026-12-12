# Photos regression walkthrough

Every branch push runs [Simulator smoke test](https://github.com/saurabhhbansal/homeroll-drime/actions/workflows/smoke.yml) on a fresh iOS 26 iPhone simulator. To repeat a run, choose **Run workflow** on GitHub or run the following from a checkout with GitHub CLI.

```sh
gh workflow run smoke.yml --ref "$(git branch --show-current)"
gh run list --workflow smoke.yml --limit 3
gh run watch RUN_ID --exit-status
gh run download RUN_ID --dir /tmp/photostest-RUN_ID
```

Use seeded media only. The simulator imports a synthetic 15-second portrait clip with a clock and colored end bands and generates a tall PNG. It places the PNG in the Drime originals cache without importing it into Photos. The simulated cloud item exists only in a debug simulator process launched for that test. No Drime account is used. CI keeps screenshots, a brief selection recording and the summary for 14 days. Review `selection.mp4` for the glass button transition and any overlap with the tabs. On failure, inspect the first failing assertion and the preceding screenshot before retrying.

## Checks for every iteration

| Area | Automated checks | Inspect in the screenshots |
| --- | --- | --- |
| Library and viewer | Enter and cancel selection. Open a grid cell and find Edit. | 2–4a. Check that Select changes into a single Close button, selection actions replace the tabs, and the original row comes back. Check the newest row, the transition from its tile, the ordinary photo at normal width and inline info. |
| PhotoKit editing | Wait for a rendered image. Apply Auto and confirm the viewer returns. | 5–7. Check the edit, save prompt and return to the same library position. |
| Bottom controls | Check short drags and bottom bounce. Scroll away, reverse a little, visit Years and Months, return to All, tap the compact Library button, then reselect Library on the tab bar. Check the collapsed and expanded states. | 7a–8b. Check one floating row with separate Search, no stacked controls and no overlap with the last row. |
| Search and People | Run analysis. Tap Search once, type without tapping the field, search for text and a receipt, open Collections and record the person count. | 9–11. Confirm a receipt result and a person tile with the four matching portraits. Check the back path and keyboard. |
| Private albums | Launch with Hidden and Recently Deleted pinned. Check that the gate initially conceals all content, tap View Album to simulate successful authentication, then inspect both albums. The test double is compiled only for debug simulator builds. | 10a. Check that Recently Deleted distinguishes Apple Photos recovery from Drime Trash. Disconnected accounts must have no restore action. |
| Portrait video | Open a local video and check both colored ends in the rendered frame. | 12–12a. Check aspect ratio, unobstructed playback controls and the transition to playback without controls. |
| Tall Drime photo | Tap twice and check controls hide and return. Measure the two colored ends in all three screenshots. Exercise 160 layout cases using the production geometry. | 13–13b. Both colored ends should be visible, fit should expand on tap and restore without cropping. |
| Drime editing | Render the simulated cloud image, apply Auto and return to the viewer after saving. | 14–14a. Check orientation and the save-as-copy notice. |
| File sharing | Cancel a slow simulated transfer, then reopen Share and compare the staged PNG with the original byte for byte. No recipient is selected. Unit checks cover concurrent transfer fractions, duplicate completions, cancellation and late updates. | 14b–15. Check the centered glass dialog, partial circular fill, Cancel button and the subsequent system activity sheet. |
| Hidden state | Hide the simulated Drime photo, relaunch and open Hidden. Confirm the photo stays concealed until simulated authentication. Open the photo and unhide it. | 16–16a. Check the photo survives relaunch inside Hidden and disappears from that album after unhiding. |

The [live Drime check](../.github/workflows/drime-live.yml) separately verifies transfer progress and a round trip through Trash. Only the synthetic upload made by that run may be restored. Confirm the same ID returns to the temporary folder, the bytes match, the active video was excluded from Trash and the test folder was moved to Trash.

The geometry, scrolling and progress tests also run on Linux or macOS with Swift installed. On Swift 6.1 Linux use `-use-ld=lld` if the default linker cannot resolve the Observation runtime.

```sh
swiftc App/Viewer/ViewerFit.swift App/Library/LibraryScrollState.swift App/Core/ShareProgress.swift scripts/check-viewer.swift -o /tmp/check-viewer
/tmp/check-viewer
```

## Device and network checks

Use disposable test media. Record device, iOS version, commit and result. Mark untested cases explicitly.

- Test a local photo, an iCloud-optimized photo, a Drime-only photo and a backed-up edited photo after Free Up Space. Compare **Save to Files** exports against the corresponding current and unedited versions. For a byte comparison keep the current format and include captions and location. Check location and caption removal separately.
- Try large videos, mixed selections, two items with the same name and a cancelled share. Confirm that cancelling leaves Recently Shared unchanged. Verify an offline video proxy is never exported in place of the full file.
- Open Edit from a saved preview while offline. Verify an unavailable original leaves adjustments on screen when saving fails. Reconnect, save and check full resolution. Verify in-place local edits can revert and cloud edits create a separate photo.
- Check zoom, swiping between media of different shapes, rotation, short libraries, VoiceOver and Reduce Motion. Check Search, selection and Collections reordering hide the library controls when appropriate.

- Check long captions and selection counts on the smallest supported iPhone, in German and English, at larger text sizes. Check selection and cancellation while scrolled, and tap Search from the compact controls. The field should accept typing immediately.
- Hide and unhide a disposable local photo, a freed photo and a Drime-only photo. Relaunch, verify Library, album covers, Search, Memories and People exclude hidden items, then cancel authentication and background the viewer. Check Apple Photos when iOS withholds its Hidden album. Drime visibility is local to this installation.
- Decline an iPhone deletion, disconnect Drime and simulate an interrupted deletion. Check that the app keeps unconfirmed records, never claims a failed operation succeeded and never trashes a file after a declined prompt. Use only test media. Check recovery separately on each service.
- Check People corrections after a second analysis and after sync. Follow the [People quality study](people-quality.md) for cases that need a consented, labelled library.

## Growing the suite

For each new bug, add its starting state, gesture, expected result and evidence to the table or device list. Add a deterministic assertion in `UITests/SmokeTests.swift` when fixtures can reproduce it. Keep the failing input and the fixed behavior in later runs. Compare screenshots with the last passing commit and link the run in the change summary.
