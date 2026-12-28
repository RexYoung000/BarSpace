import AppKit
import BarSpaceCore
import BarSpaceSystem
import BarSpaceTransfer

@main @MainActor enum BarSpaceMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
