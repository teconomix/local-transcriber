import AppKit
import ApplicationServices
import AVFoundation
import Combine
import SwiftUI

/// Diktat überall: Taste halten → sprechen → loslassen → Text steht an der Schreibmarke der aktiven App.
/// Aufnahme nur im Speicher, Erkennung im dauerhaft laufenden Python-Dienst (`transcriber dictate-server`,
/// Unix-Socket, Protokoll in transcriber/dictate.py). Einfügen über Zwischenablage + ⌘V; die vorherige
/// Zwischenablage kommt danach zurück. Neben der Schreibmarke zeigt ein kleines Symbol den Zustand.
/// Braucht die Freigabe „Bedienungshilfen“ (Taste beobachten, Schreibmarke finden, ⌘V senden).
@MainActor
final class Dictation: ObservableObject {
    /// Für Ansichten, die das Diktat nur anstoßen, aber nicht beobachten sollen (ASRModelSection).
    static weak var current: Dictation?
    enum State: Equatable { case idle, starting, recording, transcribing }
    @Published var state: State = .idle { didSet { if state == .idle && reloadPending { modelChanged() } } }
    private var reloadPending = false
    @Published var cleaning = false          // laufendes Diktat mit KI-Aufräumen (zweite Taste)
    @Published var trusted = AXIsProcessTrusted()
    @Published var lastInfo: String?
    @Published var lastError: String?

    /// Taste zum Halten. Nur Modifikatortasten: sie tippen nichts, solange sie allein gedrückt sind.
    static let keys: [(id: String, label: String, code: UInt16, flag: NSEvent.ModifierFlags)] = [
        ("rcmd", String(localized: "rechte ⌘"), 54, .command),
        ("ropt", String(localized: "rechte ⌥"), 61, .option),
        ("rctrl", String(localized: "rechte ⌃"), 62, .control),
        ("fn", "fn / 🌐", 63, .function),
    ]
    nonisolated static let socket = Core.data.appendingPathComponent("dictate.sock").path
    static let minHold = 0.3                 // kürzer = versehentliches Antippen, wird verworfen

    var enabled: Bool { UserDefaults.standard.object(forKey: "dictation") as? Bool ?? false }
    var keyID: String { UserDefaults.standard.string(forKey: "dictationKey") ?? "rcmd" }
    /// Zweite Taste: wie Diktat, danach leichtes Aufräumen per Apple-Modell (DictationCleanup). "off" = aus.
    var cleanKeyID: String { UserDefaults.standard.string(forKey: "dictationCleanKey") ?? "ropt" }
    var screenContext: Bool { UserDefaults.standard.object(forKey: "dictationScreenContext") as? Bool ?? true }
    var language: String { UserDefaults.standard.string(forKey: "language") ?? "de" }
    /// Standard aus: Apples Sprachverarbeitung braucht ~1 s zum Starten (gemessen 670–1076 ms gegenüber ~160 ms).
    /// Während eines Calls nie: Sprachverarbeitung schaltet einer Call-App, die das Mikrofon roh liest, den Ton ab
    /// (`--call-conflict-test`, 2026-10-19).
    var voiceProcessing: Bool {
        (UserDefaults.standard.object(forKey: "dictationVP") as? Bool ?? false) && CallDetector.activeCall() == nil && !preroll
    }
    /// Vorlauf (Standard aus, Muster Hex): Das Mikrofon läuft im Leerlauf mit, ein Diktat beginnt mit den letzten 0,45 s vor
    /// dem Tastendruck – das erste Wort wird nicht abgeschnitten, auch wer sofort losspricht. Kostet den dauerhaften orangen
    /// Punkt. Dann ohne Sprachverarbeitung: dauerhaft laufend duckte sie anderen Ton und schaltete Call-Apps den Ton ab.
    /// Aus, solange eine Aufnahme läuft (die hat das Mikrofon), der Bildschirm schläft oder gesperrt ist.
    var preroll: Bool { UserDefaults.standard.object(forKey: "dictationPreroll") as? Bool ?? false }
    var sound: Bool { UserDefaults.standard.object(forKey: "dictationSound") as? Bool ?? true }
    var showIndicator: Bool { UserDefaults.standard.object(forKey: "dictationIndicator") as? Bool ?? true }
    /// Gesetzt von außen: läuft eine Aufnahme? Dann diktiert man aus deren Mikrofonton mit (attachToRecording) statt
    /// das Mikrofon ein zweites Mal zu öffnen – das störte bei Sprachverarbeitung Aufnahme und Diktat. Was man
    /// diktiert, hören die anderen im Call und es steht im Transkript (Björns Wunsch, 2026-10-20).
    var micBusy: () -> Bool = { false }
    var attachToRecording: (((AVAudioPCMBuffer) -> Void)?) -> Void = { _ in }

    private var monitors: [Any] = []
    private var pressedAt: Date?
    private var cancelled = false
    private var activeKey: UInt16?
    private var screenTask: Task<String?, Never>?
    private var server: Process?
    private var lastUse = Date.distantPast
    private var pausedForJob = false
    private var trustTimer: Timer?
    private let capture = DictationCapture()
    private var micClaimed = false           // Aufnahme startet oder läuft
    private var displayOff = false, locked = false
    private var micWatch: AnyCancellable?
    private lazy var indicator = DictationIndicator(model: self)
    /// Live-Text (Prototyp): Vorschau beim Sprechen, eingefügt wird weiter der Whisper-Text.
    private let live = LivePreview()
    private lazy var livePanel = LivePreviewPanel(preview: live)

    init() {
        Self.current = self
        // Selbsttests (--…-test) beenden sich per exit(): dort keinen Dienst starten, er bliebe verwaist zurück.
        if enabled && !CommandLine.arguments.contains(where: { $0.hasSuffix("-test") }) { activate() }
        // Der Dienst ist ein Kindprozess, überlebt das Beenden der App aber sonst (und hielte die Modelle im Speicher).
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.server?.terminate() }
        }
        // Vorlauf: Mikrofon nicht laufen lassen, während niemand da ist (Bildschirm aus, Ruhezustand, gesperrt).
        let ws = NSWorkspace.shared.notificationCenter
        for (name, off) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.willSleepNotification, true),
                            (NSWorkspace.screensDidWakeNotification, false)] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.displayOff = off; self?.updateWarm() }
            }
        }
        for (name, on) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.locked = on; self?.updateWarm() }
            }
        }
    }

    /// Aufnahme startet/läuft (`Recorder.isStarting || isRecording`): dann gehört ihr das Mikrofon, kein Vorlauf.
    func watchMic(_ busy: AnyPublisher<Bool, Never>) {
        micWatch = busy.removeDuplicates().sink { [weak self] b in
            Task { @MainActor in self?.micClaimed = b; self?.updateWarm() }
        }
    }

    private var wantWarm: Bool { enabled && preroll && !micClaimed && !displayOff && !locked }
    private func updateWarm() { capture.setWarm(wantWarm, voiceProcessing: voiceProcessing) }

    // MARK: Ein/Aus

    func activate() {
        trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        installMonitors()
        startServer()
        capture.prepare(voiceProcessing: voiceProcessing, warm: wantWarm)
        if cleanKeyID != "off" { DictationCleanup.prewarm(); if screenContext { ScreenContext.prewarm() } }
        if LivePreview.enabled { live.prewarm(language: language) }
        // Freigabe wird in den Systemeinstellungen erteilt, während die App läuft: nachschauen und Beobachter neu setzen.
        trustTimer?.invalidate()
        if !trusted {
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self else { return t.invalidate() }
                    if AXIsProcessTrusted() { self.trusted = true; self.installMonitors(); t.invalidate() }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            trustTimer = t
        }
    }

    /// Ein/aus aus Panel oder Einstellungen: speichern und Tasten, Dienst (~1,7 GB) und Mikrofon passend starten/stoppen.
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "dictation")
        objectWillChange.send()
        on ? activate() : deactivate()
    }

    func deactivate() {
        trustTimer?.invalidate()
        removeMonitors()
        abort()
        capture.shutdown()
        server?.terminate(); server = nil
    }

    /// Nach einem Wechsel des Spracherkennungsmodells: laufenden Dienst beenden und mit dem neuen Modell starten
    /// (nicht mitten in einem Diktat – dann, sobald es fertig ist).
    func modelChanged() {
        guard state == .idle else { reloadPending = true; return }
        reloadPending = false
        guard let s = server, s.isRunning else { return }
        server = nil
        Task { [weak self] in
            await Task.detached { s.terminate(); s.waitUntilExit() }.value
            if let self, self.enabled { self.startServer() }
        }
    }

    /// Wenig Arbeitsspeicher (`Core.lowMemory`): Solange transkribiert wird, gibt der Diktat-Dienst sein Modell (~0,9–1,7 GB)
    /// frei; danach startet er wieder. Ein Diktat in der Zwischenzeit startet ihn selbst (dauert dann einige Sekunden),
    /// eine Minute nach dem letzten Diktat wird er wieder beendet.
    func transcriptionBusy(_ busy: Bool) {
        guard Core.lowMemory, enabled else { return }
        if busy {
            guard state == .idle, Date().timeIntervalSince(lastUse) > 60, let s = server, s.isRunning else { return }
            if !pausedForJob { appLog("Diktat-Dienst pausiert, solange transkribiert wird (wenig Arbeitsspeicher)") }
            pausedForJob = true; server = nil
            Task.detached { s.terminate() }
        } else if pausedForJob {
            pausedForJob = false
            startServer()
        }
    }

    /// Nach Umschalten der Sprachverarbeitung: Engine passend neu vorbereiten.
    func settingsChanged() {
        guard enabled else { return }
        capture.prepare(voiceProcessing: voiceProcessing, warm: wantWarm)
        live.end()                            // Modell/Sprache evtl. geändert: Vorbereitetes verwerfen und neu
        live.discardPrepared()
        if LivePreview.enabled { live.prewarm(language: language) }
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: Taste

    private func installMonitors() {
        removeMonitors()
        let flags: (NSEvent) -> Void = { [weak self] e in Task { @MainActor in self?.flagsChanged(e) } }
        let keyDown: (NSEvent) -> Void = { [weak self] _ in Task { @MainActor in self?.otherKey() } }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keyDown) { monitors.append(m) }
        // Globale Beobachter sehen nichts, solange die eigene App vorn ist.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { flags($0); return $0 } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { keyDown($0); return $0 } as Any)
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
    }

    private func flagsChanged(_ e: NSEvent) {
        let main = Self.keys.first { $0.id == keyID }
        let clean = cleanKeyID == keyID ? nil : Self.keys.first { $0.id == cleanKeyID }
        if let key = [main, clean].compactMap({ $0 }).first(where: { $0.code == e.keyCode }), activeKey == nil || activeKey == key.code {
            if e.modifierFlags.contains(key.flag) { keyDown(key.code, clean: key.code == clean?.code) } else { keyUp() }
        } else if pressedAt != nil {
            cancelled = true                  // weitere Modifikatortaste dazu → Tastenkürzel, kein Diktat
            abort()
        }
    }

    private func otherKey() {
        guard pressedAt != nil else { return }
        cancelled = true                      // z. B. ⌘C: Tastenkürzel, kein Diktat
        abort()
    }

    private func keyDown(_ code: UInt16, clean: Bool) {
        guard pressedAt == nil, state == .idle else { return }
        let shared = micBusy()
        pressedAt = Date(); cancelled = false; activeKey = code
        // Nur echte Änderungen veröffentlichen: jedes ⌘-Kürzel mit der Diktattaste läuft hier durch, und jede Meldung
        // baut offene Ansichten neu auf (Einstellungsfenster: Speicherleck unter macOS 27, 2026-11-13)
        if lastError != nil { lastError = nil }
        if cleaning != clean { cleaning = clean }
        // Bildschirmtext jetzt lesen (parallel zur Aufnahme), solange noch das Fenster vorn ist, in das diktiert wird.
        screenTask = clean && screenContext && DictationCleanup.unavailableReason == nil ? Task { await ScreenContext.capture() } : nil
        state = .starting
        let liveSink = LivePreview.enabled ? live.begin(language: language) : nil
        if showIndicator || liveSink != nil {
            indicator.onPlaced = { [weak self] frame in if liveSink != nil { self?.livePanel.show(next: frame) } }
            indicator.show(visible: showIndicator)
        }

        let t0 = Date()
        capture.start(voiceProcessing: voiceProcessing, shared: shared ? attachToRecording : nil, sink: liveSink,
                      onFirstBuffer: { [weak self] in
                          Task { @MainActor in
                              guard let self, self.state == .starting else { return }
                              appLog(String(format: "Diktat: erster Puffer nach %.0f ms", Date().timeIntervalSince(t0) * 1000)
                                     + (shared ? " (aus der laufenden Aufnahme)" : ""))
                              self.state = .recording
                              if self.sound { NSSound(named: "Tink")?.play() }   // jetzt sprechen
                          }
                      },
                      onError: { [weak self] msg in
                          Task { @MainActor in
                              guard let self else { return }
                              self.lastError = msg; appLog("Diktat: \(msg)"); NSSound.beep(); self.abort()
                          }
                      })
    }

    private func keyUp() {
        guard let t = pressedAt else { return }
        pressedAt = nil; activeKey = nil
        guard state == .starting || state == .recording else { return }
        if cancelled || Date().timeIntervalSince(t) < Self.minHold { abort(); return }
        state = .transcribing
        let lang = language, clean = cleaning, screenTask = screenTask
        // Ziel = die App beim Loslassen; bis zum Einfügen vergehen bis zu einigen Sekunden (KI-Aufräumen, Dienststart)
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        self.screenTask = nil
        Task {
            let samples = await capture.stop(tail: true)
            let liveStats: LivePreview.Stats? = LivePreview.enabled ? live.end(prepareNext: lang) : nil
            let res = samples.isEmpty ? .success(Result(text: "", ms: 0, audioS: 0)) : await recognize(samples, language: lang)
            var text = (try? res.get())?.text ?? "", note = ""
            if clean, !text.isEmpty { (text, note) = await DictationCleanup.clean(text, screen: await ScreenContext.value(of: screenTask)) }
            indicator.hide(); livePanel.hide(); live.clear()
            if let st = liveStats { logLive(st, whisper: text, audioS: Double(samples.count) / 16000) }
            switch res {
            case .success(let r):
                if !text.isEmpty {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == target { Self.insert(text + " ") }
                    else {                    // inzwischen andere App vorn: nicht dort einfügen, Text nicht verlieren
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                        lastError = String(localized: "App gewechselt – das Diktat liegt in der Zwischenablage.")
                        appLog("Diktat: App gewechselt, Text in die Zwischenablage gelegt"); NSSound.beep()
                    }
                }
                lastInfo = String(format: "%.1f s → %d ms", r.audioS, r.ms) + (text.isEmpty ? " (nichts erkannt)" : "")
                    + (note.isEmpty ? "" : ", \(note)")
            case .failure(let err):
                lastError = err.localizedDescription
                appLog("Diktat: \(err.localizedDescription)")
                NSSound.beep()
            }
            state = .idle
        }
    }

    /// Abbrechen ohne Ergebnis (Tastenkürzel, Fehler, Ausschalten).
    private func abort() {
        pressedAt = nil; activeKey = nil
        screenTask?.cancel(); screenTask = nil
        if state == .starting || state == .recording { Task { _ = await capture.stop() } }
        indicator.hide(); livePanel.hide(); live.end(); live.clear()
        if state != .idle { state = .idle }
    }

    /// Messwerte je Diktat ins App-Protokoll (ohne Text). Mit `defaults write … dictationLiveLog -bool true` zusätzlich
    /// Vorschau und Whisper-Text nach DATA/livetext.jsonl (nur lokal, für den Vergleich in bench/LIVETEXT.md).
    private func logLive(_ st: LivePreview.Stats, whisper: String, audioS: Double) {
        appLog(String(format: "Live-Text: %.1f s, Aufbau %d ms, erste Wörter %@, %d Updates, %d geänderte Wörter",
                      audioS, st.startMs, st.firstWordsMs.map { "\($0) ms" } ?? "–", st.updates, st.changedWords))
        guard UserDefaults.standard.bool(forKey: "dictationLiveLog") else { return }
        let obj: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "model": LivePreview.model, "audio_s": audioS,
                                  "start_ms": st.startMs, "first_words_ms": st.firstWordsMs ?? -1, "updates": st.updates,
                                  "changed_words": st.changedWords, "shown_at_end": st.shownAtEnd, "whisper": whisper]
        guard var d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        d.append(10)
        let url = Core.data.appendingPathComponent("livetext.jsonl")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: url) }
    }

    // MARK: Dienst

    private func startServer() {
        if let s = server, s.isRunning { return }
        let p = Core.process(["dictate-server"])
        let log = Core.data.appendingPathComponent("dictate.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: log)
        if let h { h.seekToEndOfFile(); p.standardError = h; p.standardOutput = h }
        defer { try? h?.close() }             // der Dienst hat seine eigene Kopie; sonst bleibt je Neustart ein Handle offen
        do { try p.run(); server = p } catch { lastError = String(localized: "Diktat-Dienst startet nicht: \(error.localizedDescription)") }
    }

    struct Result { let text: String; let ms: Int; let audioS: Double }

    /// Dienst evtl. noch beim Laden oder abgestürzt bzw. pausiert: einmal neu starten, bis 30 s warten (Kaltstart
    /// auf einem M5 ~1,5 s, auf einem M1 mit 16 GB bis 14 s gemessen).
    private func recognize(_ samples: [Float], language: String) async -> Swift.Result<Result, Error> {
        lastUse = Date()
        for attempt in 0..<60 {
            do { return .success(try await Task.detached { try Self.request(samples, language: language) }.value) }
            catch let e as SocketError where e.connect {
                if attempt == 0 { startServer() }
                try? await Task.sleep(nanoseconds: 500_000_000)
            } catch { return .failure(error) }
        }
        return .failure(SocketError(msg: String(localized: "Diktat-Dienst nicht erreichbar (Protokoll: ~/.local/share/transcriber/dictate.log)"), connect: true))
    }

    struct SocketError: LocalizedError { let msg: String; let connect: Bool; var errorDescription: String? { msg } }
    nonisolated static func err(_ m: String) -> SocketError { SocketError(msg: m, connect: false) }

    nonisolated static func connectSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw err("socket() fehlgeschlagen") }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socket.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, c) in path.prefix(buf.count - 1).enumerated() { buf[i] = UInt8(bitPattern: c) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { close(fd); throw SocketError(msg: String(localized: "Diktat-Dienst nicht erreichbar"), connect: true) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    nonisolated static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                guard n > 0 else { throw err(String(localized: "Senden an den Diktat-Dienst fehlgeschlagen")) }
                off += n
            }
        }
    }

    nonisolated static func floats(_ s: [Float]) -> Data { s.withUnsafeBufferPointer { Data(buffer: $0) } }

    nonisolated static func parseFinal(_ line: Data) throws -> Result {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw err(String(localized: "keine Antwort vom Diktat-Dienst")) }
        if let e = obj["error"] as? String { throw err(String(localized: "Diktat-Dienst: \(e)")) }
        return Result(text: obj["text"] as? String ?? "", ms: obj["ms"] as? Int ?? 0, audioS: obj["audio_s"] as? Double ?? 0)
    }

    /// Eine Anfrage am Stück (blockierend, läuft abseits des Hauptthreads).
    nonisolated static func request(_ samples: [Float], language: String) throws -> Result {
        let fd = try connectSocket()
        defer { close(fd) }
        var tv = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        try writeAll(fd, Data("{\"language\":\"\(language)\",\"samples\":\(samples.count)}\n".utf8) + floats(samples))
        var reply = Data(); var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1 { if byte == 10 { break }; reply.append(byte) }
        return try parseFinal(reply)
    }

    // MARK: Einfügen

    /// Text über die Zwischenablage einfügen und die vorherige Zwischenablage danach zurücklegen.
    /// Als „vorübergehend“ markiert, damit Zwischenablage-Verlaufsprogramme das Diktat nicht speichern.
    static func insert(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        pb.writeObjects([item])
        let ours = pb.changeCount

        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: down)   // 9 = V (ANSI und QWERTZ)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
        // Zurücklegen erst, wenn die Ziel-App eingefügt hat. Hat inzwischen jemand anderes kopiert: nicht überschreiben.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard pb.changeCount == ours else { return }
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }
}

/// Mikrofon → 16 kHz mono im Speicher.
///
/// Muster VoiceInk: Die Engine wird vorab aufgebaut (Tap installiert, prepare) und zwischen Diktaten nur pausiert.
/// Gemessen 2026-10-10: erster Puffer nach 153–165 ms statt 180–350 ms (kalt) bzw. ~1 s (mit Sprachverarbeitung);
/// im pausierten Zustand läuft das Gerät nicht (DeviceIsRunningSomewhere = 0) → kein oranger Punkt.
/// Start/Stopp laufen nacheinander auf `ctl`: der Start darf weder den Hauptthread blockieren noch von einem schnellen
/// Loslassen überholt werden.
/// Mit Vorlauf („warm“) läuft die Engine durch; ohne Diktat landen die letzten 0,45 s in `ring`, ein Start übernimmt sie.
final class DictationCapture: @unchecked Sendable {
    static let prerollSamples = 7200         // 0,45 s bei 16 kHz (Hex: 450 ms)
    private let ctl = DispatchQueue(label: "dictation.capture")
    private let lock = NSLock()
    // nur auf ctl
    private var engine: AVAudioEngine?
    private var engineVP = false
    private var stale = false
    private var observer: NSObjectProtocol?
    private var mono: AVAudioFormat?
    private var warmWanted = false, warmVP = false
    private var warmRebuilds: [Date] = []
    // unter lock (Tap-Thread)
    private var active = false
    private var gotBuffer = false
    private var converter: AVAudioConverter?
    private var all: [Float] = []
    private var onFirst: (() -> Void)?
    private var warmOn = false               // Engine läuft für den Vorlauf durch
    private var sharedMode = false           // Ton kommt aus der Aufnahme, nicht aus der eigenen Engine
    private var ring: [Float] = []
    var logLevels = false                    // Selbsttest: Pegel beim Nachlauf ins Protokoll
    private var sink: (([Float]) -> Void)?   // Live-Text: dieselben 16-kHz-Häppchen
    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var detach: ((((AVAudioPCMBuffer) -> Void)?) -> Void)?   // nur auf ctl: Ton kommt aus der Aufnahme

    /// Engine aufbauen; mit `warm` (Vorlauf) gleich mitlaufen lassen, sonst bleibt das Mikrofon aus.
    func prepare(voiceProcessing: Bool, warm: Bool = false) {
        ctl.async { [self] in
            warmWanted = warm; warmVP = voiceProcessing
            guard !isActive() else { return }                 // nach dem laufenden Diktat (stop)
            do { try build(voiceProcessing: voiceProcessing) } catch { appLog("Diktat: Vorbereiten fehlgeschlagen: \(error)") }
            applyWarm()
        }
    }

    /// Vorlauf an/aus (Aufnahme, Bildschirm aus, gesperrt). Während eines Diktats erst danach.
    func setWarm(_ on: Bool, voiceProcessing: Bool) {
        ctl.async { [self] in
            warmWanted = on; warmVP = voiceProcessing
            if !isActive() { applyWarm() }
        }
    }

    func shutdown() { ctl.async { [self] in warmWanted = false; teardown() } }

    /// Nur auf ctl, nicht während eines Diktats.
    private func applyWarm() {
        if warmWanted {
            if warmOn && !stale && engine?.isRunning == true { return }
            // Ein Gerät, das ständig neu meldet, nicht endlos neu aufbauen (Hex: höchstens 3 in 30 s)
            warmRebuilds = warmRebuilds.filter { $0.timeIntervalSinceNow > -30 } + [Date()]
            if warmRebuilds.count > 3 {
                appLog("Diktat: Mikrofon meldet ständig Änderungen – Vorlauf bis zum nächsten Umschalten aus")
                warmWanted = false; return cool()
            }
            do {
                if engine == nil || stale || engineVP != warmVP { try build(voiceProcessing: warmVP) }
                guard let m = mono, let conv = AVAudioConverter(from: m, to: outFmt) else { throw NSError(domain: "Dictation", code: 2) }
                lock.lock(); converter = conv; ring = []; warmOn = true; lock.unlock()
                try engine?.start()
                appLog("Diktat: Mikrofon läuft für den Vorlauf")
            } catch {
                appLog("Diktat: Vorlauf nicht möglich: \(error.localizedDescription)")
                cool()
            }
        } else if warmOn {
            cool()
            appLog("Diktat: Vorlauf-Mikrofon aus")
        }
    }

    private func cool() {
        engine?.pause()
        lock.lock(); warmOn = false; ring = []; converter = nil; lock.unlock()
    }

    private func isActive() -> Bool { lock.lock(); defer { lock.unlock() }; return active }
    private func hasBuffer() -> Bool { lock.lock(); defer { lock.unlock() }; return gotBuffer }

    private func build(voiceProcessing: Bool) throws {
        teardown()
        let e = AVAudioEngine()
        let inNode = e.inputNode
        if voiceProcessing {
            try inNode.setVoiceProcessingEnabled(true)
            inNode.isVoiceProcessingAGCEnabled = true
            inNode.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let fmt = inNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0,
              let m = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false)
        else { throw NSError(domain: "Dictation", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "kein Eingangsformat")]) }
        inNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf, mono: m) }
        e.prepare()
        // Gerätewechsel (Headset an/ab, Standardgerät geändert): beim nächsten Start neu aufbauen.
        // Mit Vorlauf sofort neu aufbauen (die Engine steht nach einer Änderung), sonst beim nächsten Start.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in
            self?.ctl.async {
                guard let self else { return }
                self.stale = true
                if self.warmWanted && !self.isActive() { self.applyWarm() }
            }
        }
        engine = e; engineVP = voiceProcessing; mono = m; stale = false
    }

    private func teardown() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        if let e = engine { e.inputNode.removeTap(onBus: 0); e.stop(); engine = nil }
        lock.lock(); warmOn = false; ring = []; lock.unlock()
    }

    /// shared: Aufnahme läuft → deren Mikrofonton nehmen (Funktion zum An-/Abmelden), kein eigener Mikrofonzugriff.
    func start(voiceProcessing: Bool, shared: ((((AVAudioPCMBuffer) -> Void)?) -> Void)? = nil, sink: (([Float]) -> Void)? = nil,
               onFirstBuffer: @escaping () -> Void, onError: @escaping (String) -> Void) {
        if let shared { return startShared(shared, sink: sink, onFirstBuffer: onFirstBuffer, onError: onError) }
        ctl.async { [self] in
            // Vorlauf: Engine läuft schon – die letzten 0,45 s übernehmen, sofort bereit.
            lock.lock()
            if warmOn && !stale && engine?.isRunning == true {
                all = ring; ring = []; gotBuffer = true; onFirst = nil; self.sink = sink; active = true
                let pre = all
                lock.unlock()
                if !pre.isEmpty { sink?(pre) }                 // Live-Text: Vorlauf mit vorschauen
                appLog(String(format: "Diktat: Vorlauf %.0f ms", Double(pre.count) / 16))
                return onFirstBuffer()
            }
            lock.unlock()
            // Selten kommt nach dem Start kein einziger Puffer (Latenztest 2026-10-10): dann einmal neu aufbauen.
            for attempt in 0..<2 {
                do {
                    if engine == nil || stale || engineVP != voiceProcessing || attempt > 0 { try build(voiceProcessing: voiceProcessing) }
                    guard let m = mono, let conv = AVAudioConverter(from: m, to: outFmt) else { throw NSError(domain: "Dictation", code: 2) }
                    lock.lock()
                    all = []; gotBuffer = false; converter = conv
                    onFirst = onFirstBuffer; self.sink = sink; active = true
                    lock.unlock()
                    try engine?.start()
                } catch { return onError(String(localized: "Aufnahme nicht möglich: \(error.localizedDescription)")) }
                for _ in 0..<20 { if hasBuffer() { return }; Thread.sleep(forTimeInterval: 0.05) }
                guard isActive() else { return }               // inzwischen losgelassen
                appLog("Diktat: nach 1 s kein Audiopuffer" + (attempt == 0 ? ", baue Mikrofon neu auf" : ""))
            }
            onError(String(localized: "Mikrofon liefert keinen Ton"))
        }
    }

    private func startShared(_ attach: @escaping (((AVAudioPCMBuffer) -> Void)?) -> Void, sink: (([Float]) -> Void)?,
                             onFirstBuffer: @escaping () -> Void, onError: @escaping (String) -> Void) {
        ctl.async { [self] in
            lock.lock()
            all = []; gotBuffer = false; converter = nil; ring = []; warmOn = false; sharedMode = true
            onFirst = onFirstBuffer; self.sink = sink; active = true
            lock.unlock()
            engine?.pause()                                   // falls der Vorlauf noch lief
            detach = attach
            attach { [weak self] buf in self?.handleShared(buf) }
            for _ in 0..<20 { if hasBuffer() { return }; Thread.sleep(forTimeInterval: 0.05) }
            guard isActive() else { return }
            onError(String(localized: "Mikrofon liefert keinen Ton"))
        }
    }

    /// Puffer aus der Aufnahme (mono, meist 48 kHz); der Konverter entsteht beim ersten.
    private func handleShared(_ buf: AVAudioPCMBuffer) {
        lock.lock()
        guard active else { lock.unlock(); return }
        if converter == nil { converter = AVAudioConverter(from: buf.format, to: outFmt) }
        let first = !gotBuffer; gotBuffer = true
        let chunk = convert(buf, end: false)
        all += chunk
        let fb = onFirst, sk = sink
        lock.unlock()
        sk?(chunk)
        if first { fb?() }
    }

    private func handle(_ buf: AVAudioPCMBuffer, mono m: AVAudioFormat) {
        guard let ch = buf.floatChannelData, buf.frameLength > 0,
              let mb = AVAudioPCMBuffer(pcmFormat: m, frameCapacity: buf.frameLength) else { return }
        mb.frameLength = buf.frameLength
        mb.floatChannelData![0].update(from: ch[0], count: Int(buf.frameLength))   // erster Kanal
        lock.lock()
        if !active || sharedMode {                            // Vorlauf: nur die letzten 0,45 s behalten
            if warmOn && !active {
                ring += convert(mb, end: false)
                if ring.count > Self.prerollSamples { ring.removeFirst(ring.count - Self.prerollSamples) }
            }
            lock.unlock(); return
        }
        let first = !gotBuffer; gotBuffer = true
        let chunk = convert(mb, end: false)
        all += chunk
        let fb = onFirst, sk = sink
        lock.unlock()
        sk?(chunk)
        if first { fb?() }
    }

    /// Unter `lock` aufrufen. Der Konverter behält seinen Zustand zwischen den Puffern (.noDataNow statt Ende).
    private func convert(_ buf: AVAudioPCMBuffer?, end: Bool) -> [Float] {
        guard let conv = converter else { return [] }
        let cap = AVAudioFrameCount(Double(buf?.frameLength ?? 0) * 16000 / conv.inputFormat.sampleRate) + 512
        guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return [] }
        var fed = false
        var error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if let buf, !fed { fed = true; status.pointee = .haveData; return buf }
            status.pointee = end ? .endOfStream : .noDataNow
            return nil
        }
        if let error { appLog("Diktat: Umrechnung auf 16 kHz fehlgeschlagen: \(error)"); return [] }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }

    /// Beendet die Aufnahme (wartet einen laufenden Start ab) und liefert alles.
    /// Die Engine wird nur pausiert: Mikrofon aus, Aufbau bleibt für das nächste Diktat (mit Vorlauf läuft sie weiter).
    /// `tail`: nach dem Loslassen noch kurz weiter aufnehmen (`releaseTail`).
    func stop(tail: Bool = false) async -> [Float] {
        if tail {
            let ms = await releaseTail()
            appLog("Diktat: Nachlauf \(ms) ms")
        }
        return await withCheckedContinuation { cont in
            ctl.async { [self] in
                if let d = detach { d(nil); detach = nil } else if !warmOn { engine?.pause() }
                lock.lock()
                if active && !warmOn { all += convert(nil, end: true) }   // warm: Konverter läuft weiter
                let result = all
                all = []; onFirst = nil; sink = nil; active = false; sharedMode = false
                if !warmOn { converter = nil }
                lock.unlock()
                cont.resume(returning: result)
                if warmWanted != warmOn || stale { applyWarm() }
            }
        }
    }

    /// Nachlauf nach dem Loslassen (Muster Hex): 200 ms weiter aufnehmen, damit das Ende des letzten Worts nicht fehlt.
    /// Ist es am Ende schon still, entsprechend kürzer (mindestens 40 ms); wird noch gesprochen, bis 600 ms.
    private func releaseTail() async -> Int {
        let quiet = trailingQuietMs()
        var waited = quiet >= 60 ? max(40, 200 - quiet) : 200
        try? await Task.sleep(for: .milliseconds(waited))
        while waited < 600, isActive(), trailingQuietMs() < 60 {
            try? await Task.sleep(for: .milliseconds(100)); waited += 100
        }
        return waited
    }

    /// Wie lange es am Ende schon still ist (10-ms-Rahmen). Still = 30 dB unter dem lautesten Rahmen des Diktats und
    /// höchstens 8 dB über dem Grundrauschen (leisestes Zehntel der Rahmen): ohne Sprache ist sonst das Rauschen selbst
    /// der „lauteste Rahmen“, und im lauten Raum gälte nichts als still (gemessen MacBook: Rauschen 0,0014–0,0044).
    private func trailingQuietMs() -> Int {
        lock.lock(); defer { lock.unlock() }
        let f = 160, n = all.count / f
        guard n > 0 else { return 1000 }                    // noch nichts da: nichts abzuwarten
        var rms = [Float](repeating: 0, count: n)
        all.withUnsafeBufferPointer { p in
            for i in 0..<n {
                var s: Float = 0
                for j in i * f..<(i + 1) * f { s += p[j] * p[j] }
                rms[i] = (s / Float(f)).squareRoot()
            }
        }
        let floor = rms.sorted()[n / 10]
        let thr = max((rms.max() ?? 0) * 0.0316, floor * 2.5, 0.002)
        if logLevels { appLog(String(format: "Diktat: Pegel Ende %.4f, Spitze %.4f", rms.suffix(6).max() ?? 0, rms.max() ?? 0)) }
        var q = 0
        for r in rms.reversed() { if r < thr { q += 1 } else { break } }
        return q * 10
    }
}

/// Kleines Symbol neben der Schreibmarke (wie MacWhisper): Mikrofon startet → nimmt auf → erkennt.
/// Position über die Bedienungshilfen: Schreibmarke, sonst fokussiertes Feld, sonst Mauszeiger. Electron-Apps
/// (Slack, VS Code, Claude) geben die Schreibmarke oft nicht heraus. Das Fenster nimmt nie den Fokus
/// (sonst landete der Text im falschen Fenster) und lässt Mausklicks durch.
@MainActor
final class DictationIndicator {
    private var panel: NSPanel?
    private unowned let model: Dictation
    nonisolated private static let size = NSSize(width: 34, height: 34)

    var onPlaced: ((NSRect) -> Void)?

    init(model: Dictation) { self.model = model }

    /// visible = false: nur die Position bestimmen (für die Live-Text-Zeile), Symbol nicht zeigen.
    func show(visible: Bool = true) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: DictationIndicatorView().environmentObject(model))
            panel = p
        }
        let mouse = NSEvent.mouseLocation
        // Bedienungshilfen-Abfrage kann bei hängender Ziel-App kurz blockieren: abseits des Hauptthreads.
        Task.detached {
            let (origin, source) = Self.position(mouse: mouse)
            await MainActor.run {
                guard let p = self.panel, self.model.state != .idle else { return }
                p.setFrameOrigin(origin)
                if visible { p.orderFrontRegardless() }
                self.onPlaced?(p.frame)
                appLog("Diktat: Symbol an \(source)")
            }
        }
    }

    func hide() { panel?.orderOut(nil) }

    /// Linke untere Ecke des Symbols in Bildschirmkoordinaten (Ursprung unten links).
    nonisolated static func position(mouse: NSPoint) -> (NSPoint, String) {
        var (origin, source) = locate(mouse: mouse)
        // Electron-Apps (Claude, Slack, VS Code) bauen ihren Bedienungshilfen-Baum erst auf Nachfrage auf: einmal je App
        // AXManualAccessibility setzen und kurz warten – danach liefern sie Schreibmarke bzw. Feld sofort (2026-12-04:
        // Diktat in der Claude-App landete viermal „an Mauszeiger“).
        if source == "Mauszeiger", unlockFrontApp() {
            for _ in 0..<5 {
                Thread.sleep(forTimeInterval: 0.08)
                let (o, s) = locate(mouse: mouse)
                if s != "Mauszeiger" { origin = o; source = s + " (nach Freischalten)"; break }
            }
        }
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        return (origin, "\(source) (\(app))")
    }

    /// Bedienungshilfen der App im Vordergrund einschalten (Electron: AXManualAccessibility). true, wenn neu gesetzt.
    nonisolated private static func unlockFrontApp() -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var cur: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, "AXManualAccessibility" as CFString, &cur) == .success, (cur as? Bool) == true { return false }
        return AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    nonisolated private static func locate(mouse: NSPoint) -> (NSPoint, String) {
        let s = size
        var origin: NSPoint, source: String
        if let r = caretRect(caretOnly: true) {
            origin = NSPoint(x: r.maxX + 6, y: r.midY - s.height / 2); source = "Schreibmarke"
        } else if let r = caretRect(caretOnly: false) {
            origin = NSPoint(x: r.minX, y: r.maxY + 4); source = "Eingabefeld"
        } else {
            origin = NSPoint(x: mouse.x + 14, y: mouse.y - 14 - s.height); source = "Mauszeiger"
        }
        // Auf dem Bildschirm halten.
        let pt = NSPoint(x: origin.x + s.width / 2, y: origin.y + s.height / 2)
        if let f = (NSScreen.screens.first { $0.frame.contains(pt) } ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, f.minX + 4), f.maxX - s.width - 4)
            origin.y = min(max(origin.y, f.minY + 4), f.maxY - s.height - 4)
        }
        return (origin, source)
    }

    /// Schreibmarke (caretOnly) bzw. Rahmen des fokussierten Elements, umgerechnet von Bedienungshilfen-Koordinaten
    /// (Ursprung oben links am Hauptbildschirm) nach AppKit (unten links).
    nonisolated static func caretRect(caretOnly: Bool) -> NSRect? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.15)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &ref) == .success, let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let el = ref as! AXUIElement
        var r = CGRect.zero
        if caretOnly {
            // Erst Zeichenbereich, sonst Text-Marker (Chromium/WebKit in Rich-Text-Feldern, z. B. Eingabefeld der Claude-App).
            func rect(_ rangeAttr: String, _ boundsAttr: String) -> CGRect? {
                var range: CFTypeRef?, bounds: CFTypeRef?, r = CGRect.zero
                guard AXUIElementCopyAttributeValue(el, rangeAttr as CFString, &range) == .success, let range,
                      AXUIElementCopyParameterizedAttributeValue(el, boundsAttr as CFString, range, &bounds) == .success,
                      let bounds, CFGetTypeID(bounds) == AXValueGetTypeID(),
                      AXValueGetValue(bounds as! AXValue, .cgRect, &r), r.height > 0, r.origin != .zero else { return nil }
                return r
            }
            guard let c = rect(kAXSelectedTextRangeAttribute, kAXBoundsForRangeParameterizedAttribute)
                    ?? rect("AXSelectedTextMarkerRange", "AXBoundsForTextMarkerRange") else { return nil }
            r = c
        } else {
            var pos: CFTypeRef?, size: CFTypeRef?
            var p = CGPoint.zero, sz = CGSize.zero
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pos) == .success, let pos,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &size) == .success, let size,
                  AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &sz),
                  sz.width > 0, sz.height > 0 else { return nil }
            r = CGRect(origin: p, size: sz)
        }
        guard let h = NSScreen.screens.first?.frame.height else { return nil }
        return NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }
}

struct DictationIndicatorView: View {
    @EnvironmentObject var d: Dictation
    var body: some View {
        ZStack {
            Circle().fill(.regularMaterial)
            switch d.state {
            case .recording:
                Image(systemName: "mic.fill").foregroundStyle(.red).symbolEffect(.pulse)
            case .transcribing where d.cleaning:
                Image(systemName: "sparkles").foregroundStyle(.purple).symbolEffect(.variableColor.iterative)
            case .transcribing:
                Image(systemName: "waveform").foregroundStyle(.secondary).symbolEffect(.variableColor.iterative)
            default:
                Image(systemName: "mic").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .frame(width: 34, height: 34)
    }
}
