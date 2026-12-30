// Speaks messages and plays the alarm sounds over whatever music is playing, and keeps the plan of what comes when.
import AVFoundation
import UIKit
import UserNotifications

final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    private struct Job { let text: String; let ring: Bool; let until: Date? }
    var settings: [String: Any] = [:]
    private(set) var played = 0
    private let speaker = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?, silence: AVAudioPlayer?
    private var jobs: [(String, Bool, Double)] = [], job: Job?, turn = 0
    /// silent sound that stops ios from pausing the app while the timer runs
    var keepAwake = false { didSet { if keepAwake != oldValue && job == nil { rest() } } }

    override init() {
        super.init()
        speaker.delegate = self
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            // a call or siri took the sound, take it back afterwards
            if let t = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, t == AVAudioSession.InterruptionType.ended.rawValue, let s = self, s.job == nil { s.rest() }
        }
    }

    private func number(_ k: String, _ d: Double) -> Double { (settings[k] as? NSNumber)?.doubleValue ?? d }
    private var level: Float { Float(max(0.05, min(1, number("level", 70) / 100))) }

    func list() -> [[String: String]] {
        AVSpeechSynthesisVoice.speechVoices().map { v in
            let l = Locale.current.localizedString(forIdentifier: v.language) ?? v.language
            return ["id": v.identifier, "lang": l, "title": l + ", " + v.name + (v.quality == .default ? "" : " (better)")]
        }
    }

    func play(_ text: String, ring: Bool, seconds: Double) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty && !ring { return }
        if jobs.count < 6 { jobs.append((t, ring, seconds)) }
        if job == nil { next() } else if job?.until != nil { finish() }
    }

    func stop() { jobs = []; if job != nil { finish() } }

    private func session(duck: Bool) {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: duck ? [.mixWithOthers, .duckOthers] : [.mixWithOthers])
        try? s.setActive(true)
    }

    private func rest() {
        // leaving the session is what brings the music back to full loudness
        silence?.stop()
        silence = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        guard keepAwake else { return }
        session(duck: false)
        silence = try? AVAudioPlayer(data: Tone.wav([Int16](repeating: 0, count: Tone.rate)))
        silence?.numberOfLoops = -1
        silence?.play()
    }

    private func next() {
        guard !jobs.isEmpty else { job = nil; rest(); return }
        let (t, r, s) = jobs.removeFirst()
        job = Job(text: t, ring: r, until: s > 0 ? Date().addingTimeInterval(s) : nil)
        session(duck: true)
        round()
    }

    private func round() {
        guard let j = job else { return }
        turn += 1
        played += 1
        let me = turn
        var wait = 0.0
        if j.ring {
            player = try? AVAudioPlayer(data: Tone.wav(Tone.wave(settings["sound"] as? String ?? "bell")))
            player?.volume = level
            player?.play()
            wait = (player?.duration ?? 0) + 0.15
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in if let s = self, me == s.turn { s.speak(me) } }
    }

    private func speak(_ me: Int) {
        guard let j = job else { return }
        if j.text.isEmpty { after(); return }
        let u = AVSpeechUtterance(string: j.text)
        let picked = (settings["voice"] as? String).flatMap { $0.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: $0) }
        let need = j.text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) } ? "hi" : j.text.unicodeScalars.contains { (0x0A00...0x0A7F).contains($0.value) } ? "pa" : nil
        if let p = picked, need == nil || p.language.hasPrefix(need!) { u.voice = p } else if let n = need { u.voice = AVSpeechSynthesisVoice(language: n + "-IN") }
        u.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(number("rate", 1)))
        u.pitchMultiplier = Float(max(0.5, min(2, number("pitch", 1))))
        u.volume = level
        speaker.speak(u)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6 + 0.18 * Double(j.text.count)) { [weak self] in if let s = self, me == s.turn { s.after() } }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { DispatchQueue.main.async { [weak self] in if self?.job != nil { self?.after() } } }

    private func after() {
        guard let j = job else { return }
        turn += 1
        guard let until = j.until, Date() < until else { finish(); return }
        let me = turn
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in if let s = self, me == s.turn, s.job != nil { s.round() } }
    }

    private func finish() {
        turn += 1
        job = nil
        player?.stop()
        player = nil
        if speaker.isSpeaking { speaker.stopSpeaking(at: .immediate) }
        next()
    }
}

/// bell, digital or rising; never louder than half of full scale because it can play right in someone's ears
enum Tone {
    static let rate = 22050

    static func wave(_ kind: String) -> [Int16] {
        let notes: [(Double, Double, Double, Double)] // start, length, hz, decay
        switch kind {
        case "digital": notes = [0, 0.16, 0.32, 0.8, 0.96, 1.12].map { ($0, 0.09, 1320.0, 0.0) }
        case "rising": notes = [(0, 0.6, 523.25, 5), (0.28, 0.6, 659.25, 5), (0.56, 0.6, 783.99, 5), (0.84, 1.1, 1046.5, 4)]
        default: notes = [(0, 1.4, 659.25, 3), (0.55, 1.6, 523.25, 2.6)]
        }
        let end = notes.map { $0.0 + $0.1 }.max() ?? 0
        var mix = [Double](repeating: 0, count: Int(end * Double(rate)))
        for (at, length, hz, decay) in notes {
            let first = Int(at * Double(rate)), count = Int(length * Double(rate))
            for i in 0..<count where first + i < mix.count {
                let t = Double(i) / Double(rate)
                let edge = min(1, min(t / 0.012, (length - t) / 0.03))
                let w = 2 * Double.pi * hz * t
                let tone: Double = sin(w) + 0.28 * sin(2 * w) + 0.1 * sin(3.01 * w)
                mix[first + i] += edge * exp(-decay * t) * tone
            }
        }
        let peak = max(1e-9, mix.map { abs($0) }.max() ?? 1)
        return mix.map { Int16($0 / peak * 16000) }
    }

    static func wav(_ s: [Int16]) -> Data {
        var d = Data()
        func four(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func two(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); four(36 + s.count * 2); d.append(contentsOf: Array("WAVEfmt ".utf8))
        four(16); two(1); two(1); four(rate); four(rate * 2); two(2); two(16)
        d.append(contentsOf: Array("data".utf8)); four(s.count * 2)
        s.withUnsafeBufferPointer { d.append($0) }
        return d
    }
}

/// What should be said and when. While the app runs it speaks; if ios paused or closed it, a notification comes instead.
final class Plan {
    private struct Event { let at: Date; let text: String; let ring: Bool; let seconds: Double; let only: Bool; let title: String; var id: String { "plan-\(Int(at.timeIntervalSince1970 * 1000))-\(title)" } }
    private let voice: Voice, link: Link
    private var events: [Event] = [], timer: Timer?, allowed = false
    var count: Int { events.count }
    private let center = UNUserNotificationCenter.current()

    init(voice: Voice, link: Link) {
        self.voice = voice
        self.link = link
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        center.getNotificationSettings { s in let ok = s.authorizationStatus == .authorized; DispatchQueue.main.async { self.allowed = ok } }
    }

    func set(_ list: [[String: Any]], keep: Bool) {
        tick() // whatever is due right now must not get lost in the swap
        events = list.compactMap { e in
            guard let ms = (e["at"] as? NSNumber)?.doubleValue else { return nil }
            let d = Date(timeIntervalSince1970: ms / 1000)
            guard d > Date() else { return nil }
            return Event(at: d, text: e["text"] as? String ?? "", ring: e["ring"] as? Bool ?? false, seconds: (e["seconds"] as? NSNumber)?.doubleValue ?? 0, only: e["only"] as? Bool ?? false, title: e["title"] as? String ?? "Buds Control")
        }.sorted { $0.at < $1.at }
        voice.keepAwake = keep && Core.background
        center.removeAllPendingNotificationRequests()
        guard !events.isEmpty, ProcessInfo.processInfo.environment["BUDS_SELFTEST"] == nil else { return }
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in DispatchQueue.main.async { self.allowed = ok; if ok { self.backUp() } } }
    }

    private func backUp() {
        let sound = alarmFile()
        // three seconds late, so the spoken one has time to cancel it; ios keeps at most 64
        for e in events.prefix(60) where !e.only {
            let c = UNMutableNotificationContent()
            c.title = e.title
            c.body = e.text
            c.sound = e.ring ? sound : .default
            center.add(UNNotificationRequest(identifier: e.id, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, e.at.timeIntervalSinceNow + 3), repeats: false)))
        }
    }

    private func alarmFile() -> UNNotificationSound {
        let kind = voice.settings["sound"] as? String ?? "bell"
        guard ["bell", "digital", "rising"].contains(kind), let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return .default }
        let dir = lib.appendingPathComponent("Sounds"), f = dir.appendingPathComponent(kind + ".wav")
        if !FileManager.default.fileExists(atPath: f.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let once = Tone.wave(kind), gap = [Int16](repeating: 0, count: Tone.rate / 2)
            guard (try? Tone.wav(once + gap + once + gap + once).write(to: f)) != nil else { return .default }
        }
        return UNNotificationSound(named: UNNotificationSoundName(kind + ".wav"))
    }

    private func tick() {
        let now = Date()
        while let e = events.first, e.at <= now {
            events.removeFirst()
            if e.only && !link.ready { continue }
            let late = now.timeIntervalSince(e.at)
            // later than this the notification has already told them
            if late > (allowed && !e.only ? 2.5 : 120) { continue }
            center.removePendingNotificationRequests(withIdentifiers: [e.id])
            voice.play(e.text, ring: e.ring, seconds: e.seconds)
            if UIApplication.shared.applicationState != .active && allowed {
                let c = UNMutableNotificationContent()
                c.title = e.title
                c.body = e.text
                center.add(UNNotificationRequest(identifier: "now", content: c, trigger: nil))
            }
        }
    }
}
