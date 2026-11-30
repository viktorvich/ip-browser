import UIKit

/// One navigation dock with room for a title and route in its compact state.
final class BrowserChromeView: UIView {
    let address = UITextField()
    let statusButton = UIButton(type: .system)
    let reloadButton = UIButton(type: .system)
    let revealButton = UIButton(type: .system)
    let profileButton = UIButton(type: .system)
    let compactProfileButton = UIButton(type: .system)
    let cancelButton = UIButton(type: .system)
    let backButton = UIButton(type: .system)
    let forwardButton = UIButton(type: .system)
    let tabsButton = UIButton(type: .system)
    let menuButton = UIButton(type: .system)
    let banner = UIButton(type: .system)

    let rows = UILayoutGuide()
    private let controlRow = UIView()
    private let compactRow = UIView()
    private let historyButtons = UIStackView()
    private let pageButtons = UIStackView()
    private let panel = BrowserChromeView.material(radius: 24)
    private let capsule = BrowserChromeView.material(radius: 14)
    private lazy var addressToCancel = address.trailingAnchor.constraint(equalTo: cancelButton.leadingAnchor, constant: -8)
    private lazy var fullAddress = address.trailingAnchor.constraint(equalTo: rows.trailingAnchor)
    private lazy var fullControls = controlRow.topAnchor.constraint(equalTo: address.bottomAnchor, constant: 2)
    private lazy var compactControls = compactRow.topAnchor.constraint(equalTo: rows.topAnchor)
    private lazy var addressOnly = address.bottomAnchor.constraint(equalTo: rows.bottomAnchor)
    private lazy var bannerHiddenHeight = banner.heightAnchor.constraint(equalToConstant: 0)
    private lazy var bannerVisibleHeight = banner.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
    private lazy var addressTop = address.topAnchor.constraint(equalTo: banner.bottomAnchor)
    private var modeConstraints: [NSLayoutConstraint] = []
    private lazy var addressHeight = address.heightAnchor.constraint(equalToConstant: 44)
    private lazy var compactRowHeight = compactRow.heightAnchor.constraint(equalToConstant: 44)
    private lazy var glassHeight = capsule.heightAnchor.constraint(equalToConstant: 28)

    init(accent: UIColor) {
        super.init(frame: .zero)
        isOpaque = false
        tintColor = accent
        prepareAddress()

        setIcon("arrow.clockwise", title: L("reload"), on: reloadButton)
        setIcon("chevron.backward", title: L("back"), on: backButton)
        setIcon("chevron.forward", title: L("forward"), on: forwardButton)
        setIcon("square.on.square", title: L("tabs"), on: tabsButton)
        setIcon("ellipsis.circle", title: L("menu"), on: menuButton)
        cancelButton.setTitle(L("cancel"), for: .normal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.accessibilityIdentifier = "cancelAddressEdit"
        revealButton.accessibilityIdentifier = "collapsedBar"
        revealButton.accessibilityLabel = L("chrome.expand")
        for button in [profileButton, compactProfileButton] {
            button.accessibilityIdentifier = "profileSwitcher"
            button.accessibilityLabel = L("profiles.switch")
            button.showsMenuAsPrimaryAction = true
        }

        var warning = UIButton.Configuration.tinted()
        warning.image = UIImage(systemName: "exclamationmark.triangle")
        warning.imagePadding = 8
        warning.titleAlignment = .center
        banner.configuration = warning
        banner.isHidden = true
        banner.accessibilityIdentifier = "tunnelBanner"

        addLayoutGuide(rows)
        for child in [panel, compactRow] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        for child in [banner, address, cancelButton, controlRow] {
            child.translatesAutoresizingMaskIntoConstraints = false
            panel.contentView.addSubview(child)
        }
        for child in [historyButtons, pageButtons, profileButton] {
            child.translatesAutoresizingMaskIntoConstraints = false
            controlRow.addSubview(child)
        }
        capsule.translatesAutoresizingMaskIntoConstraints = false
        compactRow.addSubview(capsule)
        for child in [revealButton, compactProfileButton] {
            child.translatesAutoresizingMaskIntoConstraints = false
            if #available(iOS 26.0, *) {
                capsule.contentView.addSubview(child)
            } else {
                compactRow.addSubview(child)
            }
        }
        [backButton, forwardButton].forEach(historyButtons.addArrangedSubview)
        [tabsButton, menuButton].forEach(pageButtons.addArrangedSubview)
        for button in [backButton, forwardButton, tabsButton, menuButton] {
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        }

        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            panel.topAnchor.constraint(equalTo: topAnchor),
            panel.bottomAnchor.constraint(equalTo: rows.bottomAnchor, constant: 5),
            panel.leadingAnchor.constraint(equalTo: rows.leadingAnchor, constant: -5),
            panel.trailingAnchor.constraint(equalTo: rows.trailingAnchor, constant: 5),

            banner.topAnchor.constraint(equalTo: rows.topAnchor),
            banner.leadingAnchor.constraint(equalTo: rows.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: rows.trailingAnchor),
            bannerHiddenHeight,
            addressTop,
            address.leadingAnchor.constraint(equalTo: rows.leadingAnchor),
            addressHeight,
            cancelButton.heightAnchor.constraint(equalTo: address.heightAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: address.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: rows.trailingAnchor),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),

            controlRow.leadingAnchor.constraint(equalTo: rows.leadingAnchor),
            controlRow.trailingAnchor.constraint(equalTo: rows.trailingAnchor),
            controlRow.bottomAnchor.constraint(equalTo: rows.bottomAnchor),
            controlRow.heightAnchor.constraint(equalToConstant: 44),
            historyButtons.leadingAnchor.constraint(equalTo: controlRow.leadingAnchor),
            historyButtons.topAnchor.constraint(equalTo: controlRow.topAnchor),
            historyButtons.bottomAnchor.constraint(equalTo: controlRow.bottomAnchor),
            pageButtons.trailingAnchor.constraint(equalTo: controlRow.trailingAnchor),
            pageButtons.topAnchor.constraint(equalTo: controlRow.topAnchor),
            pageButtons.bottomAnchor.constraint(equalTo: controlRow.bottomAnchor),
            profileButton.topAnchor.constraint(equalTo: controlRow.topAnchor),
            profileButton.bottomAnchor.constraint(equalTo: controlRow.bottomAnchor),
            profileButton.centerXAnchor.constraint(equalTo: controlRow.centerXAnchor),
            profileButton.leadingAnchor.constraint(greaterThanOrEqualTo: historyButtons.trailingAnchor, constant: 4),
            profileButton.trailingAnchor.constraint(lessThanOrEqualTo: pageButtons.leadingAnchor, constant: -4),
            profileButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),

            compactRow.centerXAnchor.constraint(equalTo: rows.centerXAnchor),
            compactRow.bottomAnchor.constraint(equalTo: rows.bottomAnchor),
            compactRowHeight,
            compactRow.widthAnchor.constraint(lessThanOrEqualToConstant: 190),
            capsule.leadingAnchor.constraint(equalTo: compactRow.leadingAnchor),
            capsule.trailingAnchor.constraint(equalTo: compactRow.trailingAnchor),
            capsule.centerYAnchor.constraint(equalTo: compactRow.centerYAnchor),
            glassHeight,
            revealButton.leadingAnchor.constraint(equalTo: compactRow.leadingAnchor),
            revealButton.topAnchor.constraint(equalTo: compactRow.topAnchor),
            revealButton.bottomAnchor.constraint(equalTo: compactRow.bottomAnchor),
            revealButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            compactProfileButton.leadingAnchor.constraint(equalTo: revealButton.trailingAnchor),
            compactProfileButton.trailingAnchor.constraint(equalTo: compactRow.trailingAnchor),
            compactProfileButton.topAnchor.constraint(equalTo: compactRow.topAnchor),
            compactProfileButton.bottomAnchor.constraint(equalTo: compactRow.bottomAnchor),
            compactProfileButton.widthAnchor.constraint(equalToConstant: 44),
        ])
        updateTypeSizes()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: BrowserChromeView, _) in
            view.updateTypeSizes()
        }
        apply(mode: .expanded)
    }

    private func updateTypeSizes() {
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let footnote = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection)
        addressHeight.constant = max(44, ceil(body.lineHeight) + 12)
        glassHeight.constant = max(28, ceil(footnote.lineHeight) + 8)
        compactRowHeight.constant = max(44, glassHeight.constant + 12)
        revealButton.setNeedsUpdateConfiguration()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The compact controls have 44 pt targets around their 28 pt glass.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === compactRow {
            for button in [revealButton, compactProfileButton] {
                if let target = button.hitTest(convert(point, to: button), with: event) { return target }
            }
        }
        return hit === self ? nil : hit
    }

    func apply(mode: ChromeLayoutState.Mode) {
        let editing = mode == .editingAddress
        let compact = mode == .compact
        panel.isHidden = compact
        address.isHidden = compact
        compactRow.isHidden = !compact
        controlRow.isHidden = editing || compact
        cancelButton.isHidden = !editing
        address.rightViewMode = editing ? .never : .unlessEditing

        let constraints: [NSLayoutConstraint]
        switch mode {
        case .expanded: constraints = [fullControls, fullAddress]
        case .compact: constraints = [compactControls, fullAddress]
        case .editingAddress: constraints = [addressOnly, addressToCancel]
        }
        if constraints != modeConstraints {
            NSLayoutConstraint.deactivate(modeConstraints)
            NSLayoutConstraint.activate(constraints)
            modeConstraints = constraints
        }
    }

    func setWarning(_ text: String?, color: UIColor) {
        var config = banner.configuration
        config?.title = text
        config?.baseForegroundColor = color
        banner.configuration = config
        let visible = text != nil
        banner.isHidden = !visible
        if visible != bannerVisibleHeight.isActive {
            NSLayoutConstraint.deactivate([visible ? bannerHiddenHeight : bannerVisibleHeight])
            NSLayoutConstraint.activate([visible ? bannerVisibleHeight : bannerHiddenHeight])
            addressTop.constant = visible ? 2 : 0
        }
    }

    func setPage(_ host: String, symbol: String, color: UIColor) {
        let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        var config = UIButton.Configuration.plain()
        config.contentInsets = .init(top: 0, leading: 11, bottom: 0, trailing: 0)
        config.baseForegroundColor = .label
        config.image = image?.withTintColor(color, renderingMode: .alwaysOriginal)
        config.imagePadding = 5
        config.title = host
        config.titleLineBreakMode = .byTruncatingMiddle
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .footnote)
            return attributes
        }
        revealButton.configuration = config
        revealButton.accessibilityValue = host
        statusButton.setImage(UIImage(systemName: symbol), for: .normal)
        statusButton.tintColor = color
    }

    func setProfile(_ profile: ServerProfile?) {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .init(top: 0, leading: 6, bottom: 0, trailing: 6)
        config.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
        config.imagePlacement = .trailing
        config.imagePadding = 5
        config.title = profile.map { [$0.flag, $0.title].compactMap { $0 }.joined(separator: " ") } ?? L("profiles.add")
        config.titleLineBreakMode = .byTruncatingTail
        profileButton.configuration = config
        profileButton.accessibilityValue = profile?.title

        var compact = UIButton.Configuration.plain()
        compact.contentInsets = .zero
        compact.baseForegroundColor = .label
        compact.title = profile?.flag
        if compact.title == nil {
            compact.image = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
        }
        compactProfileButton.configuration = compact
        compactProfileButton.accessibilityValue = profile?.title
    }

    private static func material(radius: Double) -> UIVisualEffectView {
        if #available(iOS 26.0, *) {
            let material = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            material.cornerConfiguration = .capsule(maximumRadius: radius)
            return material
        }
        let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        material.layer.cornerRadius = radius
        material.layer.cornerCurve = .continuous
        material.clipsToBounds = true
        return material
    }

    private func prepareAddress() {
        address.font = .preferredFont(forTextStyle: .body)
        address.adjustsFontForContentSizeCategory = true
        address.placeholder = L("address.placeholder")
        address.keyboardType = .webSearch
        address.returnKeyType = .go
        address.autocapitalizationType = .none
        address.autocorrectionType = .no
        address.clearButtonMode = .whileEditing
        address.backgroundColor = .tertiarySystemFill
        address.layer.cornerRadius = 15
        address.accessibilityIdentifier = "addressField"
        statusButton.accessibilityIdentifier = "exitChip"
        statusButton.accessibilityLabel = L("connection.title")
        address.leftView = adornment(statusButton)
        address.leftViewMode = .always
        address.rightView = adornment(reloadButton)
        address.rightViewMode = .unlessEditing
    }

    private func adornment(_ button: UIButton) -> UIView {
        let box = UIView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        button.frame = box.bounds
        button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(button)
        return box
    }

    private func setIcon(_ symbol: String, title: String, on button: UIButton) {
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.accessibilityLabel = title
    }
}
