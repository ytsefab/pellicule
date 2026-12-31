import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Photo à retoucher : ses données telles quelles, jamais modifiées, et ce qu'il faut pour la montrer.
struct SourcePhoto {
    let data: Data
    /// Copie réduite et redressée.
    let preview: CIImage
    /// Largeur / hauteur exactes de la photo redressée.
    let aspect: CGFloat
    let taken: Taken?

    struct Taken {
        let date: Date
        /// Jour de la prise de vue, là où elle a été faite : il ne dépend pas du fuseau horaire d'aujourd'hui.
        let stamp: String
    }

    /// Lit une photo choisie. Hors du fil principal ; nil si ce n'est pas une image lisible.
    init?(data: Data, name: String?) {
        guard let size = SourcePhoto.open(data)?.extent.size, size.width >= 1, size.height >= 1 else { return nil }
        aspect = size.width / size.height
        // Assez de pixels sur le petit côté pour un panorama recadré, sans copie démesurée.
        let side = min(4096, max(1440, 900 * max(aspect, 1 / aspect)))
        let small: CIImage?
        if SourcePhoto.isRaw(data) {
            small = SourcePhoto.open(data, scale: Float(min(1, side / max(size.width, size.height)))).flatMap { image in
                Renderer.shared.context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: Look.outputSpace)
            }.map { CIImage(cgImage: $0) }
        } else {
            small = Look.reduced(data, side: Int(side))
        }
        guard let small else { return nil }
        self.data = data
        preview = small
        taken = SourcePhoto.date(in: data) ?? name.flatMap(SourcePhoto.date(inName:))
    }

    private static func type(of data: Data) -> UTType? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
    }

    static func isRaw(_ data: Data) -> Bool { type(of: data)?.conforms(to: .rawImage) == true }

    /// L'image en pleine taille, redressée, son origine en (0, 0). `scale` ne réduit que les photos RAW.
    static func open(_ data: Data, scale: Float = 1) -> CIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let known = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any] ?? [:]
        if isRaw(data) {
            guard let raw = CIRAWFilter(imageData: data, identifierHint: type(of: data)?.identifier) else { return nil }
            raw.scaleFactor = scale
            guard let image = raw.outputImage else { return nil }
            var kept: [String: Any] = [:]   // Date, lieu et appareil.
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] { kept[key as String] = known[key] }
            // L'image est déjà redressée : gardée, cette étiquette ferait tourner la copie une seconde fois.
            var tiff = known[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            tiff?[kCGImagePropertyTIFFOrientation] = nil
            kept[kCGImagePropertyTIFFDictionary as String] = tiff
            return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)).settingProperties(kept)
        }
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        guard known[kCGImagePropertyHasAlpha] as? Bool == true else { return image }
        // Une photo enregistrée n'a pas de transparence : fond blanc, comme dans l'aperçu.
        return image.composited(over: CIImage(color: .white)).cropped(to: image.extent).settingProperties(image.properties)
    }

    // MARK: - Date de la prise de vue

    private static func date(in data: Data) -> Taken? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] else { return nil }
        for (key, zone) in [(kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal),
                            (kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized)] {
            guard let text = exif[key] as? String else { continue }
            let reader = DateFormatter()
            reader.locale = Locale(identifier: "en_US_POSIX")
            reader.calendar = Calendar(identifier: .gregorian)
            reader.dateFormat = "yyyy:MM:dd HH:mm:ss"
            guard let local = reader.date(from: text) else { continue }   // Écarte aussi les dates vides, « 0000:00:00 ».
            var date = local
            if let zone = exif[zone] as? String {
                reader.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
                date = reader.date(from: text + zone) ?? local
            }
            return Taken(date: date, stamp: Look.stamp(for: local))
        }
        return nil
    }

    /// Photo de Pellicule dont la date a été effacée : son nom la contient encore.
    private static func date(inName name: String) -> Taken? {
        guard name.hasPrefix("Pellicule_"), let seconds = TimeInterval(name.dropFirst(10).prefix { $0.isNumber }), seconds > 1_000_000_000 else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        return Taken(date: date, stamp: Look.stamp(for: date))
    }
}

/// D'où vient la photo à retoucher.
enum EditSource {
    /// Dernière photo de Pellicule, déjà en mémoire.
    case data(Data)
    /// Photo choisie dans le sélecteur d'iOS, peut-être encore dans iCloud.
    case picked(NSItemProvider)

    /// `completion` (fil quelconque) reçoit nil si la photo n'est pas arrivée ou n'est pas lisible.
    /// Renvoie de quoi arrêter un téléchargement.
    func load(completion: @escaping (SourcePhoto?) -> Void) -> Progress? {
        switch self {
        case .data(let data):
            DispatchQueue.global(qos: .userInitiated).async { completion(autoreleasepool { SourcePhoto(data: data, name: nil) }) }
            return nil
        case .picked(let provider):
            // Une photo RAW accompagnée de son JPEG : le JPEG, celui que montre Photos.
            let types = provider.registeredTypeIdentifiers.filter { UTType($0)?.conforms(to: .image) == true }
            guard let type = types.first(where: { UTType($0)?.conforms(to: .rawImage) == false }) ?? types.first else {
                completion(nil)
                return nil
            }
            return provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                // Le fichier disparaît à la fin de ce bloc, mais ses données restent lisibles.
                let data = url.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
                completion(data.flatMap { data in autoreleasepool { SourcePhoto(data: data, name: provider.suggestedName) } })
            }
        }
    }
}
