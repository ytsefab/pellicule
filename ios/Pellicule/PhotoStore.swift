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
        /// Double exposition : identifiant de la première prise, superposée à cette photo.
        var first: String?
        /// Retouche d'une photo existante ; `taken` : quand celle-ci a été prise, si elle l'indique.
        var edited: Bool?
        var taken: Date?

        /// Date donnée à la photo dans Photos.
        var shownDate: Date { taken ?? date }
    }

    let id: String
    var info: Info
    /// Original gardé en mémoire, seulement si le disque n'a pas pu le recevoir.
    var memory: Data?
    /// Son rendu, gardé en mémoire dans le même cas.
    var memoryRendered: Data?
    /// Première prise d'une double exposition, dans le même cas ; `waitingFirst` : son dossier, gardé jusqu'à l'enregistrement.
    var memoryFirst: Data?
    var waitingFirst: PhotoJob?
    // Sur la file des fichiers.
    /// Cette photo est une première prise, qui attend la seconde.
    var isFirst = false
    /// Première prise déjà superposée, enregistrée seule ou supprimée : elle ne peut plus servir.
    var isTaken = false
    /// Pourquoi elle n'est pas enregistrée ; nil tant qu'elle peut avancer toute seule. Fil principal.
    var failure: SaveFailure?

    init(id: String, info: Info) {
        self.id = id
        self.info = info
    }

    var fileName: String { "Pellicule_\(Int(info.shownDate.timeIntervalSince1970)).jpg" }
}

/**
 Photos en attente, sur disque : un dossier par photo, avec l'original, les réglages et, une fois prêt, le rendu.
 Le dossier n'est supprimé qu'après confirmation de Photos. Exclu de la sauvegarde iCloud.
 La première prise d'une double exposition est rangée pareil, à part : l'enregistrer seule, c'est déplacer son dossier.
 */
final class PhotoStore {
    private let root: URL
    private let firsts: URL
    private let files = FileManager.default

    init() {
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("PhotosEnAttente", isDirectory: true)
        firsts = support.appendingPathComponent("DoubleExposition", isDirectory: true)
    }

    private func folder(_ job: PhotoJob) -> URL { (job.isFirst ? firsts : root).appendingPathComponent(job.id, isDirectory: true) }
    /// HEIC ou JPEG selon l'appareil : le nom date de la 1.2, dont les photos en attente doivent rester lisibles.
    private func original(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("original.jpg") }
    private func rendered(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("rendu.jpg") }
    private func under(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("premiere.jpg") }
    private func infoFile(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("reglages.json") }
    private func savingMark(_ job: PhotoJob) -> URL { folder(job).appendingPathComponent("envoi") }

    private func makeFolder(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        var parent = url.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? parent.setResourceValues(values)
    }

    /**
     Met une photo de côté. Si le disque la refuse, elle reste en mémoire.
     `first` : première prise à superposer. L'original de la seconde est écrit en dernier : avant lui, le dossier ne
     compte pas et la première attend toujours à sa place ; après lui, il contient les deux.
     */
    func add(_ data: Data, info: PhotoJob.Info, isFirst: Bool = false, over first: PhotoJob? = nil) -> PhotoJob {
        let job = PhotoJob(id: UUID().uuidString, info: info)
        job.isFirst = isFirst
        // Première prise introuvable : la seconde devient une photo simple.
        let first = first.flatMap { $0.memory != nil || files.fileExists(atPath: original($0).path) ? $0 : nil }
        job.info.first = first?.id
        do {
            try makeFolder(folder(job))
            try JSONEncoder().encode(job.info).write(to: infoFile(job), options: .atomic)
            if let first { try place(first, in: job) }
            try data.write(to: original(job), options: .atomic)
            if let first { remove(first) }
        } catch {
            try? files.removeItem(at: folder(job))
            job.memory = data
            job.memoryFirst = first.flatMap(originalData)
            job.waitingFirst = first
        }
        return job
    }

    /// Second nom pour le même fichier : instantané et sans place supplémentaire.
    private func place(_ first: PhotoJob, in job: PhotoJob) throws {
        if let data = first.memory { return try data.write(to: under(job), options: .atomic) }
        do {
            try files.linkItem(at: original(first), to: under(job))
        } catch {
            try files.copyItem(at: original(first), to: under(job))
        }
    }

    /// Une première prise devient une photo comme les autres.
    func makeSingle(_ first: PhotoJob) {
        let old = folder(first)
        first.isFirst = false
        guard first.memory == nil else { return }
        do {
            try makeFolder(folder(first))
            try files.removeItem(at: folder(first))   // Le dossier parent existe ; le déplacement veut une place libre.
            try files.moveItem(at: old, to: folder(first))
        } catch {
            first.isFirst = true   // Reste lisible à son ancienne place.
        }
    }

    /// Photos laissées par un lancement précédent, de la plus ancienne à la plus récente.
    func load() -> [PhotoJob] { load(from: root) }

    /// Premières prises laissées par un lancement précédent, sauf celles déjà superposées à l'une de ces photos.
    func loadFirsts(unusedBy jobs: [PhotoJob]) -> [PhotoJob] {
        let used = Set(jobs.compactMap(\.info.first))
        return load(from: firsts).filter { first in
            first.isFirst = true
            first.failure = nil
            guard used.contains(first.id) else { return true }
            remove(first)
            return false
        }
    }

    private func load(from root: URL) -> [PhotoJob] {
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var jobs: [PhotoJob] = []
        for url in folders {
            let job = PhotoJob(id: url.lastPathComponent,
                               info: PhotoJob.Info(date: Date(), settings: LookSettings(), orientation: 1))
            // « .fini » : déjà confirmée par Photos, il ne restait qu'à effacer. Sans original : rien à récupérer.
            job.isFirst = root == firsts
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

    func firstData(_ job: PhotoJob) -> Data? { job.memoryFirst ?? (try? Data(contentsOf: under(job))) }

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
        if let first = job.waitingFirst { remove(first) }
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
    var onSaved: ((_ jpeg: Data, _ thumb: CGImage?, _ info: PhotoJob.Info) -> Void)?
    var onFailed: ((_ jpeg: Data?, _ thumb: CGImage?, _ date: Date) -> Void)?
    /// La file est arrêtée et de nouvelles photos sont bloquées : un seul message pour toutes.
    var onBlocked: (() -> Void)?

    /// La première prise d'une double exposition attend la seconde, ou n'attend plus (`first` est alors nil).
    /// `ghost` : son image pour l'aperçu. `found` : laissée par un lancement précédent.
    var onFirst: ((_ ghost: CIImage?, _ found: Bool) -> Void)?
    private(set) var first: PhotoJob?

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
            var found = self.store.load()
            var firsts = self.store.loadFirsts(unusedBy: found)
            let first = firsts.popLast()
            // Une seule peut attendre : une plus ancienne, laissée par un disque plein, est enregistrée seule.
            for old in firsts { self.store.makeSingle(old) }
            found += firsts
            let ghost = first.flatMap(self.store.originalData).flatMap(Look.ghost)
            DispatchQueue.main.async {
                self.jobs = found + self.jobs
                if let first { self.wait(for: first, ghost, found: true) }
                if !self.blocked.isEmpty { self.reportBlocked() }
                self.pump()
                self.notifyIfSettled()
            }
        }
    }

    /// Reçoit une photo de l'appareil, ou une photo retouchée, depuis n'importe quel fil.
    func add(_ data: Data, settings: LookSettings, orientation: CGImagePropertyOrientation, taken: Date? = nil, edited: Bool? = nil) {
        files.async {
            let info = PhotoJob.Info(date: Date(), settings: settings, orientation: orientation.rawValue, edited: edited, taken: taken)
            let job = self.store.add(data, info: info)
            DispatchQueue.main.async {
                self.jobs.append(job)
                self.pump()
            }
        }
    }

    // MARK: - Double exposition

    /// Reçoit la première prise, depuis n'importe quel fil.
    func addFirst(_ data: Data, settings: LookSettings, orientation: CGImagePropertyOrientation) {
        files.async {
            let info = PhotoJob.Info(date: Date(), settings: settings, orientation: orientation.rawValue)
            let job = self.store.add(data, info: info, isFirst: true)
            let ghost = Look.ghost(data)
            DispatchQueue.main.async { self.wait(for: job, ghost, found: false) }
        }
    }

    private func wait(for job: PhotoJob, _ ghost: CIImage?, found: Bool) {
        // Image arrivée très en retard alors qu'une autre première prise attend, ou illisible : photo simple.
        guard first == nil, ghost != nil else { return makeSingle(job) }
        first = job
        onFirst?(ghost, found)
    }

    /// Reçoit la seconde prise. Si la première n'est plus disponible, c'est une photo simple.
    func addSecond(_ data: Data, over first: PhotoJob, settings: LookSettings, orientation: CGImagePropertyOrientation) {
        files.async {
            let info = PhotoJob.Info(date: Date(), settings: settings, orientation: orientation.rawValue)
            let job = self.store.add(data, info: info, over: first.isTaken ? nil : first)
            first.isTaken = true
            DispatchQueue.main.async {
                self.jobs.append(job)
                self.forgetFirst(first)
                self.pump()
            }
        }
    }

    private func forgetFirst(_ job: PhotoJob) {
        guard first === job else { return }
        first = nil
        onFirst?(nil, false)
    }

    func saveFirstAlone() {
        guard let job = first else { return }
        forgetFirst(job)
        makeSingle(job)
    }

    private func makeSingle(_ job: PhotoJob) {
        files.async {
            guard !job.isTaken else { return }
            job.isTaken = true
            self.store.makeSingle(job)
            DispatchQueue.main.async {
                self.jobs.append(job)
                self.pump()
            }
        }
    }

    func discardFirst() {
        guard let job = first else { return }
        forgetFirst(job)
        files.async {
            guard !job.isTaken else { return }
            job.isTaken = true
            self.store.remove(job)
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
            // Sans rendu, une double exposition montre ses deux prises.
            let photos = jobs.flatMap { job in
                self.store.renderedData(job).map { [$0] } ?? [self.store.originalData(job), self.store.firstData(job)].compactMap { $0 }
            }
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
        let first = job.info.first == nil ? nil : files.sync { store.firstData(job) }
        if job.info.first != nil, first == nil { return .failed }

        let attempts = job.info.attempts
        files.sync { store.setAttempts(attempts + 1, job) }
        let orientation = CGImagePropertyOrientation(rawValue: job.info.orientation) ?? .up
        let result = Renderer.shared.renderPhoto(data, job.info.settings, orientation: orientation, first: first)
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
                PhotoSaver.save(jpeg, name: job.fileName, date: job.info.shownDate) { failure in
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
            onSaved?(jpeg, thumb, job.info)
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

    private static func thumbnail(_ jpeg: Data) -> CGImage? { Look.small(jpeg, side: 400) }
}
