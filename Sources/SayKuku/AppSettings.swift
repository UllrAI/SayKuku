import Foundation
import Observation

/// Preferences saved in UserDefaults, and the Qwen API Key saved in the Keychain.
/// Side effects on other objects go through the change handlers, which `AppState` sets.
@MainActor
@Observable
final class AppSettings {
    /// Saved as this app's `AppleLanguages`, which macOS applies at the next launch.
    var appLanguage: AppLanguage = .saved { didSet { appLanguage.save() } }
    var inputMode: InputMode = .hold { didSet { persistSetting(inputMode.rawValue, forKey: Keys.inputMode) } }
    var overlayPlacement: OverlayPlacement = .bottom {
        didSet { persistSetting(overlayPlacement.rawValue, forKey: Keys.overlayPlacement) }
    }
    /// Core Audio UIDs survive reconnects; nil follows the system default input.
    var inputDeviceUID: String? {
        didSet {
            persistSetting(inputDeviceUID, forKey: Keys.inputDeviceUID)
            inputDeviceChangeHandler?()
        }
    }
    var autoStop = false { didSet { persistSetting(autoStop, forKey: Keys.autoStop) } }
    var recognitionLanguage: RecognitionLanguage = .automatic {
        didSet { persistSetting(recognitionLanguage.rawValue, forKey: Keys.recognitionLanguage) }
    }
    var dictationNumberFormat: DictationNumberFormat = .preferDigits {
        didSet { persistSetting(dictationNumberFormat.rawValue, forKey: Keys.dictationNumberFormat) }
    }
    var dictationCleanup: DictationCleanup = .light {
        didSet { persistSetting(dictationCleanup.rawValue, forKey: Keys.dictationCleanup) }
    }
    var structureDictation = true {
        didSet { persistSetting(structureDictation, forKey: Keys.structureDictation) }
    }
    var keepEndingPunctuation = true {
        didSet { persistSetting(keepEndingPunctuation, forKey: Keys.keepEndingPunctuation) }
    }
    var matchAppTone = true { didSet { persistSetting(matchAppTone, forKey: Keys.matchAppTone) } }
    /// Sends the text around the cursor with dictation, so names and homophones match the document.
    var cursorContextAllowed = true { didSet { savePermission(cursorContextAllowed, was: oldValue, key: Keys.cursorContext, scope: .cursor) } }
    /// Sends light-cleanup dictation to a Qwen text model once more; see `DictationRefinement`.
    var refineDictation = false { didSet { persistSetting(refineDictation, forKey: Keys.refineDictation) } }
    private(set) var dictationAppFormats: [DictationAppFormat] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(dictationAppFormats) {
                persistSetting(data, forKey: Keys.dictationAppFormats)
            }
        }
    }
    var selectedDomains: Set<DomainPreset> = [] {
        didSet { persistSetting(selectedDomains.map(\.rawValue).sorted(), forKey: Keys.selectedDomains) }
    }
    var didCompleteOnboarding = false {
        didSet { persistSetting(didCompleteOnboarding, forKey: Keys.didCompleteOnboarding) }
    }
    var continuousConversation = true { didSet { savePermission(continuousConversation, was: oldValue, key: Keys.continuousConversation, scope: .agent) } }
    var automaticAgentWriteBack = true {
        didSet { persistSetting(automaticAgentWriteBack, forKey: Keys.automaticAgentWriteBack) }
    }
    /// Nil until the user picks an engine, so the default keeps following the region.
    private var storedSearchEngine: SearchEngine? = nil {
        didSet { persistSetting(storedSearchEngine?.rawValue, forKey: Keys.searchEngine) }
    }
    var searchEngine: SearchEngine {
        get { storedSearchEngine ?? SearchEngine.defaultEngine(for: qwenRegion) }
        set { storedSearchEngine = newValue }
    }
    var learnFromCorrections = true { didSet { persistSetting(learnFromCorrections, forKey: Keys.learnCorrections) } }
    var soundCuesEnabled = true { didSet { persistSetting(soundCuesEnabled, forKey: Keys.soundCues) } }
    var selectedTextAllowed = true { didSet { savePermission(selectedTextAllowed, was: oldValue, key: Keys.selectedText, scope: .agent) } }
    var currentAppAllowed = true { didSet { savePermission(currentAppAllowed, was: oldValue, key: Keys.currentApp, scope: .agent) } }
    var windowTitleAllowed = true { didSet { savePermission(windowTitleAllowed, was: oldValue, key: Keys.windowTitle, scope: .agent) } }
    var clipboardAllowed = false { didSet { savePermission(clipboardAllowed, was: oldValue, key: Keys.clipboard, scope: .agent) } }
    var browserPageAllowed = false { didSet { savePermission(browserPageAllowed, was: oldValue, key: Keys.browserPage, scope: .agent) } }
    var screenTextAllowed = true { didSet { savePermission(screenTextAllowed, was: oldValue, key: Keys.screenText, scope: .agent) } }
    var historyRetention: HistoryRetention = .days30 {
        didSet { persistSetting(historyRetention.rawValue, forKey: Keys.historyRetention); historyRetentionChangeHandler?() }
    }
    var storeVoiceAudio = true { didSet { persistSetting(storeVoiceAudio, forKey: Keys.storeVoiceAudio) } }
    var analyticsEnabled = true {
        didSet {
            persistSetting(analyticsEnabled, forKey: Keys.analyticsEnabled)
            if analyticsEnabled { analyticsEnabledHandler?() }
        }
    }
    var localStatisticsEnabled = true {
        didSet {
            persistSetting(localStatisticsEnabled, forKey: Keys.localStatisticsEnabled)
            localStatisticsEnabledHandler?()
        }
    }
    private(set) var showInMenuBar = true {
        didSet {
            // A temporary Dock override can force the menu bar icon on for this launch.
            guard !launchOverrideKeys.contains(Keys.hideDockIconAfterMainWindowCloses) else { return }
            persistSetting(showInMenuBar, forKey: Keys.showInMenuBar)
        }
    }
    var hideDockIconAfterMainWindowCloses = false {
        didSet {
            persistSetting(hideDockIconAfterMainWindowCloses, forKey: Keys.hideDockIconAfterMainWindowCloses)
            if hideDockIconAfterMainWindowCloses { showInMenuBar = true }
        }
    }
    var qwenRegion: QwenRegion = .beijing {
        didSet {
            persistSetting(qwenRegion.rawValue, forKey: Keys.qwenRegion)
            if oldValue != qwenRegion { voicePrivacyChangeHandler?(.account) }
            qwenConnectionChangeHandler?()
        }
    }
    var qwenWorkspaceID = "" {
        didSet {
            persistSetting(qwenWorkspaceID, forKey: Keys.qwenWorkspace)
            if oldValue != qwenWorkspaceID { voicePrivacyChangeHandler?(.account) }
            qwenConnectionChangeHandler?()
        }
    }
    var realtimeModel = QwenModelCatalog.defaultRealtimeModel {
        didSet { persistSetting(realtimeModel, forKey: Keys.realtimeModel); qwenConnectionChangeHandler?() }
    }
    var reasoningModel = QwenModelCatalog.defaultReasoningModel {
        didSet { persistSetting(reasoningModel, forKey: Keys.reasoningModel); qwenConnectionChangeHandler?() }
    }
    /// The saved key; edits stay in a view draft until `commitQwenCredentials` runs.
    private(set) var apiKey = "" {
        didSet { if apiKey != oldValue { voicePrivacyChangeHandler?(.account) } }
    }
    private(set) var apiKeyLoadState: APIKeyLoadState = .missing
    // nil means the shortcut is turned off; Fn gestures keep working either way.
    var voiceInputShortcut: GlobalShortcut? = .defaultVoiceInput {
        didSet { saveGlobalShortcut(voiceInputShortcut, forKey: Keys.voiceInputShortcut) }
    }
    var voiceAgentShortcut: GlobalShortcut? = .defaultVoiceAgent {
        didSet { saveGlobalShortcut(voiceAgentShortcut, forKey: Keys.voiceAgentShortcut) }
    }

    enum VoicePrivacyChange { case account, agent, cursor }

    private func savePermission(_ allowed: Bool, was previous: Bool, key: String, scope: VoicePrivacyChange) {
        persistSetting(allowed, forKey: key)
        if previous && !allowed { voicePrivacyChangeHandler?(scope) }
    }

    @ObservationIgnored var inputDeviceChangeHandler: (@MainActor () -> Void)?
    @ObservationIgnored var voicePrivacyChangeHandler: (@MainActor (VoicePrivacyChange) -> Void)?
    /// The API Key, region, Workspace ID or a model changed.
    @ObservationIgnored var qwenConnectionChangeHandler: (@MainActor () -> Void)?
    @ObservationIgnored var historyRetentionChangeHandler: (@MainActor () -> Void)?
    @ObservationIgnored var globalShortcutChangeHandler: (@MainActor () -> Void)?
    @ObservationIgnored var analyticsEnabledHandler: (@MainActor () -> Void)?
    @ObservationIgnored var localStatisticsEnabledHandler: (@MainActor () -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: KeychainStore
    @ObservationIgnored private var launchOverrideKeys: Set<String> = []

    init(defaults: UserDefaults, keychain: KeychainStore) {
        self.defaults = defaults
        self.keychain = keychain
        launchOverrideKeys = Set(defaults.volatileDomain(forName: UserDefaults.argumentDomain).keys)
        loadSettings()
        launchOverrideKeys.removeAll()
        reloadAPIKey()
    }

    var configuration: QwenConfiguration {
        QwenConfiguration(region: qwenRegion, workspaceID: qwenWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines), realtimeModel: realtimeModel, reasoningModel: reasoningModel)
    }

    func dictationFormat(for bundleID: String?) -> EffectiveDictationFormat {
        let rule = dictationAppFormats.first { $0.bundleID == bundleID }
        return EffectiveDictationFormat(
            keepEndingPunctuation: rule?.keepEndingPunctuation ?? keepEndingPunctuation,
            cleanup: rule?.cleanup ?? dictationCleanup,
            structure: rule?.structure ?? structureDictation,
            refine: rule?.refine ?? refineDictation,
            numberFormat: rule?.numberFormat ?? dictationNumberFormat,
            matchAppTone: rule?.matchAppTone ?? matchAppTone,
            expressionPreference: rule?.expressionPreference ?? ""
        )
    }

    func saveDictationAppFormat(_ rule: DictationAppFormat) {
        guard !rule.bundleID.isEmpty else { return }
        var updated = dictationAppFormats.filter { $0.bundleID != rule.bundleID }
        var rule = rule
        rule.expressionPreference = String(rule.expressionPreference.prefix(300))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !rule.isEmpty { updated.append(rule) }
        dictationAppFormats = updated.sorted { $0.bundleID < $1.bundleID }
    }

    func removeDictationAppFormat(for bundleID: String) {
        dictationAppFormats.removeAll { $0.bundleID == bundleID }
    }

    func setShowInMenuBar(_ isVisible: Bool) {
        guard isVisible || !hideDockIconAfterMainWindowCloses else { return }
        showInMenuBar = isVisible
    }

    func saveAPIKey(_ value: String) throws {
        guard apiKeyLoadState != .failed else { throw SecureStorageError.readUnavailable }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { try keychain.remove(Keys.apiKey) }
        else { try keychain.set(trimmed, for: Keys.apiKey) }
        apiKey = trimmed
        apiKeyLoadState = trimmed.isEmpty ? .missing : .available
        qwenConnectionChangeHandler?()
    }

    func reloadAPIKey() {
        do {
            let saved = try keychain.string(for: Keys.apiKey)
            apiKey = saved ?? ""
            apiKeyLoadState = saved == nil ? .missing : .available
        } catch {
            apiKey = ""
            apiKeyLoadState = .failed
        }
        qwenConnectionChangeHandler?()
    }

    /// Load effective launch overrides without writing them back over saved preferences.
    private func persistSetting(_ value: Any?, forKey key: String) {
        guard !launchOverrideKeys.contains(key) else { return }
        defaults.set(value, forKey: key)
    }

    private func saveGlobalShortcut(_ shortcut: GlobalShortcut?, forKey key: String) {
        persistSetting(shortcut?.storageValue ?? "", forKey: key)
        globalShortcutChangeHandler?()
    }

    /// Set once the user dismisses the notice about data left by earlier encrypted builds.
    var legacyDataNoticeDismissed: Bool {
        get { defaults.bool(forKey: Keys.legacyDataNoticeDismissed) }
        set { defaults.set(newValue, forKey: Keys.legacyDataNoticeDismissed) }
    }

    /// Custom words earlier builds kept in defaults, removed as they are read; nil when there are none.
    func takeLegacyCustomTerms() -> [String]? {
        guard let terms = defaults.stringArray(forKey: Keys.legacyCustomTerms) else { return nil }
        defaults.removeObject(forKey: Keys.legacyCustomTerms)
        return terms
    }

    /// Unpack the released three-mode preference without changing effective cleanup or speed.
    private func migrateCleanupOptionsIfNeeded() {
        guard launchOverrideKeys.isDisjoint(with: [
            Keys.cleanupOptionsSeparated, Keys.legacyCombinedCleanupMigration,
            Keys.dictationCleanup, Keys.refineDictation, Keys.dictationAppFormats
        ]), !defaults.bool(forKey: Keys.cleanupOptionsSeparated) else { return }
        let hadCombinedModes = defaults.bool(forKey: Keys.legacyCombinedCleanupMigration)
        let raw = defaults.string(forKey: Keys.dictationCleanup)
        let refines = hadCombinedModes ? raw == "refined" : storedBool(Keys.refineDictation, default: false)
        if raw == "refined" { defaults.set("light", forKey: Keys.dictationCleanup) }
        defaults.set(refines, forKey: Keys.refineDictation)
        if hadCombinedModes, let data = defaults.data(forKey: Keys.dictationAppFormats),
           var rules = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for index in rules.indices {
                if let cleanup = rules[index]["cleanup"] as? String, cleanup != "verbatim" {
                    rules[index]["refine"] = cleanup == "refined"
                    if cleanup == "refined" { rules[index]["cleanup"] = "light" }
                }
            }
            if let migrated = try? JSONSerialization.data(withJSONObject: rules) {
                defaults.set(migrated, forKey: Keys.dictationAppFormats)
            }
        }
        defaults.set(true, forKey: Keys.cleanupOptionsSeparated)
    }

    private func loadSettings() {
        migrateCleanupOptionsIfNeeded()
        if let raw = defaults.string(forKey: Keys.inputMode),
           let value = InputMode(rawValue: raw) ?? InputMode.legacyRawValues[raw] { inputMode = value }
        if let raw = defaults.string(forKey: Keys.overlayPlacement),
           let value = OverlayPlacement(rawValue: raw) { overlayPlacement = value }
        // The language now lives in `AppleLanguages`; carry an explicit old choice over once.
        if !launchOverrideKeys.contains(Keys.legacyLanguage), let raw = defaults.string(forKey: Keys.legacyLanguage) {
            if appLanguage == .system, let language = AppLanguage(rawValue: raw) { appLanguage = language }
            defaults.removeObject(forKey: Keys.legacyLanguage)
        }
        if let raw = defaults.string(forKey: Keys.recognitionLanguage),
           let value = RecognitionLanguage(rawValue: raw) { recognitionLanguage = value }
        if let raw = defaults.string(forKey: Keys.dictationNumberFormat),
           let value = DictationNumberFormat(rawValue: raw) { dictationNumberFormat = value }
        if let raw = defaults.string(forKey: Keys.dictationCleanup),
           let value = DictationCleanup(rawValue: raw) { dictationCleanup = value }
        selectedDomains = Set((defaults.stringArray(forKey: Keys.selectedDomains) ?? []).compactMap(DomainPreset.init(rawValue:)))
        didCompleteOnboarding = defaults.bool(forKey: Keys.didCompleteOnboarding)
        if let raw = defaults.string(forKey: Keys.historyRetention), let value = HistoryRetention(rawValue: raw) { historyRetention = value }
        if let raw = defaults.string(forKey: Keys.qwenRegion), let value = QwenRegion(rawValue: raw) { qwenRegion = value }
        qwenWorkspaceID = defaults.string(forKey: Keys.qwenWorkspace) ?? ""
        // One-time move from the old 3.5 default to 3.8; afterwards an explicit 3.5 choice sticks.
        let canMigrateRealtimeModel = launchOverrideKeys.isDisjoint(with: [Keys.realtimeModel, Keys.realtimeModelUpgraded])
        realtimeModel = QwenModelCatalog.realtimeModel(
            stored: defaults.string(forKey: Keys.realtimeModel),
            upgradesPreviousDefault: canMigrateRealtimeModel && !defaults.bool(forKey: Keys.realtimeModelUpgraded)
        )
        if canMigrateRealtimeModel { defaults.set(true, forKey: Keys.realtimeModelUpgraded) }
        reasoningModel = QwenModelCatalog.reasoningModel(stored: defaults.string(forKey: Keys.reasoningModel))
        storedSearchEngine = defaults.string(forKey: Keys.searchEngine).flatMap(SearchEngine.init(rawValue:))
        autoStop = storedBool(Keys.autoStop, default: false)
        keepEndingPunctuation = storedBool(Keys.keepEndingPunctuation, default: true)
        matchAppTone = storedBool(Keys.matchAppTone, default: true)
        cursorContextAllowed = storedBool(Keys.cursorContext, default: true)
        refineDictation = storedBool(Keys.refineDictation, default: false)
        structureDictation = storedBool(Keys.structureDictation, default: true)
        if let data = defaults.data(forKey: Keys.dictationAppFormats),
           let rules = try? JSONDecoder().decode([DictationAppFormat].self, from: data) {
            dictationAppFormats = rules
        }
        continuousConversation = storedBool(Keys.continuousConversation, default: true)
        automaticAgentWriteBack = storedBool(Keys.automaticAgentWriteBack, default: true)
        learnFromCorrections = storedBool(Keys.learnCorrections, default: true)
        // Retired: microphone capture no longer uses Apple's voice processing.
        defaults.removeObject(forKey: "voice.processingEnabled")
        inputDeviceUID = defaults.string(forKey: Keys.inputDeviceUID)
        soundCuesEnabled = storedBool(Keys.soundCues, default: true)
        selectedTextAllowed = storedBool(Keys.selectedText, default: true)
        currentAppAllowed = storedBool(Keys.currentApp, default: true)
        windowTitleAllowed = storedBool(Keys.windowTitle, default: true)
        clipboardAllowed = defaults.bool(forKey: Keys.clipboard)
        browserPageAllowed = defaults.bool(forKey: Keys.browserPage)
        screenTextAllowed = storedBool(Keys.screenText, default: true)
        storeVoiceAudio = storedBool(Keys.storeVoiceAudio, default: true)
        analyticsEnabled = storedBool(Keys.analyticsEnabled, default: true)
        localStatisticsEnabled = storedBool(Keys.localStatisticsEnabled, default: true)
        showInMenuBar = storedBool(Keys.showInMenuBar, default: true)
        hideDockIconAfterMainWindowCloses = storedBool(Keys.hideDockIconAfterMainWindowCloses, default: false)
        // Earlier builds hard-coded ⇧⌘D / ⇧⌘A without saving them, so upgrades start from the new defaults.
        if let raw = defaults.string(forKey: Keys.voiceInputShortcut) {
            voiceInputShortcut = GlobalShortcut.restored(from: raw, fallback: .defaultVoiceInput)
        }
        if let raw = defaults.string(forKey: Keys.voiceAgentShortcut) {
            voiceAgentShortcut = GlobalShortcut.restored(from: raw, fallback: .defaultVoiceAgent)
        }
    }

    /// The saved flag, or `fallback` when it was never saved.
    private func storedBool(_ key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    private enum Keys {
        static let inputDeviceUID = "voice.inputDeviceUID"
        static let inputMode = "inputMode", legacyLanguage = "appLanguage", autoStop = "autoStop"
        static let overlayPlacement = "overlay.placement"
        static let recognitionLanguage = "dictation.recognitionLanguage", dictationNumberFormat = "dictation.numberFormat"
        static let dictationCleanup = "dictation.cleanup", soundCues = "voice.soundCues"
        static let keepEndingPunctuation = "dictation.keepEndingPunctuation", matchAppTone = "dictation.matchAppTone"
        static let dictationAppFormats = "dictation.appFormats", cursorContext = "dictation.cursorContext"
        static let refineDictation = "dictation.refine"
        static let legacyCombinedCleanupMigration = "dictation.cleanupModesMigrated"
        static let cleanupOptionsSeparated = "dictation.cleanupOptionsSeparated"
        static let structureDictation = "dictation.structure"
        static let selectedDomains = "dictation.selectedDomains", legacyCustomTerms = "dictation.customDomainTerms"
        static let didCompleteOnboarding = "onboarding.completed"
        static let continuousConversation = "continuousConversation", learnCorrections = "learnFromCorrections"
        static let automaticAgentWriteBack = "agent.automaticWriteBack", searchEngine = "agent.searchEngine"
        static let selectedText = "privacy.selectedText", currentApp = "privacy.currentApp", windowTitle = "privacy.windowTitle"
        static let clipboard = "privacy.clipboard", browserPage = "privacy.browserPage", screenText = "privacy.screenText"
        static let historyRetention = "historyRetention", storeVoiceAudio = "storeVoiceAudio", showInMenuBar = "showInMenuBar"
        static let hideDockIconAfterMainWindowCloses = "hideDockIconAfterMainWindowCloses"
        static let legacyDataNoticeDismissed = "history.legacyDataNoticeDismissed"
        static let qwenRegion = "qwen.region", qwenWorkspace = "qwen.workspace", realtimeModel = "qwen.realtimeModel"
        static let reasoningModel = "qwen.reasoningModel", apiKey = "qwen.apiKey"
        static let voiceInputShortcut = "shortcuts.voiceInput", voiceAgentShortcut = "shortcuts.voiceAgent"
        static let realtimeModelUpgraded = "qwen.realtimeModelUpgradedToQwen38"
        static let analyticsEnabled = "analytics.enabled"
        static let localStatisticsEnabled = "usage.enabled"
    }
}

enum APIKeyLoadState {
    case missing, available, failed
}

enum InputMode: String, CaseIterable, Identifiable {
    case hold, tap
    var id: String { rawValue }

    /// Earlier builds saved the Chinese labels as raw values.
    static let legacyRawValues: [String: InputMode] = ["按住 Fn": .hold, "单击 Fn": .tap]

    var title: String {
        switch self {
        case .hold: localized("Hold Fn")
        case .tap: localized("Tap Fn")
        }
    }
}

/// The interface language, kept in this app's `AppleLanguages` so macOS localizes its own menus,
/// alerts and date formats to match. macOS reads it only at launch.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, chinese, english
    var id: String { rawValue }

    private static let key = "AppleLanguages"

    /// Language names stay in their own language.
    var title: String {
        switch self {
        case .system: localized("System Default")
        case .chinese: "简体中文"
        case .english: "English"
        }
    }

    /// Reads only this app's domain: `UserDefaults.standard.object(forKey:)` also returns the system-wide list.
    static var saved: AppLanguage {
        let domain = Bundle.main.bundleIdentifier.flatMap(UserDefaults.standard.persistentDomain(forName:))
        return AppLanguage(appleLanguages: domain?[key] as? [String])
    }

    /// An override set elsewhere, such as in System Settings, reads as System Default unless it matches a choice.
    init(appleLanguages: [String]?) {
        switch appleLanguages?.first {
        case let language? where language.hasPrefix("zh-Hans"): self = .chinese
        case let language? where language.hasPrefix("en"): self = .english
        default: self = .system
        }
    }

    var appleLanguages: [String]? {
        switch self {
        case .system: nil
        case .chinese: ["zh-Hans"]
        case .english: ["en"]
        }
    }

    func save() {
        if let appleLanguages {
            UserDefaults.standard.set(appleLanguages, forKey: Self.key)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
    }
}
