import AVFoundation
import CoreImage
import FirebaseAILogic
import os
import SwiftData
import UIKit
import Vision

/// One Live Look session: camera + voice. See `LiveLook` for the rules.
/// - Online: Gemini Live API (voice in/out, ~1 JPEG frame a second, interruptions).
/// - Offline: tap Blue and ask; Vision reads the frame, Apple's model answers, iOS speaks.
@MainActor
@Observable
final class LiveLookSession {
  enum Phase: Equatable { case starting, listening, thinking, speaking, ended }

  private(set) var mode: LiveLook.Mode = .onDevice
  private(set) var phase: Phase = .starting
  /// What you said and what Blue said this turn (captions).
  private(set) var you = ""
  private(set) var blue = ""
  private(set) var secondsLeft = LiveLook.cameraSeconds
  /// An ID is in view: frames aren't sent.
  private(set) var cameraPaused = false
  private(set) var muted = false
  /// How loud the mic is right now, 0–1 (moves the waveform in Blue's button).
  private(set) var level: Double = 0
  /// A short status line ("Couldn't reach Gemini Live, using this iPhone").
  private(set) var notice: String?
  /// Offline: where the text Vision read sits in the frame (normalized, origin top-left).
  private(set) var boxes: [CGRect] = []
  /// No camera (simulator): this picture stands in for the camera, and the screen shows it.
  let stillFrame: UIImage?

  let camera = CameraFeed()
  private let audio = LiveAudio()
  private let speech = SpeechInput()
  private let ai: AIService
  private let city: String?
  private let hotel: String?
  private var live: LiveSession?
  private var tasks: [Task<Void, Never>] = []
  private var framesSent = 0
  private var turns = 0
  private var started = Date()
  private var idFrames = 0

  init(ai: AIService, city: String?, hotel: String?) {
    self.ai = ai; self.city = city; self.hotel = hotel
    stillFrame = CameraFeed.hasCamera ? nil : LiveLookSample.menu(korean: city?.localizedCaseInsensitiveContains("korea") == true)
    camera.still = stillFrame.flatMap { CIImage(image: $0) }
  }

  var cameraTimeUp: Bool { secondsLeft <= 0 }

  // MARK: Start / stop

  func start() async {
    started = Date()
    if CameraFeed.hasCamera, !(await camera.start()) {
      notice = "Blue can't see: allow the camera for Travel Copilot in Settings."
    }
    let wanted = LiveLook.mode(online: ai.connectivity.isOnline, deviceModel: ai.deviceModelAvailable,
                               cloudConfigured: TravelCopilotApp.firebaseConfigured)
    Self.log("start: online=\(ai.connectivity.isOnline) deviceModel=\(ai.deviceModelAvailable) wanted=\(wanted)")
    if wanted == .live, await startLive() { return }
    if case .unavailable(let why) = wanted { mode = wanted; notice = why; phase = .ended; return }
    if !ai.deviceModelAvailable {
      mode = .unavailable(notice ?? "Live couldn't start.")
      notice = (notice ?? "Live couldn't start.") + " This iPhone can't answer offline (no Apple Intelligence). Tap Blue to try again."
      phase = .ended; return
    }
    startOnDevice()
  }

  func stop() async {
    for t in tasks { t.cancel() }
    tasks = []
    speech.stop()
    Speaker.shared.stop()
    audio.stop()
    camera.stop()
    if let live {
      await live.close()
      self.live = nil
      ai.note("Live Look · Gemini Live", .open, reason: "Voice + camera session ended", outcome: "ok",
              note: "\(turns) answer\(turns == 1 ? "" : "s") · \(framesSent) frames sent · \(Int(Date().timeIntervalSince(started))) s")
    }
    phase = .ended
  }

  /// The connection changed mid-session: Live needs internet, so switch to the iPhone.
  func networkChanged(online: Bool) async {
    guard !online, mode == .live else { return }
    await dropLive(reason: "Lost the connection, so I'm answering on this iPhone now.")
  }

  /// The big Blue button. Live: stop Blue mid-answer, or pause/resume listening.
  /// On this iPhone: ask a question. Unavailable: try again.
  func tapBlue() async {
    switch mode {
    case .live:
      if phase == .speaking { audio.stopPlayback(); phase = .listening; Self.log("tap: stopped Blue speaking") }
      else { toggleMute(); Self.log("tap: \(muted ? "paused" : "resumed") listening") }
    case .onDevice: talkOnDevice()
    case .unavailable:
      Self.log("tap: retry start")
      notice = nil; phase = .starting
      await start()
    }
  }

  nonisolated static func log(_ s: String) { NSLog("LiveLook: %@", s) }

  func toggleMute() {
    muted.toggle()
    level = 0
    audio.muted = muted
  }

  // MARK: Gemini Live

  private func startLive() async -> Bool {
    let config = LiveGenerationConfig(
      responseModalities: [.audio],
      speech: SpeechConfig(voiceName: "Puck"),
      inputAudioTranscription: AudioTranscriptionConfig(),
      outputAudioTranscription: AudioTranscriptionConfig())
    let ai = FirebaseAI.firebaseAI(backend: .googleAI())
    var lastError: Error?
    for name in LiveLook.models {
      let model = ai.liveModel(modelName: name, generationConfig: config,
                               systemInstruction: ModelContent(role: "system", parts: LiveLook.instructions(city: city, hotel: hotel)))
      do {
        Self.log("connecting to \(name)")
        let session = try await model.connect()
        Self.log("connected to \(name)")
        live = session
        mode = .live
        self.ai.note("Live Look · Gemini Live", .open, reason: "Online → Gemini Live (\(name)): voice + 1 camera frame a second",
                     outcome: "ok")
        let micAllowed = await AVAudioApplication.requestRecordPermission()
        Self.log("audio: mic permission \(micAllowed ? "granted" : "denied")")
        if !micAllowed { notice = "Turn on Microphone for Travel Copilot in Settings so Blue can hear you." }
        do {
          try audio.start { [weak self] chunk in
            Task { @MainActor in await self?.sendAudio(chunk) }
          }
          Self.log("audio: started")
        } catch {
          Self.log("audio start failed: \(error)")
          notice = "The microphone didn't start. Check Microphone in Settings."
        }
        phase = .listening
        tasks.append(Task { await self.receive(session) })
        tasks.append(Task { await self.sendFrames(session) })
        tasks.append(Task { await self.countDown() })
        return true
      } catch {
        Self.log("connect \(name) failed: \(error)")
        lastError = error
      }
    }
    self.ai.note("Live Look · Gemini Live", .open, reason: "Couldn't open a Live session", outcome: "error",
                 note: lastError.map { String(describing: $0).prefix(200).description })
    notice = "Couldn't reach Gemini Live (\(lastError.map { Self.short($0) } ?? "no reply"))."
    return false
  }

  private var audioChunks = 0
  private func sendAudio(_ chunk: Data) async {
    guard let live, !muted else { level = 0; return }
    audioChunks += 1
    let rms = LiveLook.rms(chunk)
    level = LiveLook.meter(rms: rms)
    if audioChunks == 1 || audioChunks % 50 == 0 {
      Self.log("mic: sent \(audioChunks) chunks (\(chunk.count) bytes, level \(Int(rms)))")
    }
    await live.sendAudioRealtime(chunk)
  }

  /// Ask by text (debug and accessibility): goes into the same Live turn.
  func ask(_ text: String) async {
    switch mode {
    case .live: you = text; blue = ""; await live?.sendTextRealtime(text)
    case .onDevice: you = text; await answerOnDevice(text)
    case .unavailable: break
    }
  }

  private func receive(_ session: LiveSession) async {
    var youTurn = "", blueTurn = ""
    // From the end of what you said (last words heard) to Blue's first words: the answer's latency.
    var heardAt: ContinuousClock.Instant?, repliedAt: ContinuousClock.Instant?
    do {
      for try await message in session.responses {
        Self.log("recv: \(Self.describe(message))")
        guard case let .content(content) = message.payload else {
          if case .goingAwayNotice = message.payload { notice = "Live is about to end. Start again to keep going." }
          continue
        }
        if content.wasInterrupted { audio.stopPlayback(); phase = .listening }
        if let t = content.inputAudioTranscription?.text, !t.isEmpty {
          if !blueTurn.isEmpty { youTurn = ""; blueTurn = ""; blue = "" }
          youTurn += t; you = youTurn.trimmingCharacters(in: .whitespaces)
          heardAt = .now
        }
        if let t = content.outputAudioTranscription?.text, !t.isEmpty {
          if blueTurn.isEmpty { repliedAt = .now }
          blueTurn += t; blue = blueTurn.trimmingCharacters(in: .whitespaces)
        }
        for part in content.modelTurn?.parts ?? [] {
          if let p = part as? InlineDataPart, p.mimeType.hasPrefix("audio/pcm") { audio.play(pcm24k: p.data); phase = .speaking }
        }
        if content.isTurnComplete {
          turns += 1
          save(you: youTurn, blue: blueTurn, route: "Gemini Live")
          let ms = heardAt.flatMap { h in repliedAt.map { max(0, ($0 - h).milliseconds) } } ?? 0
          logAnswer(you: youTurn, blue: blueTurn, latencyMs: ms, interrupted: content.wasInterrupted)
          youTurn = ""; blueTurn = ""; heardAt = nil; repliedAt = nil
          phase = .listening
        }
      }
    } catch is CancellationError {
    } catch {
      Self.log("receive failed: \(error)")
      await dropLive(reason: "Gemini Live stopped (\(error.localizedDescription)). Answering on this iPhone.")
    }
  }

  private func sendFrames(_ session: LiveSession) async {
    while !Task.isCancelled {
      try? await Task.sleep(for: LiveLook.frameInterval)
      guard live != nil, !cameraTimeUp else { continue }
      guard let frame = camera.latest() else {
        if framesSent == 0 { Self.log("camera: no frame yet (camera access \(AVCaptureDevice.authorizationStatus(for: .video).rawValue))") }
        continue
      }
      let lines = await Self.readText(frame, accurate: false).map(\.text)
      if LiveLook.looksLikeID(lines) {
        idFrames = 2
        if !cameraPaused {
          cameraPaused = true
          blue = "That looks like an ID, so I paused the camera. Move it away and I'll look again."
          ai.logOnDevice("Live Look · ID in view", .survive, reason: "Camera paused: IDs never leave this iPhone", latencyMs: 0)
        }
        continue
      }
      if cameraPaused { idFrames -= 1; if idFrames <= 0 { cameraPaused = false; blue = "" } else { continue } }
      guard let jpeg = Self.jpeg(frame) else { continue }
      await session.sendVideoRealtime(jpeg, mimeType: "image/jpeg")
      framesSent += 1
      if framesSent == 1 || framesSent % 10 == 0 { Self.log("camera: sent \(framesSent) frames (\(jpeg.count) bytes)") }
    }
  }

  private func countDown() async {
    while !Task.isCancelled, secondsLeft > 0 {
      try? await Task.sleep(for: .seconds(1))
      if !cameraPaused { secondsLeft -= 1 }
    }
    if secondsLeft <= 0, mode == .live { notice = "Camera time's up. Blue keeps talking by voice." }
  }

  private func dropLive(reason: String) async {
    for t in tasks { t.cancel() }
    tasks = []
    audio.stop()
    if let live { await live.close(); self.live = nil }
    notice = reason
    if ai.deviceModelAvailable { startOnDevice() } else { mode = .unavailable(reason); phase = .ended }
  }

  // MARK: On this iPhone

  private func startOnDevice() {
    mode = .onDevice
    phase = .listening
    blue = ai.connectivity.isOnline
      ? "Live isn't available right now, so I'm reading what's in view on this iPhone. Tap me and ask."
      : "No internet, so I'm reading what's in view on this iPhone. Tap me and ask."
  }

  /// Offline: tap Blue to ask (it stops listening when you pause).
  func talkOnDevice() {
    guard mode == .onDevice, phase != .thinking else { return }
    Speaker.shared.stop()
    you = ""; phase = .listening
    Self.log("tap: on-device listen")
    Task {
      await speech.listenOnce(onText: { [weak self] t in self?.you = t }, onDone: { [weak self] q in
        Task { @MainActor in await self?.answerOnDevice(q) }
      })
      if let e = speech.error { notice = e }
    }
  }

  private func answerOnDevice(_ question: String) async {
    let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return }
    phase = .thinking
    let clock = ContinuousClock.now
    guard let frame = camera.latest() else { blue = "I can't see anything yet. Point the camera at the text."; phase = .listening; return }
    let read = await Self.readText(frame, accurate: true)
    boxes = read.map(\.box)
    ai.logOnDevice("Live Look · read the camera", .survive, reason: "Vision on this iPhone: \(read.count) lines",
                   latencyMs: (ContinuousClock.now - clock).milliseconds)
    if LiveLook.looksLikeID(read.map(\.text)) {
      blue = "That looks like an ID. I won't read it out; move it away and ask again."
      phase = .listening; return
    }
    do {
      let (a, _) = try await ai.generate("Live Look · answer from camera", kind: .survive,
                                         prompt: LiveLook.offlinePrompt(lines: LiveLook.rows(read), question: q),
                                         instructions: LiveLook.offlineInstructions, as: LiveLookAnswer.self)
      blue = a.text
      turns += 1
      save(you: q, blue: a.text, route: "On-device")
      phase = .speaking
      Speaker.shared.toggle(a.text, languageCode: "en", id: "live-\(turns)")
      Task { try? await Task.sleep(for: .seconds(Double(a.text.count) / 14 + 1)); if phase == .speaking { phase = .listening } }
    } catch {
      blue = "I couldn't answer that on this iPhone: \(error.localizedDescription)"
      phase = .listening
    }
  }

  // MARK: Helpers

  /// One log line per server message (debugging on a real iPhone).
  nonisolated static func describe(_ m: LiveServerMessage) -> String {
    switch m.payload {
    case let .content(c):
      var bits: [String] = []
      if let t = c.inputAudioTranscription?.text, !t.isEmpty { bits.append("you: \(t)") }
      if let t = c.outputAudioTranscription?.text, !t.isEmpty { bits.append("blue: \(t)") }
      let audio = (c.modelTurn?.parts ?? []).compactMap { ($0 as? InlineDataPart)?.data.count }.reduce(0, +)
      if audio > 0 { bits.append("audio \(audio) B") }
      let text = (c.modelTurn?.parts ?? []).compactMap { ($0 as? TextPart)?.text }.joined()
      if !text.isEmpty { bits.append("text: \(text.prefix(80))") }
      if c.wasInterrupted { bits.append("interrupted") }
      if c.isTurnComplete { bits.append("turn complete") }
      return "content " + (bits.isEmpty ? "(empty)" : bits.joined(separator: " · "))
    case .toolCall: return "tool call"
    case .toolCallCancellation: return "tool call cancelled"
    case .sessionResumptionUpdate: return "resumption update"
    case .goingAwayNotice: return "going away"
    @unknown default: return "other"
    }
  }

  /// A one-line reason for the screen ("App Check token rejected", "model not found").
  nonisolated static func short(_ error: Error) -> String {
    let d = String(describing: error)
    if d.localizedCaseInsensitiveContains("app check") || d.localizedCaseInsensitiveContains("appcheck") { return "App Check rejected this build" }
    if d.contains("404") || d.localizedCaseInsensitiveContains("not found") { return "Live model not available for this project" }
    if d.contains("403") || d.localizedCaseInsensitiveContains("permission") { return "Live API not enabled for this project" }
    if d.contains("429") || d.localizedCaseInsensitiveContains("quota") { return "over quota" }
    return String(error.localizedDescription.prefix(80))
  }

  /// Each Live answer gets its own line in the Routing Log: what you asked, what Blue said, how fast.
  private func logAnswer(you: String, blue: String, latencyMs: Int, interrupted: Bool) {
    let y = you.trimmingCharacters(in: .whitespacesAndNewlines), b = blue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !y.isEmpty || !b.isEmpty else { return }
    ai.logLive("Live Look · voice answer",
               reason: "Gemini Live heard your voice and saw \(framesSent) camera frame\(framesSent == 1 ? "" : "s") so far\(interrupted ? "; cut off" : "")",
               latencyMs: latencyMs,
               note: LiveLook.logNote(you: y, blue: b),
               detail: "You: \(y.isEmpty ? "(nothing heard)" : y)\nBlue: \(b.isEmpty ? "(no words)" : b)")
  }

  /// Each Live answer also goes into the chat with Blue.
  private func save(you: String, blue: String, route: String) {
    let y = you.trimmingCharacters(in: .whitespacesAndNewlines), b = blue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !b.isEmpty else { return }
    if !y.isEmpty { ai.context.insert(ChatMessage(role: "you", kind: "text", text: y)) }
    let m = ChatMessage(role: "blue", kind: "other", text: b)
    m.note = "Live Look · \(route)"
    ai.context.insert(m)
    try? ai.context.save()
  }

  nonisolated static func readText(_ image: CIImage, accurate: Bool) async -> [(text: String, box: CGRect)] {
    await Task.detached(priority: .userInitiated) {
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = accurate ? .accurate : .fast
      request.recognitionLanguages = ["ja-JP", "ko-KR", "zh-Hans", "en-US", "fr-FR", "es-ES", "de-DE", "it-IT"]
      try? VNImageRequestHandler(ciImage: image, options: [:]).perform([request])
      return (request.results ?? []).compactMap { o in
        guard let t = o.topCandidates(1).first?.string else { return nil }
        let b = o.boundingBox
        return (t, CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
      }
    }.value
  }

  private static let ciContext = CIContext()

  /// Longest side 768 px, JPEG at 0.6.
  nonisolated static func jpeg(_ image: CIImage) -> Data? {
    let e = image.extent
    let scale = min(1, LiveLook.frameMaxSide / max(e.width, e.height))
    let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    return CIContext().jpegRepresentation(of: small, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                          options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.6])
  }
}

// MARK: - Camera

/// The back camera, upright, keeping only the latest frame.
final class CameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "live-look.camera")
  private let lock = NSLock()
  private var frame: CIImage?
  /// Simulator: a still picture instead of the camera.
  var still: CIImage?

  static var hasCamera: Bool { AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil }

  /// Starts the camera; false when there's no camera or access was refused.
  @discardableResult
  func start() async -> Bool {
    guard Self.hasCamera, await AVCaptureDevice.requestAccess(for: .video) else { return false }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      queue.async { [self] in
        if session.inputs.isEmpty, let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
          session.beginConfiguration()
          session.sessionPreset = .hd1280x720
          session.addInput(input)
          let output = AVCaptureVideoDataOutput()
          output.alwaysDiscardsLateVideoFrames = true
          output.setSampleBufferDelegate(self, queue: queue)
          if session.canAddOutput(output) { session.addOutput(output) }
          if let conn = output.connection(with: .video), conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
          session.commitConfiguration()
        }
        if !session.isRunning { session.startRunning() }
        c.resume()
      }
    }
    return true
  }

  func stop() { queue.async { [session] in if session.isRunning { session.stopRunning() } } }

  func latest() -> CIImage? {
    lock.lock(); defer { lock.unlock() }
    return frame ?? still
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    let image = CIImage(cvPixelBuffer: pb)
    lock.lock(); frame = image; lock.unlock()
  }
}

// MARK: - Audio

/// Mic → 16 kHz 16-bit PCM chunks; Gemini's 24 kHz 16-bit PCM → speaker. Echo cancellation on,
/// so Blue doesn't hear itself.
final class LiveAudio: @unchecked Sendable {
  private var engine = AVAudioEngine()
  private var player = AVAudioPlayerNode()
  private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
  private var running = false
  private let heard = FirstFlag()
  var muted = false
  /// When Blue's queued voice ends. Without echo cancellation the mic hears the speaker, and Gemini
  /// takes Blue's own voice for the traveler and cuts Blue off, so the mic sends silence until then.
  private let speakingUntil = OSAllocatedUnfairLock(initialState: Date.distantPast)
  private var echoCancel = true
  /// Silence after Blue stops, for the room's echo to fade.
  static let echoTail: TimeInterval = 0.4

  /// Starts with echo cancellation; if the mic delivers nothing within 2 s (some iPhones stall with
  /// voice processing on), starts again without it.
  func start(onChunk: @escaping @Sendable (Data) -> Void) throws {
    #if targetEnvironment(simulator)
      // The simulator's mic goes through the Mac's audio server; under load opening it times out and
      // iOS aborts the app. Live Look in the simulator is checked with typed questions instead.
      LiveLookSession.log("audio: simulator, mic off (ask by text)")
      return
    #endif
    try begin(echoCancel: true, onChunk: onChunk)
    Task.detached { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard let self, self.running, !self.heard.isSet else { return }
      LiveLookSession.log("audio: no mic audio after 2 s (engine running: \(self.engine.isRunning)); restarting without echo cancellation")
      self.stop()
      do { try self.begin(echoCancel: false, onChunk: onChunk) } catch { LiveLookSession.log("audio: restart failed: \(error)") }
    }
  }

  private func begin(echoCancel: Bool, onChunk: @escaping @Sendable (Data) -> Void) throws {
    engine = AVAudioEngine()
    player = AVAudioPlayerNode()
    self.echoCancel = echoCancel
    let s = AVAudioSession.sharedInstance()
    try s.setCategory(.playAndRecord, mode: echoCancel ? .voiceChat : .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
    try s.setActive(true)
    let input = engine.inputNode
    if echoCancel { do { try input.setVoiceProcessingEnabled(true) } catch { LiveLookSession.log("audio: echo cancellation unavailable: \(error)") } }
    let inFormat = input.outputFormat(forBus: 0)
    LiveLookSession.log("audio: mic format \(inFormat.sampleRate) Hz, \(inFormat.channelCount) ch, echo cancel \(echoCancel)")
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: playFormat)
    let rate = inFormat.sampleRate
    let first = FirstFlag()
    let heard = self.heard
    input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
      _ = heard.take()
      guard let self, !self.muted, let pcm = LiveAudio.to16k(buffer, rate: rate) else {
        if first.take() { LiveLookSession.log("audio: first mic buffer couldn't be read (\(buffer.frameLength) frames)") }
        return
      }
      if first.take() { LiveLookSession.log("audio: first mic buffer \(buffer.frameLength) frames → \(pcm.count) bytes") }
      onChunk(self.blueIsAudible ? Data(count: pcm.count) : pcm)
    }
    engine.prepare()
    try engine.start()
    running = true
  }

  func play(pcm24k data: Data) {
    guard running else { return }
    let n = data.count / 2
    guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
    buf.frameLength = AVAudioFrameCount(n)
    data.withUnsafeBytes { raw in
      let src = raw.bindMemory(to: Int16.self)
      guard let dst = buf.floatChannelData?[0] else { return }
      for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) / 32_768 }
    }
    player.scheduleBuffer(buf)
    if !player.isPlaying { player.play() }
    let seconds = Double(n) / 24_000
    speakingUntil.withLock { $0 = max($0, Date()).addingTimeInterval(seconds) }
  }

  /// Blue's voice is (or was a moment ago) coming out of the speaker, with no echo cancellation.
  var blueIsAudible: Bool {
    !echoCancel && Date() < speakingUntil.withLock { $0 }.addingTimeInterval(Self.echoTail)
  }

  func stopPlayback() {
    player.stop()
    speakingUntil.withLock { $0 = Date() }
  }

  func stop() {
    guard running else { return }
    running = false
    player.stop()
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Mic buffer (float, any rate, first channel) → 16 kHz 16-bit little-endian PCM, by linear
  /// interpolation. Plain math, so it works whatever format voice processing hands us.
  static func to16k(_ buffer: AVAudioPCMBuffer, rate: Double) -> Data? {
    let n = Int(buffer.frameLength)
    guard n > 0, rate > 0 else { return nil }
    let samples: [Float]
    if let f = buffer.floatChannelData { samples = Array(UnsafeBufferPointer(start: f[0], count: n)) }
    else if let i = buffer.int16ChannelData { samples = UnsafeBufferPointer(start: i[0], count: n).map { Float($0) / 32_768 } }
    else { return nil }
    return resample(samples, from: rate)
  }

  static func resample(_ samples: [Float], from rate: Double, to target: Double = 16_000) -> Data {
    let outCount = Int(Double(samples.count) * target / rate)
    var out = [Int16](repeating: 0, count: outCount)
    let step = rate / target
    for i in 0..<outCount {
      let pos = Double(i) * step
      let j = Int(pos), frac = Float(pos - Double(j))
      let a = samples[min(j, samples.count - 1)], b = samples[min(j + 1, samples.count - 1)]
      let v = max(-1, min(1, a + (b - a) * frac))
      out[i] = Int16(v * 32_767).littleEndian
    }
    return out.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  private final class FirstFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return done }
  }
}

// MARK: - Simulator stand-in

/// A ramen menu photo drawn in code, for the simulator (no camera) and screenshots.
enum LiveLookSample {
  /// A noodle-shop menu in Japanese (yen), or a snack-bar menu in Korean (won) for a Korea trip.
  static func menu(korean: Bool = false) -> UIImage {
    let size = CGSize(width: 720, height: 1280)
    return UIGraphicsImageRenderer(size: size).image { ctx in
      UIColor(red: 0.09, green: 0.08, blue: 0.08, alpha: 1).setFill()
      ctx.fill(CGRect(origin: .zero, size: size))
      let card = CGRect(x: 90, y: 260, width: 540, height: 700)
      UIColor(red: 0.98, green: 0.95, blue: 0.88, alpha: 1).setFill()
      UIBezierPath(roundedRect: card, cornerRadius: 18).fill()
      let title: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 46, weight: .bold), .foregroundColor: UIColor.black]
      let line: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34), .foregroundColor: UIColor.black]
      let price: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34, weight: .bold), .foregroundColor: UIColor.black]
      ((korean ? "명동 분식" : "らーめん処 あおば") as NSString).draw(at: CGPoint(x: 130, y: 300), withAttributes: title)
      let items = korean
        ? [("김치찌개", "₩9,000"), ("떡볶이", "₩5,000"), ("김밥", "₩3,500"), ("순두부찌개", "₩9,500"), ("공기밥", "₩1,000")]
        : [("天然とんこつラーメン", "¥980"), ("替玉", "¥200"), ("半熟塩ゆでたまご", "¥140"), ("きくらげ", "¥120"), ("生ビール", "¥600")]
      for (i, (a, b)) in items.enumerated() {
        let y = 420 + CGFloat(i) * 100
        (a as NSString).draw(at: CGPoint(x: 130, y: y), withAttributes: line)
        (b as NSString).draw(at: CGPoint(x: 500, y: y), withAttributes: price)
      }
    }
  }
}
