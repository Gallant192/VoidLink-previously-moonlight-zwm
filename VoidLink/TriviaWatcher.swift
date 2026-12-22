//
//  TriviaWatcher.swift
//  VoidLink (personal build)
//
//  Watches a chosen part of the streamed picture and alerts the player. The anti-macro check gets a siren
//  that lasts until the player stops it or the popup closes; any other block of new text gets a normal alert.
//  It never sends input: the player answers everything themselves.
//

import UIKit
import AVFoundation
import AudioToolbox
import CoreImage
import Vision
import UserNotifications

@objc public final class TriviaWatcher: NSObject, UNUserNotificationCenterDelegate {
    @objc public static let shared = TriviaWatcher()

    // MARK: Settings

    private static let areaKey = "triviaWatchArea"
    private static let keywordsKey = "triviaWatchKeywords"
    private static let popupID = "trivia-popup"
    private static let stoppedID = "trivia-stopped"
    private static let testID = "trivia-test"
    private static let categoryID = "trivia-category"
    private static let stopActionID = "trivia-stop-alert"

    private let sampleInterval: CFTimeInterval = 1.0
    private let minimumNewLetters = 20
    private let maximumSavedPopups = 100

    /// Watched area as fractions of the video, origin at the top left.
    var area: CGRect {
        get {
            if let values = UserDefaults.standard.array(forKey: Self.areaKey) as? [Double], values.count == 4 {
                return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            }
            return CGRect(x: 0.2, y: 0.15, width: 0.6, height: 0.6)
        }
        set {
            UserDefaults.standard.set([newValue.minX, newValue.minY, newValue.width, newValue.height].map { Double($0) },
                                      forKey: Self.areaKey)
            queue.async { self.resetDetection() }
        }
    }

    private var keywords: [String] {
        (UserDefaults.standard.string(forKey: Self.keywordsKey) ?? "")
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private enum PopupKind {
        case antiMacro
        case other
    }

    /// Fixed wording of the anti-macro popup. Two of them have to match, so a chat line can't set it off.
    private static let antiMacroPhrases = [
        "anti macro", "illegal macro", "macro program", "respond to the question", "respond to question",
        "input it correctly", "game will be shutdown", "account recovery", "remaining count", "please input the value"
    ]

    // MARK: State shared with the video decoder (guarded by lock)

    private let lock = NSLock()
    private var active = false
    private var busy = false
    private var nextSampleAt: CFTimeInterval = 0
    private var lastFrameAt: CFTimeInterval = 0
    private var lastReadAt: CFTimeInterval = 0
    private var snapshotHandler: ((UIImage?) -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Detection state (only touched on queue)

    private let queue = DispatchQueue(label: "voidlink.trivia-watch", qos: .utility)
    // Software rendering, because GPU work is not allowed while the app is in the background.
    private lazy var imageContext = CIContext(options: [.useSoftwareRenderer: true])
    private var lastGrid: [UInt8]?
    private var lastRecognitionAt: CFTimeInterval = 0
    private var recentWords: [Set<String>] = []
    private var pendingWords: Set<String>?
    private var popupWords: Set<String>?
    private var popupMisses = 0
    private var antiMacroVisible = false

    // MARK: Main-thread state

    private var healthTimer: Timer?
    private var repeatTimer: Timer?
    private var repeatCount = 0
    private var siren: AVAudioPlayer?
    private var alarmOverlay: AlarmOverlayView?

    // MARK: Video input

    /// Called for every decoded frame, so it must return quickly.
    @objc(consumePixelBuffer:)
    public static func consume(_ pixelBuffer: CVPixelBuffer) {
        shared.consume(pixelBuffer)
    }

    private func consume(_ pixelBuffer: CVPixelBuffer) {
        let now = CACurrentMediaTime()
        lock.lock()
        lastFrameAt = now
        let snapshot = snapshotHandler
        snapshotHandler = nil
        let isDue = active && !busy && now >= nextSampleAt
        if isDue {
            busy = true
            nextSampleAt = now + sampleInterval
        }
        lock.unlock()

        guard snapshot != nil || isDue else { return }
        queue.async {
            autoreleasepool {
                if let snapshot = snapshot {
                    let image = self.render(pixelBuffer, area: CGRect(x: 0, y: 0, width: 1, height: 1))
                    DispatchQueue.main.async { snapshot(image.map { UIImage(cgImage: $0) }) }
                }
                if isDue {
                    self.examine(pixelBuffer)
                    self.locked { self.busy = false }
                }
            }
        }
    }

    private func render(_ pixelBuffer: CVPixelBuffer, area: CGRect) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let size = image.extent.size
        // Core Image has its origin at the bottom left.
        let crop = CGRect(x: area.minX * size.width,
                          y: (1 - area.maxY) * size.height,
                          width: area.width * size.width,
                          height: area.height * size.height)
            .integral
            .intersection(image.extent)
        guard crop.width >= 16, crop.height >= 16 else { return nil }
        return imageContext.createCGImage(image, from: crop)
    }

    // MARK: Detection

    private func resetDetection() {
        lastGrid = nil
        lastRecognitionAt = 0
        recentWords = []
        pendingWords = nil
        popupWords = nil
        popupMisses = 0
        antiMacroVisible = false
    }

    private static func isAntiMacro(_ lines: [String]) -> Bool {
        let text = lines.joined(separator: " ")
            .lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return antiMacroPhrases.filter { text.contains($0) }.count >= 2
    }

    private func examine(_ pixelBuffer: CVPixelBuffer) {
        guard locked({ active }), let image = render(pixelBuffer, area: area) else { return }
        let now = CACurrentMediaTime()

        // Cheap check first: only read the text again when the picture changed.
        let grid = brightnessGrid(of: image)
        let changed = lastGrid.map { changedFraction($0, grid) > 0.08 } ?? true
        let mustRead = pendingWords != nil || popupWords != nil || antiMacroVisible || now - lastRecognitionAt > 5
        guard changed || mustRead else {
            locked { lastReadAt = now }
            return
        }

        guard let lines = recognizeText(in: image) else { return }
        lastGrid = grid
        lastRecognitionAt = now
        locked { lastReadAt = now }
        let words = Self.words(in: lines)

        // The anti-macro check comes first: one reading is enough, whatever else is going on.
        if Self.isAntiMacro(lines) {
            popupMisses = 0
            guard !antiMacroVisible else { return }
            antiMacroVisible = true
            pendingWords = nil
            popupWords = nil
            save(popup: nil, screen: nil, lines: ["Anti-macro check"])
            DispatchQueue.main.async { self.beginAlert(.antiMacro, text: "") }
            return
        }
        if antiMacroVisible {
            popupMisses += 1
            if popupMisses >= 2 {
                antiMacroVisible = false
                popupMisses = 0
                remember(words)
                DispatchQueue.main.async { self.popupClosed() }
            }
            return
        }

        if let popup = popupWords {
            let stillThere = Self.overlap(of: popup, with: words) >= 0.4
            popupMisses = stillThere ? 0 : popupMisses + 1
            if popupMisses >= 2 {
                popupWords = nil
                popupMisses = 0
                remember(words)
                DispatchQueue.main.async { self.popupClosed() }
            }
            return
        }

        // The first reading is only used to learn what normally sits in this area.
        guard !recentWords.isEmpty else {
            remember(words)
            return
        }

        let known = recentWords.reduce(into: Set<String>()) { $0.formUnion($1) }
        let newWords = words.subtracting(known)
        let requiredWords = keywords
        let fullText = lines.joined(separator: " ").lowercased()
        let hasNewText = newWords.reduce(0) { $0 + $1.count } >= minimumNewLetters
        let matches = requiredWords.isEmpty
            ? hasNewText
            : !newWords.isEmpty && requiredWords.contains { fullText.contains($0) }

        guard matches else {
            pendingWords = nil
            remember(words)
            return
        }

        // The same text has to be there on two readings, which ignores damage numbers and name tags.
        if let pending = pendingWords, Self.overlap(of: pending, with: newWords) >= 0.5 {
            pendingWords = nil
            popupWords = newWords
            popupMisses = 0
            let screen = render(pixelBuffer, area: CGRect(x: 0, y: 0, width: 1, height: 1))
            save(popup: image, screen: screen, lines: lines)
            DispatchQueue.main.async { self.beginAlert(.other, text: lines.joined(separator: " ")) }
        } else {
            pendingWords = newWords
        }
    }

    private func remember(_ words: Set<String>) {
        recentWords.append(words)
        if recentWords.count > 10 { recentWords.removeFirst() }
    }

    private func recognizeText(in image: CGImage) -> [String]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            NSLog("Trivia watch could not read text: %@", error.localizedDescription)
            return nil
        }
        let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
        return observations.compactMap { observation in
            guard let best = observation.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
            return best.string
        }
    }

    private static func words(in lines: [String]) -> Set<String> {
        Set(lines.joined(separator: " ")
            .lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count >= 3 })
    }

    private static func overlap(of expected: Set<String>, with actual: Set<String>) -> Double {
        guard !expected.isEmpty else { return 0 }
        return Double(expected.intersection(actual).count) / Double(expected.count)
    }

    private func brightnessGrid(of image: CGImage) -> [UInt8] {
        let width = 32, height = 18
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    private func changedFraction(_ first: [UInt8], _ second: [UInt8]) -> Double {
        let changed = zip(first, second).filter { abs(Int($0) - Int($1)) > 18 }.count
        return Double(changed) / Double(max(first.count, 1))
    }

    // MARK: Saved popups

    static var folder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("TriviaWatch", isDirectory: true)
    }

    /// Newest first. Each saved popup has a text file and up to two pictures with the same name.
    static func savedPopups() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func files(for popup: URL) -> [URL] {
        let base = popup.deletingPathExtension().path
        return [popup, URL(fileURLWithPath: base + "_popup.jpg"), URL(fileURLWithPath: base + "_screen.jpg")]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func save(popup: CGImage?, screen: CGImage?, lines: [String]) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = formatter.string(from: Date())
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            // Must stay writable while the phone is locked.
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            if let popup = popup, let data = UIImage(cgImage: popup).jpegData(compressionQuality: 0.9) {
                try data.write(to: Self.folder.appendingPathComponent(name + "_popup.jpg"), options: options)
            }
            if let screen = screen, let data = UIImage(cgImage: screen).jpegData(compressionQuality: 0.8) {
                try data.write(to: Self.folder.appendingPathComponent(name + "_screen.jpg"), options: options)
            }
            try Data(lines.joined(separator: "\n").utf8)
                .write(to: Self.folder.appendingPathComponent(name + ".txt"), options: options)
        } catch {
            NSLog("Trivia watch could not save a popup: %@", error.localizedDescription)
        }
        for old in Self.savedPopups().dropFirst(maximumSavedPopups) {
            Self.files(for: old).forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    // MARK: Start and stop (main thread)

    private func start(from presenter: UIViewController) {
        prepareNotifications { allowed in
            if !allowed {
                // The siren doesn't depend on notifications, so keep watching.
                self.message(in: presenter, title: "Watching with the siren only",
                             text: "Notifications are off or blocked, so there will be no banner and no warning if watching stops while the app is closed.")
            }
            self.queue.async { self.resetDetection() }
            let startedAt = CACurrentMediaTime()
            self.locked {
                self.active = true
                self.nextSampleAt = 0
                self.lastReadAt = 0
            }
            self.healthTimer?.invalidate()
            let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.checkHealth() }
            RunLoop.main.add(timer, forMode: .common)
            self.healthTimer = timer
            self.scheduleStoppedWarning()

            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak presenter] in
                let state = self.locked { (self.active, self.lastFrameAt) }
                guard state.0, state.1 < startedAt, let presenter = presenter else { return }
                self.stop()
                self.message(in: presenter, title: "No picture to watch",
                             text: "Set Frame Pacing to Queue Buffering in VoidLink's settings, reconnect, and start watching again.")
            }
        }
    }

    @objc public func stop() {
        locked { active = false }
        healthTimer?.invalidate()
        healthTimer = nil
        popupClosed()
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.stoppedID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.stoppedID])
    }

    /// While readings keep succeeding, the "stopped" warning is pushed further into the future.
    /// If the stream drops, the phone stops decoding, or iOS suspends the app, it goes off by itself.
    private func checkHealth() {
        let state = locked { (active, lastReadAt) }
        guard state.0, CACurrentMediaTime() - state.1 < 20 else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.stoppedID])
        scheduleStoppedWarning()
    }

    private func scheduleStoppedWarning() {
        let content = UNMutableNotificationContent()
        content.title = "Popup watch stopped"
        content.body = "It can't see the game, so it would miss an anti-macro check. Open the app."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.stoppedID, content: content, trigger: trigger))
    }

    // MARK: Alerts (main thread)

    private func prepareNotifications(_ completion: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let stopAction = UNNotificationAction(identifier: Self.stopActionID, title: "Stop this alert", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryID, actions: [stopAction], intentIdentifiers: [], options: [])
        ])
        center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
            DispatchQueue.main.async { completion(allowed) }
        }
    }

    private func beginAlert(_ kind: PopupKind, text: String) {
        guard locked({ active }) else { return }
        endAlert()
        repeatCount = 0
        if kind == .antiMacro {
            // Repeating buttons wait, so they don't type into the answer box.
            OnScreenWidgetView.autoTapSuspended = true
            startSiren()
            showOverlay()
        }
        postPopupAlert(kind, text: text)
        let timer = Timer(timeInterval: kind == .antiMacro ? 3 : 4, repeats: true) { [weak self] timer in
            guard let self = self else { return timer.invalidate() }
            self.repeatCount += 1
            // Ordinary popups give up after two minutes. The anti-macro check never does.
            guard kind == .antiMacro || self.repeatCount < 30 else {
                timer.invalidate()
                self.repeatTimer = nil
                return
            }
            self.postPopupAlert(kind, text: text)
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    /// Silences the alert. Repeating buttons stay paused until the popup itself is gone.
    private func endAlert() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        siren?.stop()
        siren = nil
        alarmOverlay?.removeFromSuperview()
        alarmOverlay = nil
    }

    private func popupClosed() {
        endAlert()
        OnScreenWidgetView.autoTapSuspended = false
    }

    private func startSiren() {
        do {
            // Uses the stream's playback audio session, so it is heard in silent mode too.
            let player = try AVAudioPlayer(data: Self.sirenSound)
            player.numberOfLoops = -1
            player.volume = 1
            if !player.play() { NSLog("Popup watch could not play the siren") }
            siren = player
        } catch {
            NSLog("Popup watch could not load the siren: %@", error.localizedDescription)
        }
    }

    /// One second of a two-tone siren as a 16-bit mono WAV file.
    private static let sirenSound: Data = {
        let rate = 22050
        var samples = Data(capacity: rate * 2)
        var phase = 0.0
        for index in 0..<rate {
            phase += (index < rate / 2 ? 960.0 : 1280.0) / Double(rate)
            let value = Int16(sin(phase * 2 * .pi) >= 0 ? 24000 : -24000)
            withUnsafeBytes(of: value.littleEndian) { samples.append(contentsOf: $0) }
        }
        var wav = Data()
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); append32(36 + samples.count)
        wav.append(contentsOf: Array("WAVEfmt ".utf8)); append32(16)
        append16(1); append16(1); append32(rate); append32(rate * 2); append16(2); append16(16)
        wav.append(contentsOf: Array("data".utf8)); append32(samples.count)
        wav.append(samples)
        return wav
    }()

    private func showOverlay() {
        guard let window = StreamFrameViewController.sharedInstance()?.viewIfLoaded?.window else { return }
        let overlay = AlarmOverlayView(frame: window.bounds) { [weak self] in self?.endAlert() }
        window.addSubview(overlay)
        alarmOverlay = overlay
    }

    private func postPopupAlert(_ kind: PopupKind, text: String) {
        let content = UNMutableNotificationContent()
        content.title = kind == .antiMacro ? "Anti-macro check: answer now" : "Popup in the game"
        content.body = kind == .antiMacro ? "Open the stream and type the answer." : String(text.prefix(300))
        content.sound = .default
        content.categoryIdentifier = Self.categoryID
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.popupID])
        center.add(UNNotificationRequest(identifier: Self.popupID, content: content, trigger: nil))
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    /// Plays the real siren for a few seconds, after a delay so the phone can be locked first.
    private func scheduleTestAlert(from presenter: UIViewController) {
        prepareNotifications { allowed in
            if !allowed {
                self.message(in: presenter, title: "Notifications are off or blocked",
                             text: "Only the siren will play.")
            }
            let content = UNMutableNotificationContent()
            content.title = "Anti-macro check: answer now"
            content.body = "This is a test."
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: Self.testID, content: content, trigger: trigger))
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                guard self.siren == nil else { return }
                self.startSiren()
                self.showOverlay()
                let testSiren = self.siren
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    guard let testSiren = testSiren, self.siren === testSiren else { return }
                    self.endAlert()
                }
            }
        }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       didReceive response: UNNotificationResponse,
                                       withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            // Opening the alert or pressing Stop both mean it was noticed.
            if response.notification.request.identifier == Self.popupID { self.endAlert() }
            completionHandler()
        }
    }

    // MARK: Menu (main thread)

    @objc public func showMenu(in presenter: UIViewController) {
        let state = locked { (active, lastReadAt) }
        let savedCount = Self.savedPopups().count
        var status = "Not watching"
        if state.0 {
            status = state.1 == 0
                ? "Watching, first check pending"
                : "Watching, last check \(Int(CACurrentMediaTime() - state.1)) s ago"
        }
        let menu = UIAlertController(title: "Popup watch", message: "\(status)\nSaved popups: \(savedCount)",
                                     preferredStyle: .alert)
        if repeatTimer != nil || siren != nil {
            menu.addAction(UIAlertAction(title: "Stop this alert", style: .default) { _ in self.endAlert() })
        }
        if state.0 {
            menu.addAction(UIAlertAction(title: "Stop watching", style: .destructive) { _ in self.stop() })
        } else {
            menu.addAction(UIAlertAction(title: "Start watching", style: .default) { _ in self.start(from: presenter) })
        }
        menu.addAction(UIAlertAction(title: "Set watch area", style: .default) { _ in self.chooseArea(from: presenter) })
        menu.addAction(UIAlertAction(title: "Filter other popups by words", style: .default) { _ in
            self.editKeywords(from: presenter)
        })
        menu.addAction(UIAlertAction(title: "Saved popups", style: .default) { _ in
            let list = UINavigationController(rootViewController: TriviaSavedPopupsViewController(style: .plain))
            list.modalPresentationStyle = .overFullScreen
            presenter.present(list, animated: true)
        })
        menu.addAction(UIAlertAction(title: "Test siren in 5 seconds", style: .default) { _ in
            self.scheduleTestAlert(from: presenter)
        })
        menu.addAction(UIAlertAction(title: "Close", style: .cancel))
        presenter.present(menu, animated: true)
    }

    private func editKeywords(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Filter other popups by words",
            message: "Anti-macro checks always alert. For anything else, alert only when it shows one of these words, separated by commas. Leave empty to alert on any new block of text.",
            preferredStyle: .alert)
        alert.addTextField { field in
            field.text = UserDefaults.standard.string(forKey: Self.keywordsKey)
            field.placeholder = "trivia, quiz"
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak alert] _ in
            UserDefaults.standard.set(alert?.textFields?.first?.text ?? "", forKey: Self.keywordsKey)
        })
        presenter.present(alert, animated: true)
    }

    private func chooseArea(from presenter: UIViewController) {
        var finished = false
        locked {
            snapshotHandler = { [weak presenter] image in
                guard !finished else { return }
                finished = true
                guard let presenter = presenter, let image = image else { return }
                let picker = TriviaAreaViewController(image: image, area: self.area) { self.area = $0 }
                picker.modalPresentationStyle = .overFullScreen
                presenter.present(picker, animated: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak presenter] in
            guard !finished else { return }
            finished = true
            self.locked { self.snapshotHandler = nil }
            guard let presenter = presenter else { return }
            self.message(in: presenter, title: "No picture to watch",
                         text: "Set Frame Pacing to Queue Buffering in VoidLink's settings, reconnect, and try again.")
        }
    }

    private func message(in presenter: UIViewController, title: String, text: String) {
        let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        presenter.present(alert, animated: true)
    }
}

// MARK: - On-screen alarm

/// Flashing red frame with a stop button. Touches anywhere else go through to the stream.
final class AlarmOverlayView: UIView {
    private let stopButton = UIButton(type: .system)
    private let frameLayer = CALayer()
    private let onStop: () -> Void

    init(frame: CGRect, onStop: @escaping () -> Void) {
        self.onStop = onStop
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        frameLayer.borderColor = UIColor.systemRed.cgColor
        frameLayer.borderWidth = 14
        layer.addSublayer(frameLayer)
        let flash = CABasicAnimation(keyPath: "opacity")
        flash.fromValue = 1.0
        flash.toValue = 0.3
        flash.duration = 0.5
        flash.autoreverses = true
        flash.repeatCount = .infinity
        flash.isRemovedOnCompletion = false
        frameLayer.add(flash, forKey: "flash")

        stopButton.setTitle("Anti-macro check. Stop alarm", for: .normal)
        stopButton.setTitleColor(.white, for: .normal)
        stopButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        stopButton.backgroundColor = UIColor(red: 0.7, green: 0, blue: 0, alpha: 1)
        stopButton.layer.cornerRadius = 12
        stopButton.contentEdgeInsets = UIEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        stopButton.addTarget(self, action: #selector(stopTapped), for: .touchUpInside)
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stopButton)
        NSLayoutConstraint.activate([
            stopButton.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 20),
            stopButton.centerXAnchor.constraint(equalTo: centerXAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        frameLayer.frame = bounds
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    @objc private func stopTapped() { onStop() }
}

// MARK: - Choosing the area

/// Shows a still of the stream; dragging a finger draws the area to watch.
final class TriviaAreaViewController: UIViewController {
    private let image: UIImage
    private var area: CGRect
    private let onSave: (CGRect) -> Void
    private let imageView = UIImageView()
    private let box = UIView()
    private var dragStart = CGPoint.zero

    init(image: UIImage, area: CGRect, onSave: @escaping (CGRect) -> Void) {
        self.image = image
        self.area = area
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        imageView.image = image
        imageView.contentMode = .scaleToFill
        view.addSubview(imageView)

        box.layer.borderColor = UIColor.systemYellow.cgColor
        box.layer.borderWidth = 3
        box.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.15)
        box.isUserInteractionEnabled = false
        view.addSubview(box)
        view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))

        let hint = UILabel()
        hint.text = "Drag a box where the popup appears"
        hint.textColor = .white
        hint.font = .preferredFont(forTextStyle: .headline)
        hint.adjustsFontSizeToFitWidth = true
        let cancel = makeButton("Cancel", color: .darkGray, action: #selector(cancelTapped))
        let save = makeButton("Save", color: .systemBlue, action: #selector(saveTapped))
        let bar = UIStackView(arrangedSubviews: [cancel, hint, save])
        bar.spacing = 16
        bar.alignment = .center
        bar.isLayoutMarginsRelativeArrangement = true
        bar.layoutMargins = UIEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        bar.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        bar.layer.cornerRadius = 12
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            bar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bar.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -16)
        ])
    }

    private func makeButton(_ title: String, color: UIColor, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        button.backgroundColor = color
        button.layer.cornerRadius = 10
        button.widthAnchor.constraint(equalToConstant: 88).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        imageView.frame = AVMakeRect(aspectRatio: image.size, insideRect: view.bounds)
        showArea()
    }

    private func showArea() {
        let frame = imageView.frame
        box.frame = CGRect(x: frame.minX + area.minX * frame.width,
                           y: frame.minY + area.minY * frame.height,
                           width: area.width * frame.width,
                           height: area.height * frame.height)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        let frame = imageView.frame
        guard frame.width > 0, frame.height > 0 else { return }
        let location = gesture.location(in: view)
        let point = CGPoint(x: min(max((location.x - frame.minX) / frame.width, 0), 1),
                            y: min(max((location.y - frame.minY) / frame.height, 0), 1))
        if gesture.state == .began {
            dragStart = point
            return
        }
        let candidate = CGRect(x: min(dragStart.x, point.x), y: min(dragStart.y, point.y),
                               width: abs(point.x - dragStart.x), height: abs(point.y - dragStart.y))
        guard candidate.width >= 0.05, candidate.height >= 0.05 else { return }
        area = candidate
        showArea()
    }

    @objc private func cancelTapped() { dismiss(animated: true) }

    @objc private func saveTapped() {
        onSave(area)
        dismiss(animated: true)
    }
}

// MARK: - Saved popups list

final class TriviaSavedPopupsViewController: UITableViewController {
    private var popups: [URL] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Saved popups"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self,
                                                           action: #selector(doneTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .action, target: self,
                                                            action: #selector(shareAllTapped))
        reload()
    }

    private func reload() {
        popups = TriviaWatcher.savedPopups()
        navigationItem.rightBarButtonItem?.isEnabled = !popups.isEmpty
        let empty = UILabel()
        empty.text = "Nothing saved yet"
        empty.textAlignment = .center
        empty.textColor = .secondaryLabel
        tableView.backgroundView = popups.isEmpty ? empty : nil
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { popups.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "popup")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "popup")
        let popup = popups[indexPath.row]
        cell.textLabel?.text = popup.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: "  ")
        cell.detailTextLabel?.text = (try? String(contentsOf: popup, encoding: .utf8)) ?? ""
        cell.detailTextLabel?.numberOfLines = 4
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        share(TriviaWatcher.files(for: popups[indexPath.row]), from: tableView.cellForRow(at: indexPath))
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle,
                            forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete else { return }
        TriviaWatcher.files(for: popups[indexPath.row]).forEach { try? FileManager.default.removeItem(at: $0) }
        reload()
    }

    private func share(_ files: [URL], from source: UIView?) {
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = source ?? view
        sheet.popoverPresentationController?.sourceRect = (source ?? view).bounds
        present(sheet, animated: true)
    }

    @objc private func doneTapped() { dismiss(animated: true) }
    @objc private func shareAllTapped() { share(popups.flatMap { TriviaWatcher.files(for: $0) }, from: nil) }
}
