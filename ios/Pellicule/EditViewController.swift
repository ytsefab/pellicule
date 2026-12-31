import UIKit

/**
 Retouche d'une photo déjà enregistrée, avec les commandes de l'appareil photo et le même rendu.
 La photo de départ n'est que lue : « Enregistrer une copie » en crée une nouvelle.
 */
final class EditViewController: UIViewController {
    private let source: EditSource
    /// Met la retouche de côté puis ferme l'écran. Renvoie faux s'il y a déjà trop de photos en attente.
    private let onSave: (SourcePhoto, LookSettings) -> Bool

    private var loading: Progress?
    /// Change à chaque essai : une réponse en retard est ignorée.
    private var attempt = 0
    private var photo: SourcePhoto?
    private var panel: LookPanel?
    private var saving = false

    private let sharpZone = SharpZone()
    private var shownVignette: CGFloat = 0
    private let vignetteTween = Tween()
    private var seed = UInt32.random(in: 0...UInt32.max)
    private var showsOriginal = false

    // Aperçu redessiné seulement quand un réglage change, hors du fil principal, un dessin à la fois.
    private let drawQueue = DispatchQueue(label: "pellicule.retouche", qos: .userInteractive)
    private var drawing = false
    private var drawAgain = false

    private let previewFrame = UIView()
    private let previewView = PreviewView()
    private let focusRing = FocusRing()
    private let notice = NoticeBox()
    private let messageBox = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let messageLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let redrawButton = CardButton(label: "Autre tirage de la fuite et des poussières", symbol: "dice", title: "Tirage", compact: true)
    private let cancelButton = CardButton(label: "Annuler la retouche", symbol: "xmark")
    private let originalButton = CardButton(label: "Voir l’original", symbol: "eye")
    private let saveButton = UIButton(type: .custom)
    private let controls = UIStackView()

    private var rowGap: NSLayoutConstraint?
    private var rowBottom: NSLayoutConstraint!
    private var saveHeight: NSLayoutConstraint!
    private var buttonSizes: [NSLayoutConstraint] = []

    init(source: EditSource, onSave: @escaping (SourcePhoto, LookSettings) -> Bool) {
        self.source = source
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { loading?.cancel() }

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    // MARK: - Écran

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Palette.bg
        previewFrame.clipsToBounds = true
        previewFrame.layer.cornerCurve = .continuous
        previewFrame.isHidden = true
        previewFrame.isAccessibilityElement = true
        previewFrame.accessibilityLabel = "Photo à retoucher"
        previewFrame.accessibilityTraits = .image
        previewView.frame = previewFrame.bounds
        previewView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        previewFrame.addSubview(previewView)
        previewFrame.addSubview(focusRing)
        view.addSubview(previewFrame)

        messageLabel.font = .systemFont(ofSize: 16)
        messageLabel.textColor = Palette.ink
        messageLabel.numberOfLines = 0
        messageLabel.textAlignment = .center
        spinner.color = Palette.inkDim
        retryButton.setTitle("Réessayer", for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        retryButton.setTitleColor(Palette.onAccent, for: .normal)
        retryButton.backgroundColor = Palette.accent
        retryButton.layer.cornerRadius = 22
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 22, bottom: 0, right: 22)
        retryButton.addTarget(self, action: #selector(load), for: .touchUpInside)
        messageBox.axis = .vertical
        messageBox.alignment = .center
        messageBox.spacing = 20
        for v in [spinner, messageLabel, retryButton] { messageBox.addArrangedSubview(v) }

        originalButton.show(symbol: "eye", title: nil, detail: "Original")
        originalButton.addTarget(self, action: #selector(originalDown), for: .touchDown)
        originalButton.addTarget(self, action: #selector(originalUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        redrawButton.addTarget(self, action: #selector(redrawEffects), for: .touchUpInside)
        saveButton.setTitle("Enregistrer une copie", for: .normal)
        saveButton.setTitleColor(Palette.onAccent, for: .normal)
        saveButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        saveButton.titleLabel?.adjustsFontSizeToFitWidth = true
        saveButton.titleLabel?.minimumScaleFactor = 0.7
        saveButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        saveButton.backgroundColor = Palette.accent
        saveButton.accessibilityHint = "Crée une nouvelle photo. L’originale ne change pas."
        saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)
        for b in [cancelButton, originalButton, saveButton] { controls.addArrangedSubview(b) }
        controls.alignment = .center
        controls.spacing = 8

        for v in [messageBox, controls, notice] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let safe = view.safeAreaLayoutGuide
        let m = Metrics.regular
        buttonSizes = [cancelButton.widthAnchor.constraint(equalToConstant: m.button), cancelButton.heightAnchor.constraint(equalToConstant: m.button),
                       originalButton.heightAnchor.constraint(equalToConstant: m.button)]
        saveHeight = saveButton.heightAnchor.constraint(equalToConstant: m.button)
        rowBottom = controls.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -m.bottom)
        NSLayoutConstraint.activate(buttonSizes + [
            saveHeight, rowBottom,
            originalButton.widthAnchor.constraint(equalToConstant: 72),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            messageBox.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -60),
            messageBox.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 36),
            messageBox.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -36),
            retryButton.heightAnchor.constraint(equalToConstant: 44),
            notice.topAnchor.constraint(equalTo: safe.topAnchor, constant: 26),
            notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 26),
            notice.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -26),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        let press = UILongPressGestureRecognizer(target: self, action: #selector(onPress(_:)))
        press.minimumPressDuration = 0.25
        for g in [tap, pan, press] { previewFrame.addGestureRecognizer(g) }

        // Rien ne se dessine en arrière-plan : l'aperçu est refait au retour.
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: UIApplication.didBecomeActiveNotification, object: nil)
        updateButtons()
        load()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let m = Metrics.fitting(view)
        panel?.apply(m)
        rowGap?.constant = m.rowGap
        rowBottom.constant = -m.bottom
        for c in buttonSizes { c.constant = m.button }
        saveHeight.constant = m.button
        saveButton.layer.cornerRadius = m.button / 2
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPreview()
    }

    private func layoutPreview() {
        guard let photo, let panel else { return }
        let margin: CGFloat = 12
        let top = max(view.safeAreaInsets.top, margin)
        let area = CGRect(x: margin, y: top, width: view.bounds.width - 2 * margin, height: panel.frame.minY - margin - top)
        guard area.height > 0, area.width > 0 else { return }
        let frame = area.fitting(showsOriginal ? photo.aspect : aspect)
        guard previewFrame.frame != frame else { return }
        previewFrame.frame = frame
        previewFrame.layer.cornerRadius = min(30, min(frame.width, frame.height) / 5)
        previewFrame.layoutIfNeeded()
        redraw()
    }

    // MARK: - Chargement

    @objc private func load() {
        attempt += 1
        let attempt = attempt
        show(message: "Ouverture de la photo…", working: true)
        loading = source.load { [weak self] photo in
            DispatchQueue.main.async {
                guard let self, attempt == self.attempt else { return }
                self.loading = nil
                if let photo {
                    self.open(photo)
                } else {
                    self.show(message: "Cette photo n’a pas pu être ouverte. Si elle est dans iCloud, vérifie ta connexion, puis réessaie.", working: false)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, attempt == self.attempt, self.loading != nil else { return }
            self.show(message: "Ouverture de la photo…\n\nElle est peut-être dans iCloud. Son téléchargement peut prendre un moment.", working: true)
        }
    }

    private func show(message: String, working: Bool) {
        messageLabel.text = message
        messageBox.isHidden = false
        retryButton.isHidden = working
        working ? spinner.startAnimating() : spinner.stopAnimating()
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func open(_ photo: SourcePhoto) {
        self.photo = photo
        spinner.stopAnimating()
        messageBox.isHidden = true
        previewFrame.isHidden = false

        let screen = UIScreen.main.bounds
        let shapes = EditViewController.formats.map { format in format.ratio(for: photo.aspect, screen: screen.width / screen.height) }
        let panel = LookPanel(LookChoices(), formats: EditViewController.formats, shapes: shapes, extra: redrawButton)
        self.panel = panel
        panel.dateNote = photo.taken == nil ? "Date du jour : la photo n’indique pas la sienne" : nil
        panel.onChange = { [weak self] animated in self?.changed(animated: animated) }
        panel.onFormat = { [weak self] in self?.formatChanged() }
        panel.onAnnounce = { [weak self] title, detail, hold in self?.notice.show(title, detail, hold: hold) }
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(panel, belowSubview: notice)
        let gap = controls.topAnchor.constraint(equalTo: panel.bottomAnchor, constant: Metrics.regular.rowGap)
        rowGap = gap
        NSLayoutConstraint.activate([
            gap,
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        panel.showThumbs(of: photo.preview)
        updateButtons()
        view.setNeedsLayout()
        notice.show("Photo ouverte", "L’originale ne sera pas modifiée", hold: 2.2)
    }

    // MARK: - Réglages

    /// D'abord la photo entière : l'ouvrir ne la recadre pas.
    private static let formats = [PhotoFormat(label: "Entier", title: "Photo entière", ratio: nil)] + FORMATS

    private var hasChanges: Bool {
        guard let c = panel?.choices else { return false }
        return c.filter != 0 || !c.effectsOn.isEmpty || c.blurMode != .off || c.format != 0
    }

    private var shownFormat = 0
    private var aspect: CGFloat { aspect(of: panel?.choices.format ?? 0) }

    private func aspect(of format: Int) -> CGFloat {
        guard let photo else { return 1 }
        guard format > 0 else { return photo.aspect }
        let screen = UIScreen.main.bounds
        return EditViewController.formats[format].ratio(for: photo.aspect, screen: screen.width / screen.height)
    }

    private func changed(animated: Bool) {
        guard let panel else { return }
        if panel.choices.blurMode == .off { sharpZone.settle() }
        updateButtons()
        let target = panel.choices.vignette
        vignetteTween.cancel()
        guard animated, abs(target - shownVignette) > 0.001 else {
            shownVignette = target
            return redraw()
        }
        let from = shownVignette
        vignetteTween.run(duration: 0.22) { [weak self] t in
            self?.shownVignette = from + (target - from) * t
            self?.redraw()
        }
    }

    private func formatChanged() {
        guard let photo, let panel else { return }
        // La zone nette reste sur le même détail de la photo, quel que soit le cadrage.
        func visible(_ aspect: CGFloat) -> CGSize { CGSize(width: min(1, aspect / photo.aspect), height: min(1, photo.aspect / aspect)) }
        let old = visible(aspect(of: shownFormat)), new = visible(aspect)
        shownFormat = panel.choices.format
        let p = sharpZone.target
        func move(_ v: CGFloat, _ k: CGFloat) -> CGFloat { min(max(0.5 + (v - 0.5) * k, 0), 1) }
        sharpZone.move(to: CGPoint(x: move(p.x, old.width / new.width), y: move(p.y, old.height / new.height)), animated: false) {}
        updateButtons()
        layoutPreview()
        redraw()
    }

    /// Réglages affichés, ou ceux de la photo à enregistrer : sans les étapes d'animation.
    private func settings(final: Bool) -> LookSettings {
        guard let panel else { return LookSettings() }
        var s = panel.choices.settings()
        if !final { s.vignette = shownVignette }
        s.stamp = panel.choices.effectsOn.contains(.date) ? photo?.taken?.stamp ?? Look.stamp(for: Date()) : nil
        s.seed = seed
        s.focus = final ? sharpZone.target : sharpZone.drawn
        s.spread = final ? 1 : sharpZone.spread
        s.aspect = aspect
        return s
    }

    private func updateButtons() {
        let on = panel?.choices.effectsOn ?? []
        redrawButton.isEnabled = on.contains(.leak) || on.contains(.dust)
        originalButton.isEnabled = photo != nil && hasChanges
        saveButton.isEnabled = hasChanges && !saving
        saveButton.alpha = saveButton.isEnabled ? 1 : 0.4
    }

    @objc private func redrawEffects() {
        seed = UInt32.random(in: 0...UInt32.max)
        redraw()
    }

    // MARK: - Aperçu

    @objc private func redraw() {
        guard let photo, previewFrame.bounds.width > 0 else { return }
        guard !drawing else {
            drawAgain = true
            return
        }
        drawing = true
        let look = showsOriginal ? nil : settings(final: false)
        let layer = previewView.metalLayer
        let size = layer.drawableSize
        drawQueue.async { [weak self] in
            if !AppActivity.shared.isBackground, size.width > 0, size.height > 0 {
                let image = Look.fill(photo.preview, size)
                Renderer.shared.draw(look.map { Look.render(image, $0, grainOffset: .zero) } ?? image, in: layer)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.drawing = false
                if self.drawAgain {
                    self.drawAgain = false
                    self.redraw()
                }
            }
        }
    }

    private func setOriginal(_ on: Bool) {
        guard photo != nil, on != showsOriginal else { return }
        showsOriginal = on
        originalButton.isOn = on
        focusRing.alpha = 0
        if on { notice.show("Original", "Relâche pour retrouver la retouche", hold: 1.2) }
        layoutPreview()
        redraw()
    }

    @objc private func originalDown() {
        if !UIAccessibility.isVoiceOverRunning { setOriginal(true) }
    }

    /// VoiceOver ne maintient pas un bouton : un toucher montre l'original, un autre revient à la retouche.
    @objc private func originalUp() {
        setOriginal(UIAccessibility.isVoiceOverRunning ? !showsOriginal : false)
    }

    // MARK: - Gestes sur l'image

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        guard let panel, panel.choices.blurMode != .off, !showsOriginal else { return }
        let p = g.location(in: previewFrame)
        sharpZone.move(to: previewFrame.fraction(of: p), animated: true) { [weak self] in self?.redraw() }
        focusRing.show(at: p)
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: previewFrame)
        if g.state == .ended, abs(t.x) > 56, abs(t.x) > abs(t.y) * 1.5 { panel?.moveFilter(t.x < 0 ? 1 : -1) }
    }

    @objc private func onPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began: if hasChanges { setOriginal(true) }
        case .ended, .cancelled, .failed: setOriginal(false)
        default: break
        }
    }

    // MARK: - Fin

    @objc private func save() {
        guard let photo, hasChanges, !saving else { return }
        saving = onSave(photo, settings(final: true))
        updateButtons()
        guard !saving else { return }
        let alert = UIAlertController(title: "Trop de photos en attente", message: "Laisse Pellicule finir de les enregistrer, puis réessaie.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func cancel() {
        leave { [weak self] in self?.dismiss(animated: true) }
    }

    /// Quitte la retouche. S'il y a quelque chose à perdre, demande d'abord.
    func leave(_ then: @escaping () -> Void) {
        guard !saving, presentedViewController == nil else { return }
        guard hasChanges else {
            attempt += 1
            loading?.cancel()
            return then()
        }
        let alert = UIAlertController(title: "Abandonner la retouche ?", message: "La photo d’origine reste dans Photos, inchangée.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Continuer la retouche", style: .cancel))
        alert.addAction(UIAlertAction(title: "Abandonner", style: .destructive) { _ in then() })
        present(alert, animated: true)
    }

    override func accessibilityPerformEscape() -> Bool {
        cancel()
        return true
    }
}
