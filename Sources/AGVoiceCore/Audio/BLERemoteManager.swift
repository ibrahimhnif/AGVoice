import CoreBluetooth
import Foundation

/// Pure-Swift, zero-dependency CoreBluetooth manager for the ESP32-S3 AGVoice Remote.
/// Streams 16 kHz mono IMA-ADPCM audio (decoded to 16 kHz Int16 LE PCM) and hardware button events.
public final class BLERemoteManager: NSObject, ObservableObject {
    public enum Button: UInt8, Sendable {
        case none   = 0
        case ptt    = 1
        case pin    = 2
        case cancel = 3
    }

    public enum EventType: UInt8, Sendable {
        case buttonDown       = 0x01
        case buttonUpTap      = 0x02 // Released < 300 ms
        case buttonUpHold     = 0x03 // Released >= 300 ms
        case buttonHoldTick   = 0x04 // Fired at 300 ms while held
        case micStreamStarted = 0x10
        case micStreamStopped = 0x11
    }

    public enum LEDState: UInt8, Sendable {
        case off          = 0
        case connected    = 1
        case listening    = 2
        case transcribing = 3
        case liveChat     = 4
        case speaking     = 5
        case error        = 6
    }

    public enum Chime: UInt8, Sendable {
        case start     = 1
        case stop      = 2
        case sent      = 3
        case cancel    = 4
        case error     = 5
        case connected = 6
    }

    public struct ControlEvent: Sendable, Equatable {
        public let type: EventType
        public let button: Button
        public let durationMs: UInt16

        public init(type: EventType, button: Button, durationMs: UInt16) {
            self.type = type
            self.button = button
            self.durationMs = durationMs
        }
    }

    public struct AudioFrameStats: Sendable {
        public let pcm16LE: Data
        public let normalizedLevel: Float
        public let averageDecibels: Float
        public let peakDecibels: Float
    }

    public struct DeviceTelemetry: Sendable, Equatable {
        public let version: UInt8
        public let pttMode: RemotePTTMode
        public let micGain: Double
        public let speakerVolume: Int
        public let holdThresholdMs: Int
        public let batteryPercent: Int
        public let batteryMillivolts: Int
        public let micRMS: UInt16
        public let isMicStreaming: Bool
        public let isSpeakerPlaying: Bool
        public let hasBatterySensor: Bool
        public let noiseReduction: RemoteNoiseReductionMode
        public let ledStateRaw: UInt8

        public var normalizedMicLevel: Float {
            let f = Float(micRMS) / 32768.0
            let db: Float = f > 1e-7 ? 20.0 * log10(f) : -160.0
            return AudioRecorder.normalizeDecibels(db)
        }
    }

    // GATT UUIDs (see agvoice-remote/docs/PROTOCOL.md)
    public static let serviceUUID   = CBUUID(string: "A6701CE0-0001-4B5E-9A1F-000000000001")
    public static let micTxUUID     = CBUUID(string: "A6701CE0-0002-4B5E-9A1F-000000000001")
    public static let spkRxUUID     = CBUUID(string: "A6701CE0-0003-4B5E-9A1F-000000000001")
    public static let eventsUUID    = CBUUID(string: "A6701CE0-0004-4B5E-9A1F-000000000001")
    public static let hostCmdUUID   = CBUUID(string: "A6701CE0-0005-4B5E-9A1F-000000000001")
    public static let telemetryUUID = CBUUID(string: "A6701CE0-0006-4B5E-9A1F-000000000001")
    public static let battSvcUUID   = CBUUID(string: "180F")
    public static let battLvlUUID   = CBUUID(string: "2A19")

    // Published state (always updated on MainActor/main queue)
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var isScanning: Bool = false
    @Published public private(set) var isStreamingMic: Bool = false
    @Published public private(set) var batteryPercent: Int? = nil
    @Published public private(set) var telemetry: DeviceTelemetry? = nil
    @Published public private(set) var deviceName: String? = nil
    @Published public private(set) var statusDescription: String = "Off"

    /// Called on main queue when a remote hardware button or mic-stream control event arrives.
    public var onControlEvent: ((ControlEvent) -> Void)?
    /// Called on BLE audio queue for each decoded 20 ms 16 kHz Int16 LE mono PCM frame.
    public var onAudioFrame: ((AudioFrameStats) -> Void)?
    /// Called on main queue once host command characteristic is ready (ideal for pushing device config).
    public var onReadyForCommands: (() -> Void)?

    private let bleQueue = DispatchQueue(label: "com.agvoice.ble.remote", qos: .userInteractive)
    private let speakerStreamQueue = DispatchQueue(label: "com.agvoice.ble.speaker", qos: .userInitiated)
    private let generationLock = NSLock()
    private var speakerGeneration: UInt64 = 0
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var spkRxChar: CBCharacteristic?
    private var hostCmdChar: CBCharacteristic?

    private var txSeq: UInt16 = 0
    private var shouldScan = false

    public override init() {
        super.init()
    }

    public func start() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.shouldScan = true
            DispatchQueue.main.async {
                self.isEnabled = true
                if !self.isConnected {
                    self.statusDescription = "Searching for AGVoice-Remote…"
                }
            }
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.bleQueue)
            } else if self.central?.state == .poweredOn && self.peripheral == nil {
                self.beginScan()
            }
        }
    }

    public func stop() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.shouldScan = false
            self.central?.stopScan()
            if let p = self.peripheral {
                self.central?.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.spkRxChar = nil
            self.hostCmdChar = nil
            DispatchQueue.main.async {
                self.isEnabled = false
                self.isConnected = false
                self.isScanning = false
                self.isStreamingMic = false
                self.statusDescription = "Off"
            }
        }
    }

    public func reconnect() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.shouldScan = true
            self.central?.stopScan()
            if let p = self.peripheral {
                self.central?.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.spkRxChar = nil
            self.hostCmdChar = nil
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.bleQueue)
            } else if self.central?.state == .poweredOn {
                self.beginScan()
            }
        }
    }

    // MARK: - Host -> Remote Commands

    public func setLED(_ state: LEDState) {
        sendCommand(0x01, arg: state.rawValue)
    }

    public func setMicStreaming(_ enabled: Bool) {
        sendCommand(0x02, arg: enabled ? 1 : 0)
    }

    public func playChime(_ chime: Chime) {
        sendCommand(0x03, arg: chime.rawValue)
    }

    public func setVolume(_ percent: UInt8) {
        sendCommand(0x04, arg: min(percent, 100))
    }

    public func flushSpeaker() {
        _ = bumpSpeakerGeneration()
        sendCommand(0x05, arg: 0)
    }

    /// Sets ESP32 INMP441 digital mic gain (1.0x .. 16.0x), persisted to ESP32 NVS.
    public func setMicGain(_ gain: Double) {
        let clamped = max(1.0, min(16.0, gain))
        let arg = UInt8(clamping: Int((clamped * 10.0).rounded()))
        sendCommand(0x06, arg: arg)
    }

    /// Sets ESP32 Orange PTT button mode (0=Hybrid, 1=HoldOnly, 2=TapToggle), persisted to ESP32 NVS.
    public func setPTTMode(_ mode: RemotePTTMode) {
        sendCommand(0x07, arg: UInt8(clamping: mode.rawValue))
    }

    /// Sets ESP32 hold threshold in milliseconds (150..800 ms, 10 ms steps), persisted to ESP32 NVS.
    public func setHoldThresholdMs(_ ms: Int) {
        let clamped = max(150, min(800, ms))
        sendCommand(0x08, arg: UInt8(clamping: clamped / 10))
    }

    /// Sets ESP32 real-time speech noise reduction DSP mode (0=Off, 1=Standard, 2=Strong), persisted to NVS.
    public func setNoiseReduction(_ mode: RemoteNoiseReductionMode) {
        sendCommand(0x09, arg: UInt8(clamping: mode.rawValue))
    }

    private func bumpSpeakerGeneration() -> UInt64 {
        generationLock.lock()
        speakerGeneration &+= 1
        let gen = speakerGeneration
        generationLock.unlock()
        return gen
    }

    private func currentSpeakerGeneration() -> UInt64 {
        generationLock.lock()
        let gen = speakerGeneration
        generationLock.unlock()
        return gen
    }

    /// Real-time FIFO handle for streaming incremental 16 kHz mono Int16 PCM chunks (e.g., Gemini Live Audio)
    /// directly to the ESP32-S3 GY-PCM5102 DAC with ~60 ms jitter buffering and instant interruption support.
    public final class SpeakerStreamHandle: @unchecked Sendable {
        private let lock = NSLock()
        private let signal = DispatchSemaphore(value: 0)
        private var buffer: [Int16] = []
        private var finished = false
        private var aborted = false

        fileprivate init() {}

        public func append(_ samples: [Int16]) {
            guard !samples.isEmpty else { return }
            lock.lock()
            if !finished && !aborted {
                buffer.append(contentsOf: samples)
            }
            lock.unlock()
            signal.signal()
        }

        public func finish() {
            lock.lock()
            finished = true
            lock.unlock()
            signal.signal()
        }

        public func abort() {
            lock.lock()
            aborted = true
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
            signal.signal()
        }

        fileprivate func popFrame(frameSize: Int) -> (samples: [Int16], isLast: Bool)? {
            while true {
                lock.lock()
                if aborted {
                    lock.unlock()
                    return nil
                }
                if buffer.count >= frameSize {
                    let frame = Array(buffer[0..<frameSize])
                    buffer.removeFirst(frameSize)
                    let isLast = finished && buffer.isEmpty
                    lock.unlock()
                    return (frame, isLast)
                }
                if finished {
                    if buffer.isEmpty {
                        lock.unlock()
                        return nil
                    }
                    var frame = buffer
                    buffer.removeAll(keepingCapacity: false)
                    frame.append(contentsOf: repeatElement(Int16(0), count: frameSize - frame.count))
                    lock.unlock()
                    return (frame, true)
                }
                lock.unlock()
                _ = signal.wait(timeout: .now() + .milliseconds(40))
            }
        }
    }

    /// Starts a live incremental 16 kHz PCM speaker stream (plays chunks as they arrive over BLE).
    public func beginSpeakerPCMStream(
        interruptExisting: Bool = true,
        completion: (() -> Void)? = nil
    ) -> SpeakerStreamHandle {
        let myGen: UInt64
        if interruptExisting {
            myGen = bumpSpeakerGeneration()
            sendCommand(0x05, arg: 0)
        } else {
            myGen = currentSpeakerGeneration()
        }

        let handle = SpeakerStreamHandle()
        speakerStreamQueue.async { [weak self] in
            defer { completion?() }
            guard let self else { return }

            let frameSize = 320 // 20 ms @ 16 kHz
            var enc = IMAADPCMCodec()
            var sentFrames = 0
            var startTime: Date? = nil

            while true {
                if self.currentSpeakerGeneration() != myGen {
                    handle.abort()
                    return
                }
                guard let popped = handle.popFrame(frameSize: frameSize) else {
                    return
                }
                if self.currentSpeakerGeneration() != myGen {
                    handle.abort()
                    return
                }
                if startTime == nil {
                    startTime = Date()
                }

                let isFirst = (sentFrames == 0)
                let packetFlags: UInt8 = (isFirst ? 0x01 : 0x00) | (popped.isLast ? 0x02 : 0x00)
                let slice = popped.samples

                let sem = DispatchSemaphore(value: 0)
                var canContinue = false
                self.bleQueue.async { [weak self] in
                    defer { sem.signal() }
                    guard let self, let p = self.peripheral, let ch = self.spkRxChar else { return }
                    let pkt = Self.makeAudioPacket(
                        seq: self.txSeq,
                        flags: packetFlags,
                        samples: slice,
                        encoder: &enc
                    )
                    self.txSeq &+= 1
                    p.writeValue(pkt, for: ch, type: .withoutResponse)
                    canContinue = true
                }
                sem.wait()
                guard canContinue else {
                    handle.abort()
                    return
                }

                sentFrames += 1
                if popped.isLast {
                    return
                }

                if sentFrames > 3, let t0 = startTime {
                    let targetElapsed = Double(sentFrames - 3) * 0.0196
                    let actualElapsed = Date().timeIntervalSince(t0)
                    let sleepSec = targetElapsed - actualElapsed
                    if sleepSec > 0.001 {
                        Thread.sleep(forTimeInterval: sleepSec)
                    } else if sleepSec < -0.25 {
                        // Resync pacing clock if upstream paused briefly between chunks
                        startTime = Date().addingTimeInterval(-Double(sentFrames - 3) * 0.0196)
                    }
                } else {
                    Thread.sleep(forTimeInterval: 0.006)
                }
            }
        }

        return handle
    }

    /// Streams 16 kHz signed 16-bit mono PCM (e.g. TTS audio) to the remote's GY-PCM5102 DAC.
    /// Paces frames on a dedicated queue so BLE mic/button callbacks remain responsive.
    public func streamSpeakerPCM16kHz(
        _ samples: [Int16],
        interruptExisting: Bool = true,
        completion: (() -> Void)? = nil
    ) {
        let myGen: UInt64
        if interruptExisting {
            myGen = bumpSpeakerGeneration()
            sendCommand(0x05, arg: 0) // flush any stale audio in ESP32 ring buffer
        } else {
            myGen = currentSpeakerGeneration()
        }

        speakerStreamQueue.async { [weak self] in
            defer { completion?() }
            guard let self, !samples.isEmpty else { return }

            let frameSize = 320 // 20 ms @ 16 kHz
            var padded = samples
            let rem = padded.count % frameSize
            if rem != 0 {
                padded.append(contentsOf: repeatElement(Int16(0), count: frameSize - rem))
            }

            var enc = IMAADPCMCodec()
            var offset = 0
            // Small lead-in burst (3 frames = 60 ms) to prime ESP32 ring buffer against BLE jitter
            var sentFrames = 0
            let startTime = Date()

            while offset < padded.count {
                if self.currentSpeakerGeneration() != myGen {
                    return
                }

                let slice = Array(padded[offset..<(offset + frameSize)])
                let isFirst = (offset == 0)
                let isLast = (offset + frameSize >= padded.count)
                let packetFlags: UInt8 = (isFirst ? 0x01 : 0x00) | (isLast ? 0x02 : 0x00)

                let sem = DispatchSemaphore(value: 0)
                var canContinue = false
                self.bleQueue.async { [weak self] in
                    defer { sem.signal() }
                    guard let self, let p = self.peripheral, let ch = self.spkRxChar else { return }
                    let pkt = Self.makeAudioPacket(
                        seq: self.txSeq,
                        flags: packetFlags,
                        samples: slice,
                        encoder: &enc
                    )
                    self.txSeq &+= 1
                    p.writeValue(pkt, for: ch, type: .withoutResponse)
                    canContinue = true
                }
                sem.wait()
                guard canContinue else { return }

                offset += frameSize
                sentFrames += 1

                if sentFrames > 3 {
                    let targetElapsed = Double(sentFrames - 3) * 0.0196
                    let actualElapsed = Date().timeIntervalSince(startTime)
                    let sleepSec = targetElapsed - actualElapsed
                    if sleepSec > 0.001 {
                        Thread.sleep(forTimeInterval: sleepSec)
                    }
                } else {
                    Thread.sleep(forTimeInterval: 0.006)
                }
            }
        }
    }

    private func sendCommand(_ cmd: UInt8, arg: UInt8) {
        bleQueue.async { [weak self] in
            guard let self, let p = self.peripheral, let ch = self.hostCmdChar else { return }
            p.writeValue(Data([cmd, arg]), for: ch, type: .withoutResponse)
        }
    }

    private func beginScan() {
        guard let central else { return }
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        DispatchQueue.main.async {
            self.isScanning = true
            self.statusDescription = "Searching for AGVoice-Remote…"
        }
    }

    // MARK: - Packet Framing Helpers (Testable)

    public static func makeAudioPacket(
        seq: UInt16,
        flags: UInt8,
        samples: [Int16],
        encoder: inout IMAADPCMCodec
    ) -> Data {
        var pkt = Data(capacity: 6 + samples.count / 2)
        var seqLE = seq.littleEndian
        var predLE = Int16(clamping: encoder.predictor).littleEndian
        pkt.append(Data(bytes: &seqLE, count: 2))
        pkt.append(Data(bytes: &predLE, count: 2))
        pkt.append(UInt8(encoder.stepIndex))
        pkt.append(flags)
        pkt.append(encoder.encodeBlock(samples))
        return pkt
    }

    public static func decodeAudioPacket(_ data: Data) -> [Int16]? {
        guard data.count > 6 else { return nil }
        let predRaw = data.withUnsafeBytes { $0.load(fromByteOffset: 2, as: Int16.self) }
        let stepIndex = data[4]
        var decoder = IMAADPCMCodec(predictor: Int32(Int16(littleEndian: predRaw)), stepIndex: Int(stepIndex))
        return decoder.decodeBlock(data.subdata(in: 6..<data.count))
    }

    public static func parseControlEvent(_ data: Data) -> ControlEvent? {
        guard data.count >= 4,
              let evtType = EventType(rawValue: data[0]),
              let btn = Button(rawValue: data[1]) else {
            return nil
        }
        let durRaw = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self) }
        return ControlEvent(type: evtType, button: btn, durationMs: UInt16(littleEndian: durRaw))
    }

    public static func parseTelemetry(_ data: Data) -> DeviceTelemetry? {
        guard data.count >= 12 else { return nil }
        let version = data[0]
        let pttMode = RemotePTTMode(rawValue: Int(data[1])) ?? .hybrid
        let micGain = Double(data[2]) / 10.0
        let spkVol = Int(data[3])
        let holdMs = Int(data[4]) * 10
        let battPct = Int(data[5])
        let battMv = Int(UInt16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) }))
        let micRms = UInt16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self) })
        let flags = data[10]
        let ledRaw = data[11]
        let nrRaw = Int((flags >> 3) & 0x03)
        let nrMode = RemoteNoiseReductionMode(rawValue: nrRaw) ?? .standard
        return DeviceTelemetry(
            version: version,
            pttMode: pttMode,
            micGain: micGain,
            speakerVolume: spkVol,
            holdThresholdMs: holdMs,
            batteryPercent: battPct,
            batteryMillivolts: battMv,
            micRMS: micRms,
            isMicStreaming: (flags & 0x01) != 0,
            isSpeakerPlaying: (flags & 0x02) != 0,
            hasBatterySensor: (flags & 0x04) != 0,
            noiseReduction: nrMode,
            ledStateRaw: ledRaw
        )
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension BLERemoteManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if shouldScan && peripheral == nil {
                beginScan()
            }
        case .unauthorized:
            DispatchQueue.main.async {
                self.isScanning = false
                self.statusDescription = "Bluetooth permission required"
            }
        case .poweredOff:
            DispatchQueue.main.async {
                self.isConnected = false
                self.isScanning = false
                self.statusDescription = "Bluetooth is off"
            }
        default:
            break
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        self.peripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        central.connect(peripheral, options: nil)
        DispatchQueue.main.async {
            self.isScanning = false
            self.statusDescription = "Connecting to \(peripheral.name ?? "AGVoice-Remote")…"
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? "AGVoice-Remote"
        DispatchQueue.main.async {
            self.isConnected = true
            self.isScanning = false
            self.deviceName = name
            self.statusDescription = "Connected · \(name)"
        }
        peripheral.discoverServices([Self.serviceUUID, Self.battSvcUUID])
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        self.peripheral = nil
        self.spkRxChar = nil
        self.hostCmdChar = nil
        DispatchQueue.main.async {
            self.isConnected = false
            self.isStreamingMic = false
            self.batteryPercent = nil
            self.telemetry = nil
            self.statusDescription = self.shouldScan ? "Reconnecting…" : "Disconnected"
        }
        if shouldScan && central.state == .poweredOn {
            beginScan()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for svc in services {
            if svc.uuid == Self.serviceUUID {
                peripheral.discoverCharacteristics(
                    [Self.micTxUUID, Self.spkRxUUID, Self.eventsUUID, Self.hostCmdUUID, Self.telemetryUUID],
                    for: svc
                )
            } else if svc.uuid == Self.battSvcUUID {
                peripheral.discoverCharacteristics([Self.battLvlUUID], for: svc)
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let chars = service.characteristics else { return }
        for ch in chars {
            switch ch.uuid {
            case Self.micTxUUID, Self.eventsUUID:
                peripheral.setNotifyValue(true, for: ch)
            case Self.spkRxUUID:
                self.spkRxChar = ch
            case Self.hostCmdUUID:
                self.hostCmdChar = ch
                DispatchQueue.main.async { [weak self] in
                    self?.onReadyForCommands?()
                }
            case Self.telemetryUUID:
                peripheral.readValue(for: ch)
                peripheral.setNotifyValue(true, for: ch)
            case Self.battLvlUUID:
                peripheral.readValue(for: ch)
                peripheral.setNotifyValue(true, for: ch)
            default:
                break
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let data = characteristic.value else { return }

        if characteristic.uuid == Self.micTxUUID {
            guard let pcm = Self.decodeAudioPacket(data), !pcm.isEmpty else { return }
            var sumSq: Float = 0
            var peak: Float = 0
            for s in pcm {
                let f = Float(s) / 32768.0
                sumSq += f * f
                let a = abs(f)
                if a > peak { peak = a }
            }
            let rms = sqrt(sumSq / Float(pcm.count))
            let avgDb: Float = rms > 1e-7 ? 20.0 * log10(rms) : -160.0
            let peakDb: Float = peak > 1e-7 ? 20.0 * log10(peak) : -160.0
            let normalized = AudioRecorder.normalizeDecibels(avgDb)
            let pcmData = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
            onAudioFrame?(AudioFrameStats(
                pcm16LE: pcmData,
                normalizedLevel: normalized,
                averageDecibels: avgDb,
                peakDecibels: peakDb
            ))
        } else if characteristic.uuid == Self.eventsUUID {
            guard let event = Self.parseControlEvent(data) else { return }
            if event.type == .micStreamStarted || event.type == .micStreamStopped {
                DispatchQueue.main.async {
                    self.isStreamingMic = (event.type == .micStreamStarted)
                }
            }
            DispatchQueue.main.async {
                self.onControlEvent?(event)
            }
        } else if characteristic.uuid == Self.telemetryUUID, let telem = Self.parseTelemetry(data) {
            DispatchQueue.main.async {
                self.telemetry = telem
                self.batteryPercent = telem.batteryPercent
                self.isStreamingMic = telem.isMicStreaming
            }
        } else if characteristic.uuid == Self.battLvlUUID, let pct = data.first {
            DispatchQueue.main.async {
                self.batteryPercent = Int(pct)
            }
        }
    }
}

// MARK: - Bit-Exact Intel/DVI IMA-ADPCM Codec (matches agvoice-remote/firmware/include/adpcm.h)

public struct IMAADPCMCodec: Sendable {
    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8,
    ]
    private static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]

    public var predictor: Int32
    public var stepIndex: Int

    public init(predictor: Int32 = 0, stepIndex: Int = 0) {
        self.predictor = predictor
        self.stepIndex = max(0, min(88, stepIndex))
    }

    public mutating func decodeBlock(_ bytes: Data) -> [Int16] {
        var out = [Int16]()
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(decodeNibble(Int(byte & 0x0F)))
            out.append(decodeNibble(Int((byte >> 4) & 0x0F)))
        }
        return out
    }

    public mutating func encodeBlock(_ samples: [Int16]) -> Data {
        var out = Data(count: samples.count / 2)
        for i in stride(from: 0, to: samples.count, by: 2) {
            let lo = encodeSample(samples[i])
            let hi = encodeSample(samples[i + 1])
            out[i >> 1] = (hi << 4) | (lo & 0x0F)
        }
        return out
    }

    private mutating func decodeNibble(_ nibble: Int) -> Int16 {
        let step = Self.stepTable[stepIndex]
        var vpdiff = step >> 3
        if (nibble & 4) != 0 { vpdiff += step }
        if (nibble & 2) != 0 { vpdiff += step >> 1 }
        if (nibble & 1) != 0 { vpdiff += step >> 2 }

        predictor = (nibble & 8) != 0 ? (predictor - vpdiff) : (predictor + vpdiff)
        predictor = max(-32768, min(32767, predictor))
        stepIndex = max(0, min(88, stepIndex + Self.indexTable[nibble & 0x0F]))
        return Int16(predictor)
    }

    private mutating func encodeSample(_ sample: Int16) -> UInt8 {
        var diff = Int32(sample) - predictor
        var nibble = 0
        if diff < 0 {
            nibble = 8
            diff = -diff
        }
        var step = Self.stepTable[stepIndex]
        var vpdiff = step >> 3
        if diff >= step { nibble |= 4; diff -= step; vpdiff += step }
        step >>= 1
        if diff >= step { nibble |= 2; diff -= step; vpdiff += step }
        step >>= 1
        if diff >= step { nibble |= 1; vpdiff += step }

        predictor = (nibble & 8) != 0 ? (predictor - vpdiff) : (predictor + vpdiff)
        predictor = max(-32768, min(32767, predictor))
        stepIndex = max(0, min(88, stepIndex + Self.indexTable[nibble]))
        return UInt8(nibble)
    }
}
