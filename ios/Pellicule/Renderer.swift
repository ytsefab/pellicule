import CoreImage
import ImageIO
import Metal
import QuartzCore

/// Rendu GPU partagé : aperçu en direct, vignettes de filtres et photo finale.
final class Renderer {
    static let shared = Renderer()

    let device: MTLDevice?
    private let queue: MTLCommandQueue?
    let context: CIContext

    private init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        let options: [CIContextOption: Any] = [
            .workingColorSpace: Look.workingSpace,
            .outputColorSpace: Look.outputSpace,
            .cacheIntermediates: false,
            .name: "Pellicule",
        ]
        if let queue {
            context = CIContext(mtlCommandQueue: queue, options: options)
        } else {
            context = CIContext(options: options)
        }
    }

    /// Dessine une image (origine en (0, 0), déjà à la taille de la surface) dans un calque Metal.
    func draw(_ image: CIImage, in layer: CAMetalLayer) {
        guard let queue, let drawable = layer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { return }
        let texture = drawable.texture
        let destination = CIRenderDestination(width: texture.width, height: texture.height,
                                              pixelFormat: texture.pixelFormat, commandBuffer: buffer,
                                              mtlTextureProvider: { texture })
        destination.colorSpace = Look.outputSpace
        _ = try? context.startTask(toRender: image, from: CGRect(x: 0, y: 0, width: texture.width, height: texture.height),
                                   to: destination, at: .zero)
        buffer.present(drawable)
        buffer.commit()
    }

    /// Une vignette par filtre, à partir d'une petite image.
    func filterThumbs(from image: CIImage) -> [CGImage?] {
        FILTERS.map { context.createCGImage($0.matrix.apply(to: image), from: image.extent, format: .RGBA8, colorSpace: Look.outputSpace) }
    }

    /**
     Photo de l'appareil -> photo Pellicule, prête à enregistrer (JPEG) + miniature.
     `orientation` redresse la photo selon la façon dont le téléphone était tenu.
     `first` : première prise d'une double exposition.
     */
    func renderPhoto(_ data: Data, _ settings: LookSettings, orientation: CGImagePropertyOrientation, first: Data? = nil) -> (jpeg: Data, thumb: CGImage?)? {
        guard var source = SourcePhoto.open(data) else { return nil }
        let kept = source.properties
        if SourcePhoto.isRaw(data) {
            // Développée une seule fois : sinon elle le serait à chaque étape, avec quatre fois plus de mémoire.
            guard let flat = context.createCGImage(source, from: source.extent.integral, format: .RGBA8, colorSpace: Look.outputSpace) else { return nil }
            source = CIImage(cgImage: flat)
        } else if case let size = source.extent.size, size.width * size.height > Renderer.largest {
            // Photo géante : lue directement plus petite, l'iPhone n'aurait pas la mémoire de la déplier.
            let k = sqrt(Renderer.largest / (size.width * size.height))
            guard let smaller = Look.small(data, side: Int(max(size.width, size.height) * k)) else { return nil }
            source = CIImage(cgImage: smaller)
        }
        if let first {
            guard let under = CIImage(data: first, options: [.applyOrientationProperty: true]) else { return nil }
            source = Look.expose(under, source)
        }
        var image = Look.crop(source, aspect: settings.aspect)
        var settings = settings
        settings.orientation = orientation.rawValue
        image = Look.render(image, settings, grainOffset: CGPoint(x: CGFloat.random(in: 0..<1), y: CGFloat.random(in: 0..<1)))
        image = image.oriented(orientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))

        guard let jpeg = encode(image, kept) else { return nil }
        let thumb = Look.small(jpeg, side: 400)
        return (jpeg, thumb)
    }

    /// Au-delà, la photo est calculée par bandes : d'un seul tenant, 48 Mpx demanderaient plus de 1,5 Go de mémoire.
    private static let wholeLimit: CGFloat = 16_000_000
    /// Au-delà, la photo enregistrée est réduite à cette taille. Un panorama d'iPhone entier passe.
    private static let largest: CGFloat = 64_000_000
    private static let bandHeight = 256

    /// `kept` : date, lieu et appareil de la photo de départ, que les effets superposés font perdre en route.
    private func encode(_ image: CIImage, _ kept: [String: Any]) -> Data? {
        let quality = kCGImageDestinationLossyCompressionQuality
        let kept = kept.filter { ["{Exif}", "{TIFF}", "{GPS}", "{IPTC}"].contains($0.key) }
        let size = image.extent.size
        guard size.width * size.height > Renderer.wholeLimit else {
            return context.jpegRepresentation(of: image.settingProperties(kept), colorSpace: Look.outputSpace,
                                              options: [CIImageRepresentationOption(rawValue: quality as String): 0.92])
        }
        let w = Int(size.width), h = Int(size.height)
        let info = CGImageAlphaInfo.noneSkipLast.rawValue
        guard let page = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: Look.outputSpace, bitmapInfo: info),
              let base = page.data else { return nil }
        for top in stride(from: 0, to: h, by: Renderer.bandHeight) {
            let rows = min(Renderer.bandHeight, h - top)
            autoreleasepool {
                context.render(image, toBitmap: base + top * page.bytesPerRow, rowBytes: page.bytesPerRow,
                               bounds: CGRect(x: 0, y: h - top - rows, width: w, height: rows), format: .RGBA8, colorSpace: Look.outputSpace)
            }
        }
        let jpeg = NSMutableData()
        guard let whole = page.makeImage(),
              let file = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return nil }
        var details = Dictionary(uniqueKeysWithValues: kept.map { ($0.key as CFString, $0.value) })
        details[quality] = 0.92
        CGImageDestinationAddImage(file, whole, details as CFDictionary)
        return CGImageDestinationFinalize(file) ? jpeg as Data : nil
    }
}
