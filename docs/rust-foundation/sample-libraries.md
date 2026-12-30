# Test contacts, calendar events and photos

Use a trusted iOS Simulator test build to exercise permission changes, empty states and successful reads. The app receives deterministic, in-memory records through a subset of Contacts, EventKit and Photos. These samples use no personal data, external files or network services.

## Start a test

1. Follow the [client protocol](protocol.md) and launch with `offline: true` and `sample_libraries: true`. The CLI flags are `--offline --sample-libraries`. Opt in for each generation. The default is off.
2. Wait for interactive health. Check that control v2 `hello` reports `offline`, `sample_libraries` and `can_drive` as true, `fidelity.sample_libraries` as `partial` and the `sample_libraries` command exactly once.
3. Send `sample_libraries` with `{}` and an empty ticket. This owner or driver read returns counts for one snapshot of the app's current grants. It cannot show a prompt, set permissions or accept records.
4. Use the existing `permission` command with a fresh ticket for each change. For example, send `{"name":"photos","value":"limited"}` and trigger a new fetch in the app. Inspect both the counts and the app's UI.

An example response for full contact access, write-only calendar access and limited photo access follows.

```json
{"contacts":2,"calendar":0,"photos":1,"sequence":17}
```

`sequence` identifies this read. `calendar` counts events. The response excludes names, addresses, identifiers, event details and image bytes. Rust clients can call `Control::sample_libraries()` to obtain `appsim::SampleLibraries`.

| Permission | Undetermined or denied | Limited | Granted |
| --- | --- | --- | --- |
| `contacts` | Authorization error | Avery Stone | Avery Stone and Robin Vale |
| `calendar` | No events | No events | Garden walk and Sketch workshop |
| `photos` | No images | Landscape, 320 × 240 | Landscape and portrait, 240 × 320 |

A `photos-add` grant alone never enables reads. Limited calendar authorization means write-only access in EventKit. The sample calendar remains read-only under every grant. A new process needs a new opt-in even when the instance retains permission choices.

## API coverage

- **Contacts.** Enumerate with `CNContactStore` and `CNContactFetchRequest`, stop early, or fetch unified contacts by identifier or name. The detached records have stable identifiers, given and family names, synthetic email addresses and telephone numbers. Identifier and name predicates are supported. Other predicates return an invalid-predicate error. Key projection and user sort preferences are unmodeled.
- **Calendar.** Obtain the read-only calendar with `calendarsForEntityType:`. Build an EventKit predicate using start and end dates and optional calendars. Fetch or enumerate events whose intervals overlap the requested range. Garden walk begins at 10:00 UTC on January 20, 2027. Sketch workshop begins at 14:00 UTC on January 21, 2027. Each lasts one hour. The dates stay fixed when the app clock changes.
- **Photos.** Fetch images with `PHAsset` by media type, local identifiers or options. The result supports indexing and enumeration. Creation-date sorting and fetch limits work on the two records. `PHImageManager` draws a still thumbnail in memory or supplies the full generated PNG with upright orientation. Aspect fit and fill preserve the source proportions, cap resolution at the source dimensions and support cancellation. Async requests deliver once on the main queue. The preview uses no host photos.

New queries use the current simulated grant. An image request checks visibility again before delivery, including when the app retains an asset from an earlier result. Previously returned objects and pixels remain in app memory. Apps must refetch to refresh their lists.

## Limits and verification

The sample data is fixed and read-only. The adapters do not implement system pickers, account synchronization, reminders, recurring events, live change notifications, photo albums, video, cloud downloads or original media resources. Use the documented selectors in trusted test builds. The capability is partial and provides no assurance that other framework paths work.

Build the engine first, then run the neutral fixture from the repository root.

```sh
fixtures/SampleLibraries/build.sh
python3 -B tests/sample_libraries.py
```

The fixture checks for active adapters before opening any store. The test changes simulated grants, verifies range and name filters, reads the rendered thumbnail, cancels an asynchronous request and retries a cached selection after revocation. It also checks that a launch without opt-in stays inert.
