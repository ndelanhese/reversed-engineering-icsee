import AppKit
import Foundation
import Observation

enum CameraRenderProfile: Int, Comparable {
    case preview, grid, window
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    var width: Int { switch self { case .preview: 480; case .grid: 800; case .window: 1280 } }
    var fps: Int { self == .window ? 15 : 5 }
}

@MainActor @Observable
final class CameraSession {
    enum State: Equatable {
        case stopped, suspended, connecting, live, failed(String)
        var label: String {
            switch self {
            case .stopped: String(localized: "Disconnected")
            case .suspended: String(localized: "Paused while hidden")
            case .connecting: String(localized: "Connecting…")
            case .live: String(localized: "Live")
            case .failed: String(localized: "Connection failed")
            }
        }
    }
    var state = State.stopped
    var image: NSImage?
    @ObservationIgnored var frames = 0
    private var process: Process?
    private var reader: Task<Void, Never>?
    private var diagnosticReader: Task<DecoderFailure?, Never>?
    private var deadline: Task<Void, Never>?
    private var lastFrameAt: ContinuousClock.Instant?
    private var generation = UUID()
    private(set) var usingRemote = false
    private var localFailed = false
    private var preferredSubstream = false
    private var remoteClient: (any RemoteStreaming)?
    private var remoteDecoder: (any RemoteDecoding)?
    private var remoteOutput: RemoteVideoOutput?
    private var remoteSubstream = false
    private var previewSubstreamUnavailable = false
    private var remoteRetry: Task<Void, Never>?
    private var remoteRetryDelay = 15
    private var renderGeneration = UUID()
    private var fastPreviewEnabled = false
    private var sleeping = false
    #if REMOTE_TESTING
    var localNetworkForTesting: Bool?
    var localExecutableForTesting: String?
    var localStartupTimeoutForTesting: Duration?
    var remoteStartupTimeoutForTesting: Duration?
    var remoteClientFactoryForTesting: ((RemoteLiveConfiguration) -> any RemoteStreaming)?
    var remoteDecoderFactoryForTesting: ((Bool, @escaping @Sendable (Data) -> Void) -> any RemoteDecoding)?
    #endif
    private var remoteReader: Task<Void, Never>?
    private var remoteFrames: Task<Void, Never>?
    @ObservationIgnored private var controlCredentials: Credentials?
    @ObservationIgnored private var viewers: [UUID: CameraRenderProfile] = [:]
    @ObservationIgnored private var request: (camera: Camera, credentials: Credentials, sofia: Bool, hardware: Bool)?
    @ObservationIgnored private var renderProfile: CameraRenderProfile?
    func credentialsForControls() -> Credentials? { controlCredentials }

    func start(camera: Camera, credentials: Credentials) {
        stop()
        localFailed = false
        previewSubstreamUnavailable = false
        preferredSubstream = camera.substream
        request = (camera, credentials, false, true)
        controlCredentials = credentials
        reconcileViewers()
    }

    func updateViewer(_ id: UUID, profile: CameraRenderProfile?) {
        guard viewers[id] != profile else { return }
        viewers[id] = profile
        reconcileViewers()
    }

    func setFastPreviewEnabled(_ enabled: Bool) {
        guard fastPreviewEnabled != enabled else { return }
        fastPreviewEnabled = enabled
        reconcileViewers()
    }

    func setSleeping(_ sleeping: Bool) {
        guard self.sleeping != sleeping else { return }
        self.sleeping = sleeping
        if sleeping {
            guard request != nil else { return }
            stopDecoder()
            state = .suspended
        } else {
            reconcileViewers()
        }
    }

    func networkChanged() {
        guard request != nil else { return }
        localFailed = false
        previewSubstreamUnavailable = false
        remoteRetryDelay = 15
        request?.camera.substream = preferredSubstream
        stopDecoder()
        reconcileViewers()
    }

    private func reconcileViewers() {
        guard let request, !sleeping else { return }
        let wanted = viewers.values.max()
        let substream = useRemoteSubstream(for: request.camera, profile: wanted)
        if let remoteOutput, remoteSubstream == substream,
           fastPreviewEnabled || (wanted != nil && wanted == renderProfile) {
            guard wanted != renderProfile else { return }
            stopRemoteRendering()
            if let wanted {
                startRemoteRendering(output: remoteOutput, hardware: request.hardware, profile: wanted)
            } else {
                state = .suspended
            }
            return
        }
        let warm = wanted == nil && fastPreviewEnabled && usesRemote(for: request.camera)
        guard wanted != renderProfile || warm || remoteOutput != nil || (wanted == nil && state != .suspended) else { return }
        stopDecoder()
        if warm {
            usingRemote = true
            launchRemote(camera: request.camera, credentials: request.credentials, hardware: request.hardware, profile: nil)
            return
        }
        guard let wanted else { state = .suspended; return }
        renderProfile = wanted
        launch(camera: request.camera, credentials: request.credentials, useSofiaQuery: request.sofia,
               hardware: request.hardware, profile: wanted)
    }

    private func useRemoteSubstream(for camera: Camera, profile: CameraRenderProfile?) -> Bool {
        camera.substream || (fastPreviewEnabled && !previewSubstreamUnavailable && (profile == nil || profile == .preview))
    }

    private func usesRemote(for camera: Camera) -> Bool {
        guard camera.remoteEnabled else { return false }
        #if REMOTE_TESTING
        let local = localNetworkForTesting ?? LocalNetwork.contains(host: camera.host)
        #else
        let local = LocalNetwork.contains(host: camera.host)
        #endif
        return localFailed || !local
    }

    private func launch(camera: Camera, credentials: Credentials, useSofiaQuery: Bool,
                        hardware: Bool, profile: CameraRenderProfile) {
        usingRemote = usesRemote(for: camera)
        if usingRemote {
            launchRemote(camera: camera, credentials: credentials, hardware: hardware, profile: profile)
            return
        }
        do {
            let playlist = try camera.endpoint.playlist(username: credentials.username, password: credentials.password, useSofiaQuery: useSofiaQuery)
            #if REMOTE_TESTING
            let bundled = localExecutableForTesting ?? Bundle.main.url(forAuxiliaryExecutable: "ffmpeg")?.path
            #else
            let bundled = Bundle.main.url(forAuxiliaryExecutable: "ffmpeg")?.path
            #endif
            guard let executable = ([bundled].compactMap { $0 } + ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                stop()
                state = .failed(String(localized: "FFmpeg was not found on this Mac."))
                return
            }
            let child = Process()
            let input = Pipe(), output = Pipe(), errors = Pipe()
            child.executableURL = URL(fileURLWithPath: executable)
            child.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin",
                "-protocol_whitelist", "file,pipe,fd,rtp,rtsp,tcp,udp,crypto,http,https,tls",
                "-threads", "1"] + (hardware ? ["-hwaccel", "videotoolbox"] : []) + [
                "-f", "concat", "-safe", "0", "-i", "pipe:0", "-map", "0:v:0", "-an",
                "-filter_threads", "1", "-vf", (profile != .window ? "fps=\(profile.fps)," : "") + "scale=\(profile.width):-2",
                "-fpsmax", "\(profile.fps)",
                "-threads", "1", "-q:v", "5", "-c:v", "mjpeg", "-f", "image2pipe", "pipe:1"]
            child.standardInput = input
            child.standardOutput = output
            child.standardError = errors
            try child.run()
            process = child
            controlCredentials = credentials
            state = .connecting
            let token = generation
            try input.fileHandleForWriting.write(contentsOf: playlist)
            try input.fileHandleForWriting.close()
            let errorHandle = errors.fileHandleForReading
            let diagnostics = Task.detached(priority: .utility) {
                var result = DecoderDiagnostics()
                while let chunk = try? errorHandle.read(upToCount: 4096), !chunk.isEmpty {
                    result.consume(chunk)
                }
                try? errorHandle.close()
                return result.failure
            }
            diagnosticReader = diagnostics
            let handle = output.fileHandleForReading
            reader = Task.detached(priority: .userInitiated) { [weak self] in
                var parser = JPEGFramer()
                do {
                    while !Task.isCancelled, let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
                        for frame in try parser.append(chunk) {
                            await self?.receive(frame, token: token)
                        }
                    }
                } catch {}
                // Close stdout before waiting for stderr: a canceled reader can block FFmpeg's final JPEG flush.
                try? handle.close()
                await self?.ended(token: token, failure: diagnostics.value)
            }
            #if REMOTE_TESTING
            monitor(token: token, startupTimeout: localStartupTimeoutForTesting ?? (camera.remoteEnabled ? .seconds(8) : .seconds(20)))
            #else
            monitor(token: token, startupTimeout: camera.remoteEnabled ? .seconds(8) : .seconds(20))
            #endif
        } catch {
            stop()
            state = .failed(error.localizedDescription)
        }
    }

    private func launchRemote(camera: Camera, credentials: Credentials, hardware: Bool, profile: CameraRenderProfile?) {
        do {
            remoteSubstream = useRemoteSubstream(for: camera, profile: profile)
            let configuration = try RemoteLiveConfiguration(serial: camera.remoteSerial, channel: camera.channel, substream: remoteSubstream,
                                                            username: credentials.username, password: credentials.password)
            let token = generation
            let client: any RemoteStreaming
            #if REMOTE_TESTING
            client = remoteClientFactoryForTesting?(configuration) ?? RemoteLiveClient(configuration: configuration)
            #else
            client = RemoteLiveClient(configuration: configuration)
            #endif
            let output = RemoteVideoOutput()
            remoteClient = client
            remoteOutput = output
            if let profile {
                startRemoteRendering(output: output, hardware: hardware, profile: profile)
            } else {
                state = .suspended
            }
            remoteReader = Task.detached(priority: .userInitiated) { [weak self] in
                var message: String?
                var decoderFailed = false
                var streamUnavailable = false
                var authenticationFailed = false
                do { try client.run { codec, data, keyFrame in try output.write(codec: codec, data: data, keyFrame: keyFrame) } }
                catch RemoteProtocolError.authentication { authenticationFailed = true; message = String(localized: "The camera rejected its local username or password.") }
                catch RemoteDecoderError.failed { decoderFailed = true }
                catch RemoteProtocolError.streamUnavailable { streamUnavailable = true }
                catch is CancellationError { }
                catch { message = String(localized: "Remote connection ended. Check the camera and credentials, then reconnect.") }
                await self?.remoteEnded(token: token, message: message, decoderFailed: decoderFailed, streamUnavailable: streamUnavailable, authenticationFailed: authenticationFailed)
            }
        } catch {
            stop()
            state = .failed(String(localized: "Invalid remote camera settings."))
        }
    }

    private func startRemoteRendering(output: RemoteVideoOutput, hardware: Bool, profile: CameraRenderProfile) {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let callback: @Sendable (Data) -> Void = { continuation.yield($0) }
        let decoder: any RemoteDecoding
        #if REMOTE_TESTING
        decoder = remoteDecoderFactoryForTesting?(hardware, callback)
            ?? RemoteDecoder(width: profile.width, fps: profile.fps, hardware: hardware, quickStart: profile == .preview, onFrame: callback)
        #else
        decoder = RemoteDecoder(width: profile.width, fps: profile.fps, hardware: hardware, quickStart: profile == .preview, onFrame: callback)
        #endif
        remoteDecoder = decoder
        renderProfile = profile
        output.attach(decoder)
        state = .connecting
        let token = generation, render = renderGeneration
        remoteFrames = Task { [weak self] in
            defer { continuation.finish() }
            for await frame in stream {
                guard !Task.isCancelled, let self, self.renderGeneration == render else { return }
                self.receive(frame, token: token)
            }
        }
        #if REMOTE_TESTING
        monitor(token: token, startupTimeout: remoteStartupTimeoutForTesting ?? .seconds(45))
        #else
        monitor(token: token, startupTimeout: .seconds(45))
        #endif
    }

    private func remoteEnded(token: UUID, message: String?, decoderFailed: Bool, streamUnavailable: Bool, authenticationFailed: Bool) {
        guard generation == token else { return }
        if streamUnavailable, frames == 0, request?.camera.substream == false {
            if !remoteSubstream, !previewSubstreamUnavailable {
                request?.camera.substream = true
                stopDecoder()
                reconcileViewers()
                return
            }
            if remoteSubstream, !previewSubstreamUnavailable {
                previewSubstreamUnavailable = true
                stopDecoder()
                reconcileViewers()
                return
            }
        }
        if decoderFailed, frames == 0, request?.hardware == true {
            request?.hardware = false
            stopDecoder()
            reconcileViewers()
            return
        }
        let wasHidden = renderProfile == nil
        if authenticationFailed { stop() } else { stopDecoder() }
        if wasHidden, fastPreviewEnabled, !authenticationFailed {
            state = .suspended
            scheduleRemoteRetry()
            return
        }
        state = .failed(message ?? String(localized: "Remote connection ended. Check the camera and credentials, then reconnect."))
    }

    private func scheduleRemoteRetry() {
        let delay = remoteRetryDelay
        remoteRetryDelay = min(delay * 2, 120)
        remoteRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.remoteRetry = nil
            self.reconcileViewers()
        }
    }

    private func monitor(token: UUID, startupTimeout: Duration = .seconds(20)) {
        deadline = Task { [weak self] in
            let started = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.generation == token else { return }
                let now = ContinuousClock.now
                let timedOut = self.lastFrameAt.map { $0.duration(to: now) > .seconds(12) } ?? (started.duration(to: now) > startupTimeout)
                if timedOut {
                    if self.tryRemoteAfterLocalFailure() { return }
                    if self.usingRemote, self.frames == 0,
                       self.request?.hardware == true, self.remoteDecoder?.hasStarted == true {
                        self.request?.hardware = false
                        self.stopDecoder()
                        self.reconcileViewers()
                        return
                    }
                    self.stopDecoder()
                    self.state = .failed(String(localized: "The camera stopped sending video. Check the network and credentials, then reconnect."))
                    return
                }
            }
        }
    }

    private func receive(_ data: Data, token: UUID) {
        guard generation == token, let next = NSImage(data: data) else { return }
        image = next
        frames += 1
        if state != .live {
            remoteRetryDelay = 15
            state = .live
        }
        lastFrameAt = .now
    }
    private func ended(token: UUID, failure: DecoderFailure?) {
        guard generation == token else { return }
        if failure == .unreachable, tryRemoteAfterLocalFailure() { return }
        if failure == .authentication, frames == 0, request?.sofia == false {
            request?.sofia = true
            stopDecoder()
            reconcileViewers()
            return
        }
        if failure == .hardwareUnavailable, frames == 0, request?.hardware == true {
            request?.hardware = false
            stopDecoder()
            reconcileViewers()
            return
        }
        if failure == .unreachable { stopDecoder() } else { stop() }
        state = .failed(failure?.message ?? String(localized: "The camera ended the stream. Reconnect or select Substream in camera settings."))
    }
    private func tryRemoteAfterLocalFailure() -> Bool {
        guard !usingRemote, !localFailed, request?.camera.remoteEnabled == true,
              request?.camera.remoteSerial.isEmpty == false else { return false }
        localFailed = true
        stopDecoder()
        reconcileViewers()
        return true
    }
    func stop() {
        request = nil
        controlCredentials = nil
        remoteRetryDelay = 15
        stopDecoder()
        state = .stopped
    }
    private func stopDecoder() {
        generation = UUID()
        remoteClient?.cancel(); remoteClient = nil
        remoteReader?.cancel(); remoteReader = nil
        remoteRetry?.cancel(); remoteRetry = nil
        stopRemoteRendering()
        remoteOutput = nil
        reader?.cancel()
        reader = nil
        diagnosticReader?.cancel()
        diagnosticReader = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func stopRemoteRendering() {
        renderGeneration = UUID()
        remoteOutput?.attach(nil)
        remoteDecoder = nil
        remoteFrames?.cancel(); remoteFrames = nil
        deadline?.cancel()
        deadline = nil
        image = nil
        frames = 0
        lastFrameAt = nil
        renderProfile = nil
    }
}
