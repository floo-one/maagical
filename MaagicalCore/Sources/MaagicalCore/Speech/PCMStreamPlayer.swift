import AVFoundation
import CoreAudio
import Foundation
import OSLog

private let log = Logger(subsystem: "one.floo.maagical", category: "audio-out")

/// One audio engine graph (AVAudioEngine + player node + time-pitch unit), behind a protocol
/// so configuration-change and start-failure recovery are unit-tested without CoreAudio hardware.
protocol AudioPlaybackGraph: AnyObject, Sendable {
    var isRunning: Bool { get }
    var isNodePlaying: Bool { get }
    var hasValidOutputFormat: Bool { get }
    var currentDeviceID: AudioDeviceID? { get }
    var playedSeconds: Double { get }

    func setRate(_ rate: Float)
    func prepareAndStart() throws
    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void)
    func playNode()
    func pauseNode()
    func stopNode()
    func stopEngine()
    func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void)
    func invalidate()
}

/// CoreAudio device lookup, injectable for tests.
struct AudioOutputLookup: Sendable {
    var deviceIDForUID: @Sendable (String) -> AudioDeviceID?
    var defaultOutputDevice: @Sendable () -> AudioDeviceID?

    static let live = AudioOutputLookup(
        deviceIDForUID: PCMStreamPlayer.deviceID(forUID:),
        defaultOutputDevice: PCMStreamPlayer.defaultOutputDevice
    )
}

/// The AudioPlayer port on AVAudioEngine (design T8, performance notes P1 and P2).
///
/// - 16-bit mono 24 kHz PCM chunks become Float32 buffers scheduled on an AVAudioPlayerNode.
/// - An AVAudioUnitTimePitch node carries the part of the speed multiplier ElevenLabs cannot
///   (above 1.2), pitch preserved.
/// - Every buffer is scheduled with a `.dataPlayedBack` completion so memory is released
///   and `waitUntilDone` can resolve exactly when the last sample has rendered.
/// - The engine stays warm between reads and stops itself after 60 s idle.
/// - The graph is built off the main thread after launch (Sentry MAAGICAL-1): creating
///   AVAudioPlayerNode calls AudioComponentFindNext, which waits on a synchronous XPC reply
///   from the audio component registrar and froze the main thread for 2 s+ at startup.
/// - Observes `AVAudioEngineConfigurationChange` and rebuilds the graph when the output
///   hardware changes (sleep/wake, AirPods or monitor connect/disconnect) or when starting
///   the engine fails, so the player never gets wedged on a stale AUHAL device.
@MainActor
public final class PCMStreamPlayer: AudioPlayer {
    public nonisolated static let sampleRate = 24_000.0
    public static let idleStopDelay: Duration = .seconds(60)

    private enum AudioEngineError: LocalizedError {
        case invalidOutputFormat
        case notRunning
        case deviceBindingFailed

        var errorDescription: String? {
            switch self {
            case .invalidOutputFormat: return "audio output device has no valid format"
            case .notRunning: return "audio engine did not start"
            case .deviceBindingFailed: return "could not bind chosen speaker"
            }
        }
    }

    /// Engine, player node and time-pitch unit, connected. Built on a background thread at launch,
    /// then only touched on the main actor once handed over (hence the unchecked Sendable).
    private final class LiveGraph: AudioPlaybackGraph, @unchecked Sendable {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        private var configObserver: (any NSObjectProtocol)?

        init(format: AVAudioFormat, outputDeviceID: AudioDeviceID?) {
            // Set a custom speaker BEFORE touching mainMixerNode so AVAudioEngine connects
            // the mixer to outputNode at the target device's native sample rate.
            if let outputDeviceID, let unit = engine.outputNode.audioUnit {
                var device = outputDeviceID
                let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                                  kAudioUnitScope_Global, 0, &device,
                                                  UInt32(MemoryLayout<AudioDeviceID>.size))
                if status != noErr {
                    log.notice("Failed to set output device \(outputDeviceID, privacy: .public) (status=\(status, privacy: .public)); using system output")
                }
            }
            engine.attach(node)
            engine.attach(timePitch)
            engine.connect(node, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        }

        deinit {
            if let observer = configObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        var isRunning: Bool { engine.isRunning }
        var isNodePlaying: Bool { node.isPlaying }

        var hasValidOutputFormat: Bool {
            let out = engine.outputNode.outputFormat(forBus: 0)
            return out.sampleRate > 0 && out.channelCount > 0
        }

        var currentDeviceID: AudioDeviceID? {
            guard let unit = engine.outputNode.audioUnit else { return nil }
            var device = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                              kAudioUnitScope_Global, 0, &device, &size)
            return status == noErr && device != kAudioObjectUnknown ? device : nil
        }

        var playedSeconds: Double {
            guard let nodeTime = node.lastRenderTime, let time = node.playerTime(forNodeTime: nodeTime) else { return 0 }
            return Double(time.sampleTime) / time.sampleRate
        }

        func setRate(_ rate: Float) { timePitch.rate = rate }

        func prepareAndStart() throws {
            engine.prepare()
            try engine.start()
        }

        func scheduleBuffer(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) {
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                onPlayed()
            }
        }

        func playNode() { node.play() }
        func pauseNode() { node.pause() }

        func stopNode() {
            node.stop()
            node.reset()
        }

        func stopEngine() { engine.stop() }

        func observeConfigurationChange(_ handler: @escaping @Sendable () -> Void) {
            if let observer = configObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                handler()
            }
        }

        func invalidate() {
            if let observer = configObserver {
                NotificationCenter.default.removeObserver(observer)
                configObserver = nil
            }
            node.stop()
            node.reset()
            engine.stop()
        }
    }

    private struct ScheduledBuffer {
        let id: UInt64
        let buffer: AVAudioPCMBuffer
    }

    private struct TargetDevice {
        /// Concrete device ID expected on the output unit, or nil if unknown.
        let deviceID: AudioDeviceID?
        /// Non-nil only when pinning a user-chosen speaker; nil lets the engine follow system output.
        let explicitDeviceID: AudioDeviceID?
        var isExplicit: Bool { explicitDeviceID != nil }
    }

    private let format = AVAudioFormat(standardFormatWithSampleRate: PCMStreamPlayer.sampleRate, channels: 1)!
    private let makeGraph: @Sendable (AVAudioFormat, AudioDeviceID?) -> any AudioPlaybackGraph
    private let routing: AudioOutputLookup
    private var builtGraph: (any AudioPlaybackGraph)?
    /// Whether `builtGraph` was explicitly pinned to a chosen speaker (vs. following system output).
    private var builtWithExplicitDevice = false
    /// Bumped whenever the graph is invalidated so an outdated launch pre-build is discarded.
    private var buildTicket = 0
    private var rate: Float = 1

    /// Buffers scheduled (or queued while paused across a device change) and not yet rendered.
    /// Holds the same AVAudioPCMBuffer references AVAudioPlayerNode already retains, so a
    /// mid-read output change can re-schedule unplayed audio onto a rebuilt engine.
    private var pendingBuffers: [ScheduledBuffer] = []
    private var nextBufferID: UInt64 = 0
    /// True when a configuration change tore down the graph while paused, so `pendingBuffers`
    /// need to be scheduled on a fresh graph upon `resume()`.
    private var needsReschedule = false
    /// Duration of buffers whose `.dataPlayedBack` completion has already fired in this read.
    /// Used as the start offset of the first requeued buffer on mid-read graph rebuilds so
    /// alignment timing never advances ahead of what the listener has heard.
    private var completedSeconds: Double = 0
    /// Start offset of the current graph within this read (0 for the first graph, `completedSeconds` after rebuild).
    private var playedSecondsOffset: Double = 0
    /// Unrecoverable audio-output failure during this read, surfaced from `waitUntilDone()`.
    private var playbackFailure: Error?
    /// Set by `waitUntilDone`: the stream has no more buffers coming.
    private var streamEnded = false
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var idleStop: Task<Void, Never>?
    /// Bumped by `stop()` and graph rebuilds so completions from a stopped generation are ignored.
    private var generation = 0
    /// Set by `pause()`: new buffers queue up instead of starting the node again.
    private var paused = false

    /// Output device for the next read (Settings > Read > Speaker), nil = system output.
    /// A change while idle tears down the current graph so the next read binds cleanly.
    public var outputDeviceUID: String? {
        didSet {
            guard outputDeviceUID != oldValue else { return }
            if pendingBuffers.isEmpty {
                teardownGraph()
            }
        }
    }

    public convenience init() {
        self.init(prewarm: true, routing: .live, makeGraph: { LiveGraph(format: $0, outputDeviceID: $1) })
    }

    init(
        prewarm: Bool = false,
        routing: AudioOutputLookup = .live,
        makeGraph: @escaping @Sendable (AVAudioFormat, AudioDeviceID?) -> any AudioPlaybackGraph
    ) {
        self.routing = routing
        self.makeGraph = makeGraph
        if prewarm {
            let format = format
            let ticket = buildTicket
            Task { [weak self] in
                let graph = await Task.detached(priority: .utility) { makeGraph(format, nil) }.value
                self?.adoptPrebuilt(graph, ticket: ticket)
            }
        }
    }

    /// Takes the background-built graph unless a read, device change, or teardown beat it.
    private func adoptPrebuilt(_ graph: any AudioPlaybackGraph, ticket: Int) {
        guard builtGraph == nil, ticket == buildTicket, outputDeviceUID == nil else {
            graph.invalidate()
            return
        }
        install(graph, explicitDevice: false)
    }

    private func install(_ graph: any AudioPlaybackGraph, explicitDevice: Bool) {
        graph.setRate(rate)
        builtGraph = graph
        builtWithExplicitDevice = explicitDevice
        let graphID = ObjectIdentifier(graph)
        graph.observeConfigurationChange { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange(for: graphID)
            }
        }
    }

    @discardableResult
    private func buildAndInstallGraph(explicitDeviceID: AudioDeviceID?) -> any AudioPlaybackGraph {
        buildTicket += 1
        let graph = makeGraph(format, explicitDeviceID)
        install(graph, explicitDevice: explicitDeviceID != nil)
        return graph
    }

    private func teardownGraph() {
        // Preserve already-completed audio duration in case teardown happens between chunks of
        // an active read (route change, speaker switch, or failed restart); idle reads are at 0.
        playedSecondsOffset = completedSeconds
        buildTicket += 1
        builtGraph?.invalidate()
        builtGraph = nil
        builtWithExplicitDevice = false
    }

    private func resolveTargetDevice() -> TargetDevice {
        if let uid = outputDeviceUID {
            if let id = routing.deviceIDForUID(uid) {
                return TargetDevice(deviceID: id, explicitDeviceID: id)
            }
            log.notice("Speaker \(uid, privacy: .public) not found, using system output")
        }
        return TargetDevice(deviceID: routing.defaultOutputDevice(), explicitDeviceID: nil)
    }

    private func isReusable(_ graph: any AudioPlaybackGraph, for target: TargetDevice) -> Bool {
        guard graph.hasValidOutputFormat else { return false }
        guard builtWithExplicitDevice == target.isExplicit else { return false }
        if let wanted = target.deviceID {
            guard let current = graph.currentDeviceID, current == wanted else { return false }
        }
        return true
    }

    private func start(_ graph: any AudioPlaybackGraph) throws {
        guard graph.hasValidOutputFormat else { throw AudioEngineError.invalidOutputFormat }
        try graph.prepareAndStart()
        guard graph.isRunning else { throw AudioEngineError.notRunning }
    }

    private func buildAndStartGraph(explicitDeviceID: AudioDeviceID?) throws {
        let fresh = buildAndInstallGraph(explicitDeviceID: explicitDeviceID)
        do {
            if let explicitDeviceID, fresh.currentDeviceID != explicitDeviceID {
                throw AudioEngineError.deviceBindingFailed
            }
            try start(fresh)
        } catch {
            teardownGraph()
            throw error
        }
    }

    public func prepare() throws {
        if pendingBuffers.isEmpty {
            completedSeconds = 0
            playedSecondsOffset = 0
            playbackFailure = nil
        }
        try ensureEngineRunning()
    }

    private func ensureEngineRunning() throws {
        idleStop?.cancel()
        let target = resolveTargetDevice()
        if let existing = builtGraph {
            if existing.isRunning {
                if isReusable(existing, for: target) { return }
                teardownGraph()
            } else if isReusable(existing, for: target) {
                do {
                    try start(existing)
                    return
                } catch {
                    log.notice("Audio engine start failed, rebuilding graph: \(error.localizedDescription, privacy: .public)")
                    teardownGraph()
                }
            } else {
                teardownGraph()
            }
        }
        do {
            try buildAndStartGraph(explicitDeviceID: target.explicitDeviceID)
        } catch {
            // If a user-chosen speaker failed to bind or start, fall back once to system output.
            guard target.explicitDeviceID != nil else { throw error }
            log.notice("Chosen speaker failed to start, falling back to system output: \(error.localizedDescription, privacy: .public)")
            try buildAndStartGraph(explicitDeviceID: nil)
        }
    }

    private func handleConfigurationChange(for graphID: ObjectIdentifier) {
        guard let current = builtGraph, ObjectIdentifier(current) == graphID else { return }
        // Setting an explicit device before connect can post a benign notification after start
        // while the engine is already running cleanly; leave healthy playback alone.
        if current.isRunning && current.hasValidOutputFormat { return }

        log.notice("Audio configuration changed (pending=\(self.pendingBuffers.count, privacy: .public), paused=\(self.paused, privacy: .public))")
        if pendingBuffers.isEmpty {
            teardownGraph()
            return
        }

        generation += 1
        teardownGraph()

        if paused {
            needsReschedule = true
            return
        }

        do {
            try ensureEngineRunning()
            reschedulePendingBuffers()
            if let g = builtGraph, g.isRunning, !g.isNodePlaying {
                g.playNode()
            }
        } catch {
            log.notice("Audio recovery failed: \(error.localizedDescription, privacy: .public)")
            failPendingBuffers(error)
        }
    }

    nonisolated static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    nonisolated static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    public func schedule(pcm16: Data) {
        let frameCount = AVAudioFrameCount(pcm16.count / 2)
        guard frameCount > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount
        let out = buffer.floatChannelData![0]
        pcm16.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<Int(frameCount) {
                out[i] = Float(Int16(littleEndian: samples[i])) / 32768.0
            }
        }
        nextBufferID += 1
        let item = ScheduledBuffer(id: nextBufferID, buffer: buffer)

        if playbackFailure != nil { return }

        if paused {
            pendingBuffers.append(item)
            if !needsReschedule, let g = builtGraph {
                scheduleOnNode(item, graph: g)
            } else {
                needsReschedule = true
            }
            return
        }

        let previousGraph = builtGraph
        if builtGraph?.isRunning != true {
            do {
                try ensureEngineRunning()
            } catch {
                log.notice("Audio engine unavailable while scheduling buffer: \(error.localizedDescription, privacy: .public)")
                failPendingBuffers(error)
                return
            }
        }
        guard let g = builtGraph, g.isRunning else {
            failPendingBuffers(AudioEngineError.notRunning)
            return
        }
        pendingBuffers.append(item)
        if g !== previousGraph || needsReschedule {
            reschedulePendingBuffers()
        } else {
            scheduleOnNode(item, graph: g)
        }
        if !g.isNodePlaying { g.playNode() }
    }

    private func scheduleOnNode(_ item: ScheduledBuffer, graph: any AudioPlaybackGraph) {
        let gen = generation
        let id = item.id
        graph.scheduleBuffer(item.buffer) { [weak self] in
            Task { @MainActor in self?.bufferFinished(generation: gen, id: id) }
        }
    }

    private func reschedulePendingBuffers() {
        guard let g = builtGraph else { return }
        needsReschedule = false
        generation += 1
        for item in pendingBuffers {
            scheduleOnNode(item, graph: g)
        }
    }

    private func failPendingBuffers(_ error: Error) {
        generation += 1
        pendingBuffers.removeAll()
        needsReschedule = false
        let w = waiters
        waiters.removeAll()
        streamEnded = false
        if w.isEmpty {
            playbackFailure = error
        } else {
            playbackFailure = nil
            w.forEach { $0.resume(throwing: error) }
        }
        scheduleIdleStop()
    }

    private func bufferFinished(generation gen: Int, id: UInt64) {
        guard gen == generation else { return }
        if let index = pendingBuffers.firstIndex(where: { $0.id == id }) {
            let finished = pendingBuffers.remove(at: index)
            completedSeconds += Double(finished.buffer.frameLength) / PCMStreamPlayer.sampleRate
        }
        if pendingBuffers.isEmpty && streamEnded { resumeWaiters() }
    }

    public func setRate(_ rate: Double) {
        self.rate = Float(min(max(rate, 0.25), 4.0))
        builtGraph?.setRate(self.rate)
    }

    public var playedSeconds: Double {
        playedSecondsOffset + (builtGraph?.playedSeconds ?? 0)
    }

    public var isPlaying: Bool { (builtGraph?.isNodePlaying ?? false) && !pendingBuffers.isEmpty }

    public func waitUntilDone() async throws {
        if let error = playbackFailure {
            playbackFailure = nil
            streamEnded = false
            scheduleIdleStop()
            throw error
        }
        streamEnded = true
        if pendingBuffers.isEmpty {
            streamEnded = false
            completedSeconds = 0
            playedSecondsOffset = 0
            scheduleIdleStop()
            return
        }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    public func pause() {
        paused = true
        builtGraph?.pauseNode()
    }

    public func resume() {
        guard paused else { return }
        paused = false
        guard !pendingBuffers.isEmpty else { return }
        let previousGraph = builtGraph
        do {
            if builtGraph?.isRunning != true {
                try ensureEngineRunning()
            }
            guard let g = builtGraph, g.isRunning else {
                failPendingBuffers(AudioEngineError.notRunning)
                return
            }
            if g !== previousGraph || needsReschedule {
                reschedulePendingBuffers()
            }
            if !g.isNodePlaying { g.playNode() }
        } catch {
            log.notice("Audio resume failed: \(error.localizedDescription, privacy: .public)")
            failPendingBuffers(error)
        }
    }

    public func stop() {
        generation += 1
        paused = false
        needsReschedule = false
        completedSeconds = 0
        playedSecondsOffset = 0
        playbackFailure = nil
        builtGraph?.stopNode()
        pendingBuffers.removeAll()
        streamEnded = false
        resumeWaiters()
        scheduleIdleStop()
    }

    private func resumeWaiters() {
        let w = waiters
        waiters.removeAll()
        streamEnded = false
        completedSeconds = 0
        playedSecondsOffset = 0
        w.forEach { $0.resume() }
        scheduleIdleStop()
    }

    /// Perf note P2: keep the engine warm between reads, stop it after a quiet minute.
    private func scheduleIdleStop() {
        idleStop?.cancel()
        idleStop = Task { [weak self] in
            try? await Task.sleep(for: PCMStreamPlayer.idleStopDelay)
            guard let self, !Task.isCancelled, self.pendingBuffers.isEmpty else { return }
            self.builtGraph?.stopEngine()
        }
    }
}
