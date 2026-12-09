import BackgroundTasks
import Foundation
import Network
import Security
import UIKit
import UserNotifications

/// Keeps Mobile Studio installed without a computer. A sideloaded app's free provisioning
/// profile lasts 7 days; this fetches a new one from Apple and installs it on the phone, and can
/// install new builds of Mobile Studio over itself. The work is done in Rust
/// (NativeTools/prepare/src/lease.rs, with Plume Impactor's and idevice's code).
///
/// It needs, once: the Apple ID Mobile Studio was sideloaded with (signed in here; only its
/// tokens are kept) and a remote pairing file made on a computer. Each time: LocalDevVPN on,
/// because iOS only lets an app reach the phone's install service through a loopback VPN.
final class LeaseService {
    static let shared = LeaseService()
    /// Posted when the state shown in Settings changes.
    static let didChange = Notification.Name("MobileStudioLeaseDidChange")
    /// The background refresh task (also in Info.plist, BGTaskSchedulerPermittedIdentifiers).
    static let refreshTask = "com.duocode.ide.lease-renew"

    struct Account: Codable {
        var email: String
        var adsid: String
        var token: String
        var team: String?
    }

    /// A build of Mobile Studio on GitHub Actions.
    struct Build {
        let run: Int
        let commit: String
        let date: Date
        let title: String
    }

    /// Settings › Keep Installed: whether it renews by itself when it can.
    var autoRenew: Bool {
        get { UserDefaults.standard.object(forKey: "lease.autoRenew") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "lease.autoRenew"); changed() }
    }

    /// What's happening now ("Renewing…"), for Settings.
    private(set) var activity: String? { didSet { changed() } }
    /// How the last renewal or update went.
    private(set) var lastOutcome: String? {
        get { UserDefaults.standard.string(forKey: "lease.lastOutcome") }
        set { UserDefaults.standard.set(newValue, forKey: "lease.lastOutcome"); changed() }
    }

    let queue = DispatchQueue(label: "com.duocode.lease", qos: .userInitiated)
    private var lastAutomaticTry: Date?

    private init() {}

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    // MARK: - Expiry

    /// The provisioning profile Mobile Studio was installed with.
    private static let embedded: [String: Any]? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
    }()

    /// When Mobile Studio stops opening: the installed profile's expiry, or a renewed one's.
    var expiry: Date? {
        let installed = Self.embedded?["ExpirationDate"] as? Date
        let renewed = UserDefaults.standard.object(forKey: "lease.renewedUntil") as? Date
        switch (installed, renewed) {
        case let (a?, b?): return max(a, b)
        case let (a, b): return a ?? b
        }
    }

    /// False when Mobile Studio wasn't sideloaded with a development profile (a simulator, say).
    var isSideloaded: Bool { Self.embedded != nil }

    var bundleID: String { Bundle.main.bundleIdentifier ?? "com.duocode.ide" }

    /// The commit this build was made from (set by CI), if known.
    var buildCommit: String? {
        let commit = Bundle.main.object(forInfoDictionaryKey: "MSBuildCommit") as? String ?? ""
        return commit.count >= 7 ? commit : nil
    }

    // MARK: - Apple ID

    private static let accountService = "com.duocode.lease-account"

    var account: Account? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.accountService,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }

    private func save(_ account: Account?) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.accountService]
        SecItemDelete(query as CFDictionary)
        if let account, let data = try? JSONEncoder().encode(account) {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
        changed()
    }

    /// Signs in to Apple. `askCode` is called (off the main thread) for the 2FA code, with the
    /// method ("device" or "sms") and the trusted phone numbers; it returns the code, "sms:<id>"
    /// to have one texted instead, or nil to cancel.
    func signIn(email: String, password: String,
                askCode: @escaping (_ method: String, _ phones: [(id: Int, number: String)]) -> String?,
                completion: @escaping (Result<Void, LeaseError>) -> Void) {
        activity = "Signing in…"
        let team = SigningCertificate.appTeam
        queue.async {
            let reply = self.call(["op": "login", "email": email, "password": password,
                                   "dataDir": self.leaseDirectory.appendingPathComponent("anisette").path]) { event in
                if event["type"] as? String == "step", let text = event["text"] as? String {
                    DispatchQueue.main.async { self.activity = text }
                    return ""
                }
                guard event["type"] as? String == "code" else { return "" }
                let phones = (event["phones"] as? [[String: Any]] ?? []).map { (id: $0["id"] as? Int ?? 1, number: $0["number"] as? String ?? "") }
                return askCode(event["method"] as? String ?? "device", phones)
            }
            let result: Result<Void, LeaseError>
            if let error = reply["error"] as? String {
                result = .failure(LeaseError(error))
            } else if let adsid = reply["adsid"] as? String, let token = reply["token"] as? String {
                let teams = (reply["teams"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                if let team, !teams.contains(team) {
                    result = .failure(LeaseError("This Apple ID isn't the one Mobile Studio was installed with (team \(team)). Sign in with that one."))
                } else {
                    self.save(Account(email: email, adsid: adsid, token: token, team: team ?? teams.first))
                    result = .success(())
                }
            } else {
                result = .failure(LeaseError("Apple's reply wasn't understood."))
            }
            self.finish(result, completion)
        }
    }

    func signOut() {
        save(nil)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: Self.reminderIDs)
    }

    // MARK: - Pairing file

    var leaseDirectory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lease", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var pairingURL: URL { leaseDirectory.appendingPathComponent("pairing.plist") }

    var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingURL.path) }

    /// Keeps a remote pairing file (it's checked when it's first used).
    func importPairingFile(_ data: Data) throws {
        guard (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] else {
            throw LeaseError("That isn't a pairing file (a .plist).")
        }
        try data.write(to: pairingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        changed()
    }

    func removePairingFile() {
        try? FileManager.default.removeItem(at: pairingURL)
        changed()
    }

    /// Takes a pairing file dropped into Mobile Studio's folder (with Files, or a computer's
    /// file sharing) under one of the names sideloading tools use, out of the projects.
    func adoptDroppedPairingFile() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        adoptDroppedAccount(documents.appendingPathComponent(".mobilestudio-account.json"))
        for name in ["rpPairingFile.plist", "pairingFile.plist", "RPPairingFile.plist", "pairing.plist"] {
            let url = documents.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), (try? importPairingFile(data)) != nil else { continue }
            try? FileManager.default.removeItem(at: url)
            return
        }
    }

    /// Takes over a sign-in made on a computer (Plume Impactor's saved account: the DSID, Xcode
    /// token and team, with the anisette state it was made with, so Apple sees the same device),
    /// copied into Mobile Studio's folder as `.mobilestudio-account.json`. It goes to the Keychain
    /// and the file is deleted.
    private func adoptDroppedAccount(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let adsid = json["adsid"], let token = json["token"] else { return }
        if let state = json["anisetteState"].flatMap({ Data(base64Encoded: $0) }) {
            let directory = leaseDirectory.appendingPathComponent("anisette", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? state.write(to: directory.appendingPathComponent("state.plist"), options: .atomic)
        }
        save(Account(email: json["email"] ?? "Apple ID", adsid: adsid, token: token, team: json["team"] ?? SigningCertificate.appTeam))
        lastOutcome = "Signed in with the Apple ID from your computer"
        DispatchQueue.main.async { self.scheduleReminders(); self.scheduleBackgroundRenewal() }
    }

    // MARK: - Renewing

    /// Renews the profile: Apple makes a new one (good for 7 days) and it's installed on the
    /// phone. Mobile Studio keeps running.
    func renew(completion: @escaping (Result<Date, LeaseError>) -> Void) {
        guard let account else { return completion(.failure(LeaseError("Sign in with your Apple ID first."))) }
        guard hasPairingFile else { return completion(.failure(LeaseError("Import a pairing file first."))) }
        activity = "Renewing…"
        queue.async {
            let result = self.renewNow(account)
            switch result {
            case .success:
                self.lastOutcome = "Renewed \(Self.dateText(Date()))"
                DispatchQueue.main.async { self.scheduleReminders(); self.scheduleBackgroundRenewal() }
            case .failure(let error):
                self.lastOutcome = "Couldn't renew: \(error.message)"
            }
            self.finish(result, completion)
        }
    }

    /// On the lease queue. The phone is checked first, so Apple isn't asked when LocalDevVPN is off.
    private func renewNow(_ account: Account) -> Result<Date, LeaseError> {
        var phone = phoneRequest()
        phone["op"] = "probe"
        if let error = call(phone)["error"] as? String { return .failure(LeaseError(error)) }

        let fetched = call(appleRequest(account, ["op": "profile", "bundleId": bundleID]))
        if let error = fetched["error"] as? String { return .failure(LeaseError(error)) }
        guard let profile = fetched["profile"] as? String else { return .failure(LeaseError("Apple sent no profile.")) }

        phone["op"] = "installProfile"
        phone["profile"] = profile
        if let error = call(phone)["error"] as? String { return .failure(LeaseError(error)) }

        let expires = (fetched["expires"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date().addingTimeInterval(7 * 86400)
        UserDefaults.standard.set(expires, forKey: "lease.renewedUntil")
        return .success(expires)
    }

    /// Renews by itself when it's due (under 3 days left), at most every 30 minutes: when the app
    /// comes to the front, and from background refresh. Quietly does nothing when it can't.
    func renewIfDue(completion: ((Bool) -> Void)? = nil) {
        guard autoRenew, activity == nil, let account, hasPairingFile, let expiry,
              expiry.timeIntervalSinceNow < 3 * 86400,
              lastAutomaticTry.map({ Date().timeIntervalSince($0) > 1800 }) ?? true else {
            completion?(false)
            return
        }
        lastAutomaticTry = Date()
        queue.async {
            let result = self.renewNow(account)
            if case .success = result {
                self.lastOutcome = "Renewed by itself \(Self.dateText(Date()))"
                DispatchQueue.main.async { self.scheduleReminders(); self.scheduleBackgroundRenewal() }
            }
            DispatchQueue.main.async { completion?((try? result.get()) != nil) }
        }
    }

    // MARK: - Updating

    private static let repository = "mobile-studio-app/Mobile-Studio"

    /// The newest successful build of main on GitHub Actions.
    func latestBuild(completion: @escaping (Result<Build, LeaseError>) -> Void) {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/actions/workflows/build-ipa.yml/runs?branch=main&status=success&per_page=1")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, error in
            let run = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["workflow_runs"] as? [[String: Any]]
            guard let run = run?.first, let id = run["id"] as? Int, let sha = run["head_sha"] as? String else {
                return DispatchQueue.main.async { completion(.failure(LeaseError(error?.localizedDescription ?? "GitHub has no build to install."))) }
            }
            let date = (run["updated_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
            let title = (run["display_title"] as? String) ?? String(sha.prefix(7))
            DispatchQueue.main.async { completion(.success(Build(run: id, commit: sha, date: date, title: title))) }
        }.resume()
    }

    func isCurrent(_ build: Build) -> Bool { buildCommit == build.commit }

    /// Downloads `build`, signs it like this copy and installs it over this copy. iOS closes
    /// Mobile Studio to finish; open it again afterwards. `progress` gets a stage and a fraction.
    func update(to build: Build, progress: @escaping (String, Double) -> Void, completion: @escaping (Result<Void, LeaseError>) -> Void) {
        guard let account else { return completion(.failure(LeaseError("Sign in with your Apple ID first."))) }
        guard hasPairingFile else { return completion(.failure(LeaseError("Import a pairing file first."))) }
        guard let certificate = SigningCertificate.stored() else {
            let how = "import it in Settings › Running › Programs from Extensions (in Plume Impactor, Settings › Export P12)."
            return completion(.failure(LeaseError(SigningCertificate.wasLost || SigningCertificate.isImported
                ? "The certificate you imported is no longer on this iPhone (reinstalling Mobile Studio can clear it). Updating signs the new build with it: " + how
                : "Updating signs the new build with your certificate: " + how)))
        }
        // Downloaded already (LocalDevVPN was off when it finished): straight to installing.
        if let held = downloaded, held.run == build.run, FileManager.default.fileExists(atPath: held.file.path) {
            return install(held.file, build, account, certificate, progress: progress, completion: completion)
        }
        activity = "Downloading…"
        downloadSources(for: build) { sources in
            self.download(build, from: sources, account, certificate, progress: progress, completion: completion)
        }
    }

    /// Where `build` can be downloaded from, best first: the "latest-build" pre-release on GitHub
    /// (when it's this build: its notes name the commit), then nightly.link, which serves a public
    /// repository's Actions artifacts without a GitHub sign-in but can be down.
    private func downloadSources(for build: Build, completion: @escaping ([URL]) -> Void) {
        let nightly = URL(string: "https://nightly.link/\(Self.repository)/actions/runs/\(build.run)/MobileStudio-ipa.zip")!
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/tags/latest-build")!, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let release = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let notes = release?["body"] as? String ?? ""
            let asset = (release?["assets"] as? [[String: Any]])?.first { $0["name"] as? String == "MobileStudio.ipa" && $0["state"] as? String == "uploaded" }
            let github = asset.flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:))
            DispatchQueue.main.async {
                completion(notes.contains("Commit: \(build.commit)") && github != nil ? [github!, nightly] : [nightly])
            }
        }.resume()
    }

    /// Downloads from the first source that works, then installs.
    private func download(_ build: Build, from sources: [URL], _ account: Account, _ certificate: (p12: Data, password: String),
                          progress: @escaping (String, Double) -> Void, completion: @escaping (Result<Void, LeaseError>) -> Void) {
        guard let url = sources.first else { return finish(.failure(LeaseError("The build couldn't be downloaded.")), completion) }
        let download = Downloader(progress: { fraction in progress("Downloading", fraction) }) { file, error in
            guard let file else {
                if sources.count > 1 { return DispatchQueue.main.async { self.download(build, from: Array(sources.dropFirst()), account, certificate, progress: progress, completion: completion) } }
                return self.finish(.failure(LeaseError(error ?? "The build couldn't be downloaded.")), completion)
            }
            self.downloaded = (build.run, file)
            self.install(file, build, account, certificate, progress: progress, completion: completion)
        }
        download.start(url)
    }

    /// A build downloaded but not yet installed (its run and file), kept until it's installed.
    private var downloaded: (run: Int, file: URL)?

    /// Installs a downloaded build. If the phone can't be reached (LocalDevVPN is off), the build is
    /// kept and the error says so (needsTunnel): turning LocalDevVPN on and updating again installs it.
    private func install(_ file: URL, _ build: Build, _ account: Account, _ certificate: (p12: Data, password: String),
                         progress: @escaping (String, Double) -> Void, completion: @escaping (Result<Void, LeaseError>) -> Void) {
        DispatchQueue.main.async { self.activity = "Connecting…" }
        self.queue.async {
            var phone = self.phoneRequest()
            phone["op"] = "probe"
            if self.call(phone)["error"] is String {
                return self.finish(.failure(LeaseError("The new build is downloaded. Turn on LocalDevVPN, then install it.", needsTunnel: true)), completion)
            }
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("update", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: work) }
            DispatchQueue.main.async { self.activity = "Installing…" }
            let unpacked = self.call(["op": "unpack", "ipa": file.path, "into": work.path])
            guard let app = unpacked["app"] as? String else {
                try? FileManager.default.removeItem(at: file)
                self.downloaded = nil
                return self.finish(.failure(LeaseError(unpacked["error"] as? String ?? "The build couldn't be unpacked.")), completion)
            }
            var request = self.appleRequest(account, ["op": "update", "app": app, "bundleId": self.bundleID,
                                                      "p12": certificate.p12.base64EncodedString(), "password": certificate.password])
            request.merge(self.phoneRequest()) { a, _ in a }
            let reply = self.call(request) { event in
                if event["type"] as? String == "progress" {
                    let stage = event["stage"] as? String ?? ""
                    let fraction = event["fraction"] as? Double ?? 0
                    DispatchQueue.main.async { progress(stage, fraction) }
                }
                return ""
            }
            if let error = reply["error"] as? String {
                self.lastOutcome = "Couldn't update: \(error)"
                return self.finish(.failure(LeaseError(error)), completion)
            }
            // Usually iOS has closed the app by now. The new build comes with a new profile.
            try? FileManager.default.removeItem(at: file)
            self.downloaded = nil
            UserDefaults.standard.set(Date().addingTimeInterval(7 * 86400), forKey: "lease.renewedUntil")
            self.lastOutcome = "Updated to \(build.title)"
            self.finish(.success(()), completion)
        }
    }

    // MARK: - Reminders

    private static let reminderIDs = ["lease.2d", "lease.1d", "lease.3h", "lease.expired"]

    /// Local notifications before the profile runs out: they're shown even if Mobile Studio isn't opened.
    func scheduleReminders() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.reminderIDs)
        guard let expiry, isSideloaded else { return }
        let plan: [(String, TimeInterval, String)] = [
            ("lease.2d", 2 * 86400, "Mobile Studio expires in 2 days."),
            ("lease.1d", 86400, "Mobile Studio expires tomorrow."),
            ("lease.3h", 3 * 3600, "Mobile Studio expires in 3 hours."),
        ]
        let how = account != nil && hasPairingFile
            ? "Turn on LocalDevVPN and open Mobile Studio: it renews by itself."
            : "Set up Settings › About › Keep Installed, or reinstall it with your computer."
        for (id, before, title) in plan {
            let when = expiry.addingTimeInterval(-before)
            guard when > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = how
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: when.timeIntervalSinceNow, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    /// Asks once to show the reminders.
    func requestReminderPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { DispatchQueue.main.async { self.scheduleReminders() } }
        }
    }

    // MARK: - Background refresh

    /// Registers the background task; call before the app finishes launching.
    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTask, using: .main) { task in
            self.scheduleBackgroundRenewal()
            var finished = false
            task.expirationHandler = {
                DispatchQueue.main.async { if !finished { finished = true; task.setTaskCompleted(success: false) } }
            }
            self.lastAutomaticTry = nil
            self.renewIfDue { renewed in
                if !finished { finished = true; task.setTaskCompleted(success: renewed) }
            }
        }
    }

    /// iOS decides when background refresh runs; this asks for one when renewing gets due. It can
    /// renew in the background only while LocalDevVPN stays on.
    func scheduleBackgroundRenewal() {
        guard autoRenew, account != nil, let expiry else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        request.earliestBeginDate = max(Date().addingTimeInterval(3600), expiry.addingTimeInterval(-3 * 86400))
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: - Calling into Rust

    func appleRequest(_ account: Account, _ fields: [String: Any]) -> [String: Any] {
        var request = fields
        request["adsid"] = account.adsid
        request["token"] = account.token
        request["team"] = account.team ?? ""
        request["dataDir"] = leaseDirectory.appendingPathComponent("anisette").path
        return request
    }

    func phoneRequest() -> [String: Any] {
        ["pairing": pairingURL.path, "address": "10.7.0.1", "port": Int(RemotePairingPort.find()), "hostname": "Mobile Studio"]
    }

    private final class EventHandler {
        let handle: ([String: Any]) -> String?
        init(_ handle: @escaping ([String: Any]) -> String?) { self.handle = handle }
    }

    private static let trampoline: dc_lease_callback = { context, event, reply, capacity in
        guard let context, let event, let reply, capacity > 0 else { return 1 }
        let handler = Unmanaged<EventHandler>.fromOpaque(context).takeUnretainedValue()
        let json = (try? JSONSerialization.jsonObject(with: Data(String(cString: event).utf8))) as? [String: Any] ?? [:]
        guard let answer = handler.handle(json) else { return 1 }
        let bytes = Array(answer.utf8.prefix(capacity - 1))
        for (i, byte) in bytes.enumerated() { reply[i] = CChar(bitPattern: byte) }
        reply[bytes.count] = 0
        return 0
    }

    /// Runs one request in Rust (blocking: on the lease queue).
    func call(_ request: [String: Any], events: (([String: Any]) -> String?)? = nil) -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: request), let text = String(data: data, encoding: .utf8) else {
            return ["error": "Bad request"]
        }
        let handler = EventHandler(events ?? { _ in "" })
        let context = Unmanaged.passRetained(handler).toOpaque()
        defer { Unmanaged<EventHandler>.fromOpaque(context).release() }
        guard let reply = dc_lease_call(text, Self.trampoline, context) else { return ["error": "No reply"] }
        defer { dc_lease_free(reply) }
        return (try? JSONSerialization.jsonObject(with: Data(String(cString: reply).utf8))) as? [String: Any] ?? ["error": "Bad reply"]
    }

    private func finish<T>(_ result: Result<T, LeaseError>, _ completion: @escaping (Result<T, LeaseError>) -> Void) {
        DispatchQueue.main.async {
            self.activity = nil
            completion(result)
        }
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}

struct LeaseError: Error {
    let message: String
    /// The build is downloaded, but the phone can't be reached to install it: LocalDevVPN is off.
    var needsTunnel = false
    init(_ message: String, needsTunnel: Bool = false) { self.message = message; self.needsTunnel = needsTunnel }
}

/// The port of the phone's Remote Pairing service, from its Bonjour advertisement
/// (_remotepairing._tcp) on the loopback interface; 49152 when it isn't found.
enum RemotePairingPort {
    static let fallback: UInt16 = 49152

    /// Blocks up to `timeout`: call it off the main thread.
    static func find(timeout: TimeInterval = 4) -> UInt16 {
        let finder = Finder()
        let done = DispatchSemaphore(value: 0)
        finder.start { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
        let port = finder.stop()
        if let port { UserDefaults.standard.set(Int(port), forKey: "lease.port") }
        return port ?? (UserDefaults.standard.object(forKey: "lease.port") as? Int).map { UInt16($0) } ?? fallback
    }

    private final class Finder {
        private let queue = DispatchQueue(label: "com.duocode.lease.bonjour")
        private var browser: NWBrowser?
        private var connection: NWConnection?
        private var port: UInt16?
        private var found: (() -> Void)?

        func start(found: @escaping () -> Void) {
            queue.async {
                self.found = found
                let parameters = NWParameters.tcp
                parameters.includePeerToPeer = true
                let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
                browser.browseResultsChangedHandler = { [weak self] results, _ in
                    guard let self, self.connection == nil else { return }
                    let services = results.filter { if case .service = $0.endpoint { return true } else { return false } }
                    // The phone's own service shows on the loopback interface.
                    guard let pick = services.first(where: { $0.interfaces.contains { $0.type == .loopback } }) ?? services.first else { return }
                    let connection = NWConnection(to: pick.endpoint, using: .tcp)
                    self.connection = connection
                    connection.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        if case .ready = state, case .hostPort(_, let port)? = connection.currentPath?.remoteEndpoint {
                            self.port = port.rawValue
                            self.found?()
                            self.found = nil
                        }
                    }
                    connection.start(queue: self.queue)
                }
                browser.start(queue: self.queue)
                self.browser = browser
            }
        }

        func stop() -> UInt16? {
            queue.sync {
                browser?.cancel()
                connection?.cancel()
                found = nil
                return port
            }
        }
    }
}

/// Downloads a file with progress (URLSession's async download has no progress callback).
final class Downloader: NSObject, URLSessionDownloadDelegate {
    private let progress: (Double) -> Void
    private let done: (URL?, String?) -> Void
    private var session: URLSession?
    /// Sent with the first request only (a GitHub token): a redirect elsewhere (GitHub's artifact
    /// storage) goes without them.
    private let headers: [String: String]
    /// Where the download is kept, in the temporary folder.
    private let fileName: String

    init(headers: [String: String] = [:], fileName: String = "MobileStudio-update.zip",
         progress: @escaping (Double) -> Void, done: @escaping (URL?, String?) -> Void) {
        self.headers = headers
        self.fileName = fileName
        self.progress = progress
        self.done = done
    }

    private var url: URL?
    private var tries = 0

    func start(_ url: URL) {
        self.url = url
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session   // the session keeps its delegate (self) until it's invalidated
        tries += 1
        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        session.downloadTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.host != url?.host else { return completionHandler(request) }
        var stripped = request
        for field in headers.keys { stripped.setValue(nil, forHTTPHeaderField: field) }
        completionHandler(stripped)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        DispatchQueue.main.async { self.progress(fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
            return finish(nil, "\(downloadTask.originalRequest?.url?.host ?? "GitHub") answered \(response.statusCode) for the build.")
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: kept)
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(kept, nil)
        } catch {
            finish(nil, error.localizedDescription)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, !finished else { return }
        // Tried once more (a connection that dropped), then the error, saying where it happened.
        if tries < 2, let url {
            session.invalidateAndCancel()
            return DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.start(url) }
        }
        let host = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey].flatMap { ($0 as? URL)?.host } ?? task.currentRequest?.url?.host ?? "GitHub"
        finish(nil, "Downloading the build from \(host) failed: \(error.localizedDescription) (\((error as NSError).code))."
            + ((error as NSError).code == NSURLErrorSecureConnectionFailed
                ? " If LocalDevVPN is on, turn it off for the download: Mobile Studio asks for it when it's time to install." : ""))
    }

    private var finished = false
    private func finish(_ url: URL?, _ error: String?) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate()
        done(url, error)
    }
}
