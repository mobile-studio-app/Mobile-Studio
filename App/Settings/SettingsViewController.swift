import UIKit
import UniformTypeIdentifiers

/// One page of Settings (SettingsRootViewController lists them): its sections of rows.
final class SettingsViewController: UITableViewController {
    enum Page: CaseIterable {
        case general, ai, running, sourceControl, advanced, about

        var title: String {
            switch self {
            case .general: return "General"
            case .ai: return "AI"
            case .running: return "Running"
            case .sourceControl: return "Source Control"
            case .advanced: return "Advanced"
            case .about: return "About"
            }
        }

        /// An SF Symbol for the list of pages.
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .ai: return "sparkles"
            case .running: return "play.circle"
            case .sourceControl: return "arrow.triangle.branch"
            case .advanced: return "wrench.and.screwdriver"
            case .about: return "info.circle"
            }
        }

        fileprivate var sections: [Section] {
            switch self {
            case .general: return [.editor, .suggestions]
            case .ai: return [.chat, .ai, .aiMerge, .cloud, .contextCache]
            case .running: return [.run, .programs]
            case .sourceControl: return [.account]
            case .advanced: return [.files, .diagnostics, .developer]
            case .about: return [.lease, .about]
            }
        }

        /// The settings on this page, for Settings' search.
        var searchTerms: [String] {
            switch self {
            case .general: return ["Color Theme", "File Icon Theme", "Icons", "Font Size", "Indent Width", "Tab Size", "Word Wrap", "Auto Save", "Format on Save", "Code Suggestions", "Completion"]
            case .ai: return ["AI Suggestions", "Apple Intelligence", "Nano", "Light", "Standard", "Smart", "Models", "Download Models", "Qwen", "LFM", "Liquid",
                              "Download over Mobile Data", "AI Merge Conflicts", "Chat", "Agent", "Context Cache", "Memory", "Storage", "Cloud Models", "API Key", "Anthropic", "Claude",
                              "OpenAI", "OpenRouter", "Ollama", "LM Studio"]
            case .running: return ["LuaJIT JIT Compiler", "Running Games", "Programs from Extensions", "Signing Certificate"]
            case .sourceControl: return ["GitHub", "Sign in", "Smart Commit"]
            case .advanced: return ["settings.json", "keybindings.json", "Keyboard Shortcuts", "Diagnostics", "Crash Reports", "Logs", "Test Automation", "Pairing Code", "Developer"]
            case .about: return ["Keep Installed", "Renew", "Expires", "Expiry", "Pairing File", "LocalDevVPN", "Apple ID", "Update to Latest Build", "Other Apps", "Playport", "Install IPA", "Version", "Check for Updates", "What's New", "Runtimes", "Device Memory", "Licences"]
            }
        }
    }

    fileprivate enum Section: Int, CaseIterable {
        case editor, suggestions, ai, aiMerge, chat, cloud, contextCache, run, programs, account, files, diagnostics, developer, lease, about
    }

    /// Keep Installed's rows.
    private enum LeaseRow: Int, CaseIterable {
        case expires, appleID, pairing, renew, update, otherApps, automatic
    }

    /// Posted to open a settings file (userInfo "path") in the editor.
    static let openFileRequest = Notification.Name("DuoCodeOpenSettingsFile")

    private enum EditorRow: Int, CaseIterable {
        case theme, iconTheme, fontSize, tabSize, wordWrap, autoSave, formatOnSave
    }

    /// AI Suggestions' rows: Off, then each tier's code model.
    private var aiChoices: [AIModelChoice] { [.off] + AITier.allCases.map(\.codeChoice) }
    /// The merge conflict model's rows; nil is "Same as AI Suggestions".
    private var mergeChoices: [AIModelChoice?] { [nil] + aiChoices.map { Optional($0) } }
    /// Chat's rows: each tier's chat model (cloud models are their own section).
    private var chatChoices: [AIModelChoice] { AITier.allCases.map(\.chatChoice) }
    private let settings = AppSettings.shared
    private let page: Page
    private let sections: [Section]

    init(page: Page) {
        self.page = page
        sections = page.sections
        super.init(style: .insetGrouped)
    }

    /// Where a section is on this page (nil: it's on another page).
    private func index(_ section: Section) -> Int? { sections.firstIndex(of: section) }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = page.title
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(doneTapped))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Cell")
        NotificationCenter.default.addObserver(self, selector: #selector(modelsChanged),
                                               name: ModelDownloadManager.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(automationChanged),
                                               name: AutomationServer.didChange, object: nil)
        if index(.contextCache) != nil { refreshCacheUsage() }
        if index(.lease) != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(leaseChanged), name: LeaseService.didChange, object: nil)
            LeaseService.shared.adoptDroppedPairingFile()
        }
    }

    @objc private func leaseChanged() {
        guard let section = index(.lease) else { return }
        tableView.reloadSections(IndexSet(integer: section), with: .none)
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    /// Progress updates name their model, so only its rows are redrawn. A finished download can add
    /// rows (the model joins the lists it fits), and then the lists are rebuilt.
    @objc private func modelsChanged(_ note: Notification) {
        guard let model = note.userInfo?["model"] as? AIModelChoice, aiRowCountsMatch() else { return reloadAIRows() }
        var rows: [IndexPath] = []
        for (section, choices) in aiLists() {
            if let row = choices.firstIndex(of: model) { rows.append(IndexPath(row: row, section: section)) }
        }
        tableView.reconfigureRows(at: rows)
    }

    /// The model lists on this page: each one's section and its choices, by row.
    private func aiLists() -> [(Int, [AIModelChoice?])] {
        var lists: [(Int, [AIModelChoice?])] = []
        if let section = index(.ai) { lists.append((section, aiChoices.map { Optional($0) })) }
        if let section = index(.aiMerge) { lists.append((section, mergeChoices)) }
        if let section = index(.chat) { lists.append((section, chatChoices.map { Optional($0) })) }
        if let section = index(.cloud) { lists.append((section, CloudProvider.allCases.map { Optional($0.choice) })) }
        return lists
    }

    private func aiRowCountsMatch() -> Bool {
        aiLists().allSatisfy { section, choices in
            tableView.numberOfRows(inSection: section) == choices.count + (sections[section] == .ai ? 1 : 0)
        }
    }

    @objc private func automationChanged() {
        if let section = index(.developer) { tableView.reloadSections(IndexSet(integer: section), with: .none) }
    }

    /// The model lists, whose checkmarks, download states and rows depend on each other.
    private func reloadAIRows() {
        let lists = IndexSet(aiLists().map { $0.0 })
        if !lists.isEmpty { tableView.reloadSections(lists, with: .none) }
    }

    private var cellularRow: Int { aiChoices.count }

    // MARK: - Table

    override func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .editor: return EditorRow.allCases.count
        case .suggestions: return 1
        case .ai: return aiChoices.count + 1
        case .aiMerge: return mergeChoices.count
        case .chat: return chatChoices.count
        case .cloud: return CloudProvider.allCases.count
        case .contextCache: return 2
        case .run: return 1
        case .programs: return 1
        case .account: return 2
        case .files: return 3
        case .diagnostics: return 1
        case .developer: return settings.testAutomation ? 3 : 1
        case .lease: return LeaseRow.allCases.count
        case .about: return 5
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .editor: return "Editor"
        case .suggestions: return "Code Completion"
        case .ai: return "AI Suggestions"
        case .aiMerge: return "AI Merge Conflicts"
        case .chat: return "Chat"
        case .cloud: return "Cloud Models"
        case .contextCache: return "Context Cache"
        case .run: return "Running Games"
        case .programs: return "Programs from Extensions"
        case .account: return "Source Control"
        case .files: return "Settings Files"
        case .diagnostics: return "Diagnostics"
        case .developer: return "Developer"
        case .lease: return "Keep Installed"
        case .about: return "About"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .editor:
            return nil
        case .suggestions:
            return "Completions, function signatures and enum values from Mobile Studio's built-in LÖVE and Lua knowledge. Works on every phone, offline."
        case .ai:
            return """
                AI suggestions appear as grey text at the end of a line. Tap them or press Tab to accept, keep typing to ignore. \
                Each tier uses a code model made for finishing code: Light is Qwen2.5-Coder 1.5B, Standard 3B (Qwen Research \
                License), Smart 7B. Models download from Hugging Face, over Wi-Fi only unless Download over Mobile Data is on, \
                and never while Low Data Mode is on. A local model is unloaded while a game runs and reloads afterwards.
                """
        case .aiMerge:
            return """
                The tier "Resolve for me" uses in the merge conflict editor. A bigger one merges better. If it's \
                different from AI Suggestions', the suggestions model is unloaded while it works, so they don't both \
                fill the phone's memory.
                """
        case .chat:
            return """
                The tier the Chat panel (⌃⌘I) answers with. Nano is Apple Intelligence: it answers questions about your code. \
                Light, Standard and Smart are agents, which read, change and run your project: Light is LFM3 1.7B \
                (LFM Open License), Standard Qwen3.5 4B, Smart Qwen3.5 9B. A tier downloads when you pick it; swipe to \
                delete one. Everything runs on this device, unless you pick a cloud model (below). Chat's settings (⋯ in \
                the panel) turn on Think, subagents and more where the tier can.
                """
        case .cloud:
            return """
                Optional, and off until you add a key. A cloud model runs on its provider's servers with your own \
                API key, which is kept in this device's Keychain. Unlike the models above, everything you send in \
                Chat, and every file the agent reads, goes to that provider, under its terms and pricing. \
                A Custom Server can be Ollama or LM Studio on your own network (its address ends in /v1).
                """
        case .contextCache:
            return """
                Storage the Chat agent uses as slow context. Its long-term memory: notes it keeps about each project, \
                and conversations and long results set aside when they leave its context, which it searches and \
                loads back. And what a model has read for a conversation, so going back to it (after a subagent, \
                another chat, a game, or iOS closing the app) doesn't mean reading it all again. When it's full, the \
                least recently used model states go first, then set-aside text, then notes.
                """
        case .run:
            if #available(iOS 26.0, *) {
                return "On iOS 26 and later, LuaJIT's compiler needs support Mobile Studio doesn't have yet, so games use LuaJIT's interpreter, even with a JIT enabler."
            }
            return RuntimeHost.jitAvailable
                ? "The JIT compiler is available because Mobile Studio was started with a JIT enabler."
                : "LuaJIT's compiler only works when Mobile Studio is started with a JIT enabler (such as StikDebug). Without one, games use the interpreter."
        case .programs:
            return """
                Some extensions come with macOS programs, such as language servers and linters. Mobile Studio can run them \
                when it signs them with the certificate it was installed with: in Plume Impactor, choose Settings > \
                Export P12, save the file to this iPhone, then import it here. Experimental: a program that crashes \
                closes Mobile Studio.
                """
        case .files:
            return "VS Code's settings files. settings.json has these settings and extensions' under VS Code's names; a project's .vscode/settings.json overrides them for that project."
        case .account:
            return "Smart Commit commits all your changes when nothing is staged, instead of asking first."
        case .diagnostics:
            return """
                A text file to attach to a bug report: the app and device, a few settings, your extensions, \
                recent crash reports, the program console and the extension host's log. It has no keys, \
                tokens or project files, and goes only where you share it.
                """
        case .developer:
            let state = settings.testAutomation && !AutomationServer.shared.isRunning ? " It's starting, or Wi-Fi is off." : ""
            return """
                Lets a computer on the same Wi-Fi control Mobile Studio for automated testing: screenshots, taps, typing \
                and reading state (see tools/duo.py). Only requests with the pairing code are accepted; tap the code \
                to change it. Turn this off when you're done.\(state)
                """
        case .lease:
            var text = """
                Renews Mobile Studio's 7-day lease and installs new builds without a computer. Set up once: sign in \
                with the Apple ID you sideloaded it with, and import a remote pairing (RPPairing) file made on a \
                computer. Each time, turn on LocalDevVPN (from the App Store). Renew Automatically renews when under \
                3 days are left, when you open Mobile Studio (or in the background while LocalDevVPN stays on), and \
                reminds you before it runs out. Updating also needs the certificate in Running › Programs from Extensions. \
                Other Apps does the same for other apps sideloaded with this Apple ID.
                """
            if let outcome = LeaseService.shared.lastOutcome { text += "\n\nLast: \(outcome)" }
            return text
        case .about:
            return "Icons are VS Code's Codicons by Microsoft, licensed under CC BY 4.0."
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "Cell", for: indexPath)
        // Kept so a redraw with the same accessory reuses it instead of swapping in a new view.
        let previousAccessory = cell.accessoryView
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default
        cell.isUserInteractionEnabled = true
        var content = UIListContentConfiguration.valueCell()

        switch sections[indexPath.section] {
        case .editor:
            configureEditorRow(EditorRow(rawValue: indexPath.row)!, cell: cell, content: &content)
        case .suggestions:
            content.text = "Code Suggestions"
            cell.accessoryView = makeSwitch(settings.codeSuggestions) { [weak self] in self?.settings.codeSuggestions = $0 }
            cell.selectionStyle = .none
        case .ai where indexPath.row == cellularRow:
            content.text = "Download over Mobile Data"
            cell.accessoryView = makeSwitch(settings.downloadOverCellular) { [weak self] in self?.settings.downloadOverCellular = $0 }
            cell.selectionStyle = .none
        case .ai:
            content = UIListContentConfiguration.subtitleCell()
            let choice = aiChoices[indexPath.row]
            configureAIRow(choice, selected: settings.aiModel == choice, forMerge: false, cell: cell, content: &content,
                           previousAccessory: previousAccessory)
        case .chat:
            content = UIListContentConfiguration.subtitleCell()
            let choice = chatChoices[indexPath.row]
            configureAIRow(choice, selected: settings.chatModel == choice, forMerge: false, cell: cell, content: &content,
                           previousAccessory: previousAccessory)
        case .cloud:
            content = UIListContentConfiguration.subtitleCell()
            let provider = CloudProvider.allCases[indexPath.row]
            content.text = provider.name
            content.secondaryText = provider.isConfigured ? "\(provider.model) · set up · sends your code to \(provider.name)" : provider.detail
            content.secondaryTextProperties.color = .secondaryLabel
            if settings.chatModel == provider.choice {
                cell.accessoryType = .checkmark
            } else if !provider.isConfigured {
                cell.accessoryView = accessoryLabel("Set Up", color: .tintColor, reusing: previousAccessory)
            }
        case .contextCache where indexPath.row == 0:
            content.text = "Storage Limit"
            content.secondaryText = ByteCountFormatter.string(fromByteCount: settings.contextCacheLimit, countStyle: .file)
            cell.accessoryType = .disclosureIndicator
        case .contextCache:
            content.text = "Clear Context Cache"
            content.textProperties.color = .systemRed
            content.secondaryText = cacheUsage.map { "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) used" } ?? ""
        case .aiMerge:
            content = UIListContentConfiguration.subtitleCell()
            if let choice = mergeChoices[indexPath.row] {
                configureAIRow(choice, selected: settings.aiMergeModel == choice, forMerge: true, cell: cell, content: &content,
                               previousAccessory: previousAccessory)
            } else {
                content.text = "Same as AI Suggestions"
                content.secondaryText = Self.name(of: settings.aiModel)
                content.secondaryTextProperties.color = .secondaryLabel
                cell.accessoryType = settings.aiMergeModel == nil ? .checkmark : .none
            }
        case .run:
            content.text = "LuaJIT JIT Compiler"
            cell.accessoryView = makeSwitch(settings.useJIT) { [weak self] in self?.settings.useJIT = $0 }
            cell.selectionStyle = .none
        case .programs:
            content.text = "Signing Certificate"
            if let team = SigningCertificate.team {
                content.secondaryText = "Team \(team)"
            } else {
                content.secondaryText = SigningCertificate.wasLost ? "Import Again…" : "Import…"
                content.secondaryTextProperties.color = .tintColor
            }
        case .files:
            content.text = ["Open User Settings (JSON)", "Open Keyboard Shortcuts (JSON)", "Open Workspace Settings (JSON)"][indexPath.row]
            content.secondaryText = ["settings.json", "keybindings.json", ".vscode/settings.json"][indexPath.row]
            content.textProperties.color = .tintColor
        case .account where indexPath.row == 1:
            content.text = "Smart Commit"
            cell.accessoryView = makeSwitch(settings.smartCommit) { [weak self] in self?.settings.smartCommit = $0 }
            cell.selectionStyle = .none
        case .account:
            if GitAccountManager.shared.isSignedIn, let user = GitAccountManager.shared.currentUser {
                content.text = "@\(user.login)"
                content.secondaryText = "Sign Out"
                content.secondaryTextProperties.color = .systemRed
            } else {
                content.text = "Sign in to GitHub"
                content.textProperties.color = .tintColor
            }
        case .diagnostics:
            content.text = "Export Diagnostics…"
            content.textProperties.color = .tintColor
        case .developer:
            cell.selectionStyle = .none
            switch indexPath.row {
            case 0:
                content.text = "Test Automation over Wi-Fi"
                cell.accessoryView = makeSwitch(settings.testAutomation) { [weak self] on in
                    self?.settings.testAutomation = on
                    if let section = self?.index(.developer) { self?.tableView.reloadSections(IndexSet(integer: section), with: .automatic) }
                }
            case 1:
                content.text = "Address"
                content.secondaryText = AutomationServer.shared.address ?? "No Wi-Fi"
            default:
                content.text = "Pairing Code"
                content.secondaryText = AutomationServer.shared.token
                cell.selectionStyle = .default
            }
        case .lease:
            configureLeaseRow(LeaseRow(rawValue: indexPath.row)!, cell: cell, content: &content)
        case .about:
            cell.selectionStyle = .none
            switch indexPath.row {
            case 0:
                let info = Bundle.main.infoDictionary
                content.text = "Mobile Studio"
                content.secondaryText = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
            case 1:
                content.text = "Check for Updates"
                content.textProperties.color = .tintColor
                content.secondaryText = updateStatus
                cell.selectionStyle = .default
            case 2:
                content.text = "What's New in \(UpdateChecker.currentVersion)"
                content.textProperties.color = .tintColor
                cell.selectionStyle = .default
            case 3:
                content = UIListContentConfiguration.subtitleCell()
                content.secondaryTextProperties.color = .secondaryLabel
                content.text = "Runtimes"
                content.secondaryText = RuntimeManager.shared.selectableRuntimes.filter(\.isAvailable)
                    .map(\.manifest.displayName).joined(separator: ", ")
            default:
                content.text = "Device Memory"
                content.secondaryText = ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)
            }
        }
        cell.contentConfiguration = content
        return cell
    }

    private func configureEditorRow(_ row: EditorRow, cell: UITableViewCell, content: inout UIListContentConfiguration) {
        cell.selectionStyle = .none
        switch row {
        case .theme:
            content.text = "Color Theme"
            cell.accessoryView = makeThemeButton()
        case .iconTheme:
            content.text = "File Icon Theme"
            cell.accessoryView = makeIconThemeButton()
        case .fontSize:
            content.text = "Font Size"
            content.secondaryText = "\(settings.fontSize) pt"
            let stepper = UIStepper()
            stepper.minimumValue = 9
            stepper.maximumValue = 24
            stepper.value = Double(settings.fontSize)
            stepper.addAction(UIAction { [weak self] action in
                guard let self, let stepper = action.sender as? UIStepper else { return }
                self.settings.fontSize = Int(stepper.value)
                if let section = self.index(.editor) { self.tableView.reconfigureRows(at: [IndexPath(row: EditorRow.fontSize.rawValue, section: section)]) }
            }, for: .valueChanged)
            cell.accessoryView = stepper
        case .tabSize:
            content.text = "Indent Width"
            let sizes = [2, 4, 8]
            let control = UISegmentedControl(items: sizes.map { "\($0)" })
            control.selectedSegmentIndex = sizes.firstIndex(of: settings.tabSize) ?? 1
            control.addAction(UIAction { [weak self] action in
                guard let control = action.sender as? UISegmentedControl else { return }
                self?.settings.tabSize = sizes[control.selectedSegmentIndex]
            }, for: .valueChanged)
            cell.accessoryView = control
        case .wordWrap:
            content.text = "Word Wrap"
            cell.accessoryView = makeSwitch(settings.wordWrap) { [weak self] in self?.settings.wordWrap = $0 }
        case .autoSave:
            content.text = "Auto Save"
            cell.accessoryView = makeSwitch(settings.autoSave) { [weak self] in self?.settings.autoSave = $0 }
        case .formatOnSave:
            content.text = "Format on Save"
            cell.accessoryView = makeSwitch(settings.formatOnSave) { [weak self] in self?.settings.formatOnSave = $0 }
        }
    }

    private static func name(of choice: AIModelChoice) -> String {
        if choice == .off { return "Off" }
        if let tier = AITier.of(choice) { return tier.name }
        return AIModelCatalog.model(for: choice)?.name ?? choice.rawValue
    }

    private func configureAIRow(_ choice: AIModelChoice, selected: Bool, forMerge: Bool, cell: UITableViewCell,
                                content: inout UIListContentConfiguration, previousAccessory: UIView?) {
        cell.accessoryType = selected ? .checkmark : .none
        content.secondaryTextProperties.color = .secondaryLabel
        var enabled = true

        switch choice {
        case .off:
            content.text = "Off"
            content.secondaryText = forMerge ? "Resolve conflicts with the editor's buttons" : "Code Suggestions only"
        case .appleIntelligence:
            content.text = AITier.nano.name
            if let reason = AppleIntelligenceEngine.unavailableReason {
                content.secondaryText = "Apple Intelligence · \(reason)"
                enabled = selected   // still let you switch away from it
            } else {
                content.secondaryText = "Apple Intelligence · \(AITier.nano.summary.lowercased())"
            }
        default:
            guard let model = AIModelCatalog.model(for: choice) else {
                content.text = choice.rawValue
                content.secondaryText = "No longer available"
                break
            }
            // The tier's name; its model, size and state beneath.
            content.text = model.tier?.name ?? model.name
            let about = model.tier.map { "\(model.name) · \($0.summary)" } ?? model.detail
            if !model.isSupported {
                content.secondaryText = "\(model.name) · \(model.requirementText)"
                enabled = selected
            } else {
                switch ModelDownloadManager.shared.state(for: model) {
                case .notDownloaded:
                    content.secondaryText = "\(about) · \(model.sizeText) download"
                    cell.accessoryView = accessoryLabel("Get", color: .tintColor, reusing: previousAccessory)
                case .downloading(let progress):
                    let percent = Int(progress * 100)
                    let status = ModelDownloadManager.shared.waitingReason.map { "\($0) (\(percent)%)" } ?? "Downloading \(percent)%"
                    content.secondaryText = "\(model.name) · \(status) · tap to cancel"
                    if !selected {
                        let spinner = previousAccessory as? UIActivityIndicatorView ?? UIActivityIndicatorView(style: .medium)
                        spinner.startAnimating()
                        cell.accessoryView = spinner
                    }
                case .verifying:
                    content.secondaryText = "\(model.name) · Checking download…"
                case .downloaded:
                    content.secondaryText = "\(about) · \(model.sizeText) · swipe to delete"
                case .failed(let message):
                    content.secondaryText = "\(model.name) · \(message)"
                    content.secondaryTextProperties.color = .systemRed
                    cell.accessoryView = accessoryLabel("Retry", color: .tintColor, reusing: previousAccessory)
                }
            }
        }
        content.textProperties.color = enabled ? .label : .tertiaryLabel
        cell.isUserInteractionEnabled = enabled
    }

    // MARK: - Selection

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .ai where indexPath.row < aiChoices.count:
            selectAI(aiChoices[indexPath.row]) { [weak self] choice in self?.settings.aiModel = choice }
        case .chat:
            selectAI(chatChoices[indexPath.row]) { [weak self] choice in self?.settings.chatModel = choice }
        case .cloud:
            setUpCloud(CloudProvider.allCases[indexPath.row], at: indexPath)
        case .contextCache where indexPath.row == 0:
            pickCacheLimit(at: indexPath)
        case .contextCache:
            clearCache(at: indexPath)
        case .aiMerge:
            if let choice = mergeChoices[indexPath.row] {
                selectAI(choice) { [weak self] picked in self?.settings.aiMergeModel = picked }
            } else {
                settings.aiMergeModel = nil
                reloadAIRows()
            }
        case .programs:
            certificateTapped()
        case .files:
            let commands = ["workbench.action.openSettingsJson", "workbench.action.openGlobalKeybindingsFile", "workbench.action.openWorkspaceSettingsFile"]
            NotificationCenter.default.post(name: Self.openFileRequest, object: nil, userInfo: ["command": commands[indexPath.row]])
            dismiss(animated: true)
        case .account where indexPath.row == 0:
            accountTapped()
        case .developer where indexPath.row == 2:
            AutomationServer.shared.resetToken()
        case .diagnostics:
            let share = UIActivityViewController(activityItems: [Diagnostics.shared.report()], applicationActivities: nil)
            if let cell = tableView.cellForRow(at: indexPath) {
                share.popoverPresentationController?.sourceView = cell
                share.popoverPresentationController?.sourceRect = cell.bounds
            }
            present(share, animated: true)
        case .lease:
            leaseTapped(LeaseRow(rawValue: indexPath.row)!, at: indexPath)
        case .about where indexPath.row == 1:
            checkForUpdates(at: indexPath)
        case .about where indexPath.row == 2:
            updateStatus = "Loading…"
            UpdateChecker.shared.fetch(tag: "v" + UpdateChecker.currentVersion) { [weak self] release in
                guard let self else { return }
                self.updateStatus = nil
                if let release {
                    self.present(WhatsNewViewController(release: release, isUpdate: false), animated: true)
                } else {
                    self.showMessage("What's New", "The release notes couldn't be loaded. They're at github.com/\(UpdateChecker.repository)/releases.")
                }
            }
        default:
            break
        }
    }

    // MARK: - Context cache

    /// The context cache's size, once it's been measured.
    private var cacheUsage: Int64?

    private func refreshCacheUsage() {
        ContextCache.shared.usage { [weak self] bytes in
            guard let self, let section = self.index(.contextCache) else { return }
            self.cacheUsage = bytes
            self.tableView.reconfigureRows(at: [IndexPath(row: 1, section: section)])
        }
    }

    private func pickCacheLimit(at indexPath: IndexPath) {
        let sheet = UIAlertController(title: "Context Cache Limit", message: "The most storage the agent's memory and saved model states may take.",
                                      preferredStyle: .actionSheet)
        for limit in ContextCache.limits {
            let name = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file) + (limit == ContextCache.defaultLimit ? " (default)" : "")
            sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                guard let self else { return }
                self.settings.contextCacheLimit = limit
                ContextCache.shared.limitChanged()
                self.tableView.reconfigureRows(at: [indexPath])
                // Going down may have deleted some.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshCacheUsage() }
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let cell = tableView.cellForRow(at: indexPath) {
            sheet.popoverPresentationController?.sourceView = cell
            sheet.popoverPresentationController?.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func clearCache(at indexPath: IndexPath) {
        let alert = UIAlertController(title: "Clear Context Cache?",
                                      message: "The agent forgets its notes about your projects and what it set aside, and models read conversations again from the start.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            ContextCache.shared.clear { self?.refreshCacheUsage() }
        })
        present(alert, animated: true)
    }

    // MARK: - Signing certificate

    private func certificateTapped() {
        guard let team = SigningCertificate.team else { return pickCertificate() }
        let sheet = UIAlertController(title: "Signing Certificate", message: "Team \(team)", preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Import Another…", style: .default) { [weak self] _ in self?.pickCertificate() })
        sheet.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
            SigningCertificate.remove()
            self?.reloadCertificateRow()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let section = index(.programs), let cell = tableView.cellForRow(at: IndexPath(row: 0, section: section)) {
            sheet.popoverPresentationController?.sourceView = cell
            sheet.popoverPresentationController?.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func pickCertificate() {
        let types = [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx"), UTType.data].compactMap { $0 }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    /// Plume Impactor's exports have no password, so that's tried first.
    fileprivate func importCertificate(_ data: Data, password: String? = nil) {
        do {
            try SigningCertificate.importCertificate(data, password: password ?? "")
            reloadCertificateRow()
        } catch {
            let wrongPassword = error.localizedDescription.contains("password")
            if wrongPassword || password == nil && error.localizedDescription.contains("couldn't be read") {
                let alert = UIAlertController(title: "Certificate Password",
                                              message: password == nil ? "Enter the password the certificate was exported with." : "That password didn't work.",
                                              preferredStyle: .alert)
                alert.addTextField { $0.isSecureTextEntry = true; $0.placeholder = "Password" }
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                alert.addAction(UIAlertAction(title: "Import", style: .default) { [weak self, weak alert] _ in
                    self?.importCertificate(data, password: alert?.textFields?.first?.text ?? "")
                })
                present(alert, animated: true)
                return
            }
            let alert = UIAlertController(title: "Couldn't Import", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        }
    }

    // MARK: - Keep Installed

    private func configureLeaseRow(_ row: LeaseRow, cell: UITableViewCell, content: inout UIListContentConfiguration) {
        let lease = LeaseService.shared
        let busy = lease.activity != nil
        switch row {
        case .expires:
            cell.selectionStyle = .none
            content.text = "Expires"
            if let expiry = lease.expiry {
                let days = expiry.timeIntervalSinceNow / 86400
                content.secondaryText = LeaseService.dateText(expiry)
                content.secondaryTextProperties.color = days < 1 ? .systemRed : days < 3 ? .systemOrange : .secondaryLabel
            } else {
                content.secondaryText = lease.isSideloaded ? "Unknown" : "Doesn't expire"
            }
        case .appleID:
            content.text = "Apple ID"
            if lease.account == nil, let step = lease.activity {
                content.secondaryText = step
            } else {
                content.secondaryText = lease.account?.email ?? "Sign In…"
                if lease.account == nil { content.secondaryTextProperties.color = .tintColor }
            }
        case .pairing:
            content.text = "Pairing File"
            content.secondaryText = lease.hasPairingFile ? "Imported" : "Import…"
            if !lease.hasPairingFile { content.secondaryTextProperties.color = .tintColor }
        case .renew:
            content.text = "Renew Now"
            content.textProperties.color = busy ? .secondaryLabel : .tintColor
            content.secondaryText = lease.activity
        case .update:
            content.text = "Update to Latest Build"
            content.textProperties.color = busy ? .secondaryLabel : .tintColor
            content.secondaryText = leaseUpdateStatus
        case .otherApps:
            content.text = "Other Apps"
            let count = OtherApps.shared.apps.count
            content.secondaryText = count == 0 ? nil : "\(count)"
            cell.accessoryType = .disclosureIndicator
        case .automatic:
            content.text = "Renew Automatically"
            cell.selectionStyle = .none
            cell.accessoryView = makeSwitch(lease.autoRenew) { on in
                lease.autoRenew = on
                if on { lease.requestReminderPermission(); lease.scheduleBackgroundRenewal() }
            }
        }
    }

    /// Under Update to Latest Build: download and install progress, or what the check found.
    private var leaseUpdateStatus: String? {
        didSet { leaseChanged() }
    }

    private var pickingPairingFile = false

    private func leaseTapped(_ row: LeaseRow, at indexPath: IndexPath) {
        let lease = LeaseService.shared
        guard lease.activity == nil || row == .expires || row == .automatic || row == .otherApps else { return }
        switch row {
        case .expires, .automatic:
            break
        case .otherApps:
            navigationController?.pushViewController(OtherAppsViewController(), animated: true)
        case .appleID:
            if let account = lease.account {
                let alert = UIAlertController(title: "Sign Out?", message: "\(account.email) won't be used to renew Mobile Studio any more.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                alert.addAction(UIAlertAction(title: "Sign Out", style: .destructive) { _ in lease.signOut() })
                present(alert, animated: true)
            } else {
                signInToApple()
            }
        case .pairing:
            if lease.hasPairingFile {
                let sheet = UIAlertController(title: "Pairing File", message: nil, preferredStyle: .actionSheet)
                sheet.addAction(UIAlertAction(title: "Import Another…", style: .default) { [weak self] _ in self?.pickPairingFile() })
                sheet.addAction(UIAlertAction(title: "Remove", style: .destructive) { _ in lease.removePairingFile() })
                sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                if let cell = tableView.cellForRow(at: indexPath) {
                    sheet.popoverPresentationController?.sourceView = cell
                    sheet.popoverPresentationController?.sourceRect = cell.bounds
                }
                present(sheet, animated: true)
            } else {
                pickPairingFile()
            }
        case .renew:
            lease.renew { [weak self] result in
                switch result {
                case .success(let date):
                    self?.showMessage("Renewed", "Mobile Studio now runs until \(LeaseService.dateText(date)).")
                case .failure(let error):
                    self?.showMessage("Couldn't Renew", error.message)
                }
            }
        case .update:
            leaseUpdateStatus = "Checking…"
            lease.latestBuild { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    self.leaseUpdateStatus = nil
                    self.showMessage("Couldn't Check", error.message)
                case .success(let build):
                    self.leaseUpdateStatus = lease.isCurrent(build) ? "Up to date" : nil
                    self.offerUpdate(build)
                }
            }
        }
    }

    private func offerUpdate(_ build: LeaseService.Build) {
        let current = LeaseService.shared.isCurrent(build)
        let message = (current ? "This is the newest build: " : "The newest build: ")
            + "\(build.title) (\(LeaseService.dateText(build.date))). It downloads first; then Mobile Studio asks you to turn on LocalDevVPN, "
            + "and closes to install it. Open it again afterwards."
        let alert = UIAlertController(title: current ? "Up to Date" : "Update Mobile Studio?", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: current ? "OK" : "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: current ? "Reinstall" : "Install", style: .default) { [weak self] _ in
            self?.installUpdate(build)
        })
        present(alert, animated: true)
    }

    /// Downloads and installs `build`; when it's downloaded but LocalDevVPN is off, asks for it and
    /// installs the downloaded build when asked again.
    private func installUpdate(_ build: LeaseService.Build) {
        LeaseService.shared.update(to: build, progress: { [weak self] stage, fraction in
            self?.leaseUpdateStatus = "\(stage) \(Int(fraction * 100))%"
        }, completion: { [weak self] result in
            guard let self else { return }
            self.leaseUpdateStatus = nil
            guard case .failure(let error) = result else { return }
            if error.needsTunnel {
                let alert = UIAlertController(title: "Downloaded", message: error.message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Later", style: .cancel))
                alert.addAction(UIAlertAction(title: "Install", style: .default) { [weak self] _ in self?.installUpdate(build) })
                return self.present(alert, animated: true)
            }
            guard SigningCertificate.stored() == nil else { return self.showMessage("Couldn't Update", error.message) }
            // No certificate: import it from here.
            let alert = UIAlertController(title: "Couldn't Update", message: error.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Import Certificate…", style: .default) { [weak self] _ in self?.pickCertificate() })
            self.present(alert, animated: true)
        })
    }

    private func signInToApple() {
        let alert = UIAlertController(title: "Apple ID", message: "The Apple ID you sideloaded Mobile Studio with. Only Apple's sign-in tokens are kept, on this iPhone; the password isn't.", preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "Email"; $0.keyboardType = .emailAddress; $0.textContentType = .username; $0.autocapitalizationType = .none }
        alert.addTextField { $0.placeholder = "Password"; $0.isSecureTextEntry = true; $0.textContentType = .password }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Sign In", style: .default) { [weak self, weak alert] _ in
            let email = alert?.textFields?[0].text?.trimmingCharacters(in: .whitespaces) ?? ""
            let password = alert?.textFields?[1].text ?? ""
            guard !email.isEmpty, !password.isEmpty else { return }
            LeaseService.shared.signIn(email: email, password: password, askCode: { method, phones in
                self?.askTwoFactorCode(method: method, phones: phones)
            }, completion: { result in
                switch result {
                case .success:
                    LeaseService.shared.requestReminderPermission()
                    LeaseService.shared.scheduleBackgroundRenewal()
                case .failure(let error):
                    self?.showMessage("Couldn't Sign In", error.message)
                }
            })
        })
        present(alert, animated: true)
    }

    /// Called off the main thread while signing in: shows a prompt and waits for the code.
    private func askTwoFactorCode(method: String, phones: [(id: Int, number: String)]) -> String? {
        let answered = DispatchSemaphore(value: 0)
        var answer: String?
        DispatchQueue.main.async { [weak self] in
            guard let self else { answered.signal(); return }
            let message = method == "sms" ? "Enter the code texted to your phone." : "Enter the code shown on your trusted devices (this iPhone may show it too)."
            let alert = UIAlertController(title: "Verification Code", message: message, preferredStyle: .alert)
            alert.addTextField { $0.placeholder = "123456"; $0.keyboardType = .numberPad; $0.textContentType = .oneTimeCode }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answered.signal() })
            if let phone = phones.first {
                alert.addAction(UIAlertAction(title: method == "sms" ? "Text Me Again" : "Text \(phone.number) Instead", style: .default) { _ in
                    answer = "sms:\(phone.id)"
                    answered.signal()
                })
            }
            alert.addAction(UIAlertAction(title: "Verify", style: .default) { [weak alert] _ in
                answer = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces)
                answered.signal()
            })
            (self.presentedViewController ?? self).present(alert, animated: true)
        }
        answered.wait()
        return answer
    }

    private func pickPairingFile() {
        pickingPairingFile = true
        let types = [UTType(filenameExtension: "plist"), UTType(filenameExtension: "mobiledevicepairing"), UTType.data].compactMap { $0 }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    /// A picked file: a pairing file (a plist) or a certificate (a .p12), told apart by what's in
    /// it, so a picker that closed without saying (swiped away) can't leave the next pick as the
    /// wrong kind.
    fileprivate func importPicked(_ data: Data) {
        pickingPairingFile = false
        let isPlist = data.starts(with: Data("bplist".utf8))
            || String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).hasPrefix("<?xml")
        guard isPlist else { return importCertificate(data) }
        do {
            try LeaseService.shared.importPairingFile(data)
        } catch {
            showMessage("Couldn't Import", (error as? LeaseError)?.message ?? error.localizedDescription)
        }
    }

    // MARK: - Updates

    /// Under Check for Updates: what the last check found.
    private var updateStatus: String? {
        didSet {
            if let section = index(.about) { tableView.reconfigureRows(at: [IndexPath(row: 1, section: section)]) }
        }
    }

    private func checkForUpdates(at indexPath: IndexPath) {
        updateStatus = "Checking…"
        UpdateChecker.shared.fetch(tag: nil) { [weak self] release in
            guard let self else { return }
            guard let release else { self.updateStatus = "Couldn't reach GitHub"; return }
            if UpdateChecker.isNewer(release.version, than: UpdateChecker.currentVersion) {
                self.updateStatus = "\(release.version) is available"
                UpdateChecker.shared.offer(release, from: self)
            } else {
                self.updateStatus = "Mobile Studio is up to date"
            }
        }
    }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func reloadCertificateRow() {
        if let section = index(.programs) { tableView.reloadSections(IndexSet(integer: section), with: .none) }
    }

    /// Sets up a cloud model: its key, model and (for a custom server) address.
    private func setUpCloud(_ provider: CloudProvider, at indexPath: IndexPath) {
        let alert = UIAlertController(title: provider.name, message: """
            \(provider.detail). Chat sends your messages and the files the agent reads to \(provider.name). \
            The key is kept in this device's Keychain.
            """, preferredStyle: .alert)
        if provider == .custom {
            alert.addTextField { field in
                field.placeholder = "Address, like http://192.168.1.20:11434/v1"
                field.text = provider.baseURL
                field.keyboardType = .URL
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
            }
        }
        alert.addTextField { field in
            field.placeholder = provider.modelPlaceholder
            field.text = provider.model
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addTextField { field in
            field.placeholder = provider.needsKey ? "API key" : "API key (if the server needs one)"
            field.text = provider.apiKey
            field.isSecureTextEntry = true
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        let save = { [weak self, weak alert] (use: Bool) in
            guard let self, let fields = alert?.textFields else { return }
            let values = fields.map { ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            if provider == .custom { provider.baseURL = values[0] }
            provider.model = values[values.count - 2]
            provider.apiKey = values[values.count - 1]
            if use && provider.isConfigured { self.settings.chatModel = provider.choice }
            self.reloadAIRows()
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if provider.isConfigured {
            alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak self] _ in
                guard let self else { return }
                if self.settings.chatModel == provider.choice { self.settings.chatModel = .appleIntelligence }
                if self.settings.subagentModel == provider.choice { self.settings.subagentModel = nil }
                provider.forget()
                self.reloadAIRows()
            })
        }
        alert.addAction(UIAlertAction(title: "Save", style: .default) { _ in save(false) })
        alert.addAction(UIAlertAction(title: "Save and Use for Chat", style: .default) { _ in save(true) })
        present(alert, animated: true)
    }

    /// Picks `choice` with `apply`, downloading it first if needed.
    private func selectAI(_ choice: AIModelChoice, apply: @escaping (AIModelChoice) -> Void) {
        let setAIModel = { [weak self] (choice: AIModelChoice) in
            apply(choice)
            self?.reloadAIRows()
        }
        guard let model = AIModelCatalog.model(for: choice) else {
            if choice == .appleIntelligence, AppleIntelligenceEngine.unavailableReason != nil { return }
            setAIModel(choice)
            return
        }
        guard model.isSupported else { return }
        switch ModelDownloadManager.shared.state(for: model) {
        case .downloaded:
            setAIModel(choice)
        case .downloading:
            let alert = UIAlertController(title: "Cancel Download?", message: "\(model.name) hasn't finished downloading.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Keep Downloading", style: .cancel))
            alert.addAction(UIAlertAction(title: "Cancel Download", style: .destructive) { _ in
                ModelDownloadManager.shared.cancel(model)
            })
            present(alert, animated: true)
        case .verifying:
            break
        case .notDownloaded, .failed:
            var message = "\(model.detail) is \(model.sizeText) (\(model.license)). It downloads in the background from Hugging Face."
            if let waiting = ModelDownloadManager.shared.waitingReason {
                message += waiting == "Waiting for Wi-Fi"
                    ? "\n\nYou're on mobile data, so it'll start when you join Wi-Fi. To use mobile data, turn on Download over Mobile Data."
                    : "\n\nIt won't start yet: \(waiting.lowercased())."
            }
            let alert = UIAlertController(title: "Download \(model.name)?", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Download", style: .default) { _ in
                ModelDownloadManager.shared.download(model)
                setAIModel(choice)
            })
            present(alert, animated: true)
        }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let choice: AIModelChoice?
        switch sections[indexPath.section] {
        case .ai where indexPath.row < aiChoices.count: choice = aiChoices[indexPath.row]
        case .aiMerge: choice = mergeChoices[indexPath.row]
        case .chat: choice = chatChoices[indexPath.row]
        default: choice = nil
        }
        guard let choice, let model = AIModelCatalog.model(for: choice), model.isDownloaded else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            guard let self else { return done(false) }
            if self.settings.aiModel == model.choice { self.settings.aiModel = .off }
            if self.settings.aiMergeModel == model.choice { self.settings.aiMergeModel = nil }
            if self.settings.chatModel == model.choice { self.settings.chatModel = .appleIntelligence }
            AICompletionService.shared.unload()
            AIChatService.shared.unload()
            ModelDownloadManager.shared.delete(model)
            self.reloadAIRows()
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }

    private func accountTapped() {
        let accountRow = IndexPath(row: 0, section: index(.account) ?? 0)
        if GitAccountManager.shared.isSignedIn {
            let alert = UIAlertController(title: "Sign Out of GitHub?", message: "You'll need to sign in again to clone private repositories or sync.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Sign Out", style: .destructive) { [weak self] _ in
                GitAccountManager.shared.signOut()
                self?.tableView.reconfigureRows(at: [accountRow])
            })
            present(alert, animated: true)
        } else {
            GitHubSignInViewController.present(from: self) { [weak self] _ in
                self?.tableView.reconfigureRows(at: [accountRow])
            }
        }
    }

    // MARK: - Controls

    private func makeSwitch(_ isOn: Bool, onChange: @escaping (Bool) -> Void) -> UISwitch {
        let toggle = UISwitch()
        toggle.isOn = isOn
        toggle.addAction(UIAction { action in
            if let toggle = action.sender as? UISwitch { onChange(toggle.isOn) }
        }, for: .valueChanged)
        return toggle
    }

    private func makeThemeButton() -> UIButton {
        let current = settings.editorTheme
        let button = UIButton(configuration: .plain())
        button.configuration?.title = EditorThemeCatalog.name(of: current)
        button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 0)
        // Built when opened, so newly installed extensions' themes are there; grouped by extension.
        button.menu = UIMenu(children: [AutomationMenus.deferred { [weak self] done in
            guard let self else { return done([]) }
            let current = self.settings.editorTheme
            let action = { (theme: EditorThemeCatalog.Theme) in
                UIAction(title: theme.name, state: theme.id == current ? .on : .off) { [weak self] _ in
                    self?.settings.editorTheme = theme.id
                    if let section = self?.index(.editor) { self?.tableView.reconfigureRows(at: [IndexPath(row: EditorRow.theme.rawValue, section: section)]) }
                }
            }
            var groups: [UIMenuElement] = [UIMenu(title: "Mobile Studio", options: .displayInline, children: EditorThemeCatalog.builtIn.map(action))]
            for ext in ExtensionManager.shared.installed where ext.enabled {
                let themes = EditorThemeCatalog.themes(of: ext.id)
                if !themes.isEmpty { groups.append(UIMenu(title: ext.displayName, options: .displayInline, children: themes.map(action))) }
            }
            done(groups)
        }])
        button.showsMenuAsPrimaryAction = true
        button.sizeToFit()
        return button
    }

    /// None (the built-in icons) and the icon themes installed extensions offer.
    private func makeIconThemeButton() -> UIButton {
        let button = UIButton(configuration: .plain())
        button.configuration?.title = FileIconTheme.shared.label(of: settings.fileIconTheme)
        button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 0)
        button.menu = UIMenu(children: [AutomationMenus.deferred { [weak self] done in
            guard let self else { return done([]) }
            let current = self.settings.fileIconTheme
            let choices = [("", "None")] + FileIconTheme.shared.options.map { ($0.id, $0.label) }
            done(choices.map { id, label in
                UIAction(title: label, state: id == current ? .on : .off) { [weak self] _ in
                    self?.settings.fileIconTheme = id
                    if let section = self?.index(.editor) { self?.tableView.reconfigureRows(at: [IndexPath(row: EditorRow.iconTheme.rawValue, section: section)]) }
                }
            })
        }])
        button.showsMenuAsPrimaryAction = true
        button.sizeToFit()
        return button
    }

    private func accessoryLabel(_ text: String, color: UIColor, reusing previous: UIView? = nil) -> UILabel {
        if let label = previous as? UILabel, label.text == text { return label }
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = color
        label.sizeToFit()
        return label
    }
}

extension SettingsViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, let data = try? Data(contentsOf: url) else { pickingPairingFile = false; return }
        importPicked(data)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickingPairingFile = false
    }
}
