import AVFoundation
import CoreAudio
import ScreenCaptureKit

/// Pegel der laufenden Aufnahme, eigenes Objekt: ändert sich ~10× pro Sekunde. Hinge er am Recorder, bauten Menüleiste
/// und Panel bei jeder Änderung neu auf – auch bei geschlossenem Panel (WindowServer-Absturz 2026-11-23).
final class LevelMeter: ObservableObject {
    @Published var value: Float = 0
}

/// Laufzeit der Aufnahme, eigenes Objekt wie LevelMeter: Hinge sie am Recorder, baute sich das Panel jede Sekunde neu
/// auf, auch geschlossen – der WindowServer loggt das als 9× „_CGXPackagesSetWindowConstraints: Invalid window“ pro
/// Sekunde (2026-11-27 gemessen: ohne diese Meldung keine Schübe). Nur die Zeitanzeigen beobachten es.
final class RecordingClock: ObservableObject {
    @Published var elapsed: TimeInterval = 0
}

/// Nimmt Mikrofon (Spur 1) und optional Systemton (Spur 2) in eine .m4a mit zwei AAC-Spuren auf.
/// Beide Quellen liefern Zeitstempel auf der Host-Uhr, daher genügt eine gemeinsame Writer-Sitzung.
/// Während der Aufnahme heißt die Datei „.<Name>.m4a“ (versteckt → der Ordnerwächter ignoriert sie).
final class Recorder: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate, SCStreamOutput, SCStreamDelegate {
    @Published var isRecording = false
    /// Zwischen Klick und laufender Aufnahme (Freigaben, Systemton, Sprachverarbeitung: ~1–2 s). Knopf gesperrt –
    /// sonst stoppte ein ungeduldiger zweiter Klick die gerade gestartete Aufnahme (Test im frischen Konto, 2026-10-10).
    @Published var isStarting = false
    let meter = LevelMeter()
    let clock = RecordingClock()
    let minuteClock = RecordingClock()      // dieselbe Zeit: erste Minute sekündlich, danach jede volle Minute (Menüleiste, geschlossenes Panel)
    var elapsed: TimeInterval { clock.elapsed }
    @Published var warning: String?

    private let queue = DispatchQueue(label: "recorder")
    private var session: AVCaptureSession?
    private var stream: SCStream?
    private var tap: AnyObject?                 // ProcessTap (macOS 14.2+), wenn „Systemton per Core Audio“ an ist
    private var sysRate = 48000.0
    private var engine: AVAudioEngine?
    /// Läuft das Mikrofon gerade mit Apple-Sprachverarbeitung (AVAudioEngine) statt roh?
    var usesVoiceProcessing: Bool { engine != nil }
    /// Diktat während der Aufnahme: bekommt den Mikrofonton der Aufnahme mit (mono, Float32) – ein zweiter Zugriff
    /// aufs Mikrofon störte die Sprachverarbeitung (`--dictation-parallel-test`, 2026-10-20).
    private let feedLock = NSLock()
    private var micFeed: ((AVAudioPCMBuffer) -> Void)?
    private var writer: AVAssetWriter?
    private var micInput: AVAssetWriterInput?
    private var sysInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var writeFailed = false                 // nur auf `queue`
    private var lastMicBuffer = Date()              // unter feedLock: letzter Mikrofonpuffer (checkMic)
    private var micStalled = false
    private var micDeviceID: String?                // zuletzt gestartetes Mikrofon (nil = Standard) – für den Neustart
    private var micVP = false
    private var lastMicRestart = Date.distantPast
    private var sessionStart = CMTime.invalid
    private var nextPTS: [ObjectIdentifier: CMTime] = [:]   // je Spur: wo das nächste Sample liegen müsste
    /// Nur für den Selbsttest (--gap-test): Systemton bis zu diesem Zeitpunkt verwerfen, als liefe noch nichts.
    var testDropSystemUntil: Date?
    /// Nur für den Selbsttest (--mic-stall-test): bis dahin sieht checkMic keine Mikrofonpuffer (Ton wird weiter geschrieben).
    var testMicSilentUntil: Date?
    private var tmpURL: URL?
    private var finalURL: URL?
    private var startDate = Date()
    private var timer: Timer?
    private var lastLevelUpdate = Date.distantPast

    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    private static func aac(channels: Int, rate: Double = 48000) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 96000]
    }

    /// CoreAudio-Gerät zur AVCaptureDevice-UID (auf macOS ist uniqueID die CoreAudio-UID).
    static func audioDeviceID(uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf = uid as CFString
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = withUnsafePointer(to: &cf) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
        }
        return st == noErr && dev != 0 ? dev : nil
    }

    /// Zeichenkette eines Core-Audio-Geräts (UID, Name).
    static func deviceString(_ dev: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &cf) == noErr, let s = cf?.takeRetainedValue() else { return nil }
        return s as String
    }

    /// Sprachverarbeitung nur mit dem Standardmikrofon (siehe startEngineMic); ein anderes Gerät wird roh aufgenommen.
    static func usesVP(_ voiceProcessing: Bool, _ deviceID: String?) -> Bool {
        guard voiceProcessing else { return false }
        guard let uid = deviceID, !uid.isEmpty, let dev = audioDeviceID(uid: uid) else { return true }
        let isDefault = dev == defaultInputDevice()
        if !isDefault { appLog("Mikrofon ist nicht der Systemstandard: Aufnahme ohne Sprachverarbeitung") }
        return isDefault
    }

    static func defaultInputDevice() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var dev = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr ? dev : nil
    }

    /// Beim App-Start: versteckte „.Aufnahme ….m4a“ stammen von einer abgebrochenen Aufnahme (Absturz, Abmelden). Sichtbar
    /// machen, damit sie als „ohne Transkript“ erscheinen statt still liegen zu bleiben. Winzige Reste (< 100 KB) bleiben.
    static func recoverInterrupted(in folder: URL) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        where f.lastPathComponent.hasPrefix(".") && f.pathExtension.lowercased() == "m4a" {
            let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let dest = folder.appendingPathComponent(String(f.lastPathComponent.dropFirst()))
            // < 2 min alt: läuft vielleicht gerade (zweite Instanz, z. B. --ui-test; Fragmente kommen alle 10 s)
            guard (v?.fileSize ?? 0) >= 100_000, Date().timeIntervalSince(v?.contentModificationDate ?? Date()) > 120,
                  !fm.fileExists(atPath: dest.path) else { continue }
            do { try fm.moveItem(at: f, to: dest); appLog("Abgebrochene Aufnahme wiederhergestellt: \(dest.lastPathComponent)") }
            catch { appLog("Abgebrochene Aufnahme \(f.lastPathComponent) nicht umbenannt: \(error.localizedDescription)") }
        }
    }

    func start(deviceID: String?, systemAudio: Bool, voiceProcessing: Bool, folder: URL) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Kein Mikrofonzugriff (Systemeinstellungen › Datenschutz › Mikrofon)")])
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = RecordingName.defaultName(Date())   // Datumsformat einstellbar; RecordingTitle.defaultStamp erkennt de und en
        var name = base, n = 2        // zweite Aufnahme in derselben Minute: „… 2“ statt die erste zu überschreiben
        // auch eine versteckte Restdatei (abgebrochene Aufnahme derselben Minute) belegt den Namen – nie löschen
        while ["", "."].contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0)\(name).m4a").path) }) {
            name = "\(base) \(n)"; n += 1
        }
        finalURL = folder.appendingPathComponent("\(name).m4a")
        tmpURL = folder.appendingPathComponent(".\(name).m4a")
        queue.sync { self.writer = nil; self.sessionStarted = false; self.writeFailed = false }   // Puffer vor dem Writer werden verworfen
        feedLock.withLock { lastMicBuffer = Date(); micStalled = false }

        // Systemton zuerst: scheitert die Freigabe, wird ohne zweite Spur aufgenommen.
        var withSystem = false
        if systemAudio {
            do {
                // Process-Tap (nur Freigabe „Systemaudio“); scheitert er oder ist macOS älter als 14.2: ScreenCaptureKit.
                var tapped = false
                if #available(macOS 14.2, *) {
                    do { try startTapCapture(); tapped = true }
                    catch { appLog("Process-Tap fehlgeschlagen, nehme ScreenCaptureKit: \(error.localizedDescription)") }
                }
                if !tapped { try await startSystemCapture() }
                withSystem = true
            }
            catch { await MainActor.run { self.warning = String(localized: "Systemton nicht verfügbar (Bildschirmaufnahme-Freigabe?): \(error.localizedDescription)") } }
        }

        // Scheitert ab hier etwas, liefen Systemton bzw. Mikrofon sonst weiter (oranger Punkt), ohne dass man stoppen kann.
        do {
        // Mikrofon: mit Apple-Sprachverarbeitung über AVAudioEngine, sonst roh über AVCaptureSession.
        var micRate = 48000.0
        if Self.usesVP(voiceProcessing, deviceID) {
            do { micRate = try startEngineMic() }
            catch {
                let msg = "Sprachverarbeitung nicht möglich, nehme roh auf: \(error) – Details in ~/.local/share/transcriber/app.log"
                appLog(msg)
                await MainActor.run { self.warning = msg }
                try startSessionMic(deviceID: deviceID)
            }
        } else {
            try startSessionMic(deviceID: deviceID)
        }
        micDeviceID = deviceID; micVP = voiceProcessing; lastMicRestart = .distantPast

        let w = try AVAssetWriter(outputURL: tmpURL!, fileType: .m4a)
        // In Fragmenten schreiben: bei Absturz/Kernel-Panic/kill -9 bleibt die Datei bis auf die letzten Sekunden lesbar –
        // ohne fehlt der moov-Kopf und die ganze Aufnahme ist verloren (Test 2026-10-28: ffprobe „Invalid data“ bzw. 36 s)
        w.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 1)
        let mic = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aac(channels: 1, rate: micRate))
        mic.expectsMediaDataInRealTime = true
        w.add(mic)
        var sys: AVAssetWriterInput?
        if withSystem {
            let s = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aac(channels: 1, rate: sysRate))
            s.expectsMediaDataInRealTime = true
            w.add(s); sys = s
        }
        queue.sync { self.writer = w; self.micInput = mic; self.sysInput = sys; self.sessionStarted = false }
        } catch {
            appLog("Aufnahme nicht gestartet: \(error.localizedDescription)")
            await stopCapture()
            throw error
        }

        let micName = deviceID.flatMap(Self.audioDeviceID(uid:)) ?? Self.defaultInputDevice()
        appLog("Aufnahme gestartet: \(name).m4a (\(withSystem ? "mit" : "ohne") Systemton, Mikrofon \(micName.flatMap { Self.deviceString($0, kAudioObjectPropertyName) } ?? "?"))")
        await MainActor.run {
            self.startDate = Date(); self.clock.elapsed = 0; self.minuteClock.elapsed = 0; self.isRecording = true
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                // Sekunden nur fürs offene Panel, Minuten für Menüleiste und geschlossenes Panel (RecordingClock)
                let e = Date().timeIntervalSince(self.startDate)
                if Int(e) != Int(self.clock.elapsed) { self.clock.elapsed = e }
                // erste Minute sekündlich (Rückmeldung, dass die Aufnahme läuft), danach nur volle Minuten
                let step = e < 60 ? 1 : 60
                if Int(e) / step != Int(self.minuteClock.elapsed) / step { self.minuteClock.elapsed = e }
                self.checkMic()
            }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    /// Mikrofon mitten in der Aufnahme wechseln (Call-App hat umgestellt). Die kurze Lücke (~0,5 s) füllt append() mit
    /// Stille; der Kodierer der Spur bleibt derselbe.
    func switchMic(deviceID: String, voiceProcessing: Bool) throws {
        session?.stopRunning(); session = nil
        if let e = engine { e.inputNode.removeTap(onBus: 0); e.stop(); engine = nil }
        if Self.usesVP(voiceProcessing, deviceID) {
            do { _ = try startEngineMic() }
            catch { appLog("Mikrofonwechsel mit Sprachverarbeitung nicht möglich, nehme roh auf: \(error)"); try startSessionMic(deviceID: deviceID) }
        } else {
            try startSessionMic(deviceID: deviceID)
        }
        micDeviceID = deviceID; micVP = voiceProcessing
        appLog("Mikrofon gewechselt: \(Self.audioDeviceID(uid: deviceID).flatMap { Self.deviceString($0, kAudioObjectPropertyName) } ?? deviceID)")
    }

    private func startSessionMic(deviceID: String?) throws {
        let cs = AVCaptureSession()
        let dev = Self.microphones().first { $0.uniqueID == deviceID } ?? AVCaptureDevice.default(for: .audio)
        guard let dev else { throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "Kein Mikrofon gefunden")]) }
        let input = try AVCaptureDeviceInput(device: dev)
        guard cs.canAddInput(input) else { throw NSError(domain: "Recorder", code: 3, userInfo: [NSLocalizedDescriptionKey: String(localized: "Mikrofon nicht nutzbar")]) }
        cs.addInput(input)
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
                             AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        out.setSampleBufferDelegate(self, queue: queue)
        cs.addOutput(out)
        cs.startRunning()
        session = cs
    }

    /// Apple-Sprachverarbeitung (Voice Processing I/O): automatische Pegelregelung, Rauschunterdrückung, Echounterdrückung.
    /// Andere Wiedergabe wird dabei normalerweise leiser geregelt („Ducking“) – hier auf das Minimum gestellt.
    /// Liefert die Abtastrate des Mikrofonsignals.
    private func startEngineMic() throws -> Double {
        let e = AVAudioEngine()
        // Ausgangszweig (Mixer → Ausgang) VOR dem Einschalten anlegen, stumm: ohne ihn lief der Downlink der
        // Sprachverarbeitung ins Leere – 94 Fehler/s „failed to run downlink DSP (I/O fault)“, '!i/o', und keine
        // Echounterdrückung (2026-11-23, --record-test). Danach angelegt scheitert der Start mit -10875 (s. u.).
        e.mainMixerNode.outputVolume = 0
        let inNode = e.inputNode
        // Nur das Standardmikrofon: ein anderes Gerät ignorierte Voice Processing stillschweigend (vor dem Einschalten
        // gesetzt) oder lieferte gar nichts mehr (danach gesetzt) – Core Audio im Mic-Switch-Test, 2026-10-14.
        // Andere Mikrofone nimmt start()/switchMic() deshalb roh über AVCaptureSession auf (usesVP).
        do { try inNode.setVoiceProcessingEnabled(true) }
        catch { appLog("setVoiceProcessingEnabled fehlgeschlagen: \(error)"); throw error }
        inNode.isVoiceProcessingAGCEnabled = true
        inNode.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        // Mixer/Ausgang danach NICHT mehr anfassen: eine Mixer→Ausgang-Verbindung nach dem Einschalten scheitert mit -10875
        // beim Initialisieren des Ausgangs (VP-Selbsttest 2026-10-09, Variante D).
        let fmt = inNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { throw NSError(domain: "Recorder", code: 5, userInfo: [NSLocalizedDescriptionKey: String(localized: "kein Eingangsformat")]) }
        inNode.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, when in
            guard let self, let sb = Self.monoSampleBuffer(buf, hostTime: when.hostTime) else { return }
            self.queue.async { self.append(sb, to: self.micInput); self.updateLevel(sb); self.forward(sb) }
        }
        e.prepare()
        do { try e.start() }
        catch { appLog("AVAudioEngine.start mit Voice Processing fehlgeschlagen: \(error)"); inNode.removeTap(onBus: 0); throw error }
        appLog("Voice Processing aktiv, Format \(fmt)")
        engine = e
        return fmt.sampleRate
    }

    /// Erster Kanal eines AVAudioPCMBuffer als Mono-Float-CMSampleBuffer mit Host-Zeitstempel (wie die anderen Quellen).
    static func monoSampleBuffer(_ buf: AVAudioPCMBuffer, hostTime: UInt64) -> CMSampleBuffer? {
        monoSampleBuffer(buf, pts: CMTimeConvertScale(CMClockMakeHostTimeFromSystemUnits(hostTime),
                                                      timescale: CMTimeScale(buf.format.sampleRate), method: .roundTowardZero))
    }

    static func monoSampleBuffer(_ buf: AVAudioPCMBuffer, pts: CMTime) -> CMSampleBuffer? {
        guard let ch = buf.floatChannelData, buf.frameLength > 0 else { return nil }
        let n = Int(buf.frameLength), sr = buf.format.sampleRate
        var asbd = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: n * 4,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr, let bb,
              CMBlockBufferReplaceDataBytes(with: ch[0], blockBuffer: bb, offsetIntoDestination: 0, dataLength: n * 4) == noErr
        else { return nil }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb, formatDescription: fmt, sampleCount: n,
                                                             presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sb)
        return sb
    }

    /// Systemton per Core-Audio-Process-Tap: alles außer Transcriber, ohne Bildschirmaufnahme-Freigabe (ProcessTap).
    @available(macOS 14.2, *)
    private func startTapCapture() throws {
        let t = ProcessTap()
        try t.start { [weak self] buf, host in
            guard let self, let sb = Self.monoSampleBuffer(buf, hostTime: host) else { return }
            if let d = self.testDropSystemUntil, Date() < d { return }
            self.queue.async { self.append(sb, to: self.sysInput) }
        }
        sysRate = t.format?.sampleRate ?? 48000
        tap = t
        appLog("Systemton per Process-Tap, \(t.format?.description ?? "?")")
    }

    private func startSystemCapture() async throws {
        sysRate = 48000
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw NSError(domain: "Recorder", code: 4) }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 1
        cfg.width = 2; cfg.height = 2                       // Bild wird nicht gebraucht
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    private func stopCapture() async {
        session?.stopRunning(); session = nil
        if let e = engine { e.inputNode.removeTap(onBus: 0); e.stop(); engine = nil }
        if let s = stream { try? await s.stopCapture(); stream = nil }
        if #available(macOS 14.2, *), let t = tap as? ProcessTap { t.stop(); tap = nil }
    }

    /// Kommt länger kein Mikrofonpuffer (Gerät abgezogen, Engine nach Konfigurationswechsel stehengeblieben), sofort
    /// warnen – sonst lief die Anzeige weiter und die Aufnahme enthielt nur noch den Systemton. Auf dem Hauptthread.
    /// Kommt der Ton zurück (oder endet die Aufnahme), verschwindet die Warnung wieder – sonst stand sie bis zur
    /// nächsten Aufnahme im Panel, obwohl nur Sekunden fehlten (2026-11-11: 6 s bei Minute 16, Rest vollständig).
    private func checkMic() {
        feedLock.lock()
        let stalled = micStalled
        let silent = Date().timeIntervalSince(lastMicBuffer), report = silent > 4 && !micStalled
        if report { micStalled = true }
        feedLock.unlock()
        if !stalled, warning == Self.micStallWarning {
            appLog("Aufnahme: Mikrofonton wieder da")
            warning = nil
        }
        guard silent > 4, elapsed > 5 else { return }
        if report {
            appLog(String(format: "Aufnahme: seit %.0f s kein Mikrofonton", silent))
            warning = Self.micStallWarning
        }
        restartMic(silent)
    }

    /// Mikrofon neu starten, solange es keinen Ton liefert (alle 5 s ein Versuch). Anlass 2026-12-04: das USB-Mikrofon
    /// verschwand während eines Zoom-Calls für ~2 s (samt USB-Kamera am selben Hub); Zoom holte es sich zurück, die
    /// AVCaptureSession blieb stehen – 59 von 82 min ohne eigene Stimme. Ist das Gerät weg, nimmt startSessionMic das
    /// Standardmikrofon. Die Lücke füllt append() mit Stille.
    private func restartMic(_ silent: TimeInterval) {
        guard isRecording, Date().timeIntervalSince(lastMicRestart) >= 5 else { return }
        lastMicRestart = Date()
        do {
            try switchMic(deviceID: micDeviceID ?? "", voiceProcessing: micVP)
            appLog(String(format: "Aufnahme: Mikrofon nach %.0f s ohne Ton neu gestartet", silent))
        } catch { appLog("Aufnahme: Mikrofon-Neustart fehlgeschlagen: \(error)") }
    }

    /// Nur für den Selbsttest (--mic-stall-test): Mikrofon anhalten, ohne dass der Recorder davon weiß.
    func testStopMic() { session?.stopRunning(); engine?.pause() }

    private static var micStallWarning: String {
        String(localized: "Das Mikrofon liefert keinen Ton mehr – bitte Aufnahme beenden und neu starten.")
    }

    /// Writer gescheitert (Platte voll, keine Schreibrechte): einmal melden, nicht erst beim Stoppen. Auf `queue`.
    private func reportWriteFailure(_ w: AVAssetWriter) {
        guard !writeFailed else { return }
        writeFailed = true
        appLog("Aufnahme: Schreiben gescheitert: \(w.error.map { "\($0)" } ?? "?")")
        let msg = String(localized: "Aufnahme wird nicht gespeichert: \(w.error?.localizedDescription ?? String(localized: "unbekannt"))")
        DispatchQueue.main.async { self.warning = msg }
    }

    func stop() async -> URL? {
        await stopCapture()
        await MainActor.run {
            self.timer?.invalidate(); self.isRecording = false; self.meter.value = 0
            if self.warning == Self.micStallWarning { self.warning = nil }
        }
        let (w, mic, sys, started): (AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, Bool) =
            queue.sync { let r = (writer, micInput, sysInput, sessionStarted); writer = nil; micInput = nil; sysInput = nil; return r }
        guard let w, started else {
            if w != nil { appLog("Aufnahme beendet ohne Daten (kein Puffer geschrieben)") }
            return nil
        }
        mic?.markAsFinished(); sys?.markAsFinished()
        await w.finishWriting()
        guard w.status == .completed, let tmp = tmpURL, let fin = finalURL else {
            let msg = String(localized: "Aufnahme fehlgeschlagen: \(w.error?.localizedDescription ?? String(localized: "unbekannt"))")
            await MainActor.run { self.warning = msg }
            return nil
        }
        appLog(String(format: "Aufnahme beendet: %@ (%.0f s)", fin.lastPathComponent, Date().timeIntervalSince(startDate)))
        do { try FileManager.default.moveItem(at: tmp, to: fin) } catch {
            appLog("Aufnahme nicht umbenannt (\(error.localizedDescription)), bleibt unter \(tmp.lastPathComponent)")
            return tmp
        }
        return fin
    }

    // Beide Quellen landen hier, auf `queue`.
    /// AAC-Spuren sind eine lückenlose Folge von Samples: Zeitlücken in den Zeitstempeln schiebt AVAssetWriter einfach
    /// zusammen. Der Process-Tap liefert aber nur, solange irgendetwas abspielt – startete ein Video erst nach 35 s, lag
    /// es in der Datei bei 0 s über der eigenen Sprache (Test im frischen Konto, 2026-10-10). Deshalb jede Lücke
    /// (Spurbeginn nach Aufnahmebeginn, Pausen) mit Stille füllen: Sekunde x liegt in beiden Spuren an derselben Stelle.
    private func append(_ sb: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard let w = writer, let input, CMSampleBufferDataIsReady(sb) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if !sessionStarted {
            guard w.startWriting() else { reportWriteFailure(w); return }
            w.startSession(atSourceTime: pts)
            sessionStarted = true; sessionStart = pts; nextPTS = [:]
        }
        guard w.status == .writing else { reportWriteFailure(w); return }
        let key = ObjectIdentifier(input)
        let rate = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sb)!)?.pointee.mSampleRate ?? 48000
        var next = nextPTS[key] ?? sessionStart
        let gap = CMTimeGetSeconds(CMTimeSubtract(pts, next))
        if gap > Self.gapTolerance && gap < Self.maxGap {
            next = fillSilence(input, from: next, to: pts, rate: rate)
            nextPTS[key] = next          // immer merken, wie weit gefüllt ist – sonst füllt der nächste Puffer alles erneut
        }
        // Puffer nicht verwerfen, nur weil der Kodierer gerade beschäftigt ist; fällt er doch weg, entsteht eine Lücke,
        // die der nächste Puffer mit Stille schließt (nextPTS bleibt dann stehen).
        guard Self.waitReady(input) else { appLog("Aufnahme: Puffer verworfen (Kodierer ausgelastet)"); return }
        input.append(sb)
        let end = CMTimeAdd(pts, CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(sb)), timescale: CMTimeScale(rate)))
        nextPTS[key] = CMTimeMaximum(next, end)
    }

    private static let gapTolerance = 0.05      // kleiner Versatz (Takt, Puffergrenzen) ist normal, nur echte Lücken füllen
    private static let maxGap = 12.0 * 3600     // Schutz gegen unsinnige Zeitstempel

    /// Kurz warten, bis der Kodierer wieder annimmt (läuft auf `queue`, nicht auf einem Audio-Thread). Ohne das brach
    /// eine 49-s-Lücke nach einigen Stücken ab und wurde bei jedem folgenden Puffer erneut gefüllt → 1 h Stille (2026-10-10).
    private static func waitReady(_ input: AVAssetWriterInput, timeout: TimeInterval = 2) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while !input.isReadyForMoreMediaData {
            if Date() > until { return false }
            usleep(2000)
        }
        return true
    }

    /// Stille von `from` bis `to` in Stücken von höchstens 1 s; liefert, bis wohin tatsächlich gefüllt wurde.
    private func fillSilence(_ input: AVAssetWriterInput, from: CMTime, to: CMTime, rate: Double) -> CMTime {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return from }
        var t = from
        while CMTimeCompare(t, to) < 0 {
            let frames = min(Int(rate), Int((CMTimeGetSeconds(CMTimeSubtract(to, t)) * rate).rounded()))
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else { break }
            buf.frameLength = AVAudioFrameCount(frames)
            buf.floatChannelData![0].update(repeating: 0, count: frames)
            let at = CMTimeConvertScale(t, timescale: CMTimeScale(rate), method: .roundHalfAwayFromZero)
            guard let sil = Self.monoSampleBuffer(buf, pts: at), Self.waitReady(input) else { break }
            input.append(sil)
            t = CMTimeAdd(at, CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate)))
        }
        let want = CMTimeGetSeconds(CMTimeSubtract(to, from)), done = CMTimeGetSeconds(CMTimeSubtract(t, from))
        if want >= 1 || done + 0.01 < want {
            appLog(String(format: "Aufnahme: %.1f s Stille in %@ eingefügt", done, input === sysInput ? "Systemton-Spur" : "Mikrofon-Spur")
                   + (done + 0.01 < want ? String(format: " (von %.1f s)", want) : ""))
        }
        return t
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        append(sb, to: micInput)
        updateLevel(sb)
        forward(sb)
    }

    /// Diktat an- (Empfänger) oder abmelden (nil). Von jedem Thread aus.
    func setMicFeed(_ f: ((AVAudioPCMBuffer) -> Void)?) { feedLock.lock(); micFeed = f; feedLock.unlock() }

    private func forward(_ sb: CMSampleBuffer) {
        feedLock.lock(); let f = micFeed; feedLock.unlock()
        if let f, let b = Self.pcm(sb) { f(b) }
    }

    /// Mono-Float-CMSampleBuffer (Mikrofon roh oder monoSampleBuffer) → AVAudioPCMBuffer.
    static func pcm(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mChannelsPerFrame == 1, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: asbd.mSampleRate, channels: 1, interleaved: false),
              let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        out.frameLength = AVAudioFrameCount(n)
        guard CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: n * 4, destination: out.floatChannelData![0]) == noErr else { return nil }
        return out
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { append(sb, to: sysInput) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.warning = String(localized: "Systemton abgebrochen: \(error.localizedDescription)") }
    }

    private func updateLevel(_ sb: CMSampleBuffer) {
        if let d = testMicSilentUntil, Date() < d { return }
        feedLock.lock(); lastMicBuffer = Date(); micStalled = false; feedLock.unlock()   // nur Mikrofonpuffer kommen hierher
        guard Date().timeIntervalSince(lastLevelUpdate) > 0.1, let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        lastLevelUpdate = Date()
        var len = 0; var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr, let ptr else { return }
        let n = len / MemoryLayout<Float>.size
        guard n > 0 else { return }
        let rms = ptr.withMemoryRebound(to: Float.self, capacity: n) { p -> Float in
            var s: Float = 0; for i in 0..<n { s += p[i] * p[i] }; return (s / Float(n)).squareRoot()
        }
        let db = 20 * log10(max(rms, 1e-6))                  // −60 dB … 0 dB → 0 … 1
        let v = max(0, min(1, (db + 60) / 60))
        DispatchQueue.main.async { if abs(self.meter.value - v) >= 0.01 { self.meter.value = v } }
    }
}
