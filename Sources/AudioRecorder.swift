import AVFoundation
import CoreMedia
import Darwin
import Foundation
import os.log

private let recordingLog = OSLog(subsystem: "com.zachlatta.freeflow", category: "Recording")

struct AudioDevice: Identifiable {
    let id: String
    let uid: String
    let name: String

    fileprivate static func captureDevices() -> [AVCaptureDevice] {
        let deviceTypes: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            deviceTypes = [.microphone, .external]
        } else {
            deviceTypes = [.builtInMicrophone, .externalUnknown]
        }

        return AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    static func availableInputDevices() -> [AudioDevice] {
        var seenUIDs = Set<String>()
        return captureDevices()
            .compactMap { device in
                let uid = device.uniqueID.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = device.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !uid.isEmpty, !name.isEmpty, seenUIDs.insert(uid).inserted else {
                    return nil
                }
                return AudioDevice(id: uid, uid: uid, name: name)
            }
            .sorted { lhs, rhs in
                lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }
}

enum AudioRecorderError: LocalizedError {
    case invalidInputFormat(String)
    case missingInputDevice
    case noAudioBuffersReceived
    case failedToCreateCaptureInput(String)
    case failedToStartCaptureSession(String)
    case failedToBeginFileRecording(String)
    case recordingStartInvalidated

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat(let details):
            return "Invalid input format: \(details)"
        case .missingInputDevice:
            return "No audio input device available."
        case .noAudioBuffersReceived:
            return "No audio buffers were received from the selected microphone."
        case .failedToCreateCaptureInput(let details):
            return "Could not open the selected microphone: \(details)"
        case .failedToStartCaptureSession(let details):
            return "Could not start the capture session: \(details)"
        case .failedToBeginFileRecording(let details):
            return "Could not begin recording audio: \(details)"
        case .recordingStartInvalidated:
            return "Recording was cancelled before the microphone finished starting."
        }
    }
}

final class AudioRecorder: NSObject, ObservableObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private static let temporaryRecordingWorkspace: (directory: URL, lockFileDescriptor: Int32)? = {
        func acquireExclusiveLock(for directory: URL) -> Int32? {
            let lockURL = directory.appendingPathComponent(".owner.lock")
            let descriptor = open(
                lockURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            return descriptor
        }

        let bundleComponent = Bundle.main.bundleIdentifier ?? "com.zachlatta.freeflow"
        let rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.zachlatta.freeflow", isDirectory: true)
            .appendingPathComponent(bundleComponent, isDirectory: true)
            .appendingPathComponent("recordings", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
        let processDirectories = (try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        let staleDirectories = TemporaryAudioFileRemoval.staleProcessDirectories(
            in: rootDirectory,
            candidates: processDirectories,
            canAcquireExclusiveOwnership: { directory in
                guard let descriptor = acquireExclusiveLock(for: directory) else {
                    return false
                }
                flock(descriptor, LOCK_UN)
                close(descriptor)
                return true
            }
        )
        for staleDirectory in staleDirectories {
            let candidates = (try? FileManager.default.contentsOfDirectory(
                at: staleDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            for staleURL in TemporaryAudioFileRemoval.ownedRecordingURLs(
                in: staleDirectory,
                candidates: candidates
            ) {
                do {
                    try TemporaryAudioFileRemoval.removeAndVerify(
                        staleURL,
                        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
                        removeItem: { try FileManager.default.removeItem(at: $0) }
                    )
                } catch {
                    os_log(.error, log: recordingLog, "failed to reconcile stale recording: %{public}@", error.localizedDescription)
                }
            }
            try? FileManager.default.removeItem(
                at: staleDirectory.appendingPathComponent(".owner.lock")
            )
            try? FileManager.default.removeItem(at: staleDirectory)
        }
        let currentProcessID = getpid()
        for _ in 0..<3 {
            let processDirectory = rootDirectory.appendingPathComponent(
                "process-\(currentProcessID)-\(UUID().uuidString)",
                isDirectory: true
            )
            do {
                try FileManager.default.createDirectory(
                    at: processDirectory,
                    withIntermediateDirectories: true
                )
            } catch {
                continue
            }
            if let lockFileDescriptor = acquireExclusiveLock(for: processDirectory) {
                return (processDirectory, lockFileDescriptor)
            }
            try? FileManager.default.removeItem(at: processDirectory)
        }
        return nil
    }()

    private static var temporaryRecordingDirectory: URL? {
        temporaryRecordingWorkspace?.directory
    }

    private struct CaptureSource {
        let sessionID: RecordingSessionID
        let outputID: ObjectIdentifier
    }

    private struct Callbacks {
        var recordingReady: ((RecordingSessionID) -> Void)?
        var recordingFailure: ((RecordingSessionID, Error) -> Void)?
        var pcm16Samples: ((RecordingSessionID, Data) -> Void)?
    }

    private static let sessionQueueKey = DispatchSpecificKey<UInt8>()
    private static let sampleQueueKey = DispatchSpecificKey<UInt8>()
    private var captureSession: AVCaptureSession?
    private var currentInput: AVCaptureDeviceInput?
    private var audioDataOutput: AVCaptureAudioDataOutput?
    private var sessionObservers: [NSObjectProtocol] = []
    private var audioFileLease = TemporaryAudioFileLease()
    private var recordingStartTime: CFAbsoluteTime = 0
    private let _bufferCount = OSAllocatedUnfairLock(initialState: 0)
    private let fileWriteErrorLock = OSAllocatedUnfairLock(initialState: ())
    private var watchdogTimer: DispatchSourceTimer?
    private let sessionQueue = DispatchQueue(label: "com.zachlatta.freeflow.capture.session")
    private let sampleBufferQueue = DispatchQueue(label: "com.zachlatta.freeflow.capture.samples")
    private var activeAudioFile: AVAudioFile?
    private var activeAudioFormat: AVAudioFormat?
    private var recordedFrameCount: AVAudioFramePosition = 0
    private var loggedCaptureFormat = false
    private var fileWriteError: Error?
    private var isSessionInterrupted = false
    private var interruptionStartedAt: CFAbsoluteTime?
    private let lifecycleLock = OSAllocatedUnfairLock(initialState: RecordingLifecycle())
    private let captureSourceLock = OSAllocatedUnfairLock<CaptureSource?>(initialState: nil)
    private let callbacksLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let readySessionLock = OSAllocatedUnfairLock<RecordingSessionID?>(initialState: nil)

    @Published var isRecording = false
    @Published var audioLevel: Float = 0.0
    private let liveLevelNormalizerLock = OSAllocatedUnfairLock(initialState: LiveAudioLevelNormalizer())

    var onRecordingReady: ((RecordingSessionID) -> Void)? {
        get { callbacksLock.withLock { $0.recordingReady } }
        set { callbacksLock.withLock { $0.recordingReady = newValue } }
    }
    var onRecordingFailure: ((RecordingSessionID, Error) -> Void)? {
        get { callbacksLock.withLock { $0.recordingFailure } }
        set { callbacksLock.withLock { $0.recordingFailure = newValue } }
    }
    /// Fires on the sample-buffer queue with a 24 kHz mono PCM16 chunk for
    /// each incoming audio buffer (matching OpenAI Realtime's default PCM
    /// input rate). Set before ``startRecording`` to stream audio out-of-band
    /// to a realtime transcription socket. The recorder writes a normalized
    /// 16 kHz mono PCM16 WAV file independently for upload-based transcription.
    var onPCM16Samples: ((RecordingSessionID, Data) -> Void)? {
        get { callbacksLock.withLock { $0.pcm16Samples } }
        set { callbacksLock.withLock { $0.pcm16Samples = newValue } }
    }
    private let recordingConverterLock = OSAllocatedUnfairLock<AVAudioConverter?>(initialState: nil)
    private let pcm16ConverterLock = OSAllocatedUnfairLock<AVAudioConverter?>(initialState: nil)
    private let recordingTargetFormat: AVAudioFormat = {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        )!
    }()
    private let pcm16TargetFormat: AVAudioFormat = {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 24_000,
            channels: 1,
            interleaved: true
        )!
    }()
    private static let watchdogTimeout: TimeInterval = 2.0
    private static let maximumInterruptionDuration: TimeInterval = 10.0
    private static let sampleRateLogLimit = 40

    override init() {
        super.init()
        sessionQueue.setSpecific(key: Self.sessionQueueKey, value: 1)
        sampleBufferQueue.setSpecific(key: Self.sampleQueueKey, value: 1)
    }

    deinit {
        if DispatchQueue.getSpecific(key: Self.sampleQueueKey) != nil {
            let sessionID = lifecycleLock.withLock { lifecycle -> RecordingSessionID? in
                guard let sessionID = lifecycle.activeSessionID else { return nil }
                _ = lifecycle.requestCancel(sessionID)
                return sessionID
            }
            cancelWatchdog()
            removeSessionObservers()
            captureSourceLock.withLock { $0 = nil }
            let session = captureSession
            let output = audioDataOutput
            output?.setSampleBufferDelegate(nil, queue: nil)
            captureSession = nil
            currentInput = nil
            audioDataOutput = nil
            let queue = sessionQueue
            queue.async {
                output?.setSampleBufferDelegate(nil, queue: nil)
                if let session, session.isRunning {
                    session.stopRunning()
                }
            }
            if let sessionID {
                _ = finishAudioFileOnSampleQueue(sessionID: sessionID)
            }
            try? audioFileLease.cleanup(removeItem: removeTemporaryFileAndVerify)
            return
        }

        let cleanup = {
            if let sessionID = self.lifecycleLock.withLock({ $0.activeSessionID }) {
                _ = self.lifecycleLock.withLock { $0.requestCancel(sessionID) }
                _ = self.finalizeSessionLocked(sessionID)
            } else {
                self.cancelWatchdog()
                self.teardownSessionLocked()
            }
            try? self.audioFileLease.cleanup(removeItem: self.removeTemporaryFileAndVerify)
        }

        if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
            cleanup()
        } else {
            sessionQueue.sync(execute: cleanup)
        }
    }

    private static func captureDevice(forUID uid: String) -> AVCaptureDevice? {
        AudioDevice.captureDevices().first(where: { $0.uniqueID == uid })
    }

    private static func defaultCaptureDevice() -> AVCaptureDevice? {
        AVCaptureDevice.default(for: .audio) ?? AudioDevice.captureDevices().first
    }

    private func preferredCaptureDevice(
        for requestedDeviceUID: String?,
        reason: String
    ) throws -> AVCaptureDevice {
        guard let requestedDeviceUID, !requestedDeviceUID.isEmpty, requestedDeviceUID != "default" else {
            guard let device = Self.defaultCaptureDevice() else {
                throw AudioRecorderError.missingInputDevice
            }
            os_log(.info, log: recordingLog, "%{public}@ — using system default device: %{public}@", reason, device.localizedName)
            return device
        }

        if let device = Self.captureDevice(forUID: requestedDeviceUID) {
            os_log(.info, log: recordingLog, "%{public}@ — keeping selected device: %{public}@ [uid=%{public}@]", reason, device.localizedName, device.uniqueID)
            return device
        }

        guard let fallbackDevice = Self.defaultCaptureDevice() else {
            throw AudioRecorderError.missingInputDevice
        }

        os_log(
            .info,
            log: recordingLog,
            "%{public}@ — selected device unavailable [uid=%{public}@], falling back to system default: %{public}@ [uid=%{public}@]",
            reason,
            requestedDeviceUID,
            fallbackDevice.localizedName,
            fallbackDevice.uniqueID
        )
        return fallbackDevice
    }

    private func installSessionObservers(
        for session: AVCaptureSession,
        sessionID: RecordingSessionID
    ) {
        removeSessionObservers()

        let runtimeObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let wrapped = error.map { AudioRecorderError.failedToStartCaptureSession($0.localizedDescription) }
                ?? AudioRecorderError.failedToStartCaptureSession("Unknown runtime error")
            self?.reportRecordingFailure(wrapped, sessionID: sessionID)
        }
        sessionObservers.append(runtimeObserver)

        let interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            self?.handleSessionInterrupted(notification, sessionID: sessionID)
        }
        sessionObservers.append(interruptionObserver)

        let interruptionEndedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            self?.handleSessionInterruptionEnded(notification, sessionID: sessionID)
        }
        sessionObservers.append(interruptionEndedObserver)
    }

    private func removeSessionObservers() {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    private func teardownSessionLocked() {
        removeSessionObservers()
        isSessionInterrupted = false
        interruptionStartedAt = nil
        captureSourceLock.withLock { $0 = nil }

        audioDataOutput?.setSampleBufferDelegate(nil, queue: nil)
        if let session = captureSession, session.isRunning {
            session.stopRunning()
        }

        captureSession = nil
        currentInput = nil
        audioDataOutput = nil
    }

    private func reportRecordingFailure(_ error: Error, sessionID: RecordingSessionID) {
        let decision = lifecycleLock.withLock { $0.requestCancel(sessionID) }
        guard decision == .finish(.discard) || decision == .upgradeToDiscard else { return }

        sessionQueue.async {
            _ = self.finalizeSessionLocked(sessionID)
            DispatchQueue.main.async {
                if self.lifecycleLock.withLock({ $0.activeSessionID == nil }) {
                    self.isRecording = false
                    self.audioLevel = 0.0
                }
                self.onRecordingFailure?(sessionID, error)
            }
        }
    }

    private func startBufferWatchdog(sessionID: RecordingSessionID) {
        let baselineCount = _bufferCount.withLock { $0 }
        cancelWatchdog()

        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(
            deadline: .now() + Self.watchdogTimeout,
            repeating: Self.watchdogTimeout
        )
        var previousCount = baselineCount
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
            let count = self._bufferCount.withLock { $0 }
            let interruptionDuration = self.interruptionStartedAt.map {
                CFAbsoluteTimeGetCurrent() - $0
            }
            switch AudioBufferWatchdogPolicy.evaluate(
                previousBufferCount: previousCount,
                currentBufferCount: count,
                interruptionDuration: interruptionDuration,
                maximumInterruptionDuration: Self.maximumInterruptionDuration
            ) {
            case .fail:
                os_log(.error, log: recordingLog, "watchdog: no new buffers after %.1fs — giving up", Self.watchdogTimeout)
                self.reportRecordingFailure(AudioRecorderError.noAudioBuffersReceived, sessionID: sessionID)
            case .healthy(let newBaseline):
                os_log(.info, log: recordingLog, "watchdog: %d new buffers after %.1fs — healthy", count - previousCount, Self.watchdogTimeout)
                previousCount = newBaseline
            case .waitingForInterruption:
                os_log(.info, log: recordingLog, "watchdog waiting for bounded capture-session interruption recovery")
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func cancelWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func removeTemporaryFileAndVerify(_ fileURL: URL) throws {
        try TemporaryAudioFileRemoval.removeAndVerify(
            fileURL,
            fileExists: { FileManager.default.fileExists(atPath: $0.path) },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
    }

    private func finishAudioFileLocked(
        sessionID: RecordingSessionID
    ) -> TemporaryAudioFileLease.Finalization? {
        var finalization: TemporaryAudioFileLease.Finalization?

        // Drain all queued sample-buffer callbacks before releasing the writer.
        sampleBufferQueue.sync {
            finalization = self.finishAudioFileOnSampleQueue(sessionID: sessionID)
        }

        return finalization
    }

    private func finishAudioFileOnSampleQueue(
        sessionID: RecordingSessionID
    ) -> TemporaryAudioFileLease.Finalization? {
        guard let disposition = lifecycleLock.withLock({ $0.didFinalize(sessionID) }) else {
            return nil
        }
        let hasWriteError = fileWriteErrorLock.withLock { _ in
            fileWriteError != nil
        }
        activeAudioFile = nil
        activeAudioFormat = nil
        let finalization = audioFileLease.finalize(
            discardRequested: disposition == .discard,
            recordedFrameCount: recordedFrameCount,
            hasWriteError: hasWriteError,
            removeItem: removeTemporaryFileAndVerify
        )

        defer {
            recordedFrameCount = 0
            fileWriteErrorLock.withLock { _ in
                fileWriteError = nil
            }
        }

        return finalization
    }

    private func finalizeSessionLocked(_ sessionID: RecordingSessionID) -> TemporaryAudioFileLease.Finalization? {
        cancelWatchdog()
        teardownSessionLocked()
        let finalization = finishAudioFileLocked(sessionID: sessionID)
        guard let finalization else { return nil }
        readySessionLock.withLock { $0 = nil }
        liveLevelNormalizerLock.withLock { $0.reset() }
        if let cleanupError = finalization.cleanupError {
            os_log(.error, log: recordingLog, "failed to discard recording: %{public}@", cleanupError.localizedDescription)
        }
        return finalization
    }

    private func handleSessionInterrupted(
        _ notification: Notification,
        sessionID: RecordingSessionID
    ) {
        _ = notification
        sessionQueue.async {
            guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
            self.isSessionInterrupted = true
            if self.interruptionStartedAt == nil {
                self.interruptionStartedAt = CFAbsoluteTimeGetCurrent()
            }
            os_log(.info, log: recordingLog, "capture session interrupted — waiting up to %.1fs for recovery", Self.maximumInterruptionDuration)
        }
    }

    private func handleSessionInterruptionEnded(
        _ notification: Notification,
        sessionID: RecordingSessionID
    ) {
        _ = notification
        sessionQueue.async {
            guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
            self.isSessionInterrupted = false
            self.interruptionStartedAt = nil
            os_log(.info, log: recordingLog, "capture session interruption ended — restarting watchdog")
            self.startBufferWatchdog(sessionID: sessionID)
        }
    }

    private func appendSampleBufferToFile(_ sampleBuffer: CMSampleBuffer) throws {
        if let fileWriteError = fileWriteErrorLock.withLock({ _ in
            self.fileWriteError
        }) {
            throw fileWriteError
        }

        guard let outputURL = audioFileLease.fileURL else {
            throw AudioRecorderError.failedToBeginFileRecording("Missing temporary output URL.")
        }

        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw AudioRecorderError.invalidInputFormat("Could not determine audio format from sample buffer.")
        }
        let rawSourceFormat = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        let sourceFormat = try validatedPCMBufferFormat(
            rawSourceFormat,
            context: "capture sample buffer"
        )

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return }
        let inputBuffer = try makePCMBuffer(from: sampleBuffer, format: sourceFormat, frameCount: frameCount)

        let targetFormat = recordingTargetFormat
        if !loggedCaptureFormat {
            loggedCaptureFormat = true
            os_log(
                .info,
                log: recordingLog,
                "capture audio format source=%{public}@ %.0fHz %u ch interleaved=%{public}@ target=%{public}@ %.0fHz %u ch interleaved=%{public}@ conversion=%{public}@",
                String(describing: sourceFormat.commonFormat),
                sourceFormat.sampleRate,
                sourceFormat.channelCount,
                String(sourceFormat.isInterleaved),
                String(describing: targetFormat.commonFormat),
                targetFormat.sampleRate,
                targetFormat.channelCount,
                String(targetFormat.isInterleaved),
                String(sourceFormat != targetFormat)
            )
        }
        if activeAudioFile == nil {
            let settings = pcmFileSettings(for: targetFormat)
            let audioFile = try AVAudioFile(
                forWriting: outputURL,
                settings: settings,
                commonFormat: targetFormat.commonFormat,
                interleaved: targetFormat.isInterleaved
            )
            activeAudioFile = audioFile
            activeAudioFormat = targetFormat
            os_log(.info, log: recordingLog, "audio file writer created at %{public}@", outputURL.path)
        }

        guard let activeAudioFile else {
            throw AudioRecorderError.failedToBeginFileRecording("Audio file writer was not initialized.")
        }

        if sourceFormat == targetFormat {
            try activeAudioFile.write(from: inputBuffer)
            recordedFrameCount += AVAudioFramePosition(inputBuffer.frameLength)
            return
        }

        let outputBuffer = try convertRecordingBuffer(
            inputBuffer,
            from: sourceFormat,
            to: targetFormat
        )
        guard outputBuffer.frameLength > 0 else { return }
        try activeAudioFile.write(from: outputBuffer)
        recordedFrameCount += AVAudioFramePosition(outputBuffer.frameLength)
    }

    private func validatedPCMBufferFormat(
        _ format: AVAudioFormat,
        context: String
    ) throws -> AVAudioFormat {
        let isPCM = format.commonFormat == .pcmFormatFloat32
            || format.commonFormat == .pcmFormatFloat64
            || format.commonFormat == .pcmFormatInt16
            || format.commonFormat == .pcmFormatInt32

        guard isPCM else {
            throw AudioRecorderError.invalidInputFormat(
                "\(context) is not PCM (commonFormat=\(String(describing: format.commonFormat)), settings=\(format.settings))."
            )
        }

        guard format.channelCount > 0 else {
            throw AudioRecorderError.invalidInputFormat(
                "\(context) reported zero channels."
            )
        }

        guard format.sampleRate > 0 else {
            throw AudioRecorderError.invalidInputFormat(
                "\(context) reported an invalid sample rate (\(format.sampleRate))."
            )
        }

        return format
    }

    private func pcmFileSettings(for format: AVAudioFormat) -> [String: Any] {
        let isFloat = isFloatFormat(format.commonFormat)
        let bitDepth = bitDepth(for: format.commonFormat)

        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !format.isInterleaved,
        ]
    }

    private func isFloatFormat(_ commonFormat: AVAudioCommonFormat) -> Bool {
        commonFormat == .pcmFormatFloat32 || commonFormat == .pcmFormatFloat64
    }

    private func bitDepth(for commonFormat: AVAudioCommonFormat) -> Int {
        switch commonFormat {
        case .pcmFormatFloat64:
            64
        case .pcmFormatFloat32, .pcmFormatInt32:
            32
        case .pcmFormatInt16:
            16
        default:
            0
        }
    }

    private func makePCMBuffer(
        from sampleBuffer: CMSampleBuffer,
        format: AVAudioFormat,
        frameCount: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioRecorderError.failedToBeginFileRecording("Could not allocate PCM buffer for format \(format.settings).")
        }
        inputBuffer.frameLength = frameCount
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: inputBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else {
            throw AudioRecorderError.failedToBeginFileRecording("Could not copy sample buffer data (OSStatus \(copyStatus)).")
        }
        return inputBuffer
    }

    private struct ConversionResult {
        let buffer: AVAudioPCMBuffer
        let status: String
    }

    private func convertRecordingBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        from sourceFormat: AVAudioFormat,
        to targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let converter = recordingConverterLock.withLock { existing -> AVAudioConverter? in
            if let existing, existing.inputFormat == sourceFormat {
                return existing
            }
            let new = AVAudioConverter(from: sourceFormat, to: targetFormat)
            existing = new
            return new
        }
        guard let converter else {
            throw AudioRecorderError.failedToBeginFileRecording("Could not create recording converter.")
        }

        return try convertBuffer(
            inputBuffer,
            from: sourceFormat,
            using: converter,
            to: targetFormat
        ).buffer
    }

    private func convertBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        from sourceFormat: AVAudioFormat,
        using converter: AVAudioConverter,
        to targetFormat: AVAudioFormat
    ) throws -> ConversionResult {
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputCapacity
        ) else {
            throw AudioRecorderError.failedToBeginFileRecording("Could not allocate converted audio buffer.")
        }

        var suppliedInput = false
        var converterError: NSError?
        let status = converter.convert(to: outputBuffer, error: &converterError) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }

        if let converterError {
            throw AudioRecorderError.failedToBeginFileRecording("Audio conversion failed: \(converterError.localizedDescription)")
        }
        guard status != .error, outputBuffer.frameLength > 0 else {
            throw AudioRecorderError.failedToBeginFileRecording("Audio conversion produced no data.")
        }
        return ConversionResult(buffer: outputBuffer, status: String(describing: status))
    }

    private func makeSession(
        deviceUID: String?,
        outputURL: URL,
        sessionID: RecordingSessionID
    ) throws {
        teardownSessionLocked()

        let device = try preferredCaptureDevice(for: deviceUID, reason: "initial start")

        let session = AVCaptureSession()
        let dataOutput = AVCaptureAudioDataOutput()
        dataOutput.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: recordingTargetFormat.sampleRate,
            AVNumberOfChannelsKey: Int(recordingTargetFormat.channelCount),
            AVLinearPCMBitDepthKey: bitDepth(for: recordingTargetFormat.commonFormat),
            AVLinearPCMIsFloatKey: isFloatFormat(recordingTargetFormat.commonFormat),
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !recordingTargetFormat.isInterleaved,
        ]
        dataOutput.setSampleBufferDelegate(self, queue: sampleBufferQueue)

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw AudioRecorderError.failedToCreateCaptureInput(error.localizedDescription)
        }

        session.beginConfiguration()
        var needsCommitConfiguration = true
        defer {
            if needsCommitConfiguration {
                session.commitConfiguration()
            }
        }

        guard session.canAddInput(input) else {
            throw AudioRecorderError.failedToCreateCaptureInput("Session rejected device input for \(device.localizedName).")
        }
        session.addInput(input)

        guard session.canAddOutput(dataOutput) else {
            throw AudioRecorderError.failedToStartCaptureSession("Session rejected audio data output.")
        }
        session.addOutput(dataOutput)

        session.commitConfiguration()
        needsCommitConfiguration = false

        captureSession = session
        currentInput = input
        audioDataOutput = dataOutput
        captureSourceLock.withLock {
            $0 = CaptureSource(sessionID: sessionID, outputID: ObjectIdentifier(dataOutput))
        }
        isSessionInterrupted = false
        activeAudioFile = nil
        activeAudioFormat = nil
        recordingConverterLock.withLock { $0 = nil }
        pcm16ConverterLock.withLock { $0 = nil }
        recordedFrameCount = 0
        loggedCaptureFormat = false
        fileWriteErrorLock.withLock { _ in
            fileWriteError = nil
        }
        installSessionObservers(for: session, sessionID: sessionID)
        audioFileLease = TemporaryAudioFileLease(fileURL: outputURL)

        os_log(.info, log: recordingLog, "configured capture session with device %{public}@ [uid=%{public}@]", device.localizedName, device.uniqueID)

        session.startRunning()
        guard session.isRunning else {
            throw AudioRecorderError.failedToStartCaptureSession("Session failed to enter running state.")
        }

        os_log(.info, log: recordingLog, "capture session running with device %{public}@ [uid=%{public}@]", device.localizedName, device.uniqueID)
    }

    func reserveRecording() -> RecordingSessionID? {
        let hasOutstandingArtifact: Bool
        if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
            hasOutstandingArtifact = audioFileLease.fileURL != nil
        } else {
            hasOutstandingArtifact = sessionQueue.sync {
                audioFileLease.fileURL != nil
            }
        }
        guard !hasOutstandingArtifact else { return nil }
        return lifecycleLock.withLock { $0.reserveStart() }
    }

    func startRecording(
        sessionID: RecordingSessionID,
        deviceUID: String? = nil
    ) throws {
        guard lifecycleLock.withLock({ $0.beginStart(sessionID) }) == .begin else {
            throw AudioRecorderError.recordingStartInvalidated
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        os_log(.info, log: recordingLog, "startRecording() entered")

        guard let temporaryRecordingDirectory = Self.temporaryRecordingDirectory else {
            _ = lifecycleLock.withLock { $0.failStart(sessionID) }
            throw AudioRecorderError.failedToBeginFileRecording(
                "Could not acquire exclusive ownership of the temporary recording workspace."
            )
        }
        let outputURL = temporaryRecordingDirectory
            .appendingPathComponent("recording-\(UUID().uuidString).wav")

        do {
            try sessionQueue.sync {
                guard case .starting(sessionID) = self.lifecycleLock.withLock({ $0.phase }) else {
                    throw AudioRecorderError.recordingStartInvalidated
                }

                self.recordingStartTime = t0
                self._bufferCount.withLock { $0 = 0 }
                self.readySessionLock.withLock { $0 = nil }
                self.liveLevelNormalizerLock.withLock { $0.reset() }
                try self.makeSession(
                    deviceUID: deviceUID,
                    outputURL: outputURL,
                    sessionID: sessionID
                )

                switch self.lifecycleLock.withLock({ $0.didStart(sessionID) }) {
                case .accept:
                    self.startBufferWatchdog(sessionID: sessionID)
                case .stopAndDiscard, .ignore:
                    _ = self.finalizeSessionLocked(sessionID)
                    throw AudioRecorderError.recordingStartInvalidated
                }
            }
        } catch {
            let rollbackIfOwned = {
                let ownsLifecycle = self.lifecycleLock.withLock {
                    $0.activeSessionID == sessionID
                }
                let ownsCapture = self.captureSourceLock.withLock {
                    $0?.sessionID == sessionID
                }
                guard ownsLifecycle || ownsCapture else { return }
                self.cancelWatchdog()
                self.teardownSessionLocked()
                _ = self.lifecycleLock.withLock { $0.failStart(sessionID) }
                try? self.audioFileLease.cleanup(removeItem: self.removeTemporaryFileAndVerify)
            }
            if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
                rollbackIfOwned()
            } else {
                sessionQueue.sync(execute: rollbackIfOwned)
            }
            throw error
        }

        DispatchQueue.main.async {
            guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
            self.isRecording = true
            self.audioLevel = 0.0
        }
        os_log(.info, log: recordingLog, "startRecording() complete: %.3fms total", (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    @discardableResult
    func stopRecording(
        sessionID: RecordingSessionID,
        completion: @escaping (URL?) -> Void
    ) -> Bool {
        let decision = lifecycleLock.withLock { $0.requestStop(sessionID) }
        if decision == .cancelReserved {
            DispatchQueue.main.async {
                if self.lifecycleLock.withLock({ $0.activeSessionID == nil }) {
                    self.isRecording = false
                    self.audioLevel = 0.0
                }
                completion(nil)
            }
            return true
        }
        guard decision == .finish(.retain) || decision == .finish(.discard) else {
            return false
        }
        let count = _bufferCount.withLock { $0 }
        let elapsed = (CFAbsoluteTimeGetCurrent() - recordingStartTime) * 1000
        os_log(.info, log: recordingLog, "stopRecording() called: %.3fms after start, %d buffers received", elapsed, count)

        sessionQueue.async {
            let retainedURL = self.finalizeSessionLocked(sessionID)?.retainedURL
            DispatchQueue.main.async {
                if self.lifecycleLock.withLock({ $0.activeSessionID == nil }) {
                    self.isRecording = false
                    self.audioLevel = 0.0
                }
                // The in-flight startup path may already have finalized this
                // same session after observing stopAndDiscard. This is still
                // the one accepted stop request, so its completion must fire.
                completion(retainedURL)
            }
        }
        return true
    }

    @discardableResult
    func cancelRecording(sessionID: RecordingSessionID) -> Bool {
        let decision = lifecycleLock.withLock { $0.requestCancel(sessionID) }
        switch decision {
        case .cancelReserved:
            DispatchQueue.main.async {
                if self.lifecycleLock.withLock({ $0.activeSessionID == nil }) {
                    self.isRecording = false
                    self.audioLevel = 0.0
                }
            }
            return true
        case .finish(.discard):
            break
        case .upgradeToDiscard:
            return true
        case .finish(.retain), .none:
            return false
        }

        sessionQueue.async {
            guard self.finalizeSessionLocked(sessionID) != nil else { return }
            DispatchQueue.main.async {
                if self.lifecycleLock.withLock({ $0.activeSessionID == nil }) {
                    self.isRecording = false
                    self.audioLevel = 0.0
                }
            }
        }
        return true
    }

    func cleanup() {
        let cleanup = {
            guard self.lifecycleLock.withLock({ $0.activeSessionID == nil }) else {
                os_log(.error, log: recordingLog, "refusing to delete audio while a recording session is active")
                return
            }
            do {
                try self.audioFileLease.cleanup(removeItem: self.removeTemporaryFileAndVerify)
            } catch {
                os_log(.error, log: recordingLog, "failed to clean up recording: %{public}@", error.localizedDescription)
            }
        }

        if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
            cleanup()
        } else {
            sessionQueue.sync(execute: cleanup)
        }
    }

    private func updateAudioLevel(
        from sampleBuffer: CMSampleBuffer,
        sessionID: RecordingSessionID
    ) -> Float {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return 0 }
        guard let sourceFormat = try? validatedPCMBufferFormat(
            AVAudioFormat(cmAudioFormatDescription: formatDescription),
            context: "audio level sample buffer"
        ) else { return 0 }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return 0 }
        guard let inputBuffer = try? makePCMBuffer(
            from: sampleBuffer,
            format: sourceFormat,
            frameCount: frameCount
        ) else { return 0 }

        let rms = rmsLevel(for: inputBuffer)
        let normalizedDisplayLevel = liveLevelNormalizerLock.withLock {
            $0.normalizedLevel(forRMS: rms)
        }

        DispatchQueue.main.async {
            guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
            self.audioLevel = normalizedDisplayLevel
        }
        return rms
    }

    private func rmsLevel(for buffer: AVAudioPCMBuffer) -> Float {
        let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)

        var totalSamples = 0
        var sumOfSquares: Double = 0

        for audioBuffer in audioBuffers {
            guard let baseAddress = audioBuffer.mData, audioBuffer.mDataByteSize > 0 else {
                continue
            }

            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let samples = Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size
                let pointer = baseAddress.assumingMemoryBound(to: Float.self)
                totalSamples += samples
                for index in 0..<samples {
                    let sample = Double(pointer[index])
                    sumOfSquares += sample * sample
                }
            case .pcmFormatFloat64:
                let samples = Int(audioBuffer.mDataByteSize) / MemoryLayout<Double>.size
                let pointer = baseAddress.assumingMemoryBound(to: Double.self)
                totalSamples += samples
                for index in 0..<samples {
                    let sample = pointer[index]
                    sumOfSquares += sample * sample
                }
            case .pcmFormatInt16:
                let samples = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size
                let pointer = baseAddress.assumingMemoryBound(to: Int16.self)
                totalSamples += samples
                for index in 0..<samples {
                    let sample = Double(pointer[index]) / 32768.0
                    sumOfSquares += sample * sample
                }
            case .pcmFormatInt32:
                let samples = Int(audioBuffer.mDataByteSize) / MemoryLayout<Int32>.size
                let pointer = baseAddress.assumingMemoryBound(to: Int32.self)
                totalSamples += samples
                for index in 0..<samples {
                    let sample = Double(pointer[index]) / 2147483648.0
                    sumOfSquares += sample * sample
                }
            default:
                continue
            }
        }

        guard totalSamples > 0 else { return 0 }
        return Float(sqrt(sumOfSquares / Double(totalSamples)))
    }

    private func emitPCM16IfNeeded(
        from sampleBuffer: CMSampleBuffer,
        sessionID: RecordingSessionID
    ) {
        guard let handler = onPCM16Samples else { return }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return
        }
        guard let validatedSourceFormat = try? validatedPCMBufferFormat(
            AVAudioFormat(cmAudioFormatDescription: formatDescription),
            context: "realtime transcription sample buffer"
        ) else {
            return
        }
        let sourceFormat = validatedSourceFormat
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return }

        guard let inputBuffer = try? makePCMBuffer(
            from: sampleBuffer,
            format: sourceFormat,
            frameCount: frameCount
        ) else { return }

        let converter = pcm16ConverterLock.withLock { existing -> AVAudioConverter? in
            if let existing, existing.inputFormat == sourceFormat {
                return existing
            }
            let new = AVAudioConverter(from: sourceFormat, to: pcm16TargetFormat)
            existing = new
            return new
        }
        guard let converter else { return }

        guard let conversion = try? convertBuffer(
            inputBuffer,
            from: sourceFormat,
            using: converter,
            to: pcm16TargetFormat
        ) else { return }
        let outputBuffer = conversion.buffer

        let outputFrames = Int(outputBuffer.frameLength)
        guard outputFrames > 0, let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return
        }
        let byteCount = outputFrames * MemoryLayout<Int16>.size
        let data = Data(bytes: int16Ptr, count: byteCount)
        guard lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
        handler(sessionID, data)
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let sessionID = captureSourceLock.withLock({ source -> RecordingSessionID? in
            guard let source, source.outputID == ObjectIdentifier(output) else { return nil }
            return source.sessionID
        }) else { return }
        guard lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }

        do {
            try appendSampleBufferToFile(sampleBuffer)
        } catch {
            fileWriteErrorLock.withLock { _ in
                fileWriteError = error
            }
            os_log(.error, log: recordingLog, "audio file write failed: %{public}@", error.localizedDescription)
            reportRecordingFailure(error, sessionID: sessionID)
            return
        }

        emitPCM16IfNeeded(from: sampleBuffer, sessionID: sessionID)

        let count = _bufferCount.withLock { value -> Int in
            value += 1
            return value
        }

        let rms = updateAudioLevel(from: sampleBuffer, sessionID: sessionID)
        if count <= Self.sampleRateLogLimit {
            let elapsed = (CFAbsoluteTimeGetCurrent() - recordingStartTime) * 1000
            os_log(.info, log: recordingLog, "buffer #%d at %.3fms, rms=%.6f", count, elapsed, rms)
        }

        let shouldFireReady = readySessionLock.withLock { readySession -> Bool in
            guard readySession != sessionID, rms > 0 else { return false }
            readySession = sessionID
            return true
        }
        if shouldFireReady {
            let elapsed = (CFAbsoluteTimeGetCurrent() - recordingStartTime) * 1000
            os_log(.info, log: recordingLog, "FIRST non-silent buffer at %.3fms — recording ready", elapsed)
            DispatchQueue.main.async {
                guard self.lifecycleLock.withLock({ $0.acceptsEvents(for: sessionID) }) else { return }
                self.onRecordingReady?(sessionID)
            }
        }
    }
}
