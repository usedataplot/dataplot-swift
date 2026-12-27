# Contributing

Thank you for helping. Bug reports, questions and pull requests are all welcome.

## Before you start

For anything larger than a small fix, [open an issue](https://github.com/usedataplot/dataplot-swift/issues) first,
so nobody works on something that cannot be merged.

DataPlot is developed in a private repository, and each release is copied here as one commit. So a pull
request is not merged with the button: we bring your change over, credit you in the commit, and it
appears here with the next release. We tell you in the pull request when that happens.

## Work on it

You need a Mac with Xcode 16 or later.

```sh
swift test
swift format --in-place --recursive Sources Tests
```

| Where | |
|---|---|
| `DataPlot.swift` | The functions most apps call |
| `Client.swift` | One client. Hands over what it is asked, in order, and returns at once |
| `Core.swift`, `Core+Sending.swift` | The actor behind it: policy, consent and identity, then sending |
| `Outbox.swift`, `Store.swift` | Events that wait, and the files on the device |
| `Policy.swift` | What may be collected |

## What we look for

- **It never breaks the app that uses it.** Public methods do not throw, and nothing waits on the
  network.
- **It collects nothing by surprise.** Whatever is read from a device goes through the data policy
  first.
- **All SDKs behave the same.** The cases in
  [`Tests/DataPlotTests/Protocol`](Tests/DataPlotTests/Protocol) run against every SDK, in every
  language, and against the server.
- **No dependencies.**
- **Plain words.** Names and comments say what something is for. A comment explains why, not what.
- **A test** for every change in behavior.
