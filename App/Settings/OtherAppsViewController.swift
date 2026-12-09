import UIKit
import UniformTypeIdentifiers

/// Settings › About › Keep Installed › Other Apps: the other apps sideloaded with the same Apple
/// ID, to renew and update (OtherApps).
final class OtherAppsViewController: UITableViewController, UIDocumentPickerDelegate {
    private var service: OtherApps { .shared }
    /// What the last look at the phone found, under the list.
    private var status: String?
    /// The app a picked .ipa replaces (nil: installed as a new app).
    private var pickingFor: OtherApps.App?

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Other Apps"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: OtherApps.didChange, object: nil)
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        refresh()
    }

    @objc private func reload() { tableView.reloadData() }

    @objc private func refresh() {
        status = "Looking at the phone…"
        reload()
        service.refresh { [weak self] result in
            guard let self else { return }
            self.refreshControl?.endRefreshing()
            switch result {
            case .success(let apps): self.status = apps.isEmpty ? "No other apps sideloaded with this Apple ID were found." : nil
            case .failure(let error): self.status = error.message
            }
            self.reload()
        }
    }

    // MARK: - Table

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? service.apps.count : 2
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "Sideloaded with This Apple ID" : "Install"
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if section == 0 { return status }
        return """
            Renews other apps' 7-day profiles (by themselves too, with Renew Automatically) and installs new builds \
            of them, signed with your certificate, from an .ipa in Files or a GitHub repository's Actions builds \
            (signed in to GitHub in Source Control for private ones). Needs LocalDevVPN on, like Keep Installed. \
            A free Apple ID can have 3 sideloaded apps at once (Mobile Studio is one) and make 10 app IDs a week.

            Launch with JIT starts the app under the phone's debugger so it can compile code as it runs \
            (Java Minecraft in Amethyst, emulators). The first time, it downloads and installs Apple's developer \
            tools. On iOS 26 and later the app asks Mobile Studio for memory while it runs, so Mobile Studio \
            stays connected in the background (playing silence) until the app says it's done.
            """
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        cell.accessoryType = .none
        if indexPath.section == 0 {
            let app = service.apps[indexPath.row]
            content.text = app.name
            var details: [String] = []
            if !app.version.isEmpty { details.append(app.version) }
            if let busy = jitStatus[app.bundleId] ?? service.activity[app.bundleId] {
                details.append(busy)
                content.secondaryTextProperties.color = .secondaryLabel
            } else if let expires = app.expires {
                let days = expires.timeIntervalSinceNow / 86400
                details.append(days < 0 ? "Expired" : "Expires \(LeaseService.dateText(expires))")
                content.secondaryTextProperties.color = days < 1 ? .systemRed : days < 3 ? .systemOrange : .secondaryLabel
            }
            if let repository = app.repository { details.append(repository) }
            content.secondaryText = details.joined(separator: " · ")
            cell.accessoryType = .disclosureIndicator
        } else {
            content = UIListContentConfiguration.valueCell()
            content.text = indexPath.row == 0 ? "Install an .ipa…" : "Install from GitHub…"
            content.textProperties.color = .tintColor
            if indexPath.row == 0 { content.secondaryText = service.activity[""] }
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let cell = tableView.cellForRow(at: indexPath)
        if indexPath.section == 1 {
            guard service.activity[""] == nil else { return }
            return indexPath.row == 0 ? pickIPA(for: nil) : askRepository(for: nil)
        }
        let app = service.apps[indexPath.row]
        guard service.activity[app.bundleId] == nil, jitStatus[app.bundleId] == nil else { return }
        let sheet = UIAlertController(title: app.name, message: app.bundleId, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Launch with JIT", style: .default) { [weak self] _ in self?.launchWithJIT(app) })
        sheet.addAction(UIAlertAction(title: "Renew Now", style: .default) { [weak self] _ in self?.renew(app) })
        if let repository = app.repository {
            sheet.addAction(UIAlertAction(title: "Update from \(repository)", style: .default) { [weak self] _ in self?.checkGitHub(repository, for: app) })
        }
        sheet.addAction(UIAlertAction(title: app.repository == nil ? "Update from GitHub…" : "Change GitHub Repository…", style: .default) { [weak self] _ in
            self?.askRepository(for: app)
        })
        sheet.addAction(UIAlertAction(title: "Update from an .ipa…", style: .default) { [weak self] _ in self?.pickIPA(for: app) })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = cell
        sheet.popoverPresentationController?.sourceRect = cell?.bounds ?? .zero
        present(sheet, animated: true)
    }

    // MARK: - Actions

    private func renew(_ app: OtherApps.App) {
        service.renew(app) { [weak self] result in
            switch result {
            case .success(let date): self?.showMessage("Renewed", "\(app.name) now runs until \(LeaseService.dateText(date)).")
            case .failure(let error): self?.showMessage("Couldn't Renew", error.message)
            }
        }
    }

    /// Status under the app while it's launched with JIT (not kept: the session ends with it).
    private var jitStatus: [String: String] = [:] { didSet { reload() } }

    private func launchWithJIT(_ app: OtherApps.App) {
        jitStatus[app.bundleId] = "Starting…"
        JITLauncher.shared.launch(app.bundleId, progress: { [weak self] text in
            self?.jitStatus[app.bundleId] = text
        }, completion: { [weak self] result in
            self?.jitStatus[app.bundleId] = nil
            if case .failure(let error) = result { self?.showMessage("Couldn't Launch with JIT", error.message) }
        })
    }

    private func pickIPA(for app: OtherApps.App?) {
        pickingFor = app
        let types = [UTType(filenameExtension: "ipa"), UTType.zip, UTType.data].compactMap { $0 }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let app = pickingFor
        pickingFor = nil
        install(file: url, replacing: app)
    }

    private func install(file: URL, replacing app: OtherApps.App?) {
        service.install(file, replacing: app, progress: { _ in }) { [weak self] result in
            self?.installed(result, replacing: app, retry: { self?.install(file: file, replacing: app) })
        }
    }

    private func installed(_ result: Result<String, LeaseError>, replacing app: OtherApps.App?, retry: @escaping () -> Void) {
        switch result {
        case .success:
            showMessage("Installed", app.map { "\($0.name) is updated." } ?? "The app is installed. Find it on your Home Screen.")
            refresh()
        case .failure(let error) where error.needsTunnel:
            // Downloaded (or picked) and kept: install it once LocalDevVPN is on.
            let alert = UIAlertController(title: "Turn On LocalDevVPN", message: "The app is ready to install. Turn on LocalDevVPN, then tap Install.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Later", style: .cancel))
            alert.addAction(UIAlertAction(title: "Install", style: .default) { _ in retry() })
            (presentedViewController ?? self).present(alert, animated: true)
        case .failure(let error):
            showMessage(app == nil ? "Couldn't Install" : "Couldn't Update", error.message)
        }
    }

    /// Asks which GitHub repository an app's builds come from ("owner/repo", or a github.com link).
    private func askRepository(for app: OtherApps.App?) {
        let alert = UIAlertController(title: "GitHub Repository",
                                      message: "Where \(app?.name ?? "the app")'s builds are made, as owner/repo. Its newest successful Actions build is installed.",
                                      preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "owner/repo"
            $0.text = app?.repository
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.keyboardType = .URL
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Next", style: .default) { [weak self, weak alert] _ in
            var text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            for prefix in ["https://", "http://", "www.", "github.com/"] where text.lowercased().hasPrefix(prefix) { text.removeFirst(prefix.count) }
            let parts = text.split(separator: "/").prefix(2)
            guard parts.count == 2 else { return }
            let repository = parts.joined(separator: "/").replacingOccurrences(of: ".git", with: "")
            if let app { self?.service.setRepository(repository, artifact: nil, for: app.bundleId) }
            self?.checkGitHub(repository, for: app)
        })
        present(alert, animated: true)
    }

    /// Finds the newest build in `repository`, picks its artifact (the one picked before, the only
    /// one, or asks) and offers to install it.
    private func checkGitHub(_ repository: String, for app: OtherApps.App?) {
        status = "Checking \(repository)…"
        reload()
        service.latestBuilds(in: repository) { [weak self] result in
            guard let self else { return }
            self.status = nil
            self.reload()
            switch result {
            case .failure(let error):
                self.showMessage("Couldn't Check", error.message)
            case .success(let builds):
                let remembered = app?.artifact.flatMap { name in builds.first { $0.artifact == name } }
                let ipaLike = builds.filter { $0.artifact.lowercased().contains("ipa") }
                if let build = remembered ?? (builds.count == 1 ? builds.first : ipaLike.count == 1 ? ipaLike.first : nil) {
                    self.offer(build, for: app)
                } else {
                    self.chooseArtifact(builds, for: app)
                }
            }
        }
    }

    private func chooseArtifact(_ builds: [OtherApps.GitHubBuild], for app: OtherApps.App?) {
        let sheet = UIAlertController(title: "Which File Is the App?", message: builds.first.map { "\($0.title) has these files." }, preferredStyle: .actionSheet)
        for build in builds.sorted(by: { $0.size > $1.size }) {
            sheet.addAction(UIAlertAction(title: "\(build.artifact) (\(Self.sizeText(build.size)))", style: .default) { [weak self] _ in
                self?.offer(build, for: app)
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        present(sheet, animated: true)
    }

    private func offer(_ build: OtherApps.GitHubBuild, for app: OtherApps.App?) {
        let message = "\(build.title) (\(LeaseService.dateText(build.date))): \(build.artifact), \(Self.sizeText(build.size)). "
            + (app == nil ? "It's installed as a new app." : "It replaces the \(app!.name) on this iPhone, keeping its data.")
        let alert = UIAlertController(title: app == nil ? "Install?" : "Update \(app!.name)?", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Install", style: .default) { [weak self] _ in
            guard let self else { return }
            if let app { self.service.setRepository(build.repository, artifact: build.artifact, for: app.bundleId) }
            self.service.install(build, replacing: app, progress: { _ in }) { [weak self] result in
                self?.installed(result, replacing: app, retry: { [weak self] in
                    self?.install(file: FileManager.default.temporaryDirectory.appendingPathComponent(OtherApps.downloadName), replacing: app)
                })
            }
        })
        present(alert, animated: true)
    }

    // MARK: - Helpers

    private static func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        (presentedViewController ?? self).present(alert, animated: true)
    }
}
