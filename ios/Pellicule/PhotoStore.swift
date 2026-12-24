import CoreImage
import ImageIO
import UIKit

/// L'app est-elle à l'écran ? Lu par tous les fils : le processeur graphique est interdit en arrière-plan.
final class AppActivity {
    static let shared = AppActivity()

    private let lock = NSLock()
    private var background = false
    private var departures = 0

    /// Appelé par l'écran principal avant toute autre réaction : l'ordre des notifications n'est pas garanti.
    func set(background new: Bool) {
        lock.lock()
        background = new
        if new { departures += 1 }
        lock.unlock()
    }

    var isBackground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return background
    }

    /// Nombre de passages en arrière-plan : s'il change pendant un rendu, ce rendu n'est pas fiable.
    var departureCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return departures
    }
}

/// Une photo prise, pas encore confirmée par Photos.
final class PhotoJob {
    /// Ce qu'il faut pour refaire le rendu plus tard.
    struct Info: Codable {
        var date: Date
        var settings: LookSettings
        var orientation: UInt32
        /// Rendus commencés sans aller au bout : évite de replanter à chaque lancement sur la même photo.
        var attempts = 0
    }

    let id: String
    var info: Info
    /// Original gardé en mémoire, seulement si le disque n'a pas pu le recevoir.
    var memory: Data?
    /// Son rendu, gardé en mémoire dans le même cas.
    var memoryRendered: Data?
    /// Pourquoi elle n'est pas enregistrée ; nil tant qu'elle peut avancer toute seule. Fil principal.
    var failure: SaveFailure?

    init(id: String, info: Info) {
        self.id = id
        self.info = info
    }

    var fileName: String { "Pellicule_\(Int(info.date.timeIntervalSince1970)).jpg" }
}

/**
 Photos en attente, sur disque : un dossier par photo, avec l'original, les réglages et, une fois prêt, le rendu.
 Le dossier n'est supprimé qu'après confirmation de Photos. Exclu de la sauvegarde iCloud.
 */
final class PhotoStore {
    private let root: URL
    private let files = FileManager.default

    init() {
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("PhotosEnAttente", isDirectory: true)
    }

    private func folder(_ job: PhotoJob) -> URL { root.appendingPathComponent(job.id, isDirectory: true) }
    /// HEIC ou JPEG selon l'appareil : le nom date de la 1.2, dont les photos en attente doivent rester lisibles.
    private func original(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("original.jpg") }
    private func rendered(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("rendu.jpg") }
    private func infoFile(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("reglages.json") }
    private func savingMark(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("envoi") }

    /// Met une photo de côté. Si le disque la refuse, elle reste en mémoire.
    func add(_ data: Data, info: PhotoJob.Info) -> PhotoJob {
        let job = PhotoJob(id: UUID().uuidString, info: info)
        do {
            try files.createDirectory(at: folder(job), withIntermediateDirectories: true)
            var url = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            try JSONEncoder().encode(info).write(to: infoFile(job), options: .atomic)
            try data.write(to: original(job), options: .atomic)
        } catch {
            try? files.removeItem(at: folder(job))
            job.memory = data
        }
        return job
    }

    /// Photos laissées par un lancement précédent, de la plus ancienne à la plus récente.
    func load() -> [PhotoJob] {
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var jobs: [PhotoJob] = []
        for url in folders {
            let job = PhotoJob(id: url.lastPathComponent,
                               info: PhotoJob.Info(date: Date(), settings: LookSettings(), orientation: 1))
            // « .fini » : déjà confirmée par Photos, il ne restait qu'à effacer. Sans original : rien à récupérer.
            guard url.pathExtension != "fini", files.fileExists(atPath: original(job).path) else {
                try? files.removeItem(at: url)
                continue
            }
            if let data = try? Data(contentsOf: infoFile(job)), let info = try? JSONDecoder().decode(PhotoJob.Info.self, from: data) {
                job.info = info
            }
            if files.fileExists(atPath: savingMark(job).path) {
                job.failure = .uncertain
            } else if job.info.attempts >= 3 {
                job.failure = .render
            }
            jobs.append(job)
        }
        return jobs.sorted { $0.info.date < $1.info.date }
    }

    func originalData(_ job: PhotoJob) -> Data? { job.memory ?? (try? Data(contentsOf: original(job))) }

    /// Le rendu déjà prêt, s'il est entier ; nil sinon, pour qu'il soit refait depuis l'original.
    func renderedData(_ job: PhotoJob) -> Data? {
        if let jpeg = job.memoryRendered { return jpeg }
        guard let jpeg = try? Data(contentsOf: rendered(job)), PhotoStore.isComplete(jpeg) else { return nil }
        return jpeg
    }

    /// Un JPEG entier se termine par FF D9 et se décode. Ne sert qu'aux rendus relus sur disque.
    private static func isComplete(_ jpeg: Data) -> Bool {
        guard jpeg.suffix(2).elementsEqual([0xFF, 0xD9]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options) != nil
    }

    func keepRendered(_ jpeg: Data, _ job: PhotoJob) {
        if job.memory != nil {
            job.memoryRendered = jpeg
        } else {
            try? jpeg.write(to: rendered(job), options: .atomic)
        }
    }

    func setAttempts(_ n: Int, _ job: PhotoJob) {
        job.info.attempts = n
        guard job.memory == nil else { return }
        try? JSONEncoder().encode(job.info).write(to: infoFile(job), options: .atomic)
    }

    /// Marque posée juste avant de confier la photo à Photos : si l'app est fermée avant la réponse,
    /// on saura au retour qu'elle est peut-être déjà enregistrée.
    func markSaving(_ saving: Bool, _ job: PhotoJob) {
        guard job.memory == nil else { return }
        if saving {
            try? Data().write(to: savingMark(job))
        } else {
            try? files.removeItem(at: savingMark(job))
        }
    }

    /// Le renommage est instantané : une fermeture pendant l'effacement ne fait pas revenir la photo.
    func remove(_ job: PhotoJob) {
        let done = folder(job).appendingPathExtension("fini")
        do {
            try files.moveItem(at: folder(job), to: done)
            try files.removeItem(at: done)
        } catch {
            try? files.removeItem(at: folder(job))
        }
    }
}

/**
 De la capture à Photos : mise de côté, rendu, enregistrement, une photo à la fois.
 Tout l'état vit sur le fil principal ; les fichiers et le rendu ont chacun leur file.
 */
final class PhotoPipeline {
    /// Au-delà, le déclencheur refuse plutôt que d'effacer une photo en attente.
    static let limit = 20
    /// Même chose pour les photos que le disque n'a pas pu recevoir : elles occupent la mémoire.
    static let memoryLimit = 3

    /// `date` : moment de la prise de vue (les photos ne finissent pas dans l'ordre où elles sont prises).
    var onSaved: ((_ jpeg: Data, _ thumb: CGImage?, _ date: Date) -> Void)?
    var onFailed: ((_ jpeg: Data?, _ thumb: CGImage?, _ date: Date) -> Void)?
    /// La file est arrêtée et de nouvelles photos sont bloquées : un seul message pour toutes.
    var onBlocked: (() -> Void)?

    private let store = PhotoStore()
    private let files = DispatchQueue(label: "pellicule.files", qos: .userInitiated)
    private let render = DispatchQueue(label: "pellicule.photo", qos: .userInitiated)
    private var jobs: [PhotoJob] = []
    private var working = false
    private var newFailure = false

    private var holders = 0
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private enum Prepared {
        case ready(Data, CGImage?)
        case later
        case failed
    }

    /// Photos qui attendent une décision ou un nouvel essai.
    var blocked: [PhotoJob] { jobs.filter { $0.failure != nil } }
    var isFull: Bool {
        jobs.count >= PhotoPipeline.limit || jobs.filter { $0.memory != nil }.count >= PhotoPipeline.memoryLimit
    }

    /// Reprend les photos laissées par le lancement précédent.
    func start() {
        files.async {
            let found = self.store.load()
            DispatchQueue.main.async {
                self.jobs = found + self.jobs
                if !self.blocked.isEmpty { self.reportBlocked() }
                self.pump()
                self.notifyIfSettled()
            }
        }
    }

    /// Reçoit une photo de l'appareil, depuis n'importe quel fil.
    func add(_ data: Data, settings: LookSettings, orientation: CGImagePropertyOrientation) {
        files.async {
            let info = PhotoJob.Info(date: Date(), settings: settings, orientation: orientation.rawValue)
            let job = self.store.add(data, info: info)
            DispatchQueue.main.async {
                self.jobs.append(job)
                self.pump()
            }
        }
    }

    /// L'app revient à l'écran : reprend ce qui attendait, et réessaie si la cause a pu disparaître.
    func resume() {
        for job in jobs {
            switch job.failure {
            case .denied, .restricted:
                if PhotoSaver.isAllowed { job.failure = nil }
            case .space, .other:
                job.failure = nil
            case .render, .uncertain, nil:
                break
            }
        }
        pump()
    }

    /// Nouvel essai demandé par l'utilisateur. Les photos peut-être déjà enregistrées demandent un choix à part.
    func retry() {
        for job in blocked where job.failure != .uncertain {
            if job.failure == .render { files.async { self.store.setAttempts(0, job) } }
            job.failure = nil
        }
        // Passe par la file des fichiers, pour que le compteur soit remis à zéro avant le rendu.
        files.async { DispatchQueue.main.async { self.pump() } }
    }

    /// Enregistre malgré le doute une photo peut-être déjà dans Photos.
    func saveAgain(_ job: PhotoJob) {
        job.failure = nil   // Tout de suite : la question ne doit pas revenir pour cette photo.
        files.async { self.store.markSaving(false, job) }   // Avant la prochaine marque, posée sur la même file.
        pump()
    }

    /// Oublie des photos bloquées ; celles qui sont reparties en enregistrement entre-temps restent.
    func discard(_ chosen: [PhotoJob]) {
        let discarded = chosen.filter { $0.failure != nil }
        jobs.removeAll { job in discarded.contains { $0 === job } }
        files.async { for job in discarded { self.store.remove(job) } }
    }

    /// Le rendu d'une photo en attente, s'il existe.
    func preview(_ job: PhotoJob, completion: @escaping (Data?) -> Void) {
        previews([job]) { completion($0.first) }
    }

    func previews(_ jobs: [PhotoJob], completion: @escaping ([Data]) -> Void) {
        files.async {
            let photos = jobs.compactMap { self.store.renderedData($0) ?? self.store.originalData($0) }
            DispatchQueue.main.async { completion(photos) }
        }
    }

    // MARK: - Temps d'arrière-plan

    /// Demande à iOS de ne pas suspendre l'app, jusqu'au `release` correspondant. Fil principal.
    func hold() {
        holders += 1
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Enregistrement de la photo") { [weak self] in
            self?.endBackgroundTask()   // Temps écoulé : la photo est sur disque, elle reprendra au retour.
        }
    }

    func release() {
        holders = max(0, holders - 1)
        if holders == 0 { endBackgroundTask() }
    }

    /// Comme `release`, une fois la photo reçue écrite sur disque et entrée dans la file.
    func releaseAfterFiles(_ then: @escaping () -> Void) {
        files.async {
            DispatchQueue.main.async {
                then()
                self.release()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Traitement

    /// La photo la plus récente d'abord : c'est celle que l'utilisateur attend.
    private func pump() {
        guard !working, let job = jobs.last(where: { $0.failure == nil }) else { return }
        working = true
        hold()
        render.async {
            let prepared = autoreleasepool { self.prepare(job) }
            DispatchQueue.main.async {
                switch prepared {
                case .ready(let jpeg, let thumb): self.save(job, jpeg, thumb)
                case .later: self.pause()
                case .failed: self.finish(job, .render, nil, nil)
                }
            }
        }
    }

    private func prepare(_ job: PhotoJob) -> Prepared {
        if let jpeg = files.sync(execute: { store.renderedData(job) }) {
            return .ready(jpeg, PhotoPipeline.thumbnail(jpeg))
        }
        let activity = AppActivity.shared
        let departures = activity.departureCount
        guard !activity.isBackground else { return .later }
        guard let data = files.sync(execute: { store.originalData(job) }) else { return .failed }

        let attempts = job.info.attempts
        files.sync { store.setAttempts(attempts + 1, job) }
        let orientation = CGImagePropertyOrientation(rawValue: job.info.orientation) ?? .up
        let result = Renderer.shared.renderPhoto(data, job.info.settings, orientation: orientation)
        // Passage en arrière-plan pendant le rendu : l'image peut être incomplète, on la refera.
        if activity.departureCount != departures {
            files.sync { store.setAttempts(attempts, job) }
            return .later
        }
        guard let result else { return .failed }
        files.sync { store.keepRendered(result.jpeg, job) }
        return .ready(result.jpeg, result.thumb)
    }

    private func save(_ job: PhotoJob, _ jpeg: Data, _ thumb: CGImage?) {
        if PhotoSaver.mustAsk, AppActivity.shared.isBackground { return pause() }
        PhotoSaver.authorize { refusal in
            if let refusal { return self.finish(job, refusal, jpeg, thumb) }
            self.files.async {
                self.store.markSaving(true, job)
                PhotoSaver.save(jpeg, name: job.fileName, date: job.info.date) { failure in
                    self.files.async {
                        if failure == nil { self.store.remove(job) } else { self.store.markSaving(false, job) }
                        DispatchQueue.main.async { self.finish(job, failure, jpeg, thumb) }
                    }
                }
            }
        }
    }

    private func finish(_ job: PhotoJob, _ failure: SaveFailure?, _ jpeg: Data?, _ thumb: CGImage?) {
        job.failure = failure
        if failure == nil, let jpeg {
            jobs.removeAll { $0 === job }
            onSaved?(jpeg, thumb, job.info.date)
        } else {
            newFailure = true
            onFailed?(jpeg, thumb, job.info.date)
        }
        working = false
        pump()
        notifyIfSettled()
        release()
    }

    /// En arrière-plan, on s'arrête là : `resume` relancera la file au retour.
    private func pause() {
        working = false
        if !AppActivity.shared.isBackground { pump() }
        release()
    }

    private func notifyIfSettled() {
        guard newFailure, !jobs.contains(where: { $0.failure == nil }) else { return }
        newFailure = false
        onBlocked?()
    }

    private func reportBlocked() {
        guard let job = blocked.last else { return }
        newFailure = true
        preview(job) { data in self.onFailed?(data, data.flatMap(PhotoPipeline.thumbnail), job.info.date) }
    }

    private static func thumbnail(_ jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
        ] as CFDictionary)
    }
}
