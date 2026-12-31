import ImageIO
import PhotosUI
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

/// Dernière photo en plein écran : la partager, la modifier ou en choisir une autre.
final class PhotoViewController: UIViewController, PHPickerViewControllerDelegate {
    private let photo: Data?
    private let imageView = UIImageView()
    private let otherButton: CardButton
    private let shareButton = CardButton(label: "Partager", symbol: "square.and.arrow.up", title: "Partager")
    private let editButton = CardButton(label: "Modifier", symbol: "slider.horizontal.3", title: "Modifier")
    private let photosButton = CardButton(label: "Ouvrir Photos", symbol: "photo.on.rectangle", title: "Ouvrir Photos")

    /// Ouvre la retouche par-dessus cet écran.
    var onEdit: ((EditSource) -> Void)?

    /// `photo` nil : aucune photo prise depuis l'ouverture de l'app.
    init(photo: Data?) {
        self.photo = photo
        let title = photo == nil ? "Choisir une photo" : "Autre photo"
        otherButton = CardButton(label: photo == nil ? title : "Modifier une autre photo", symbol: "photo.badge.plus", title: title)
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
        // À la taille de l'écran : une photo de 48 Mpx dépliée entière occuperait 200 Mo.
        let side = max(UIScreen.main.nativeBounds.width, UIScreen.main.nativeBounds.height)
        imageView.image = photo.flatMap { Look.small($0, side: Int(side)) }.map { UIImage(cgImage: $0) }
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = photo != nil
        imageView.accessibilityLabel = "Dernière photo"
        let message = UILabel()
        message.text = "Choisis une photo à modifier.\n\nPellicule ne voit que celle que tu choisis, et ne la change pas : la retouche est enregistrée à part."
        message.font = .systemFont(ofSize: 16)
        message.textColor = Palette.ink
        message.numberOfLines = 0
        message.textAlignment = .center
        message.isHidden = photo != nil

        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)), for: .normal)
        close.tintColor = Palette.ink
        close.accessibilityLabel = "Fermer"
        close.addTarget(self, action: #selector(dismissSelf), for: .touchUpInside)

        otherButton.addTarget(self, action: #selector(choose), for: .touchUpInside)
        shareButton.addTarget(self, action: #selector(share), for: .touchUpInside)
        editButton.addTarget(self, action: #selector(edit), for: .touchUpInside)
        photosButton.addTarget(self, action: #selector(openPhotos), for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: photo == nil ? [photosButton, otherButton] : [otherButton, shareButton, editButton])
        row.distribution = .fillEqually
        row.spacing = 8

        for v in [imageView, message, close, row] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            message.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -40),
            message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 36),
            message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -36),
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            close.widthAnchor.constraint(equalToConstant: 44),
            close.heightAnchor.constraint(equalToConstant: 44),
            row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            row.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
            row.heightAnchor.constraint(equalToConstant: 60),
        ])

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(dismissSelf))
        swipe.direction = .down
        view.addGestureRecognizer(swipe)
    }

    @objc private func dismissSelf() {
        dismiss(animated: true)
    }

    @objc private func share() {
        if let photo { PhotoSaver.share([photo], from: self, source: shareButton) }
    }

    @objc private func edit() {
        if let photo { onEdit?(.data(photo)) }
    }

    @objc private func openPhotos() {
        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
    }

    /// Le sélecteur appartient à iOS : il montre toutes les photos sans donner à l'app le droit de les lire.
    @objc private func choose() {
        var wanted = PHPickerConfiguration()
        wanted.filter = .images
        wanted.preferredAssetRepresentationMode = .current   // Le fichier d'origine, sans conversion.
        let picker = PHPickerViewController(configuration: wanted)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) {
            if let provider = results.first?.itemProvider { self.onEdit?(.picked(provider)) }
        }
    }
}
