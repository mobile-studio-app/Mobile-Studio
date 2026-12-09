import AVFoundation
import Foundation
import UIKit

/// Launch with JIT (Settings › Keep Installed › Other Apps): starts an app under the phone's own
/// debugger so it can compile code at run time (Amethyst's Java, emulators). The work is in Rust
/// (NativeTools/prepare/src/jit.rs), over Keep Installed's tunnel: LocalDevVPN on, the pairing file.
///
/// The debugger needs Apple's Developer Disk Image, downloaded once from GitHub and installed on
/// the phone when it isn't (Apple approves it for this phone, so it needs the internet). From
/// iOS 26 the launched app asks the debugger for memory while it runs (Amethyst: when the game
/// starts), so Mobile Studio stays connected in the background, kept running with silent audio,
/// until the app says it's done.
final class JITLauncher {
    static let shared = JITLauncher()

    private let queue = DispatchQueue(label: "com.duocode.jit", qos: .userInitiated)
    /// The app being launched now, if any.
    private(set) var running: String?

    private init() {}

    // MARK: - Developer Disk Image

    /// The iOS 26.4+ (cryptex) Developer Disk Image, from doronz88/DeveloperDiskImage.
    private static let ddiFiles = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
    private static let ddiSource = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Cryptex/"

    private var ddiDirectory: URL {
        let url = LeaseService.shared.leaseDirectory.appendingPathComponent("DDI", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Downloads the files that are missing (blocking: on the JIT queue).
    private func downloadDDI(progress: @escaping (String) -> Void) -> String? {
        for (index, name) in Self.ddiFiles.enumerated() {
            let target = ddiDirectory.appendingPathComponent(name)
            if let size = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? Int, size > 0 { continue }
            DispatchQueue.main.async { progress("Downloading developer tools \(index + 1)/\(Self.ddiFiles.count)") }
            let done = DispatchSemaphore(value: 0)
            var failure: String?
            let task = URLSession.shared.downloadTask(with: URL(string: Self.ddiSource + name)!) { file, response, error in
                defer { done.signal() }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard let file, status == 200 else {
                    failure = "The Developer Disk Image couldn't be downloaded (\(error?.localizedDescription ?? "GitHub answered \(status)"))."
                    return
                }
                try? FileManager.default.removeItem(at: target)
                do { try FileManager.default.moveItem(at: file, to: target) } catch { failure = error.localizedDescription }
            }
            task.resume()
            done.wait()
            if let failure { return failure }
        }
        return nil
    }

    // MARK: - Launching

    /// Whether the app has to be answered while it runs (TXM): from iOS 26.
    private var needsTXMSession: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
    }

    /// Launches `bundleId` with JIT. `progress` gets what's happening; `completion` comes when the
    /// app no longer needs Mobile Studio (it detached, ended, or 30 minutes passed).
    func launch(_ bundleId: String, progress: @escaping (String) -> Void, completion: @escaping (Result<Void, LeaseError>) -> Void) {
        let lease = LeaseService.shared
        guard lease.hasPairingFile else { return completion(.failure(LeaseError("Import a pairing file in Keep Installed first."))) }
        guard running == nil else { return completion(.failure(LeaseError("Another app is being launched with JIT."))) }
        running = bundleId
        let keepAlive = KeepAlive()
        keepAlive.begin()
        let finish = { (result: Result<Void, LeaseError>) in
            DispatchQueue.main.async {
                keepAlive.end()
                self.running = nil
                completion(result)
            }
        }
        queue.async {
            if let error = self.downloadDDI(progress: progress) { return finish(.failure(LeaseError(error))) }
            var request = lease.phoneRequest()
            request["op"] = "launchJIT"
            request["bundleId"] = bundleId
            request["ddi"] = self.ddiDirectory.path
            request["txm"] = self.needsTXMSession
            request["seconds"] = 1800
            let reply = lease.call(request) { event in
                if event["type"] as? String == "progress" {
                    var text = event["stage"] as? String ?? ""
                    if let count = event["requests"] as? Int { text += " (\(count))" }
                    DispatchQueue.main.async { progress(text) }
                }
                return ""
            }
            if let error = reply["error"] as? String { return finish(.failure(LeaseError(error))) }
            finish(.success(()))
        }
    }

    /// Keeps Mobile Studio running in the background while it answers the app: a background task
    /// for the first seconds, and silent audio (mixed with the app's own sound) after that.
    private final class KeepAlive {
        private var task: UIBackgroundTaskIdentifier = .invalid
        private var engine: AVAudioEngine?

        func begin() {
            task = UIApplication.shared.beginBackgroundTask(withName: "Launch with JIT") { [weak self] in self?.endTask() }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, options: [.mixWithOthers])
            try? session.setActive(true)
            let engine = AVAudioEngine()
            let format = engine.outputNode.inputFormat(forBus: 0)
            let silence = AVAudioSourceNode(format: format) { _, _, _, buffers in
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                return noErr
            }
            engine.attach(silence)
            engine.connect(silence, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0
            try? engine.start()
            self.engine = engine
        }

        func end() {
            engine?.stop()
            engine = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            endTask()
        }

        private func endTask() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }
}
