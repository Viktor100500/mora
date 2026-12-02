import UIKit
import ObjectiveC

/// Rounds the height every SwiftUI List row and section header or footer asks for up to
/// a whole point, in every list of the app.
///
/// Rows with wrapped text are 102.333 or 64.333 pt tall, so later headers and rows sit at
/// fractional positions. UIKit places the first row of such a section at a rounded
/// position and the rows after it at the exact one, which leaves a one-pixel gap that
/// shows the black list background between two rows. With whole heights every position
/// is whole and the gap cannot appear. The extra third of a point is not visible.
///
/// SwiftUI's cells are `UICollectionViewListCell` subclasses sized by
/// `preferredLayoutAttributesFitting(_:)`; the original runs first, then the height is
/// rounded. If a future iOS renames the classes, nothing is changed.
@MainActor enum ListRowRounding {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        let selector = #selector(UICollectionViewCell.preferredLayoutAttributesFitting(_:))
        for name in ["SwiftUI.ListCollectionViewCell", "SwiftUI.ListCollectionViewHeaderFooter"] {
            guard let cls = NSClassFromString(name), let method = class_getInstanceMethod(cls, selector) else { continue }
            typealias Original = @convention(c) (AnyObject, Selector, UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let rounded: @convention(block) (AnyObject, UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes = { cell, attributes in
                let result = original(cell, selector, attributes)
                result.frame.size.height = result.frame.size.height.rounded(.up)
                return result
            }
            let implementation = imp_implementationWithBlock(rounded)
            // Inherited from UIKit: add the override to SwiftUI's class only.
            if !class_addMethod(cls, selector, implementation, method_getTypeEncoding(method)) {
                method_setImplementation(method, implementation)
            }
        }
    }
}
