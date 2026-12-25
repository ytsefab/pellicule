import CoreImage
import CoreMotion
import ImageIO
import UIKit

/// Couleurs de l'interface : claires ou sombres selon le réglage du téléphone.
enum Palette {
    /// Fond uni sous les commandes.
    static let bg = UIColor(light: 0xEDF0F3, dark: 0x101317)
    /// Boutons et cartes posés sur le fond ou sur l'image.
    static let card = UIColor(light: 0xFFFFFF, dark: 0x242A31)
    static let ink = UIColor(light: 0x0E1116, dark: 0xF3F5F7)
    static let inkDim = UIColor(light: 0x4B545F, dark: 0xA9B3BE)
    static let accent = UIColor(light: 0x1F3DFF, dark: 0x8FA2FF)
    /// Texte et icônes posés sur la couleur d'accent.
    static let onAccent = UIColor(light: 0xFFFFFF, dark: 0x0B0E1C)
    /// Photo non enregistrée.
    static let alert = UIColor(hex: 0xC62828)
    static let flash = UIColor(hex: 0xFFF8EE)
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// Couleur qui suit le thème clair ou sombre du téléphone.
    convenience init(light: UInt32, dark: UInt32) {
        self.init { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) }
    }
}

/// Réglages de rendu lus par le fil de l'aperçu pendant que l'interface les modifie.
final class SharedLook {
    private let lock = NSLock()
    private var value = LookSettings()
    private var under: CIImage?

    /// Première prise d'une double exposition, montrée sous l'image de la caméra.
    var ghost: CIImage? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return under
        }
        set {
            lock.lock()
            under = newValue
            lock.unlock()
        }
    }

    func get() -> LookSettings {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ new: LookSettings) {
        lock.lock()
        value = new
        lock.unlock()
    }
}

/// Animation image par image d'une valeur qui n'est pas une propriété de vue.
final class Tween {
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0
    private var step: ((CGFloat) -> Void)?

    func run(duration: CFTimeInterval, step: @escaping (CGFloat) -> Void) {
        cancel()
        self.duration = duration
        self.step = step
        start = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
        step(0)
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        let t = min(1, CGFloat((CACurrentMediaTime() - start) / duration))
        step?(t)
        if t >= 1 { cancel() }
    }
}

/// Courbe « décélération » d'Android : rapide au début, douce à la fin.
func decelerate(_ x: CGFloat, _ factor: CGFloat) -> CGFloat {
    1 - pow(1 - min(max(x, 0), 1), 2 * factor)
}

/**
 Sens dans lequel le téléphone est tenu (l'interface reste en portrait) : sert à redresser
 une photo prise en paysage. Fonctionne même avec le verrouillage de rotation.
 */
final class OrientationTracker {
    private let motion = CMMotionManager()
    private(set) var orientation: CGImagePropertyOrientation = .up {
        didSet { if orientation != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?

    func start() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.2
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            // a = direction de la pesanteur dans le repère du téléphone (y vers le haut de l'écran).
            if abs(a.x) > 0.55, abs(a.x) > abs(a.y) + 0.15 {
                self.orientation = a.x > 0 ? .right : .left
            } else if abs(a.y) > 0.55, abs(a.y) > abs(a.x) + 0.15 {
                self.orientation = a.y > 0 ? .down : .up
            }
        }
    }

    func stop() {
        motion.stopAccelerometerUpdates()
    }
}
