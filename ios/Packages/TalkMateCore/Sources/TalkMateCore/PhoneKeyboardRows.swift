import Foundation

/// Apple's four iPhone rows, using the measurements in Hex's KeyboardLayout.swift.
/// The bottom inset is measured from the edge iOS gives the extension above the globe.
public struct PhoneKeyboardRows: Equatable, Sendable {
    public let landscape: Bool
    public let sideInset: CGFloat
    /// Apple's landscape lettering fits the shorter caps on iOS 26.
    public var fontScale: CGFloat { landscape ? 0.875 : 1 }
    let capHeight: CGFloat
    let gap: CGFloat
    let bottomInset: CGFloat
    public var height: CGFloat { 4 * capHeight + 3 * gap + bottomInset }

    /// Until the keyboard is in a window, use a regular iPhone.
    public init(longSide: CGFloat?, landscape: Bool, iOS26: Bool, look: KeyboardLook) {
        self.landscape = landscape
        let homeButton = longSide.map { $0 < 700 } ?? false
        sideInset = landscape ? (homeButton ? 72 : 4) : 6.5
        if landscape {
            capHeight = iOS26 && !homeButton ? 82.0 / 3 : 32
            gap = 8
            bottomInset = iOS26 || homeButton ? 4 : 2
            return
        }

        // The signed look specifies a standard portrait row. Preserve its adjustment
        // on every screen size without changing the measured gaps or bottom inset.
        let key: KeyboardLook.KeySize = iOS26 ? .rowHeightOlder : .rowHeight
        let standard = KeyboardLook.builtIn.key(.phone, key) ?? 0
        let adjustment = CGFloat((look.key(.phone, key) ?? standard) - standard)
        gap = homeButton ? 12 : 11
        if homeButton {
            capHeight = 42 + adjustment
            bottomInset = 4
        } else if let longSide, longSide >= 900 {
            capHeight = 45 + adjustment
            bottomInset = iOS26 ? 5 : 7
        } else {
            // On iOS 27 Apple's bottom row extends four points past our edge.
            // Share the difference equally so the space bar stays as tall as the letters.
            capHeight = (iOS26 ? 43 : 42) + adjustment
            bottomInset = iOS26 ? 3 : 0
        }
    }

    /// Split each gap midway and extend the last touch area through the bottom inset.
    /// Scale both together if iOS gives the keyboard a different height during rotation.
    public func row(_ index: Int, in availableHeight: CGFloat) -> (top: CGFloat, bottom: CGFloat, capY: CGFloat, capHeight: CGFloat) {
        let scale = availableHeight / height
        let pitch = capHeight + gap
        let y = CGFloat(index) * pitch
        let top = index == 0 ? 0 : (y - gap / 2) * scale
        let bottom = index == 3 ? availableHeight : (CGFloat(index + 1) * pitch - gap / 2) * scale
        return (top, bottom, y * scale, capHeight * scale)
    }
}
