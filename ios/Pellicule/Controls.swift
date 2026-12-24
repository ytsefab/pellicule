import UIKit

/**
 Bouton plein aux coins arrondis : une icône ou un petit cadre aux proportions d'un format,
 un titre et un détail, tous facultatifs. Couleurs inversées quand l'option est active.
 */
final class CardButton: UIControl {
    private let icon = UIImageView()
    private let shape = UIView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()

    var isOn = false {
        didSet { refresh() }
    }

    /// `ratio` : largeur / hauteur du petit cadre dessiné au-dessus du titre.
    init(label: String, symbol: String? = nil, title: String? = nil, ratio: CGFloat? = nil) {
        super.init(frame: .zero)
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        icon.contentMode = .center
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        shape.layer.borderWidth = 2
        shape.layer.cornerRadius = 5
        // Hauteur fixe : les titres restent alignés quelles que soient les proportions dessinées.
        let shapeBox = UIView()
        shapeBox.isHidden = ratio == nil
        shape.translatesAutoresizingMaskIntoConstraints = false
        shapeBox.addSubview(shape)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.75
        detailLabel.font = .systemFont(ofSize: 13, weight: .medium)
        detailLabel.isHidden = true

        let stack = UIStackView(arrangedSubviews: [icon, shapeBox, titleLabel, detailLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 5
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let r = ratio ?? 1
        let height = min(40, 34 / r)
        NSLayoutConstraint.activate([
            shapeBox.heightAnchor.constraint(equalToConstant: 40),
            shapeBox.widthAnchor.constraint(equalTo: shape.widthAnchor),
            shape.centerXAnchor.constraint(equalTo: shapeBox.centerXAnchor),
            shape.centerYAnchor.constraint(equalTo: shapeBox.centerYAnchor),
            shape.heightAnchor.constraint(equalToConstant: height),
            shape.widthAnchor.constraint(equalToConstant: height * r),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
        ])
        isAccessibilityElement = true
        accessibilityLabel = label
        show(symbol: symbol, title: title)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(symbol: String?, title: String?, detail: String? = nil) {
        icon.image = symbol.flatMap { UIImage(systemName: $0) }
        icon.isHidden = symbol == nil
        titleLabel.text = title
        titleLabel.isHidden = title == nil
        detailLabel.text = detail
        detailLabel.isHidden = detail == nil
        refresh()
    }

    private func refresh() {
        let color = isOn ? Palette.bg : Palette.ink
        backgroundColor = isOn ? Palette.ink : Palette.card
        icon.tintColor = color
        titleLabel.textColor = color
        detailLabel.textColor = isOn ? Palette.bg : Palette.inkDim
        shape.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        accessibilityTraits = isOn ? [.button, .selected] : .button
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refresh()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }
}

/// Onglet sous l'image : souligné quand il est ouvert, avec un point quand il contient un réglage actif.
final class TabButton: UIControl {
    private let label = UILabel()
    private let line = UIView()
    private let dot = UIView()

    init(title: String) {
        super.init(frame: .zero)
        label.text = title
        label.font = .systemFont(ofSize: 16, weight: .semibold)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        line.backgroundColor = Palette.accent
        line.layer.cornerRadius = 1.5
        dot.backgroundColor = Palette.accent
        dot.layer.cornerRadius = 3
        for v in [label, line, dot] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -20),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 3),
            dot.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 3),
            dot.topAnchor.constraint(equalTo: label.topAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        isAccessibilityElement = true
        accessibilityLabel = title
        show(active: false, value: nil)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    var isOpen = false {
        didSet { refresh() }
    }

    /// `value` : le réglage en cours, lu par VoiceOver.
    func show(active: Bool, value: String?) {
        dot.isHidden = !active
        accessibilityValue = value
    }

    private func refresh() {
        label.textColor = isOpen ? Palette.ink : Palette.inkDim
        line.isHidden = !isOpen
        accessibilityTraits = isOpen ? [.button, .selected] : .button
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.55 : 1 }
    }
}

/// Vignette de filtre, dans l'onglet Filtres.
final class FilterChip: UIControl {
    let thumb = UIImageView()
    private let ring = UIView()
    private let label = UILabel()

    var isChosen = false {
        didSet { refresh() }
    }

    init(title: String) {
        super.init(frame: .zero)
        ring.layer.cornerRadius = 20
        ring.layer.cornerCurve = .continuous
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 16
        thumb.layer.cornerCurve = .continuous
        thumb.backgroundColor = Palette.card
        thumb.tintColor = Palette.ink
        label.text = title
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)

        for v in [ring, thumb, label] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 70),
            ring.topAnchor.constraint(equalTo: topAnchor),
            ring.centerXAnchor.constraint(equalTo: centerXAnchor),
            ring.widthAnchor.constraint(equalToConstant: 68),
            thumb.topAnchor.constraint(equalTo: ring.topAnchor, constant: 4),
            thumb.bottomAnchor.constraint(equalTo: ring.bottomAnchor, constant: -4),
            thumb.leadingAnchor.constraint(equalTo: ring.leadingAnchor, constant: 4),
            thumb.trailingAnchor.constraint(equalTo: ring.trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: ring.bottomAnchor, constant: 1),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isAccessibilityElement = true
        accessibilityLabel = title
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        ring.layer.borderWidth = isChosen ? 2.5 : 0
        ring.layer.borderColor = Palette.accent.resolvedColor(with: traitCollection).cgColor
        label.textColor = isChosen ? Palette.ink : Palette.inkDim
        accessibilityTraits = isChosen ? [.button, .selected] : .button
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refresh()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}

/// Déclencheur : large pastille de couleur, qui s'enfonce au toucher.
final class ShutterButton: UIControl {
    private let cross = UIImageView(image: UIImage(systemName: "xmark"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.accent
        cross.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        cross.tintColor = Palette.onAccent
        cross.contentMode = .center
        cross.isHidden = true
        addSubview(cross)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "Prendre la photo"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        cross.frame = bounds
    }

    /// Pendant le compte à rebours, une croix apparaît (toucher = annuler).
    var isArmed = false {
        didSet {
            cross.isHidden = !isArmed
            accessibilityLabel = isArmed ? "Annuler le minuteur" : "Prendre la photo"
        }
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: isHighlighted ? 0.09 : 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            }
        }
    }
}

/// Dernière photo : une icône tant qu'aucune photo n'a été prise, puis sa miniature.
final class GalleryButton: UIControl {
    private let imageView = UIImageView(image: UIImage(systemName: "photo.on.rectangle"))
    private let badge = UILabel()

    /// Nombre de photos prises mais pas enregistrées : signalé sur la miniature.
    var waiting = 0 {
        didSet {
            badge.isHidden = waiting == 0
            accessibilityValue = waiting == 0 ? nil : waiting == 1 ? "1 photo non enregistrée" : "\(waiting) photos non enregistrées"
        }
    }

    init(label: String) {
        super.init(frame: .zero)
        backgroundColor = Palette.card
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        clipsToBounds = true
        imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        imageView.tintColor = Palette.ink
        imageView.contentMode = .center
        imageView.clipsToBounds = true
        addSubview(imageView)
        badge.text = "!"
        badge.font = .systemFont(ofSize: 15, weight: .heavy)
        badge.textAlignment = .center
        badge.textColor = .white
        badge.backgroundColor = Palette.alert
        badge.layer.cornerRadius = 11
        badge.clipsToBounds = true
        badge.isHidden = true
        addSubview(badge)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = label
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        badge.frame = CGRect(x: bounds.width - 27, y: 5, width: 22, height: 22)
    }

    func showIcon() {
        imageView.image = UIImage(systemName: "photo.on.rectangle")
        imageView.contentMode = .center
    }

    func showPhoto(_ image: UIImage) {
        imageView.image = image
        imageView.contentMode = .scaleAspectFill
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}

/// Touches de zoom posées sur l'image. La touche active affiche le zoom exact (après un pincement).
final class ZoomBar: UIView {
    static let height: CGFloat = 44
    private static let buttonWidth: CGFloat = 52
    private var steps: [CGFloat] = []
    private var buttons: [UIButton] = []

    var onSelect: ((CGFloat) -> Void)?

    init() {
        super.init(frame: .zero)
        backgroundColor = Palette.card
        layer.cornerRadius = ZoomBar.height / 2
        show(1, steps: Lenses.single.steps)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `steps` : touches de la caméra ouverte. Quatre touches sont un peu plus étroites, pour tenir sur une image étroite.
    func show(_ zoom: CGFloat, steps: [CGFloat]) {
        if steps != self.steps { build(steps) }
        let shown = (zoom * 10).rounded() / 10
        let active = steps.lastIndex { $0 <= shown } ?? 0
        for (i, b) in buttons.enumerated() {
            let on = i == active
            let number = on ? shown : steps[i]
            let whole = number == number.rounded()
            let text = String(format: whole ? "%.0f" : "%.1f", Double(number)).replacingOccurrences(of: ".", with: ",")
            b.setTitle(text + "×", for: .normal)
            b.setTitleColor(on ? Palette.bg : Palette.ink, for: .normal)
            b.backgroundColor = on ? Palette.ink : .clear
            b.accessibilityLabel = number < 1 ? "Zoom \(text), ultra grand-angle" : "Zoom \(text)"
            b.accessibilityTraits = on ? [.button, .selected] : .button
        }
    }

    private func build(_ steps: [CGFloat]) {
        self.steps = steps
        buttons.forEach { $0.removeFromSuperview() }
        let w = steps.count > 3 ? 48 : ZoomBar.buttonWidth
        buttons = steps.indices.map { i in
            let b = UIButton(type: .custom)
            b.frame = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: ZoomBar.height)
            b.layer.cornerRadius = ZoomBar.height / 2
            b.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            b.tag = i
            b.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            addSubview(b)
            return b
        }
        frame.size = CGSize(width: CGFloat(steps.count) * w, height: ZoomBar.height)
    }

    @objc private func tapped(_ b: UIButton) {
        onSelect?(steps[b.tag])
    }
}

/// Vue dont le calque est une surface Metal : l'aperçu filtré y est dessiné directement.
final class PreviewView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        metalLayer.device = Renderer.shared.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = false
        metalLayer.colorspace = Look.outputSpace
        backgroundColor = Palette.card
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 2 pixels par point suffisent pour un aperçu et laissent de la marge au processeur graphique.
        let scale: CGFloat = 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    }
}
