import AppKit

/// A scroll view without the empty square where two always visible scroll bars meet: the vertical
/// one reaches down to the edge. Whether the bars are always there is up to the system's settings.
open class FilledScrollView: NSScrollView {
	override open func tile() {
		super.tile()
		(documentView as? EditorView)?.uncoverLineStarts()
		guard scrollerStyle == .legacy, let vertical = verticalScroller, let horizontal = horizontalScroller,
		      hasVerticalScroller, hasHorizontalScroller, !vertical.isHidden, !horizontal.isHidden else { return }
		let corner = NSRect(x: vertical.frame.minX, y: horizontal.frame.minY, width: vertical.frame.width, height: horizontal.frame.height)
		// The system fills the square with a view of its own.
		for view in subviews where view !== vertical && view !== horizontal && view !== contentView && view.frame == corner { view.isHidden = true }
		vertical.frame.size.height = horizontal.frame.maxY - vertical.frame.minY
	}
}
