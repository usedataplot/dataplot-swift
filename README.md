<p align="center">
  <a href="https://github.com/usedataplot/dataplot-swift">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/usedataplot/dataplot-swift/main/.github/assets/logo-on-dark.png">
      <img alt="DataPlot" src="https://raw.githubusercontent.com/usedataplot/dataplot-swift/main/.github/assets/logo-on-light.png" width="260">
    </picture>
  </a>
</p>

<h1 align="center">DataPlot for Swift</h1>

<p align="center">Know what people do in your app, with privacy rules built in.<br>For iPhone, iPad, Mac, Apple TV, Apple Watch and Apple Vision.</p>

<p align="center">
  <a href="https://github.com/usedataplot/dataplot-swift/tags"><img alt="Version" src="https://img.shields.io/github/v/tag/usedataplot/dataplot-swift?style=flat-square&color=5e6ad2&labelColor=1f2937&label=version"></a>
  <a href="https://github.com/usedataplot/dataplot-swift/actions/workflows/ci.yml"><img alt="Tests" src="https://img.shields.io/github/actions/workflow/status/usedataplot/dataplot-swift/ci.yml?branch=main&style=flat-square&label=tests&labelColor=1f2937"></a>
  <a href="https://www.swift.org"><img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-5e6ad2?style=flat-square&labelColor=1f2937"></a>
  <a href="https://github.com/usedataplot/dataplot-swift/blob/main/LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-5e6ad2?style=flat-square&labelColor=1f2937"></a>
</p>

> **Early days.** DataPlot is in development and not open to everybody yet. Until 1.0, a new minor version
> may change the API. The [changelog](CHANGELOG.md) says what to do then.

- **Private by default.** It asks your project what it may collect, before it reads or stores
  anything. No advertising identifier, so no tracking prompt.
- **Reliable.** Events survive restarts and lost connections, and are never counted twice.
- **Out of the way.** Every method returns at once, may be called from any thread, and none throws.
- **No dependencies.** Swift 6 with strict concurrency, and a privacy manifest for the App Store.

## Install

In Xcode, choose **File**, **Add Package Dependencies** and paste
`https://github.com/usedataplot/dataplot-swift`. Or in `Package.swift`:

```swift
.package(url: "https://github.com/usedataplot/dataplot-swift", from: "0.1.2")
```

It needs Swift 6, and iOS 15, macOS 12, tvOS 15, watchOS 8 or visionOS 1.

## Quick start

The key and the host are on the setup page of your project.

```swift
import DataPlot

DataPlot.initialize(apiKey: "dp_…", host: "https://…") // once, as the app starts

DataPlot.screen("Pricing")
DataPlot.track("upgrade_clicked", ["plan": "pro"])
DataPlot.identify("user_123", ["plan": "pro"])
```

In SwiftUI, `.dataPlotScreen("Pricing")` on a view records each time it appears.

Properties can be text, numbers, `Bool`, `Date`, `URL`, `UUID`, enums with a raw value, and lists and
dictionaries of them. Anything else is left out.

With `http://localhost:4200` as the host, the app needs `NSAllowsLocalNetworking` under
`NSAppTransportSecurity` in its Info.plist. A real phone cannot reach your computer's `localhost`. A
sandboxed Mac app needs the "Outgoing Connections" capability.

## Events with a name

```swift
DataPlot.track(
  name: "Checkout completed",              // what your team reads
  id: "checkout_completed",                // what reports use: never change it
  description: "The payment went through",
  properties: ["total": 49]
)
```

Leave out `id` and it is made from the name.

## What it collects

Each project has a data policy, chosen in DataPlot under **Data and privacy**. The SDK asks for it
when it starts. Code can make it stricter, never looser:

```swift
DataPlot.initialize(apiKey: key, host: host) {
  $0.policy = .eu
  // or: DataPlot.Policy(location: .country, technical: false, blocked: ["email"])
}
```

Until it knows the policy, the SDK reads nothing about the device, stores nothing and sends nothing.
What you track in the meantime waits in memory. It never uses the advertising identifier, so it does
not need the App Tracking Transparency prompt. The version and build of your app are always sent.

The package has a privacy manifest that says it collects product interaction, user ID, coarse
location and device facts, for analytics, linked to the person and not for tracking. Check that it
and your App Store privacy answers fit what you send yourself.

### Asking for consent

Where the policy asks people first (visitors from Europe, unless you turn that off), nothing is
stored or sent until they agree:

```swift
DataPlot.initialize(apiKey: key, host: host) {
  $0.onConsentNeeded = { showBanner() } // on the main thread
}

DataPlot.grantConsent() // also sends what waited
DataPlot.denyConsent()  // stops, and forgets who they are
```

The answer is remembered. `DataPlot.consent` says `.granted`, `.denied`, `.needed`, `.notNeeded` or
`.unknown`.

A policy helps you follow the law. It does not do it for you: what you must ask and tell people
depends on where they are and what you use the data for.

## Methods

Every method returns at once and may be called from any thread. None throws.

| Method | Does |
|---|---|
| `screen(_:_:)` | Sends `screen_viewed` |
| `track(_:_:)`, `track(name:…)` | Records an event. Properties are copied when you call it |
| `identify(_:_:)` | Sends `$identify`; later events carry `user_id` |
| `group(_:_:)` | Sends `$group`; later events carry `context.group_id` |
| `reset()` | Forgets the user and group and starts a new anonymous ID. Call it on sign-out |
| `grantConsent()`, `denyConsent()`, `consent` | The person's answer, and whether to ask |
| `optOut()`, `optIn()`, `hasOptedOut` | Stops and restarts collection on this device. Remembered |
| `await flush()` | Sends everything waiting now |
| `await shutdown()` | Sends what is left and stops |
| `configure { $0.flushAt = 50 }` | Changes options after `initialize` |
| `debug(_:)` | Logs what the SDK does |

`DataPlot.Client(apiKey:host:)` makes a client of your own, for several projects in one app. Give
each its own `storage`.

## Options

| Option | Default | |
|---|---|---|
| `policy` | the project's | A preset or single settings. Only makes it stricter |
| `remotePolicy` | `true` | Ask DataPlot for the project's policy. When off, only `policy` decides here |
| `onConsentNeeded` | | Called once when this person has to be asked |
| `context` | | Sent with every event |
| `flushAt` | `20` | Send once this many events are waiting (at most 500) |
| `flushInterval` | `5` | Send waiting events after this many seconds |
| `maxQueueSize` | `1000` | Most events kept while offline; the oldest are dropped first |
| `timeout` | `10` | Seconds before a request is abandoned and retried |
| `storage` | `.device()` | `.device(name:)`, or `.memory` to keep nothing |
| `debug` | `false` | Log what the SDK does |

## How it sends

- Sends batches of up to 500 events to `POST {host}/v1/events`.
- Retries `5xx`, `408`, `429` (after `Retry-After`) and network errors with exponential backoff and
  jitter, keeping each event's `event_id` so the server can deduplicate. `413` splits the batch,
  `401` stops sending until `configure` gives a new key, `402` drops the batch and pauses for five
  minutes, and other `4xx` drop it.
- Sends what is waiting when the app goes to the background, and keeps what could not be sent.

## Other platforms

There are SDKs for [browsers](https://github.com/usedataplot/dataplot-web),
[Node.js](https://github.com/usedataplot/dataplot-server), [React
Native](https://github.com/usedataplot/dataplot-react-native),
[Kotlin](https://github.com/usedataplot/dataplot-kotlin),
[Flutter](https://github.com/usedataplot/dataplot-flutter),
[Python](https://github.com/usedataplot/dataplot-python),
[Go](https://github.com/usedataplot/dataplot-go), [PHP](https://github.com/usedataplot/dataplot-php),
[Ruby](https://github.com/usedataplot/dataplot-ruby),
[Java](https://github.com/usedataplot/dataplot-java),
[.NET](https://github.com/usedataplot/dataplot-dotnet),
[Unity](https://github.com/usedataplot/dataplot-unity) and [Unreal
Engine](https://github.com/usedataplot/dataplot-unreal) too.

## Help and contributing

Found a bug, or missing something? [Open an issue](https://github.com/usedataplot/dataplot-swift/issues).
Pull requests are welcome: [how to contribute](CONTRIBUTING.md).
What changed in each version is in the
[changelog](CHANGELOG.md).

## License

[MIT](LICENSE)
