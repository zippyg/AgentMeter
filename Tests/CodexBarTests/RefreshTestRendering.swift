import AppKit
import PDFKit
import SwiftUI

@MainActor
enum RefreshTestRendering {
    static func panel(_ root: some View, width: CGFloat = 820) -> NSPanel {
        let frame = NSRect(x: -10000, y: -10000, width: width, height: 680)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: root)
        panel.contentView = view
        panel.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        panel.display()
        return panel
    }

    static func text(in root: some View, width: CGFloat) -> String {
        let renderer = ImageRenderer(content: root)
        renderer.proposedSize = ProposedViewSize(width: width, height: 680)
        let data = NSMutableData()
        renderer.render { size, draw in
            guard let consumer = CGDataConsumer(data: data) else { return }
            var rect = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &rect, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
        }
        return PDFDocument(data: data as Data)?.string ?? ""
    }
}
