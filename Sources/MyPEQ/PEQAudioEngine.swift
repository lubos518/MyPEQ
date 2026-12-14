//  PEQAudioEngine.swift
//  Bit-transparent Float32 audio engine hosting the ETLinkReceiver loopback socket,
//  exact EqualizerAPO Q-to-bandwidth 20-band AVAudioUnitEQ, and A2DP/wired routing.

import AVFoundation
import Combine
import Darwin
import Foundation
import Network
import os

private final class PCMRenderContext: @unchecked Sendable {
    let maxFrames: Int
    let scratchInterleaved: UnsafeMutablePointer<Float>
    private let lock = OSAllocatedUnfairLock(initialState: RenderState())
    private weak var eqNodeRef: AVAudioUnitEQ?
    private var silentFramesRendered: Int = 0
    private var hibernationHandler: (@Sendable (Bool) -> Void)?

    private struct RenderState {
        var isMuted: Bool = false
        var isMasterEnabled: Bool = true
        var isEqHibernating: Bool = false
    }

    var isMuted: Bool {
        get { lock.withLock { $0.isMuted } }
        set { lock.withLock { $0.isMuted = newValue } }
    }

    var isMasterEnabled: Bool {
        get { lock.withLock { $0.isMasterEnabled } }
        set { lock.withLock { $0.isMasterEnabled = newValue } }
    }

    var isEqHibernating: Bool {
        lock.withLock { $0.isEqHibernating }
    }

    init(maxFrames: Int = 8192) {
        self.maxFrames = maxFrames
        self.scratchInterleaved = .allocate(capacity: maxFrames * 2)
        self.scratchInterleaved.initialize(repeating: 0.0, count: maxFrames * 2)
    }

    deinit {
        scratchInterleaved.deinitialize(count: maxFrames * 2)
        scratchInterleaved.deallocate()
    }

    func attach(eqNode: AVAudioUnitEQ, onHibernationChange: @escaping @Sendable (Bool) -> Void) {
        lock.withLock { state in
            eqNodeRef = eqNode
            hibernationHandler = onHibernationChange
            silentFramesRendered = 0
            state.isEqHibernating = false
        }
    }

    func resetRenderState() {
        lock.withLock { state in
            silentFramesRendered = 0
            state.isEqHibernating = false
        }
    }

    func snapshotFlags() -> (isMuted: Bool, isMasterEnabled: Bool) {
        lock.withLock { ($0.isMuted, $0.isMasterEnabled) }
    }

    func recordSilence(frames: Int) {
        var edge: (AVAudioUnitEQ?, (@Sendable (Bool) -> Void)?)?
        lock.withLock { state in
            silentFramesRendered += frames
            if silentFramesRendered >= 96_000, !state.isEqHibernating {
                state.isEqHibernating = true
                edge = (eqNodeRef, hibernationHandler)
            }
        }
        if let (eqNode, handler) = edge {
            eqNode?.bypass = true
            handler?(true)
        }
    }

    func recordActiveAudio() {
        var edge: (AVAudioUnitEQ?, Bool, (@Sendable (Bool) -> Void)?)?
        lock.withLock { state in
            silentFramesRendered = 0
            if state.isEqHibernating {
                state.isEqHibernating = false
                edge = (eqNodeRef, state.isMasterEnabled, hibernationHandler)
            }
        }
        if let (eqNode, masterEnabled, handler) = edge {
            eqNode?.bypass = !masterEnabled
            handler?(false)
        }
    }
}

private func makeLoopbackSourceNode(format: AVAudioFormat, context: PCMRenderContext) -> AVAudioSourceNode {
    return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let requestedFrames = Int(frameCount)
        let framesToRead = min(requestedFrames, context.maxFrames)
        let flags = context.snapshotFlags()

        let gotFrames = (framesToRead > 0)
            ? Int(MyPEQReceiverReadPCM(context.scratchInterleaved, UInt32(framesToRead)))
            : 0

        if flags.isMuted || gotFrames == 0 {
            for i in 0..<abl.count {
                let channels = max(Int(abl[i].mNumberChannels), 1)
                let byteSize = requestedFrames * channels * MemoryLayout<Float>.size
                if let ptr = abl[i].mData {
                    memset(ptr, 0, byteSize)
                }
                abl[i].mDataByteSize = UInt32(byteSize)
            }
            context.recordSilence(frames: requestedFrames)
            return noErr
        }

        context.recordActiveAudio()

        if abl.count >= 2,
           let leftRaw = abl[0].mData,
           let rightRaw = abl[1].mData {
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)
            let interleaved = context.scratchInterleaved

            for i in 0..<gotFrames {
                left[i] = interleaved[i &* 2]
                right[i] = interleaved[i &* 2 &+ 1]
            }
            if gotFrames < requestedFrames {
                let remBytes = (requestedFrames - gotFrames) * MemoryLayout<Float>.size
                memset(left.advanced(by: gotFrames), 0, remBytes)
                memset(right.advanced(by: gotFrames), 0, remBytes)
            }
            abl[0].mDataByteSize = UInt32(requestedFrames * MemoryLayout<Float>.size)
            abl[1].mDataByteSize = UInt32(requestedFrames * MemoryLayout<Float>.size)
        } else if abl.count == 1, let singleRaw = abl[0].mData {
            let dst = singleRaw.assumingMemoryBound(to: Float.self)
            let channels = max(Int(abl[0].mNumberChannels), 1)
            let interleaved = context.scratchInterleaved

            if channels == 2 {
                dst.update(from: interleaved, count: gotFrames * 2)
                if gotFrames < requestedFrames {
                    let remBytes = (requestedFrames - gotFrames) * 2 * MemoryLayout<Float>.size
                    memset(dst.advanced(by: gotFrames * 2), 0, remBytes)
                }
            } else {
                for i in 0..<gotFrames {
                    dst[i] = 0.5 * (interleaved[i &* 2] + interleaved[i &* 2 &+ 1])
                }
                if gotFrames < requestedFrames {
                    let remBytes = (requestedFrames - gotFrames) * MemoryLayout<Float>.size
                    memset(dst.advanced(by: gotFrames), 0, remBytes)
                }
            }
            abl[0].mDataByteSize = UInt32(requestedFrames * channels * MemoryLayout<Float>.size)
        }

        return noErr
    }
}

@MainActor
public final class PEQAudioEngine: ObservableObject {
    public static let shared = PEQAudioEngine()

    @Published public private(set) var isEngineRunning: Bool = false
    @Published public private(set) var isReceiverListening: Bool = false
    @Published public private(set) var isStreamingAudio: Bool = false
    @Published public private(set) var isIdleHibernating: Bool = false
    @Published public private(set) var isEcoStandby: Bool = false
    @Published public private(set) var sampleRate: Double = 48000.0
    @Published public private(set) var outputRouteName: String = "System Output"
    @Published public private(set) var isHeadphoneConnected: Bool = false
    @Published public private(set) var isLoopbackDetected: Bool = false
    @Published public private(set) var bufferedFrames: UInt32 = 0
    @Published public private(set) var receivedFrames: UInt64 = 0
    @Published public private(set) var lastErrorMessage: String?

    @Published public var isMasterEnabled: Bool = true {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isMasterEnabled, forKey: Self.masterEnabledDefaultsKey)
            applyCurrentParameters()
        }
    }

    @Published public var isEcoModeEnabled: Bool = true {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isEcoModeEnabled, forKey: Self.ecoModeDefaultsKey)
            if !isEcoModeEnabled {
                ecoStandbyWorkItem?.cancel()
                ecoStandbyWorkItem = nil
                if isEcoStandby && !isInterrupted {
                    isEcoStandby = false
                    start()
                }
            } else if isInBackground {
                scheduleEcoStandbyCheck()
            }
        }
    }

    public let advertisedServiceName: String

    private static let linkFixedSampleRate: Double = 48000.0
    private static let activeIOBufferDuration: TimeInterval = 0.005
    private static let idleIOBufferDuration: TimeInterval = 0.085
    private static let ecoStandbyGraceSeconds: TimeInterval = 30.0
    private static let masterEnabledDefaultsKey = "cz.lubos.mypeq.masterEnabled"
    private static let ecoModeDefaultsKey = "cz.lubos.mypeq.ecoModeEnabled"
    private let logger = Logger(subsystem: "cz.lubos.mypeq", category: "audio-engine")

    private var engine = AVAudioEngine()
    private var eqNode = AVAudioUnitEQ(numberOfBands: APOParser.maxHardwareBands)
    private var sourceNode: AVAudioSourceNode?
    private let renderContext = PCMRenderContext()
    private var activeProfile: EQProfile?

    private var isInitialized = false
    private var isSpeakerOverrideActive = false
    private var routeEscapeAttempts = 0
    private var lastRouteEscapeTime: TimeInterval = 0
    private var lastStartAttempt: TimeInterval = 0
    private var isInterrupted = false
    private var lastObservedReceivedFrames: UInt64 = 0
    private var isLowPowerBufferDuration = false
    private var isInBackground = false

    private var statusTimer: Timer?
    private var ecoStandbyWorkItem: DispatchWorkItem?
    private var notificationTokens: [NSObjectProtocol] = []
    private var hasTriggeredLocalNetworkPrompt = false
    private var localNetworkBrowser: NWBrowser?

    private init() {
        self.advertisedServiceName = String(cString: MyPEQReceiverGetServiceName())
        if UserDefaults.standard.object(forKey: Self.masterEnabledDefaultsKey) != nil {
            self.isMasterEnabled = UserDefaults.standard.bool(forKey: Self.masterEnabledDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.ecoModeDefaultsKey) != nil {
            self.isEcoModeEnabled = UserDefaults.standard.bool(forKey: Self.ecoModeDefaultsKey)
        }
        self.renderContext.isMasterEnabled = self.isMasterEnabled
        self.isInitialized = true
        // Keep 127.0.0.1:47102 (ET_LINK_PORT) open immediately so MediaDeviceExtension can connect at any time.
        self.isReceiverListening = MyPEQReceiverStart()
        installSessionObservers()
    }

    public func start() {
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil
        isEcoStandby = false

        if isEngineRunning && engine.isRunning {
            if !isInBackground && statusTimer == nil {
                startStatusTimer()
            }
            refreshStatusSnapshot()
            return
        }

        isInterrupted = false
        lastStartAttempt = ProcessInfo.processInfo.systemUptime
        lastErrorMessage = nil

        if !MyPEQReceiverIsRunning() {
            isReceiverListening = MyPEQReceiverStart()
        } else {
            isReceiverListening = true
        }
        if !isReceiverListening {
            lastErrorMessage = "Loopback socket bind failed on port \(ET_LINK_PORT)."
        }

        configureAudioSession()
        triggerLocalNetworkPermissionIfNeeded()

        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        sampleRate = sessionRate > 0 ? sessionRate : Self.linkFixedSampleRate
        MyPEQReceiverSetSampleRate(Self.linkFixedSampleRate)

        rebuildAndStartGraph()
        applyCurrentParameters()
        if !isInBackground {
            startStatusTimer()
        }
        refreshRouteState()
        refreshStatusSnapshot()
        logger.notice("PEQAudioEngine started: engine=\(self.isEngineRunning) listening=\(self.isReceiverListening) route=\(self.outputRouteName, privacy: .public) sr=\(Int(self.sampleRate))")
    }

    public func stop(keepListening: Bool = false) {
        statusTimer?.invalidate()
        statusTimer = nil
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil

        renderContext.isMuted = false
        renderContext.resetRenderState()
        if isSpeakerOverrideActive {
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        }
        isSpeakerOverrideActive = false
        routeEscapeAttempts = 0
        lastRouteEscapeTime = 0

        engine.stop()
        if let sourceNode {
            engine.detach(sourceNode)
            self.sourceNode = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])

        if !keepListening {
            MyPEQReceiverStop()
            isReceiverListening = false
        }
        isEngineRunning = false
        isStreamingAudio = false
        isIdleHibernating = false
        isLowPowerBufferDuration = false
        bufferedFrames = 0
    }

    public func setScenePhase(isBackground: Bool) {
        guard self.isInBackground != isBackground else { return }
        self.isInBackground = isBackground

        if isBackground {
            statusTimer?.invalidate()
            statusTimer = nil
            scheduleEcoStandbyCheck()
        } else {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if isEcoStandby || (!engine.isRunning && !isInterrupted) {
                isEcoStandby = false
                start()
            } else {
                startStatusTimer()
                refreshRouteState()
                refreshStatusSnapshot()
            }
        }
    }

    public func apply(profile: EQProfile?) {
        activeProfile = profile
        applyCurrentParameters()
    }

    public static func bandwidthInOctaves(fromQ qValue: Float) -> Float {
        APOParser.bandwidthInOctaves(fromQ: qValue)
    }

    // MARK: - Private Setup & Graph

    private func triggerLocalNetworkPermissionIfNeeded() {
        guard !hasTriggeredLocalNetworkPrompt else { return }
        hasTriggeredLocalNetworkPrompt = true

        let descriptor = NWBrowser.Descriptor.bonjour(type: "_mypeq-link._tcp", domain: nil)
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let browser = NWBrowser(for: descriptor, using: params)
        let log = self.logger
        browser.stateUpdateHandler = { state in
            switch state {
            case .ready:
                log.notice("LocalNetwork probe browser ready")
            case .waiting(let error):
                log.notice("LocalNetwork probe browser waiting: \(String(describing: error), privacy: .public)")
            case .failed(let error):
                log.error("LocalNetwork probe browser failed: \(String(describing: error), privacy: .public)")
            default:
                break
            }
        }
        localNetworkBrowser = browser
        browser.start(queue: DispatchQueue.global(qos: .utility))

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.localNetworkBrowser?.cancel()
            self?.localNetworkBrowser = nil
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // Matching EffectDeck's session configuration: .playAndRecord avoids
            // MediaExperience assigning LongFormAudio routing policy (which pulls the app
            // onto its own virtual route) while keeping A2DP Bluetooth headphones active
            // and allowing overrideOutputAudioPort(.speaker) as an escape hatch.
            let activeStreamNow = MyPEQReceiverIsStreaming()
            let initialDuration = activeStreamNow ? Self.activeIOBufferDuration : Self.idleIOBufferDuration
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP]
            )
            try? session.setPreferredSampleRate(Self.linkFixedSampleRate)
            try? session.setPreferredIOBufferDuration(initialDuration)
            isLowPowerBufferDuration = !activeStreamNow
            try session.setActive(true)
            pinInputToBuiltInMic(session)

            let nameStem = String(cString: MyPEQReceiverGetServiceName())
            let onVirtualNow = session.currentRoute.outputs.contains {
                $0.portName.localizedCaseInsensitiveContains(nameStem)
                    || $0.portName.localizedCaseInsensitiveContains("EffectDeck")
            }
            if !onVirtualNow {
                try? session.overrideOutputAudioPort(.none)
                isSpeakerOverrideActive = false
                routeEscapeAttempts = 0
                lastRouteEscapeTime = 0
            }
            if isReceiverListening {
                lastErrorMessage = nil
            }
        } catch {
            let ns = error as NSError
            logger.error("AVAudioSession configuration failed: \(ns.domain, privacy: .public) \(ns.code) \(ns.localizedDescription, privacy: .public)")
            lastErrorMessage = "AudioSession \(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
        }
    }

    /// Pinning input to the built-in mic prevents iOS from dropping Bluetooth A2DP stereo
    /// down into mono HFP call profile when .playAndRecord is active.
    private func pinInputToBuiltInMic(_ session: AVAudioSession, route: AVAudioSessionRouteDescription? = nil) {
        if let route, route.inputs.contains(where: { $0.portType == .builtInMic }) {
            return
        }
        guard let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            return
        }
        try? session.setPreferredInput(builtInMic)
    }

    private func rebuildAndStartGraph() {
        engine.stop()
        if let sourceNode {
            engine.detach(sourceNode)
            self.sourceNode = nil
        }
        if eqNode.engine != nil {
            engine.detach(eqNode)
        }
        engine.reset()

        // ETLinkReceiver delivers 48 kHz 32-bit Float32 stereo frames from MyPEQExtension.
        // Keeping the DSP graph fixed at 48 kHz lets mainMixerNode->outputNode handle any
        // hardware rate seamlessly without tearing down the engine on route transitions.
        guard let linkFormat = AVAudioFormat(standardFormatWithSampleRate: Self.linkFixedSampleRate, channels: 2) else {
            lastErrorMessage = "Failed to initialize 48 kHz Float32 stereo format."
            return
        }

        renderContext.attach(eqNode: eqNode) { hibernating in
            DispatchQueue.main.async {
                PEQAudioEngine.shared.handleRenderHibernationChange(hibernating)
            }
        }
        isIdleHibernating = false

        let source = makeLoopbackSourceNode(format: linkFormat, context: renderContext)
        sourceNode = source

        engine.attach(source)
        engine.attach(eqNode)

        engine.connect(source, to: eqNode, format: linkFormat)
        engine.connect(eqNode, to: engine.mainMixerNode, format: linkFormat)
        engine.mainMixerNode.outputVolume = 1.0
        engine.prepare()

        do {
            try engine.start()
            isEngineRunning = engine.isRunning
            if isEngineRunning && isReceiverListening {
                lastErrorMessage = nil
            }
        } catch {
            let ns = error as NSError
            logger.error("AVAudioEngine start failed: \(ns.domain, privacy: .public) \(ns.code) \(ns.localizedDescription, privacy: .public)")
            lastErrorMessage = "AudioEngine \(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
            isEngineRunning = false
        }
    }

    private func applyCurrentParameters() {
        renderContext.isMasterEnabled = isMasterEnabled
        let hardwareBands = eqNode.bands

        guard isMasterEnabled, let profile = activeProfile else {
            eqNode.globalGain = 0.0
            for bandParam in hardwareBands {
                bandParam.bypass = true
            }
            eqNode.bypass = true
            return
        }

        eqNode.globalGain = EQProfile.clampPreamp(profile.preampDB)

        let activeSlice = Array(profile.bands.prefix(hardwareBands.count))
        for (index, bandParam) in hardwareBands.enumerated() {
            guard index < activeSlice.count else {
                bandParam.gain = 0.0
                bandParam.bypass = true
                continue
            }

            let band = activeSlice[index]
            switch band.type {
            case .pk:
                bandParam.filterType = .parametric
            case .lsc, .ls:
                bandParam.filterType = .lowShelf
            case .hsc, .hs:
                bandParam.filterType = .highShelf
            }

            bandParam.frequency = EQBand.clampFrequency(band.frequency)
            bandParam.gain = min(max(band.gain, -30.0), 24.0)
            bandParam.bandwidth = APOParser.bandwidthInOctaves(fromQ: band.q)
            bandParam.bypass = !band.isEnabled
        }

        if !renderContext.isEqHibernating {
            eqNode.bypass = false
        }
    }

    private func updateIOBufferDuration(activeStream: Bool) {
        guard isEngineRunning else { return }
        let wantLowPower = !activeStream
        guard isLowPowerBufferDuration != wantLowPower else { return }
        isLowPowerBufferDuration = wantLowPower
        let target = activeStream ? Self.activeIOBufferDuration : Self.idleIOBufferDuration
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(target)
        logger.notice("PEQAudioEngine IO buffer=\(Int(target * 1000))ms active=\(activeStream)")
    }

    private func scheduleEcoStandbyCheck() {
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil

        guard isEcoModeEnabled,
              isInBackground,
              !isEcoStandby,
              !isHeadphoneConnected,
              !MyPEQReceiverHasPeer(),
              !MyPEQReceiverIsStreaming() else {
            return
        }

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.enterEcoStandby()
            }
        }
        ecoStandbyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ecoStandbyGraceSeconds, execute: work)
    }

    private func enterEcoStandby() {
        ecoStandbyWorkItem = nil
        guard isEcoModeEnabled,
              isInBackground,
              !isHeadphoneConnected,
              !MyPEQReceiverHasPeer(),
              !MyPEQReceiverIsStreaming() else {
            return
        }
        isEcoStandby = true
        stop(keepListening: true)
        logger.notice("PEQAudioEngine entered Eco Standby (no headphones & no active stream)")
    }

    private func handleRenderHibernationChange(_ hibernating: Bool) {
        if isIdleHibernating != hibernating {
            isIdleHibernating = hibernating
        }
        if hibernating {
            let frames = MyPEQReceiverGetBufferedFrames()
            let totalRecv = MyPEQReceiverGetReceivedFrames()
            let streaming = MyPEQReceiverIsStreaming() && !isLoopbackDetected
            if bufferedFrames != frames {
                bufferedFrames = frames
            }
            if receivedFrames != totalRecv {
                receivedFrames = totalRecv
            }
            if isStreamingAudio != streaming {
                isStreamingAudio = streaming
                logger.notice("PEQAudioEngine streaming=\(streaming) recvFrames=\(totalRecv) bufFrames=\(frames) (hibernated)")
            }
            updateIOBufferDuration(activeStream: streaming)
            if isInBackground {
                scheduleEcoStandbyCheck()
            }
        } else {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if !isLoopbackDetected && !isStreamingAudio {
                isStreamingAudio = true
                logger.notice("PEQAudioEngine streaming=true (render resumed)")
            }
            updateIOBufferDuration(activeStream: true)
        }
    }

    private func handleReceiverStateChange() {
        let hasPeer = MyPEQReceiverHasPeer()
        let streaming = MyPEQReceiverIsStreaming() && !isLoopbackDetected

        if hasPeer || streaming {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if isEcoStandby && !isInterrupted {
                isEcoStandby = false
                start()
                return
            }
        }

        if !engine.isRunning && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
                return
            }
        }

        if isStreamingAudio != streaming {
            isStreamingAudio = streaming
            logger.notice("PEQAudioEngine streaming=\(streaming) hasPeer=\(hasPeer) route=\(self.outputRouteName, privacy: .public)")
        }

        updateIOBufferDuration(activeStream: streaming)

        if isInBackground && !hasPeer && !streaming && !isHeadphoneConnected {
            scheduleEcoStandbyCheck()
        }
    }

    // MARK: - Session & Route Observation

    private func installSessionObservers() {
        let center = NotificationCenter.default

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleRouteChange()
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleInterruption(typeValue: typeValue)
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleEngineConfigurationChange()
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: Notification.Name("ETLinkReceiverStateDidChangeNotification"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleReceiverStateChange()
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isInterrupted = false
                    self?.isEcoStandby = false
                    self?.stop(keepListening: true)
                    self?.engine = AVAudioEngine()
                    self?.eqNode = AVAudioUnitEQ(numberOfBands: APOParser.maxHardwareBands)
                    self?.start()
                }
            }
        )
    }

    private func handleRouteChange() {
        refreshRouteState()

        if isHeadphoneConnected {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if (isEcoStandby || !engine.isRunning) && !isInterrupted {
                let now = ProcessInfo.processInfo.systemUptime
                if isEcoStandby || now - lastStartAttempt >= 1.0 {
                    isEcoStandby = false
                    stop(keepListening: true)
                    start()
                }
                return
            }
        } else if isInBackground && isEcoModeEnabled {
            scheduleEcoStandbyCheck()
        }

        if !engine.isRunning && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
            }
        }
    }

    private func handleEngineConfigurationChange() {
        refreshRouteState()

        guard !engine.isRunning, !isInterrupted, !isEcoStandby else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStartAttempt >= 1.0 {
            stop(keepListening: true)
            start()
        }
    }

    private func handleInterruption(typeValue: UInt?) {
        guard let raw = typeValue,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else {
            return
        }

        switch type {
        case .began:
            stop(keepListening: true)
            isInterrupted = true
        case .ended:
            isInterrupted = false
            if !isEcoStandby {
                start()
                if isInBackground {
                    scheduleEcoStandbyCheck()
                }
            }
        @unknown default:
            break
        }
    }

    private func refreshRouteState() {
        let session = AVAudioSession.sharedInstance()
        let cur = session.currentRoute
        pinInputToBuiltInMic(session, route: cur)

        let hardwareRate = session.sampleRate
        if hardwareRate > 0, abs(sampleRate - hardwareRate) > 1.0 {
            sampleRate = hardwareRate
        }

        let outputs = cur.outputs
        guard let primary = outputs.first else {
            outputRouteName = "No Output"
            isHeadphoneConnected = false
            isLoopbackDetected = false
            renderContext.isMuted = false
            return
        }

        let nameStem = String(cString: MyPEQReceiverGetServiceName())
        let loopback = outputs.contains {
            $0.portName.localizedCaseInsensitiveContains(nameStem)
                || $0.portName.localizedCaseInsensitiveContains("EffectDeck")
        }
        let onSpeaker = outputs.contains {
            $0.portType == .builtInSpeaker
        }

        renderContext.isMuted = loopback

        let now = ProcessInfo.processInfo.systemUptime
        if loopback {
            if (!isSpeakerOverrideActive || (now - lastRouteEscapeTime >= 3.0)) && routeEscapeAttempts < 3 {
                isSpeakerOverrideActive = true
                lastRouteEscapeTime = now
                routeEscapeAttempts += 1
                try? session.overrideOutputAudioPort(.speaker)
            }
        } else if isSpeakerOverrideActive && !onSpeaker {
            isSpeakerOverrideActive = false
            lastRouteEscapeTime = now
            routeEscapeAttempts = 0
            try? session.overrideOutputAudioPort(.none)
        }

        let headphonePorts: Set<AVAudioSession.Port> = [
            .headphones,
            .bluetoothA2DP,
            .bluetoothLE,
            .usbAudio
        ]

        let headphones = outputs.contains { headphonePorts.contains($0.portType) }
        let routeChanged = (outputRouteName != primary.portName) || (isLoopbackDetected != loopback)
        outputRouteName = primary.portName
        isHeadphoneConnected = headphones
        isLoopbackDetected = loopback
        if routeChanged {
            logger.notice("PEQAudioEngine route=\(primary.portName, privacy: .public) headphones=\(headphones) loopback=\(loopback)")
        }

        if !loopback {
            ProfileStore.shared.handleOutputRouteChanged(
                routeName: primary.portName,
                isHeadphoneRoute: headphones
            )
        }
    }

    private func startStatusTimer() {
        statusTimer?.invalidate()
        guard !isInBackground else {
            statusTimer = nil
            return
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatusSnapshot()
            }
        }
    }

    private func refreshStatusSnapshot() {
        if !MyPEQReceiverIsRunning() {
            _ = MyPEQReceiverStart()
        }

        let listening = MyPEQReceiverIsRunning()
        if isReceiverListening != listening {
            isReceiverListening = listening
        }

        if !engine.isRunning && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
                return
            }
        }

        let running = engine.isRunning
        if isEngineRunning != running {
            isEngineRunning = running
        }

        if isLoopbackDetected {
            refreshRouteState()
        }

        let frames = MyPEQReceiverGetBufferedFrames()
        if bufferedFrames != frames {
            bufferedFrames = frames
        }

        let totalRecv = MyPEQReceiverGetReceivedFrames()
        let advancing = totalRecv > lastObservedReceivedFrames
        lastObservedReceivedFrames = totalRecv
        if receivedFrames != totalRecv {
            receivedFrames = totalRecv
        }

        let hibernating = renderContext.isEqHibernating
        if isIdleHibernating != hibernating {
            isIdleHibernating = hibernating
        }

        let streaming = (MyPEQReceiverIsStreaming() || frames > 0 || advancing) && !isLoopbackDetected
        if isStreamingAudio != streaming {
            isStreamingAudio = streaming
            logger.notice("PEQAudioEngine streaming=\(streaming) recvFrames=\(totalRecv) bufFrames=\(frames) route=\(self.outputRouteName, privacy: .public)")
        }

        updateIOBufferDuration(activeStream: streaming)
    }
}
