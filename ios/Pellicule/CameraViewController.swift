import AVFoundation
import AVKit
import PhotosUI
import UIKit

private enum FlashMode: Int {
    case off = 0
    case on = 1
    case auto = 2

    var title: String { ["Désactivé", "Activé", "Automatique"][rawValue] }
    var symbol: String { self == .off ? "bolt.slash.fill" : "bolt.fill" }
    /// Mot affiché sous l'éclair.
    var short: String { ["Non", "Oui", "Auto"][rawValue] }
    var device: AVCaptureDevice.FlashMode { [AVCaptureDevice.FlashMode.off, .on, .auto][rawValue] }
}

final class CameraViewController: UIViewController, UIGestureRecognizerDelegate {
    private let camera = Camera()
    private let shared = SharedLook()
    private let tracker = OrientationTracker()
    private let defaults = UserDefaults.standard
    private let pipeline = PhotoPipeline()

    // Réglages (mémorisés)
    private var timerSeconds = 0
    private var flashMode = FlashMode.off
    private lazy var panel = LookPanel(restoredChoices(), formats: FORMATS, shapes: FORMATS.map { $0.ratio ?? screenShape }, extra: doubleButton)
    private var screenShape: CGFloat { UIScreen.main.bounds.width / UIScreen.main.bounds.height }

    // Affichage
    private let sharpZone = SharpZone()
    private var previewAspect: CGFloat = 0.75
    private var shownVignette: CGFloat = 0
    /// Tirage de la fuite et des poussières, renouvelé après chaque photo.
    private var seed = UInt32.random(in: 0...UInt32.max)
    /// Double exposition demandée. Jamais mémorisée : l'app s'ouvre pour une photo simple, sauf si une première prise attend.
    private var double = false
    private var firstWaiting = false
    private let vignetteTween = Tween()

    // Prise de vue
    private var cameraReady = false
    private var cameraStarting = false
    private var switching = false
    /// Du déclenchement à l'écriture de l'original sur disque.
    private var busy = false
    /// Du déclenchement à la réception de l'image : la caméra ne doit pas être coupée entre les deux.
    private var capturing = false
    /// La dernière photo ou la feuille de partage est ouverte.
    private var covered = false
    private var failureShown = false
    private var failureWaiting = false
    private var toastWaiting: String?
    private var countdownLeft = 0
    private var countdownTimer: Timer?
    private var lastPhoto: Data?
    private var lastPhotoDate = Date.distantPast
    private var savedBrightness: CGFloat?
    private var pinchStart: CGFloat = 1
    private var pinched = false

    // Utilisés par le fil de l'aperçu
    private var metalLayer: CAMetalLayer!
    private var grainOffset = CGPoint.zero
    private var grainTime: CFTimeInterval = 0
    private var thumbTime: CFTimeInterval = 0

    // Vues
    private let flashButton = CardButton(label: "Flash", symbol: FlashMode.off.symbol)
    private let timerButton = CardButton(label: "Minuteur", symbol: "timer")
    private let doubleButton = CardButton(label: "Double exposition", symbol: "square.on.square", title: "Double", compact: true)
    private let firstButton = FirstShotButton()
    private let previewFrame = UIView()
    private let previewView = PreviewView()
    private let blinkView = UIView()
    private let focusRing = FocusRing()
    private let notice = NoticeBox()
    private let countdownBox = UIView()
    private lazy var titleTop = notice.topAnchor.constraint(equalTo: previewFrame.topAnchor, constant: 14)
    private let countdownLabel = UILabel()
    private let permissionPanel = UIView()
    private let permissionLabel = UILabel()
    private let permissionButton = UIButton(type: .system)
    private let zoomBar = ZoomBar()
    private let galleryButton = GalleryButton(label: "Voir la dernière photo. Appui long pour partager.")
    private let switchButton = CardButton(label: "Changer de caméra", symbol: "arrow.triangle.2.circlepath")
    private let shutter = ShutterButton()
    private let screenFlash = UIView()
    private let toastLabel = PaddedLabel()

    private var rowGap: NSLayoutConstraint!
    private var rowBottom: NSLayoutConstraint!
    private var shutterHeight: NSLayoutConstraint!
    private var buttonSizes: [NSLayoutConstraint] = []

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    // MARK: - Cycle de vie

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Palette.bg
        restorePrefs()
        buildViews()
        setupGestures()
        setupActions()

        metalLayer = previewView.metalLayer
        camera.onFrame = { [weak self] frame in self?.drawFrame(frame) }
        camera.onState = { [weak self] state in self?.cameraChanged(state) }
        pipeline.onSaved = { [weak self] jpeg, thumb, info in self?.photoSaved(jpeg, thumb, info) }
        pipeline.onFailed = { [weak self] jpeg, thumb, date in self?.photoFailed(jpeg, thumb, date) }
        pipeline.onFirst = { [weak self] ghost, found in self?.firstChanged(ghost, found: found) }
        pipeline.onBlocked = { [weak self] in self?.photosBlocked() }
        pipeline.start()

        updateFlashUi()
        updateTimerUi()
        updateDoubleUi()
        updateVignette(animated: false)
        tracker.onChange = { [weak self] in self?.pushLook() }   // La date et le cadre se tournent avec le téléphone.

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(openedFromControl), name: .openCamera, object: nil)
        center.addObserver(self, selector: #selector(dayChanged), name: .NSCalendarDayChanged, object: nil)
        center.addObserver(self, selector: #selector(subjectAreaChanged), name: .AVCaptureDeviceSubjectAreaDidChange, object: nil)

        // Boutons de volume = déclencheur (iOS 17.2 et plus).
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { [weak self] event in
                if event.phase == .began { self?.onShutter() }
            }
            view.addInteraction(interaction)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        tracker.start()
        covered = false
        checkCamera()
        showWaitingMessages()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let m = Metrics.fitting(view)
        panel.apply(m)
        rowGap.constant = m.rowGap
        rowBottom.constant = -m.bottom
        shutterHeight.constant = m.shutter
        for c in buttonSizes { c.constant = m.button }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPreviewFrame()
    }

    @objc private func appDidEnterBackground() {
        AppActivity.shared.set(background: true)
        cancelCountdown()
        updateCameraRunning()
        tracker.stop()
    }

    @objc private func appWillEnterForeground() {
        AppActivity.shared.set(background: false)
        tracker.start()
        if cameraReady { updateCameraRunning() } else { checkCamera() }
    }

    @objc private func appDidBecomeActive() {
        pipeline.resume()
        showWaitingMessages()
    }

    /// Bouton du centre de contrôle : ferme la photo affichée pour montrer l'appareil photo. Un partage ou
    /// une question restent ouverts : les fermer répondrait à la place de l'utilisateur. Une retouche commencée
    /// n'est abandonnée qu'avec son accord.
    @objc private func openedFromControl() {
        var top = presentedViewController
        while let next = top?.presentedViewController { top = next }
        switch top {
        case is PhotoViewController, is PHPickerViewController: dismiss(animated: false)
        case let editor as EditViewController: editor.leave { self.dismiss(animated: false) }
        default: break
        }
    }

    /// La caméra ne tourne que si l'aperçu est visible, mais n'est jamais coupée pendant une prise de vue.
    private func updateCameraRunning() {
        if !AppActivity.shared.isBackground, !covered {
            if cameraReady { camera.resume() }
        } else if !capturing {
            camera.pause()
        }
    }

    /// Envoyé hors du fil principal.
    @objc private func dayChanged() {
        DispatchQueue.main.async { self.pushLook() }
    }

    @objc private func subjectAreaChanged() {
        camera.resetFocus()
    }

    // MARK: - Construction de l'écran

    private func buildViews() {
        previewFrame.backgroundColor = Palette.card
        previewFrame.clipsToBounds = true
        previewFrame.layer.cornerRadius = 30
        previewFrame.layer.cornerCurve = .continuous

        blinkView.backgroundColor = .black
        blinkView.alpha = 0
        blinkView.isUserInteractionEnabled = false

        // En haut de l'image, près de l'objectif : le sujet reste visible.
        countdownLabel.font = .monospacedDigitSystemFont(ofSize: 72, weight: .bold)
        countdownLabel.textAlignment = .center
        countdownLabel.textColor = Palette.ink
        countdownLabel.translatesAutoresizingMaskIntoConstraints = false
        countdownBox.addSubview(countdownLabel)
        countdownBox.backgroundColor = Palette.card
        countdownBox.layer.cornerRadius = 22
        countdownBox.layer.cornerCurve = .continuous
        countdownBox.isHidden = true
        countdownBox.isUserInteractionEnabled = false

        buildPermissionPanel()

        for v in [previewView, blinkView, notice, countdownBox, permissionPanel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            previewFrame.addSubview(v)
        }
        previewFrame.addSubview(focusRing)

        let controls = buildControls()

        screenFlash.backgroundColor = Palette.flash
        screenFlash.isHidden = true

        toastLabel.font = .systemFont(ofSize: 14, weight: .medium)
        toastLabel.textColor = Palette.bg
        toastLabel.backgroundColor = Palette.ink
        toastLabel.layer.cornerRadius = 16
        toastLabel.clipsToBounds = true
        toastLabel.numberOfLines = 0
        toastLabel.textAlignment = .center
        toastLabel.alpha = 0
        toastLabel.isUserInteractionEnabled = false

        // L'aperçu et le zoom sont placés à la main (selon le format). Le zoom est hors de l'aperçu :
        // deux touchers rapprochés ne doivent pas y changer de caméra.
        view.addSubview(previewFrame)
        view.addSubview(zoomBar)
        view.addSubview(firstButton)
        for v in [panel, controls, toastLabel, screenFlash] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }

        let m = Metrics.regular
        rowGap = controls.topAnchor.constraint(equalTo: panel.bottomAnchor, constant: m.rowGap)
        rowBottom = controls.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -m.bottom)
        NSLayoutConstraint.activate([
            rowGap, rowBottom,
            previewView.topAnchor.constraint(equalTo: previewFrame.topAnchor),
            previewView.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor),
            previewView.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: previewFrame.trailingAnchor),
            blinkView.topAnchor.constraint(equalTo: previewFrame.topAnchor),
            blinkView.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor),
            blinkView.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor),
            blinkView.trailingAnchor.constraint(equalTo: previewFrame.trailingAnchor),
            permissionPanel.topAnchor.constraint(equalTo: previewFrame.topAnchor),
            permissionPanel.bottomAnchor.constraint(equalTo: previewFrame.bottomAnchor),
            permissionPanel.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor),
            permissionPanel.trailingAnchor.constraint(equalTo: previewFrame.trailingAnchor),

            titleTop,
            notice.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor, constant: 14),
            notice.trailingAnchor.constraint(lessThanOrEqualTo: previewFrame.trailingAnchor, constant: -14),
            countdownBox.centerXAnchor.constraint(equalTo: previewFrame.centerXAnchor),
            countdownBox.topAnchor.constraint(equalTo: previewFrame.topAnchor, constant: 12),
            countdownBox.widthAnchor.constraint(equalTo: countdownLabel.widthAnchor, constant: 32),
            countdownBox.heightAnchor.constraint(equalToConstant: 76),
            countdownLabel.centerXAnchor.constraint(equalTo: countdownBox.centerXAnchor),
            countdownLabel.centerYAnchor.constraint(equalTo: countdownBox.centerYAnchor),

            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),

            toastLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 22),
            toastLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),

            screenFlash.topAnchor.constraint(equalTo: view.topAnchor),
            screenFlash.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            screenFlash.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            screenFlash.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func buildPermissionPanel() {
        permissionPanel.backgroundColor = Palette.card
        permissionPanel.isHidden = true
        let message = permissionLabel
        message.font = .systemFont(ofSize: 16)
        message.textColor = Palette.ink
        message.numberOfLines = 0
        message.textAlignment = .center
        permissionButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        permissionButton.setTitleColor(Palette.onAccent, for: .normal)
        permissionButton.backgroundColor = Palette.accent
        permissionButton.layer.cornerRadius = 22
        permissionButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 22, bottom: 0, right: 22)
        let stack = UIStackView(arrangedSubviews: [message, permissionButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        permissionPanel.addSubview(stack)
        NSLayoutConstraint.activate([
            permissionButton.heightAnchor.constraint(equalToConstant: 44),
            stack.centerYAnchor.constraint(equalTo: permissionPanel.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: permissionPanel.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: permissionPanel.trailingAnchor, constant: -32),
        ])
    }

    private func buildControls() -> UIView {
        let row = UIStackView(arrangedSubviews: [galleryButton, flashButton, shutter, timerButton, switchButton])
        row.alignment = .center
        row.distribution = .equalSpacing
        for b in [galleryButton, flashButton, timerButton, switchButton] {
            buttonSizes += [b.widthAnchor.constraint(equalToConstant: Metrics.regular.button),
                            b.heightAnchor.constraint(equalToConstant: Metrics.regular.button)]
        }
        shutterHeight = shutter.heightAnchor.constraint(equalToConstant: Metrics.regular.shutter)
        NSLayoutConstraint.activate(buttonSizes + [shutterHeight, shutter.widthAnchor.constraint(equalToConstant: 97)])
        return row
    }

    // MARK: - Gestes et boutons

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        tap.require(toFail: doubleTap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        pinch.delegate = self
        for g in [tap, doubleTap, pan, pinch] { previewFrame.addGestureRecognizer(g) }

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(onGalleryLongPress(_:)))
        galleryButton.addGestureRecognizer(longPress)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    private func setupActions() {
        flashButton.addTarget(self, action: #selector(onFlash), for: .touchUpInside)
        timerButton.addTarget(self, action: #selector(onTimer), for: .touchUpInside)
        doubleButton.addTarget(self, action: #selector(onDouble), for: .touchUpInside)
        firstButton.addTarget(self, action: #selector(askAboutFirst), for: .touchUpInside)
        panel.onChange = { [weak self] animated in
            guard let self else { return }
            if self.panel.choices.blurMode == .off { self.sharpZone.settle() }
            self.updateVignette(animated: animated)
        }
        panel.onFormat = { [weak self] in
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) { self?.layoutPreviewFrame() }
        }
        panel.onCommit = { [weak self] in self?.savePrefs() }
        panel.onAnnounce = { [weak self] title, detail, hold in self?.notice.show(title, detail, hold: hold) }
        panel.onEffectsOff = { [weak self] in
            guard let self, self.pipeline.first == nil else { return }   // Une première prise déjà faite est une photo : elle reste.
            self.double = false
            self.updateDoubleUi()
        }
        zoomBar.onSelect = { [weak self] zoom in
            guard let self else { return }
            self.camera.setZoom(zoom)
            self.updateZoomBar()
        }
        shutter.addTarget(self, action: #selector(onShutter), for: .touchUpInside)
        switchButton.addTarget(self, action: #selector(switchCamera), for: .touchUpInside)
        galleryButton.addTarget(self, action: #selector(openLastPhoto), for: .touchUpInside)
        permissionButton.addTarget(self, action: #selector(onPermissionButton), for: .touchUpInside)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        guard permissionPanel.isHidden else { return }
        focus(at: g.location(in: previewFrame))
    }

    @objc private func onDoubleTap() {
        guard permissionPanel.isHidden else { return }
        switchCamera()
    }

    /// Le glissement se juge à la distance parcourue : un geste lent change aussi de filtre.
    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            pinched = false
        case .ended:
            let t = g.translation(in: previewFrame)
            if !pinched, abs(t.x) > 56, abs(t.x) > abs(t.y) * 1.5 {
                panel.moveFilter(t.x < 0 ? 1 : -1)
            }
        default:
            break
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinched = true
            pinchStart = camera.zoom
        case .changed:
            camera.setZoom(pinchStart * g.scale)
            updateZoomBar()
        default:
            break
        }
    }

    private func updateZoomBar() {
        zoomBar.show(camera.zoom, steps: camera.lenses.steps)
    }

    @objc private func onFlash() {
        flashMode = FlashMode(rawValue: (flashMode.rawValue + 1) % 3) ?? .off
        updateFlashUi()
        savePrefs()
    }

    @objc private func onTimer() {
        timerSeconds = timerSeconds == 0 ? 3 : (timerSeconds == 3 ? 10 : 0)
        updateTimerUi()
        savePrefs()
    }

    // MARK: - Double exposition

    @objc private func onDouble() {
        guard !busy else { return }
        guard pipeline.first == nil else { return askAboutFirst() }
        double.toggle()
        notice.show(double ? "Double exposition" : "Photo simple", double ? "Deux prises, une seule photo" : "Double exposition éteinte", hold: double ? 1.6 : 0.7)
        updateDoubleUi()
    }

    private func firstChanged(_ ghost: CIImage?, found: Bool) {
        shared.ghost = ghost
        if pipeline.first != nil {
            // Image arrivée en retard, alors que l'utilisateur est repassé en photo simple.
            guard found || double else { return pipeline.saveFirstAlone() }
            double = true
            if found {
                firstWaiting = true
                showWaitingMessages()
            } else {
                notice.show("Première prise gardée", "Cadre la seconde par-dessus", hold: 1.6)
                if pipeline.first?.memory != nil { toast("Il n’y a plus de place : la première prise sera perdue si Pellicule se ferme.") }
            }
        }
        updateDoubleUi()
        showBars(!zoomBar.isHidden)
        placeZoomBar()
    }

    /// Toucher « 1re prise », ou réouverture de l'app avec une première prise en attente.
    @objc private func askAboutFirst() {
        let found = firstWaiting
        guard pipeline.first != nil, !busy else { return }
        guard presentedViewController == nil, view.window != nil, !AppActivity.shared.isBackground else { return }
        firstWaiting = false
        cancelCountdown()
        let alert = UIAlertController(title: found ? "Double exposition en cours" : "Première prise",
                                      message: found ? "Pellicule a gardé la première prise. Il manque la seconde." : "Elle attend la seconde pour faire une seule photo.",
                                      preferredStyle: .alert)
        func add(_ title: String, _ style: UIAlertAction.Style = .default, _ action: @escaping () -> Void = {}) {
            alert.addAction(UIAlertAction(title: title, style: style) { _ in
                action()
                self.updateDoubleUi()
                DispatchQueue.main.async { self.showWaitingMessages() }
            })
        }
        add("Continuer", .cancel)
        add("L’enregistrer seule") {
            self.double = false
            self.pipeline.saveFirstAlone()
        }
        add(found ? "Abandonner et supprimer" : "Supprimer et refaire", .destructive) {
            if found { self.double = false }
            self.pipeline.discardFirst()
        }
        present(alert, animated: true)
    }

    // MARK: - Réglages affichés

    private func updateVignette(animated: Bool) {
        let target = panel.choices.vignette
        vignetteTween.cancel()
        guard animated, abs(target - shownVignette) > 0.001 else {
            shownVignette = target
            pushLook()
            return
        }
        let from = shownVignette
        vignetteTween.run(duration: 0.22) { [weak self] t in
            self?.shownVignette = from + (target - from) * t
            self?.pushLook()
        }
    }

    private func updateDoubleUi() {
        let waiting = pipeline.first != nil
        doubleButton.isOn = double
        doubleButton.accessibilityValue = waiting ? "Première prise faite" : double ? "Allumé" : "Éteint"
        shutter.step = waiting ? 2 : double ? 1 : 0
        panel.extraState = double ? ("Double exposition", !waiting) : nil
    }

    /**
     Taille et place de l'aperçu selon le format : le plus grand possible dans l'espace libre
     au-dessus des commandes, sans jamais passer dessous.
     */
    private func layoutPreviewFrame() {
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let margin: CGFloat = 12
        let top = max(view.safeAreaInsets.top, margin)
        let area = CGRect(x: margin, y: top, width: b.width - 2 * margin, height: panel.frame.minY - margin - top)
        guard area.height > 0 else { return }
        let aspect = FORMATS[panel.choices.format].ratio ?? b.width / b.height
        let frame = area.fitting(aspect)
        if previewFrame.frame != frame {
            previewFrame.frame = frame
            previewFrame.layoutIfNeeded()
        }
        placeZoomBar()
        if abs(aspect - previewAspect) > 0.0001 {
            previewAspect = aspect
            pushLook()
        }
    }

    /// En bas à gauche de l'image, ou juste au-dessus de la date quand elle passerait dessous.
    /// Le rappel de la première prise se pose au-dessus, avec la même règle.
    private func placeZoomBar() {
        let frame = previewFrame.frame
        let date = Look.stampArea(in: frame.size, shared.get())?.offsetBy(dx: frame.minX, dy: frame.minY)
        func place(_ size: CGSize, above bottom: CGFloat) -> CGPoint {
            var box = CGRect(origin: CGPoint(x: frame.minX + 14, y: bottom - size.height), size: size)
            if let date, date.insetBy(dx: -8, dy: -8).intersects(box) { box.origin.y = date.minY - 8 - size.height }
            return box.origin
        }
        zoomBar.frame.origin = place(zoomBar.frame.size, above: frame.maxY - 14)
        firstButton.frame.origin = place(firstButton.frame.size, above: zoomBar.frame.minY - 8)
    }

    /// Commandes posées sur l'image : cachées pendant le décompte et derrière un message.
    private func showBars(_ visible: Bool) {
        zoomBar.isHidden = !visible
        firstButton.isHidden = !visible || pipeline.first == nil
    }

    private func updateFlashUi() {
        flashButton.show(symbol: flashMode.symbol, title: nil, detail: flashMode.short)
        flashButton.accessibilityValue = flashMode.title
        flashButton.isOn = flashMode != .off
    }

    private func updateTimerUi() {
        let on = timerSeconds > 0
        timerButton.show(symbol: on ? nil : "timer", title: on ? "\(timerSeconds) s" : nil)
        timerButton.accessibilityValue = on ? "\(timerSeconds) secondes" : "Désactivé"
        timerButton.isOn = on
    }

    /// Transmet les réglages affichés au fil de l'aperçu.
    private func pushLook() {
        var s = panel.choices.settings()
        s.vignette = shownVignette
        s.stamp = panel.choices.effectsOn.contains(.date) ? Look.stamp(for: Date()) : nil
        s.seed = seed
        s.orientation = tracker.orientation.rawValue
        s.focus = sharpZone.drawn
        s.spread = sharpZone.spread
        s.aspect = previewAspect
        shared.set(s)
        placeZoomBar()
    }

    /// Réglages de la photo : les valeurs visées, sans les étapes d'animation.
    private func photoSettings() -> LookSettings {
        var s = shared.get()
        s.vignette = panel.choices.vignette
        s.focus = sharpZone.target
        s.spread = 1
        if s.stamp != nil { s.stamp = Look.stamp(for: Date()) }
        return s
    }

    // MARK: - Mise au point

    private func focus(at p: CGPoint) {
        let n = previewFrame.fraction(of: p)
        if cameraReady {
            // L'aperçu est un recadrage centré de l'image 4:3 de la caméra.
            let cw = min(1, previewAspect / 0.75)
            let ch = min(1, 0.75 / previewAspect)
            camera.focus(atPreviewPoint: CGPoint(x: 0.5 + (n.x - 0.5) * cw, y: 0.5 + (n.y - 0.5) * ch))
        }

        // Le point touché devient aussi la zone nette du flou.
        sharpZone.move(to: n, animated: panel.choices.blurMode != .off) { [weak self] in self?.pushLook() }
        focusRing.show(at: p)
    }

    // MARK: - Aperçu en direct (fil de la caméra)

    private func drawFrame(_ frame: CIImage) {
        guard !AppActivity.shared.isBackground else { return }   // Processeur graphique interdit.
        let size = metalLayer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let frame = shared.ghost.map { Look.expose($0, frame) } ?? frame
        let image = Look.fill(frame, size)

        let now = CACurrentMediaTime()
        if now - grainTime >= 0.08 {
            grainTime = now
            grainOffset = CGPoint(x: CGFloat.random(in: 0..<1), y: CGFloat.random(in: 0..<1))
        }
        Renderer.shared.draw(Look.render(image, shared.get(), grainOffset: grainOffset), in: metalLayer)

        // Toutes les 2 s, les vignettes de filtres reprennent l'image de la caméra.
        if now - thumbTime >= 2 {
            thumbTime = now
            panel.showThumbs(of: frame)
        }
    }

    // MARK: - Caméra

    private func checkCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in
                DispatchQueue.main.async { self.checkCamera() }
            }
        default:
            showPanel("Pellicule a besoin de la caméra pour prendre des photos.", button: "Autoriser la caméra")
        }
    }

    /// Message à la place de l'aperçu : autorisation manquante, caméra interrompue ou en panne.
    private func showPanel(_ message: String, button: String? = nil) {
        cancelCountdown()
        let changed = permissionPanel.isHidden || permissionLabel.text != message
        permissionLabel.text = message
        permissionButton.setTitle(button, for: .normal)
        permissionButton.isHidden = button == nil
        permissionPanel.isHidden = false
        showBars(false)
        if changed { UIAccessibility.post(notification: .announcement, argument: message) }
    }

    private func hidePanel() {
        permissionPanel.isHidden = true
        showBars(countdownTimer == nil)
    }

    private func startCamera() {
        if cameraReady {
            updateCameraRunning()
            return
        }
        guard !cameraStarting else { return }
        cameraStarting = true
        camera.start(position: .back) { [weak self] ok in
            guard let self else { return }
            self.cameraStarting = false
            self.cameraReady = ok
            self.updateZoomBar()
            if ok {
                self.hidePanel()
                self.updateCameraRunning()
            } else {
                self.showPanel("Impossible d’ouvrir la caméra.", button: "Réessayer")
            }
        }
    }

    private func cameraChanged(_ state: Camera.State) {
        guard cameraReady else { return }
        switch state {
        case .running: hidePanel()
        case .interrupted(let message): showPanel(message)
        case .restarting: showPanel("La caméra s’est arrêtée. Relance en cours…")
        case .failed: showPanel("La caméra ne répond plus.", button: "Relancer la caméra")
        }
    }

    @objc private func onPermissionButton() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized, .notDetermined: checkCamera()
        default: openSettings()
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    @objc private func switchCamera() {
        guard cameraReady, !busy, !switching else { return }
        switching = true
        UIView.transition(with: switchButton, duration: 0.26, options: [.transitionFlipFromLeft, .allowUserInteraction], animations: {})
        camera.switchCamera { [weak self] _ in
            guard let self else { return }
            self.switching = false
            self.updateZoomBar()   // Chaque caméra garde son propre zoom.
        }
    }

    // MARK: - Prise de vue

    @objc private func onShutter() {
        if countdownTimer != nil {
            cancelCountdown()
            return
        }
        // Rien ne se déclenche derrière une photo ouverte, un message ou un aperçu arrêté.
        guard cameraReady, !busy, !switching, permissionPanel.isHidden, presentedViewController == nil else { return }
        guard !pipeline.isFull else { return showBlockedPhotos() }
        if timerSeconds > 0 { startCountdown() } else { capture() }
    }

    private func startCountdown() {
        countdownLeft = timerSeconds
        shutter.isArmed = true
        showBars(false)
        titleTop.constant = 96   // L'étiquette passe sous le décompte.
        countdownTick()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.countdownTick() }
        RunLoop.main.add(timer, forMode: .common)   // Continue pendant le défilement des filtres.
        countdownTimer = timer
    }

    private func countdownTick() {
        if countdownLeft <= 0 {
            if switching { return }   // La caméra change : on déclenche au battement suivant.
            cancelCountdown()
            capture()
            return
        }
        countdownLabel.text = "\(countdownLeft)"
        UIAccessibility.post(notification: .announcement, argument: "\(countdownLeft)")
        countdownBox.isHidden = false
        countdownLabel.alpha = 0.3
        countdownLabel.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        UIView.animate(withDuration: 0.3) {
            self.countdownLabel.alpha = 1
            self.countdownLabel.transform = .identity
        }
        countdownLeft -= 1
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownLeft = 0
        countdownBox.isHidden = true
        titleTop.constant = 14
        shutter.isArmed = false
        showBars(permissionPanel.isHidden)
    }

    private func capture() {
        guard cameraReady, !busy, !switching else { return }
        busy = true
        capturing = true
        pipeline.hold()
        let settings = photoSettings()
        let orientation = tracker.orientation
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        guard camera.isFront else {
            return shoot(flash: flashMode.device, screenFlash: false, settings, orientation)
        }
        switch flashMode {
        case .off: shoot(flash: .off, screenFlash: false, settings, orientation)
        case .on: shoot(flash: .off, screenFlash: true, settings, orientation)
        case .auto:
            camera.checkDarkness { [weak self] dark in self?.shoot(flash: .off, screenFlash: dark, settings, orientation) }
        }
    }

    private func shoot(flash: AVCaptureDevice.FlashMode, screenFlash: Bool, _ settings: LookSettings, _ orientation: CGImagePropertyOrientation) {
        let pipeline = self.pipeline
        let double = self.double
        let first = pipeline.first
        var ended = false   // Fil principal.
        let take = { [weak self] in
            self?.blink()
            self?.drawAgain()
            self?.camera.capture(flash: flash) { data in
                // Mise de côté sur disque avant toute autre chose.
                if let data {
                    if let first {
                        pipeline.addSecond(data, over: first, settings: settings, orientation: orientation)
                    } else if double {
                        pipeline.addFirst(data, settings: settings, orientation: orientation)
                    } else {
                        pipeline.add(data, settings: settings, orientation: orientation)
                    }
                }
                DispatchQueue.main.async {
                    guard !ended else { return }
                    ended = true
                    self?.captureEnded(ok: data != nil, screenFlash: screenFlash)
                }
            }
        }
        if screenFlash {
            showScreenFlash()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: take)
        } else {
            take()
        }
    }

    /// La photo part avec le tirage affiché ; la suivante en aura un autre. Le changement est caché par le noir du déclenchement.
    private func drawAgain() {
        seed = UInt32.random(in: 0...UInt32.max)
        pushLook()
    }

    private func captureEnded(ok: Bool, screenFlash: Bool) {
        if screenFlash { hideScreenFlash() }
        capturing = false
        updateCameraRunning()
        if !ok { toast("La photo n’a pas pu être prise. Réessaie.") }
        pipeline.releaseAfterFiles { self.busy = false }
    }

    private func photoSaved(_ jpeg: Data, _ thumb: CGImage?, _ info: PhotoJob.Info) {
        showThumbnail(jpeg, thumb, info.date)
        if info.edited == true { toast("Nouvelle photo enregistrée. L’originale n’a pas changé.") }
        galleryButton.waiting = pipeline.blocked.count
    }

    /// La photo est gardée : la miniature la montre avec un repère. Le message vient de `photosBlocked`.
    private func photoFailed(_ jpeg: Data?, _ thumb: CGImage?, _ date: Date) {
        showThumbnail(jpeg, thumb, date)
        galleryButton.waiting = pipeline.blocked.count
    }

    private func photosBlocked() {
        if failureShown {
            let n = pipeline.blocked.count
            toast(n == 1 ? "Photo gardée, pas encore enregistrée." : "\(n) photos gardées, pas encore enregistrées.")
        } else {
            showBlockedPhotos()
        }
    }

    /// Garde la photo la plus récente : une photo en retard peut finir après elle.
    private func showThumbnail(_ jpeg: Data?, _ thumb: CGImage?, _ date: Date) {
        guard date >= lastPhotoDate else { return }
        if jpeg != nil { lastPhotoDate = date }
        if let jpeg { lastPhoto = jpeg }
        if let thumb { galleryButton.showPhoto(UIImage(cgImage: thumb)) }
        galleryButton.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.55, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            self.galleryButton.transform = .identity
        }
    }

    // MARK: - Photos pas encore enregistrées

    private func showWaitingMessages() {
        if let text = toastWaiting {
            toastWaiting = nil
            toast(text)
        }
        if failureWaiting { showBlockedPhotos() }
        if firstWaiting { askAboutFirst() }
    }

    private func showBlockedPhotos() {
        let blocked = pipeline.blocked
        // D'abord les photos en échec ; celles qui sont peut-être déjà enregistrées, une par une.
        let failed = blocked.filter { $0.failure != .uncertain }
        guard let job = failed.last ?? blocked.first, let cause = job.failure else {
            failureWaiting = false
            if pipeline.isFull { toast("Trop de photos en attente. Laisse Pellicule finir de les enregistrer.") }
            return
        }
        guard presentedViewController == nil, view.window != nil, !AppActivity.shared.isBackground else {
            failureWaiting = true
            return
        }
        failureWaiting = false
        failureShown = true
        cancelCountdown()

        let count = cause == .uncertain ? 1 : failed.count
        let title: String
        if cause == .uncertain {
            title = "Photo peut-être déjà enregistrée"
        } else {
            title = count == 1 ? "Photo non enregistrée" : "\(count) photos non enregistrées"
        }
        // Photos que le disque n'a pas pu recevoir : perdues si l'app se ferme, et iOS la ferme quand une autorisation change.
        let fragile = failed.filter { $0.memory != nil }
        var message = cause == .denied && !fragile.isEmpty ? "Pellicule n’a pas le droit d’ajouter des photos." : cause.message
        if !fragile.isEmpty {
            message += fragile.count == 1
                ? "\n\nFaute de place, une photo n’a pas pu être mise de côté. Partage-la pour la garder ailleurs"
                : "\n\nFaute de place, \(fragile.count) photos n’ont pas pu être mises de côté. Partage-les pour les garder ailleurs"
            message += cause == .denied ? " avant de fermer Pellicule ou de changer l’autorisation." : " avant de fermer Pellicule."
        } else if cause != .uncertain {
            message += count == 1 ? "\n\nPellicule la garde en attendant." : "\n\nPellicule les garde en attendant."
        }
        if pipeline.isFull { message += "\n\nIl y a trop de photos en attente pour en prendre d’autres." }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        func add(_ title: String, _ style: UIAlertAction.Style = .default, _ action: @escaping () -> Void) {
            alert.addAction(UIAlertAction(title: title, style: style) { _ in action() })
        }
        if cause == .uncertain {
            add("Enregistrer à nouveau") { self.pipeline.saveAgain(job); self.nextBlockedPhoto() }
            add("Elle y est déjà") { self.pipeline.discard([job]); self.nextBlockedPhoto() }
        } else {
            if !fragile.isEmpty {
                add(fragile.count == 1 ? "Partager la photo" : "Partager les \(fragile.count) photos") { self.shareWaiting(fragile) }
            } else if cause == .denied {
                add("Ouvrir Réglages") { self.openSettings() }
            }
            add("Réessayer") { self.failureShown = false; self.pipeline.retry() }
        }
        add("Voir la photo") { self.pipeline.preview(job) { data in if let data { self.showPhoto(data) } } }
        if cause != .uncertain {
            add(count == 1 ? "Supprimer la photo" : "Supprimer les \(count) photos", .destructive) { self.confirmDiscard(failed) }
        }
        add("Plus tard", .cancel) {}
        present(alert, animated: true)
    }

    /// Les photos restent en attente après le partage : seul l'utilisateur sait s'il les a gardées.
    private func shareWaiting(_ jobs: [PhotoJob]) {
        pipeline.previews(jobs) { photos in
            guard self.presentedViewController == nil else { return }
            self.cover()
            PhotoSaver.share(photos, from: self, source: self.galleryButton) { [weak self] in self?.uncover() }
        }
    }

    private func nextBlockedPhoto() {
        galleryButton.waiting = pipeline.blocked.count
        if !pipeline.blocked.isEmpty { DispatchQueue.main.async { self.showBlockedPhotos() } }
    }

    private func confirmDiscard(_ jobs: [PhotoJob]) {
        let alert = UIAlertController(title: jobs.count == 1 ? "Supprimer cette photo ?" : "Supprimer ces \(jobs.count) photos ?",
                                      message: "Elles ne sont pas dans Photos et seront perdues.", preferredStyle: .alert)
        if jobs.count == 1 { alert.message = "Elle n’est pas dans Photos et sera perdue." }
        alert.addAction(UIAlertAction(title: "Supprimer", style: .destructive) { _ in
            self.pipeline.discard(jobs)
            self.lastPhoto = nil
            self.lastPhotoDate = .distantPast
            self.galleryButton.showIcon()
            self.nextBlockedPhoto()
        })
        alert.addAction(UIAlertAction(title: "Annuler", style: .cancel))
        present(alert, animated: true)
    }

    private func blink() {
        blinkView.layer.removeAllAnimations()
        blinkView.alpha = 0.9
        UIView.animate(withDuration: 0.26, delay: 0.04, options: [], animations: { self.blinkView.alpha = 0 })
    }

    private var screen: UIScreen { view.window?.windowScene?.screen ?? UIScreen.main }

    private func showScreenFlash() {
        screenFlash.layer.removeAllAnimations()
        screenFlash.alpha = 1
        screenFlash.isHidden = false
        if savedBrightness == nil { savedBrightness = screen.brightness }
        screen.brightness = 1
    }

    private func hideScreenFlash() {
        UIView.animate(withDuration: 0.2, animations: { self.screenFlash.alpha = 0 }, completion: { _ in
            self.screenFlash.isHidden = true
        })
        if let b = savedBrightness {
            screen.brightness = b
            savedBrightness = nil
        }
    }

    // MARK: - Galerie et partage

    @objc private func openLastPhoto() {
        guard pipeline.blocked.isEmpty else { return showBlockedPhotos() }
        showPhoto(lastPhoto)
    }

    /// Sans photo récente, le même écran propose d'en choisir une.
    private func showPhoto(_ photo: Data?) {
        cover()
        let viewer = PhotoViewController(photo: photo)
        viewer.onEdit = { [weak self, weak viewer] source in viewer.map { self?.edit(source, from: $0) } }
        present(viewer, animated: true)
    }

    /// La retouche suit le chemin d'une photo prise : mise de côté sur disque, rendu, puis ajout à Photos.
    private func edit(_ source: EditSource, from viewer: UIViewController) {
        viewer.present(EditViewController(source: source) { [weak self] photo, settings in
            guard let self, !self.pipeline.isFull else { return false }
            self.pipeline.hold()
            self.pipeline.add(photo.data, settings: settings, orientation: .up, taken: photo.taken?.date, edited: true)
            self.pipeline.releaseAfterFiles { self.dismiss(animated: true) }
            return true
        }, animated: true)
    }

    /// L'aperçu va être caché : plus de minuteur, et la caméra se repose. Fin dans `viewDidAppear` ou `uncover`.
    private func cover() {
        cancelCountdown()
        covered = true
        updateCameraRunning()
    }

    private func uncover() {
        covered = false
        updateCameraRunning()
    }

    @objc private func onGalleryLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, presentedViewController == nil else { return }
        guard let jpeg = lastPhoto else {
            toast("Prends d’abord une photo.")
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        cover()
        PhotoSaver.share([jpeg], from: self, source: galleryButton) { [weak self] in self?.uncover() }
    }

    private func toast(_ text: String) {
        guard !AppActivity.shared.isBackground else {
            toastWaiting = text   // Montré au retour.
            return
        }
        UIAccessibility.post(notification: .announcement, argument: text)
        toastLabel.text = text
        toastLabel.layer.removeAllAnimations()
        toastLabel.alpha = 0
        UIView.animate(withDuration: 0.2, animations: { self.toastLabel.alpha = 1 }, completion: { done in
            guard done else { return }
            UIView.animate(withDuration: 0.3, delay: 2.4, options: [], animations: { self.toastLabel.alpha = 0 })
        })
    }

    // MARK: - Réglages mémorisés

    private func restorePrefs() {
        let t = defaults.integer(forKey: "timer")
        timerSeconds = [0, 3, 10].contains(t) ? t : 0
        flashMode = FlashMode(rawValue: defaults.integer(forKey: "flash")) ?? .off
    }

    private func restoredChoices() -> LookChoices {
        var c = LookChoices()
        c.filter = min(max(defaults.integer(forKey: "filter"), 0), FILTERS.count - 1)
        // Réglages absents (version plus ancienne) : effets éteints, intensités de départ.
        c.frameStyle = FrameStyle(rawValue: defaults.integer(forKey: "frame")) ?? .none
        for effect in Effect.allCases {
            if effect == .frame ? c.frameStyle != .none : defaults.bool(forKey: effect.key) { c.effectsOn.insert(effect) }
            if let v = defaults.object(forKey: effect.key + "_level") as? Double { c.effectLevels[effect] = min(max(CGFloat(v), AdjustView.minimum), 1) }
        }
        for (name, v) in defaults.dictionary(forKey: "filter_levels") as? [String: Double] ?? [:] {
            c.filterLevels[name] = min(max(CGFloat(v), AdjustView.minimum), 1)
        }
        c.blurMode = BlurMode(rawValue: defaults.integer(forKey: "blur")) ?? .off
        c.format = min(max(defaults.integer(forKey: "format"), 0), FORMATS.count - 1)
        if let v = defaults.object(forKey: "blur_intensity") as? Double { c.blurIntensity = min(max(CGFloat(v), 0), 1) }
        return c
    }

    private func savePrefs() {
        let c = panel.choices
        defaults.set(c.filter, forKey: "filter")
        for effect in Effect.allCases where effect != .frame { defaults.set(c.effectsOn.contains(effect), forKey: effect.key) }
        defaults.set(c.frameStyle.rawValue, forKey: "frame")
        for (effect, level) in c.effectLevels { defaults.set(Double(level), forKey: effect.key + "_level") }
        defaults.set(c.filterLevels.mapValues(Double.init), forKey: "filter_levels")
        defaults.set(timerSeconds, forKey: "timer")
        defaults.set(flashMode.rawValue, forKey: "flash")
        defaults.set(c.blurMode.rawValue, forKey: "blur")
        defaults.set(Double(c.blurIntensity), forKey: "blur_intensity")
        defaults.set(c.format, forKey: "format")
    }
}
