# TraceScoutMobile

TraceScoutMobile records sessions in native iOS apps: screens, events and, when
you turn them on, masked pictures and touches. The package uses Swift tools 5.9,
targets iOS 13 and macOS 11 or later, and has no external package dependencies.

This is a beta. Test it with your own app before you ship it.

## Install with Xcode

1. Open your project and choose **File > Add Package Dependencies**.
2. Enter `https://github.com/Hananc86/tracescout-ios` in the search field.
3. Select **Exact Version** and enter `0.1.0-beta.3`.
4. Add the `TraceScoutMobile` library to your app target.

## Install with Swift Package Manager

In `Package.swift`, add this entry to the package's `dependencies` array.

```swift
.package(url: "https://github.com/Hananc86/tracescout-ios", exact: "0.1.0-beta.3")
```

Add the library to your app target's `dependencies` array.

```swift
.product(name: "TraceScoutMobile", package: "tracescout-ios")
```

## Record and upload

After the user agrees, call `let replay = try Replay(projectID: "<PROJECT_ID>", ingestKey: "<INGEST_KEY>")`
once at launch. Replace the placeholders with your project UUID and its mobile
ingest key. Keep `replay` for the life of the app. This example records a custom
event and stores events in Application Support until your app runs an upload pass.

```swift
import Foundation
import TraceScoutMobile

struct Replay {
    let queue: DurableEventQueue
    let pipeline: UploadPipeline

    init(projectID: String, ingestKey: String,
         baseURL: URL = URL(string: "https://api.tracescout.com")!) throws {
        let config = try TraceScoutConfig(projectId: projectID, appEventCapture: true)
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        let file = support.appendingPathComponent("replay-\(config.projectId).queue")
        queue = DurableEventQueue(url: file)
        let target = UploadTarget(baseURL: baseURL, projectId: config.projectId,
                                  ingestKey: ingestKey)
        pipeline = UploadPipeline(queue: queue, target: target, poster: URLSessionChunkPoster())
        TraceScout.start(config, sink: DurableQueueEventSink(queue: queue))
        TraceScout.recordCustomEvent("app_opened")
    }

    func uploadOnce() -> UploadPipeline.PassResult {
        pipeline.drainOnce()
    }
}
```

Run `let pass = replay.uploadOnce()` on a serial background queue after startup,
periodically while active and when connectivity returns. The call blocks.
Wait at least `pass.backoffMillis` milliseconds before retrying. For a successful
pass, check `pass.outcome?.ack?.committed == true` and `pass.removed > 0` before
draining the next batch. Stop on an empty queue. Keep each project's queue
separate. Pass `DurableQueueEventSink` to `start` directly. If you wrap it in a
sink of your own, conform to `GovernedEventSink`, or pictures and touches are
not sent.

## Full capture

The default mode is `.metadataOnly` and all six flags below default to `false`.
To opt into all six and allow pictures, replace the configuration line
in `Replay` with `let config = try fullCaptureConfig(projectID: projectID)`.

```swift
func fullCaptureConfig(projectID: String) throws -> TraceScoutConfig {
    try TraceScoutConfig(projectId: projectID, captureMode: .semanticWithFrames,
                         interactionCapture: true, networkCapture: true,
                         incidentCapture: true, appEventCapture: true,
                         performanceCapture: true, fatalCrashCapture: true)
}
```

Enable only what your users agree to. These flags allow recording through the
corresponding calls. Your app still reports each touch, network request, error
and performance sample, and calls `TraceScout.captureHierarchy` and
`TraceScout.captureVisualFrame` for each screen on iOS. Fatal crash reporting
requires both incident and fatal crash capture.

Touches and network requests also need the server's permission. The package asks
the server for your project. Until the answer is yes, they are refused and not
kept. If the server says no or does not answer, nothing of this kind is recorded.

## Pictures

With `.semanticWithFrames`, `TraceScout.captureVisualFrame` masks the picture on
the device, keeps it beside the queue file, and `drainOnce()` sends it in the
background after the event that names it.

- Nothing is sent between your `drainOnce()` calls after a picture upload fails.
  Keep calling it while `TraceScout.governedDomain(for: queue).pictureReport.waiting`
  is above zero. The same report counts lost pictures by reason.
- At most 120 pictures or 16 MB wait per queue, and the oldest go first. A
  picture is dropped after 100 attempts or seven days.
- In a picture, the mask of a view also covers everything inside it. If only a
  few labels are marked `ts-allow`, the whole picture is one solid colour. To
  show a screen, mark its root view `ts-allow` too, and every view between the
  root and the part you want to show. Text, images and fields inside stay masked
  until you mark them.
- A picture is left out when the package cannot be sure that its masks cover
  everything, for example during some animations.
- A password, code or card field is covered by a block that is larger than the
  field. Its size never depends on the text. When the text is wider than the
  field, or is set to the right, most pictures of that screen are left out.
- If you give `UploadPipeline` your own `poster` to pin or proxy requests, pass
  `picturePoster` as well. Without it pictures use the built-in transport.

## Privacy

Text, images and input fields are masked by default. Mark a `UIView` through its
`accessibilityIdentifier`. Separate several marks with spaces.

| Mark | Effect |
| --- | --- |
| `ts-allow` | Shows this view. It does not apply to the views inside it. |
| `ts-block` | Shows a solid block in place of this view and everything in it. |
| `ts-never-record` | Withholds this view and everything in it. |
| `ts-position-safe` | Allows the position of a touch on this view to be sent. |

- **Passwords, codes and payment cards.** Set `textContentType` on every field
  that takes a password, a new password, a one-time code or card data. Such a
  field, and any field with `isSecureTextEntry`, stays withheld even if it is
  marked `ts-allow`, also after a "show password" button. A field that declares
  none of these cannot be recognised. It is masked only until you allow it.
  Do not put `ts-allow` on a label or any other view that shows such a value.
- **Replaced fields.** If a "show password" button swaps the secure field for a
  new plain one, as is common in SwiftUI, set `textContentType` on both.
- **Whole screens.** Call `TraceScout.markNeverRecord(screenId:)` after `start`
  and before the screen appears. No picture, structure or touch of that screen is recorded.
- **SwiftUI.** Everything SwiftUI draws is masked and `ts-allow` has no effect
  there. Use `traceScoutPrivacy(.block)` or `traceScoutPrivacy(.neverRecord)` to
  hide more.

## Touches

Report a touch with `recordTap`, `recordTouch` or `recordSwipe`. Give the point
in the coordinate space of the view you pass, for example
`recognizer.location(in: view)`.

- A position is sent only for a view that declares `ts-position-safe` itself. It
  is sent as a point in the window. For any other view the touch is recorded
  without a position, wherever the point is.
- For a view that declares `ts-position-safe`, a tap outside the view is refused.
  A finger that leaves the view sends no position for the rest of that gesture.
- A touch on an input field, in a system window, on a screen declared never
  recorded or while the user is typing is refused. A touch on a blocked or
  withheld view has no position.

## Withdrawing consent

When a user withdraws consent, call `withdrawConsent`. It stops recording and
deletes every event and picture that was not sent yet. No second call is needed.

```swift
func stopAndErase(_ queue: DurableEventQueue) async -> Bool {
    let domain = TraceScout.governedDomain(for: queue)
    guard case .withdrawn = await TraceScout.withdrawConsent(in: domain) else { return false }
    return !domain.resetPending
}
```

`true` means the withdrawal is saved and nothing is left. A request already under
way cannot be recalled. If it returns `false`, call it again, also after a
restart. A deletion that had to wait is also finished when the request ends or
the queue is opened next. Nothing is recorded until your app grants consent again
with `TraceScout.grantConsent(in:after:)` and starts a new session.

## Apple privacy manifest

The package contains `PrivacyInfo.xcprivacy` and Xcode copies it into your app in
the package's resource bundle. Keep that bundle. The manifest covers this package
only. Your app's own disclosures remain yours. The manifest does not ask for
consent.

## License

[Apache-2.0](LICENSE)
