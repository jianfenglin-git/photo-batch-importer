import Foundation
import SwiftUI
import AppKit
import Combine

/// Play the macOS "Glass" system chime. Used on primary-phase completion
/// and backup-phase completion — clean bell tone that reads as "done"
/// without the theatrics of Hero.
func playCompletionChime() {
    let url = URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff")
    if let sound = NSSound(contentsOf: url, byReference: true) {
        sound.play()
    } else {
        NSSound.beep()
    }
}

/// Single owner of user-facing state. Services (VolumeWatcher, SequenceStore,
/// PresetStore) are separate @ObservableObjects passed in. Heavy work (scan,
/// import) runs on Tasks; published properties are only mutated from the
/// main actor.
@MainActor
final class AppViewModel: ObservableObject {
    // Services
    let volumeWatcher: VolumeWatcher
    let sequenceStore: SequenceStore
    let presetStore: PresetStore
    let cardAccessStore: CardAccessStore
    let deviceWatcher: CameraDeviceWatcher

    // Card / device / scan
    @Published var volumes: [Volume] = []
    @Published var selectedVolume: Volume?
    /// Connected iPhones, iPads and PTP cameras (mirrors `deviceWatcher`).
    @Published var devices: [CameraDevice] = []
    /// The selected device, if the source is a device rather than a card.
    /// Mutually exclusive with `selectedVolume`.
    @Published var selectedDeviceID: String?
    /// While camera/lens/exposure details are being read off a device for a
    /// template that needs them. Nil when idle.
    @Published var deviceMetadataProgress: MetadataProgress?
    /// The folder offered as a source (remembered across launches, device-
    /// local). Shown in its own row whether or not it's the current source.
    @Published private(set) var sourceFolder: SourceFolder?
    /// The folder is the current source. Mutually exclusive with a card or
    /// device.
    @Published var folderSelected = false
    /// Photos/videos found so far while a folder is being scanned.
    @Published var scanProgressCount: Int?
    @Published var photos: [PhotoFile] = []
    @Published var scanning: Bool = false
    @Published var scanError: String?
    /// True when a card is selected but the sandbox blocks reading it until
    /// the user grants access via an Open panel. Drives the modal
    /// "Grant Access" sheet. Always false in unsandboxed dev builds.
    @Published var needsCardAccess: Bool = false

    // Selection (by PhotoFile.id — path string). SwiftUI Table feeds this.
    @Published var selectedPaths: Set<String> = []

    // Destination, template, derived state
    /// User-picked destination folder. Stored as a security-scoped
    /// bookmark (FolderRef) so it survives app restarts + sandboxing; the
    /// displayPath is what the UI shows.
    @Published var destination: FolderRef?
    /// Fixed-length array of three rule slots. Defaults: Jpg and Raw share
    /// the `IMG_` image template (so a dual-format pair lands with matching
    /// names under `IMG_000001.JPG` / `IMG_000001.RAF`); Video uses a `VID_`
    /// prefix so movies sort separately from stills.
    @Published var rules: [TemplateRule] = AppViewModel.defaultRules
    /// Per-row template parse errors, keyed by row index. Clean rows omitted.
    @Published var ruleErrors: [Int: String] = [:]
    @Published var focusedRuleIndex: Int = 0
    /// Cursor range for each rule row, kept independently so each editor's
    /// selection is preserved while the user clicks across rows. The
    /// focused row's entry drives chip insertion.
    @Published var ruleSelections: [Int: NSRange] = [:]
    @Published var destinations: [String: String] = [:]   // photo.id → rel dst

    // Options
    @Published var collisionPolicy: CollisionPolicy = .skipSameHash
    @Published var verify: Bool = false
    /// Digest used for the verify pass. SHA-256 by default; xxHash64 trades
    /// collision resistance for ~2.7x faster hashing. See `HashAlgorithm`.
    @Published var hashAlgorithm: HashAlgorithm = .sha256
    @Published var deleteAfter: Bool = false
    @Published var autoEject: Bool = false

    // Presets
    @Published var activePresetID: String?

    // Import lifecycle
    @Published var importing: Bool = false
    @Published var currentPhase: ImportPhase?   // nil when idle
    @Published var totalItemsPlanned: Int = 0
    @Published var totalBytesPlanned: Int64 = 0
    @Published var progress: ImportProgress?
    @Published var importResult: TwoPhaseResult?
    @Published var deleteResult: DeleteResult?
    /// Message shown next to the Start-Import button: typically only set
    /// between phases (primary done / backup running).
    @Published var phaseMessage: String?

    // Sheet / modal state
    @Published var deleteConfirm: DeleteConfirmState?
    @Published var preflightError: Preflight?
    @Published var presetSaveSheet: PresetSaveSheetState?
    @Published var presetDeleteConfirm: Preset?
    @Published var showAllTokens: Bool = false
    /// "Rate / donate / contact" sheet, shown once per app version after
    /// that version's first fully successful import. See
    /// `maybeShowSupportPrompt()`.
    @Published var showSupportPrompt: Bool = false

    // Eject feedback
    @Published var ejectingMounts: Set<String> = []
    @Published var ejectErrors: [String: String] = [:]

    // Runtime state that isn't published to the UI
    private var scanTask: Task<Void, Never>?
    private var scanGeneration = UUID()
    private var destinationsTask: Task<Void, Never>?
    private var runOptions: RunOptions?
    private var eligibleSources: [URL] = []
    /// The loaded catalog of the selected device: its rows plus the handles
    /// for reading bytes and metadata.
    private var deviceCatalog: DeviceCatalogHandle?
    private var deviceMetadataTask: Task<Void, Never>?
    /// `deviceWatcher.catalogRevision` of the selected device as last listed.
    private var listedDeviceRevision: Int?
    /// A selected device that was unplugged, and when. If it comes back
    /// before anything else is chosen, it's selected again — so "unplug it
    /// and plug it back in" needs no extra click.
    private var reselectOnReturn: (id: String, since: Date)?
    /// Rows of `deviceCatalog` whose full metadata has been requested (and
    /// merged, if the device had any).
    @Published private var deviceMetadataFetched: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    /// Set while we're assigning published options from an iCloud push, so
    /// the per-field sinks know not to echo the same value back to iCloud
    /// and trigger an external-change loop.
    private var applyingSyncedOptions = false

    static let defaultImageTemplate = "{date:YYYY}/{date:YYYY-MM-DD}/IMG_{seq:000000}.{file.ext}"
    static let defaultVideoTemplate = "{date:YYYY}/{date:YYYY-MM-DD}/VID_{seq:000000}.{file.ext}"

    static let defaultRules: [TemplateRule] = [
        TemplateRule(fileType: .jpg, template: defaultImageTemplate),
        TemplateRule(fileType: .raw, template: defaultImageTemplate),
        TemplateRule(fileType: .video, template: defaultVideoTemplate),
    ]

    // MARK: - Built-in presets

    static let builtInAllTogetherName = "all in the same folder"
    static let builtInSeparatedName = "jpg/raw/video in separate folders"

    /// Device-local working state: the user's last-used rules, destination
    /// bookmark, and which preset was active. Different Macs typically want
    /// different destinations + bookmark paths that don't resolve across
    /// devices, so this intentionally stays out of iCloud.
    private struct LocalFormState: Codable {
        var activePresetID: String?
        var rules: [TemplateRule]
        var destination: FolderRef?
    }

    /// Import-behavior options that DO sync across the user's Macs via the
    /// iCloud key-value store. Changing verify on one Mac shows up on the
    /// other within seconds.
    private struct SyncedOptions: Codable {
        var collisionPolicy: CollisionPolicy
        var verify: Bool
        var deleteAfter: Bool
        var autoEject: Bool
        var hashAlgorithm: HashAlgorithm

        /// Hand-written so a blob saved by an earlier version — which has no
        /// `hashAlgorithm` key — still decodes. Synthesized `Codable` throws
        /// on a missing key even when the property has a default, which would
        /// make the whole decode fail and silently reset every synced option
        /// on upgrade.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            collisionPolicy = try c.decode(CollisionPolicy.self, forKey: .collisionPolicy)
            verify = try c.decode(Bool.self, forKey: .verify)
            deleteAfter = try c.decode(Bool.self, forKey: .deleteAfter)
            autoEject = try c.decode(Bool.self, forKey: .autoEject)
            hashAlgorithm = try c.decodeIfPresent(HashAlgorithm.self, forKey: .hashAlgorithm) ?? .sha256
        }

        init(
            collisionPolicy: CollisionPolicy,
            verify: Bool,
            deleteAfter: Bool,
            autoEject: Bool,
            hashAlgorithm: HashAlgorithm
        ) {
            self.collisionPolicy = collisionPolicy
            self.verify = verify
            self.deleteAfter = deleteAfter
            self.autoEject = autoEject
            self.hashAlgorithm = hashAlgorithm
        }
    }

    private static let localStateKey = "formState.v1"
    /// The source folder's bookmark. Device-local: a bookmark doesn't
    /// resolve on another Mac.
    static let sourceFolderKey = "sourceFolder.v1"
    private static let syncedOptionsKey = "options.v1"
    /// The app version (CFBundleShortVersionString) the support sheet was
    /// last shown for. Device-local (UserDefaults, not iCloud) so each Mac
    /// asks once per version. Supersedes the 1.0.8 one-time flag
    /// `supportPromptShown.v1`, which is ignored — so 1.0.8 users see it
    /// again for 1.0.9.
    private static let supportPromptVersionKey = "supportPromptShownVersion.v1"

    /// Two starter presets seeded on first launch when the user has no
    /// presets yet. The first is the default selection.
    static var builtInPresets: [Preset] {
        [
            Preset(
                id: "",
                name: builtInAllTogetherName,
                rules: [
                    PresetRule(fileType: .all,   template: "{date:YYYY}/{date:YYYY-MM-DD}/IMG_{seq:000000}.{file.ext}"),
                    PresetRule(fileType: .raw,   template: ""),
                    PresetRule(fileType: .video, template: ""),
                ]
            ),
            Preset(
                id: "",
                name: builtInSeparatedName,
                rules: [
                    PresetRule(fileType: .jpg,   template: "{date:YYYY}/{date:YYYY-MM-DD}/jpg/IMG_{seq:000000}.{file.ext}"),
                    PresetRule(fileType: .raw,   template: "{date:YYYY}/{date:YYYY-MM-DD}/raw/IMG_{seq:000000}.{file.ext}"),
                    PresetRule(fileType: .video, template: "{date:YYYY}/{date:YYYY-MM-DD}/video/VID_{seq:000000}.{file.ext}"),
                ]
            ),
        ]
    }

    struct MetadataProgress: Equatable {
        var done: Int
        var total: Int
    }

    struct DeleteConfirmState {
        var paths: [URL]
        var verified: Bool
        var volumeMount: URL
    }

    struct PresetSaveSheetState {
        var name: String
        var mode: Mode
        enum Mode { case new, overwrite }
    }

    private struct RunOptions {
        var verify: Bool
        var deleteAfter: Bool
        var autoEject: Bool
        /// The card's mount point; nil when importing from a device, which
        /// is never deleted from or ejected.
        var volumeMount: URL?
    }

    init(volumeWatcher: VolumeWatcher, sequenceStore: SequenceStore, presetStore: PresetStore, cardAccessStore: CardAccessStore, deviceWatcher: CameraDeviceWatcher) {
        self.volumeWatcher = volumeWatcher
        self.sequenceStore = sequenceStore
        self.presetStore = presetStore
        self.cardAccessStore = cardAccessStore
        self.deviceWatcher = deviceWatcher

        // Mirror the watcher's list and clear selection when the current
        // volume disappears (ejected / unmounted externally).
        volumeWatcher.$volumes
            .receive(on: RunLoop.main)
            .sink { [weak self] newList in
                guard let self = self else { return }
                self.volumes = newList
                if let current = self.selectedVolume,
                   !newList.contains(where: { $0.id == current.id }) {
                    self.scanTask?.cancel()
                    self.scanGeneration = UUID()
                    self.selectedVolume = nil
                    self.photos = []
                    self.selectedPaths = []
                    self.needsCardAccess = false
                    self.scanning = false
                }
            }
            .store(in: &cancellables)

        // Same for devices: mirror the list, drop the selection when the
        // selected device is unplugged, and take the busy overlay down while
        // it waits for an unlock (the Photos pane says why instead).
        deviceWatcher.$devices
            .receive(on: RunLoop.main)
            .sink { [weak self] newList in
                guard let self = self else { return }
                self.devices = newList
                if let pending = self.reselectOnReturn,
                   self.selectedDeviceID == nil, self.selectedVolume == nil, !self.folderSelected,
                   Date().timeIntervalSince(pending.since) < 600,
                   let back = newList.first(where: { $0.id == pending.id }) {
                    self.reselectOnReturn = nil
                    self.selectDevice(back)
                    return
                }
                guard let id = self.selectedDeviceID else { return }
                guard let device = newList.first(where: { $0.id == id }) else {
                    // Not while importing: a cable pulled mid-import fails the
                    // remaining files, and silently resuming would be a surprise.
                    self.reselectOnReturn = self.importing ? nil : (id, Date())
                    self.clearDeviceSelection()
                    self.photos = []
                    self.selectedPaths = []
                    self.scanning = false
                    return
                }
                if case .locked = device.status, self.scanning {
                    self.scanning = false
                }
            }
            .store(in: &cancellables)

        // The selected device's contents changed — typically its photos
        // arriving after an unlock. Re-list (batched: they come in bursts).
        deviceWatcher.$catalogRevision
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.reloadDeviceCatalogIfChanged() }
            .store(in: &cancellables)

        // Whenever volume / rules / selection / destination change, rebuild
        // destination previews.
        Publishers.CombineLatest4($selectedPaths, $rules, $destination, $selectedVolume)
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.recomputeDestinations()
            }
            .store(in: &cancellables)

        $photos
            .sink { [weak self] _ in self?.recomputeDestinations() }
            .store(in: &cancellables)

        // A sequence-counter change (user edit or an import bumping it)
        // shifts the seq numbers rendered in the Destination column, so
        // refresh the preview.
        sequenceStore.$lastSeq
            .dropFirst()  // initial value is already reflected
            .sink { [weak self] _ in self?.recomputeDestinations() }
            .store(in: &cancellables)

        // `sequenceStore` is a plain `let`, so views observing this view model
        // don't see its @Published changes. Republish the sync-health flag
        // that `showSequenceSyncWarning` reads, or the warning wouldn't appear
        // until some unrelated state change happened to redraw the section.
        sequenceStore.$syncUnreliable
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Re-prioritize the device metadata queue when the selection
        // changes while import is still waiting on selected rows.
        $selectedPaths
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self, self.deviceMetadataTask != nil, self.awaitingDeviceMetadata else { return }
                self.stopDeviceMetadata()
                self.startDeviceMetadataIfNeeded()
            }
            .store(in: &cancellables)

        // A template edited to use camera/lens/exposure tokens while a
        // device is selected needs those details read off the device.
        $rules
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.startDeviceMetadataIfNeeded() }
            .store(in: &cancellables)

        // Live per-row template validation.
        $rules
            .removeDuplicates()
            .sink { [weak self] rs in
                guard let self = self else { return }
                var errors: [Int: String] = [:]
                for (i, rule) in rs.enumerated() where rule.isActive {
                    do {
                        _ = try Template.parse(rule.template)
                    } catch {
                        errors[i] = error.localizedDescription
                    }
                }
                self.ruleErrors = errors
            }
            .store(in: &cancellables)

        // Restore the last-used form state BEFORE the seed/apply logic so
        // we don't clobber what the user saw at quit time.
        let restoredLocal = AppViewModel.loadLocalState()
        if let state = restoredLocal {
            rules = state.rules
            destination = state.destination
            activePresetID = state.activePresetID
        }
        // The remembered source folder, shown in its row (not selected: a
        // launch shouldn't start scanning a possibly huge folder by itself).
        if let data = UserDefaults.standard.data(forKey: Self.sourceFolderKey),
           let ref = try? JSONDecoder().decode(FolderRef.self, from: data) {
            sourceFolder = SourceFolder(ref: ref, url: URL(fileURLWithPath: ref.displayPath))
        }
        // Synced options come from the cloud KV store (UserDefaults mirror
        // in dev builds). Any value pulled here takes precedence over the
        // field initializers above.
        if let opts = CloudKVStore.shared.codable(SyncedOptions.self, forKey: Self.syncedOptionsKey) {
            collisionPolicy = opts.collisionPolicy
            verify = opts.verify
            deleteAfter = opts.deleteAfter
            autoEject = opts.autoEject
            hashAlgorithm = opts.hashAlgorithm
        }

        // First-run seeding: if the user has no presets (neither local nor
        // iCloud-synced), install the two built-in starters and default to
        // the first one.
        let seeded = presetStore.seedBuiltInPresetsIfEmpty(Self.builtInPresets)
        if seeded && restoredLocal == nil {
            if let standard = presetStore.presets.first(where: { $0.name == Self.builtInAllTogetherName }) {
                activePresetID = standard.id
                applyPreset(standard)
            }
        }

        // Invariant: always have an active preset. If the restored ID is
        // missing (first launch of a later app version, or the preset was
        // deleted on another Mac) fall back to the first preset in the list.
        // The picker has no "none" option any more so this ensures it
        // always shows a valid selection.
        if activePresetID == nil || presetStore.presets.first(where: { $0.id == activePresetID }) == nil {
            if let first = presetStore.presets.first {
                activePresetID = first.id
            }
        }

        // Persist on every subsequent change. Two things to note:
        //   1. `.dropFirst()` drops the replay of the current value that
        //      every @Published publisher fires at subscription time.
        //   2. `.receive(on: DispatchQueue.main)` defers the sink body to
        //      the next runloop tick. @Published emits in willSet — BEFORE
        //      the property's storage actually updates — so a synchronous
        //      sink would see the stale value when reading the property.
        //      Running async on main guarantees the storage is current.
        $rules.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.persistLocalState() }
            .store(in: &cancellables)
        $destination.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.persistLocalState() }
            .store(in: &cancellables)
        $activePresetID.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.persistLocalState() }
            .store(in: &cancellables)

        // Synced-option sinks: skip writing when we're reflecting an
        // incoming iCloud change, to avoid echoing the same value back.
        $collisionPolicy.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.applyingSyncedOptions else { return }
                self.persistSyncedOptions()
            }.store(in: &cancellables)
        $verify.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.applyingSyncedOptions else { return }
                self.persistSyncedOptions()
            }.store(in: &cancellables)
        $deleteAfter.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.applyingSyncedOptions else { return }
                self.persistSyncedOptions()
            }.store(in: &cancellables)
        $autoEject.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.applyingSyncedOptions else { return }
                self.persistSyncedOptions()
            }.store(in: &cancellables)
        $hashAlgorithm.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, !self.applyingSyncedOptions else { return }
                self.persistSyncedOptions()
            }.store(in: &cancellables)

        // When another Mac pushes an options change via iCloud, adopt it.
        CloudKVStore.shared.externalChanges
            .sink { [weak self] keys in
                guard let self = self, keys.contains(Self.syncedOptionsKey) else { return }
                guard let opts = CloudKVStore.shared.codable(SyncedOptions.self, forKey: Self.syncedOptionsKey) else { return }
                self.applyingSyncedOptions = true
                self.collisionPolicy = opts.collisionPolicy
                self.verify = opts.verify
                self.deleteAfter = opts.deleteAfter
                self.autoEject = opts.autoEject
                self.hashAlgorithm = opts.hashAlgorithm
                self.applyingSyncedOptions = false
            }
            .store(in: &cancellables)
    }

    private func persistLocalState() {
        let state = LocalFormState(
            activePresetID: activePresetID,
            rules: rules,
            destination: destination
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.localStateKey)
        }
    }

    private func persistSyncedOptions() {
        let opts = SyncedOptions(
            collisionPolicy: collisionPolicy,
            verify: verify,
            deleteAfter: deleteAfter,
            autoEject: autoEject,
            hashAlgorithm: hashAlgorithm
        )
        CloudKVStore.shared.setCodable(opts, forKey: Self.syncedOptionsKey)
    }

    private static func loadLocalState() -> LocalFormState? {
        guard let data = UserDefaults.standard.data(forKey: localStateKey) else {
            return nil
        }
        return try? JSONDecoder().decode(LocalFormState.self, from: data)
    }

    /// True when every active rule parses cleanly. Import is blocked when false.
    var rulesValid: Bool { ruleErrors.isEmpty && rules.contains(where: { $0.isActive }) }

    /// True when any active rule actually renders `{seq}`. Used to scope the
    /// iCloud sync warning: a template that never emits a sequence number
    /// can't produce a cross-device sequence collision, so warning there
    /// would just be noise.
    var usesSequenceToken: Bool {
        AppViewModel.anyActiveRuleUsesSequence(rules)
    }

    /// Pure form of `usesSequenceToken`, split out so it's testable without
    /// constructing a `@MainActor` view model. `nonisolated` because it
    /// touches no instance state.
    /// True when an active rule renders a token that, for a device, only
    /// comes from the per-file metadata request (camera, lens, exposure,
    /// sub-second). See `DeviceCatalog.needsFullMetadata`.
    nonisolated static func anyActiveRuleNeedsFullMetadata(_ rules: [TemplateRule]) -> Bool {
        rules.contains { rule in
            guard rule.isActive, let segs = try? Template.parse(rule.template) else { return false }
            return segs.contains { seg in
                if case .token(let t) = seg { return DeviceCatalog.needsFullMetadata(t) }
                return false
            }
        }
    }

    nonisolated static func anyActiveRuleUsesSequence(_ rules: [TemplateRule]) -> Bool {
        rules.contains { rule in
            guard rule.isActive, let segs = try? Template.parse(rule.template) else { return false }
            return segs.contains { seg in
                if case .token(.seq) = seg { return true }
                return false
            }
        }
    }

    /// Show the "iCloud sync failed" warning under the naming template only
    /// when it's actionable: the counter is out of sync AND a template is
    /// consuming it.
    var showSequenceSyncWarning: Bool {
        sequenceStore.syncUnreliable && usesSequenceToken
    }

    /// User-initiated change to the "next sequence number" value. Unlike
    /// the import-time bump (which flows through Combine to recompute),
    /// we call recomputeDestinations explicitly here as a belt-and-
    /// suspenders guarantee that the Destination column refreshes
    /// immediately — independent of any Combine-chain timing.
    func setSequenceStart(_ nextValue: UInt64) {
        sequenceStore.setNextStart(nextValue)
        recomputeDestinations()
    }

    /// Compile the active rules for the import engine.
    ///
    /// - `resolveBookmarks`: when true, each active rule's backup folder
    ///   bookmark is resolved and its URL is used (for actual imports).
    ///   When false, the displayPath is used directly (for preview-only).
    ///   Returns the list of `FolderRef.Resolved` tokens alongside so the
    ///   caller can keep them alive (they auto-stop on deinit), plus any
    ///   configured backup paths that failed to resolve.
    func compiledRules(resolveBookmarks: Bool = false) -> ([CompiledRule], [FolderRef.Resolved], [String]) {
        var compiled: [CompiledRule] = []
        var tokens: [FolderRef.Resolved] = []
        var unresolvedBackups: [String] = []
        for rule in rules {
            guard rule.isActive, let segs = try? Template.parse(rule.template) else { continue }
            var backupURL: URL? = nil
            if let ref = rule.backupFolder {
                if resolveBookmarks {
                    if let resolved = ref.resolve() {
                        tokens.append(resolved)
                        backupURL = resolved.url
                    } else {
                        unresolvedBackups.append(ref.displayPath)
                    }
                } else {
                    backupURL = URL(fileURLWithPath: ref.displayPath)
                }
            }
            compiled.append(CompiledRule(
                fileType: rule.fileType,
                segments: segs,
                backupFolder: backupURL
            ))
        }
        return (compiled, tokens, unresolvedBackups)
    }

    /// Open an NSOpenPanel and set the selected folder as the backup folder
    /// for rule at `index`. Silently no-ops on cancel.
    func pickBackupFolder(forRuleAt index: Int) {
        guard index < rules.count else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose backup folder for \(rules[index].fileType.label) files"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let ref = FolderRef(url: url) else {
            // Unlike the card scan, a backup folder is resolved LATER (at
            // import, possibly after a relaunch), so it must persist as a
            // bookmark — there's no session-only fallback. When macOS refuses
            // to mint one (the macOS 26 volume-root bug), tell the user
            // instead of silently dropping the choice.
            Self.warnBookmarkFailed(url: url, role: "backup folder")
            return
        }
        rules[index].backupFolder = ref
    }

    func clearBackupFolder(forRuleAt index: Int) {
        guard index < rules.count else { return }
        rules[index].backupFolder = nil
    }

    static func makeDefault() -> AppViewModel {
        let vw = VolumeWatcher()
        let cloud = CloudKVStore.shared
        let seq = SequenceStore(cloud: cloud)
        let pre = PresetStore(cloud: cloud)
        let cardAccess = CardAccessStore()
        return AppViewModel(
            volumeWatcher: vw,
            sequenceStore: seq,
            presetStore: pre,
            cardAccessStore: cardAccess,
            deviceWatcher: CameraDeviceWatcher()
        )
    }

    /// Start looking for iPhones and cameras. Called when the window
    /// appears (not from init — tests build view models too).
    func startDeviceDiscovery() {
        deviceWatcher.start()
    }

    // MARK: - Card selection + scan

    func selectVolume(_ v: Volume) {
        // A second click is also an explicit retry. This matters after a
        // transient card/read error and when a card is rapidly remounted at
        // the same `/Volumes/...` path.
        if selectedVolume?.id == v.id && scanning { return }
        reselectOnReturn = nil
        clearDeviceSelection()
        folderSelected = false
        scanProgressCount = nil
        selectedVolume = v
        photos = []
        selectedPaths = []
        destinations = [:]
        scanError = nil
        needsCardAccess = false
        scanTask?.cancel()
        scanGeneration = UUID()
        scanning = false

        // Under the sandbox, reading the card requires a user grant persisted
        // as a security-scoped bookmark. Try a stored grant first; if none
        // resolves, go straight to the system Open panel — which IS the macOS
        // permission grant (Powerbox extends the sandbox only to a path the
        // user picks there). In unsandboxed dev builds there's no stored
        // bookmark and no sandbox, so we scan the raw mount path directly
        // (resolved == nil, sandboxed == false).
        let resolved = cardAccessStore.resolve(forMountPath: v.mountPoint.path)
        if resolved == nil && Sandbox.isActive {
            requestCardAccess(for: v)
            return
        }
        scanning = true
        scan(volume: v, access: resolved)
    }

    /// Present the system Open panel pre-pointed at the card so the user can
    /// grant read access. This single panel is the whole permission step —
    /// there's no sandbox-legal way to grant card access without it, so we
    /// show it directly (no extra confirmation modal in front). On approval
    /// the security-scoped bookmark is persisted (future inserts skip this)
    /// and the scan starts immediately.
    private func requestCardAccess(for v: Volume) {
        // `needsCardAccess` drives the Photos pane's "waiting for permission"
        // text while the panel is up. runModal() blocks the runloop, so open
        // it on the next turn to let SwiftUI settle the selection first.
        needsCardAccess = true
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = v.mountPoint
            panel.message = "Allow Photo Batch Importer to read photos from “\(v.label)”. "
                + "Keep this card selected and click Grant Access."
            panel.prompt = "Grant Access"
            let response = panel.runModal()
            self.needsCardAccess = false
            guard response == .OK, let url = panel.url else {
                // Genuine cancel (Escape / Cancel button): drop back to a
                // neutral state so the card looks unselected rather than
                // stuck "Scanning…".
                guard self.selectedVolume?.id == v.id else { return }
                self.selectedVolume = nil
                self.photos = []
                self.selectedPaths = []
                self.scanning = false
                return
            }
            // The user granted access. `url` is now readable for this session
            // via the Powerbox grant — that's all we need to scan RIGHT NOW.
            //
            // Persisting a security-scoped bookmark (so future inserts skip
            // this panel) is a SEPARATE step, and on macOS 26 it needs the
            // DCIM workaround — see `persistableCardRef`.
            let storedRef = self.persistableCardRef(grantedURL: url, volumeMount: v.mountPoint)
            if let storedRef {
                self.cardAccessStore.store(storedRef, forMountPath: v.mountPoint.path)
            }
            // The volume could have changed while the panel was up; only scan
            // if this card is still the selected one.
            guard self.selectedVolume?.id == v.id else { return }
            self.scanError = nil
            self.scanning = true
            // Scan through the SAME scope we persisted, so this session's photo
            // list matches exactly what a later import (which re-resolves the
            // stored bookmark) can re-open. Resolving the just-stored bookmark
            // catches immediate failures; Tahoe's remount-only failure is
            // avoided separately by preferring DCIM on 26.0–26.1 below.
            // When nothing could be persisted, fall back to the live root grant
            // for this session only.
            let access = storedRef != nil
                ? self.cardAccessStore.resolve(forMountPath: v.mountPoint.path)
                : FolderRef.Resolved(
                    url: url,
                    stale: false,
                    needsStop: url.startAccessingSecurityScopedResource()
                )
            self.scan(volume: v, access: access)
        }
    }

    /// Build the security-scoped bookmark to persist for a card the user just
    /// granted access to at `grantedURL` (currently live via the Open panel's
    /// Powerbox grant).
    ///
    /// Prefers bookmarking the exact folder granted — the card root — which is
    /// what happens on macOS 15 and macOS 26.2+. On macOS 26.0–26.1,
    /// a FAT/exFAT *volume-root* bookmark may fail to mint or may resolve to
    /// `/.nofollow` after remounting. A *subfolder* bookmark still works.
    /// Cameras follow the DCF standard and
    /// write under `DCIM`, so we fall back to scoping DCIM: enough to re-open
    /// every camera photo after a remount without re-prompting.
    ///
    /// Returns nil only when neither can be bookmarked (root bug active AND no
    /// DCIM on the card). The caller then keeps working via the live in-session
    /// grant and re-prompts on the next insert — i.e. no worse than before.
    private func persistableCardRef(grantedURL: URL, volumeMount: URL) -> FolderRef? {
        // A child bookmark can only be minted while the parent scope is live.
        let didStart = grantedURL.startAccessingSecurityScopedResource()
        defer { if didStart { grantedURL.stopAccessingSecurityScopedResource() } }

        let selectedVolumeRoot = CardAccessStore.resolvedURL(grantedURL, matchesStoredPath: volumeMount.path)
        let dcim = Self.dcimFolder(under: grantedURL)

        // On Tahoe 26.0–26.1 a volume-root bookmark may be created and even
        // resolve correctly during this session, then resolve to `/.nofollow`
        // after the card is remounted. Prefer a child bookmark proactively on
        // those releases; Apple fixed the root behavior in macOS 26.2.
        if selectedVolumeRoot, Self.needsTahoeVolumeBookmarkWorkaround(),
           let dcim, let ref = Self.validatedCardRef(url: dcim) {
            return ref
        }

        // Preferred everywhere else: the exact folder granted by the user.
        if let ref = Self.validatedCardRef(url: grantedURL) { return ref }

        // Fallback: the DCF-standard DCIM folder, which bookmarks fine even when
        // the volume root won't on the affected macOS 26 seeds.
        if let dcim, let ref = Self.validatedCardRef(url: dcim) {
            return ref
        }
        return nil
    }

    nonisolated static func needsTahoeVolumeBookmarkWorkaround(
        _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        version.majorVersion == 26 && version.minorVersion < 2
    }

    private static func dcimFolder(under root: URL) -> URL? {
        let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return children?.first { child in
            guard child.lastPathComponent.caseInsensitiveCompare("DCIM") == .orderedSame else { return false }
            return (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private static func validatedCardRef(url: URL) -> FolderRef? {
        guard let ref = FolderRef(url: url),
              let resolved = ref.resolve(requireSecurityScope: true)
        else { return nil }
        defer { resolved.stop() }
        guard CardAccessStore.resolvedURL(resolved.url, matchesStoredPath: url.path),
              CardAccessStore.canEnumerateDirectory(resolved.url)
        else { return nil }
        return ref
    }

    // MARK: - Device selection

    var selectedDevice: CameraDevice? {
        guard let id = selectedDeviceID else { return nil }
        return devices.first(where: { $0.id == id })
    }

    /// The selected device's catalog has loaded (it may still be empty).
    var hasDeviceCatalog: Bool { deviceCatalog != nil }

    /// Name used for `{card.label}`: the card's volume name, the device's,
    /// or the source folder's.
    var sourceLabel: String {
        selectedVolume?.label ?? selectedDevice?.name
            ?? (folderSelected ? sourceFolder?.name : nil) ?? ""
    }

    // MARK: - Folder as source

    /// Open panel for the source folder, then select and scan it.
    func chooseSourceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder to import photos and videos from — for example a copy of a memory card. Subfolders are included."
        if let current = sourceFolder?.url {
            panel.directoryURL = current.deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useSourceFolder(url)
        selectFolder()
    }

    /// Make `url` the source folder (without selecting it) and remember it.
    func useSourceFolder(_ url: URL) {
        let ref = FolderRef(url: url)
        if ref == nil {
            // No lasting bookmark (macOS 26 volume-root bug): keep the Open
            // panel's grant alive for this session instead.
            _ = url.startAccessingSecurityScopedResource()
        }
        sourceFolder = SourceFolder(ref: ref, url: url)
        if let ref, let data = try? JSONEncoder().encode(ref) {
            UserDefaults.standard.set(data, forKey: Self.sourceFolderKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.sourceFolderKey)
        }
    }

    /// Select the source folder and scan it (opening the Open panel if there
    /// isn't one yet). A second click is a re-scan, as with cards.
    func selectFolder() {
        guard let folder = sourceFolder else {
            chooseSourceFolder()
            return
        }
        if folderSelected && scanning { return }
        reselectOnReturn = nil
        scanTask?.cancel()
        clearDeviceSelection()
        selectedVolume = nil
        folderSelected = true
        photos = []
        selectedPaths = []
        destinations = [:]
        scanError = nil
        needsCardAccess = false
        scanning = false
        scanProgressCount = nil

        var access: FolderRef.Resolved? = nil
        if let ref = folder.ref {
            guard let resolved = ref.resolve() else {
                scanError = "“\(folder.name)” isn’t available. Reconnect the drive it’s on, or choose the folder again."
                return
            }
            if resolved.stale, let fresh = FolderRef(url: resolved.url),
               let data = try? JSONEncoder().encode(fresh) {
                UserDefaults.standard.set(data, forKey: Self.sourceFolderKey)
                sourceFolder = SourceFolder(ref: fresh, url: resolved.url)
            }
            access = resolved
        }
        let root = access?.url ?? folder.url
        let excluded = importTargetPaths()
        let generation = UUID()
        scanGeneration = generation
        scanning = true
        scanProgressCount = 0
        scanTask = Task.detached(priority: .userInitiated) { [weak self, access] in
            defer { access?.stop() }
            let found = PhotoScanner.scan(at: root, excluding: excluded) { count in
                Task { @MainActor in
                    guard let self = self, self.scanGeneration == generation else { return }
                    self.scanProgressCount = count
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self = self, self.scanGeneration == generation, self.folderSelected else { return }
                self.photos = found
                self.selectedPaths = Set(found.map { $0.id })
                self.scanning = false
                self.scanProgressCount = nil
            }
        }
    }

    /// The destination and backup folders — never scanned as part of a
    /// source folder, so earlier imports into a folder inside the source
    /// aren't offered again.
    private func importTargetPaths() -> Set<String> {
        var paths: Set<String> = []
        if let d = destination?.displayPath, !d.isEmpty { paths.insert(d) }
        for rule in rules {
            if let b = rule.backupFolder?.displayPath, !b.isEmpty { paths.insert(b) }
        }
        return paths
    }

    func selectDevice(_ d: CameraDevice) {
        // As with cards, a second click is an explicit retry.
        if selectedDeviceID == d.id && scanning { return }
        reselectOnReturn = nil
        scanTask?.cancel()
        clearDeviceSelection()
        selectedVolume = nil
        folderSelected = false
        scanProgressCount = nil
        selectedDeviceID = d.id
        photos = []
        selectedPaths = []
        destinations = [:]
        scanError = nil
        needsCardAccess = false
        let generation = UUID()
        scanGeneration = generation
        scanning = true
        scanTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                let catalog = try await self.deviceWatcher.loadCatalog(deviceID: d.id)
                guard self.scanGeneration == generation, self.selectedDeviceID == d.id else { return }
                self.deviceCatalog = catalog
                self.listedDeviceRevision = self.deviceWatcher.catalogRevision[d.id] ?? 0
                self.photos = catalog.photos
                self.selectedPaths = Set(catalog.photos.map { $0.id })
                self.scanning = false
                self.startDeviceMetadataIfNeeded()
            } catch {
                guard self.scanGeneration == generation, self.selectedDeviceID == d.id else { return }
                self.scanning = false
                self.scanError = error.localizedDescription
            }
        }
    }

    private func clearDeviceSelection() {
        stopDeviceMetadata()
        deviceMetadataFetched = []
        deviceCatalog = nil
        listedDeviceRevision = nil
        selectedDeviceID = nil
    }

    /// Re-list the selected device after its contents changed, keeping what
    /// can be kept: the selection (all stays all; otherwise the rows still
    /// there), and any camera details already read. Waits out an import —
    /// the list isn't swapped under a running copy.
    private func reloadDeviceCatalogIfChanged() {
        guard let id = selectedDeviceID, deviceCatalog != nil, !importing,
              let revision = deviceWatcher.catalogRevision[id], revision != listedDeviceRevision
        else { return }
        Task { @MainActor [weak self] in
            guard let self = self,
                  let catalog = try? await self.deviceWatcher.loadCatalog(deviceID: id),
                  self.selectedDeviceID == id, self.deviceCatalog != nil, !self.importing
            else { return }
            let hadAll = self.selectedPaths.count == self.photos.count
            let known = Dictionary(self.photos.map { ($0.id, $0.meta) }, uniquingKeysWith: { a, _ in a })
            var rows = catalog.photos
            for i in rows.indices where self.deviceMetadataFetched.contains(rows[i].id) {
                if let meta = known[rows[i].id] { rows[i].meta = meta }
            }
            let ids = Set(rows.map { $0.id })
            self.stopDeviceMetadata()
            self.deviceCatalog = catalog
            self.listedDeviceRevision = revision
            self.deviceMetadataFetched.formIntersection(ids)
            self.photos = rows
            self.selectedPaths = hadAll ? ids : self.selectedPaths.intersection(ids)
            self.startDeviceMetadataIfNeeded()
        }
    }

    private func stopDeviceMetadata() {
        deviceMetadataTask?.cancel()
        deviceMetadataTask = nil
        deviceMetadataProgress = nil
    }

    /// True while a device is selected, a template needs camera/lens/
    /// exposure details, and some *selected* row doesn't have them yet.
    /// Blocks import so files aren't named with "unknown" placeholders.
    var awaitingDeviceMetadata: Bool {
        deviceCatalog != nil
            && Self.anyActiveRuleNeedsFullMetadata(rules)
            && selectedPaths.contains { !deviceMetadataFetched.contains($0) }
    }

    /// Read full metadata off the device — selected rows first, so importing
    /// a few of today's photos doesn't wait on the whole camera roll — one
    /// request at a time (more in flight is no faster: ~50 files/s either way
    /// on an iPhone). Merged into `photos` in batches so the Destination
    /// column fills in as it goes. Stops when no template needs it any more;
    /// what was already read is kept.
    private func startDeviceMetadataIfNeeded() {
        guard let catalog = deviceCatalog, Self.anyActiveRuleNeedsFullMetadata(rules) else {
            stopDeviceMetadata()
            return
        }
        guard deviceMetadataTask == nil else { return }
        let fetched = deviceMetadataFetched
        let pendingRows = photos.filter { !fetched.contains($0.id) }
        guard !pendingRows.isEmpty else { return }
        let queue = pendingRows.filter { selectedPaths.contains($0.id) }
            + pendingRows.filter { !selectedPaths.contains($0.id) }
        let total = photos.count
        deviceMetadataProgress = MetadataProgress(done: fetched.count, total: total)
        deviceMetadataTask = Task { @MainActor [weak self] in
            var pending: [String: PhotoMeta] = [:]
            var pendingIDs: [String] = []
            var lastFlush = Date()
            for photo in queue {
                if Task.isCancelled { return }
                if let props = await catalog.metadata(for: photo.path) {
                    pending[photo.id] = DeviceCatalog.merging(props, into: photo.meta)
                }
                pendingIDs.append(photo.id)
                guard let self = self, self.deviceCatalog === catalog, !Task.isCancelled else { return }
                self.deviceMetadataProgress = MetadataProgress(
                    done: self.deviceMetadataFetched.count + pendingIDs.count,
                    total: total
                )
                // Flush often while selected rows are still missing (that's
                // what import waits on), every couple of seconds after.
                let interval: TimeInterval = self.awaitingDeviceMetadata ? 0.5 : 2
                if Date().timeIntervalSince(lastFlush) > interval {
                    self.applyDeviceMetadata(pending, fetched: pendingIDs)
                    pending.removeAll()
                    pendingIDs.removeAll()
                    lastFlush = Date()
                }
            }
            guard let self = self, self.deviceCatalog === catalog else { return }
            self.applyDeviceMetadata(pending, fetched: pendingIDs)
            self.deviceMetadataProgress = nil
            self.deviceMetadataTask = nil
        }
    }

    /// One batched write to `photos` (each write re-plans the Destination
    /// column, so per-file updates would redo that thousands of times).
    private func applyDeviceMetadata(_ metas: [String: PhotoMeta], fetched ids: [String]) {
        if !metas.isEmpty {
            var updated = photos
            for i in updated.indices {
                if let m = metas[updated[i].id] { updated[i].meta = m }
            }
            photos = updated
        }
        deviceMetadataFetched.formUnion(ids)
    }

    /// Scan `volume`, holding the security-scoped access token (if any) alive
    /// for the duration so sandboxed reads succeed, then releasing it.
    private func scan(volume v: Volume, access: FolderRef.Resolved?) {
        let mount = v.mountPoint
        // Walk from the exact folder we hold scope for. Normally that's the
        // card root. On macOS 26.0–26.1 the persisted grant is the card's DCIM
        // subfolder (root bookmarks fail on FAT/exFAT — see persistableCardRef),
        // and the sandbox only lets us enumerate inside the scoped folder, so
        // scanning `mount` there would return nothing. DCIM is where the DCF
        // standard puts camera photos, so this still finds them all.
        let scanRoot = access?.url ?? mount
        let generation = UUID()
        scanGeneration = generation
        scanTask = Task.detached(priority: .userInitiated) { [weak self, access] in
            defer { access?.stop() }
            let found = PhotoScanner.scan(at: scanRoot)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self = self else { return }
                guard self.scanGeneration == generation else { return }
                guard self.selectedVolume?.mountPoint == mount else { return }
                self.photos = found
                self.selectedPaths = Set(found.map { $0.id })
                self.scanning = false
            }
        }
    }

    // MARK: - Destination preview

    private func recomputeDestinations() {
        destinationsTask?.cancel()
        if photos.isEmpty || !rulesValid {
            destinations = [:]
            return
        }
        let selected = photos.filter { selectedPaths.contains($0.id) }
        guard !selected.isEmpty else {
            destinations = [:]
            return
        }
        let (rulesCopy, _, _) = compiledRules(resolveBookmarks: false)
        guard !rulesCopy.isEmpty else {
            destinations = [:]
            return
        }
        // For the preview we only need path-string output, not actual I/O;
        // skip the security scope dance and use the display path or an
        // empty URL placeholder. Real file writes below go through
        // `resolve()` + `startAccessing…`.
        let destPath = destination?.displayPath ?? ""
        let destURL = destPath.isEmpty ? URL(fileURLWithPath: "") : URL(fileURLWithPath: destPath)
        let cardLabel = sourceLabel
        let seqStart = sequenceStore.nextStart()
        destinationsTask = Task.detached(priority: .utility) { [weak self] in
            let plan = ImportEngine.plan(
                photos: selected,
                rules: rulesCopy,
                destination: destURL,
                cardLabel: cardLabel,
                seqStart: seqStart
            )
            let prefix = destURL.path
            var map: [String: String] = [:]
            map.reserveCapacity(plan.items.count)
            for item in plan.items {
                var rel = item.dst.path
                if !prefix.isEmpty, rel.hasPrefix(prefix) {
                    rel = String(rel.dropFirst(prefix.count))
                    if rel.hasPrefix("/") { rel.removeFirst() }
                }
                for companion in item.companions {
                    let name = ImportEngine.companionDestination(for: item.dst, companion: companion).lastPathComponent
                    rel += " + " + name
                }
                map[item.src.path] = rel
            }
            await MainActor.run {
                self?.destinations = map
            }
        }
    }

    // MARK: - Destination picker

    func pickDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose destination folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let ref = FolderRef(url: url) else {
            // Destination is resolved at import time (see startImport), so it
            // must persist as a bookmark — no session-only fallback. Surface
            // the macOS 26 volume-root bookmark failure rather than silently
            // leaving the destination unset.
            Self.warnBookmarkFailed(url: url, role: "destination folder")
            return
        }
        destination = ref
    }

    /// Explain, via a modal alert, that macOS refused to create a persistent
    /// security-scoped bookmark for `url`. Hit primarily on macOS 26 when a
    /// *volume root* is chosen (Apple FB20186406); choosing a normal subfolder
    /// on the same volume works. Kept generic so both folder pickers share it.
    private static func warnBookmarkFailed(url: URL, role: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn’t save access to this \(role)"
        alert.informativeText = """
        macOS wouldn’t grant Photo Batch Importer lasting access to “\(url.lastPathComponent)”. \
        This usually happens when the top level of a disk is chosen on macOS 26. \
        Please pick a folder inside the disk instead (you can make a new one in the dialog).
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Presets

    func applyPreset(_ p: Preset) {
        // Preserve each file-type's current backup folder across a preset
        // switch. The preset itself doesn't carry backup folders (they're
        // device-local, stored in the UI-level TemplateRule) so without
        // this, picking a preset would wipe your configured backups.
        var existingBackupsByType: [FileType: FolderRef] = [:]
        for r in rules {
            if let bf = r.backupFolder, existingBackupsByType[r.fileType] == nil {
                existingBackupsByType[r.fileType] = bf
            }
        }

        var loaded: [TemplateRule] = p.rules.map { pr in
            TemplateRule(
                fileType: pr.fileType,
                template: pr.template,
                backupFolder: existingBackupsByType[pr.fileType]
            )
        }
        while loaded.count < 3 {
            loaded.append(TemplateRule(fileType: .all, template: ""))
        }
        rules = Array(loaded.prefix(3))
        // Destination + options are NOT part of a preset any more; leave
        // them as the user had them.
    }

    func onPresetPick(_ id: String) {
        guard let p = presetStore.presets.first(where: { $0.id == id }) else {
            return
        }
        applyPreset(p)
        activePresetID = id
    }

    func openPresetSaveNew() {
        let seed: String
        if let active = activePreset {
            seed = "\(active.name) copy"
        } else {
            seed = ""
        }
        presetSaveSheet = PresetSaveSheetState(name: seed, mode: .new)
    }

    func openPresetUpdate() {
        guard let active = activePreset else { return }
        presetSaveSheet = PresetSaveSheetState(name: active.name, mode: .overwrite)
    }

    var activePreset: Preset? {
        guard let id = activePresetID else { return nil }
        return presetStore.presets.first(where: { $0.id == id })
    }

    func commitPresetSave() {
        guard let sheet = presetSaveSheet else { return }
        let name = sheet.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        // Resolve the target id. In .overwrite (rename) mode we always
        // target the active preset. In .new mode we'd normally create a
        // fresh row, but if a preset already exists with the same name
        // (case-insensitive), overwrite it in place — otherwise the user
        // ends up with two separate entries that share a label.
        let id: String
        if sheet.mode == .overwrite {
            id = activePreset?.id ?? ""
        } else if let dup = presetStore.presets.first(where: {
            $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) {
            id = dup.id
        } else {
            id = ""
        }
        // A preset is a snapshot of the three template rules only — just
        // fileType + template. Backup folders, destination, and options
        // are all stored elsewhere so switching presets doesn't disturb
        // them.
        let presetRules = rules.map { r in
            PresetRule(fileType: r.fileType, template: r.template)
        }
        let preset = Preset(id: id, name: name, rules: presetRules)
        let saved = presetStore.upsert(preset)
        activePresetID = saved.id
        presetSaveSheet = nil
    }

    func confirmPresetDelete(_ p: Preset) {
        presetDeleteConfirm = p
    }

    func commitPresetDelete() {
        guard let p = presetDeleteConfirm else { return }
        _ = presetStore.remove(id: p.id)
        presetDeleteConfirm = nil
        // Maintain the invariant that at least one preset always exists
        // and an active one is always selected (we removed the "no preset"
        // fallback option from the picker).
        if presetStore.presets.isEmpty {
            _ = presetStore.seedBuiltInPresetsIfEmpty(Self.builtInPresets)
        }
        if let nextSelected = presetStore.presets.first {
            activePresetID = nextSelected.id
            applyPreset(nextSelected)
        }
    }

    // MARK: - Template chip insertion

    /// Insert `token` at the cursor inside whichever rule row last had
    /// focus. If nothing has been focused yet, falls back to row 0.
    func insertToken(_ token: String) {
        let idx = (0..<rules.count).contains(focusedRuleIndex) ? focusedRuleIndex : 0
        guard idx < rules.count else { return }
        let current = rules[idx].template
        let nsText = current as NSString
        let sel = ruleSelections[idx] ?? NSRange(location: nsText.length, length: 0)
        let clampedStart = min(sel.location, nsText.length)
        let clampedLen = max(0, min(sel.length, nsText.length - clampedStart))
        let range = NSRange(location: clampedStart, length: clampedLen)
        let replaced = nsText.replacingCharacters(in: range, with: token)
        rules[idx].template = replaced
        ruleSelections[idx] = NSRange(
            location: clampedStart + (token as NSString).length,
            length: 0
        )
    }

    // MARK: - Eject

    func doEject(mountPoint: URL) {
        let key = mountPoint.path
        ejectingMounts.insert(key)
        ejectErrors.removeValue(forKey: key)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try Eject.eject(mountPoint: mountPoint)
                await MainActor.run { self?.ejectingMounts.remove(key) }
            } catch {
                await MainActor.run {
                    self?.ejectErrors[key] = error.localizedDescription
                    self?.ejectingMounts.remove(key)
                }
            }
        }
    }

    func clearEjectErrors() {
        if !ejectErrors.isEmpty { ejectErrors = [:] }
    }

    // MARK: - Import

    var selectedPhotos: [PhotoFile] {
        photos.filter { selectedPaths.contains($0.id) }
    }

    var canImport: Bool {
        (selectedVolume != nil || deviceCatalog != nil || (folderSelected && sourceFolder != nil)) &&
            destination != nil &&
            rulesValid &&
            !importing &&
            !awaitingDeviceMetadata &&
            !selectedPhotos.isEmpty
    }

    func startImport() {
        guard let destRef = destination else { return }
        // Exactly one source is selected: a card, or a device whose catalog
        // has loaded.
        let volume = selectedVolume
        let device = volume == nil ? deviceCatalog : nil
        let folder = volume == nil && device == nil && folderSelected ? sourceFolder : nil
        guard volume != nil || device != nil || folder != nil else { return }
        let selected = selectedPhotos
        guard !selected.isEmpty else { return }

        // Resolve the destination bookmark upfront. If it can't resolve,
        // the user has a stale folder (moved / deleted / device-mismatch
        // from iCloud). Surface and bail.
        guard let destResolved = destRef.resolve() else {
            scanError = "Destination folder is no longer accessible — please re-select it."
            return
        }
        let dest = destResolved.url

        importResult = nil
        deleteResult = nil
        deleteConfirm = nil
        preflightError = nil
        phaseMessage = nil
        ejectErrors = [:]
        eligibleSources = []

        // Preflight
        let required: Int64 = selected.reduce(into: 0) { $0 &+= $1.totalBytes }
        do {
            let pf = try PreflightService.check(destination: dest, requiredBytes: required)
            if !pf.ok {
                destResolved.stop()
                preflightError = pf
                return
            }
        } catch {
            destResolved.stop()
            scanError = error.localizedDescription
            return
        }

        importing = true
        progress = nil
        let (compiled, scopeTokens, unresolvedBackups) = compiledRules(resolveBookmarks: true)
        guard unresolvedBackups.isEmpty else {
            scopeTokens.forEach { $0.stop() }
            destResolved.stop()
            importing = false
            scanError = "Backup folder is no longer accessible — please re-select it: \(unresolvedBackups[0])"
            return
        }
        guard !compiled.isEmpty else {
            destResolved.stop()
            importing = false
            return
        }

        // Deleting from and ejecting a device aren't supported: on an
        // iPhone a delete removes the whole Photos item (Live Photo video,
        // edits, and with iCloud Photos on, every copy everywhere).
        runOptions = RunOptions(
            verify: verify,
            deleteAfter: deleteAfter && volume != nil,
            autoEject: autoEject && volume != nil,
            volumeMount: volume?.mountPoint
        )

        let seqStart = sequenceStore.nextStart()
        let options = ImportOptions(
            collisionPolicy: collisionPolicy,
            verify: verify,
            hashAlgorithm: hashAlgorithm
        )
        let cardLabel = sourceLabel
        let source: ImportSource = device?.importSource ?? FileImportSource()

        // Hold the card's (or source folder's) security scope for the whole
        // import so reading the source files succeeds under the sandbox. nil
        // in dev builds, for devices (no file-system grant needed), and for a
        // session-only folder, whose Open-panel grant is already live.
        let cardAccess = volume.flatMap { cardAccessStore.resolve(forMountPath: $0.mountPoint.path) }
        guard cardAccess != nil || !Sandbox.isActive || volume == nil else {
            scopeTokens.forEach { $0.stop() }
            destResolved.stop()
            importing = false
            scanError = "Card access expired — click the card again and grant access before importing."
            return
        }
        let folderAccess = folder?.ref?.resolve()
        guard folder?.ref == nil || folderAccess != nil else {
            scopeTokens.forEach { $0.stop() }
            destResolved.stop()
            importing = false
            scanError = "“\(folder?.name ?? "The folder")” isn’t available any more. Reconnect the drive it’s on, or choose the folder again."
            return
        }
        let sourceAccess = cardAccess ?? folderAccess

        // Selected rows already have their details (import waits for that);
        // reading the rest of the roll now would compete with the copy for
        // the same USB link. Resumed when the import finishes.
        stopDeviceMetadata()

        // Capture the scope tokens in the closure so they stay alive for
        // the whole two-phase import; they auto-stop on deinit at the end.
        let heldTokens = [destResolved] + scopeTokens
        Task.detached(priority: .userInitiated) { [weak self, heldTokens, sourceAccess] in
            defer { sourceAccess?.stop() }
            defer {
                // Deinit the tokens on this thread once the task returns.
                // Wrapping in a block keeps the array alive until here.
                _ = heldTokens.count
            }
            let plan = ImportEngine.plan(
                photos: selected,
                rules: compiled,
                destination: dest,
                cardLabel: cardLabel,
                seqStart: seqStart
            )
            let hasBackup = plan.items.contains(where: { $0.backupDst != nil })

            if let last = plan.items.last {
                await MainActor.run {
                    self?.sequenceStore.commit(highestUsed: last.seq)
                    self?.totalItemsPlanned = plan.items.count
                    self?.totalBytesPlanned = plan.totalBytes
                    self?.currentPhase = .primary
                }
            }

            // Phase 1: primary.
            var primaryEligible: Set<URL> = []
            let primaryResult = ImportEngine.executePrimary(plan: plan, options: options, source: source) { progress in
                if progress.outcome.isEligibleForDelete {
                    primaryEligible.insert(progress.currentSrc)
                }
                let snapshot = progress
                Task { @MainActor in
                    self?.progress = snapshot
                }
            }

            await MainActor.run {
                self?.importResult = TwoPhaseResult(primary: primaryResult, backup: nil)
                if hasBackup {
                    self?.phaseMessage = "Completed copying to primary folder. You can use them while backup is in progress."
                }
                playCompletionChime()
            }

            // Phase 2: backup (re-reads source, not primary).
            var backupEligible: Set<URL> = []
            if hasBackup {
                await MainActor.run {
                    self?.currentPhase = .backup
                    // Reset totals for the backup phase so the progress bar
                    // tracks just this phase.
                    let backupItems = plan.items.filter { $0.backupDst != nil }
                    self?.totalItemsPlanned = backupItems.count
                    self?.totalBytesPlanned = backupItems.reduce(Int64(0)) { $0 &+ $1.totalBytes }
                    self?.progress = nil
                }
                let backupResult = ImportEngine.executeBackup(plan: plan, options: options, source: source) { progress in
                    if progress.outcome.isEligibleForDelete {
                        backupEligible.insert(progress.currentSrc)
                    }
                    let snapshot = progress
                    Task { @MainActor in
                        self?.progress = snapshot
                    }
                }
                await MainActor.run {
                    self?.importResult = TwoPhaseResult(primary: primaryResult, backup: backupResult)
                    playCompletionChime()
                }
            }

            // Finalize: delete-confirm + auto-eject only AFTER all copying
            // (including backup) is done, so the SD card stays mounted
            // through both phases.
            await MainActor.run {
                guard let self = self else { return }
                let localEligible = Self.deleteEligibleSources(
                    plan: plan,
                    primaryEligible: primaryEligible,
                    backupEligible: backupEligible
                )
                self.importing = false
                self.currentPhase = nil
                self.phaseMessage = "All done."
                self.eligibleSources = localEligible
                self.startDeviceMetadataIfNeeded()
                self.reloadDeviceCatalogIfChanged()
                self.supportPromptDue = self.importResult?.isFullySuccessful == true
                if let opts = self.runOptions, let mount = opts.volumeMount {
                    if opts.deleteAfter && !localEligible.isEmpty {
                        self.deleteConfirm = DeleteConfirmState(
                            paths: localEligible,
                            verified: opts.verify,
                            volumeMount: mount
                        )
                    } else if opts.autoEject {
                        self.doEject(mountPoint: mount)
                    }
                }
                // With delete-after on, the delete-confirm sheet is up; the
                // prompt waits until the user answers it (confirm/cancelDelete).
                if self.deleteConfirm == nil {
                    self.maybeShowSupportPrompt()
                }
            }
        }
    }

    // MARK: - Support prompt

    /// Once per marketing version: a new release (1.0.9 → 1.0.10) asks again;
    /// another TestFlight build of the same version doesn't.
    nonisolated static func shouldShowSupportPrompt(lastShownVersion: String?, currentVersion: String) -> Bool {
        lastShownVersion != currentVersion
    }

    /// Set when the latest import finished with no failures; consumed by
    /// `maybeShowSupportPrompt()` once no other sheet is in the way.
    private var supportPromptDue = false

    private func maybeShowSupportPrompt() {
        guard supportPromptDue else { return }
        supportPromptDue = false
        let defaults = UserDefaults.standard
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        guard Self.shouldShowSupportPrompt(
            lastShownVersion: defaults.string(forKey: Self.supportPromptVersionKey),
            currentVersion: version
        ) else { return }
        defaults.set(version, forKey: Self.supportPromptVersionKey)
        // Short delay so a just-dismissed sheet (delete confirm) finishes
        // animating out before this one is presented.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.showSupportPrompt = true
        }
    }

    // MARK: - Post-import delete

    /// Source files safe to delete after an import: copied (or found
    /// identical) in the primary phase and, when their rule has a backup
    /// folder, in the backup phase too. Companions (a Live Photo's video, an
    /// `.AAE`) are judged on their own outcome, with their photo's backup
    /// requirement, so a card isn't left holding stray sidecars.
    nonisolated static func deleteEligibleSources(
        plan: ImportPlan,
        primaryEligible: Set<URL>,
        backupEligible: Set<URL>
    ) -> [URL] {
        plan.items.flatMap { item -> [URL] in
            let needsBackup = item.backupDst != nil
            return ([item.src] + item.companions.map { $0.path }).filter { src in
                primaryEligible.contains(src) && (!needsBackup || backupEligible.contains(src))
            }
        }
    }

    func confirmDelete() {
        guard let state = deleteConfirm else { return }
        let paths = state.paths
        let mount = state.volumeMount
        deleteConfirm = nil
        maybeShowSupportPrompt()
        // Hold the card's security scope (if sandboxed) so deleting source
        // files off the card succeeds. nil in dev builds.
        let cardAccess = cardAccessStore.resolve(forMountPath: mount.path)
        Task.detached(priority: .userInitiated) { [weak self, cardAccess] in
            defer { cardAccess?.stop() }
            let r = Deletion.deleteSources(paths)
            await MainActor.run {
                self?.deleteResult = r
                if self?.runOptions?.autoEject == true {
                    self?.doEject(mountPoint: mount)
                }
            }
        }
    }

    func cancelDelete() {
        let mount = deleteConfirm?.volumeMount
        deleteConfirm = nil
        maybeShowSupportPrompt()
        if let mount = mount, runOptions?.autoEject == true {
            doEject(mountPoint: mount)
        }
    }
}
