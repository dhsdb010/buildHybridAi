import Foundation
import FoundationModels

/// Live Look (Figma 12 · screens 37–41): point the camera and talk with Blue out loud.
/// Online it streams voice and ~1 camera frame a second to the Gemini Live API; offline the same
/// screen runs on the iPhone (Vision reads the text in view, Apple's model answers, iOS speaks).
/// The rules live here, free of camera and audio, so they're unit-tested.
enum LiveLook {
  /// Gemini caps a session with camera at about 2 minutes; after that Blue keeps going by voice.
  static let cameraSeconds = 120

  /// Live models, tried in order (the first one the project can open wins).
  static let models = ["gemini-3.1-flash-live-preview", "gemini-2.5-flash-native-audio-preview-09-2025"]

  /// Frames sent to Gemini: about one a second, longest side 768 px (what the Live API expects).
  static let frameInterval: Duration = .seconds(1)
  static let frameMaxSide: CGFloat = 768

  enum Mode: Equatable {
    /// Gemini Live: voice + camera in the cloud.
    case live
    /// No connection: text in view, read and answered on this iPhone.
    case onDevice
    /// Neither works (offline and no Apple Intelligence).
    case unavailable(String)
  }

  static func mode(online: Bool, deviceModel: Bool, cloudConfigured: Bool = true) -> Mode {
    if online && cloudConfigured { return .live }
    if deviceModel { return .onDevice }
    return .unavailable(online
      ? "Live needs Firebase set up, and offline answers need Apple Intelligence."
      : "Live needs internet, and offline answers need Apple Intelligence on this iPhone.")
  }

  /// Loudness of 16-bit PCM audio (root mean square of the samples).
  static func rms(_ pcm: Data) -> Double {
    pcm.withUnsafeBytes { raw -> Double in
      let v = raw.bindMemory(to: Int16.self); guard !v.isEmpty else { return 0 }
      return (v.reduce(0.0) { $0 + Double(Int16(littleEndian: $1)) * Double(Int16(littleEndian: $1)) } / Double(v.count)).squareRoot()
    }
  }

  /// Mic loudness on a 0–1 scale for the waveform. A quiet room (about 60) is 0, loud speech
  /// close to the phone (about 6,000) is 1; in between it follows the log, like the ear does.
  static func meter(rms: Double) -> Double {
    guard rms > 60 else { return 0 }
    return min(1, log10(rms / 60) / 2)
  }

  /// The Log's one-line summary of a voice answer: "“Which is cheapest?” → Kikurage, ¥120…".
  static func logNote(you: String, blue: String, limit: Int = 90) -> String {
    let b = blue.count > limit ? String(blue.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" : blue
    return you.isEmpty ? b : "“\(you)” → \(b)"
  }

  /// "2:00", "0:15".
  static func timeLabel(_ seconds: Int) -> String {
    let s = max(0, seconds)
    return "\(s / 60):" + String(format: "%02d", s % 60)
  }

  /// Text seen in the frame looks like a passport or ID card: stop sending frames.
  /// Machine-readable zones ("P<KOR…", "<<<") or ID words in a few languages.
  static func looksLikeID(_ lines: [String]) -> Bool {
    let text = lines.joined(separator: "\n").uppercased()
    if text.range(of: #"(^|\n)[PIAC][<A-Z][A-Z<]{3}"#, options: .regularExpression) != nil, text.contains("<<") { return true }
    if text.contains("<<<<") { return true }
    let words = ["PASSPORT", "PASSEPORT", "REISEPASS", "PASAPORTE", "IDENTITY CARD", "ID CARD", "DRIVER LICENSE",
                 "DRIVER'S LICENSE", "DRIVING LICENCE", "RESIDENCE CARD", "여권", "주민등록증", "旅券", "在留カード", "护照", "身份证"]
    return words.contains { text.contains($0) }
  }

  /// How Blue behaves in a Live session.
  static func instructions(city: String?, hotel: String?) -> String {
    """
    You are Blue, a friendly travel copilot. The traveler is talking to you out loud while pointing
    the phone camera at something (a menu, a sign, a ticket machine, a map). You see about one frame
    a second. Answer in short spoken sentences (one to three), in the language the traveler speaks.
    Read and translate what's in view when asked, name prices and items as written, and say where
    they are ("top left", "second line"). If they ask how to say something to staff, give the local
    phrase slowly, then what it means. If you can't see it clearly, ask them to move closer.
    Never read out passport, ID or card numbers. Don't make up opening hours or prices you can't see.
    \(city.map { "They are in \($0)." } ?? "")\(hotel.map { " Their hotel is \($0)." } ?? "")
    """
  }

  /// Vision returns each word block on its own ("きくらげ", "¥120"). Joins blocks that sit on the same
  /// row, left to right, so a dish keeps its price. Boxes are normalized, origin top-left.
  static func rows(_ blocks: [(text: String, box: CGRect)]) -> [String] {
    var rows: [[(text: String, box: CGRect)]] = []
    for b in blocks.sorted(by: { $0.box.midY < $1.box.midY }) {
      if let i = rows.indices.last, let ref = rows[i].first,
         abs(ref.box.midY - b.box.midY) < max(ref.box.height, b.box.height) * 0.6 {
        rows[i].append(b)
      } else { rows.append([b]) }
    }
    return rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "  ") }
  }

  /// Rows with a price ("きくらげ  ¥120" → ("きくらげ", 120, "¥120")), cheapest first. The small
  /// on-device model doesn't compare numbers reliably, so the app sorts them for it.
  static func prices(_ rows: [String]) -> [(item: String, value: Double, label: String)] {
    let pattern = #"([¥$€£₩]|円|USD|JPY|KRW)?\s?(\d{1,3}(?:[,.]\d{3})*(?:\.\d{1,2})?)\s?(円|원|元)?"#
    var out: [(item: String, value: Double, label: String)] = []
    for row in rows {
      guard let r = row.range(of: pattern, options: [.regularExpression, .backwards]) else { continue }
      let label = String(row[r]).trimmingCharacters(in: .whitespaces)
      guard label.rangeOfCharacter(from: CharacterSet(charactersIn: "¥$€£₩円원元")) != nil else { continue }
      let digits = label.filter { $0.isNumber || $0 == "." }
      guard let v = Double(digits.replacingOccurrences(of: ",", with: "")), v > 0 else { continue }
      let item = row.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespaces)
      guard !item.isEmpty else { continue }
      out.append((item, v, label))
    }
    return out.sorted { $0.value < $1.value }
  }

  /// The on-device prompt: what the camera reads, prices sorted, and the question.
  static func offlinePrompt(lines: [String], question: String) -> String {
    let p = prices(lines)
    return """
    Text the camera can see (read on this iPhone, top to bottom):
    \(lines.isEmpty ? "(no text found)" : lines.prefix(40).joined(separator: "\n"))
    \(p.isEmpty ? "" : "\nPrices, cheapest first:\n" + p.map { "\($0.item) \($0.label)" }.joined(separator: "\n") + "\n")
    Question: \(question)
    """
  }

  static let offlineInstructions = """
    You are Blue, a travel copilot, answering out loud with no internet. You only have the text the
    camera read; each line is one row as printed (an item and its price sit on the same line).
    Answer in one or two short English sentences. Always give the item's English name first, then the
    name as written in brackets, then its price, e.g. "Wood ear mushrooms (きくらげ), ¥120". For "cheapest" use the first line of "Prices, cheapest first"; for "most expensive" the last. If the text doesn't
    answer the question, say so briefly. No markdown.
    """
}

@Generable
struct LiveLookAnswer: Sendable {
  @Guide(description: "Blue's spoken answer, one or two short sentences, plain text.")
  var text: String
}
