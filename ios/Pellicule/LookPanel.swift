import CoreImage
import UIKit

/// Choix faits dans les onglets Filtres, Flou, Effets et Format.
struct LookChoices {
    var filter = 0
    /// Intensité de chaque filtre, si elle a été changée.
    var filterLevels: [String: CGFloat] = [:]
    var effectsOn: Set<Effect> = []
    var effectLevels: [Effect: CGFloat] = [:]
    var frameStyle = FrameStyle.none
    var blurMode = BlurMode.off
    var blurIntensity = Look.defaultBlurIntensity
    var format = 0

    func level(_ effect: Effect) -> CGFloat { effectLevels[effect] ?? effect.defaultLevel }
    var filterLevel: CGFloat { filterLevels[FILTERS[filter].name] ?? 1 }

    var vignette: CGFloat {
        max(FILTERS[filter].vignette * filterLevel, effectsOn.contains(.vignette) ? level(.vignette) : 0)
    }

    /// Sans la date, le tirage, le sens, le point net et les proportions, qui dépendent de l'image.
    func settings() -> LookSettings {
        func strength(_ effect: Effect) -> CGFloat { effectsOn.contains(effect) ? level(effect) : 0 }
        var s = LookSettings()
        s.matrix = FILTERS[filter].matrix.partial(filterLevel)
        s.vignette = vignette
        s.grain = effectsOn.contains(.grain)
        s.grainAmount = level(.grain) / Effect.grain.defaultLevel
        s.leak = strength(.leak)
        s.dust = strength(.dust)
        s.frame = frameStyle
        s.blur = blurMode
        s.blurIntensity = blurIntensity
        return s
    }
}

/// Dimensions des commandes, resserrées sur les petits écrans (iPhone SE).
struct Metrics {
    var page: CGFloat, pageGap: CGFloat, rowGap: CGFloat, shutter: CGFloat, button: CGFloat, bottom: CGFloat

    static let regular = Metrics(page: 92, pageGap: 8, rowGap: 16, shutter: 76, button: 56, bottom: 20)
    static let compact = Metrics(page: 88, pageGap: 4, rowGap: 10, shutter: 62, button: 52, bottom: 12)

    static func fitting(_ view: UIView) -> Metrics {
        view.bounds.height - view.safeAreaInsets.top - view.safeAreaInsets.bottom < 700 ? compact : regular
    }
}

/**
 Les quatre onglets sous l'image, avec leurs commandes : les mêmes pour l'appareil photo et pour la retouche.
 Chaque écran a son panneau, donc ses propres choix.
 */
final class LookPanel: UIView {
    private(set) var choices: LookChoices

    /// Un choix a changé. `animated` : la vignette peut suivre en douceur.
    var onChange: ((_ animated: Bool) -> Void)?
    var onFormat: (() -> Void)?
    /// Choix à mémoriser : après un geste, pas pendant.
    var onCommit: (() -> Void)?
    var onAnnounce: ((_ title: String, _ subtitle: String, _ hold: TimeInterval) -> Void)?
    var onEffectsOff: (() -> Void)?

    /// Huitième bouton de l'onglet Effets, propre à chaque écran.
    private let extra: CardButton
    /// Nom de l'option du huitième bouton quand elle est allumée, et si « Éteindre » la coupe aussi.
    var extraState: (name: String, canTurnOff: Bool)? {
        didSet { updateEffectsUi() }
    }

    private let formats: [PhotoFormat]
    private enum Adjusting: Equatable { case filter, effect(Effect) }
    private var adjusting: Adjusting?
    private var didInitialScroll = false
    private static let thumbQueue = DispatchQueue(label: "pellicule.thumbs", qos: .utility)

    private let effectButtons = Effect.allCases.map { CardButton(label: $0.name, symbol: $0.symbol, title: $0.title, compact: true) }
    private let effectsOffButton = CardButton(label: "Éteindre tous les effets", symbol: "power", title: "Éteindre", compact: true)
    private let adjustView = AdjustView()
    private let blurButtons = ["Sans", "Rond", "Bande"].map { CardButton(label: $0 == "Sans" ? "Sans flou" : "Flou \($0.lowercased())", title: $0) }
    private let formatButtons: [CardButton]
    private let pageBox = UIView()
    private let tabs = ["Filtres", "Flou", "Effets", "Format"].map { TabButton(title: $0) }
    private var pages: [UIView] = []
    private let blurRow = LevelSlider(label: "Intensité du flou")
    private let filterScroll = UIScrollView()
    private let filterStrip = UIStackView()
    private var chips: [FilterChip] = []
    private let pageHeight: NSLayoutConstraint
    private let pageGap: NSLayoutConstraint

    /// `shapes` : proportions dessinées sur les boutons de format (largeur / hauteur).
    init(_ choices: LookChoices, formats: [PhotoFormat], shapes: [CGFloat], extra: CardButton) {
        self.choices = choices
        self.formats = formats
        self.extra = extra
        formatButtons = zip(formats, shapes).map { CardButton(label: "Format \($0.title)", title: $0.label, ratio: $1) }
        let tabRow = UIStackView(arrangedSubviews: tabs)
        pageHeight = pageBox.heightAnchor.constraint(equalToConstant: Metrics.regular.page)
        pageGap = tabRow.topAnchor.constraint(equalTo: pageBox.bottomAnchor, constant: Metrics.regular.pageGap)
        super.init(frame: .zero)

        buildFilterScroll()
        pages = [filterScroll, buildBlurPage(), buildEffectsPage(), cardRow(formatButtons)]
        for (i, page) in (pages + [adjustView]).enumerated() {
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
        tabRow.distribution = .fillEqually
        for v in [pageBox, tabRow] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            pageHeight, pageGap,
            pageBox.topAnchor.constraint(equalTo: topAnchor),
            pageBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            pageBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            tabRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            tabRow.heightAnchor.constraint(equalToConstant: 44),
            tabRow.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        buildFilterStrip()
        setupActions()
        selectTab(0)
        blurRow.slider.value = Float(choices.blurIntensity)
        showFilter()
        updateEffectsUi()
        updateBlurUi()
        updateFormatUi()
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(_ m: Metrics) {
        pageHeight.constant = m.page
        pageGap.constant = m.pageGap
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !didInitialScroll, bounds.width > 0 {
            didInitialScroll = true
            pageBox.layoutIfNeeded()
            filterScroll.layoutIfNeeded()
            scrollToChip(animated: false)
        }
    }

    // MARK: - Construction

    /// Rangée de boutons de même largeur, sur toute la hauteur disponible.
    private func cardRow(_ buttons: [CardButton]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.distribution = .fillEqually
        row.spacing = buttons.count > 5 ? 6 : 8
        return row
    }

    private func buildBlurPage() -> UIView {
        for b in blurButtons { b.heightAnchor.constraint(equalToConstant: 44).isActive = true }
        let page = UIStackView(arrangedSubviews: [cardRow(blurButtons), blurRow])
        page.axis = .vertical
        page.distribution = .equalSpacing
        return page
    }

    /// Les six effets, le bouton propre à l'écran et de quoi tout éteindre : deux rangées de quatre.
    private func buildEffectsPage() -> UIView {
        let all = effectButtons + [extra, effectsOffButton]
        let grid = UIStackView(arrangedSubviews: [cardRow(Array(all.prefix(4))), cardRow(Array(all.suffix(4)))])
        grid.axis = .vertical
        grid.distribution = .fillEqually
        grid.spacing = 4
        for (effect, b) in zip(Effect.allCases, effectButtons) { b.isAdjustable = effect.hasLevel }
        return grid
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
            chip.isAdjustable = i > 0   // Rien à doser sur « Naturel ».
            chip.addTarget(self, action: #selector(chipTapped(_:)), for: .touchUpInside)
            chips.append(chip)
            filterStrip.addArrangedSubview(chip)
        }

        // Vignettes de départ sur une petite scène dessinée, remplacées ensuite par l'image de l'écran.
        LookPanel.thumbQueue.async { [weak self] in
            guard let scene = Look.sampleScene() else { return }
            let thumbs = Renderer.shared.filterThumbs(from: CIImage(cgImage: scene))
            DispatchQueue.main.async { self?.setThumbs(thumbs, onlyIfEmpty: true) }
        }
    }

    /// Refait les vignettes de filtres à partir de l'image affichée. Depuis n'importe quel fil.
    func showThumbs(of image: CIImage) {
        let chip = Look.crop(image, aspect: 0.75)
        let t = 120 / chip.extent.width
        let small = chip.transformed(by: CGAffineTransform(scaleX: t, y: t))
        LookPanel.thumbQueue.async { [weak self] in
            let thumbs = Renderer.shared.filterThumbs(from: small)
            DispatchQueue.main.async { self?.setThumbs(thumbs) }
        }
    }

    private func setThumbs(_ thumbs: [CGImage?], onlyIfEmpty: Bool = false) {
        for (chip, thumb) in zip(chips, thumbs) {
            guard let thumb, !(onlyIfEmpty && chip.thumb.image != nil) else { continue }
            chip.thumb.image = UIImage(cgImage: thumb)
        }
    }

    private func setupActions() {
        for (effect, b) in zip(Effect.allCases, effectButtons) {
            b.tag = effect.rawValue
            b.addTarget(self, action: #selector(onEffect(_:)), for: .touchUpInside)
        }
        effectsOffButton.addTarget(self, action: #selector(turnEffectsOff), for: .touchUpInside)
        adjustView.back.addTarget(self, action: #selector(closeAdjust), for: .touchUpInside)
        adjustView.off.addTarget(self, action: #selector(turnAdjustedOff), for: .touchUpInside)
        adjustView.onChange = { [weak self] level in self?.adjusted(level) }
        adjustView.onEnd = { [weak self] in self?.onCommit?() }
        for (i, b) in blurButtons.enumerated() {
            b.tag = i
            b.addTarget(self, action: #selector(onBlur(_:)), for: .touchUpInside)
        }
        for (i, b) in formatButtons.enumerated() {
            b.tag = i
            b.addTarget(self, action: #selector(onFormatButton(_:)), for: .touchUpInside)
        }
        for (i, tab) in tabs.enumerated() {
            tab.tag = i
            tab.addTarget(self, action: #selector(onTab(_:)), for: .touchUpInside)
        }
        blurRow.slider.addTarget(self, action: #selector(onBlurSlider), for: .valueChanged)
        blurRow.slider.addTarget(self, action: #selector(blurSliderEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    // MARK: - Onglets

    @objc private func onTab(_ tab: TabButton) { selectTab(tab.tag) }

    private func selectTab(_ index: Int) {
        adjusting = nil
        adjustView.isHidden = true
        for (i, tab) in tabs.enumerated() {
            tab.isOpen = i == index
            pages[i].isHidden = i != index
        }
    }

    // MARK: - Filtres

    /// Filtre suivant (1) ou précédent (-1).
    func moveFilter(_ step: Int) { selectFilter(choices.filter + step) }

    private func selectFilter(_ index: Int) {
        let n = FILTERS.count
        choices.filter = ((index % n) + n) % n
        showFilter()
        if didInitialScroll { scrollToChip(animated: true) }
        updateAdjustUi()
        onChange?(true)
        // Une intensité réduite se rappelle : sinon le filtre paraîtrait en panne.
        let level = choices.filterLevel
        let reduced = choices.filter > 0 && level < 1 ? "  ·  \(Int((level * 100).rounded())) %" : ""
        onAnnounce?(FILTERS[choices.filter].name, String(format: "%02d / %02d", choices.filter + 1, n) + reduced, 0.7)
        onCommit?()
    }

    private func showFilter() {
        for (i, chip) in chips.enumerated() { chip.isChosen = i == choices.filter }
        tabs[0].show(active: false, value: FILTERS[choices.filter].name)
    }

    private func scrollToChip(animated: Bool) {
        let chip = chips[choices.filter]
        let frame = chip.convert(chip.bounds, to: filterScroll)
        let maxX = max(0, filterScroll.contentSize.width - filterScroll.bounds.width)
        let x = min(max(0, frame.midX - filterScroll.bounds.width / 2), maxX)
        filterScroll.setContentOffset(CGPoint(x: x, y: 0), animated: animated)
    }

    @objc private func chipTapped(_ chip: FilterChip) {
        if chip.tag == choices.filter, chip.tag > 0 { return openAdjust(.filter) }
        selectFilter(chip.tag)
    }

    @objc private func pickRandomFilter() {
        guard FILTERS.count > 1 else { return }
        var next = choices.filter
        while next == choices.filter { next = Int.random(in: 0..<FILTERS.count) }
        selectFilter(next)
    }

    // MARK: - Effets

    /// Un toucher allume ; un autre ouvre le curseur. La date s'éteint au second, le cadre passe au suivant.
    @objc private func onEffect(_ button: CardButton) {
        guard let effect = Effect(rawValue: button.tag) else { return }
        switch effect {
        case .frame:
            choices.frameStyle = FrameStyle(rawValue: choices.frameStyle.rawValue + 1) ?? .none
            if choices.frameStyle == .none { choices.effectsOn.remove(.frame) } else { choices.effectsOn.insert(.frame) }
            onAnnounce?(choices.frameStyle == .none ? "Sans cadre" : choices.frameStyle.title, "Cadre", 0.7)
        case .date where choices.effectsOn.contains(.date):
            choices.effectsOn.remove(.date)
        case _ where choices.effectsOn.contains(effect):
            return openAdjust(.effect(effect))
        default:
            choices.effectsOn.insert(effect)
            if effect == .date {
                onAnnounce?(effect.name, dateNote ?? "Imprimée sur la photo", dateNote == nil ? 0.7 : 2.2)
            } else {
                onAnnounce?(effect.name, "Touche encore le bouton pour régler", 1.6)
            }
        }
        effectsChanged()
    }

    /// Ce que l'étiquette dit de la date, si ce n'est pas simplement celle de la photo.
    var dateNote: String?

    /// Les intensités sont gardées pour la prochaine fois.
    @objc private func turnEffectsOff() {
        choices.effectsOn = []
        choices.frameStyle = .none
        onEffectsOff?()
        onAnnounce?("Effets éteints", "Filtre, flou et format gardés", 0.7)
        effectsChanged()
    }

    private func effectsChanged() {
        updateEffectsUi()
        onChange?(true)
        onCommit?()
    }

    private func updateEffectsUi() {
        for (effect, b) in zip(Effect.allCases, effectButtons) {
            let on = choices.effectsOn.contains(effect)
            if effect == .frame { b.show(symbol: effect.symbol, title: on ? choices.frameStyle.title : effect.title) }
            b.isOn = on
            b.accessibilityValue = effect == .frame ? choices.frameStyle.title : on ? "Allumé" : "Éteint"
            b.accessibilityHint = on && effect.hasLevel ? "Règle l’intensité ou éteint." : nil
        }
        effectsOffButton.isEnabled = !choices.effectsOn.isEmpty || extraState?.canTurnOff == true
        let names = Effect.allCases.filter(choices.effectsOn.contains).map(\.name) + [extraState?.name].compactMap { $0 }
        tabs[2].show(active: !names.isEmpty, value: names.isEmpty ? "Aucun" : names.joined(separator: ", "))
    }

    // MARK: - Intensités

    private func openAdjust(_ target: Adjusting) {
        adjusting = target
        updateAdjustUi()
        pages.forEach { $0.isHidden = true }
        adjustView.isHidden = false
        UIAccessibility.post(notification: .layoutChanged, argument: adjustView)
    }

    private func updateAdjustUi() {
        switch adjusting {
        case .filter:
            adjustView.show(title: FILTERS[choices.filter].name, level: choices.filter == 0 ? nil : choices.filterLevel, normal: 1, canTurnOff: false)
        case .effect(let e):
            adjustView.show(title: e.title, level: choices.level(e), normal: e.defaultLevel, canTurnOff: true)
        case nil: break
        }
    }

    @objc private func closeAdjust() {
        // VoiceOver reprend sur le bouton qui a ouvert le curseur.
        var origin: UIView = chips[choices.filter]
        if case .effect(let effect) = adjusting { origin = effectButtons[effect.rawValue] }
        selectTab(adjusting == .filter ? 0 : 2)
        UIAccessibility.post(notification: .layoutChanged, argument: origin)
    }

    @objc private func turnAdjustedOff() {
        if case .effect(let effect) = adjusting { choices.effectsOn.remove(effect) }
        closeAdjust()
        effectsChanged()
    }

    private func adjusted(_ value: CGFloat) {
        switch adjusting {
        case .filter: choices.filterLevels[FILTERS[choices.filter].name] = value < 1 ? value : nil
        case .effect(let effect): choices.effectLevels[effect] = value
        case nil: return
        }
        onChange?(false)
    }

    // MARK: - Flou et format

    @objc private func onBlur(_ button: CardButton) {
        choices.blurMode = BlurMode(rawValue: button.tag) ?? .off
        updateBlurUi()
        onChange?(false)
        if choices.blurMode != .off { onAnnounce?(choices.blurMode == .radial ? "Flou rond" : "Flou bande", "Touche l’image : zone nette", 2.2) }
        onCommit?()
    }

    private func updateBlurUi() {
        let mode = choices.blurMode
        for (i, b) in blurButtons.enumerated() { b.isOn = i == mode.rawValue }
        blurRow.isActive = mode != .off
        tabs[1].show(active: mode != .off, value: blurButtons[mode.rawValue].accessibilityLabel)
    }

    @objc private func onBlurSlider() {
        choices.blurIntensity = CGFloat(blurRow.slider.value)
        onChange?(false)
    }

    @objc private func blurSliderEnded() { onCommit?() }

    @objc private func onFormatButton(_ button: CardButton) {
        choices.format = button.tag
        updateFormatUi()
        onFormat?()
        onAnnounce?(formats[choices.format].title, "Format", 0.7)
        onCommit?()
    }

    private func updateFormatUi() {
        for (i, b) in formatButtons.enumerated() { b.isOn = i == choices.format }
        tabs[3].show(active: choices.format != 0, value: formats[choices.format].title)
    }
}
