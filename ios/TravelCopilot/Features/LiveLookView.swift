import AVFoundation
import SwiftData
import SwiftUI

/// Live Look (Figma 12 · screens 37–41): the camera fills the screen, you talk, Blue answers out
/// loud with captions. Gemini Live online; on this iPhone offline.
struct LiveLookView: View {
  @Environment(AIService.self) private var ai
  @Environment(\.dismiss) private var dismiss
  @Query private var packs: [DestinationPack]
  @Query private var items: [VaultItem]
  @State private var session: LiveLookSession?
  @State private var showBig = false

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let session {
        cameraLayer(session).ignoresSafeArea()
        VStack(spacing: 0) {
          topBar(session)
          Spacer(minLength: 0)
          bottom(session)
        }
      } else {
        ProgressView().tint(.white)
      }
    }
    .statusBarHidden()
    .preferredColorScheme(.dark)
    .fullScreenCover(isPresented: $showBig) { BigAnswer(text: session?.blue ?? "") }
    .task {
      let hotel = items.first { $0.kind == "hotel" }?.title
      let s = LiveLookSession(ai: ai, city: packs.first?.countryName, hotel: hotel)
      session = s
      await s.start()
      #if DEBUG
        // `-liveAsk "…"`: ask by text once the session is up (simulator checks).
        if let q = UserDefaults.standard.string(forKey: "liveAsk") {
          try? await Task.sleep(for: .seconds(3))
          await s.ask(q)
        }
      #endif
    }
    .onChange(of: ai.connectivity.isOnline) { _, online in Task { await session?.networkChanged(online: online) } }
    .onDisappear { Task { await session?.stop() } }
  }

  // MARK: Camera

  @ViewBuilder
  private func cameraLayer(_ s: LiveLookSession) -> some View {
    GeometryReader { geo in
      ZStack {
        if let still = s.stillFrame {
          Image(uiImage: still).resizable().scaledToFill().frame(width: geo.size.width, height: geo.size.height).clipped()
        } else {
          CameraPreview(session: s.camera.session)
        }
        // Offline: what Vision read, outlined (the frame is 9:16, shown aspect-fill).
        if s.mode == .onDevice {
          ForEach(Array(s.boxes.enumerated()), id: \.offset) { _, b in
            let r = Self.fill(b, in: geo.size, aspect: 9.0 / 16.0)
            RoundedRectangle(cornerRadius: 6).strokeBorder(MTA.onTrack, lineWidth: 2.5)
              .frame(width: r.width + 8, height: r.height + 8).position(x: r.midX, y: r.midY)
          }
        }
      }
    }
    .accessibilityHidden(true)
  }

  /// Maps a normalized box in a frame of `aspect` (w/h) onto a view filled aspect-fill.
  static func fill(_ b: CGRect, in size: CGSize, aspect: CGFloat) -> CGRect {
    let viewAspect = size.width / size.height
    var w = size.width, h = size.height, x0: CGFloat = 0, y0: CGFloat = 0
    if viewAspect > aspect { h = size.width / aspect; y0 = (size.height - h) / 2 } else { w = size.height * aspect; x0 = (size.width - w) / 2 }
    return CGRect(x: x0 + b.minX * w, y: y0 + b.minY * h, width: b.width * w, height: b.height * h)
  }

  // MARK: Top

  private func topBar(_ s: LiveLookSession) -> some View {
    HStack(spacing: 10) {
      Button { Task { await s.stop(); dismiss() } } label: {
        Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(.white)
          .frame(width: 44, height: 44).background(.black.opacity(0.55), in: .circle)
      }
      .accessibilityLabel("End Live")
      modeTag(s)
      Spacer(minLength: 0)
      if s.mode == .live {
        Text(s.cameraTimeUp ? "VOICE" : LiveLook.timeLabel(s.secondsLeft))
          .mta(.label).monospacedDigit().foregroundStyle(.white)
          .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.55), in: .capsule)
          .accessibilityLabel(s.cameraTimeUp ? "Camera time is up, voice only" : "\(s.secondsLeft) seconds of camera left")
      }
    }
    .padding(.horizontal, 20).padding(.top, 8)
  }

  @ViewBuilder
  private func modeTag(_ s: LiveLookSession) -> some View {
    let (text, bg, fg): (String, Color, Color) = s.cameraPaused ? ("CAMERA PAUSED", MTA.notice, MTA.onNotice)
      : s.mode == .live ? ("LIVE · GEMINI", MTA.accent, .white)
      : s.mode == .onDevice ? (ai.connectivity.isOnline ? "ON THIS IPHONE" : "ON-DEVICE · OFFLINE", MTA.onTrack, .white)
      : ("UNAVAILABLE", MTA.obstacle, .white)
    Text(text).mta(.label).foregroundStyle(fg)
      .padding(.horizontal, 12).padding(.vertical, 6).background(bg, in: .capsule)
  }

  // MARK: Bottom

  private func bottom(_ s: LiveLookSession) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if let n = s.notice {
        Text(n).mta(.body2).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 12).padding(.vertical, 8).background(.black.opacity(0.6), in: .rect(cornerRadius: 12))
      }
      if !s.you.isEmpty { caption("You", s.you, blue: false) }
      if !s.blue.isEmpty { caption("Blue", s.blue, blue: true) }
      controls(s)
      Text(hint(s)).mta(.body2).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 20).padding(.top, 40).padding(.bottom, 12)
    .background(LinearGradient(colors: [.black.opacity(0.4), .black.opacity(0.82), .black.opacity(0.94)], startPoint: .top, endPoint: .bottom))
  }

  private func caption(_ who: String, _ text: String, blue: Bool) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(who.uppercased()).mta(.label).foregroundStyle(blue ? MTA.accent : .white.opacity(0.6))
      Text(text).mta(blue ? .subheadNormal : .body1).fontWeight(blue ? .semibold : .regular).foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private func controls(_ s: LiveLookSession) -> some View {
    HStack(spacing: 36) {
      round(s.muted ? "mic.slash.fill" : "mic.fill", label: s.muted ? "Unmute" : "Mute") { s.toggleMute() }
        .opacity(s.mode == .live ? 1 : 0.4).disabled(s.mode != .live)
      Button {
        Task { await s.tapBlue() }
      } label: {
        ZStack {
          Circle().fill(MTA.accent).frame(width: 76, height: 76)
          orbIcon(s)
        }
      }
      .buttonStyle(.plain)
      .accessibilityLabel(s.mode == .onDevice ? "Ask Blue" : s.mode == .live ? (s.phase == .speaking ? "Stop Blue" : s.muted ? "Resume listening" : "Pause listening") : "Try again")
      round("text.magnifyingglass", label: "Show Blue's answer big") { showBig = true }
        .opacity(s.blue.isEmpty ? 0.4 : 1).disabled(s.blue.isEmpty)
    }
    .frame(maxWidth: .infinity)
  }

  @ViewBuilder
  private func orbIcon(_ s: LiveLookSession) -> some View {
    switch s.phase {
    case .thinking, .starting: ProgressView().tint(.white)
    case .speaking: Image(systemName: "waveform").font(.system(size: 30, weight: .semibold)).foregroundStyle(.white).symbolEffect(.variableColor.iterative)
    case .ended: Image(systemName: "arrow.clockwise").font(.system(size: 28, weight: .semibold)).foregroundStyle(.white)
    default:
      if s.mode == .live && !s.muted { LevelBars(level: s.level) }
      else { Image(systemName: s.mode == .onDevice ? "mic.fill" : "mic.slash.fill").font(.system(size: 28, weight: .semibold)).foregroundStyle(.white) }
    }
  }

  private func round(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(.white)
        .frame(width: 56, height: 56).background(.white.opacity(0.2), in: .circle)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  private func hint(_ s: LiveLookSession) -> String {
    switch s.mode {
    case .live:
      if s.cameraTimeUp { return "Camera time's up. Keep talking: Blue still answers by voice." }
      if s.muted { return "Paused. Tap Blue to listen again." }
      return s.phase == .speaking ? "Tap Blue to interrupt. Answers are saved to the chat." : "Talk any time. Blue sees about one frame a second."
    case .onDevice: return "Tap Blue and ask. Blue reads the text in view on this iPhone."
    case .unavailable: return "Tap Blue to try again."
    }
  }
}

/// Blue's button while listening: five bars that move with your voice.
private struct LevelBars: View {
  let level: Double
  private let shape: [Double] = [0.45, 0.8, 1, 0.7, 0.5]
  var body: some View {
    HStack(spacing: 4) {
      ForEach(shape.indices, id: \.self) { i in
        Capsule().fill(.white).frame(width: 5, height: 6 + 28 * shape[i] * level)
      }
    }
    .frame(height: 36)
    .animation(.easeOut(duration: 0.12), value: level)
  }
}

/// The camera feed.
private struct CameraPreview: UIViewRepresentable {
  let session: AVCaptureSession
  func makeUIView(context: Context) -> PreviewView {
    let v = PreviewView(); v.preview.session = session; v.preview.videoGravity = .resizeAspectFill; return v
  }
  func updateUIView(_ uiView: PreviewView, context: Context) {}
  final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
  }
}

/// Blue's answer, big, to show someone (staff, a driver).
private struct BigAnswer: View {
  let text: String
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    ZStack(alignment: .topLeading) {
      Color.black.ignoresSafeArea()
      ScrollView {
        Text(text).font(.system(size: 40, weight: .bold)).foregroundStyle(.white)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 70).padding(.horizontal, 24)
      }
      Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).font(.title2).foregroundStyle(.white)
        .frame(width: 44, height: 44).padding(.leading, 16).padding(.top, 8)
    }
  }
}
