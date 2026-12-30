# Official Coralogix SDK for iOS

> [!NOTE]
> Versions 2.x are no longer supported. To upgrade, follow [Migrate to 3.0.0](#migrate-to-300).

## What you need

New versions of the SDK are available only through Swift Package Manager. To install it, your project needs:

- iOS 15 or later, or tvOS 14 or later, as the deployment target
- Swift 5.9 or later, which ships with Xcode 15 and later

> [!WARNING]
> CocoaPods no longer accepts new versions, so the SDK's CocoaPods releases end at 2.25.0. If your app installs the SDK with CocoaPods, move it to Swift Package Manager to get later fixes and features. See [Move from CocoaPods to Swift Package Manager](#move-from-cocoapods-to-swift-package-manager).

## Overview

The Coralogix RUM Mobile SDK is a library for iOS, distributed through Swift Package Manager. The SDK provides mobile Telemetry instrumentation that captures:

1. HTTP requests, using URLSession instrumentation
2. Unhandled exceptions (NSException, NSError, Error)
3. Custom Logs
4. Crashes - using PLCrashReporter
5. Page navigation (Swift use swizzling / SwiftUI use modifier)
6. User Actions (Clicks - UI elements)
7. ANR (Application Not Responding) detection
8. Mobile Vitals (FPS, CPU, Memory, Cold Start, Warm Start, Slow/Frozen Frames)

## Installation

Install the SDK with Swift Package Manager. Check [What you need](#what-you-need) first.

### Swift Package Manager

1. Open **File > Add Package Dependencies**.
2. Search for `https://github.com/coralogix/cx-ios-sdk`.
3. Select the **Up to Next Major Version** option.
4. Add the `Coralogix` library to your app target.

To add the SDK from a `Package.swift` manifest instead:

```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.iOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/coralogix/cx-ios-sdk", from: "3.0.0")
    ],
    targets: [
        .target(
            name: "MyApp",
            dependencies: [
                .product(name: "Coralogix", package: "cx-ios-sdk")
            ]
        )
    ]
)
```

### Move from CocoaPods to Swift Package Manager

1. Remove the `Coralogix` pod from your `Podfile`, and the `SessionReplay` pod if you added it.
2. Run `pod install` from your project root.
3. Add the SDK with [Swift Package Manager](#swift-package-manager).

Your `import Coralogix` statements stay the same. From version 3.0.0, session replay is not part of this SDK, so remove any `import SessionReplay`, unless you add the separate Session Replay library. See [Migrate to 3.0.0](#migrate-to-300).

### Initialization

Remember to call this as early in your application life cycle as possible.
Ideally in ```applicationDidFinishLaunching in your AppDelegate```

  

```swift

import UIKit
import Coralogix

  

@main

class AppDelegate: UIResponder, UIApplicationDelegate {

var coralogixRum: CoralogixRum?

func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    let domain = CoralogixDomain.US2
    let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                           environment: "ENVIRONMENT",
                                           application: "APP-NAME",
                                           version: "APP-VERSION",
                                           publicKey: "API-KEY")
    self.coralogixRum = CoralogixRum(options: options)
    return true
}

````

Or if you are using ```swiftUI```

```swift

import SwiftUI
import Coralogix

@main

struct DemoAppApp: App {
    @State private var coralogixRum: CoralogixRum
    init() {
        let domain = CoralogixDomain.US2
        let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                           environment: "ENVIRONMENT",
                                           application: "APP-NAME",
                                           version: "APP-VERSION",
                                           publicKey: "API-KEY")
        self.coralogixRum = CoralogixRum(options: options)
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView(coralogixRum: $coralogixRum)
        }
    }
}
```
<!-- split title="Configuration options" path="configuration/options.md" -->
### CoralogixExporterOptions Reference

The fields accepted by `CoralogixExporterOptions`. Each one is described in detail in the sections below.

| Property | Type | Description | Required |
| --- | --- | --- | --- |
| coralogixDomain | CoralogixDomain | The [Coralogix domain](https://coralogix.com/docs/user-guides/account-management/account-settings/coralogix-domain/) for your account's region. | Yes |
| publicKey | String | Coralogix token, the publicly-visible `public_key` value. | Yes |
| environment | String | Specifies the environment, such as development, staging, or production. | Yes |
| application | String | Name of the application. | Yes |
| version | String | Version of the application. | Yes |
| userContext | UserContext? | Configuration for user context. | No |
| debug | Bool | Turns internal debug logging on or off. | No |
| ignoreUrls | \[String\]? | URLs that partially match any regex in `ignoreUrls` are not traced. | No |
| urlMasking | UrlMaskingOptions | Adds to the built-in masking of sensitive URL parameters. Masking is always on. See "URL masking". | No |
| ignoreErrors | \[String\]? | Patterns for error messages that should not be sent to Coralogix. | No |
| labels | \[String: Any\]? | Labels added to every span. | No |
| beforeSend | `(([String: Any]) -> [String: Any]?)?` | Callback to inspect, modify, or discard each event before it reaches Coralogix. Receives the event as a dictionary; return `nil` to drop it. | No |
| tracesExporter | `TracesExporterCallback?`, i.e. `((CoralogixTraceExporterData) throws -> Void)?` | Callback invoked for each exported span batch, for forwarding spans to your own collector. | No |
| networkExtraConfig | `[NetworkCaptureRule]?` | Per-URL rules for capturing request and response headers and payloads. Nothing is captured by default. Only allowlist URLs and header names you are comfortable logging, and note that bodies over 1024 characters are dropped rather than truncated. See "Swizzling and network capture" for the full rules. | No |
| shouldInstrumentNetworkRequest | `((URLRequest) -> Bool)?` | Called before a `URLSession` request is instrumented. Return `false` to leave it untouched: no network event and no `traceparent` header. 2.26.0 and later. | No |
| proxyUrl | String? | Routes all RUM data through a proxy URL. See the [Proxy URL guide](https://coralogix.com/docs/user-guides/rum/proxy-url/) for what the proxy must do. | No |
| traceParentInHeader | \[String: Any\]? | Configures W3C `traceparent` header propagation for distributed tracing. | No |
| collectIPData | Bool | Sends the client IP for region detection. Defaults to `true`. | No |
| sessionSampleRate | Int | Percentage of overall sessions tracked, 0–100. Defaults to `100`. | No |
| excludeFromSampling | `Set<ExcludableInstrumentation>` | Instrumentations that bypass the `sessionSampleRate` gate, so their events are sent even from sessions that are not sampled in. Accepts `errors`, `logs`, `network`, `userInteractions`, `mobileVitals`, `customSpan`, `customMeasurement`, `navigation` and `lifecycle`. Defaults to empty. | No |
| alwaysTrackSessionsWithErrors | Bool | Keeps a session that `sessionSampleRate` leaves out on the device, and sends it whole if an error happens in it. Defaults to `false`. See "Sessions with errors". | No |
| onlyWithErrorConfig | `SessionWithErrorConfig?` | Settings for sessions sent only when they have an error. See "Sessions with errors". | No |
| enableSwizzling | Bool | Method swizzling for `URLSession` instrumentation. Defaults to `true`. | No |
| instrumentations | `[InstrumentationType: Bool]?` | Switches individual instrumentations off. All are active by default. Read once while the SDK initializes, so a later change takes effect only after `shutdown()` and a fresh `CoralogixRum(options:)`. | No |
| mobileVitals | `[MobileVitalsType: Bool]?` | Switches individual mobile vitals detectors off. All are active by default. Read at initialization only, the same as `instrumentations`. | No |
| shouldSendText | `((UIView, String) -> Bool)?` | Called before recording tapped text. Return `false` to redact it: the field is still sent, carrying `***` instead of the text. Taps on a deliberately masked view (`cxMask`, SwiftUI `.cxMask()`), inside a masked subtree, or on a field carrying sensitive traits are redacted without consulting this closure. Use this closure for anything else you need kept out of events. | No |
| resolveTargetName | `((UIView) -> String?)?` | Returns a human-readable name for a tapped view, used as `target_element`. Return `nil` to fall back to the class name. Runs on the main thread on every tap, so keep it fast. | No |

> [!NOTE]
> From version 2.26.4, in React Native and Flutter apps that set a JavaScript or Dart `beforeSend`, crashes and the life-cycle event sent when the app moves to the background pass through it, so it can edit or drop them. The background event can be missing when the app is closed right after it moves to the background.

### Instrumentations
Turn on/off specific instrumentation, default to true. Each instrumentation is responsible for which data the SDK will track and collect for you.
```swift
 let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                           environment: "ENVIRONMENT",
                                           application: "APP-NAME",
                                           version: "APP-VERSION",
                                           publicKey: "API-KEY",
                                           instrumentations: [.mobileVitals: true,
                                                              .custom: true,
                                                              .errors: true,
                                                              .network: true,
                                                              .userActions: false,
                                                              .anr: true,
                                                              .lifeCycle: false])
```

### Ignore Errors
The ignoreErrors option allows you to exclude errors that meet specific criteria. Each pattern is compared with the event's error message and its error type, as an exact string or as a case-insensitive regular expression that can match part of the text. Every pattern is tried, so `SIGSEGV` drops segmentation-fault crashes and `ANR` drops ANR events.
```swift
 let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        ignoreErrors: []) //[".*errorcode=.*", "Im cusom Error"]
```

### Ignore Urls
The ignoreUrls option allows you to exclude network requests that meet specific criteria. This options accepts a set of strings and regular expressions to match against the event's network url. Use regular expressions for exact matching as strings remove partial matches.

```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        ignoreUrls: []) //[".*\\.il$","https://www.coralogix.com/academy"])
```

`ignoreUrls` matches the URL as your app sent it, before URL masking.

To decide per request rather than by URL, use `shouldInstrumentNetworkRequest` (2.26.0 and later). A request it returns `false` for gets no network event and no `traceparent` header. For example, skip the second request a custom `URLProtocol` makes for each app request, so the request is reported once:

```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        shouldInstrumentNetworkRequest: { request in
                                            URLProtocol.property(forKey: "MyProtocolHandled", in: request) == nil
                                        })
```

### URL masking
The SDK masks secrets in every URL it reports, including network request URLs, view names, URLs in error details, and URLs inside error and crash messages (only the URL changes; the rest of the message is kept). The value of a sensitive query or fragment parameter is replaced with `[REDACTED]` and the rest of the URL is kept, so `https://example.com/callback?code=abc&page=2#access_token=xyz` is reported as `https://example.com/callback?code=[REDACTED]&page=2#access_token=[REDACTED]`.

A parameter is sensitive when its name contains `token`, `secret`, `password`, `passwd`, `passphrase`, `apikey`, `signature`, `credential`, `jwt`, `session`, `sessid`, `oauth`, `saml`, `privatekey`, `accesskey`, `nonce`, `csrf` or `xsrf`, or when its whole name is `code`, `state`, `codeverifier`, `assertion`, `clientassertion`, `devicecode`, `usercode`, `bearer`, `auth`, `authorization`, `authcode`, `authkey`, `sig`, `hmac`, `key`, `pass`, `pwd`, `otp`, `oobcode`, `sid`, `ticket` or `sso`. Names are compared ignoring case and any character that is not a letter or digit, so `api_key`, `apiKey` and `API-Key` all match. JWTs anywhere in the URL, credentials such as `https://user:password@host`, and session ids in the path such as `;jsessionid=` are masked too.

Masking cannot be turned off and no built-in name can be removed. Use `urlMasking` to mask more:

```swift
import Coralogix
import Foundation

var maskedParams: [UrlMaskingOptions.Param] = ["tenant_id"]
if let customerPattern = try? NSRegularExpression(pattern: "^customer") {
    maskedParams.append(.regex(customerPattern))
}

let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        urlMasking: UrlMaskingOptions(
                                            params: maskedParams,
                                            mode: .mask))
```

| Field | Description |
| --- | --- |
| params | More parameter names to mask. A name such as `"tenant_id"` matches the whole name, compared the same way as the built-in names. `.regex(_:)` is tested against the decoded name. |
| mode | `.mask` (default) masks sensitive values only. `.maskAll` masks the value of every query and fragment parameter and keeps the names. `.dropQuery` removes the query and the fragment. |

`beforeSend` and `tracesExporter` receive the masked URL.

### Label Providers
Provide labels based on url or event
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        labels: ["item" : "item_number_5", "itemPrice" : 1000]) 
```

### CollectIPData
Determines whether the SDK should collect the user's IP address and corresponding geolocation data. Defaults to true.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        collectIPData: true)
```

### Sample Rate
Number between 0 and 100 as a percentage of sessions that report the full event stream.

A sampled-out session still starts. Network instrumentation stays installed so outgoing requests keep
carrying `traceparent` and your backend traces stay correlated across the whole population; the events
that would otherwise be reported are dropped before they leave the device.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        sessionSampleRate: 100)
```

### Excluding Instrumentations from Session Sampling
Opt specific event categories out of the `sessionSampleRate` gate so they keep exporting from sessions that are otherwise sampled out. Useful when you want a low session sample rate for general telemetry but still need every log and error captured.

This option only ever *relaxes* the sampling decision, so it does nothing on a session that is already
sampled in — and it never overrides `instrumentations`. If you switch an instrumentation off there and
also list it here, it stays off.

In the example below, only 10% of sessions are sampled in for the full event stream; the remaining 90% of sessions still export `.logs` and `.errors`, but every other category is dropped.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        sessionSampleRate: 10,
                                        excludeFromSampling: [.logs, .errors])
```

Accepted `ExcludableInstrumentation` cases:
- `.errors`
- `.logs`
- `.network`
- `.userInteractions`
- `.mobileVitals`
- `.customSpan`
- `.customMeasurement`
- `.navigation` (2.21.0 and later)
- `.lifecycle` (2.21.0 and later)

The default is an empty set: a sampled-out session then reports nothing, while still propagating
trace context. Once you list any category, the SDK's own initialization events are reported alongside it.

Parity note: the Coralogix Browser SDK exposes the same option with matching semantics.

#### Network instrumentation and trace propagation
Network is the one instrumentation with three states rather than two: off, propagate-only, and fully
reported. The header and the event are independent *while the instrumentation is enabled* — sampling
can silence the event without silencing the header:

| Configuration | Header | `network-request` event |
| --- | --- | --- |
| Session sampled in, network enabled | injected, flags `01` | reported |
| `instrumentations: [.network: false]` — any session | **not injected** | not reported |
| Session sampled out, `.network` not excluded | injected, flags `00` | not reported |
| Session sampled out, `excludeFromSampling: [.network]`, `traceParentInHeader` enabled | injected, flags `01` | reported |
| Session sampled out, `excludeFromSampling: [.network]`, `traceParentInHeader` disabled | not injected | reported |

The last byte of the `traceparent` header is the W3C sampled flag. From 2.21.0 it carries the session's
sampling decision for that request: `00` when the session is sampled out and the request is only
propagating trace context, `01` otherwise. Before 2.21.0 every request carried `01`, so a backend that
honours the flag had no way to tell a propagate-only request apart from a reported one.

The flag reflects sampling alone, so `01` is not a guarantee that the event arrives. These still drop a
reported event after the header has gone out, and all of them leave the flag at `01`:

- an event your `beforeSend` callback returns `nil` for
- a request your app sends while the session is idle, which it becomes after 15 minutes without activity

> [!NOTE]
> On Flutter the `traceparent` header is injected from Dart rather than by this SDK, and an existing
> header wins, so it currently always carries `01`. React Native on iOS does not inject its own header —
> this SDK instruments the request, so the flag behaves as described above.

`instrumentations[.network]` is the outer gate: switching it off removes network instrumentation
entirely, header included, and neither `traceParentInHeader` nor `excludeFromSampling` brings any of
it back. Sampling is deliberately weaker than that — a session that is merely sampled out keeps
injecting the header so your backend traces stay correlated, while reporting no events.

`enableSwizzling: false` overrides all of the above — with swizzling off the SDK never touches
`NSURLSession`, so there is no header and no native network event.

#### Telling excluded events apart in `beforeSend`
Every event carries `session_context.isSessionSampledIn` (read-only). `false` means the event reached export only because its category is listed in `excludeFromSampling` — the session itself was sampled out. Use it in `beforeSend` to apply your own filtering on top of the exclude list, e.g. keep only crashes and ANRs from sampled-out sessions:

```swift
beforeSend: { cxRum in
    let session = cxRum["session_context"] as? [String: Any]
    let sampledIn = session?["isSessionSampledIn"] as? Bool ?? true
    let severity = (cxRum["event_context"] as? [String: Any])?["severity"] as? Int

    // Session sampled out: forward only error-severity events, drop the rest.
    if !sampledIn && severity != 5 {
        return nil
    }
    return cxRum
}
```

### Sessions with errors
Available in 2.25.0 and later. Keep a low `sessionSampleRate` and still get every session in which an error happens.

With `alwaysTrackSessionsWithErrors: true`, a session that is not sampled in is not dropped. Its events
are kept on the device until an error is reported in it. Then everything it kept is sent, and the rest
of the session is reported as it happens. A session that ends without an error sends nothing. A crash
counts too: the events from before the crash are sent with it on the next launch.

To hold every sampled-in session this way too, set `onlyWithErrorConfig` to
`SessionWithErrorConfig(enable: true)`. Sessions that `sessionSampleRate` leaves out behave as
before (see `excludeFromSampling`) unless `alwaysTrackSessionsWithErrors` is also on.

```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        sessionSampleRate: 10,
                                        alwaysTrackSessionsWithErrors: true,
                                        onlyWithErrorConfig: SessionWithErrorConfig(maxRumEvents: 5_000,
                                                                                    instrumentationsToSend: [.mobileVitals]))
```

`SessionWithErrorConfig` fields:

| Field | Type | Description |
| --- | --- | --- |
| enable | Bool | Holds every sampled-in session until an error. Sessions that `sessionSampleRate` leaves out behave as before unless `alwaysTrackSessionsWithErrors` is also on. Defaults to `false`. |
| maxRumEvents | Int | How many events a session keeps while it waits for an error. Past this, what it kept is discarded and it starts again; a session whose events average over 16 KB, or take over 100 MB, is discarded sooner. Defaults to `5000`; at most `20000`, and `0` or less uses the default. |
| instrumentationsToSend | `Set<ExcludableInstrumentation>` | Categories sent at once instead of being held. Accepts `errors`, `logs`, `network`, `userInteractions`, `mobileVitals`, `customSpan`, `customMeasurement`, `navigation` and `lifecycle`. Defaults to empty: a held session sends nothing until it has an error. |

What to expect:
- An event with error severity triggers the session, including a network request that failed with an HTTP
  error status. A critical event does not. `ignoreErrors` and `beforeSend` apply first, so an error they
  drop or change to another severity does not trigger it.
- An error reported right before the session changes, for example just before `createNewSession()`,
  still counts for the session it was reported in.
- While a session is held, `excludeFromSampling` sends nothing early. Use `instrumentationsToSend` for that.
- Coralogix session replay does not record in a held session.
- `tracesExporter` receives a held session's spans only for events sent as they happen: from the error on,
  or listed in `instrumentationsToSend`.
- With `traceParentInHeader` enabled, network requests from a held session are always traced, even if the
  session is never sent.
- Every event carries `session_context.onlyWithErrorMode` (read-only), `true` in a held session. Events
  sent from the error on also carry `session_context.hasError: true`.

### Trace Exporter
Forward span data to your own collector or backend by configuring a trace exporter callback. The callback receives each batch on its way out, in OTLP-compatible shape, and spans continue to flow to Coralogix when it is set.

Two things to know about where it sits in the pipeline: the batch has already been filtered, sampled and de-duplicated, so this is not a stream of every span produced; and it runs before `beforeSend`, so anything `beforeSend` would redact or drop is still present here. Sanitize attributes yourself before forwarding.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        tracesExporter: { data in
                                            // data.tracesData.resourceSpans[].scopeSpans[].spans[]
                                            // data.jsonString — JSON-encoded OTLP payload, nil if encoding fails
                                            if let json = data.jsonString {
                                                // Hand the work to your own queue: this callback runs on the
                                                // export path, so blocking here delays the batches behind it.
                                                DispatchQueue.global(qos: .utility).async {
                                                    forwardToCustomCollector(json)
                                                }
                                            }
                                        })
```

<!-- /split -->
<!-- split title="Before send" path="configuration/before-send.md" -->
### Before Send
Enable event access and modification before sending to Coralogix, supporting content modification.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        beforeSend: { cxRum in
            var editableCxRum = cxRum
            if var sessionContext = editableCxRum["session_context"] as? [String: Any] {
                sessionContext["user_email"] = "john.doe@coralogix.com"
                editableCxRum["session_context"] = sessionContext
            }
            return editableCxRum
        })
```
, and event discarding
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        beforeSend: { cxRum in
            var editableCxRum = cxRum
            if var viewContext = editableCxRum["view_context"] as? [String: Any], 
                      let view = viewContext["view"] {
                if view == "DetailsViewController" {
                    return nil
                }
            }
        })
```

#### Masked interactions in `beforeSend` (`is_masked_element`)
Every user-interaction event carries `interaction_context.is_masked_element` — the SDK's own observation that the interaction targeted **deliberately masked** content: a `cxMask` view, anything inside one, a SwiftUI `.cxMask()`, or a sensitive field. By default (matching the Browser SDK) only `target_element_inner_text` is redacted to `***` on a masked interaction; identity fields and coordinates are reported as-is. Anything stricter is yours to express here, where it stays auditable in your own code.

If your app uses the separate Coralogix Session Replay library, the flag is also `true` for content that library masks or blocks. At its default text level, that is almost everything that shows text.

The flag is always present. `false` also covers "could not resolve" — a hybrid payload with no coordinates (React Native scroll/swipe), or no view hierarchy to walk (off the main thread, or no active foreground scene) — so it under-reports rather than over-reports when the SDK has no answer.

On tvOS, `beforeSend` sees `is_masked_element` the same way, but the field is not sent: tvOS interaction events carry only `event_name`, `target_element`, `element_id`, `target_element_inner_text` and `attributes`.

Drop masked interaction events entirely:
```swift
beforeSend: { cxRum in
    let interaction = cxRum["interaction_context"] as? [String: Any]
    if interaction?["is_masked_element"] as? Bool == true {
        return nil
    }
    return cxRum
}
```

Or keep the event but blank the coordinates (they travel inside `interaction_context.attributes`):
```swift
beforeSend: { cxRum in
    var editable = cxRum
    if var interaction = editable["interaction_context"] as? [String: Any],
       interaction["is_masked_element"] as? Bool == true {
        var attributes = interaction["attributes"] as? [String: Any] ?? [:]
        attributes["x"] = 0
        attributes["y"] = 0
        interaction["attributes"] = attributes
        editable["interaction_context"] = interaction
    }
    return editable
}
```

`is_masked_element` itself is read-only: it records the SDK's observation, so a value written to it in the returned dictionary is ignored and the SDK's value is restored.

<!-- /split -->
<!-- split title="Mobile vitals" path="features/mobile-vitals.md" -->
### Mobile Vitals
Turn on/off specific Mobile Vitals, default to all trues. Each Mobile Vitals is responsible for which data the SDK will track and collect for you.
Note: ANR is controlled separately via the `instrumentations` option, not as a mobile vital.
```swift
 let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                           environment: "ENVIRONMENT",
                                           application: "APP-NAME",
                                           version: "APP-VERSION",
                                           publicKey: "API-KEY",
                                           mobileVitals: [.cpuDetector: true,
                                                          .warmDetector: true,
                                                          .coldDetector: true,
                                                          .slowFrozenFramesDetector: true,
                                                          .memoryDetector: true,
                                                          .renderingDetector: true])
```

#### Mobile Vitals Sampling Intervals

Mobile vitals are sampled at fixed, battery-optimized intervals:

- **FPS**: Continuous per-frame tracking via CADisplayLink (~60Hz) with 1-second aggregation/reporting
- **CPU**: 1 second
- **Memory**: 1 second

These intervals are optimized for battery efficiency while capturing all important performance trends. The 1-second sampling provides accurate statistics (min/max/avg/p95) for monitoring without excessive battery drain.

> [!NOTE]
> Prior to v2.2.0, the SDK exposed (non-functional) configuration parameters for these intervals. These have been removed as they were never actually used.

#### Understanding Mobile Vitals Metrics

**Memory Utilization:**
- Calculated as: `(app footprint / total device physical RAM) × 100%`
- Example: 500MB footprint on 6GB device = 8.3%
- Note: iOS reserves 1-2GB for system processes, so practical app maximum is typically 70-80%
- Apps exceeding ~80% utilization risk receiving memory warnings from iOS and may be terminated if memory pressure continues
- The SDK reports utilization relative to total device capacity (matching iOS Instruments behavior)
- **Edge case:** Values >100% are theoretically impossible but the cap was removed to surface measurement anomalies. If you observe >100% readings, treat them as flags for investigation (likely indicating measurement timing issues, device reporting quirks, or transient OS behavior) rather than literal memory usage

**Slow and Frozen Frames:**
- **Slow frames**: Frame render time exceeds expected budget + 3% tolerance (e.g., >17.2ms on 60Hz display)
- **Frozen frames**: Frame render time >= 700ms (causes perceivable UI freeze)
- The 700ms frozen frame threshold aligns with ANR detection, providing consistent "unresponsive UI" definition across the SDK
- Thresholds automatically adapt to display refresh rate (60Hz standard, 120Hz ProMotion)
- Industry thresholds range from 250ms (very sensitive) to 700ms (severe freezes only); 700ms aligns with ANR

<!-- /split -->
<!-- split title="Swizzling and network capture" path="configuration/swizzling-and-network-capture.md" -->
### Enable Swizzling
Controls whether the SDK automatically swizzles system methods for instrumentation (e.g. `NSURLSession`, view-controller lifecycle). Enabled by default. Set to `false` only if another library conflicts with Coralogix's swizzling.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        enableSwizzling: false)
```

### Network Header & Payload Capture
Use `networkExtraConfig` to opt-in to capturing request/response headers and bodies for specific URLs. By default no headers or payloads are captured.

Each `NetworkCaptureRule` matches requests by a **case-insensitive substring** of the absolute URL or by a **regex pattern**, and lets you allowlist which headers to forward and whether to capture bodies.
```swift
// Build regex patterns separately so the throwing init is handled cleanly.
// For known-good literal patterns you can use try! at development time;
// for patterns loaded from config use try? and check for nil before adding the rule.
let ordersPattern = try! NSRegularExpression(pattern: #"checkout/orders/\d+"#)

let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        networkExtraConfig: [
                                            // Capture a request id header and the response body for all /api/ requests
                                            NetworkCaptureRule(url: "/api/",
                                                               reqHeaders: ["X-Request-ID"],
                                                               resHeaders: ["Content-Type"],
                                                               collectResPayload: true),
                                            // Capture full request and response for URLs matching a regex
                                            NetworkCaptureRule(urlPattern: ordersPattern,
                                                               collectReqPayload: true,
                                                               collectResPayload: true)
                                        ])
```

> [!WARNING]
> A header you list is captured exactly as sent, including `Authorization` and `Cookie`. Do not list headers that carry credentials. Only allowlist URLs and header names you are comfortable logging. Body and header capture should not be used for endpoints that return or send PII or secrets. Request and response bodies over 1024 characters are **dropped** (not truncated) and do not appear in RUM.

### User Action Text Redaction (`shouldSendText`)
Called before `target_element_inner_text` is recorded for a tapped view. Return `false` to redact text for sensitive views (e.g. fields showing account numbers or personal data) without disabling text capture globally.

Redacted text is reported as `***` rather than omitted, so a redacted tap stays distinguishable from a tap on an element that had no text at all. Views that are already masked — a view inside a masked subtree, a tap landing on a SwiftUI `.cxMask()` overlay, a password field, or a field with a sensitive `textContentType` — report `***` without consulting this closure, so their text is never passed to your code.

Interactions reported through the hybrid bridge (`setUserInteraction` — React Native, Flutter) are redacted on the same terms as native ones: the payload's coordinates are tested against the same mask geometry, and a masked tap's inner text is replaced with `***`.

This closure is called on the **main thread** only when the SDK would otherwise record text. Keep it fast and non-blocking.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        shouldSendText: { view, text in
                                            // Suppress text for any view tagged as sensitive
                                            return view.accessibilityIdentifier != "sensitiveLabel"
                                        })
```

### Custom Target Element Name (`resolveTargetName`)
Override the `target_element` field in user action events with a business-friendly name instead of the raw UIKit class name. Return `nil` to fall back to the default class name (e.g. `"UIButton"`).

> [!NOTE]
> `resolveTargetName` only affects `target_element`. The `element_classes` field always contains the real UIKit class name (e.g. `"UIButton"`) regardless of what the closure returns, so existing analytics queries and backwards-compatible dashboards that filter on `element_classes` continue to work unchanged.

This closure is called on the **main thread** on every tap event. Keep it fast and non-blocking.
```swift
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        resolveTargetName: { view in
                                            switch view.accessibilityIdentifier {
                                            case "loginButton":   return "Login Button"
                                            case "checkoutBtn":   return "Checkout"
                                            case "addToCartBtn":  return "Add to Cart"
                                            default:              return nil // use UIKit class name
                                            }
                                        })
```

<!-- /split -->
<!-- split title="Sessions and user context" path="features/sessions-and-user-context.md" -->
### Error Reporting
Report handled errors, caught exceptions, or custom error messages manually — this is separate from the automatic crash / unhandled-exception capture. Each call produces an error event in RUM.
```swift
// An NSException you caught
coralogixRum.reportError(exception: someNSException)

// A Swift Error / NSError
do {
    try riskyOperation()
} catch {
    coralogixRum.reportError(error: error)
}

// A custom message with optional structured data
coralogixRum.reportError(message: "Checkout failed",
                         data: ["cart_size": 3, "reason": "timeout"])

// Bundle an error together with structured `data` and per-event `labels`
// in a single call — no separate log() needed.
coralogixRum.reportError(error: error,
                         data: ["cart_size": 3, "reason": "timeout"],
                         labels: ["team": "payments"])
```
`data` and `labels` are optional on every `reportError(error:)`, `reportError(error: NSError)`, and `reportError(exception:)` overload. `data` is attached to the error event and `labels` are merged into the event's labels.

### User Context
Attach the current user's identity to every subsequent event. Call it after sign-in; pass a new `UserContext` to replace it (e.g. on account switch), and an empty context (or `nil`) to clear it on sign-out.
```swift
coralogixRum.setUserContext(
    userContext: UserContext(userId: "user-123",
                             userName: "Jane Doe",
                             userEmail: "jane.doe@example.com",
                             userMetadata: ["plan": "premium", "role": "admin"],
                             accountId: "acc-42",          // optional
                             accountName: "Acme Corp")     // optional
)
```
`accountId` and `accountName` are optional; when set they are sent under `session_context.account_id` and `session_context.account_name`.
Each call — including a clear — also promotes the next exported event to a snapshot event carrying the new identity, so session-level user information in Coralogix refreshes immediately instead of waiting for the next error, navigation, or one-minute snapshot.

### New Session on Logout
Force-start a fresh RUM session on demand — typically on user logout — without a full `shutdown()` + `init()`. A new session ID is issued and the per-session state (views, error/click counters, snapshot throttle) resets, exactly like the automatic idle / max-age rotation.
```swift
// e.g. when the user logs out
coralogixRum.createNewSession()
```
On a logout → login flow, pair it with `setUserContext` for the new user. The current view carries into the new session automatically (as view #0), so events keep their view context without any extra call.

<!-- /split -->
<!-- split title="Custom instrumentation" path="features/custom-instrumentation.md" -->
### Custom Logs
Send a structured log at a chosen severity, with optional structured `data` and `labels`.
```swift
coralogixRum.log(severity: .info,
                 message: "User completed onboarding",
                 data: ["step_count": 4],
                 labels: ["flow": "onboarding"])
```

`CoralogixLogSeverity` is an `Int`-backed enum with six cases:

| Case | Level |
| --- | --- |
| `.debug` | 1 |
| `.verbose` | 2 |
| `.info` | 3 |
| `.warn` | 4 |
| `.error` | 5 |
| `.critical` | 6 |

### Custom Spans
Create your own OpenTelemetry spans to trace app-specific work (e.g. a checkout flow) with full control over attributes, events, and status. The custom tracer requires `traceParentInHeader` to be enabled in the options.
```swift
// 1. Enable the custom tracer in your options
let options = CoralogixExporterOptions(coralogixDomain: CORALOGIX-DOMAIN,
                                        environment: "ENVIRONMENT",
                                        application: "APP-NAME",
                                        version: "APP-VERSION",
                                        publicKey: "API-KEY",
                                        traceParentInHeader: ["enable": true])

// 2. Open a global span, then child spans under it
guard let tracer = coralogixRum.getCustomTracer() else { return }
guard let global = tracer.startGlobalSpan(name: "checkout.flow",
                                          labels: ["screen": "cart"]) else { return }

let child = global.startCustomSpan(name: "checkout.authorize")
child.setAttribute(key: "step", value: "authorize")
child.addEvent(name: "authorized")
child.setStatus(.ok)
child.endSpan()

global.endSpan()
```
**Notes:**
- `getCustomTracer()` returns `nil` unless `traceParentInHeader: ["enable": true]` is set.
- While a global span is open it becomes OpenTelemetry's active context, so auto-instrumentation (e.g. `URLSession`) shares the same `traceId` until you call `endSpan()`.
- Only one global span may be open at a time — a second `startGlobalSpan` returns `nil` until the first one ends.
- Use `getCustomTracer(ignoredInstruments: [.networkRequests, .errors])` to exclude specific auto-instruments from the span's trace.

### Custom Measurement
Report a one-off numeric measurement (e.g. a computed score or payload size) as a `custom-measurement` event. To time a span of work instead, use [Custom Time Measurement](#custom-time-measurement).
```swift
coralogixRum.sendCustomMeasurement(name: "image_load_score", value: 43.0)
```

### Manual View & Application Context
Override the automatically-tracked screen name, or update the reported application name / version at runtime.
```swift
// Set the current screen/view name manually (useful for custom navigation)
coralogixRum.setView(name: "CheckoutScreen")

// Update the application name / version reported on subsequent events
coralogixRum.setApplicationContext(application: "MyApp", version: "2.5.0")
```

In SwiftUI, the `trackCXView` view modifier is the declarative equivalent of `setView`: attach it to a view and the SDK reports that view name for you, without a manual call in the navigation code.

```swift
import SwiftUI
import Coralogix

struct ContentView: View {
    var body: some View {
        Text("Hello, World!")
            .trackCXView(name: "ContentView")
    }
}
```

### Custom Time Measurement
Time arbitrary spans of work in your app code with `startTimeMeasure(name:labels:)` and `endTimeMeasure(name:)`. Use this when you need to measure something the SDK can't auto-instrument — checkout flows, custom render passes, asset loading, etc. The duration is reported as a `custom-measurement` span (milliseconds).

```swift
coralogixRum.startTimeMeasure(name: "checkout", labels: ["cart_size": 3])
performCheckoutFlow()
coralogixRum.endTimeMeasure(name: "checkout")
```

**Parameters:**

| Method | Parameter | Type | Notes |
|---|---|---|---|
| `startTimeMeasure` | `name` | `String` | Unique identifier. Empty / whitespace-only keys are ignored. A duplicate `start` for an in-flight name is also ignored (first wins). |
| `startTimeMeasure` | `labels` | `[String: Any]?` | Optional labels attached at start; merged with SDK-level `labels` at `end`. Start labels win on key collision. |
| `endTimeMeasure` | `name` | `String` | Must match a prior `start`. No-op when the key was never started, was already ended, or the session has gone idle. |

**Pair `start` / `end` like `lock` / `unlock`.** The SDK keeps in-flight measurements in memory and does not impose a cap; an unbalanced caller will accumulate state until the next session-idle reset (15 min of inactivity). The `defer` idiom makes pairing automatic:

```swift
coralogixRum.startTimeMeasure(name: "checkout")
defer { coralogixRum.endTimeMeasure(name: "checkout") }
try performCheckout()
```

**Notes:**
- **Monotonic clock.** Durations use `DispatchTime.now().uptimeNanoseconds`, so wall-clock changes (NTP step, manual time adjustments) cannot produce negative durations.
- **Trimmed keys.** Leading and trailing whitespace is stripped; `"k "` and `"k"` resolve to the same entry.

Parity note: the Coralogix Browser SDK exposes the same `startTimeMeasure` / `endTimeMeasure` surface with matching semantics.

### Masking a view
Mark a view as masked and the text of any tap on it, or inside it, is reported as `***`.
```swift
// UIKit
cardNumberLabel.cxMask = true

// SwiftUI
Text(cardNumber).cxMask()
```
Text masking is shared with Coralogix session replay: a view you mask here has its text hidden in the recording, and a view session replay masks has its tapped text redacted here.

### Utility Methods
Read the current session at runtime, for example to attach it to a support ticket.
`getSessionId` is a property, and it is `nil` until the SDK has started a session.
```swift
if let sessionId = coralogixRum.getSessionId {
    attachToSupportTicket(sessionId)
}
```

`CoralogixRum.getConfig()` returns a read-only copy of the configuration the running SDK uses, or `nil` before the SDK starts, after `shutdown()`, and when initialization did not complete. A second `CoralogixRum(options:)` that was ignored does not change it.
```swift
if let config = CoralogixRum.getConfig() {
    print(config.application, config.version, config.sessionSampleRate)
}
```
The copy has these fields, each with the value of the option of the same name: `application`, `version`, `environment`, `debug`, `sessionSampleRate`, `excludeFromSampling`, `alwaysTrackSessionsWithErrors`, `onlyWithErrorConfig`, `instrumentations`, `mobileVitals`, `ignoreUrls`, `ignoreErrors`, `collectIPData`, `traceParentInHeader`, `networkExtraConfig`, `urlMasking` and `enableSwizzling`. It never includes the public key, domain, proxy URL, user context, labels or any callback. Changing the copy does not change the SDK; call `getConfig()` again to see a later `setApplicationContext`.

<!-- /split -->
<!-- split title="Migrate to 3.0.0" path="configuration/migrate-to-3-0-0.md" -->
### Migrate to 3.0.0

Version 3.0.0 removes session replay from the RUM SDK. Session replay is now a separate library, Coralogix Session Replay, that you add next to the RUM SDK.

> [!WARNING]
> Versions 2.x, and the session replay built into them, are no longer supported and get no more fixes. Upgrade to 3.0.0 to keep getting fixes and new features.

Follow these steps to move an app from 2.x. If you don't use session replay, do steps 1, 4 and 5 only. Don't add the Session Replay package, and remove every `import SessionReplay`.

Your app needs iOS 15 or later as its deployment target. Session Replay needs Xcode 16 or later.

#### Step 1: Update the packages

If your app installs the SDK with CocoaPods, first remove the `Coralogix`, `CoralogixInternal` and `SessionReplay` pods from your `Podfile`, set `platform :ios, '15.0'` or later, and run `pod install`. If these were your only pods, run `pod deintegrate` instead, delete the `Podfile`, the `Podfile.lock` and the `.xcworkspace` that CocoaPods created, and open the `.xcodeproj` from now on. If your own `.xcconfig` files have `#include` lines that point to `Pods/`, remove those lines.

In Xcode:

1. Under your project's **Package Dependencies**, set `https://github.com/coralogix/cx-ios-sdk` to version 3.0.0, **Up to Next Major Version**. Add the package if it isn't there.
2. In your app target, under **Frameworks, Libraries, and Embedded Content**, keep the `Coralogix` library and remove `SessionReplay` and `CoralogixInternal`.
3. Add the package `https://github.com/coralogix/cx-ios-session-replay`, version 0.1.0. Add its `SessionReplay` library to your app target. If your app has any SwiftUI screens, add `SessionReplaySwiftUI` too. Without it, SwiftUI screens replay as empty boxes.
4. Replace every `import CoralogixInternal` in your code with `import Coralogix`.

In a `Package.swift` manifest, with `platforms` set to `.iOS(.v15)` or later:

```swift
dependencies: [
    .package(url: "https://github.com/coralogix/cx-ios-sdk", from: "3.0.0"),
    .package(url: "https://github.com/coralogix/cx-ios-session-replay", from: "0.1.0")
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "Coralogix", package: "cx-ios-sdk"),
            .product(name: "SessionReplay", package: "cx-ios-session-replay"),
            .product(name: "SessionReplaySwiftUI", package: "cx-ios-session-replay") // Only for SwiftUI screens
        ]
    )
]
```

#### Step 2: Replace the initialization

`import Coralogix` and `import SessionReplay` stay the same.

Before:

```swift
SessionReplay.initializeWithOptions(sessionReplayOptions: SessionReplayOptions(
    maskAllImages: false,
    autoStartSessionRecording: true
))
```

After, next to your `CoralogixRum(options:)` call:

```swift
SessionReplay.install(config: SessionReplayConfig(
    privacy: PrivacyConfig(text: .sensitiveInputsOnly, image: .maskNone, touch: .show),
    sampleRate: 100
))
```

`install` runs on the main thread. An app delegate and a SwiftUI `App` already do. If you call it from another class, wrap it, or it does not compile:

```swift
Task { @MainActor in
    SessionReplay.install(config: SessionReplayConfig())
}
```

Choose each value from your old options:

| Old option | New setting |
|---|---|
| No `maskText` (the old default) | `text: .sensitiveInputsOnly`, or `.maskAllInputs` to hide everything the user types. The new default is `.maskAll`. |
| `maskText: [".*"]` | `text: .maskAll` (the new default) |
| `maskText` with other values | No replacement by pattern. Use `text: .sensitiveInputsOnly`, and set `replayMasked = true` on each view that shows this text, or add `.replayMasked()` in SwiftUI. If users can also type it, use `.maskAllInputs`. To hide all text, use `.maskAll`. |
| `maskAllImages: true` (the old default) | `image: .maskAll` (the new default) |
| `maskAllImages: false` | `image: .maskNone` |
| `maskFaces`, `maskOnlyCreditCards`, `creditCardPredicate` | No replacement. Use `image: .maskAll`, or hide the images that can show a face or a card, as in step 3. |
| Touches, always shown | `touch: .show`. The new default is `.hide`. |
| `sessionRecordingSampleRate` | `sampleRate`, still `100` by default. It is now decided for each session, not once per app start. |
| `autoStartSessionRecording` | `startRecordingImmediately`. The old default was `false` and the new default is `true`, so set it to `false` if your app starts the recording itself. |
| `recordingType`, `captureTimeInterval`, `captureScale`, `captureCompressionQuality` | Remove them. The new replay is not made of screenshots. |

#### Step 3: Check the masking of single views

`cxMask` in UIKit and `.cxMask()` in SwiftUI stay the same, and both still come from `import Coralogix`.

> [!WARNING]
> `cxMask` used to cover the whole area in the replay. Now it hides its text only: images inside it follow your image level, and touches on it are recorded when touches are shown. To keep the old behavior, also block it in the replay. Always do this for areas such as a PIN keypad and a photo of a document. You can leave it out where hiding the text is enough.

```swift
// UIKit
import Coralogix
import SessionReplay

pinKeypad.cxMask = true
pinKeypad.replayBlocked = true
```

```swift
// SwiftUI
import Coralogix
import SessionReplaySwiftUI

PinKeypad()
    .cxMask()
    .replayBlocked()
```

In SwiftUI, `.cxMask()` on the content of a navigation screen doesn't hide the screen's title. To hide the title too, put `.cxMask()` on the whole `NavigationStack`.

To hide only the images of an area, set `replayImagePrivacy = .maskAll` on the view in UIKit, or add `.replayImagePrivacy(.maskAll)` in SwiftUI. To hide only its text, use `replayMasked = true` or `.replayMasked()`.

#### Step 4: Replace removed calls

| Old call | New call |
|---|---|
| `SessionReplay.shared.startRecording()` | `SessionReplay.startRecording()` |
| `SessionReplay.shared.stopRecording()` | `SessionReplay.stopRecording()` |
| `SessionReplay.shared.captureEvent(properties:)` | `SessionReplay.screenshot()`. It returns the screenshot's id, or `nil` when RUM has no active session. Unlike before, it also works while recording is stopped or `sampleRate` left the session out. To keep the old behavior, call it only when `SessionReplay.isRecording()` is `true`. |
| `SessionReplay.shared.isRecording()` | `SessionReplay.isRecording()`. It is `false` while the session is not sampled. |
| `SessionReplay.shared.isInitialized()` | `SessionReplay.isInstalled()` |
| `SessionReplay.shared.update(sessionId:)`, `getSessionReplayFolderPath()` | Remove them. Session Replay follows the RUM session by itself. |

Call these methods on the main thread too, as in step 2.

The `CoralogixRum` object also loses the calls that only session replay needed:

| Old call | New call |
|---|---|
| `startRecording()`, `stopRecording()`, `captureEvent()`, `isSRRecording()`, `isSRInitialized()` | The `SessionReplay` calls in the table above |
| `reportError(_:)` with a plain `String` | `reportError(message:)` |
| `getSessionID()` | `getSessionId`, a property that is `nil` until a session starts |
| `getApplication()`, `isDebug()` | `CoralogixRum.getConfig()?.application`, `CoralogixRum.getConfig()?.debug`. Both are `nil` when the SDK is not running. |
| `getPublicKey()`, `getCoralogixDomain()`, `getProxyUrl()` | No replacement. Keep your own copy of the values you pass to `CoralogixExporterOptions`. |
| `isIdle()`, `isSessionSampledIn()`, `isSessionErrorOnly()`, `getSessionCreationTimestamp()` | No replacement. Remove them. |
| `sessionChangedCallback` of `SessionManager` | No replacement. The SDK no longer tells your app when the session changes, so read `getSessionId` each time you need the current id. If you created a `SessionManager` only for this callback, remove it and use `CoralogixRum(options:)`. |

A second `CoralogixRum(options:)` while the SDK is running is now ignored. To start again with other options, call `shutdown()` first. The SDK also keeps running until `shutdown()`, even if your app does not keep the `CoralogixRum` object.

#### Step 5: Check the result

1. Build and run the app. A build error about `CoralogixInternal` or `SessionReplayOptions` points to code you still need to replace.
2. Use the app for a minute, then open the session in Coralogix and play its replay. If you don't use session replay, check that the session's events arrive.
3. Check that everything sensitive is hidden, on every screen that shows personal data.

#### What changes in your data

- **The replay is masked more by default.** With no configuration, the new replay hides all text and images and records no touches. Set the levels in the table above to see more.
- **Tapped text follows the replay's masking.** Wherever Session Replay masks or blocks text, the tap event reports `***` as its text and `is_masked_element` as `true`, even in a session that is not recorded. With the default text level, that is almost everything in your app that shows text.
- **Some content appears as a labelled box or an empty area.** The new replay redraws your screens instead of taking screenshots, so it does not show what is inside WebViews, videos, maps or views that draw their own content, such as many charts. You can describe your own views to it with a custom mapper.
- **Errors, crashes and ANRs carry no screenshot.** Open the session's replay to see the moment of the error.

> [!WARNING]
> Check your `beforeSend` callback. If it drops or changes events where `is_masked_element` is `true`, the default text level makes it act on almost every tap. Loosen the text level, or change the condition, before you release.

<!-- /split -->
## Example Apps

The repository includes two fully-featured demo apps under `Example/`:

| App | Target | Description |
|-----|--------|-------------|
| `DemoAppSwift` | UIKit | Reference implementation — all instrumentation scenarios |
| `DemoAppSwiftUI` | SwiftUI | SwiftUI port — same scenarios, native SwiftUI patterns |

Both apps cover: Network instrumentation, Error instrumentation, SDK functions, Custom spans, User Actions (tap/scroll/swipe), Traces Exporter, Schema Validation, Mask UI, and Clock.

**To run locally:**
1. Open `Example/DemoApp.xcworkspace` in Xcode.
2. Select the `DemoAppSwift` or `DemoAppSwiftUI` scheme.
3. Fill in your credentials in `Example/Shared/Envs.swift` (API key, proxy URL).
4. Run on a simulator or device.

**E2E UI tests** (requires a running validation proxy):
```bash
# UIKit
xcodebuild test \
  -workspace Example/DemoApp.xcworkspace \
  -scheme DemoAppSwift \
  -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.5' \
  -only-testing:DemoAppUITests

# SwiftUI
xcodebuild test \
  -workspace Example/DemoApp.xcworkspace \
  -scheme DemoAppSwiftUI \
  -destination 'platform=iOS Simulator,name=iPhone 16,OS=18.5' \
  -only-testing:DemoAppSwiftUIUITests
```

## License
This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
