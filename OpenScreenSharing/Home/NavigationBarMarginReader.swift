#if os(iOS)
import SwiftUI
import UIKit

struct NavigationBarMarginReader: UIViewRepresentable {
    @Binding var margin: CGFloat

    func makeUIView(context: Context) -> ReaderView {
        ReaderView()
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = { value in
            if abs(margin - value) > 0.5 {
                margin = value
            }
        }
        view.report()
    }

    final class ReaderView: UIView {
        var onChange: ((CGFloat) -> Void)?
        private var lastReported: CGFloat?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) {
            fatalError()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        func report() {
            let controller = sequence(first: self as UIResponder, next: \.next).lazy.compactMap { $0 as? UIViewController }.first
            guard let bar = controller?.navigationController?.navigationBar else { return }
            let safeArea = bar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? bar.safeAreaInsets.right : bar.safeAreaInsets.left
            let value = bar.directionalLayoutMargins.leading - safeArea
            guard value > 0 else { return }
            if let lastReported, abs(lastReported - value) <= 0.5 { return }
            lastReported = value
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(value)
            }
        }
    }
}
#endif
