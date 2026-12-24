import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// Pourquoi une photo n'est pas (ou peut-être pas) dans Photos.
enum SaveFailure {
    case denied, restricted, space, render, uncertain, other

    var message: String {
        switch self {
        case .denied: return "Pellicule n’a pas le droit d’ajouter des photos. Autorise-le dans les réglages de Pellicule, rubrique Photos."
        case .restricted: return "L’ajout de photos est bloqué sur cet iPhone, par exemple par Temps d’écran."
        case .space: return "Il n’y a plus assez de place sur l’iPhone. Libère de l’espace, puis réessaie."
        case .render: return "La photo n’a pas pu être préparée."
        case .uncertain: return "L’app s’est fermée pendant l’enregistrement. Regarde dans Photos si la photo y est déjà."
        case .other: return "Photos n’a pas accepté la photo."
        }
    }
}

/// Ajout à la photothèque (accès « ajout seulement » : Pellicule ne lit pas tes photos).
enum PhotoSaver {
    private static var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .addOnly) }
    static var isAllowed: Bool { status == .authorized || status == .limited }
    static var mustAsk: Bool { status == .notDetermined }

    /// Demande l'accès si besoin. `completion` (fil principal) reçoit nil si l'ajout est permis.
    static func authorize(completion: @escaping (SaveFailure?) -> Void) {
        func answer(_ status: PHAuthorizationStatus) -> SaveFailure? {
            switch status {
            case .authorized, .limited: return nil
            case .restricted: return .restricted
            default: return .denied
            }
        }
        guard mustAsk else { return completion(answer(status)) }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async { completion(answer(status)) }
        }
    }

    /// `completion` (fil quelconque) reçoit nil une fois la photo confirmée par Photos.
    static func save(_ jpeg: Data, name: String, date: Date, completion: @escaping (SaveFailure?) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = date   // Classe la photo au moment où elle a été prise, même enregistrée plus tard.
            request.addResource(with: .photo, data: jpeg, options: options)
        }, completionHandler: { ok, error in
            completion(ok ? nil : failure(from: error))
        })
    }

    static func failure(from error: Error?) -> SaveFailure {
        var next = error as NSError?
        while let e = next {
            if e.domain == PHPhotosErrorDomain {
                switch PHPhotosError.Code(rawValue: e.code) {
                case .accessUserDenied: return .denied
                case .accessRestricted: return .restricted
                case .notEnoughSpace: return .space
                default: break
                }
            }
            if e.domain == NSCocoaErrorDomain, e.code == NSFileWriteOutOfSpaceError { return .space }
            if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOSPC) { return .space }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .other
    }

    /// Si le rendu a échoué, la photo partagée est l'original : HEIC, ou JPEG.
    private static func fileExtension(of photo: Data) -> String {
        CGImageSourceCreateWithData(photo as CFData, nil).flatMap(CGImageSourceGetType)
            .flatMap { UTType($0 as String)?.preferredFilenameExtension }?.replacingOccurrences(of: "jpeg", with: "jpg") ?? "jpg"
    }

    /// Feuille de partage du système. Les photos passent par un fichier, ou telles quelles s'il n'y a plus de place.
    static func share(_ photos: [Data], from controller: UIViewController, source: UIView, onClose: (() -> Void)? = nil) {
        let items: [Any] = photos.enumerated().compactMap { i, jpeg in
            let name = (i == 0 ? "Pellicule." : "Pellicule \(i + 1).") + fileExtension(of: jpeg)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            do {
                try jpeg.write(to: url, options: .atomic)
                return url
            } catch {
                return UIImage(data: jpeg)
            }
        }
        guard !items.isEmpty else {
            onClose?()
            return
        }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = source
        sheet.popoverPresentationController?.sourceRect = source.bounds
        sheet.completionWithItemsHandler = { _, _, _, _ in onClose?() }
        controller.present(sheet, animated: true)
    }
}

/// Dernière photo en plein écran, avec partage.
final class PhotoViewController: UIViewController {
    private let jpeg: Data
    private let imageView = UIImageView()
    private let shareButton = UIButton(type: .system)

    init(jpeg: Data) {
        self.jpeg = jpeg
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
        overrideUserInterfaceStyle = .dark   // La photo est toujours présentée sur fond noir.
    }

    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        imageView.image = UIImage(data: jpeg)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "Dernière photo"

        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        close.tintColor = Palette.ink
        close.accessibilityLabel = "Fermer"
        close.addTarget(self, action: #selector(dismissSelf), for: .touchUpInside)

        shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        shareButton.setTitle("  Partager", for: .normal)
        shareButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        shareButton.tintColor = Palette.onAccent
        shareButton.backgroundColor = Palette.accent
        shareButton.layer.cornerRadius = 22
        shareButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 22, bottom: 0, right: 22)
        shareButton.addTarget(self, action: #selector(share), for: .touchUpInside)

        for v in [imageView, close, shareButton] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            close.widthAnchor.constraint(equalToConstant: 44),
            close.heightAnchor.constraint(equalToConstant: 44),
            shareButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -20),
            shareButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shareButton.heightAnchor.constraint(equalToConstant: 44),
        ])

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(dismissSelf))
        swipe.direction = .down
        view.addGestureRecognizer(swipe)
    }

    @objc private func dismissSelf() {
        dismiss(animated: true)
    }

    @objc private func share() {
        PhotoSaver.share([jpeg], from: self, source: shareButton)
    }
}
