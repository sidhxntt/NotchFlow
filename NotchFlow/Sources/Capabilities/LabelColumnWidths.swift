import CoreGraphics

/// The Settings label column's width, kept per page.
///
/// All pages used to share one number, reset when the page changed. A page
/// with longer labels could then be laid out with the shorter column of the
/// page before it (Agent, then Media), and its fixed-width labels ran under
/// their switches. Each page's labels now report under that page's own key, so
/// a measurement from the page being left can never size the page being
/// opened.
public struct LabelColumnWidths: Equatable, Sendable {
    public private(set) var widths: [String: CGFloat]

    public init(_ widths: [String: CGFloat] = [:]) { self.widths = widths }

    /// The column for `page`, or nil before its labels have been measured, so
    /// rows keep their own width for that one frame.
    public func width(for page: String) -> CGFloat? {
        guard let width = widths[page], width > 0 else { return nil }
        return width
    }

    /// Takes a fresh measurement: the pages it covers get its widths (which may
    /// be narrower than before, if a label got shorter), and pages it does not
    /// cover keep what they had.
    public func adopting(_ measured: LabelColumnWidths) -> LabelColumnWidths {
        var next = self
        next.widths.merge(measured.widths) { _, new in new }
        return next
    }

    /// Combines two sets of measurements, keeping each page's widest label.
    public mutating func merge(_ other: LabelColumnWidths) {
        widths.merge(other.widths) { max($0, $1) }
    }
}
