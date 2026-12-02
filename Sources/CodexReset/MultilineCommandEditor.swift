import SwiftUI
import AppKit

/// 原生多行指令编辑器：NSTextView + NSScrollView。
/// - 自动换行、多行粘贴、中文输入法、Undo/Redo、标准编辑快捷键；
/// - Enter 只换行；高度随内容增长，达到上限后内部滚动；
/// - 关闭智能引号/破折号/自动替换，避免改写 Prompt。
struct MultilineCommandEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude)
        // 保持 Prompt 原样，避免系统智能标点改变命令/代码。
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.string = text
        textView.delegate = context.coordinator
        scrollView.documentView = textView

        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        scrollView.contentView.postsBoundsChangedNotifications = true
        context.coordinator.scheduleMeasure()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.parent = self
        // 输入法组合期间不要覆盖正在编辑的 marked text。
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            let end = (text as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
        }
        context.coordinator.scheduleMeasure()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MultilineCommandEditor
        weak var textView: NSTextView?
        weak var scrollView: NSScrollView?
        private var measureWorkItem: DispatchWorkItem?

        init(_ parent: MultilineCommandEditor) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            measureWorkItem?.cancel()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            if !textView.hasMarkedText() {
                parent.text = textView.string
            }
            scheduleMeasure()
        }

        @objc func boundsChanged() {
            scheduleMeasure()
        }

        func scheduleMeasure() {
            measureWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.measure() }
            measureWorkItem = item
            DispatchQueue.main.async(execute: item)
        }

        private func measure() {
            guard let textView, let scrollView else { return }
            let width = max(scrollView.contentSize.width, 1)
            if abs(textView.frame.width - width) > 0.5 {
                textView.frame.size.width = width
            }
            guard let container = textView.textContainer,
                  let layoutManager = textView.layoutManager else { return }
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
                + textView.textContainerInset.height * 2 + 2
            let clamped = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.measuredHeight - clamped) > 0.5 {
                parent.measuredHeight = clamped
            }
        }
    }
}
