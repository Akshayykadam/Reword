import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private static let keyboardHeight: CGFloat = 250

    private let model = KeyboardModel()
    private var heightConstraint: NSLayoutConstraint?

    override func viewDidLoad() {
        super.viewDidLoad()
        Preferences.register()
        inputView?.allowsSelfSizing = true

        model.onNextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        model.onDismissKeyboard = { [weak self] in self?.dismissKeyboard() }
        model.onReadProxy = { [weak self] in self?.readProxyText() ?? "" }
        model.onReplaceProxy = { [weak self] original, replacement in
            self?.replaceProxyText(original: original, with: replacement) ?? false
        }
        model.hasFullAccessProvider = { [weak self] in self?.hasFullAccess ?? false }

        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.sizingOptions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)

        let height = view.heightAnchor.constraint(equalToConstant: Self.keyboardHeight)
        height.priority = UILayoutPriority(999)
        heightConstraint = height

        NSLayoutConstraint.activate([
            height,
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.needsGlobeButton = needsInputModeSwitchKey
        model.refreshFromProxy()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        model.refreshFromProxy()
    }

    private func readProxyText() -> String {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        return before + after
    }

    private func replaceProxyText(original: String, with replacement: String) -> Bool {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        let current = before + after
        guard !current.isEmpty else {
            textDocumentProxy.insertText(replacement)
            return true
        }
        if !after.isEmpty {
            textDocumentProxy.adjustTextPosition(byCharacterOffset: after.count)
        }
        let total = current.count
        for _ in 0..<total {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(replacement)
        return true
    }
}
