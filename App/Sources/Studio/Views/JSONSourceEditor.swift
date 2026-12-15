// Zero-dependency NSTextView monospaced JSON source editor for Plugin Studio.
// Provides: line number gutter, disabled smart quotes/dashes/autocorrect, lightweight JSON syntax coloring,
// error line highlighting + jump-to-line navigation, and preserved native Undo/Redo.
import AppKit
import SwiftUI

struct JSONSourceEditor: NSViewRepresentable {
    @Binding var text: String
    var highlightedErrorLine: Int?
    var scrollToLineRequest: (id: UUID, line: Int)?
    var onTextChange: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let contentSize = scrollView.contentSize
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let textView = StudioJSONTextView(frame: NSRect(origin: .zero, size: contentSize), textContainer: textContainer)
        textView.minSize = NSSize(width: 0, height: contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true

        // Strictly disable all automatic text mutations that corrupt JSON
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false

        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.delegate = context.coordinator

        scrollView.documentView = textView

        let ruler = LineNumberRulerView(textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        context.coordinator.textView = textView
        context.coordinator.ruler = ruler

        textView.string = text
        textView.errorLine = highlightedErrorLine
        ruler.errorLine = highlightedErrorLine
        context.coordinator.applyHighlighting(to: textView)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        if textView.string != text && !context.coordinator.isUpdatingFromView {
            let selectedRanges = textView.selectedRanges
            textView.string = text
            context.coordinator.applyHighlighting(to: textView)
            let maxLen = (text as NSString).length
            let clamped = selectedRanges.compactMap { rangeValue -> NSValue? in
                let r = rangeValue.rangeValue
                let loc = min(r.location, maxLen)
                let len = min(r.length, maxLen - loc)
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if !clamped.isEmpty {
                textView.selectedRanges = clamped
            }
            context.coordinator.ruler?.needsDisplay = true
        }

        if textView.errorLine != highlightedErrorLine {
            textView.errorLine = highlightedErrorLine
            context.coordinator.ruler?.errorLine = highlightedErrorLine
            textView.needsDisplay = true
            context.coordinator.ruler?.needsDisplay = true
        }

        if let req = scrollToLineRequest, req.id != context.coordinator.lastScrollRequestID {
            context.coordinator.lastScrollRequestID = req.id
            context.coordinator.scrollToLine(req.line, in: textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: JSONSourceEditor
        weak var textView: StudioJSONTextView?
        weak var ruler: LineNumberRulerView?
        var isUpdatingFromView = false
        var lastScrollRequestID: UUID?

        init(_ parent: JSONSourceEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? StudioJSONTextView else { return }
            let updated = textView.string
            applyHighlighting(to: textView)
            ruler?.needsDisplay = true
            isUpdatingFromView = true
            parent.text = updated
            parent.onTextChange(updated)
            isUpdatingFromView = false
        }

        func scrollToLine(_ line: Int, in textView: NSTextView) {
            let nsText = textView.string as NSString
            let targetLine = max(1, line)
            var currentLine = 1
            var index = 0
            while currentLine < targetLine && index < nsText.length {
                let lineRange = nsText.lineRange(for: NSRange(location: index, length: 0))
                index = NSMaxRange(lineRange)
                currentLine += 1
            }
            let clamped = min(index, nsText.length)
            let lineRange = nsText.lineRange(for: NSRange(location: clamped, length: 0))
            textView.setSelectedRange(NSRange(location: lineRange.location, length: 0))
            textView.scrollRangeToVisible(lineRange)
            textView.showFindIndicator(for: lineRange)
            textView.window?.makeFirstResponder(textView)
        }

        // Lightweight JSON token highlighting via layoutManager temporary attributes (never dirties UndoManager)
        func applyHighlighting(to textView: NSTextView) {
            guard let layoutManager = textView.layoutManager else { return }
            let source = textView.string
            let nsSource = source as NSString
            let fullRange = NSRange(location: 0, length: nsSource.length)
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
            guard fullRange.length > 0 else { return }

            let keyColor = NSColor.systemBlue
            let stringColor = NSColor.systemGreen
            let numberColor = NSColor.systemOrange
            let keywordColor = NSColor.systemPurple
            let punctColor = NSColor.secondaryLabelColor

            let utf16 = Array(source.utf16)
            let count = utf16.count
            let nsLength = nsSource.length
            var i = 0

            func addColor(_ color: NSColor, range: NSRange) {
                guard range.location >= 0, range.length > 0, range.location + range.length <= nsLength else { return }
                layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
            }

            while i < count {
                let c = utf16[i]
                if c == 0x22 { // '"'
                    let start = i
                    i += 1
                    while i < count {
                        if utf16[i] == 0x5C { // '\\'
                            i = min(i + 2, count)
                            continue
                        }
                        if utf16[i] == 0x22 {
                            i += 1
                            break
                        }
                        i += 1
                    }
                    let tokenRange = NSRange(location: start, length: i - start)
                    // Look ahead past whitespace for ':' to classify object key vs string value
                    var j = i
                    while j < count && (utf16[j] == 0x20 || utf16[j] == 0x09 || utf16[j] == 0x0A || utf16[j] == 0x0D) {
                        j += 1
                    }
                    let isKey = j < count && utf16[j] == 0x3A // ':'
                    addColor(isKey ? keyColor : stringColor, range: tokenRange)
                } else if c == 0x2D || (c >= 0x30 && c <= 0x39) { // '-' or 0..9
                    let start = i
                    i += 1
                    while i < count {
                        let ch = utf16[i]
                        if (ch >= 0x30 && ch <= 0x39) || ch == 0x2E || ch == 0x65 || ch == 0x45 || ch == 0x2B || ch == 0x2D {
                            i += 1
                        } else {
                            break
                        }
                    }
                    addColor(numberColor, range: NSRange(location: start, length: i - start))
                } else if (c >= 0x61 && c <= 0x7A) { // a..z (true, false, null)
                    let start = i
                    i += 1
                    while i < count && utf16[i] >= 0x61 && utf16[i] <= 0x7A { i += 1 }
                    let wordRange = NSRange(location: start, length: i - start)
                    if wordRange.location + wordRange.length <= nsLength {
                        let word = nsSource.substring(with: wordRange)
                        if word == "true" || word == "false" || word == "null" {
                            addColor(keywordColor, range: wordRange)
                        }
                    }
                } else if c == 0x7B || c == 0x7D || c == 0x5B || c == 0x5D || c == 0x3A || c == 0x2C {
                    addColor(punctColor, range: NSRange(location: i, length: 1))
                    i += 1
                } else {
                    i += 1
                }
            }
        }
    }
}

final class StudioJSONTextView: NSTextView {
    var errorLine: Int?

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let errorLine, errorLine > 0, let layoutManager else { return }
        let nsText = string as NSString
        guard nsText.length > 0 else { return }

        var currentLine = 1
        var index = 0
        while currentLine < errorLine && index < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: index, length: 0))
            index = NSMaxRange(lineRange)
            currentLine += 1
        }
        guard currentLine == errorLine else { return }
        let targetIndex = min(index, max(0, nsText.length - 1))
        let glyphIndex = layoutManager.glyphIndexForCharacter(at: targetIndex)
        var lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        lineRect.origin.x = bounds.minX
        lineRect.origin.y += textContainerOrigin.y
        lineRect.size.width = bounds.width
        NSColor.systemRed.withAlphaComponent(0.12).setFill()
        lineRect.fill()
    }
}

final class LineNumberRulerView: NSRulerView {
    private weak var textView: NSTextView?
    var errorLine: Int?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 40

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refresh),
            name: NSText.didChangeNotification,
            object: textView
        )
        if let clipView = textView.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(refresh),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func refresh() {
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.55).setFill()
        rect.fill()

        // Right separator
        NSColor.separatorColor.setStroke()
        let sep = NSBezierPath()
        sep.move(to: NSPoint(x: bounds.maxX - 0.5, y: rect.minY))
        sep.line(to: NSPoint(x: bounds.maxX - 0.5, y: rect.maxY))
        sep.lineWidth = 1
        sep.stroke()

        guard let textView, let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }

        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let nsText = textView.string as NSString

        // Count lines before visible start
        var lineNumber = 1
        var scan = 0
        while scan < charRange.location {
            let lineRange = nsText.lineRange(for: NSRange(location: scan, length: 0))
            scan = NSMaxRange(lineRange)
            lineNumber += 1
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let errorAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.systemRed,
        ]

        var index = charRange.location
        let end = NSMaxRange(charRange)

        if nsText.length == 0 {
            drawLineNumber(1, y: textView.textContainerInset.height - visibleRect.origin.y, attrs: errorLine == 1 ? errorAttrs : normalAttrs)
            return
        }

        while index < end {
            let lineRange = nsText.lineRange(for: NSRange(location: index, length: 0))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineRange.location)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let y = lineRect.minY + textView.textContainerInset.height - visibleRect.origin.y
            let isError = errorLine == lineNumber
            if isError {
                NSColor.systemRed.withAlphaComponent(0.14).setFill()
                NSRect(x: 0, y: y, width: ruleThickness - 1, height: lineRect.height).fill()
            }
            drawLineNumber(lineNumber, y: y + (lineRect.height - font.pointSize) * 0.3, attrs: isError ? errorAttrs : normalAttrs)
            index = NSMaxRange(lineRange)
            lineNumber += 1
        }
    }

    private func drawLineNumber(_ number: Int, y: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let label = "\(number)" as NSString
        let size = label.size(withAttributes: attrs)
        let point = NSPoint(x: ruleThickness - size.width - 7, y: y)
        label.draw(at: point, withAttributes: attrs)
    }
}
