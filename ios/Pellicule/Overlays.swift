import UIKit

/// Étiquette posée en haut de l'image, qui s'efface toute seule.
final class NoticeBox: UIView {
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private var token = 0

    init() {
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
        titleLabel.textColor = Palette.ink
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.6
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        detailLabel.textColor = Palette.inkDim
        detailLabel.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        stack.axis = .vertical
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        backgroundColor = Palette.card
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        alpha = 0
        isUserInteractionEnabled = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ title: String, _ detail: String, hold: TimeInterval = 0.7) {
        titleLabel.text = title
        detailLabel.text = detail
        token += 1
        let token = token
        layer.removeAllAnimations()
        alpha = 0
        transform = CGAffineTransform(translationX: 0, y: 8)
        UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction], animations: {
            self.alpha = 1
            self.transform = .identity
        }, completion: { _ in
            guard token == self.token else { return }
            UIView.animate(withDuration: 0.35, delay: hold, options: [.allowUserInteraction], animations: { self.alpha = 0 })
        })
        UIAccessibility.post(notification: .announcement, argument: title)
    }
}

/// Repère du point touché. Toujours blanc avec une ombre : lisible sur une image claire comme sur une image sombre.
final class FocusRing: UIView {
    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        layer.cornerRadius = 36
        layer.borderWidth = 2
        layer.borderColor = UIColor.white.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.6
        layer.shadowRadius = 2
        layer.shadowOffset = .zero
        alpha = 0
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(at p: CGPoint) {
        layer.removeAllAnimations()
        center = p
        alpha = 1
        transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
        UIView.animate(withDuration: 0.2, animations: {
            self.transform = .identity
        }, completion: { done in
            guard done else { return }
            UIView.animate(withDuration: 0.3, delay: 0.7, options: [], animations: { self.alpha = 0 })
        })
    }
}

/// Zone nette du flou, en coordonnées 0–1 de l'image. En la déplaçant, la netteté se resserre puis s'ouvre.
final class SharpZone {
    /// Où elle va, et où elle en est pendant l'animation.
    private(set) var target = CGPoint(x: 0.5, y: 0.5)
    private(set) var drawn = CGPoint(x: 0.5, y: 0.5)
    private(set) var spread: CGFloat = 1
    private let tween = Tween()

    /// `step` : à chaque étape de l'animation.
    func move(to n: CGPoint, animated: Bool, step: @escaping () -> Void) {
        target = n
        guard animated else {
            settle()
            return step()
        }
        let from = drawn
        tween.run(duration: 0.56) { [weak self] t in
            guard let self else { return }
            let move = decelerate(t / 0.45, 2)
            self.drawn = CGPoint(x: from.x + (n.x - from.x) * move, y: from.y + (n.y - from.y) * move)
            self.spread = t < 0.3 ? 1 - 0.75 * (t / 0.3) : 0.25 + 0.75 * decelerate((t - 0.3) / 0.7, 1.6)
            step()
        }
    }

    func settle() {
        tween.cancel()
        drawn = target
        spread = 1
    }
}

extension CGRect {
    /// Le plus grand rectangle aux proportions `aspect` (largeur / hauteur) au centre de celui-ci.
    func fitting(_ aspect: CGFloat) -> CGRect {
        let w = min(width, height * aspect).rounded()
        let h = (w / aspect).rounded()
        return CGRect(x: (midX - w / 2).rounded(), y: (midY - h / 2).rounded(), width: w, height: h)
    }
}

/// Point touché dans une vue, de 0 à 1.
extension UIView {
    func fraction(of p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x / max(1, bounds.width), 0), 1), y: min(max(p.y / max(1, bounds.height), 0), 1))
    }
}

/// Étiquette avec marges intérieures (messages temporaires).
final class PaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 9, left: 16, bottom: 9, right: 16)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom)
    }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines n: Int) -> CGRect {
        let r = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: n)
        return r.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
    }
}
