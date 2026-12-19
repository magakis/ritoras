import UIKit

final class KeyboardSettingsPanel: UIView {
    var onDismiss: (() -> Void)?
    var onLanguageChange: ((KeyboardLanguage) -> Void)?
    var onVADSourceSelected: ((VADSource) -> Void)?
    var onTrimTrailingSilenceOnStopChange: ((Bool) -> Void)?
    var onVADSilenceFilteringChange: ((Bool) -> Void)?
    var onTraceExport: (() -> Void)?

    private let backdrop = UIView()
    private let card = UIView()
    private let scrollView = UIScrollView()
    private let traceExportButton = UIButton(type: .system)
    private let traceExportStatusLabel = UILabel()
    private let languageControl = UISegmentedControl(items: [
        KeyboardLanguage.english.shortLabel,
        KeyboardLanguage.greek.shortLabel,
    ])
    private let vadSourceControl = UISegmentedControl(items: VADSource.allCases.map {
        switch $0 {
        case .dsp: return "DSP"
        case .silero: return "Silero"
        case .adaptive: return "Adaptive"
        case .test: return "Test"
        }
    })
    private let trimTrailingSilenceOnStopSwitch = UISwitch()
    private let vadSilenceFilteringSwitch = UISwitch()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        isHidden = true

        backdrop.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(backdropTapped)))
        addSubview(backdrop)

        card.backgroundColor = EmojiPanelView.panelBackground
        card.layer.cornerRadius = 14
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        let titleLabel = UILabel()
        titleLabel.text = "Keyboard Settings"
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .label

        let closeButton = UIButton(type: .system)
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.tintColor = EmojiPanelView.modeKeyTextColor
        closeButton.accessibilityLabel = "Close keyboard settings"
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.widthAnchor.constraint(equalToConstant: 32).isActive = true

        let header = UIStackView(arrangedSubviews: [titleLabel, closeButton])
        header.axis = .horizontal
        header.alignment = .center
        header.distribution = .fill

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = true

        let contentStack = UIStackView()
        contentStack.axis = .vertical
        contentStack.alignment = .fill
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        let languageLabel = UILabel()
        languageLabel.text = "Keyboard language"
        languageLabel.font = .systemFont(ofSize: 13, weight: .medium)
        languageLabel.textColor = .secondaryLabel

        languageControl.selectedSegmentTintColor = EmojiPanelView.categoryHighlightColor
        languageControl.accessibilityLabel = "Keyboard language"
        languageControl.addTarget(self, action: #selector(languageChanged), for: .valueChanged)
        contentStack.addArrangedSubview(languageLabel)
        contentStack.addArrangedSubview(languageControl)

        let vadSourceLabel = UILabel()
        vadSourceLabel.text = "VAD source"
        vadSourceLabel.font = .systemFont(ofSize: 13, weight: .medium)
        vadSourceLabel.textColor = .secondaryLabel

        vadSourceControl.selectedSegmentTintColor = EmojiPanelView.categoryHighlightColor
        vadSourceControl.accessibilityLabel = "VAD source"
        vadSourceControl.addTarget(self, action: #selector(vadSourceChanged), for: .valueChanged)
        contentStack.addArrangedSubview(vadSourceLabel)
        contentStack.addArrangedSubview(vadSourceControl)

        let trimTrailingSilenceLabel = UILabel()
        trimTrailingSilenceLabel.text = "Trim trailing silence on stop"
        trimTrailingSilenceLabel.font = .systemFont(ofSize: 13, weight: .medium)
        trimTrailingSilenceLabel.textColor = .secondaryLabel
        trimTrailingSilenceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        trimTrailingSilenceOnStopSwitch.accessibilityLabel = "Trim trailing silence on stop"
        trimTrailingSilenceOnStopSwitch.addTarget(
            self,
            action: #selector(trimTrailingSilenceOnStopChanged),
            for: .valueChanged
        )
        let trimTrailingSilenceRow = UIStackView(
            arrangedSubviews: [trimTrailingSilenceLabel, trimTrailingSilenceOnStopSwitch]
        )
        trimTrailingSilenceRow.axis = .horizontal
        trimTrailingSilenceRow.alignment = .center
        trimTrailingSilenceRow.distribution = .fill
        trimTrailingSilenceRow.spacing = 8
        contentStack.addArrangedSubview(trimTrailingSilenceRow)

        let vadSilenceFilteringLabel = UILabel()
        vadSilenceFilteringLabel.text = "VAD silence filtering"
        vadSilenceFilteringLabel.font = .systemFont(ofSize: 13, weight: .medium)
        vadSilenceFilteringLabel.textColor = .secondaryLabel
        vadSilenceFilteringLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        vadSilenceFilteringSwitch.accessibilityLabel = "VAD silence filtering"
        vadSilenceFilteringSwitch.addTarget(
            self,
            action: #selector(vadSilenceFilteringChanged),
            for: .valueChanged
        )
        let vadSilenceFilteringRow = UIStackView(
            arrangedSubviews: [vadSilenceFilteringLabel, vadSilenceFilteringSwitch]
        )
        vadSilenceFilteringRow.axis = .horizontal
        vadSilenceFilteringRow.alignment = .center
        vadSilenceFilteringRow.distribution = .fill
        vadSilenceFilteringRow.spacing = 8
        contentStack.addArrangedSubview(vadSilenceFilteringRow)

        traceExportButton.setTitle("Export trace", for: .normal)
        traceExportButton.contentHorizontalAlignment = .leading
        traceExportButton.accessibilityLabel = "Export trace"
        traceExportButton.accessibilityHint = "Copies the last five minutes of keyboard trace records to the clipboard."
        traceExportButton.addTarget(self, action: #selector(traceExportTapped), for: .touchUpInside)
        contentStack.addArrangedSubview(traceExportButton)

        traceExportStatusLabel.font = .systemFont(ofSize: 12)
        traceExportStatusLabel.textColor = .secondaryLabel
        traceExportStatusLabel.numberOfLines = 0
        traceExportStatusLabel.isHidden = true
        contentStack.addArrangedSubview(traceExportStatusLabel)

        let panelStack = UIStackView(arrangedSubviews: [header, scrollView])
        panelStack.axis = .vertical
        panelStack.alignment = .fill
        panelStack.spacing = 8
        panelStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(panelStack)

        let preferredWidth = card.widthAnchor.constraint(equalTo: widthAnchor, constant: -24)
        preferredWidth.priority = .defaultHigh
        let preferredHeight = card.heightAnchor.constraint(equalTo: heightAnchor, constant: -16)
        preferredHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),

            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
            card.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            card.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            card.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            preferredWidth,
            preferredHeight,

            panelStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            panelStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            panelStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            panelStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),

            closeButton.heightAnchor.constraint(equalToConstant: 32),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])
    }

    func show(
        activeLanguage: KeyboardLanguage,
        activeVADSource: VADSource,
        trimTrailingSilenceOnStopEnabled: Bool,
        vadSilenceFilteringEnabled: Bool
    ) {
        update(activeLanguage: activeLanguage)
        update(activeVADSource: activeVADSource)
        update(trimTrailingSilenceOnStopEnabled: trimTrailingSilenceOnStopEnabled)
        update(vadSilenceFilteringEnabled: vadSilenceFilteringEnabled)
        guard isHidden else { return }
        isHidden = false
        alpha = 0
        UIView.animate(withDuration: 0.12, delay: 0, options: .beginFromCurrentState) {
            self.alpha = 1
        }
    }

    func setTraceExportInProgress(_ isExporting: Bool) {
        traceExportButton.isEnabled = !isExporting
        traceExportButton.setTitle(isExporting ? "Exporting…" : "Export trace", for: .normal)
        traceExportButton.accessibilityValue = isExporting ? "Export in progress" : nil

        guard isExporting else { return }
        showTraceExportFeedback("Reading recent trace records…", announce: false)
        UIAccessibility.post(
            notification: .announcement,
            argument: "Reading recent trace records"
        )
    }

    func showTraceExportFeedback(_ message: String) {
        showTraceExportFeedback(message, announce: true)
    }

    private func showTraceExportFeedback(_ message: String, announce: Bool) {
        traceExportStatusLabel.text = message
        traceExportStatusLabel.isHidden = false
        if announce {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    func update(activeLanguage: KeyboardLanguage) {
        switch activeLanguage {
        case .english: languageControl.selectedSegmentIndex = 0
        case .greek: languageControl.selectedSegmentIndex = 1
        }
    }

    func update(activeVADSource: VADSource) {
        vadSourceControl.selectedSegmentIndex = VADSource.allCases.firstIndex(of: activeVADSource) ?? 0
    }

    func update(trimTrailingSilenceOnStopEnabled: Bool) {
        trimTrailingSilenceOnStopSwitch.isOn = trimTrailingSilenceOnStopEnabled
    }

    func update(vadSilenceFilteringEnabled: Bool) {
        vadSilenceFilteringSwitch.isOn = vadSilenceFilteringEnabled
    }

    func dismiss() {
        UIView.animate(withDuration: 0.1, animations: {
            self.alpha = 0
        }, completion: { _ in
            self.isHidden = true
            self.alpha = 1
        })
    }

    @objc private func languageChanged() {
        switch languageControl.selectedSegmentIndex {
        case 0: onLanguageChange?(.english)
        case 1: onLanguageChange?(.greek)
        default: break
        }
    }

    @objc private func vadSourceChanged() {
        let sources = VADSource.allCases
        let selectedIndex = vadSourceControl.selectedSegmentIndex
        guard sources.indices.contains(selectedIndex) else { return }
        onVADSourceSelected?(sources[selectedIndex])
    }

    @objc private func trimTrailingSilenceOnStopChanged() {
        onTrimTrailingSilenceOnStopChange?(trimTrailingSilenceOnStopSwitch.isOn)
    }

    @objc private func vadSilenceFilteringChanged() {
        onVADSilenceFilteringChange?(vadSilenceFilteringSwitch.isOn)
    }

    @objc private func traceExportTapped() {
        onTraceExport?()
    }

    @objc private func closeTapped() {
        onDismiss?()
    }

    @objc private func backdropTapped() {
        onDismiss?()
    }
}
