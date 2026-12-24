import AVFoundation
import AVKit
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
    private let thumbQueue = DispatchQueue(label: "pellicule.thumbs", qos: .utility)

    // Réglages (mémorisés)
    private var current = 0
    private var vignetteOn = false
    private var grainOn = false
    private var timerSeconds = 0
    private var flashMode = FlashMode.off
    private var blurMode = BlurMode.off
    private var blurIntensity = Look.defaultBlurIntensity
    private var format = 0

    // Affichage
    private var focusTarget = CGPoint(x: 0.5, y: 0.5)
    private var drawnFocus = CGPoint(x: 0.5, y: 0.5)
    private var spread: CGFloat = 1
    private var previewAspect: CGFloat = 0.75
    private var shownVignette: CGFloat = 0
    private let focusTween = Tween()
    private let vignetteTween = Tween()
    private var announceToken = 0
    private var didInitialScroll = false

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
    private let vignetteButton = CardButton(label: "Vignette")
    private let grainButton = CardButton(label: "Grain")
    private let blurButtons = ["Sans", "Rond", "Bande"].map { CardButton(label: $0 == "Sans" ? "Sans flou" : "Flou \($0.lowercased())", title: $0) }
    private var formatButtons: [CardButton] = []
    private let previewFrame = UIView()
    private let previewView = PreviewView()
    private let blinkView = UIView()
    private let focusRing = UIView()
    private let titleBox = UIView()
    private let titleLabel = UILabel()
    private let indexLabel = UILabel()
    private let countdownBox = UIView()
    private lazy var titleTop = titleBox.topAnchor.constraint(equalTo: previewFrame.topAnchor, constant: 14)
    private let countdownLabel = UILabel()
    private let permissionPanel = UIView()
    private let permissionLabel = UILabel()
    private let permissionButton = UIButton(type: .system)
    private let zoomBar = ZoomBar()
    private let pageBox = UIView()
    private let tabs = ["Filtres", "Flou", "Effets", "Format"].map { TabButton(title: $0) }
    private var pages: [UIView] = []
    private let blurRow = UIStackView()
    private let blurSlider = UISlider()
    private let filterScroll = UIScrollView()
    private let filterStrip = UIStackView()
    private var chips: [FilterChip] = []
    private let galleryButton = GalleryButton(label: "Voir la dernière photo. Appui long pour partager.")
    private let switchButton = CardButton(label: "Changer de caméra", symbol: "arrow.triangle.2.circlepath")
    private let shutter = ShutterButton()
    private let screenFlash = UIView()
    private let toastLabel = PaddedLabel()

    /// Dimensions des commandes, resserrées sur les petits écrans (iPhone SE).
    private struct Metrics {
        var page: CGFloat, pageGap: CGFloat, rowGap: CGFloat, shutter: CGFloat, button: CGFloat, bottom: CGFloat
        static let regular = Metrics(page: 92, pageGap: 8, rowGap: 16, shutter: 76, button: 56, bottom: 20)
        static let compact = Metrics(page: 88, pageGap: 4, rowGap: 10, shutter: 62, button: 52, bottom: 12)
    }
    private var pageHeight: NSLayoutConstraint!
    private var pageGap: NSLayoutConstraint!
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
        buildFilterStrip()
        setupGestures()
        setupActions()
        selectTab(0)

        metalLayer = previewView.metalLayer
        camera.onFrame = { [weak self] frame in self?.drawFrame(frame) }
        camera.onState = { [weak self] state in self?.cameraChanged(state) }
        pipeline.onSaved = { [weak self] jpeg, thumb, date in self?.photoSaved(jpeg, thumb, date) }
        pipeline.onFailed = { [weak self] jpeg, thumb, date in self?.photoFailed(jpeg, thumb, date) }
        pipeline.onBlocked = { [weak self] in self?.photosBlocked() }
        pipeline.start()

        blurSlider.value = Float(blurIntensity)
        selectFilter(current, announce: false)
        updateFlashUi()
        updateTimerUi()
        updateGrainUi()
        updateBlurUi()
        updateFormatUi()
        updateVignette(animated: false)

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(openedFromControl), name: .openCamera, object: nil)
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
        let room = view.bounds.height - view.safeAreaInsets.top - view.safeAreaInsets.bottom
        let m = room < 700 ? Metrics.compact : Metrics.regular
        pageHeight.constant = m.page
        pageGap.constant = m.pageGap
        rowGap.constant = m.rowGap
        rowBottom.constant = -m.bottom
        shutterHeight.constant = m.shutter
        for c in buttonSizes { c.constant = m.button }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPreviewFrame()
        if !didInitialScroll, filterScroll.bounds.width > 0 {
            didInitialScroll = true
            filterScroll.layoutIfNeeded()
            scrollToChip(animated: false)
        }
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
    /// une question restent ouverts : les fermer répondrait à la place de l'utilisateur.
    @objc private func openedFromControl() {
        guard let photo = presentedViewController as? PhotoViewController, photo.presentedViewController == nil else { return }
        photo.dismiss(animated: false)
    }

    /// La caméra ne tourne que si l'aperçu est visible, mais n'est jamais coupée pendant une prise de vue.
    private func updateCameraRunning() {
        if !AppActivity.shared.isBackground, !covered {
            if cameraReady { camera.resume() }
        } else if !capturing {
            camera.pause()
        }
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

        // Toujours blanc avec une ombre : lisible sur une image claire comme sur une image sombre.
        focusRing.frame = CGRect(x: 0, y: 0, width: 72, height: 72)
        focusRing.layer.cornerRadius = 36
        focusRing.layer.borderWidth = 2
        focusRing.layer.borderColor = UIColor.white.cgColor
        focusRing.layer.shadowColor = UIColor.black.cgColor
        focusRing.layer.shadowOpacity = 0.6
        focusRing.layer.shadowRadius = 2
        focusRing.layer.shadowOffset = .zero
        focusRing.alpha = 0
        focusRing.isUserInteractionEnabled = false

        titleLabel.font = .systemFont(ofSize: 24, weight: .bold)
        titleLabel.textColor = Palette.ink
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.6
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        indexLabel.textColor = Palette.inkDim
        indexLabel.numberOfLines = 0
        let titles = UIStackView(arrangedSubviews: [titleLabel, indexLabel])
        titles.axis = .vertical
        titles.spacing = 1
        titles.translatesAutoresizingMaskIntoConstraints = false
        titleBox.addSubview(titles)
        titleBox.backgroundColor = Palette.card
        titleBox.layer.cornerRadius = 18
        titleBox.layer.cornerCurve = .continuous
        titleBox.alpha = 0
        titleBox.isUserInteractionEnabled = false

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

        for v in [previewView, blinkView, titleBox, countdownBox, permissionPanel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            previewFrame.addSubview(v)
        }
        previewFrame.addSubview(focusRing)

        // Sous l'image : le contenu de l'onglet ouvert, les onglets, puis le déclencheur.
        buildFilterScroll()
        pages = [filterScroll, buildBlurPage(), buildEffectsPage(), buildFormatPage()]
        for (i, page) in pages.enumerated() {
            let margin: CGFloat = i == 0 ? 0 : 12
            page.translatesAutoresizingMaskIntoConstraints = false
            pageBox.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: pageBox.topAnchor),
                page.bottomAnchor.constraint(equalTo: pageBox.bottomAnchor),
                page.leadingAnchor.constraint(equalTo: pageBox.leadingAnchor, constant: margin),
                page.trailingAnchor.constraint(equalTo: pageBox.trailingAnchor, constant: -margin),
            ])
        }
        let tabRow = UIStackView(arrangedSubviews: tabs)
        tabRow.distribution = .fillEqually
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
        for v in [pageBox, tabRow, controls, toastLabel, screenFlash] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }

        let m = Metrics.regular
        pageHeight = pageBox.heightAnchor.constraint(equalToConstant: m.page)
        pageGap = tabRow.topAnchor.constraint(equalTo: pageBox.bottomAnchor, constant: m.pageGap)
        rowGap = controls.topAnchor.constraint(equalTo: tabRow.bottomAnchor, constant: m.rowGap)
        rowBottom = controls.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -m.bottom)
        NSLayoutConstraint.activate([
            pageHeight, pageGap, rowGap, rowBottom,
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
            titleBox.leadingAnchor.constraint(equalTo: previewFrame.leadingAnchor, constant: 14),
            titleBox.trailingAnchor.constraint(lessThanOrEqualTo: previewFrame.trailingAnchor, constant: -14),
            titles.topAnchor.constraint(equalTo: titleBox.topAnchor, constant: 9),
            titles.bottomAnchor.constraint(equalTo: titleBox.bottomAnchor, constant: -10),
            titles.leadingAnchor.constraint(equalTo: titleBox.leadingAnchor, constant: 16),
            titles.trailingAnchor.constraint(equalTo: titleBox.trailingAnchor, constant: -16),
            countdownBox.centerXAnchor.constraint(equalTo: previewFrame.centerXAnchor),
            countdownBox.topAnchor.constraint(equalTo: previewFrame.topAnchor, constant: 12),
            countdownBox.widthAnchor.constraint(equalTo: countdownLabel.widthAnchor, constant: 32),
            countdownBox.heightAnchor.constraint(equalToConstant: 76),
            countdownLabel.centerXAnchor.constraint(equalTo: countdownBox.centerXAnchor),
            countdownLabel.centerYAnchor.constraint(equalTo: countdownBox.centerYAnchor),

            pageBox.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageBox.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            tabRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            tabRow.heightAnchor.constraint(equalToConstant: 44),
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

    /// Rangée de boutons de même largeur, sur toute la hauteur disponible.
    private func cardRow(_ buttons: [CardButton]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.distribution = .fillEqually
        row.spacing = 8
        return row
    }

    private func buildBlurPage() -> UIView {
        func sliderLabel(_ text: String) -> UILabel {
            let l = UILabel()
            l.text = text
            l.font = .systemFont(ofSize: 14, weight: .medium)
            l.textColor = Palette.inkDim
            l.isAccessibilityElement = false
            l.setContentHuggingPriority(.required, for: .horizontal)
            return l
        }
        blurSlider.minimumValue = 0
        blurSlider.maximumValue = 1
        blurSlider.minimumTrackTintColor = Palette.ink
        blurSlider.maximumTrackTintColor = Palette.inkDim.withAlphaComponent(0.45)
        blurSlider.thumbTintColor = Palette.accent
        blurSlider.accessibilityLabel = "Intensité du flou"
        blurSlider.heightAnchor.constraint(equalToConstant: 44).isActive = true
        blurRow.spacing = 12
        for v in [sliderLabel("Léger"), blurSlider, sliderLabel("Fort")] { blurRow.addArrangedSubview(v) }

        for (i, b) in blurButtons.enumerated() {
            b.tag = i
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        let page = UIStackView(arrangedSubviews: [cardRow(blurButtons), blurRow])
        page.axis = .vertical
        page.distribution = .equalSpacing
        return page
    }

    private func buildEffectsPage() -> UIView {
        cardRow([vignetteButton, grainButton])
    }

    private func buildFormatPage() -> UIView {
        let screen = UIScreen.main.bounds
        formatButtons = FORMATS.enumerated().map { i, f in
            let b = CardButton(label: "Format \(f.title)", title: f.label, ratio: f.ratio ?? screen.width / screen.height)
            b.tag = i
            return b
        }
        return cardRow(formatButtons)
    }

    private func buildFilterScroll() {
        filterScroll.showsHorizontalScrollIndicator = false
        filterScroll.alwaysBounceHorizontal = true
        filterStrip.axis = .horizontal
        filterStrip.isLayoutMarginsRelativeArrangement = true
        filterStrip.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        filterStrip.translatesAutoresizingMaskIntoConstraints = false
        filterScroll.addSubview(filterStrip)
        NSLayoutConstraint.activate([
            filterStrip.topAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.topAnchor),
            filterStrip.bottomAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.bottomAnchor),
            filterStrip.leadingAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.leadingAnchor),
            filterStrip.trailingAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.trailingAnchor),
            filterStrip.heightAnchor.constraint(equalTo: filterScroll.frameLayoutGuide.heightAnchor),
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

    private func buildFilterStrip() {
        let random = FilterChip(title: "Hasard")
        random.thumb.image = UIImage(systemName: "shuffle")
        random.thumb.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        random.thumb.contentMode = .center
        random.addTarget(self, action: #selector(pickRandomFilter), for: .touchUpInside)
        filterStrip.addArrangedSubview(random)

        for (i, filter) in FILTERS.enumerated() {
            let chip = FilterChip(title: filter.name)
            chip.accessibilityLabel = "Filtre \(filter.name)"
            chip.tag = i
            chip.addTarget(self, action: #selector(chipTapped(_:)), for: .touchUpInside)
            chips.append(chip)
            filterStrip.addArrangedSubview(chip)
        }

        // Vignettes de départ sur une petite scène dessinée, remplacées ensuite par l'image de la caméra.
        thumbQueue.async { [weak self] in
            guard let scene = Look.sampleScene() else { return }
            let thumbs = Renderer.shared.filterThumbs(from: CIImage(cgImage: scene))
            DispatchQueue.main.async { self?.setThumbs(thumbs, onlyIfEmpty: true) }
        }
    }

    private func setThumbs(_ thumbs: [CGImage?], onlyIfEmpty: Bool = false) {
        for (chip, thumb) in zip(chips, thumbs) {
            guard let thumb, !(onlyIfEmpty && chip.thumb.image != nil) else { continue }
            chip.thumb.image = UIImage(cgImage: thumb)
        }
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
        vignetteButton.addTarget(self, action: #selector(onVignette), for: .touchUpInside)
        grainButton.addTarget(self, action: #selector(onGrain), for: .touchUpInside)
        for b in blurButtons { b.addTarget(self, action: #selector(onBlur(_:)), for: .touchUpInside) }
        for b in formatButtons { b.addTarget(self, action: #selector(onFormat(_:)), for: .touchUpInside) }
        for (i, tab) in tabs.enumerated() {
            tab.tag = i
            tab.addTarget(self, action: #selector(onTab(_:)), for: .touchUpInside)
        }
        zoomBar.onSelect = { [weak self] zoom in
            guard let self else { return }
            self.camera.setZoom(zoom)
            self.updateZoomBar()
        }
        blurSlider.addTarget(self, action: #selector(onBlurSlider), for: .valueChanged)
        blurSlider.addTarget(self, action: #selector(savePrefs), for: [.touchUpInside, .touchUpOutside, .touchCancel])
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
                selectFilter(current + (t.x < 0 ? 1 : -1))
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

    @objc private func onTab(_ tab: TabButton) {
        selectTab(tab.tag)
    }

    private func selectTab(_ index: Int) {
        for (i, tab) in tabs.enumerated() {
            tab.isOpen = i == index
            pages[i].isHidden = i != index
        }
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

    @objc private func onVignette() {
        vignetteOn.toggle()
        updateVignette(animated: true)
        savePrefs()
    }

    @objc private func onGrain() {
        grainOn.toggle()
        updateGrainUi()
        savePrefs()
    }

    @objc private func onBlur(_ button: CardButton) {
        blurMode = BlurMode(rawValue: button.tag) ?? .off
        updateBlurUi()
        switch blurMode {
        case .radial: announce("Flou rond", "Touche l’image : zone nette", hold: 2.2)
        case .band: announce("Flou bande", "Touche l’image : zone nette", hold: 2.2)
        case .off: break
        }
        savePrefs()
    }

    @objc private func onFormat(_ button: CardButton) {
        format = button.tag
        updateFormatUi()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
            self.layoutPreviewFrame()
        }
        announce(FORMATS[format].title, "Format")
        savePrefs()
    }

    @objc private func onBlurSlider() {
        blurIntensity = CGFloat(blurSlider.value)
        pushLook()
    }

    @objc private func chipTapped(_ chip: FilterChip) {
        selectFilter(chip.tag)
    }

    @objc private func pickRandomFilter() {
        guard FILTERS.count > 1 else { return }
        var next = current
        while next == current { next = Int.random(in: 0..<FILTERS.count) }
        selectFilter(next)
    }

    // MARK: - Filtres et effets

    private func selectFilter(_ index: Int, announce shouldAnnounce: Bool = true) {
        let n = FILTERS.count
        current = ((index % n) + n) % n
        for (i, chip) in chips.enumerated() { chip.isChosen = i == current }
        tabs[0].show(active: false, value: FILTERS[current].name)
        if didInitialScroll { scrollToChip(animated: true) }
        updateVignette(animated: true)
        if shouldAnnounce {
            announce(FILTERS[current].name, String(format: "%02d / %02d", current + 1, n))
        }
        defaults.set(current, forKey: "filter")
    }

    private func scrollToChip(animated: Bool) {
        let chip = chips[current]
        let frame = chip.convert(chip.bounds, to: filterScroll)
        let maxX = max(0, filterScroll.contentSize.width - filterScroll.bounds.width)
        let x = min(max(0, frame.midX - filterScroll.bounds.width / 2), maxX)
        filterScroll.setContentOffset(CGPoint(x: x, y: 0), animated: animated)
    }

    /// Étiquette en haut de l'aperçu, qui s'efface toute seule.
    private func announce(_ title: String, _ subtitle: String, hold: TimeInterval = 0.7) {
        titleLabel.text = title
        indexLabel.text = subtitle
        announceToken += 1
        let token = announceToken
        titleBox.layer.removeAllAnimations()
        titleBox.alpha = 0
        titleBox.transform = CGAffineTransform(translationX: 0, y: 8)
        UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction], animations: {
            self.titleBox.alpha = 1
            self.titleBox.transform = .identity
        }, completion: { _ in
            guard token == self.announceToken else { return }
            UIView.animate(withDuration: 0.35, delay: hold, options: [.allowUserInteraction], animations: {
                self.titleBox.alpha = 0
            })
        })
        UIAccessibility.post(notification: .announcement, argument: title)
    }

    private var effectiveVignette: CGFloat {
        max(FILTERS[current].vignette, vignetteOn ? 0.75 : 0)
    }

    private func updateVignette(animated: Bool) {
        vignetteButton.show(symbol: "camera.aperture", title: "Vignette", detail: vignetteOn ? "Activée" : "Désactivée")
        vignetteButton.accessibilityValue = vignetteOn ? "Activée" : "Désactivée"
        vignetteButton.isOn = vignetteOn
        updateEffectsTab()
        let target = effectiveVignette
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

    private func updateGrainUi() {
        grainButton.show(symbol: "aqi.medium", title: "Grain", detail: grainOn ? "Activé" : "Désactivé")
        grainButton.accessibilityValue = grainOn ? "Activé" : "Désactivé"
        grainButton.isOn = grainOn
        updateEffectsTab()
        pushLook()
    }

    private func updateEffectsTab() {
        let names = [vignetteOn ? "Vignette" : nil, grainOn ? "Grain" : nil].compactMap { $0 }
        tabs[2].show(active: !names.isEmpty, value: names.isEmpty ? "Aucun" : names.joined(separator: ", "))
    }

    private func updateBlurUi() {
        for (i, b) in blurButtons.enumerated() { b.isOn = i == blurMode.rawValue }
        blurSlider.isEnabled = blurMode != .off
        blurRow.alpha = blurMode == .off ? 0.4 : 1
        tabs[1].show(active: blurMode != .off, value: blurButtons[blurMode.rawValue].accessibilityLabel)
        if blurMode == .off {
            focusTween.cancel()
            drawnFocus = focusTarget
            spread = 1
        }
        pushLook()
    }

    private func updateFormatUi() {
        for (i, b) in formatButtons.enumerated() { b.isOn = i == format }
        tabs[3].show(active: format != 0, value: FORMATS[format].title)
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
        let area = CGRect(x: margin, y: top, width: b.width - 2 * margin, height: pageBox.frame.minY - margin - top)
        guard area.height > 0 else { return }
        let aspect = FORMATS[format].ratio ?? b.width / b.height
        let w = min(area.width, area.height * aspect).rounded()
        let h = (w / aspect).rounded()
        let frame = CGRect(x: (area.midX - w / 2).rounded(), y: (area.midY - h / 2).rounded(), width: w, height: h)
        if previewFrame.frame != frame {
            previewFrame.frame = frame
            previewFrame.layoutIfNeeded()
        }
        zoomBar.frame.origin = CGPoint(x: frame.minX + 14, y: frame.maxY - 14 - ZoomBar.height)
        if abs(aspect - previewAspect) > 0.0001 {
            previewAspect = aspect
            pushLook()
        }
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
        var s = LookSettings()
        s.matrix = FILTERS[current].matrix
        s.vignette = shownVignette
        s.grain = grainOn
        s.blur = blurMode
        s.blurIntensity = blurIntensity
        s.focus = drawnFocus
        s.spread = spread
        s.aspect = previewAspect
        shared.set(s)
    }

    /// Réglages de la photo : les valeurs visées, sans les étapes d'animation.
    private func photoSettings() -> LookSettings {
        var s = shared.get()
        s.vignette = effectiveVignette
        s.focus = focusTarget
        s.spread = 1
        return s
    }

    // MARK: - Mise au point

    private func focus(at p: CGPoint) {
        let w = max(1, previewFrame.bounds.width)
        let h = max(1, previewFrame.bounds.height)
        let n = CGPoint(x: min(max(p.x / w, 0), 1), y: min(max(p.y / h, 0), 1))
        focusTarget = n
        if cameraReady {
            // L'aperçu est un recadrage centré de l'image 4:3 de la caméra.
            let cw = min(1, previewAspect / 0.75)
            let ch = min(1, 0.75 / previewAspect)
            camera.focus(atPreviewPoint: CGPoint(x: 0.5 + (n.x - 0.5) * cw, y: 0.5 + (n.y - 0.5) * ch))
        }

        // Le point touché devient aussi la zone nette du flou : la netteté se resserre puis s'ouvre.
        focusTween.cancel()
        if blurMode == .off {
            drawnFocus = n
            spread = 1
            pushLook()
        } else {
            let from = drawnFocus
            focusTween.run(duration: 0.56) { [weak self] t in
                guard let self else { return }
                let move = decelerate(t / 0.45, 2)
                self.drawnFocus = CGPoint(x: from.x + (n.x - from.x) * move, y: from.y + (n.y - from.y) * move)
                self.spread = t < 0.3 ? 1 - 0.75 * (t / 0.3) : 0.25 + 0.75 * decelerate((t - 0.3) / 0.7, 1.6)
                self.pushLook()
            }
        }

        focusRing.layer.removeAllAnimations()
        focusRing.center = p
        focusRing.alpha = 1
        focusRing.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
        UIView.animate(withDuration: 0.2, animations: {
            self.focusRing.transform = .identity
        }, completion: { done in
            guard done else { return }
            UIView.animate(withDuration: 0.3, delay: 0.7, options: [], animations: { self.focusRing.alpha = 0 })
        })
    }

    // MARK: - Aperçu en direct (fil de la caméra)

    private func drawFrame(_ frame: CIImage) {
        guard !AppActivity.shared.isBackground else { return }   // Processeur graphique interdit.
        let size = metalLayer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let base = Look.crop(frame, aspect: size.width / size.height)
        let k = max(size.width / base.extent.width, size.height / base.extent.height)
        var image = base.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let dx = ((image.extent.width - size.width) / 2).rounded()
        let dy = ((image.extent.height - size.height) / 2).rounded()
        image = image.cropped(to: CGRect(x: dx, y: dy, width: size.width, height: size.height))
            .transformed(by: CGAffineTransform(translationX: -dx, y: -dy))

        let now = CACurrentMediaTime()
        if now - grainTime >= 0.08 {
            grainTime = now
            grainOffset = CGPoint(x: CGFloat.random(in: 0..<1), y: CGFloat.random(in: 0..<1))
        }
        Renderer.shared.draw(Look.render(image, shared.get(), grainOffset: grainOffset), in: metalLayer)

        // Toutes les 2 s, les vignettes de filtres reprennent l'image de la caméra.
        if now - thumbTime >= 2 {
            thumbTime = now
            let chip = Look.crop(frame, aspect: 0.75)
            let t = 120 / chip.extent.width
            let small = chip.transformed(by: CGAffineTransform(scaleX: t, y: t))
            thumbQueue.async { [weak self] in
                let thumbs = Renderer.shared.filterThumbs(from: small)
                DispatchQueue.main.async { self?.setThumbs(thumbs) }
            }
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
        zoomBar.isHidden = true
        if changed { UIAccessibility.post(notification: .announcement, argument: message) }
    }

    private func hidePanel() {
        permissionPanel.isHidden = true
        zoomBar.isHidden = countdownTimer != nil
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
        zoomBar.isHidden = true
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
        zoomBar.isHidden = !permissionPanel.isHidden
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
        var ended = false   // Fil principal.
        let take = { [weak self] in
            self?.blink()
            self?.camera.capture(flash: flash) { data in
                // Mise de côté sur disque avant toute autre chose.
                if let data { pipeline.add(data, settings: settings, orientation: orientation) }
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

    private func captureEnded(ok: Bool, screenFlash: Bool) {
        if screenFlash { hideScreenFlash() }
        capturing = false
        updateCameraRunning()
        if !ok { toast("La photo n’a pas pu être prise. Réessaie.") }
        pipeline.releaseAfterFiles { self.busy = false }
    }

    private func photoSaved(_ jpeg: Data, _ thumb: CGImage?, _ date: Date) {
        showThumbnail(jpeg, thumb, date)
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
        if let jpeg = lastPhoto {
            showPhoto(jpeg)
        } else if let url = URL(string: "photos-redirect://") {
            UIApplication.shared.open(url) { [weak self] ok in
                if !ok { self?.toast("Prends d’abord une photo.") }
            }
        }
    }

    private func showPhoto(_ jpeg: Data) {
        cover()
        present(PhotoViewController(jpeg: jpeg), animated: true)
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
        current = min(max(defaults.integer(forKey: "filter"), 0), FILTERS.count - 1)
        vignetteOn = defaults.bool(forKey: "vignette")
        grainOn = defaults.bool(forKey: "grain")
        let t = defaults.integer(forKey: "timer")
        timerSeconds = [0, 3, 10].contains(t) ? t : 0
        flashMode = FlashMode(rawValue: defaults.integer(forKey: "flash")) ?? .off
        blurMode = BlurMode(rawValue: defaults.integer(forKey: "blur")) ?? .off
        format = min(max(defaults.integer(forKey: "format"), 0), FORMATS.count - 1)
        if let v = defaults.object(forKey: "blur_intensity") as? Double {
            blurIntensity = min(max(CGFloat(v), 0), 1)
        }
    }

    @objc private func savePrefs() {
        defaults.set(vignetteOn, forKey: "vignette")
        defaults.set(grainOn, forKey: "grain")
        defaults.set(timerSeconds, forKey: "timer")
        defaults.set(flashMode.rawValue, forKey: "flash")
        defaults.set(blurMode.rawValue, forKey: "blur")
        defaults.set(Double(blurIntensity), forKey: "blur_intensity")
        defaults.set(format, forKey: "format")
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
