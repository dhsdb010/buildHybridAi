import Foundation
import SwiftData

/// Prepare stage: turns pasted confirmation emails into Vault items and a Destination Pack.
@MainActor
enum PrepareService {
  enum Step: Int, CaseIterable, Sendable {
    case bookings, pack, places, map

    var title: String {
      switch self {
      case .bookings: "Reading your bookings"
      case .pack: "Building your phrase & safety pack"
      case .places: "Finding your places on the map"
      case .map: "Saving the offline map"
      }
    }
  }

  struct Summary {
    /// Bookings in this text: new ones plus ones already in the Vault.
    var items = 0, phrases = 0, places = 0, mapAreas = 0
    /// Of `items`, how many were already in the Vault (pasting the same email twice).
    var alreadySaved = 0
    var country: String?
    /// Set when the bookings were saved but the phrase & safety pack failed; retry with `ensurePack`.
    var packError: String?
    var mapError: String?
  }

  /// The whole set-up: bookings (cloud; throws if this fails, nothing is saved), then the pack
  /// (cloud; a failure is reported, not thrown, so the bookings stay), then places + offline map
  /// (best-effort; never fails set-up).
  static func setUp(from text: String, ai: AIService, progress: (Step) -> Void) async throws -> Summary {
    progress(.bookings)
    let (items, added) = try await saveBookings(from: text, ai: ai)
    var summary = Summary(items: items.count, alreadySaved: items.count - added)
    progress(.pack)
    let allItems = (try? ai.context.fetch(FetchDescriptor<VaultItem>())) ?? items
    do {
      let pack = try await ensurePack(for: allItems, ai: ai)
      summary.phrases = pack?.phrases.count ?? 0
      summary.country = pack?.countryName
    } catch {
      summary.packError = error.localizedDescription
    }
    // Today's exchange rate, so spending shows in your currency offline too (best effort).
    await ExpenseService.refreshRate(country: summary.country.flatMap { _ in (try? ai.context.fetch(FetchDescriptor<DestinationPack>()))?.first?.countryCode } ?? items.first?.countryCode)
    progress(.places)
    let plans = (try? ai.context.fetch(FetchDescriptor<TripPlan>())) ?? []
    await MapService.locate(items: allItems, plans: plans, context: ai.context)
    let places = (try? ai.context.fetch(FetchDescriptor<Place>())) ?? []
    summary.places = places.count
    progress(.map)
    do { summary.mapAreas = try await MapService.download(places: places, context: ai.context).count }
    catch { summary.mapError = error.localizedDescription }
    return summary
  }

  /// Reads the bookings in `text` and saves the new ones. A booking already in the Vault
  /// (same booking pasted again) is not added twice; its saved copy is returned instead.
  static func saveBookings(from text: String, ai: AIService) async throws -> (items: [VaultItem], added: Int) {
    let (extraction, _) = try await ai.generate(
      "parseBooking", kind: .prepare, prompt: Prompts.parseBooking(text),
      instructions: Prompts.parseBookingInstructions, as: BookingExtraction.self)

    var saved = (try? ai.context.fetch(FetchDescriptor<VaultItem>())) ?? []
    var items: [VaultItem] = []
    var added = 0
    for item in extraction.bookings.map(makeItem) {
      if let existing = saved.first(where: { isSameBooking($0, item) }) {
        if !items.contains(where: { $0 === existing }) { items.append(existing) }
        continue
      }
      ai.context.insert(item)
      saved.append(item)
      items.append(item)
      added += 1
    }
    try? ai.context.save()
    return (items, added)
  }

  /// Same booking: same kind, and the same confirmation code, or (without codes on both)
  /// the same title and start date. Case, spaces and dashes don't count. A round trip shares one
  /// code across both flights, so the same code with a different start date is a different leg.
  static func isSameBooking(_ a: VaultItem, _ b: VaultItem) -> Bool {
    guard a.kind == b.kind else { return false }
    func norm(_ s: String?) -> String? {
      let n = (s ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
      return n.isEmpty ? nil : n
    }
    if let ca = norm(a.confirmationCode), let cb = norm(b.confirmationCode) {
      guard ca == cb else { return false }
      if let sa = norm(a.startDate), let sb = norm(b.startDate), sa != sb { return false }
      if a.kind == "flight", let ta = norm(a.title), let tb = norm(b.title), ta != tb,
         norm(a.startDate) == nil || norm(b.startDate) == nil { return false }
      return true
    }
    guard let ta = norm(a.title), ta == norm(b.title) else { return false }
    return norm(a.startDate) == norm(b.startDate)
  }

  /// The country the pack is for: the hotel's, else the first booking's with a country.
  static func mainCountry(of items: [VaultItem]) -> VaultItem? {
    items.first { $0.kind == "hotel" && $0.countryCode != nil } ?? items.first { $0.countryCode != nil }
  }

  /// One Destination Pack for the trip's main country. Returns the saved pack if there is one,
  /// so this is also the retry when only the pack failed. Nil when no booking has a country.
  @discardableResult
  static func ensurePack(for items: [VaultItem], ai: AIService) async throws -> DestinationPack? {
    let main = mainCountry(of: items)
    guard let code = main?.countryCode else { return nil }

    let existing = try? ai.context.fetch(FetchDescriptor<DestinationPack>(predicate: #Predicate { $0.countryCode == code }))
    if let pack = existing?.first { return pack }

    let (generated, _) = try await ai.generate(
      "destinationPack", kind: .prepare,
      prompt: Prompts.destinationPack(countryCode: code, city: main?.destination ?? ""),
      instructions: Prompts.destinationPackInstructions, as: GeneratedPack.self)

    let pack = DestinationPack(
      countryCode: code, countryName: generated.countryName, languageName: generated.languageName,
      languageCode: generated.languageCode, taxiLine: generated.taxiLine)
    pack.phrases = generated.phrases.map {
      Phrase(situation: $0.situation, english: $0.english, local: $0.local, romanization: $0.romanization)
    }
    pack.scams = generated.scams
    ai.context.insert(pack)
    try? ai.context.save()
    return pack
  }

  private static func makeItem(_ b: ExtractedBooking) -> VaultItem {
    let item = VaultItem(kind: b.kind, title: b.title)
    item.confirmationCode = b.confirmationCode.nilIfEmpty
    item.startDate = b.startDate.nilIfEmpty
    item.endDate = b.endDate.nilIfEmpty
    item.checkInTime = b.checkInTime.nilIfEmpty
    item.checkOutTime = b.checkOutTime.nilIfEmpty
    item.departureTime = b.departureTime.nilIfEmpty
    item.arrivalTime = b.arrivalTime.nilIfEmpty
    item.origin = b.origin.nilIfEmpty
    item.destination = b.destination.nilIfEmpty
    item.address = b.address.nilIfEmpty
    item.addressLocal = b.addressLocal.nilIfEmpty
    item.addressLocalIsAIGenerated = b.addressLocalTranslated
    item.phone = b.phone.nilIfEmpty
    item.countryCode = b.countryCode.nilIfEmpty?.uppercased()
    return item
  }

  /// Fictional sample confirmations for demos and testing.
  static let sampleEmail = """
    From: reservations@example-hotel.test
    Subject: Your reservation is confirmed – Hotel Hoshizora Shinjuku

    Dear Guest,
    Thank you for booking with Hotel Hoshizora Shinjuku.
    Confirmation number: HSZ-48213
    Check-in: Thursday, December 3, 2026 from 15:00
    Check-out: Monday, December 7, 2026 until 11:00
    Address: 4-99-1 Nishi-Shinjuku, Shinjuku-ku, Tokyo 160-0023, Japan (fictional)
    Phone: +81 3-0000-0000

    ----------
    From: noreply@example-air.test
    Subject: E-ticket receipt – Booking reference QX7P2L

    Passenger: TRAVELER/ALEX
    Flight EA 061  San Francisco (SFO) → Tokyo Haneda (HND)
    Departs: Dec 2, 2026 11:40   Arrives: Dec 3, 2026 15:55
    """
}
