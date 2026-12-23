import CoreGraphics
import SwiftUI
import UIKit

/// Computes screen-vs-keyboard split ratios across iPhone, iPad, and folded near-square ("laptop") postures.
/// When aspect ratio is between 0.8 and 1.25 (`isFoldedPosture == true`), splits strictly 50/50 at the midline
/// so no UI control crosses the fold hinge per SPEC §2.3.
public struct DeviceLayout: Equatable, Sendable {
    public let containerSize: CGSize
    public let isPad: Bool
    public let isFoldedPosture: Bool
    public let screenRatio: CGFloat
    public let bottomDeckRatio: CGFloat

    @MainActor
    public init(containerSize: CGSize) {
        self.init(containerSize: containerSize, idiom: UIDevice.current.userInterfaceIdiom)
    }

    public init(containerSize: CGSize, idiom: UIUserInterfaceIdiom) {
        self.containerSize = containerSize
        self.isPad = (idiom == .pad)

        let w = max(1, containerSize.width)
        let h = max(1, containerSize.height)
        let aspect = w / h

        if aspect >= 0.80 && aspect <= 1.25 && min(w, h) >= 300 {
            self.isFoldedPosture = true
            self.screenRatio = 0.50
            self.bottomDeckRatio = 0.50
        } else if idiom == .pad {
            self.isFoldedPosture = false
            self.screenRatio = 0.65
            self.bottomDeckRatio = 0.35
        } else {
            self.isFoldedPosture = false
            self.screenRatio = 0.55
            self.bottomDeckRatio = 0.45
        }
    }

    public var screenHeight: CGFloat {
        floor(containerSize.height * screenRatio)
    }

    public var bottomDeckHeight: CGFloat {
        max(0, containerSize.height - screenHeight)
    }

    public var usesCompactPhoneKeyLayer: Bool {
        containerSize.width < 440
    }
}
