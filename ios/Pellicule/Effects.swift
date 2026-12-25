import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// Réglages de l'onglet Effets, dans l'ordre d'affichage.
enum Effect: Int, CaseIterable {
    case vignette, grain, halo, leak, dust, fringe, date, frame

    /// Clé des réglages mémorisés. « vignette » et « grain » datent de la 1.0.
    var key: String { ["vignette", "grain", "halo", "leak", "dust", "fringe", "date", "frame"][rawValue] }
    var title: String { ["Vignette", "Grain", "Halo", "Fuite", "Poussière", "Franges", "Date", "Cadre"][rawValue] }
    /// Nom complet : étiquette sur l'image et VoiceOver.
    var name: String {
        ["Vignette", "Grain", "Halo lumineux", "Fuite de lumière", "Poussières et rayures", "Franges de couleur", "Date", "Cadre"][rawValue]
    }
    var symbol: String {
        ["camera.aperture", "aqi.medium", "lightbulb", "sun.max", "sparkles", "camera.filters", "calendar", "photo"][rawValue]
    }
    var hasLevel: Bool { self != .date && self != .frame }
    /// Position du curseur au départ. Pour la vignette et le grain : le rendu d'avant les curseurs.
    var defaultLevel: CGFloat { [0.75, 0.5, 0.5, 0.6, 0.5, 0.4, 1, 1][rawValue] }
}

enum FrameStyle: Int, Codable, CaseIterable {
    case none, instant, negative

    var title: String { ["Aucun", "Bord blanc", "Bord noir"][rawValue] }
}

/// Tirage reproductible : la même graine donne la même fuite et les mêmes poussières, à l'écran et sur la photo.
struct Draw {
    private var state: UInt64

    init(seed: UInt32, salt: UInt64) { state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 ^ salt }

    mutating func next() -> CGFloat {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return CGFloat((z ^ (z >> 31)) >> 11) / CGFloat(1 << 53)
    }

    mutating func next(_ range: ClosedRange<CGFloat>) -> CGFloat { range.lowerBound + next() * (range.upperBound - range.lowerBound) }
}

/// Dernier dessin de chaque sorte, pour ne pas le refaire à chaque image de l'aperçu.
private final class OverlayCache {
    private let lock = NSLock()
    private var last: [String: (key: String, image: CIImage)] = [:]

    func image(_ kind: String, _ key: String, keep: Bool, draw: () -> CIImage?) -> CIImage? {
        lock.lock()
        let known = last[kind]
        lock.unlock()
        if let known, known.key == key { return known.image }
        guard let image = draw() else { return nil }
        if keep {
            lock.lock()
            last[kind] = (key, image)
            lock.unlock()
        }
        return image
    }
}

/// Effets dessinés par le code. Toutes les tailles sont relatives au petit côté de l'image.
extension Look {
    private static let overlays = OverlayCache()
    /// Au-delà, les dessins sont agrandis : largement assez fin, et la mémoire reste petite sur une photo entière.
    private static let overlaySide: CGFloat = 1400
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    // MARK: - Première prise d'une double exposition

    /// Copie réduite de la première prise pour l'aperçu, dessinée sans le processeur graphique (interdit en arrière-plan).
    static func ghost(_ photo: Data) -> CIImage? {
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1440,
              ] as CFDictionary) else { return nil }
        let w = small.width, h = small.height
        guard let buffer = bitmap(w, h, kCVPixelFormatType_32BGRA, { base, row in
            CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: row, space: outputSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?
                .draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
        }) else { return nil }
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: outputSpace])
    }

    // MARK: - Halo lumineux et franges de couleur

    /// Lueur chaude autour des zones très claires, là où elles débordent sur plus sombre qu'elles. Une surface unie,
    /// ou un ciel qui s'éclaircit peu à peu, ne déborde sur rien : pas de lueur.
    static func halo(_ img: CIImage, _ e: CGRect, _ level: CGFloat) -> CIImage {
        let short = min(e.width, e.height)
        let slope: CGFloat = 7
        let row = CIVector(x: 0.213 * slope, y: 0.715 * slope, z: 0.072 * slope, w: 0)
        func brightness(_ img: CIImage) -> CIImage {
            img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": row, "inputGVector": row, "inputBVector": row,
                "inputBiasVector": CIVector(x: -0.82 * slope, y: -0.82 * slope, z: -0.82 * slope, w: 0),
            ]).applyingFilter("CIColorClamp")
        }
        func soft(_ img: CIImage, _ part: CGFloat) -> CIImage {
            img.clampedToExtent().applyingGaussianBlur(sigma: Double(max(0.5, short * part))).cropped(to: e)
        }
        let glow = soft(brightness(img), 0.02)
        // Ce qui déborde : la lueur moins deux fois la clarté du point. L'image un peu adoucie et la marge évitent
        // que le bruit d'une surface claire passe pour une suite de petites lampes.
        let own = brightness(soft(img, 0.002)).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -2, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: -2, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: -2, w: 0),
            "inputBiasVector": CIVector(x: -0.04, y: -0.04, z: -0.04, w: 0),
        ])
        let k = level * 2.5
        let mask = glow.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: own])
            .settingAlphaOne(in: e)
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            ]).applyingFilter("CIColorClamp")
        let warm = CIColor(red: 1, green: 0.5, blue: 0.24, alpha: 1, colorSpace: workingSpace) ?? CIColor.red
        return CIImage(color: warm).cropped(to: e).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: mask,
        ])
    }

    /// Rouge un peu agrandi, bleu un peu réduit autour du centre : le décalage grandit vers les bords.
    static func fringe(_ img: CIImage, _ e: CGRect, _ level: CGFloat) -> CIImage {
        let k = level * 0.012
        func channel(_ n: Int, scale: CGFloat) -> CIImage {
            func row(_ i: Int) -> CIVector { CIVector(x: i == n && n == 0 ? 1 : 0, y: i == n && n == 1 ? 1 : 0, z: i == n && n == 2 ? 1 : 0, w: 0) }
            let t = CGAffineTransform(translationX: e.midX, y: e.midY).scaledBy(x: scale, y: scale).translatedBy(x: -e.midX, y: -e.midY)
            let moved = scale == 1 ? img : img.clampedToExtent().transformed(by: t).cropped(to: e)
            return moved.applyingFilter("CIColorMatrix", parameters: ["inputRVector": row(0), "inputGVector": row(1), "inputBVector": row(2)])
        }
        let sum = [channel(0, scale: 1 + k), channel(2, scale: 1 - k)].reduce(channel(1, scale: 1)) {
            $1.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0])
        }
        return sum.settingAlphaOne(in: e)
    }

    // MARK: - Fuite de lumière

    static func leak(_ img: CIImage, _ e: CGRect, _ level: CGFloat, seed: UInt32) -> CIImage {
        guard let small = overlays.image("leak", "\(seed)", keep: true, draw: { drawLeak(seed) }) else { return img }
        let light = stretched(small, to: e).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: level, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: level, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: level, w: 0),
        ])
        // Ce mélange coupe tout ce qui sort de 0–1 : il se fait en Display P3 pour garder les couleurs étendues.
        guard let wide = img.matchedFromWorkingSpace(to: outputSpace) else { return img }
        let lit = light.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: wide])
        return (lit.matchedToWorkingSpace(from: outputSpace) ?? img).cropped(to: e)
    }

    /// Voiles posés sur un bord, jaunes au plus près puis orange et rouges. Nombres à virgule : aucun palier dans le dégradé.
    private static func drawLeak(_ seed: UInt32) -> CIImage? {
        var draw = Draw(seed: seed, salt: 0x1EA4)
        let w = 144
        let h = 192
        // Le plus souvent sur un grand côté, comme sur une pellicule.
        let pick = draw.next()
        let side = pick < 0.4 ? 0 : pick < 0.8 ? 1 : pick < 0.9 ? 2 : 3
        let tilt = draw.next(-0.35...0.35)
        let veils = (0..<3).map { i in
            (center: draw.next(0.05...0.95), length: draw.next(0.16...0.5), depth: draw.next(0.16...0.42) * (i == 0 ? 1.15 : 0.8),
             power: i == 0 ? draw.next(0.85...1) : draw.next(0.3...0.8))
        }
        return bitmap(w, h, kCVPixelFormatType_64RGBAHalf) { base, stride in
            for y in 0..<h {
                let line = (base + y * stride).assumingMemoryBound(to: Float16.self)
                for x in 0..<w {
                    let px = (CGFloat(x) + 0.5) / CGFloat(w)
                    let py = (CGFloat(y) + 0.5) / CGFloat(h)
                    let along = side < 2 ? py : px
                    let from = max(0, [px, 1 - px, py, 1 - py][side])
                    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
                    for v in veils {
                        let a = (along - v.center - tilt * from) / v.length
                        let p = v.power * exp(-a * a)
                        let d = from / v.depth
                        red += p * exp(-d * d * 1.4)
                        green += p * 0.46 * exp(-d * d * 4)
                        blue += p * 0.07 * exp(-d * d * 14)
                    }
                    line[x * 4] = Float16(1 - exp(-1.5 * red))
                    line[x * 4 + 1] = Float16(1 - exp(-1.5 * green))
                    line[x * 4 + 2] = Float16(1 - exp(-1.5 * blue))
                    line[x * 4 + 3] = 1
                }
            }
        }.map { CIImage(cvPixelBuffer: $0, options: [.colorSpace: NSNull()]) }
    }

    // MARK: - Poussières et rayures

    static func dust(_ img: CIImage, _ e: CGRect, _ level: CGFloat, seed: UInt32) -> CIImage {
        overlay("dust", "\(seed) \(Int(level * 100))", e.size) { c, size in drawDust(c, size, level * 2, seed) }
            .map { stretched($0, to: e).composited(over: img) } ?? img
    }

    private static func drawDust(_ c: CGContext, _ size: CGSize, _ force: CGFloat, _ seed: UInt32) {
        var draw = Draw(seed: seed, salt: 0xD057)
        let s = min(size.width, size.height)
        func gray(_ v: CGFloat, _ a: CGFloat) -> CGColor { CGColor(colorSpace: sRGB, components: [v, v, v, min(1, a * force)])! }
        func point() -> CGPoint { CGPoint(x: draw.next() * size.width, y: draw.next() * size.height) }
        c.setLineCap(.round)

        for i in 0..<56 {
            let p = point()
            let r = s * (i < 5 ? draw.next(0.0022...0.0042) : draw.next(0.0006...0.0018))
            let light = draw.next() < 0.75
            c.setFillColor(gray(light ? 0.97 : 0.05, draw.next(0.35...0.85)))
            // Contour irrégulier : une poussière n'est pas un rond.
            for k in 0..<7 {
                let a = CGFloat(k) / 7 * 2 * .pi
                let d = r * draw.next(0.55...1.35)
                let q = CGPoint(x: p.x + cos(a) * d, y: p.y + sin(a) * d)
                if k == 0 { c.move(to: q) } else { c.addLine(to: q) }
            }
            c.closePath()
            c.fillPath()
        }
        for _ in 0..<5 {   // Fibres.
            let p = point()
            let a = draw.next(0...(2 * .pi))
            let l = s * draw.next(0.03...0.09)
            let end = CGPoint(x: p.x + cos(a) * l, y: p.y + sin(a) * l)
            func bend() -> CGPoint { CGPoint(x: (p.x + end.x) / 2 + draw.next(-0.6...0.6) * l, y: (p.y + end.y) / 2 + draw.next(-0.6...0.6) * l) }
            let c1 = bend()
            let c2 = bend()
            c.setStrokeColor(gray(draw.next() < 0.7 ? 0.95 : 0.06, draw.next(0.3...0.6)))
            c.setLineWidth(max(0.7, s * draw.next(0.0009...0.0016)))
            c.move(to: p)
            c.addCurve(to: end, control1: c1, control2: c2)
            c.strokePath()
        }
        for _ in 0..<4 {   // Rayures, dans le sens du film.
            var x = draw.next() * size.width
            let top = draw.next(0...0.6) * size.height
            let bottom = min(size.height, top + draw.next(0.25...1) * size.height)
            let alpha = draw.next(0.16...0.38)
            let lean = draw.next(-0.004...0.004) * s
            c.setLineWidth(max(0.6, s * draw.next(0.0006...0.0012)))
            var y = top
            let step = size.height / 24
            while y < bottom {
                let next = CGPoint(x: x + lean + draw.next(-0.0006...0.0006) * s, y: min(bottom, y + step))
                let gap = draw.next() < 0.15
                if !gap {
                    c.setStrokeColor(gray(0.95, alpha * draw.next(0.6...1)))
                    c.move(to: CGPoint(x: x, y: y))
                    c.addLine(to: next)
                    c.strokePath()
                }
                x = next.x
                y += step
            }
        }
    }

    // MARK: - Date et cadre

    /// Date et cadre suivent le sens dans lequel la photo sera vue, pas celui du capteur.
    static func finish(_ img: CIImage, _ s: LookSettings) -> CIImage {
        guard s.stamp != nil || s.frame != .none else { return img }
        let e = img.extent
        let turn = CGImagePropertyOrientation(rawValue: s.orientation) ?? .up
        var up = upright(img, turn)
        let size = up.extent.size
        if let text = s.stamp {
            let box = stampRect(size, text, s.frame)
            let pad = box.height
            let area = box.insetBy(dx: -pad, dy: -pad)
            if let digits = overlay("date", text, area.size, draw: { c, drawn in drawStamp(c, text, scale: drawn.width / area.width, pad: pad) }) {
                up = stretched(digits, to: area).composited(over: up)
            }
        }
        if s.frame != .none, let border = overlay("frame", "\(s.frame.rawValue)", size, draw: { c, drawn in drawFrame(c, drawn, s.frame) }) {
            up = stretched(border, to: up.extent).composited(over: up)
        }
        let back: CGImagePropertyOrientation = turn == .right ? .left : turn == .left ? .right : turn
        return upright(up, back).cropped(to: e)
    }

    private static func upright(_ img: CIImage, _ o: CGImagePropertyOrientation) -> CIImage {
        guard o != .up else { return img }
        let turned = img.oriented(o)
        return turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    }

    /// Partie visible à l'intérieur du cadre. Origine en bas à gauche.
    private static func window(_ size: CGSize, _ frame: FrameStyle) -> CGRect {
        let s = min(size.width, size.height)
        switch frame {
        case .none: return CGRect(origin: .zero, size: size)
        case .instant: return CGRect(x: 0.05 * s, y: 0.17 * s, width: size.width - 0.1 * s, height: size.height - 0.22 * s)
        case .negative: return CGRect(origin: .zero, size: size).insetBy(dx: 0.04 * s, dy: 0.04 * s)
        }
    }

    /// Place de la date : en bas à droite de la partie visible. Origine en bas à gauche.
    private static func stampRect(_ size: CGSize, _ text: String, _ frame: FrameStyle) -> CGRect {
        let s = min(size.width, size.height)
        let h = 0.042 * s
        let inside = window(size, frame)
        let w = stampWidth(text) * h
        return CGRect(x: inside.maxX - 0.05 * s - w, y: inside.minY + 0.05 * s, width: w, height: h)
    }

    /// La même place, dans un aperçu de taille `size` (origine en haut à gauche) : l'interface évite de la couvrir.
    static func stampArea(in size: CGSize, _ s: LookSettings) -> CGRect? {
        guard let text = s.stamp, size.width > 0, size.height > 0 else { return nil }
        let turn = CGImagePropertyOrientation(rawValue: s.orientation) ?? .up
        let sideways = turn == .left || turn == .right
        let up = sideways ? CGSize(width: size.height, height: size.width) : size
        let r = stampRect(up, text, s.frame)
        let y = up.height - r.maxY   // Origine en haut à gauche de la photo redressée.
        switch turn {
        case .right: return CGRect(x: y, y: size.height - r.maxX, width: r.height, height: r.width)
        case .left: return CGRect(x: size.width - y - r.height, y: r.minX, width: r.height, height: r.width)
        case .down: return CGRect(x: size.width - r.maxX, y: size.height - y - r.height, width: r.width, height: r.height)
        default: return CGRect(x: r.minX, y: y, width: r.width, height: r.height)
        }
    }

    /// Jour, mois, année : « 24 12 '26 ». Calendrier habituel, quel que soit celui du téléphone.
    static func stamp(for date: Date) -> String {
        let d = Calendar(identifier: .gregorian).dateComponents([.day, .month, .year], from: date)
        return String(format: "%02d %02d '%02d", d.day ?? 1, d.month ?? 1, (d.year ?? 2000) % 100)
    }

    // Largeurs en part de la hauteur des chiffres.
    private static func advance(_ ch: Character) -> CGFloat { ch == " " ? 0.5 : ch == "'" ? 0.3 : 0.76 }
    private static func stampWidth(_ text: String) -> CGFloat { text.reduce(0) { $0 + advance($1) } - 0.2 + 0.1 }

    /// Chiffres à sept segments, dessinés ici : aucune police.
    private static func drawStamp(_ c: CGContext, _ text: String, scale: CGFloat, pad: CGFloat) {
        let h = pad * scale   // La marge vaut la hauteur des chiffres.
        let t = 0.19 * h
        let w = 0.56 * h
        let path = CGMutablePath()
        // Un segment : barre aux bouts taillés en pointe.
        func bar(_ a: CGPoint, _ b: CGPoint) {
            let flat = a.y == b.y
            let g = 0.025 * h
            let r = t / 2
            let p = flat
                ? [(a.x + g, a.y), (a.x + g + r, a.y + r), (b.x - g - r, a.y + r), (b.x - g, a.y), (b.x - g - r, a.y - r), (a.x + g + r, a.y - r)]
                : [(a.x, a.y + g), (a.x + r, a.y + g + r), (a.x + r, b.y - g - r), (a.x, b.y - g), (a.x - r, b.y - g - r), (a.x - r, a.y + g + r)]
            path.addLines(between: p.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        }
        //            haut, haut droite, bas droite, bas, bas gauche, haut gauche, milieu
        let lit: [Character: String] = ["0": "abcdef", "1": "bc", "2": "abged", "3": "abgcd", "4": "fgbc", "5": "afgcd",
                                        "6": "afgedc", "7": "abc", "8": "abcdefg", "9": "abcdfg"]
        var x = h
        let y = h
        for ch in text {
            let l = x + t / 2, r = x + w - t / 2, low = y + t / 2, mid = y + h / 2, high = y + h - t / 2
            if ch == "'" {
                path.addLines(between: [CGPoint(x: x, y: y + h), CGPoint(x: x + t, y: y + h), CGPoint(x: x + t * 0.7, y: y + 0.7 * h), CGPoint(x: x + t * 0.1, y: y + 0.7 * h)])
                path.closeSubpath()
            }
            for seg in lit[ch] ?? "" {
                switch seg {
                case "a": bar(CGPoint(x: l, y: high), CGPoint(x: r, y: high))
                case "b": bar(CGPoint(x: r, y: mid), CGPoint(x: r, y: high))
                case "c": bar(CGPoint(x: r, y: low), CGPoint(x: r, y: mid))
                case "d": bar(CGPoint(x: l, y: low), CGPoint(x: r, y: low))
                case "e": bar(CGPoint(x: l, y: low), CGPoint(x: l, y: mid))
                case "f": bar(CGPoint(x: l, y: mid), CGPoint(x: l, y: high))
                default: bar(CGPoint(x: l, y: mid), CGPoint(x: r, y: mid))
                }
            }
            x += advance(ch) * h
        }
        // Légère inclinaison, comme sur les appareils d'époque.
        var lean = CGAffineTransform(a: 1, b: 0, c: 0.1, d: 1, tx: -0.1 * y, ty: 0)
        guard let slanted = path.copy(using: &lean) else { return }
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor { CGColor(colorSpace: sRGB, components: [r, g, b, a])! }
        // Ombre discrète pour rester lisible sur une image claire, puis lueur rouge et chiffres orange.
        for (shadow, blur) in [(color(0.12, 0, 0, 1), 0.7), (color(0.12, 0, 0, 1), 0.35), (color(1, 0.2, 0, 0.7), 0.3)] {
            c.setShadow(offset: .zero, blur: blur * h, color: shadow)
            c.setFillColor(color(1, 0.56, 0.14, 1))
            c.addPath(slanted)
            c.fillPath()
        }
    }

    private static func drawFrame(_ c: CGContext, _ size: CGSize, _ frame: FrameStyle) {
        let s = min(size.width, size.height)
        let hole = window(size, frame)
        let all = CGRect(origin: .zero, size: size)
        if frame == .instant {
            c.setFillColor(CGColor(colorSpace: sRGB, components: [0.965, 0.955, 0.93, 1])!)
            c.addRect(all)
            c.addPath(CGPath(roundedRect: hole, cornerWidth: 0.008 * s, cornerHeight: 0.008 * s, transform: nil))
            c.fillPath(using: .evenOdd)
            // Petite ombre intérieure : l'image est posée sous le papier.
            c.setStrokeColor(CGColor(colorSpace: sRGB, components: [0, 0, 0, 0.22])!)
            c.setLineWidth(max(1, 0.0016 * s))
            c.addPath(CGPath(roundedRect: hole, cornerWidth: 0.008 * s, cornerHeight: 0.008 * s, transform: nil))
            c.strokePath()
            return
        }
        // Fenêtre de négatif limée à la main : bords un peu irréguliers, toujours les mêmes.
        var draw = Draw(seed: 7, salt: 0xF11E)
        let path = CGMutablePath()
        let r = 0.022 * s
        let corners: [(CGPoint, CGFloat)] = [(CGPoint(x: hole.maxX - r, y: hole.maxY - r), 0), (CGPoint(x: hole.minX + r, y: hole.maxY - r), 0.5),
                                              (CGPoint(x: hole.minX + r, y: hole.minY + r), 1), (CGPoint(x: hole.maxX - r, y: hole.minY + r), 1.5)]
        var points: [CGPoint] = []
        for (i, corner) in corners.enumerated() {
            for k in 0...6 {
                let a = (corner.1 + CGFloat(k) / 12) * .pi
                points.append(CGPoint(x: corner.0.x + cos(a) * r, y: corner.0.y + sin(a) * r))
            }
            let next = corners[(i + 1) % 4]
            let a = points[points.count - 1]
            let b = CGPoint(x: next.0.x + cos(next.1 * .pi) * r, y: next.0.y + sin(next.1 * .pi) * r)
            for k in 1..<40 {
                let f = CGFloat(k) / 40
                points.append(CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f))
            }
        }
        path.addLines(between: points.map { CGPoint(x: $0.x + draw.next(-0.0022...0.0022) * s, y: $0.y + draw.next(-0.0022...0.0022) * s) })
        path.closeSubpath()
        c.setFillColor(CGColor(colorSpace: sRGB, components: [0.025, 0.022, 0.02, 1])!)
        c.addRect(all)
        c.addPath(path)
        c.fillPath(using: .evenOdd)
    }

    // MARK: - Dessins

    /// Dessin transparent aux proportions de `size`. Gardé pour l'aperçu, refait pour chaque photo.
    private static func overlay(_ kind: String, _ key: String, _ size: CGSize, draw: (CGContext, CGSize) -> Void) -> CIImage? {
        let k = min(1, overlaySide / min(size.width, size.height))
        let w = max(1, Int((size.width * k).rounded()))
        let h = max(1, Int((size.height * k).rounded()))
        return overlays.image(kind, "\(key) \(w)x\(h)", keep: k == 1) {
            bitmap(w, h, kCVPixelFormatType_32BGRA) { base, stride in
                let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                guard let c = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: stride, space: sRGB, bitmapInfo: info) else { return }
                c.clear(CGRect(x: 0, y: 0, width: w, height: h))
                draw(c, CGSize(width: w, height: h))
            }.map { CIImage(cvPixelBuffer: $0, options: [.colorSpace: sRGB]) }
        }
    }

    /// Mémoire partagée avec le processeur graphique : rien n'est recopié à chaque image de l'aperçu.
    private static func bitmap(_ w: Int, _ h: Int, _ format: OSType, _ fill: (UnsafeMutableRawPointer, Int) -> Void) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, format, options, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        fill(base, CVPixelBufferGetBytesPerRow(buffer))
        return buffer
    }

    /// Étire un dessin sur `area`. Les bords sont prolongés, sinon ils deviendraient transparents en agrandissant.
    private static func stretched(_ img: CIImage, to area: CGRect) -> CIImage {
        let t = CGAffineTransform(scaleX: area.width / img.extent.width, y: area.height / img.extent.height)
            .concatenating(CGAffineTransform(translationX: area.minX, y: area.minY))
        return (t.isIdentity ? img : img.clampedToExtent().transformed(by: t)).cropped(to: area)
    }
}
