import SwiftUI
import UIKit

/// SwiftUI manages the bar. TextKit manages the editing session, including
/// preedit text that must not be replaced while the keyboard is composing.
struct ComposerInput: UIViewRepresentable {
    private static let verticalInset: CGFloat = 11
    static var singleLineHeight: CGFloat {
        max(44, ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight + 2 * verticalInset))
    }

    let store: Store
    let chat: String
    let revision: Int
    let enabled: Bool
    @Binding var focus: Bool
    let maxLines: Int
    let label: String
    let commit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = ComposerTextView()
        view.delegate = context.coordinator
        view.compositionChanged = { [weak coordinator = context.coordinator] field in
            coordinator?.textViewDidChange(field)
        }
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = UIEdgeInsets(top: Self.verticalInset, left: 0, bottom: Self.verticalInset, right: 0)
        view.contentInsetAdjustmentBehavior = .never
        view.alwaysBounceVertical = false
        view.showsHorizontalScrollIndicator = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = "composer.input"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.apply(self, to: view)
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.pendingFocus?.cancel()
        view.delegate = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        if uiView.textStorage.length == 0 {
            return CGSize(width: width, height: Self.singleLineHeight)
        }
        let insets = uiView.textContainerInset
        let maximum = ceil(font.lineHeight * CGFloat(maxLines) + insets.top + insets.bottom)
        // Avoid laying out an entire pasted document to measure a six-line viewport.
        let height = uiView.textStorage.length > 1024 ? maximum :
            uiView.sizeThatFits(CGSize(width: width, height: maximum)).height
        return CGSize(width: width, height: max(44, min(maximum, ceil(height))))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        private var input: ComposerInput
        private var installed = false
        private var applying = false
        private var requestedFocus = false
        fileprivate var pendingFocus: Task<Void, Never>?

        init(_ input: ComposerInput) { self.input = input }

        private var current: Bool {
            input.chat == input.store.current.id && input.revision == input.store.draftRevision
        }

        func apply(_ next: ComposerInput, to view: UITextView) {
            let switched = input.store !== next.store || input.chat != next.chat
            let replace = !installed || switched || input.revision != next.revision
            input = next
            installed = true
            applying = true
            defer { applying = false }
            if view.accessibilityLabel != next.label { view.accessibilityLabel = next.label }
            if view.isUserInteractionEnabled != next.enabled { view.isUserInteractionEnabled = next.enabled }
            if replace && current {
                if view.markedTextRange != nil { view.unmarkText() }
                if switched || view.text != next.store.draft {
                    view.text = next.store.draft
                    view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
                    if view.textStorage.length == 0 { view.setContentOffset(.zero, animated: false) }
                    view.invalidateIntrinsicContentSize()
                }
            }

            // Changing first responder during updateUIView can synchronously
            // trigger a second focus/layout transaction. Only act on an edge.
            let desired = next.focus && next.enabled
            guard desired != requestedFocus else { return }
            requestedFocus = desired
            pendingFocus?.cancel()
            pendingFocus = Task { @MainActor [weak self, weak view] in
                guard let self, let view, view.delegate === self, !Task.isCancelled,
                      self.requestedFocus == desired else { return }
                if desired && !view.isFirstResponder {
                    if !view.becomeFirstResponder() {
                        self.requestedFocus = false
                        self.input.focus = false
                    }
                } else if !desired && view.isFirstResponder {
                    view.resignFirstResponder()
                }
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard !applying, current, input.enabled else { return }
            requestedFocus = true
            if !input.focus { input.focus = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard !applying else { return }
            requestedFocus = false
            if current {
                if textView.markedTextRange == nil { publish(textView) }
                else { input.store.composing = false }
            }
            if input.focus { input.focus = false }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !applying, current else { return }
            guard (textView as? ComposerTextView)?.changingMarkedText != true else { return }
            textView.invalidateIntrinsicContentSize()
            if textView.markedTextRange != nil {
                if !input.store.composing { input.store.composing = true }
                return
            }
            publish(textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            compositionEnded(in: textView)
        }

        private func compositionEnded(in textView: UITextView) {
            // Some keyboards unmark without a final text change. Wait for
            // TextKit to finish, then recheck the current session and range.
            guard !applying, current, input.store.composing, textView.markedTextRange == nil else { return }
            Task { @MainActor [weak self, weak textView] in
                guard let self, let textView, textView.delegate === self, self.current,
                      self.input.store.composing, textView.markedTextRange == nil else { return }
                self.publish(textView)
            }
        }

        private func publish(_ view: UITextView) {
            let store = input.store
            if store.composing { store.composing = false }
            let value = view.text ?? ""
            if value != store.draft { input.commit(value) }
        }
    }
}

private final class ComposerTextView: UITextView {
    var compositionChanged: ((UITextView) -> Void)?
    private(set) var changingMarkedText = false

    override func insertText(_ text: String) {
        // A candidate replaces the marked range. UIKit can call the delegate
        // while that range still exists and omit a final change notification.
        guard markedTextRange != nil, !changingMarkedText else {
            super.insertText(text)
            return
        }
        changingMarkedText = true
        super.insertText(text)
        changingMarkedText = false
        compositionChanged?(self)
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        // UIKit may deliver a change before the marked range is installed.
        let nested = changingMarkedText
        changingMarkedText = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        changingMarkedText = nested
        if !nested { compositionChanged?(self) }
    }

    override func unmarkText() {
        let hadMarkedText = markedTextRange != nil
        super.unmarkText()
        if hadMarkedText && !changingMarkedText { compositionChanged?(self) }
    }
}
