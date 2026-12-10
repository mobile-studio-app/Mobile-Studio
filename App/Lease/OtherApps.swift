import Foundation

/// Other apps sideloaded with the same Apple ID (Playport, say): Keep Installed renews their 7-day
/// profiles too, and installs new builds of them, from an .ipa in Files or from a GitHub
/// repository's Actions builds (private ones with the GitHub account in Source Control). It uses
/// Keep Installed's sign-in, pairing file and LocalDevVPN, and the certificate in Running ›
/// Programs from Extensions to sign what it installs.
final class OtherApps {
    static let shared = OtherApps()
    /// Posted when the list, or what's happening to an app, changes.
    static let didChange = Notification.Name("MobileStudioOtherAppsDidChange")

    struct App: Codable, Equatable {
        var bundleId: String
        var name: String
        var version: String
        var expires: Date?
        /// The bundle IDs of the app's profiles: its own and its extensions'.
        var profileIds: [String]
        /// Where its builds come from: a GitHub repository ("owner/repo") and the artifact picked there.
        var repository: String?
        var artifact: String?
    }

    /// A build on GitHub Actions: a successful run's artifact.
    struct GitHubBuild {
        let repository: String
        let run: Int
        let title: String
        let date: Date
        let artifact: String
        let size: Int
        let download: URL
        let artifactID: Int
    }

    /// The apps last seen on the phone (kept, so the list shows before the phone is reached).
    private(set) var apps: [App] {
        get { (UserDefaults.standard.data(forKey: "otherApps").flatMap { try? JSONDecoder().decode([App].self, from: $0) }) ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "otherApps"); changed() }
    }

    /// What's happening to each app ("Renewing…", "Downloading 40%"), by bundle ID; "" is a new app.
    private(set) var activity: [String: String] = [:] { didSet { changed() } }

    private var lease: LeaseService { .shared }
    private var lastAutomaticTry: Date?

    private init() {}

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private func setActivity(_ text: String?, for id: String) {
        DispatchQueue.main.async { self.activity[id] = text }
    }

    private func finish<T>(_ result: Result<T, LeaseError>, _ completion: @escaping (Result<T, LeaseError>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }

    /// What's missing before anything can be done, as a message.
    private var missingSetup: String? {
        if lease.account == nil { return "Sign in with your Apple ID in Keep Installed first." }
        if !lease.hasPairingFile { return "Import a pairing file in Keep Installed first." }
        return nil
    }

    // MARK: - The list

    /// Reads the apps on the phone signed with this Apple ID's team (needs LocalDevVPN on).
    func refresh(completion: @escaping (Result<[App], LeaseError>) -> Void) {
        if let missing = missingSetup { return completion(.failure(LeaseError(missing))) }
        let team = lease.account?.team ?? SigningCertificate.appTeam ?? ""
        lease.queue.async {
            var request = self.lease.phoneRequest()
            request["op"] = "listApps"
            request["team"] = team
            let reply = self.lease.call(request)
            if let error = reply["error"] as? String { return self.finish(.failure(LeaseError(error)), completion) }
            let own = self.lease.bundleID
            let previous = Dictionary(self.apps.map { ($0.bundleId, $0) }, uniquingKeysWith: { a, _ in a })
            let found: [App] = (reply["apps"] as? [[String: Any]] ?? []).compactMap { item in
                guard let id = item["bundleId"] as? String, id != own else { return nil }
                var app = App(bundleId: id, name: item["name"] as? String ?? id, version: item["version"] as? String ?? "",
                              expires: (item["expires"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                              profileIds: item["profileIds"] as? [String] ?? [id])
                app.repository = previous[id]?.repository
                app.artifact = previous[id]?.artifact
                return app
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                self.apps = found
                if let pending = self.pendingRepository, found.contains(where: { $0.bundleId == pending.bundleId }) {
                    self.setRepository(pending.repository, artifact: pending.artifact, for: pending.bundleId)
                    self.pendingRepository = nil
                }
                completion(.success(self.apps))
            }
        }
    }

    /// Sets where an app's builds come from.
    func setRepository(_ repository: String?, artifact: String? = nil, for bundleId: String) {
        var list = apps
        guard let index = list.firstIndex(where: { $0.bundleId == bundleId }) else { return }
        list[index].repository = repository
        list[index].artifact = artifact
        apps = list
    }

    // MARK: - Renewing

    /// Renews an app's profiles (its own and its extensions'): Apple makes new ones, good for 7
    /// days, and they're installed. The app isn't reinstalled.
    func renew(_ app: App, completion: @escaping (Result<Date, LeaseError>) -> Void) {
        if let missing = missingSetup { return completion(.failure(LeaseError(missing))) }
        guard let account = lease.account else { return }
        setActivity("Renewing…", for: app.bundleId)
        lease.queue.async {
            let result = self.renewNow(app, account)
            self.setActivity(nil, for: app.bundleId)
            if case .success(let date) = result {
                DispatchQueue.main.async {
                    var list = self.apps
                    if let index = list.firstIndex(where: { $0.bundleId == app.bundleId }) { list[index].expires = date }
                    self.apps = list
                }
            }
            self.finish(result, completion)
        }
    }

    /// On the lease queue.
    private func renewNow(_ app: App, _ account: LeaseService.Account) -> Result<Date, LeaseError> {
        var phone = lease.phoneRequest()
        phone["op"] = "probe"
        if let error = lease.call(phone)["error"] as? String { return .failure(LeaseError(error)) }
        var expires: Date?
        for id in app.profileIds.isEmpty ? [app.bundleId] : app.profileIds {
            let fetched = lease.call(lease.appleRequest(account, ["op": "profile", "bundleId": id, "name": app.name]))
            if let error = fetched["error"] as? String { return .failure(LeaseError(error)) }
            guard let profile = fetched["profile"] as? String else { return .failure(LeaseError("Apple sent no profile for \(id).")) }
            phone["op"] = "installProfile"
            phone["profile"] = profile
            if let error = lease.call(phone)["error"] as? String { return .failure(LeaseError(error)) }
            if id == app.bundleId {
                expires = (fetched["expires"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            }
        }
        return .success(expires ?? Date().addingTimeInterval(7 * 86400))
    }

    /// Renews the apps that are due (under 3 days left), with Keep Installed's Renew Automatically,
    /// at most every 30 minutes. Quietly does nothing when it can't.
    func renewDue() {
        guard lease.autoRenew, missingSetup == nil, let account = lease.account, activity.isEmpty,
              lastAutomaticTry.map({ Date().timeIntervalSince($0) > 1800 }) ?? true else { return }
        let due = apps.filter { ($0.expires?.timeIntervalSinceNow ?? 0) < 3 * 86400 }
        guard !due.isEmpty else { return }
        lastAutomaticTry = Date()
        lease.queue.async {
            for app in due {
                guard case .success(let date) = self.renewNow(app, account) else { return }
                DispatchQueue.main.async {
                    var list = self.apps
                    if let index = list.firstIndex(where: { $0.bundleId == app.bundleId }) { list[index].expires = date }
                    self.apps = list
                }
            }
        }
    }

    // MARK: - Installing

    /// Signs and installs an .ipa (or a zip with one in it, as GitHub artifacts are). With
    /// `replacing`, it's installed as that app (a new build of it); otherwise as a new app. The
    /// file is deleted afterwards. Completes with the installed app's bundle ID.
    func install(_ file: URL, replacing app: App?, deleteAfter: Bool = true,
                 progress: @escaping (String) -> Void, completion: @escaping (Result<String, LeaseError>) -> Void) {
        if let missing = missingSetup { return completion(.failure(LeaseError(missing))) }
        guard let account = lease.account else { return }
        guard let certificate = SigningCertificate.stored() else {
            return completion(.failure(LeaseError("Installing signs the app with your certificate: import it in Settings › Running › Programs from Extensions (in Plume Impactor, Settings › Export P12).")))
        }
        let key = app?.bundleId ?? ""
        setActivity("Connecting…", for: key)
        lease.queue.async {
            var phone = self.lease.phoneRequest()
            phone["op"] = "probe"
            if self.lease.call(phone)["error"] is String {
                self.setActivity(nil, for: key)
                return self.finish(.failure(LeaseError("Turn on LocalDevVPN, then try again.", needsTunnel: true)), completion)
            }
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("install-app", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: work)
                if deleteAfter { try? FileManager.default.removeItem(at: file) }
                self.setActivity(nil, for: key)
            }
            self.setActivity("Unpacking…", for: key)
            DispatchQueue.main.async { progress("Unpacking…") }
            let unpacked = self.lease.call(["op": "unpack", "ipa": file.path, "into": work.path])
            guard let path = unpacked["app"] as? String else {
                return self.finish(.failure(LeaseError(unpacked["error"] as? String ?? "The app couldn't be unpacked.")), completion)
            }
            var request = self.lease.appleRequest(account, ["op": "update", "app": path, "bundleId": app?.bundleId ?? "",
                                                            "p12": certificate.p12.base64EncodedString(), "password": certificate.password])
            request.merge(self.lease.phoneRequest()) { a, _ in a }
            let reply = self.lease.call(request) { event in
                if event["type"] as? String == "progress" {
                    let text = "\(event["stage"] as? String ?? "") \(Int((event["fraction"] as? Double ?? 0) * 100))%"
                    self.setActivity(text, for: key)
                    DispatchQueue.main.async { progress(text) }
                }
                return ""
            }
            if let error = reply["error"] as? String { return self.finish(.failure(LeaseError(error)), completion) }
            self.finish(.success(reply["bundleId"] as? String ?? app?.bundleId ?? ""), completion)
        }
    }

    // MARK: - GitHub builds

    private func gitHubRequest(_ path: String, signedIn: Bool) -> URLRequest? {
        guard let url = URL(string: "https://api.github.com/" + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if signedIn, let token = GitAccountManager.shared.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Set when GitHub turned the Source Control sign-in down (401): it's expired or revoked.
    private(set) var signInRefused = false

    /// Asks GitHub with the Source Control sign-in, and without it when GitHub turns that down
    /// (a public repository doesn't need it).
    private func getJSON(_ path: String, signedIn: Bool = true, completion: @escaping (Any?, Int, String?) -> Void) {
        guard let request = gitHubRequest(path, signedIn: signedIn) else { return completion(nil, 0, "That isn't a GitHub repository.") }
        URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401, signedIn, GitAccountManager.shared.token != nil {
                self.signInRefused = true
                return self.getJSON(path, signedIn: false, completion: completion)
            }
            completion(data.flatMap { try? JSONSerialization.jsonObject(with: $0) }, status, error?.localizedDescription)
        }.resume()
    }

    /// The artifacts of `repository`'s newest successful Actions run that still has some.
    func latestBuilds(in repository: String, completion: @escaping (Result<[GitHubBuild], LeaseError>) -> Void) {
        signInRefused = false
        let done = { (result: Result<[GitHubBuild], LeaseError>) in DispatchQueue.main.async { completion(result) } }
        getJSON("repos/\(repository)/actions/runs?status=success&exclude_pull_requests=true&per_page=10") { json, status, error in
            guard status == 200, let runs = (json as? [String: Any])?["workflow_runs"] as? [[String: Any]] else {
                let signedIn = GitAccountManager.shared.token != nil
                return done(.failure(LeaseError(status == 404
                    ? "GitHub has no repository \(repository)" + (signedIn && !self.signInRefused ? " that your account can see." : self.signInRefused
                        ? ". If it's private: GitHub turned down your sign-in (it may have expired), so sign in again in Settings › Source Control."
                        : ". If it's private, sign in to GitHub in Settings › Source Control.")
                    : "GitHub couldn't be asked about \(repository) (\(error ?? "status \(status)")).")))
            }
            self.artifacts(of: runs, in: repository, completion: done)
        }
    }

    /// Tries each run, newest first, until one has artifacts that haven't expired.
    private func artifacts(of runs: [[String: Any]], in repository: String, completion: @escaping (Result<[GitHubBuild], LeaseError>) -> Void) {
        guard let run = runs.first, let id = run["id"] as? Int else {
            return completion(.failure(LeaseError("\(repository) has no successful build with files to download (they expire after a while).")))
        }
        getJSON("repos/\(repository)/actions/runs/\(id)/artifacts?per_page=100") { json, _, _ in
            let list = ((json as? [String: Any])?["artifacts"] as? [[String: Any]] ?? []).filter { $0["expired"] as? Bool != true }
            guard !list.isEmpty else { return self.artifacts(of: Array(runs.dropFirst()), in: repository, completion: completion) }
            let date = (run["updated_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
            let title = run["display_title"] as? String ?? "Run \(id)"
            completion(.success(list.compactMap { artifact in
                guard let name = artifact["name"] as? String,
                      let url = (artifact["archive_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
                return GitHubBuild(repository: repository, run: id, title: title, date: date, artifact: name,
                                   size: artifact["size_in_bytes"] as? Int ?? 0, download: url, artifactID: artifact["id"] as? Int ?? 0)
            }))
        }
    }

    /// Where a build can be downloaded from, best first: GitHub with the Source Control sign-in
    /// (GitHub wants one for any artifact; private repositories need it), then nightly.link,
    /// which serves public repositories' artifacts without one.
    private func sources(for build: GitHubBuild) -> [(url: URL, headers: [String: String])] {
        var list: [(URL, [String: String])] = []
        if let token = GitAccountManager.shared.token { list.append((build.download, ["Authorization": "Bearer \(token)"])) }
        if build.artifactID > 0, let url = URL(string: "https://nightly.link/\(build.repository)/actions/artifacts/\(build.artifactID).zip") {
            list.append((url, [:]))
        }
        return list
    }

    /// Downloads a GitHub build and installs it.
    func install(_ build: GitHubBuild, replacing app: App?, progress: @escaping (String) -> Void,
                 completion: @escaping (Result<String, LeaseError>) -> Void) {
        if let missing = missingSetup { return completion(.failure(LeaseError(missing))) }
        let key = app?.bundleId ?? ""
        setActivity("Downloading…", for: key)
        download(build, from: sources(for: build), errors: [], key: key, progress: progress) { file, error in
            guard let file else {
                self.setActivity(nil, for: key)
                return self.finish(.failure(LeaseError(error)), completion)
            }
            DispatchQueue.main.async {
                self.install(file, replacing: app, progress: progress) { result in
                    if case .success(let id) = result, app == nil { self.pendingRepository = (id, build.repository, build.artifact) }
                    completion(result)
                }
            }
        }
    }

    /// Tries each source in turn; the error, when none works, says what each one answered.
    private func download(_ build: GitHubBuild, from sources: [(url: URL, headers: [String: String])], errors: [String], key: String,
                          progress: @escaping (String) -> Void, done: @escaping (URL?, String) -> Void) {
        guard let source = sources.first else {
            let signIn = GitAccountManager.shared.token == nil
                ? " If the repository is private, sign in to GitHub in Settings › Source Control."
                : errors.contains(where: { $0.contains("401") })
                    ? " GitHub turned down your sign-in (it may have expired): sign in again in Settings › Source Control."
                    : ""
            return done(nil, (errors.isEmpty ? "The build couldn't be downloaded." : errors.joined(separator: " ")) + signIn)
        }
        let download = Downloader(headers: source.headers, fileName: Self.downloadName, progress: { fraction in
            let text = "Downloading \(Int(fraction * 100))%"
            self.activity[key] = text
            progress(text)
        }) { file, error in
            if let file { return done(file, "") }
            DispatchQueue.main.async {
                self.download(build, from: Array(sources.dropFirst()), errors: errors + [error ?? "\(source.url.host ?? "GitHub") didn't send the build."],
                              key: key, progress: progress, done: done)
            }
        }
        download.start(source.url)
    }

    /// Where a GitHub build is downloaded to (kept until it's installed).
    static let downloadName = "other-app.zip"

    /// A new app installed from GitHub: its repository, kept once the list shows it.
    private var pendingRepository: (bundleId: String, repository: String, artifact: String)?
}
