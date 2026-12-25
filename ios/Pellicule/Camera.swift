import AVFoundation
import CoreImage
import QuartzCore

/// Objectifs d'une caméra, avec les grossissements que l'utilisateur connaît : 1 = grand-angle, 0,5 = ultra grand-angle.
struct Lenses {
    /// Un grossissement par objectif, du plus large au plus long.
    let zooms: [CGFloat]
    /// Zoom d'AVFoundation quand l'utilisateur lit 1× : iOS compte à partir de l'objectif le plus large.
    let base: CGFloat

    static let single = Lenses(switchOver: [], wide: 0)

    /// `switchOver` : zooms où iOS passe à l'objectif suivant. `wide` : rang du grand-angle.
    init(switchOver: [CGFloat], wide: Int) {
        let starts = [1] + switchOver
        let base = starts[wide]
        self.base = base
        zooms = starts.map { ($0 / base * 10).rounded() / 10 }
    }

    /// Touches proposées : les objectifs, complétés par un zoom numérique 2× et 4× s'ils n'en ont pas l'équivalent.
    var steps: [CGFloat] {
        let longest = zooms.last ?? 1
        let digital: [CGFloat] = longest <= 2 ? [2, 4] : longest >= 3 ? [2] : []
        return (zooms + digital.filter { !zooms.contains($0) }).sorted()
    }

    func index(for zoom: CGFloat) -> Int { zooms.lastIndex { $0 <= zoom } ?? 0 }

    /// Un zoom affiché comme celui d'un objectif est exactement celui-là : « 1× » ne vient jamais de l'ultra grand-angle.
    func snapped(_ zoom: CGFloat) -> CGFloat { zooms.first { abs($0 - zoom) <= 0.05 } ?? zoom }
}

/// Session caméra : flux d'aperçu (redressé en portrait) et prise de photo.
final class Camera: NSObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "pellicule.session")
    private let videoQueue = DispatchQueue(label: "pellicule.video", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
    private var pending: [Int64: PhotoDelegate] = [:]

    /// Chaque image de l'aperçu, en portrait (et en miroir pour la caméra frontale). Appelé hors du fil principal.
    var onFrame: ((CIImage) -> Void)?

    enum State {
        case running
        /// iOS a coupé la caméra et la rendra tout seul.
        case interrupted(String)
        case restarting
        case failed
    }

    /// Changements d'état de la session, sur le fil principal.
    var onState: ((State) -> Void)?

    // Copies pour l'interface, sur le fil principal. `input` et `device` ne servent que sur `sessionQueue`.
    private(set) var isFront = false
    /// Zoom affiché (1 = grand-angle).
    private(set) var zoom: CGFloat = 1
    private(set) var lenses = Lenses.single
    private var maxZoom: CGFloat = 10

    private var device: AVCaptureDevice? { input?.device }
    // Sur `sessionQueue` : objectifs de la caméra ouverte, zoom affiché de chaque caméra et rang de l'objectif en service.
    private var deviceLenses = Lenses.single
    private var zooms: [AVCaptureDevice.Position: CGFloat] = [:]
    private var lens: Int?
    private var wantsRunning = false
    private var failures = 0
    private var lastFailure: CFTimeInterval = 0

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sessionInterrupted(_:)), name: .AVCaptureSessionWasInterrupted, object: session)
        center.addObserver(self, selector: #selector(sessionInterruptionEnded), name: .AVCaptureSessionInterruptionEnded, object: session)
        center.addObserver(self, selector: #selector(sessionFailed(_:)), name: .AVCaptureSessionRuntimeError, object: session)
    }

    /// Démarre la caméra. `completion` (fil principal) reçoit false si aucune caméra n'a pu s'ouvrir.
    func start(position: AVCaptureDevice.Position, completion: @escaping (Bool) -> Void) {
        sessionQueue.async {
            self.wantsRunning = true
            let ok = self.configure(position: position)
            self.applyZoom()
            if ok, !self.session.isRunning {
                self.session.startRunning()
                self.applyZoom(again: true)   // Au cas où le démarrage aurait remis le zoom à zéro.
            }
            self.publish { completion(ok) }
        }
    }

    func pause() {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func resume() {
        sessionQueue.async {
            self.wantsRunning = true
            self.failures = 0
            self.runIfWanted()
        }
    }

    func switchCamera(completion: @escaping (Bool) -> Void) {
        sessionQueue.async {
            let next: AVCaptureDevice.Position = self.device?.position == .front ? .back : .front
            let ok = self.configure(position: next)
            self.applyZoom()
            self.publish { completion(ok) }
        }
    }

    /// Recopie l'état de la caméra pour l'interface, puis appelle `then` sur le fil principal.
    private func publish(_ then: @escaping () -> Void) {
        let front = device?.position == .front
        let zoom = zooms[device?.position ?? .back] ?? 1
        let lenses = deviceLenses
        let maxZoom = min((device?.maxAvailableVideoZoomFactor ?? 10) / lenses.base, 10)
        DispatchQueue.main.async {
            self.isFront = front
            self.zoom = zoom
            self.lenses = lenses
            self.maxZoom = maxZoom
            then()
        }
    }

    // MARK: - Interruptions et erreurs

    private func report(_ state: State) {
        DispatchQueue.main.async { self.onState?(state) }
    }

    private func runIfWanted() {
        guard wantsRunning, input != nil else { return }
        if !session.isRunning {
            session.startRunning()
            applyZoom(again: true)   // iOS a pu changer d'objectif ou de zoom pendant l'arrêt.
        }
        if session.isRunning { report(.running) }
    }

    @objc private func sessionInterrupted(_ note: Notification) {
        let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        switch raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:)) {
        case .videoDeviceNotAvailableInBackground:
            break   // L'app n'est plus à l'écran : rien à signaler.
        case .videoDeviceInUseByAnotherClient:
            report(.interrupted("Une autre app utilise la caméra. L’image reviendra dès qu’elle sera libre."))
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            report(.interrupted("La caméra n’est pas disponible quand plusieurs apps sont affichées."))
        case .videoDeviceNotAvailableDueToSystemPressure:
            report(.interrupted("L’iPhone est trop chaud ou trop sollicité. L’image reviendra dans un moment."))
        default:
            report(.interrupted("La caméra est en pause. L’image reviendra dans un moment."))
        }
    }

    @objc private func sessionInterruptionEnded() {
        sessionQueue.async { self.runIfWanted() }
    }

    /// Relance la session, trois fois au plus ; ensuite, c'est à l'utilisateur de demander.
    @objc private func sessionFailed(_ note: Notification) {
        sessionQueue.async {
            guard self.wantsRunning else { return }
            let now = CACurrentMediaTime()
            if now - self.lastFailure > 30 { self.failures = 0 }
            self.lastFailure = now
            self.failures += 1
            guard self.failures <= 3 else { return self.report(.failed) }
            self.report(.restarting)
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5 * Double(self.failures)) {
                guard self.wantsRunning else { return }
                if self.session.isRunning { self.session.stopRunning() }
                self.runIfWanted()
            }
        }
    }

    private func configure(position: AVCaptureDevice.Position) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }

        let previous = input
        if let previous { session.removeInput(previous) }
        guard let device = Camera.bestDevice(position),
              let newInput = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(newInput) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            return previous != nil
        }
        session.addInput(newInput)
        input = newInput
        deviceLenses = Camera.lenses(of: device)
        lens = nil

        if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            // En mode photo, iOS livre de lui-même des images de la taille de l'écran (aperçu fluide).
            session.addOutput(videoOutput)
        }
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }

        let mirror = device.position == .front
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)].compactMap({ $0 }) {
            setPortrait(connection)
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = mirror
            }
        }

        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            device.isSubjectAreaChangeMonitoringEnabled = true
            // Sans cela, iOS remplacerait de lui-même l'objectif choisi, de près ou en basse lumière.
            if device.primaryConstituentDeviceSwitchingBehavior != .unsupported {
                device.setPrimaryConstituentDeviceSwitchingBehavior(.restricted, restrictedSwitchingBehaviorConditions: [])
                // Avant iOS 27, l'objectif ne peut pas être verrouillé (voir `lock`) : on lui retire ses remplaçants.
                if #available(iOS 27.0, *), device.isPrimaryConstituentDeviceSwitchingBehaviorLockedWithDeviceSupported {} else {
                    device.fallbackPrimaryConstituentDevices = []
                }
            }
            device.unlockForConfiguration()
        }
        return true
    }

    /// À l'arrière, la caméra qui réunit le plus d'objectifs : iOS passe de l'un à l'autre sans couper l'image.
    private static func bestDevice(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let groups: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera]
        for type in (position == .back ? groups : []) + [.builtInWideAngleCamera] {
            if let device = AVCaptureDevice.default(type, for: .video, position: position) { return device }
        }
        return AVCaptureDevice.default(for: .video)
    }

    private static func lenses(of device: AVCaptureDevice) -> Lenses {
        let switchOver = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        guard device.position == .back, !switchOver.isEmpty,
              let wide = device.constituentDevices.firstIndex(where: { $0.deviceType == .builtInWideAngleCamera }),
              wide <= switchOver.count else { return .single }
        return Lenses(switchOver: switchOver, wide: wide)
    }

    private func setPortrait(_ connection: AVCaptureConnection) {
        if #available(iOS 17.0, *) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
        } else if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
    }

    // MARK: - Réglages pendant la prise de vue

    /// Zoom demandé, limité à ce que la caméra permet. Fil principal.
    func setZoom(_ factor: CGFloat) {
        let wanted = lenses.snapped(min(max(factor, lenses.zooms[0]), maxZoom))
        zoom = wanted
        let front = isFront
        sessionQueue.async {
            // La caméra a pu changer entre-temps : ce zoom n'est pas pour elle.
            guard let device = self.device, (device.position == .front) == front else { return }
            self.zooms[device.position] = wanted
            self.applyZoom()
        }
    }

    /// Règle l'objectif et le zoom de la caméra ouverte sur le nombre affiché. Sur `sessionQueue`.
    private func applyZoom(again: Bool = false) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        let zoom = zooms[device.position] ?? 1
        let next = deviceLenses.index(for: zoom)
        let changed = next != lens
        let locks = changed || again
        lens = next
        let factor = zoom * deviceLenses.base
        // Le verrou interdit les zooms plus larges que l'objectif : il passe avant le zoom pour élargir, après pour rapprocher.
        let wider = factor < device.videoZoomFactor
        if locks, wider { lock(device, to: next) }
        device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if locks, !wider { lock(device, to: next) }
        device.unlockForConfiguration()
        // Une mise au point faite avec un objectif ne vaut pas pour l'autre.
        if changed { setFocus(device, point: CGPoint(x: 0.5, y: 0.5), mode: .continuousAutoFocus) }
    }

    /// Garde l'objectif choisi. Avant iOS 27, ce n'est pas garanti : si la scène est trop sombre ou trop proche au
    /// passage de 0,5× à 1×, iOS peut garder un moment l'ultra grand-angle, recadré.
    private func lock(_ device: AVCaptureDevice, to index: Int) {
        guard #available(iOS 27.0, *), device.isPrimaryConstituentDeviceSwitchingBehaviorLockedWithDeviceSupported,
              device.constituentDevices.indices.contains(index) else { return }
        device.setPrimaryConstituentDeviceSwitchingBehaviorLockedWith(device.constituentDevices[index])
    }

    /// Luminosité de la scène (EV à 100 ISO), déduite de l'exposition choisie par l'iPhone :
    /// environ 12 à 15 dehors le jour, 5 à 7 dans une pièce bien éclairée, moins de 4 dans la pénombre.
    static func sceneBrightness(aperture: Float, seconds: Double, iso: Float) -> Double? {
        guard aperture > 0, seconds > 0, iso > 0 else { return nil }
        return log2(Double(aperture * aperture) / seconds) - log2(Double(iso) / 100)
    }

    static let darkScene = 4.0

    /// La scène est-elle assez sombre pour le flash automatique ? `completion` sur le fil principal.
    func checkDarkness(completion: @escaping (Bool) -> Void) {
        sessionQueue.async {
            var dark = false
            if let device = self.device {
                let ev = Camera.sceneBrightness(aperture: device.lensAperture, seconds: device.exposureDuration.seconds, iso: device.iso)
                dark = ev.map { $0 < Camera.darkScene } ?? false
            }
            DispatchQueue.main.async { completion(dark) }
        }
    }

    /// Mise au point et exposition sur un point de l'aperçu (0–1, origine en haut à gauche).
    func focus(atPreviewPoint p: CGPoint) {
        sessionQueue.async {
            guard let device = self.device else { return }
            // Repère du capteur : paysage, bouton latéral à droite. L'aperçu de la caméra frontale est en miroir.
            let point = device.position == .front ? CGPoint(x: p.y, y: p.x) : CGPoint(x: p.y, y: 1 - p.x)
            self.setFocus(device, point: point, mode: .autoFocus)
        }
    }

    /// Revient à la mise au point automatique au centre (quand la scène change).
    func resetFocus() {
        sessionQueue.async {
            guard let device = self.device else { return }
            self.setFocus(device, point: CGPoint(x: 0.5, y: 0.5), mode: .continuousAutoFocus)
        }
    }

    private func setFocus(_ device: AVCaptureDevice, point: CGPoint, mode: AVCaptureDevice.FocusMode) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        // Un ultra grand-angle sans autofocus (iPhone 14) garde sa mise au point fixe ; le toucher y règle l'exposition.
        let fixed = mode == .autoFocus && device.activePrimaryConstituent?.isFocusPointOfInterestSupported == false
        if !fixed, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(mode) {
            device.focusPointOfInterest = point
            device.focusMode = mode
        }
        if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = point
            device.exposureMode = .continuousAutoExposure
        }
        device.unlockForConfiguration()
    }

    // MARK: - Prise de vue

    /**
     Prend une photo. `completion` reçoit les données de l'image (ou nil), hors du fil principal.
     Sans réponse au bout de 10 s, elle reçoit nil pour rendre la main ; si l'image arrive quand même
     ensuite, `completion` est rappelée avec elle : elle n'est pas perdue.
     */
    func capture(flash: AVCaptureDevice.FlashMode, completion: @escaping (Data?) -> Void) {
        sessionQueue.async {
            guard self.session.isRunning, self.photoOutput.connection(with: .video) != nil else {
                completion(nil)
                return
            }
            // Original en HEIC de très haute qualité : la seule compression JPEG est celle de la photo finale.
            // À 1, il pèse bien plus lourd et se traite plus lentement, sans différence visible.
            let codecs = self.photoOutput.availablePhotoCodecTypes
            let settings: AVCapturePhotoSettings
            if let codec = [AVVideoCodecType.hevc, .jpeg].first(where: codecs.contains) {
                settings = AVCapturePhotoSettings(format: [
                    AVVideoCodecKey: codec,
                    AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.98],
                ])
            } else {
                settings = AVCapturePhotoSettings()
            }
            if self.photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
            settings.photoQualityPrioritization = .quality
            let id = settings.uniqueID
            let delegate = PhotoDelegate { data in
                self.sessionQueue.async { self.pending[id] = nil }
                completion(data)
            }
            self.pending[id] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
            self.sessionQueue.asyncAfter(deadline: .now() + 10) {
                if self.pending[id] != nil { completion(nil) }
            }
        }
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(CIImage(cvPixelBuffer: buffer))
    }
}

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Data?) -> Void
    private var data: Data?

    init(completion: @escaping (Data?) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(data)
    }
}
