import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Live-Text beim Diktat (Prototyp, `feature/live-text`): Apples SpeechAnalyzer erkennt mit, während man spricht,
/// und eine kleine Zeile neben dem Diktat-Symbol zeigt den vorläufigen Text. **Nur Vorschau** – eingefügt wird
/// weiterhin der Whisper-Text aus dem Diktat-Dienst. Abschaltbar (UserDefaults `dictationLiveText`, Standard aus).
///
/// Modul wählbar für den Vergleich (`dictationLiveModel`): "speech" = SpeechTranscriber (progressiveTranscription,
/// Standard – gemessen am besten), "dictation" = DictationTranscriber (progressiveShortDictation, mit Satzzeichen),
/// "dictation-long" = DictationTranscriber (progressiveLongDictation).
/// Messungen und Empfehlung: `bench/LIVETEXT.md`.
@MainActor
final class LivePreview: ObservableObject {
    @Published private(set) var confirmed = ""     // endgültig erkannter Teil
    @Published private(set) var volatile = ""      // vorläufiger Teil, ändert sich noch
    var text: String { [confirmed, volatile].filter { !$0.isEmpty }.joined(separator: " ") }

    static var enabled: Bool { UserDefaults.standard.object(forKey: "dictationLiveText") as? Bool ?? false }
    static var model: String { UserDefaults.standard.string(forKey: "dictationLiveModel") ?? "speech" }
    static var available: Bool { if #available(macOS 26, *) { return true } else { return false } }

    /// Messwerte eines Durchgangs (Zeiten ab Beginn der Aufnahme).
    struct Stats {
        var firstWordsMs: Int?
        var updates = 0
        var changedWords = 0          // Wörter, die schon zu sehen waren und danach anders dastanden (Flackern)
        var shownAtEnd = ""           // was beim Loslassen zu sehen war
        var startMs = 0               // Aufbau bis zur Annahme des ersten Puffers
    }
    private(set) var stats = Stats()
    private var t0 = Date()
    private var session: AnyObject?   // LiveSession (macOS 26)
    private var next: AnyObject?      // vorbereitet für das nächste Diktat
    private var lastShown: [Substring] = []
    var onChange: (() -> Void)?

    /// Sprachpaket und Analyzer vorab bereitlegen – der Aufbau kostet sonst beim ersten Diktat Zeit.
    func prewarm(language: String) {
        guard #available(macOS 26, *), next == nil else { return }
        let model = Self.model
        Task {
            let t = Date()
            if let s = await LiveSession.make(language: language, model: model) {
                if self.next == nil { self.next = s } else { s.cancel() }
                appLog(String(format: "Live-Text: vorbereitet (%@, %.0f ms)", model, Date().timeIntervalSince(t) * 1000))
            }
        }
    }

    /// Beginn eines Diktats. Liefert die Funktion, an die DictationCapture die 16-kHz-Puffer gibt (beliebiger Thread).
    func begin(language: String) -> (([Float]) -> Void)? {
        guard #available(macOS 26, *) else { return nil }
        end()
        t0 = Date(); stats = Stats(); lastShown = []
        confirmed = ""; volatile = ""
        let box = FeedBox()
        let prepared = next as? LiveSession; next = nil
        let model = Self.model
        Task { [self] in                    // stark: der Aufbau dauert nur bis zum ersten Ergebnis
            let s: LiveSession?
            if let prepared, prepared.language == language, prepared.model == model { s = prepared }
            else { prepared?.cancel(); s = await LiveSession.make(language: language, model: model) }
            guard let s else { return }
            guard box.isOpen else { s.cancel(); return }   // inzwischen schon losgelassen
            self.session = s
            self.stats.startMs = Int(Date().timeIntervalSince(self.t0) * 1000)
            s.onResult = { [weak self] text, isFinal in Task { @MainActor in self?.apply(text, isFinal: isFinal) } }
            s.start()
            box.attach(s)
        }
        currentBox = box
        return { samples in box.feed(samples) }
    }
    private var currentBox: FeedBox?

    /// Ende des Diktats: Analyse abbrechen (das Ergebnis brauchen wir nicht), Messwerte festhalten, nächsten Durchgang vorbereiten.
    @discardableResult
    func end(prepareNext language: String? = nil) -> Stats {
        stats.shownAtEnd = text
        currentBox?.close(); currentBox = nil
        if #available(macOS 26, *) { (session as? LiveSession)?.cancel() }
        session = nil
        let s = stats
        if let language { prewarm(language: language) }
        return s
    }

    func discardPrepared() {
        if #available(macOS 26, *) { (next as? LiveSession)?.cancel() }
        next = nil
    }

    func clear() { confirmed = ""; volatile = ""; onChange?() }

    private func apply(_ t: String, isFinal: Bool) {
        guard session != nil else { return }
        let t = t.trimmingCharacters(in: .whitespaces)
        if isFinal { confirmed = [confirmed, t].filter { !$0.isEmpty }.joined(separator: " "); volatile = "" }
        else { volatile = t }
        stats.updates += 1
        let shown = text.split(separator: " ")
        if stats.firstWordsMs == nil, !shown.isEmpty { stats.firstWordsMs = Int(Date().timeIntervalSince(t0) * 1000) }
        // Flackern: Wörter, die schon standen und jetzt anders sind (Anhängen zählt nicht).
        let common = zip(lastShown, shown).prefix { $0.0 == $0.1 }.count
        stats.changedWords += min(lastShown.count, shown.count) - common
        lastShown = shown
        onChange?()
    }
}

/// Puffer kommen vom Tap-Thread, bevor der Analyzer bereit ist: bis dahin sammeln, dann nachreichen.
final class FeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Float] = []
    private var sink: (([Float]) -> Void)?
    private var open = true
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    func feed(_ s: [Float]) {
        lock.lock(); defer { lock.unlock() }
        guard open else { return }
        if let sink { sink(s) } else { pending += s }
    }
    @available(macOS 26, *)
    func attach(_ session: LiveSession) {
        lock.lock(); defer { lock.unlock() }
        sink = { session.feed($0) }
        if !pending.isEmpty { session.feed(pending); pending = [] }
    }
    func close() { lock.lock(); open = false; sink = nil; pending = []; lock.unlock() }
}

/// Ein Durchgang SpeechAnalyzer: Eingabe als AsyncStream, Ergebnisse als (Text, endgültig).
@available(macOS 26, *)
final class LiveSession: @unchecked Sendable {
    let language: String, model: String
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let module: any SpeechModule
    private let stream: AsyncStream<AnalyzerInput>
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var tasks: [Task<Void, Never>] = []
    var onResult: ((String, Bool) -> Void)?

    private init(language: String, model: String, analyzer: SpeechAnalyzer, module: any SpeechModule, format: AVAudioFormat) {
        self.language = language; self.model = model; self.analyzer = analyzer; self.module = module; self.format = format
        (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        if format != inFmt { converter = AVAudioConverter(from: inFmt, to: format) }
    }

    static func make(language: String, model: String) async -> LiveSession? {
        let want = Locale(identifier: language == "en" ? "en-US" : "de-DE")
        do {
            let module: any SpeechModule
            if model == "speech" {
                guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: want) else { return fail("Sprache \(want.identifier) nicht unterstützt") }
                module = SpeechTranscriber(locale: loc, preset: .progressiveTranscription)
            } else {
                guard let loc = await DictationTranscriber.supportedLocale(equivalentTo: want) else { return fail("Sprache \(want.identifier) nicht unterstützt") }
                module = DictationTranscriber(locale: loc, preset: model == "dictation-long" ? .progressiveLongDictation : .progressiveShortDictation)
            }
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                appLog("Live-Text: lade Sprachpaket \(want.identifier) …")
                try await req.downloadAndInstall()
            }
            guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return fail("kein Audioformat") }
            let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
            try await analyzer.prepareToAnalyze(in: fmt)
            return LiveSession(language: language, model: model, analyzer: analyzer, module: module, format: fmt)
        } catch { return fail("\(error)") }
    }

    private static func fail(_ m: String) -> LiveSession? { appLog("Live-Text: \(m)"); return nil }

    func start() {
        let analyzer = analyzer, stream = stream
        tasks.append(Task { do { try await analyzer.start(inputSequence: stream) } catch { appLog("Live-Text: Analyzer: \(error)") } })
        let cb = { [weak self] (t: String, f: Bool) in self?.onResult?(t, f) }
        if let m = module as? SpeechTranscriber {
            tasks.append(Task { do { for try await r in m.results { cb(String(r.text.characters), r.isFinal) } } catch {} })
        } else if let m = module as? DictationTranscriber {
            tasks.append(Task { do { for try await r in m.results { cb(String(r.text.characters), r.isFinal) } } catch {} })
        }
    }

    /// 16 kHz mono Float32 → Format des Analyzers (meist 16 kHz Int16).
    func feed(_ samples: [Float]) {
        guard !samples.isEmpty, let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = buf.frameCapacity
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        guard let conv = converter else { input.yield(AnalyzerInput(buffer: buf)); return }
        let cap = AVAudioFrameCount(Double(samples.count) * format.sampleRate / 16000) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
        var fed = false, err: NSError?
        conv.convert(to: out, error: &err) { _, st in
            if !fed { fed = true; st.pointee = .haveData; return buf }
            st.pointee = .noDataNow; return nil
        }
        if err == nil, out.frameLength > 0 { input.yield(AnalyzerInput(buffer: out)) }
    }

    func cancel() {
        input.finish()
        let analyzer = analyzer, tasks = tasks
        Task { await analyzer.cancelAndFinishNow(); tasks.forEach { $0.cancel() } }
    }
}

// MARK: Anzeige

/// Zeile neben dem Diktat-Symbol: nimmt nie den Fokus, lässt Klicks durch. Zeigt die letzten ~2 Zeilen.
@MainActor
final class LivePreviewPanel {
    private var panel: NSPanel?
    private let preview: LivePreview
    static let width: CGFloat = 380

    init(preview: LivePreview) { self.preview = preview }

    func show(next to: NSRect) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 44),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: LivePreviewView().environmentObject(preview))
            panel = p
        }
        guard let p = panel else { return }
        // Rechts neben das Symbol; passt es nicht, links davon.
        var x = to.maxX + 6
        let screen = (NSScreen.screens.first { $0.frame.intersects(to) } ?? NSScreen.main)?.visibleFrame
        if let f = screen, x + Self.width > f.maxX - 4 { x = max(f.minX + 4, to.minX - 6 - Self.width) }
        p.setFrameOrigin(NSPoint(x: x, y: to.midY - 22))
        p.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    /// Nur Selbsttest: Inhalt der Zeile als PNG (ohne Bildschirmaufnahme-Freigabe).
    func snapshot(to url: URL) {
        guard let v = panel?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

struct LivePreviewView: View {
    @EnvironmentObject var p: LivePreview
    static let maxChars = 100              // passt in zwei Zeilen à ~55 Zeichen

    /// Nur das Ende zeigen (an einer Wortgrenze, mit „…“ davor) – das Neueste soll stehen bleiben, nicht der Anfang.
    static func tail(_ confirmed: String, _ volatile: String) -> (String, String) {
        let c = confirmed.isEmpty ? "" : confirmed + " "
        let over = c.count + volatile.count - maxChars
        guard over > 0 else { return (c, volatile) }
        var all = c + volatile
        all.removeFirst(over)
        if let sp = all.firstIndex(of: " ") { all = String(all[all.index(after: sp)...]) }
        let vStart = max(0, all.count - volatile.count)
        return ("…" + String(all.prefix(vStart)), String(all.dropFirst(vStart)))
    }
    var body: some View {
        Group {
            if p.text.isEmpty {
                Text(verbatim: "…").foregroundStyle(.secondary)
            } else {
                let (c, v) = Self.tail(p.confirmed, p.volatile)
                (Text(verbatim: c).foregroundStyle(.primary) + Text(verbatim: v).foregroundStyle(.secondary))
            }
        }
        .font(.system(size: 13))
        .lineLimit(2)
        .frame(width: LivePreviewPanel.width - 20, height: 36, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
    }
}

// MARK: Selbsttest

/// `--livetext-test ORDNER DATEI…`: Dateien in Echtzeit (100-ms-Häppchen) durch denselben Weg wie beim Diktat
/// schicken, Verlauf der Vorschau mitschreiben und den Whisper-Text des Diktat-Dienstes dazulegen (falls er läuft).
/// Ergebnis je Datei `<ORDNER>/<name>.<modell>.json`. Ohne Mikrofon, ohne Einfügen.
@MainActor
enum LivePreviewTest {
    static func run(out: URL, files: [URL]) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let lp = LivePreview()
        var timeline: [[String: Any]] = []
        var t0 = Date()
        // Beim ersten Clip die echte Zeile zeigen (Bildschirmmitte) und alle 3 s als Bild ablegen.
        let panel = LivePreviewPanel(preview: lp)
        var shots = 0
        lp.onChange = { timeline.append(["ms": Int(Date().timeIntervalSince(t0) * 1000), "c": lp.confirmed, "v": lp.volatile]) }
        lp.prewarm(language: "de")
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        for url in files {
            guard let samples = load(url) else { print("kann nicht lesen: \(url.path)"); continue }
            timeline = []; t0 = Date()
            guard let sink = lp.begin(language: "de") else { print("macOS 26 nötig"); return }
            let chunk = 1600
            var i = 0
            if url == files.first, let f = NSScreen.main?.visibleFrame {
                panel.show(next: NSRect(x: f.midX - 200, y: f.midY, width: 34, height: 34))
            }
            while i < samples.count {
                sink(Array(samples[i..<min(i + chunk, samples.count)]))
                i += chunk
                let due = t0.addingTimeInterval(Double(i) / 16000)
                let wait = due.timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                if url == files.first, i % (16000 * 3) < chunk, i > chunk { shots += 1; panel.snapshot(to: out.appendingPathComponent("panel-\(shots).png")) }
            }
            panel.hide()
            let st = lp.end(prepareNext: "de")
            var whisper = ""
            if let r = try? await Task.detached(operation: { try Dictation.request(samples, language: "de") }).value { whisper = r.text }
            let name = url.deletingPathExtension().lastPathComponent
            let obj: [String: Any] = ["file": url.lastPathComponent, "model": LivePreview.model, "audio_s": Double(samples.count) / 16000,
                                      "start_ms": st.startMs, "first_words_ms": st.firstWordsMs ?? -1, "updates": st.updates,
                                      "changed_words": st.changedWords, "shown_at_end": st.shownAtEnd, "whisper": whisper,
                                      "timeline": timeline]
            if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: out.appendingPathComponent("\(name).\(LivePreview.model).json"))
            }
            print("\(name): erste Wörter \(st.firstWordsMs ?? -1) ms, \(st.updates) Updates, \(st.changedWords) geänderte Wörter, Start \(st.startMs) ms")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    /// Beliebige Audiodatei → 16 kHz mono Float.
    static func load(_ url: URL) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: url),
              let inBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: inBuf)) != nil else { return nil }
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: f.processingFormat, to: outFmt),
              let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(Double(f.length) * 16000 / f.processingFormat.sampleRate) + 1024)
        else { return nil }
        var fed = false
        conv.convert(to: out, error: nil) { _, st in
            if !fed { fed = true; st.pointee = .haveData; return inBuf }
            st.pointee = .endOfStream; return nil
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }
}
