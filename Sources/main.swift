// Puente AirPlay — spike
// Captura solo el audio de Spotify (Core Audio process tap), lo codifica a AAC,
// lo sirve en http://127.0.0.1:47811/stream.aac y lo reproduce con un AVPlayer
// que se puede mandar a un HomePod con el selector de AirPlay (por app, sin tocar
// la salida del sistema).

import AppKit
import AVFoundation
import AVKit
import CoreAudio
import Network
import ServiceManagement

// MARK: - Log (archivo junto a la .app)

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PuenteAirPlay.log")
let logQueue = DispatchQueue(label: "log")
func log(_ s: String) {
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(s)\n"
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }
}

enum Settings {
    static func arg(_ name: String) -> Int? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return Int(a[i + 1])
    }
    static let kbps = arg("--kbps") ?? 256
    static let burst = Double(arg("--burst-ms") ?? 5000) / 1000    // silencio inicial
    static let cushion = Double(arg("--cushion-ms") ?? 600) / 1000 // margen anti-cortes
}

struct SimpleError: Error, CustomStringConvertible { let description: String }

// MARK: - Core Audio helpers

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = address(sel)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var arr = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &arr) == noErr else { return [] }
        return arr
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = address(sel)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func scalar<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T) -> T {
        var addr = address(sel)
        var size = UInt32(MemoryLayout<T>.size)
        var value = def
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr else { return def }
        return value
    }

    static func defaultOutputDevice() -> AudioObjectID {
        scalar(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
    }

    static func spotifyProcesses() -> [(id: AudioObjectID, bundle: String, pid: pid_t)] {
        ids(system, kAudioHardwarePropertyProcessObjectList).compactMap { p in
            guard let b = string(p, kAudioProcessPropertyBundleID), b.lowercased().hasPrefix("com.spotify") else { return nil }
            return (p, b, scalar(p, kAudioProcessPropertyPID, pid_t(0)))
        }
    }
}

// MARK: - Captura de Spotify (process tap + aggregate device)

final class SpotifyTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "tap.io", qos: .userInteractive)
    private(set) var format: AVAudioFormat?
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var peak: Float = 0

    func start(processes: [AudioObjectID]) throws {
        let desc = CATapDescription(stereoMixdownOfProcesses: processes)
        desc.uuid = UUID()
        desc.name = "Puente AirPlay"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped   // Spotify deja de sonar en la Mac mientras capturamos

        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { throw SimpleError(description: "AudioHardwareCreateProcessTap falló (\(err))") }

        var addr = CA.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard err == noErr, let fmt = AVAudioFormat(streamDescription: &asbd) else {
            throw SimpleError(description: "No pude leer el formato del tap (\(err))")
        }
        format = fmt
        log("tap formato: \(fmt)")

        let outUID = CA.string(CA.defaultOutputDevice(), kAudioDevicePropertyDeviceUID) ?? ""
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Puente AirPlay",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard err == noErr else { throw SimpleError(description: "AudioHardwareCreateAggregateDevice falló (\(err))") }

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) { [weak self] _, inInput, _, _, _ in
            guard let self, let fmt = self.format,
                  let src = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: inInput, deallocator: nil),
                  src.frameLength > 0,
                  let copy = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: src.frameLength) else { return }
            copy.frameLength = src.frameLength
            let s = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
            let d = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for i in 0..<min(s.count, d.count) {
                let n = min(s[i].mDataByteSize, d[i].mDataByteSize)
                if let sp = s[i].mData, let dp = d[i].mData { memcpy(dp, sp, Int(n)) }
                d[i].mDataByteSize = n
            }
            if let ch = copy.floatChannelData {
                var p: Float = 0
                for c in 0..<Int(fmt.channelCount) where c < (fmt.isInterleaved ? 1 : Int(fmt.channelCount)) {
                    for f in 0..<Int(copy.frameLength) { p = max(p, abs(ch[c][f])) }
                }
                self.peak = max(p, self.peak * 0.9)
            }
            self.onBuffer?(copy)
        }
        guard err == noErr else { throw SimpleError(description: "AudioDeviceCreateIOProcID falló (\(err))") }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else { throw SimpleError(description: "AudioDeviceStart falló (\(err))") }
        log("tap arrancado: procesos \(processes), aggregate \(aggID)")
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            AudioDeviceStop(aggID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggID, procID) }
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        procID = nil
        peak = 0
    }
}

// MARK: - Generador de prueba (arpegio, tiempo real)

final class TestToneSource {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var timer: DispatchSourceTimer?
    private var produced: Int64 = 0
    private var start: CFAbsoluteTime = 0

    func startTone() {
        produced = 0
        start = CFAbsoluteTimeGetCurrent()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tone"))
        t.schedule(deadline: .now(), repeating: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func tick() {
        let sr = format.sampleRate
        let target = Int64((CFAbsoluteTimeGetCurrent() - start) * sr)
        let n = Int(target - produced)
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        let notes: [Double] = [261.63, 329.63, 392.00, 523.25, 392.00, 329.63]
        let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
        for i in 0..<n {
            let t = Double(produced + Int64(i)) / sr
            let step = Int(t / 0.3)
            let local = t - Double(step) * 0.3
            let f = notes[step % notes.count]
            let env = exp(-local * 6)
            let v = Float(sin(2 * .pi * f * t) * env * 0.25)
            l[i] = v; r[i] = v
        }
        produced = target
        onBuffer?(buf)
    }
}

// MARK: - Encoder AAC → ADTS

final class AACEncoder {
    private let converter: AVAudioConverter
    private let outFormat: AVAudioFormat
    private let inFormat: AVAudioFormat
    private let freqIndex: Int
    private let queue = DispatchQueue(label: "aac")
    private var pending: [AVAudioPCMBuffer] = []
    var onFrame: ((Data) -> Void)?

    init(input: AVAudioFormat) throws {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: input.sampleRate, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        guard let out = AVAudioFormat(streamDescription: &asbd),
              let conv = AVAudioConverter(from: input, to: out) else {
            throw SimpleError(description: "No pude crear el encoder AAC para \(input)")
        }
        conv.bitRate = Settings.kbps * 1000
        converter = conv
        outFormat = out
        inFormat = input
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000]
        freqIndex = rates.firstIndex(of: input.sampleRate) ?? 3
    }

    func encode(_ buf: AVAudioPCMBuffer) {
        queue.async {
            self.pending.append(buf)
            self.drain()
        }
    }

    private func drain() {
        run(converter, emptyStatus: .noDataNow, next: {
            self.pending.isEmpty ? nil : self.pending.removeFirst()
        }, emit: { self.onFrame?($0) })
    }

    /// Frames AAC de silencio, codificados aparte (no tocan el estado del stream en vivo).
    func silenceFrames(seconds: Double) -> [Data] {
        guard let conv = AVAudioConverter(from: inFormat, to: outFormat),
              let zeros = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(seconds * inFormat.sampleRate)) else { return [] }
        conv.bitRate = converter.bitRate
        zeros.frameLength = zeros.frameCapacity
        let abl = UnsafeMutableAudioBufferListPointer(zeros.mutableAudioBufferList)
        for b in abl { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
        var fed = false
        var frames: [Data] = []
        run(conv, emptyStatus: .endOfStream, next: {
            if fed { return nil }
            fed = true
            return zeros
        }, emit: { frames.append($0) })
        return frames
    }

    private func run(_ conv: AVAudioConverter, emptyStatus: AVAudioConverterInputStatus,
                     next: () -> AVAudioPCMBuffer?, emit: (Data) -> Void) {
        while true {
            let out = AVAudioCompressedBuffer(format: outFormat, packetCapacity: 16,
                                              maximumPacketSize: max(conv.maximumOutputPacketSize, 1536))
            var error: NSError?
            let status = withoutActuallyEscaping(next) { next in
                conv.convert(to: out, error: &error) { _, st in
                    guard let b = next() else { st.pointee = emptyStatus; return nil }
                    st.pointee = .haveData
                    return b
                }
            }
            if let error { log("encoder error: \(error)"); return }
            if out.packetCount > 0, let descs = out.packetDescriptions {
                for i in 0..<Int(out.packetCount) {
                    let d = descs[i]
                    let len = Int(d.mDataByteSize)
                    var frame = adts(len)
                    frame.append(out.data.advanced(by: Int(d.mStartOffset)).assumingMemoryBound(to: UInt8.self), count: len)
                    emit(frame)
                }
            }
            if status != .haveData { return }
        }
    }

    private func adts(_ payload: Int) -> Data {
        let full = payload + 7
        let profile = 2, chan = 2
        return Data([
            0xFF, 0xF1,
            UInt8(((profile - 1) << 6) | (freqIndex << 2) | (chan >> 2)),
            UInt8(((chan & 3) << 6) | (full >> 11)),
            UInt8((full & 0x7FF) >> 3),
            UInt8(((full & 7) << 5) | 0x1F),
            0xFC,
        ])
    }
}

// MARK: - Servidor HTTP local (stream infinito tipo radio)

final class StreamServer {
    static let port: UInt16 = 47811
    private let listener: NWListener
    private let queue = DispatchQueue(label: "server")
    // Truco de latencia: AVPlayer no arranca hasta tener ~5 s cargados. Al conectarse
    // le mandamos ese silencio de golpe y retenemos el audio en vivo hasta que al
    // silencio le quede `cushion`. El retraso local queda ≈ cushion.
    private struct Client { let conn: NWConnection; let liveFrom: CFAbsoluteTime }
    private var clients: [ObjectIdentifier: Client] = [:]
    private var silence: [Data] = []
    private(set) var framesSent = 0

    func setSilence(_ frames: [Data]) { queue.async { self.silence = frames } }

    // Mientras está en pausa se descarta el audio en vivo (no se acumula retraso).
    private var paused = false
    func setPaused(_ p: Bool) { queue.async { self.paused = p } }

    /// Control desde la extensión de Spotify: GET /control/<cmd> → JSON.
    var onControl: ((String, @escaping (String) -> Void) -> Void)?
    static let cors = "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Allow-Private-Network: true\r\n"

    var clientCount: Int { queue.sync { clients.count } }

    init() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.stateUpdateHandler = { log("server: \($0)") }
        listener.start(queue: queue)
    }

    private func accept(_ c: NWConnection) {
        let key = ObjectIdentifier(c)
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.clients[key] = nil
            default: break
            }
        }
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self else { return }
            let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let first = req.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = first.split(separator: " ")
            let method = parts.first.map(String.init) ?? ""
            let path = parts.count > 1 ? String(parts[1]) : "/"
            if method == "OPTIONS" {
                let r = "HTTP/1.1 204 No Content\r\n\(Self.cors)Content-Length: 0\r\nConnection: close\r\n\r\n"
                c.send(content: r.data(using: .utf8), completion: .contentProcessed { _ in c.cancel() })
                return
            }
            if path.hasPrefix("/control/") {
                self.onControl?(path) { json in
                    let body = json.data(using: .utf8)!
                    let r = "HTTP/1.1 200 OK\r\n\(Self.cors)Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    c.send(content: r.data(using: .utf8)! + body, completion: .contentProcessed { _ in c.cancel() })
                }
                return
            }
            log("server: request\n" + req.split(separator: "\r\n").prefix(6).joined(separator: "\n"))
            let head = "HTTP/1.1 200 OK\r\nContent-Type: audio/aac\r\nCache-Control: no-cache, no-store\r\nConnection: close\r\nicy-name: Puente AirPlay\r\n\r\n"
            c.send(content: head.data(using: .utf8), completion: .contentProcessed { _ in })
            for f in self.silence { c.send(content: f, completion: .contentProcessed { _ in }) }
            let burst = Double(self.silence.count) * 1024 / 48000
            let wait = max(0, burst - Settings.cushion)
            self.clients[key] = Client(conn: c, liveFrom: CFAbsoluteTimeGetCurrent() + wait)
            log(String(format: "server: cliente con %.1f s de silencio, en vivo en %.1f s", burst, wait))
        }
    }

    func broadcast(_ frame: Data) {
        queue.async {
            self.framesSent += 1
            if self.paused { return }
            let now = CFAbsoluteTimeGetCurrent()
            for (key, cl) in self.clients where now >= cl.liveFrom {
                cl.conn.send(content: frame, completion: .contentProcessed { [weak self] err in
                    if err != nil { self?.clients[key] = nil; cl.conn.cancel() }
                })
            }
        }
    }

    func reset() {
        queue.sync {
            for c in clients.values { c.conn.cancel() }
            clients.removeAll()
        }
    }
}

// MARK: - App (barra de menú)

enum Source: Int { case file = 0, tone = 1, spotify = 2 }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var window: NSWindow!
    let player = AVPlayer()
    var server: StreamServer?
    let tap = SpotifyTap()
    let tone = TestToneSource()
    var encoder: AACEncoder?

    let debug = CommandLine.arguments.contains("--debug") || CommandLine.arguments.contains("--auto")
    let sourcePopup = NSPopUpButton()
    let playButton = NSButton(title: "Reproducir", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "")
    let picker = AVRoutePickerView()
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let barPicker = AVRoutePickerView()   // selector de AirPlay dentro del ícono de la barra

    var playing = false
    var loopObserver: Any?
    var statusObservation: NSKeyValueObservation?
    var currentSource: Source?
    var bridgePaused = false
    var shownPicker = false
    var lastError: String?

    func applicationDidFinishLaunching(_ n: Notification) {
        log("---- inicio \(Bundle.main.bundlePath) ----")
        do { server = try StreamServer() } catch { log("server error: \(error)") }
        server?.onControl = { [weak self] path, respond in
            DispatchQueue.main.async { respond(self?.handleControl(path) ?? "{}") }
        }
        buildWindow()
        buildStatusItem()
        autoRegisterLoginItem()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }

        if debug { showWindow() }

        // Autotest: --auto <0|1|2> [--muted] arranca solo y loguea el estado.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--auto"), i + 1 < args.count, let n = Int(args[i + 1]) {
            player.isMuted = args.contains("--muted")
            sourcePopup.selectItem(at: n)
            togglePlay()
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                guard let self else { return }
                log("estado:\n" + self.status.stringValue)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ n: Notification) { stopAll() }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return true
    }

    // MARK: UI

    func buildWindow() {
        sourcePopup.addItems(withTitles: ["1. Archivo de prueba", "2. Stream en vivo de prueba", "3. Spotify"])
        sourcePopup.selectItem(at: Source.spotify.rawValue)
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.bezelStyle = .rounded
        picker.player = player
        picker.isRoutePickerButtonBordered = true
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 32).isActive = true
        status.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        status.preferredMaxLayoutWidth = 400

        let title = NSTextField(labelWithString: "Altavoz para Spotify:")
        title.font = .boldSystemFont(ofSize: 13)
        let row = NSStackView(views: [title, picker])
        let hint = NSTextField(wrappingLabelWithString:
            "Tocá el ícono y elegí el HomePod. Después prendé y apagá el envío con el botón de AirPlay en Spotify o desde el menú de la barra.")
        hint.preferredMaxLayoutWidth = 400
        var views: [NSView] = [row, hint, status]
        if debug { views.append(NSStackView(views: [sourcePopup, playButton])) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Puente AirPlay"
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.center()
    }

    // Click izquierdo en el ícono = selector de altavoz de macOS (como el Centro de Control).
    // Click derecho = menú de la app.
    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        guard let button = statusItem.button else { return }
        barPicker.player = player
        barPicker.isRoutePickerButtonBordered = false
        barPicker.setRoutePickerButtonColor(.labelColor, for: .normal)
        barPicker.setRoutePickerButtonColor(.controlAccentColor, for: .active)
        barPicker.menu = menu            // click derecho
        barPicker.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(barPicker)
        NSLayoutConstraint.activate([
            barPicker.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            barPicker.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            barPicker.topAnchor.constraint(equalTo: button.topAnchor),
            barPicker.bottomAnchor.constraint(equalTo: button.bottomAnchor),
        ])
        button.menu = menu
        updateUI()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            func tree(_ v: NSView, _ d: Int) -> String {
                String(repeating: "  ", count: d) + "\(type(of: v)) \(Int(v.frame.width))x\(Int(v.frame.height))\n" + v.subviews.map { tree($0, d + 1) }.joined()
            }
            self.pickerButton()?.menu = self.menu   // click derecho también sobre el botón interno
            log("barPicker árbol (botón \(self.statusItem.button?.frame.size ?? .zero)):\n" + tree(self.barPicker, 0))
        }
    }

    /// Abre el selector de la barra por código (si AVKit expone un botón interno).
    func pickerButton() -> NSButton? {
        func find(_ v: NSView) -> NSButton? {
            if let b = v as? NSButton { return b }
            for sv in v.subviews { if let b = find(sv) { return b } }
            return nil
        }
        return find(barPicker)
    }

    @discardableResult func openBarPicker() -> Bool {
        guard let b = pickerButton() else { log("barPicker: sin botón interno"); return false }
        b.performClick(nil)
        return true
    }

    @objc func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = currentSource == .spotify ? (bridgePaused ? "en pausa" : "enviando") : "apagado"
        menu.addItem(NSMenuItem(title: "Spotify → AirPlay: \(state)", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Click en el ícono para elegir altavoz", action: nil, keyEquivalent: ""))
        if let e = lastError { menu.addItem(NSMenuItem(title: "⚠︎ \(e)", action: nil, keyEquivalent: "")) }
        menu.addItem(.separator())
        let t = NSMenuItem(title: "Enviar Spotify a AirPlay", action: #selector(toggleSpotify), keyEquivalent: "")
        t.target = self
        t.state = currentSource == .spotify ? .on : .off
        menu.addItem(t)
        let w = NSMenuItem(title: "Ver estado…", action: #selector(showWindow), keyEquivalent: "")
        w.target = self
        menu.addItem(w)
        menu.addItem(.separator())
        let l = NSMenuItem(title: "Abrir al iniciar sesión", action: #selector(toggleLoginItem), keyEquivalent: "")
        l.target = self
        l.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(l)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Salir de Puente AirPlay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func updateUI() {
        playButton.title = playing ? "Parar" : "Reproducir"
        sourcePopup.isEnabled = !playing
        let on = currentSource == .spotify
        let names = on ? ["airplay.audio.circle.fill", "airplayaudio.circle.fill", "airplay.audio", "airplayaudio"]
                       : ["airplay.audio", "airplayaudio"]
        _ = names
        barPicker.alphaValue = (!on || bridgePaused) ? 0.55 : 1.0
        statusItem?.button?.toolTip = on ? (bridgePaused ? "Spotify → AirPlay (en pausa)" : "Spotify → AirPlay") : "Puente AirPlay"
    }

    // MARK: Inicio de sesión

    func autoRegisterLoginItem() {
        // Solo desde una ubicación estable (~/Applications o /Applications) y una única vez.
        let path = Bundle.main.bundlePath
        guard path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/") else { return }
        let key = "didAutoRegisterLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        do { try SMAppService.mainApp.register() } catch { log("login item error: \(error)") }
        log("login item: \(SMAppService.mainApp.status.rawValue)")
    }

    @objc func toggleLoginItem() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            lastError = "Inicio de sesión: \(error.localizedDescription)"
            log("login item error: \(error)")
        }
        if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        log("login item: \(svc.status.rawValue)")
    }

    // MARK: Fuentes

    @objc func toggleSpotify() {
        if currentSource == .spotify { stopAll() } else { startSpotify() }
    }

    func startSpotify() {
        start(.spotify)
        // Primera vez en esta sesión: abrir el selector de la barra para elegir el HomePod.
        if currentSource == .spotify && !shownPicker {
            shownPicker = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if self?.openBarPicker() != true { self?.showWindow() }
            }
        }
    }

    @objc func togglePlay() {
        if playing { stopAll() } else { start(Source(rawValue: sourcePopup.indexOfSelectedItem) ?? .file) }
    }

    func start(_ src: Source) {
        if playing { stopAll() }
        do {
            try startSource(src)
            currentSource = src
            lastError = nil
            playing = true
        } catch {
            log("start error: \(error)")
            stopAll()
            lastError = "\(error)"
        }
        updateUI()
    }

    func startSource(_ src: Source) throws {
        log("fuente: \(src)")
        switch src {
        case .file:
            guard let url = Bundle.main.url(forResource: "prueba", withExtension: "m4a") else {
                throw SimpleError(description: "Falta prueba.m4a en la app")
            }
            let item = AVPlayerItem(url: url)
            loopObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                self?.player.seek(to: .zero); self?.player.play()
            }
            player.replaceCurrentItem(with: item)
            player.play()
        case .tone:
            let enc = try AACEncoder(input: tone.format)
            enc.onFrame = { [weak self] in self?.server?.broadcast($0) }
            encoder = enc
            server?.setSilence(Settings.burst > 0 ? enc.silenceFrames(seconds: Settings.burst) : [])
            tone.onBuffer = { [weak enc] in enc?.encode($0) }
            tone.startTone()
            playStream()
        case .spotify:
            let procs = CA.spotifyProcesses()
            log("procesos spotify: \(procs)")
            guard !procs.isEmpty else {
                throw SimpleError(description: "No encontré audio de Spotify. Poné play en Spotify y probá de nuevo.")
            }
            try tap.start(processes: procs.map(\.id))
            guard let fmt = tap.format else { throw SimpleError(description: "tap sin formato") }
            let enc = try AACEncoder(input: fmt)
            enc.onFrame = { [weak self] in self?.server?.broadcast($0) }
            encoder = enc
            server?.setSilence(Settings.burst > 0 ? enc.silenceFrames(seconds: Settings.burst) : [])
            tap.onBuffer = { [weak enc] in enc?.encode($0) }
            playStream()
        }
    }

    func playStream() {
        let url = URL(string: "http://127.0.0.1:\(StreamServer.port)/stream.aac?t=\(Int(Date().timeIntervalSince1970))")!
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 0.5
        player.automaticallyWaitsToMinimizeStalling = false
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                log("item listo, arrancando")
                self?.player.playImmediately(atRate: 1)
            }
        }
        player.replaceCurrentItem(with: item)
    }

    func stopAll() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        statusObservation = nil
        if let o = loopObserver { NotificationCenter.default.removeObserver(o); loopObserver = nil }
        tone.stop(); tone.onBuffer = nil
        tap.stop(); tap.onBuffer = nil
        encoder = nil
        server?.reset()
        server?.setPaused(false)
        bridgePaused = false
        currentSource = nil
        playing = false
        updateUI()
    }

    // MARK: Control desde la extensión

    func handleControl(_ path: String) -> String {
        let cmd = path.dropFirst("/control/".count).split(separator: "?").first.map(String.init) ?? ""
        if cmd != "status" { log("control: \(cmd)") }
        let streaming = currentSource == .spotify || currentSource == .tone
        switch cmd {
        case "start":
            if currentSource != .spotify { startSpotify() }
        case "stop":
            if playing { stopAll() }
        case "pause":
            if streaming && !bridgePaused {
                bridgePaused = true
                server?.setPaused(true)
                player.pause()
            }
        case "resume":
            if streaming && bridgePaused {
                bridgePaused = false
                server?.setPaused(false)
                player.playImmediately(atRate: 1)
            }
        case "show":
            showWindow()
        default: break
        }
        if cmd == "pause" || cmd == "resume" { updateUI() }
        let err = lastError.map { "\"" + $0.replacingOccurrences(of: "\"", with: "'") + "\"" } ?? "null"
        return "{\"running\":true,\"active\":\(currentSource == .spotify),\"paused\":\(bridgePaused),\"error\":\(err)}"
    }

    // MARK: Estado

    func refresh() {
        var lines: [String] = []
        let state = currentSource == .spotify ? (bridgePaused ? "en pausa" : "enviando") : (playing ? "prueba" : "apagado")
        lines.append("Estado: \(state)")
        let procs = CA.spotifyProcesses()
        lines.append("Spotify en Core Audio: \(procs.isEmpty ? "no aparece" : "sí")")
        if tap.format != nil { lines.append(String(format: "Nivel capturado: %.3f", tap.peak)) }
        if let e = lastError { lines.append("Error: \(e)") }
        if debug {
            let sysOut = CA.string(CA.defaultOutputDevice(), kAudioObjectPropertyName) ?? "?"
            lines.append("Salida del sistema: \(sysOut)")
            let tcs: String
            switch player.timeControlStatus {
            case .playing: tcs = "reproduciendo"
            case .paused: tcs = "pausado"
            case .waitingToPlayAtSpecifiedRate: tcs = "esperando (\(player.reasonForWaitingToPlay?.rawValue ?? "-"))"
            @unknown default: tcs = "?"
            }
            lines.append("Player: \(tcs)")
            if let item = player.currentItem {
                let st = ["desconocido", "listo", "falló"][min(item.status.rawValue, 2)]
                lines.append("Item: \(st)\(item.error.map { " — \($0.localizedDescription)" } ?? "")")
                let loadedEnd = item.loadedTimeRanges.last.map { CMTimeGetSeconds($0.timeRangeValue.end) } ?? 0
                let pos = CMTimeGetSeconds(item.currentTime())
                lines.append(String(format: "Buffer: %.1f s (pos %.1f, cargado hasta %.1f, rate %.2f)",
                                    loadedEnd - pos, pos, loadedEnd, player.rate))
            }
            if let s = server { lines.append("Stream: \(s.clientCount) cliente(s), \(s.framesSent) frames") }
        }
        status.stringValue = lines.joined(separator: "\n")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
