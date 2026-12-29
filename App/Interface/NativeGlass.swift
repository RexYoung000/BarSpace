import SwiftUI

@available(macOS 26.0, *)
extension Shape {
    /// Fade only the glass. Hiding the background from accessibility can also
    /// hide the enclosing scroll area on macOS.
    func nativeGlass(opacity: Int) -> some View {
        Color.clear.glassEffect(.regular, in: self)
            .opacity(Double(opacity) / 100)
            .allowsHitTesting(false)
    }
}
