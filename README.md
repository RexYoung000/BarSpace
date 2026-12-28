# BarSpace · 栏间

[简体中文](README-zh.md) · [Quick start in Chinese](doc/GETTING_STARTED.md) · [Build and test notes](doc/VERIFICATION.md) · [Contribute](CONTRIBUTING.md)

BarSpace is a menu bar utility for macOS. Choose the numbers you want to see, stack any two metrics in a column and click either row to open its own panel. The island at the top of the screen provides an additional place for readings and tools.

## Download and update

[Download BarSpace 0.1.1 for macOS](https://github.com/ssdiwu/BarSpace/releases/download/v0.1.1/BarSpace-0.1.1.dmg) · [Release notes and checksums](https://github.com/ssdiwu/BarSpace/releases/tag/v0.1.1)

Requires macOS 14 or later on Apple silicon or Intel. Open the DMG and drag 栏间 into Applications. For the one-time manual upgrade from 0.1.0, retrieve items from the Shelf, finish sharing and any active tasks, turn off background tracking if enabled, then quit and replace the old copy. Restore background tracking if needed.

Starting with 0.1.1, right-click a reading or open Settings → About to check for updates. Daily checks are optional. Confirm before downloading and installing. About also links to 507 on GitHub and RedNote.

## Build from source

The first build downloads the pinned Sparkle dependency. Local development copies do not check the distribution feed. Look for 栏间 in Applications and 栏间网络统计 for the optional helper. Use a Mac with full Xcode and Swift 6. The deployment target is macOS 14. From the project root, build without a development team and open the app.

```sh
Scripts/build --standalone
open .build/Xcode/Build/Products/Debug/BarSpace.app
```

If you already use BarSpace, protect any items on the shelf and read the [development guide](doc/DEVELOPMENT.md) before building another copy. The standalone build omits signed shared storage for WeChat Copy. Reopen the app or right-click a reading to reach Settings. The interface supports Simplified Chinese and English.

![The island showing five metrics and two example shelf items](design/preview/IslandShelf.png)

| Feature | What it does |
| --- | --- |
| System metrics | CPU, memory, disk, network and battery. Choose the order, spacing, network width and five battery display slots. |
| Network usage | Select Today, a rolling 24 hours, 7 days or 30 days. Open View Details for hourly or daily totals. Minute summaries stay on this Mac. Enable Keep tracking traffic after quitting BarSpace in Network settings for optional per-user background tracking. Quitting ends Keep Awake. Turning off background tracking or disabling Network removes the service and preserves history. |
| Power | Shows measured input alongside the active power profile when known. A negative battery reading means the battery is supplying energy, even when connected. The native charge limit depends on local system support. |
| Sleep Mode | Enable this optional plugin in Settings. Choose **Allow Display Sleep** or **Keep Display On** and start a session. Stop manually or set a timer for 1–1440 minutes. This build prevents idle sleep only. Keep the lid open while tasks run. |
| Clipboard Shelf | Drop local files on the island or use **Save Clipboard** directly below the monitoring cards for the current text, image or files. Copy or drag an item out. File entries reference originals. Disabling the shelf or quitting clears its contents. |
| WeChat Copy | Share an explicitly selected batch using **Copy Chat ZIP**. Paste one ZIP file into the destination yourself. No chat database access, automatic forwarding or archive browser. |
| Cleaning Mode | Select 60, 90 or 120 seconds to start immediately. Hold Esc for three seconds to exit early. Check permissions and save work first. System-reserved inputs may still be available. |

## Develop

Run `Scripts/test` for the local package, staging and native tests. `Scripts/stage` builds and stages a development-signed app using an existing local identity. `Scripts/build --standalone` builds a local host without the signed shared container. Read the [development guide](doc/DEVELOPMENT.md) and disable background tracking before replacing a running app or testing system integrations.

Only the five system monitors are built in. The author provides WeChat Copy, Cleaning Mode, Clipboard Shelf and Sleep Mode as optional official plugins. This local build registers them at compile time. Sleep Mode starts disabled. Their [entry points](doc/PLUGINS.md), [architecture](doc/ARCHITECTURE.md), [product specification](spec/PRODUCT.md), [acceptance criteria](spec/ACCEPTANCE.md) and [design examples](design/DESIGN.md) are documented in Chinese. See [verification scope](doc/VERIFICATION.md) and [how to contribute](CONTRIBUTING.md).

## Distribution

The source license permits personal, noncommercial use, local builds, modifications and community contributions. Public redistribution of the app or derivative builds, including free copies, and commercial use require separate permission. The paid Mac App Store product will cover system monitoring and the plugin platform. Third-party plugins listed by BarSpace will be free to use. The [Chinese license text](LICENSE) governs the source. This source-available license includes noncommercial restrictions.

Before submitting a change, read [Contributing](CONTRIBUTING.md) and the [Contributor License Agreement](CLA.md). Contributors keep their copyright and grant permission for paid distribution of BarSpace. See [third-party notices](THIRD_PARTY_NOTICES.md) and the [licensing audit](doc/LICENSING_AUDIT.md) for upstream terms and findings.

This is a local development build. The host lacks App Sandbox and uses private system interfaces. Store distribution requires additional work. Keep the lid open during active sessions. [Sources and distribution notes](doc/SOURCES_AND_DISTRIBUTION.md) distinguish product inspiration, implementation references and runtime dependencies.
