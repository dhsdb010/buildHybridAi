import CoreLocation
import MapKit
import Foundation
import Testing
@testable import TravelCopilot

@Suite struct HandleTests {
  @Test func normalizes() {
    #expect(Handle.normalize(" @Alex_K ") == "alex_k")
  }

  @Test func rules() {
    #expect(Handle.isValid("alex_k"))
    #expect(Handle.problem("ab") == .tooShort)
    #expect(Handle.problem(String(repeating: "a", count: 21)) == .tooLong)
    #expect(Handle.problem("alex.k") == .badCharacters)
    #expect(Handle.problem("민아친구") == .badCharacters)
    #expect(Handle.problem("blue") == .reserved)
  }

  @Test func suggestion() {
    #expect(Handle.suggestion(name: "Alex Kim") == "alex_kim")
    #expect(Handle.suggestion(name: "José") == "jose")
    #expect(Handle.suggestion(name: "Al") == "")
  }
}

@Suite struct InviteCodeTests {
  @Test func makesValidCodes() {
    for _ in 0..<50 {
      let c = InviteCode.make()
      #expect(c.count == 8)
      #expect(InviteCode.parse(c) == c)
      #expect(!c.contains("0") && !c.contains("O") && !c.contains("1") && !c.contains("I"))
    }
  }

  @Test func parsesCodesAndLinks() {
    #expect(InviteCode.parse("k7q4 mz2h") == "K7Q4MZ2H")
    #expect(InviteCode.parse("K7Q4-MZ2H") == "K7Q4MZ2H")
    #expect(InviteCode.parse("https://demo-app.web.app/i/K7Q4MZ2H") == "K7Q4MZ2H")
    #expect(InviteCode.parse("travelcopilot://i/K7Q4MZ2H") == "K7Q4MZ2H")
    #expect(InviteCode.parse("https://example.com/other/K7Q4MZ2H") == nil)
    #expect(InviteCode.parse("K7Q4MZ2") == nil)       // too short
    #expect(InviteCode.parse("K7Q4MZ20") == nil)      // 0 isn't in the alphabet
  }

  @Test func links() {
    #expect(InviteCode.link("K7Q4MZ2H", projectID: "demo-app").absoluteString == "https://demo-app.web.app/i/K7Q4MZ2H")
    #expect(InviteCode.link("K7Q4MZ2H", projectID: nil).absoluteString == "travelcopilot://i/K7Q4MZ2H")
    #expect(InviteCode.display("K7Q4MZ2H") == "K7Q4 MZ2H")
  }

  @Test func expiry() {
    let now = Date()
    #expect(!InviteCode.isExpired(createdAt: now.addingTimeInterval(-6 * 86400), now: now))
    #expect(InviteCode.isExpired(createdAt: now.addingTimeInterval(-8 * 86400), now: now))
  }
}

@Suite struct MessageFilterTests {
  @Test func masksAndCaps() {
    #expect(MessageFilter.clean("TeamLab on Friday?") == "TeamLab on Friday?")
    #expect(!MessageFilter.clean("this is shit").lowercased().contains("shit"))
    #expect(MessageFilter.clean(String(repeating: "a", count: 3000)).count == MessageFilter.maxLength)
  }
}

@Suite struct TripRoomTests {
  @Test func membersText() {
    let r = TripRoom(id: "r", name: "Tokyo trip", owner: "me",
                     members: [.init(id: "me", name: "Alex", handle: "alex_k", role: .owner),
                               .init(id: "m", name: "Mina", handle: "mina", role: .editor)],
                     tripTitle: nil, friendsCanEdit: true, createdAt: Date())
    #expect(r.membersText(me: "me") == "You, Mina")
    #expect(r.member("m")?.role.title == "Can edit")
  }

  @MainActor @Test func inviteLinkOpensChats() {
    let router = AppRouter()
    #expect(router.open(URL(string: "travelcopilot://i/K7Q4MZ2H")!))
    #expect(router.inviteCode?.code == "K7Q4MZ2H" && router.showChats)
  }
}

@Suite struct BlueInRoomTests {
  @Test func mentions() {
    #expect(BlueInRoom.mentions("@blue can you suggest for our trip plan?"))
    #expect(BlueInRoom.mentions("Hey @Blue, what's good on Friday?"))
    #expect(!BlueInRoom.mentions("I love the blue lagoon"))
    #expect(!BlueInRoom.mentions("mail me at me@blue.com"))
    #expect(!BlueInRoom.mentions("@bluebird is my ID"))
  }

  @Test func questionDropsTheMention() {
    #expect(BlueInRoom.question("@blue can you suggest for our trip plan?") == "can you suggest for our trip plan?")
    #expect(BlueInRoom.question("@Blue, rain plan?") == "rain plan?")
  }

  @Test func promptUsesOnlyTheRoom() {
    let room = TripRoom(id: "r", name: "Seoul trip", owner: "me",
                        members: [.init(id: "me", name: "Alex", handle: "alex_k", role: .owner),
                                  .init(id: "j", name: "Jun", handle: "jun_t", role: .editor)],
                        tripTitle: "Seoul · Mar 3–7", friendsCanEdit: true, createdAt: Date())
    let msgs = [RoomMessage(id: "1", author: "me", authorName: "Alex", text: "Alex made this room", sentAt: nil, kind: .system, pending: false),
                RoomMessage(id: "2", author: "j", authorName: "Jun", text: "Hi everyone!", sentAt: nil, kind: .text, pending: false)]
    let p = BlueInRoom.prompt(room: room, messages: msgs, question: "what should we do first?", asker: "Alex")
    #expect(p.contains("Room: Seoul trip · trip: Seoul · Mar 3–7"))
    #expect(p.contains("Jun: Hi everyone!"))
    #expect(!p.contains("made this room"))            // system lines aren't sent
    #expect(p.contains("Question from Alex: what should we do first?"))
  }
}

@Suite struct MentionsTests {
  let room = TripRoom(id: "r", name: "Tokyo trip", owner: "me",
                      members: [.init(id: "me", name: "Alex", handle: "alex_k", role: .owner),
                                .init(id: "m", name: "Mina Park", handle: "mina", role: .editor),
                                .init(id: "j", name: "Jun", handle: "jun_t", role: .editor)],
                      tripTitle: nil, friendsCanEdit: true, createdAt: Date())

  @Test func activeQuery() {
    #expect(Mentions.activeQuery(in: "Saturday works. @") == "")
    #expect(Mentions.activeQuery(in: "Saturday works. @Mi") == "mi")
    #expect(Mentions.activeQuery(in: "@") == "")
    #expect(Mentions.activeQuery(in: "mail a@b") == nil)          // not a word start
    #expect(Mentions.activeQuery(in: "@mina hi") == nil)          // finished, then more text
    #expect(Mentions.activeQuery(in: "no mention") == nil)
  }

  @Test func suggestionsBlueFirstThenRoomOnly() {
    let all = Mentions.suggestions(query: "", room: room, me: "me")
    #expect(all.map(\.title) == ["Blue", "Mina Park", "Jun"])     // never yourself
    #expect(Mentions.suggestions(query: "mi", room: room, me: "me").map(\.title) == ["Mina Park"])
    #expect(Mentions.suggestions(query: "b", room: room, me: "me").map(\.title) == ["Blue"])
    #expect(Mentions.suggestions(query: "jun_", room: room, me: "me").map(\.title) == ["Jun"])   // by @ID too
    #expect(Mentions.suggestions(query: "ken", room: room, me: "me").isEmpty)
  }

  @Test func insertReplacesTheTypedWord() {
    let mina = Mentions.suggestions(query: "mi", room: room, me: "me")[0]
    #expect(Mentions.insert(mina, into: "Saturday works. @mi") == "Saturday works. @Mina ")
    let blue = Mentions.suggestions(query: "", room: room, me: "me")[0]
    #expect(Mentions.insert(blue, into: "@") == "@Blue ")
  }

  @Test func boldOnlyKnownMentions() {
    let text = "Saturday works. @Mina @Blue is it open? mail a@b.com @ken"
    let words = Mentions.ranges(in: text, room: room).map { String(text[$0]) }
    #expect(words == ["@Mina", "@Blue"])
  }
}

@Suite struct SharedPlanTests {
  let cal = TripTimeline.calendar
  func at(_ day: Int, _ hour: Int) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
  }
  func stop(_ day: Int, _ hour: Int, _ title: String) -> SharedStop {
    SharedStop(id: title, date: at(day, hour), title: title, detail: "", kind: "See", addedBy: "me", addedByName: "Alex")
  }

  @Test func summaryAndDays() {
    let stops = [stop(3, 10, "teamLab"), stop(2, 18, "Shibuya Sky"), stop(3, 13, "Toyosu"), stop(7, 11, "Shopping")]
    #expect(SharedPlan.days(stops).count == 3)
    #expect(SharedPlan.summary(stops) == "Dec 2–7 · 3 days · 4 stops")
    #expect(SharedPlan.stops(on: at(3, 0), stops).map(\.title) == ["teamLab", "Toyosu"])
    #expect(SharedPlan.summary([]) == "No stops yet")
  }

  @MainActor @Test func plannerOutlineBecomesStops() {
    let brief = PlanBrief(start: at(2, 0), end: at(4, 0))
    let outline = [DayIdea(title: "Arrive · Shibuya", area: "Shibuya"), DayIdea(title: "Art day", area: "Roppongi"),
                   DayIdea(title: "Fly home", area: "Haneda")]
    let drafts = PlanService.sharedStops(brief: brief, outline: outline, hotel: nil, kept: [])
    #expect(drafts.map(\.title) == ["Arrive · Shibuya", "Art day", "Fly home"])
    #expect(cal.component(.hour, from: drafts[0].date) == 9)
    #expect(cal.component(.day, from: drafts[2].date) == 4)
  }

  @Test @MainActor func daysWithStopsGetNoMadeUpThemeStop() {
    let brief = PlanBrief(start: at(2, 0), end: at(3, 0))
    let outline = [DayIdea(title: "Arrive · Nakasu", area: "Nakasu"), DayIdea(title: "Canals", area: "Hakata")]
    let hotel = PlanPlace(kind: .hotel, name: "Toho Hotel", area: "Nakasu", why: "", mapsURL: nil, placeID: nil)
    let drafts = PlanService.sharedStops(brief: brief, outline: outline, hotel: hotel, kept: [])
    // Day 1 has the hotel, so its theme isn't added as a fake 09:00 stop; Day 2 keeps its theme as an idea.
    #expect(drafts.map(\.title) == ["Toho Hotel", "Canals"])
    #expect(drafts[1].kind == "Idea")
  }

  @Test func blueSeesTheSharedPlan() {
    let room = TripRoom(id: "r", name: "Tokyo trip", owner: "me", members: [.init(id: "me", name: "Alex", handle: "alex_k", role: .owner)],
                        tripTitle: nil, friendsCanEdit: true, createdAt: Date())
    let p = BlueInRoom.prompt(room: room, messages: [], question: "swap Dec 3?", asker: "Alex", plan: [stop(3, 10, "teamLab")])
    #expect(p.contains("Shared plan:"))
    #expect(p.contains("teamLab (See)"))
  }
}

@Suite("Add a stop search") @MainActor
struct AddStopSearchTests {
  @Test func categoriesBecomeKindsAndIcons() {
    #expect(DayStops.style(.cafe) == ("cup.and.saucer", "Food", "Café"))
    #expect(DayStops.style(.hotel).kind == "Stay")
    #expect(DayStops.style(.landmark).label == "Landmark")
    #expect(DayStops.style(nil) == ("mappin", "Stop", "Place"))
  }

  @Test func distanceReadsLikeMaps() {
    let a = CLLocationCoordinate2D(latitude: 35.6586, longitude: 139.7454)   // Tokyo Tower
    #expect(DayStops.distance(nil, a) == nil)
    #expect(DayStops.distance(a, CLLocationCoordinate2D(latitude: 35.6616, longitude: 139.7454))?.hasSuffix(" m") == true)
    #expect(DayStops.distance(a, CLLocationCoordinate2D(latitude: 35.6595, longitude: 139.7005)) == "4.1 km")
  }
}

@Suite("Live Look") @MainActor
struct LiveLookTests {
  @Test func picksLiveOnlineAndThePhoneOffline() {
    #expect(LiveLook.mode(online: true, deviceModel: true) == .live)
    #expect(LiveLook.mode(online: true, deviceModel: false) == .live)
    #expect(LiveLook.mode(online: false, deviceModel: true) == .onDevice)
    if case .unavailable = LiveLook.mode(online: false, deviceModel: false) {} else { Issue.record("expected unavailable") }
    #expect(LiveLook.mode(online: true, deviceModel: true, cloudConfigured: false) == .onDevice)
  }

  @Test func spotsIDsButNotMenus() {
    #expect(LiveLook.looksLikeID(["PASSPORT", "REPUBLIC OF KOREA"]))
    #expect(LiveLook.looksLikeID(["P<KORHONG<<GILDONG<<<<<<<<<<<<<<<<<<<<<<<", "M123456781KOR8001019M3001018<<<<<<<<<<<<<<02"]))
    #expect(LiveLook.looksLikeID(["旅券 JAPAN"]))
    #expect(LiveLook.looksLikeID(["대한민국 여권"]))
    #expect(!LiveLook.looksLikeID(["らーめん処 一蘭", "天然とんこつラーメン ¥980", "替玉 ¥200"]))
    #expect(!LiveLook.looksLikeID(["Platform 3", "Departures 14:20"]))
  }

  @Test func timerReadsLikeAClock() {
    #expect(LiveLook.timeLabel(120) == "2:00")
    #expect(LiveLook.timeLabel(75) == "1:15")
    #expect(LiveLook.timeLabel(5) == "0:05")
    #expect(LiveLook.timeLabel(-3) == "0:00")
  }

  @Test func offlinePromptCarriesTheTextAndQuestion() {
    let p = LiveLook.offlinePrompt(lines: ["替玉 ¥200", "生ビール ¥600"], question: "What's cheapest?")
    #expect(p.contains("替玉 ¥200"))
    #expect(p.contains("Question: What's cheapest?"))
    #expect(LiveLook.offlinePrompt(lines: [], question: "Hi").contains("(no text found)"))
    #expect(LiveLook.instructions(city: "Japan", hotel: "Hotel Hoshizora").contains("Hotel Hoshizora"))
  }

  @Test func joinsADishWithItsPrice() {
    let blocks: [(text: String, box: CGRect)] = [
      ("¥120", CGRect(x: 0.7, y: 0.60, width: 0.15, height: 0.04)),
      ("きくらげ", CGRect(x: 0.1, y: 0.605, width: 0.3, height: 0.04)),
      ("替玉", CGRect(x: 0.1, y: 0.40, width: 0.2, height: 0.04)),
      ("¥200", CGRect(x: 0.7, y: 0.398, width: 0.15, height: 0.04)),
    ]
    #expect(LiveLook.rows(blocks) == ["替玉  ¥200", "きくらげ  ¥120"])
  }

  @Test func sortsPricesForTheSmallModel() {
    let p = LiveLook.prices(["らーめん処 一蘭", "天然とんこつラーメン  ¥980", "きくらげ  ¥120", "生ビール  ¥600", "Coffee  $3.50", "Tteokbokki 4,500원"])
    #expect(p.map(\.item) == ["Coffee", "きくらげ", "生ビール", "天然とんこつラーメン", "Tteokbokki"])
    #expect(p.first?.label == "$3.50")
    let prompt = LiveLook.offlinePrompt(lines: ["生ビール  ¥600", "きくらげ  ¥120"], question: "cheapest?")
    #expect(prompt.contains("Prices, cheapest first:\nきくらげ ¥120\n生ビール ¥600"))
  }

  @Test func boxesMapOntoAFilledScreen() {
    // A 9:16 frame on a 9:16 screen maps straight through.
    let r = LiveLookView.fill(CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.1), in: CGSize(width: 360, height: 640), aspect: 9.0 / 16.0)
    #expect(abs(r.minX - 180) < 0.5 && abs(r.minY - 160) < 0.5 && abs(r.width - 90) < 0.5)
  }
}

@Suite("Live audio")
struct LiveAudioTests {
  @Test func resamples48kTo16k() {
    let one = [Float](repeating: 0.5, count: 4800)   // 0.1 s at 48 kHz
    let data = LiveAudio.resample(one, from: 48_000)
    #expect(data.count == 1600 * 2)                    // 0.1 s at 16 kHz, 2 bytes a sample
    let first = data.withUnsafeBytes { $0.load(as: Int16.self) }
    #expect(abs(Int(Int16(littleEndian: first)) - 16_383) <= 1)
  }
}

@Suite("Live Look mic meter")
struct LiveLookMeterTests {
  @Test func quietRoomIsZeroAndLoudSpeechIsFull() {
    #expect(LiveLook.meter(rms: 40) == 0)
    #expect(LiveLook.meter(rms: 6_000) == 1)
    #expect(LiveLook.meter(rms: 20_000) == 1)
    let mid = LiveLook.meter(rms: 600)
    #expect(mid > 0.4 && mid < 0.6)
  }

  @Test func rmsOfSilenceAndOfATone() {
    #expect(LiveLook.rms(Data(count: 3200)) == 0)
    var samples = [Int16](repeating: 0, count: 1600)
    for i in samples.indices { samples[i] = i.isMultiple(of: 2) ? 1000 : -1000 }
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    #expect(abs(LiveLook.rms(data) - 1000) < 0.5)
  }
}

@Suite("Live Look log")
struct LiveLookLogTests {
  @Test func noteQuotesTheQuestionAndShortensTheAnswer() {
    #expect(LiveLook.logNote(you: "Which is cheapest?", blue: "Kikurage, ¥120.") == "“Which is cheapest?” → Kikurage, ¥120.")
    let long = String(repeating: "a", count: 200)
    #expect(LiveLook.logNote(you: "", blue: long).count == 91)
  }
}

@Suite("Say button letter")
@MainActor
struct SayGlyphTests {
  @Test func followsTheTripLanguage() {
    #expect(AskView.sayGlyph("Japanese") == "あ")
    #expect(AskView.sayGlyph("Korean") == "가")
    #expect(AskView.sayGlyph("French") == "Aa")
  }
}

@Suite("Day stops shape")
@MainActor
struct DayShapeTests {
  @Test func arrivalAndDepartureDaysAreShort() {
    #expect(DayStops.shape(day: 0, days: 5).contains("arrival"))
    #expect(DayStops.shape(day: 4, days: 5).contains("departure"))
    #expect(DayStops.shape(day: 2, days: 5).contains("4 stops"))
    #expect(DayStops.shape(day: 0, days: 1).contains("4 stops"))
  }
}

@Suite("Translation glossary")
struct TranslationGlossaryTests {
  @Test func medicineWordsComeFromTheCheckedTable() {
    let g = EmergencyText.glossary(for: "At the pharmacy: I'm allergic to penicillin and peanuts", languageCode: "ja")
    #expect(g.map(\.local) == ["ピーナッツ", "ペニシリン"])
    #expect(EmergencyText.glossary(for: "Where is the other exit?", languageCode: "ja").isEmpty)
    #expect(EmergencyText.glossary(for: "I take aspirin", languageCode: "fr").isEmpty)
  }

  @Test func instructionsListTheWords() {
    let s = Prompts.translateInstructions(to: "Japanese", from: "English",
                                          context: .init(glossary: [("Penicillin", "ペニシリン")]))
    #expect(s.contains("Penicillin = ペニシリン"))
  }
}

@Suite("Booking card dates")
struct BookingDateLabelTests {
  @Test func isoDayReadsLikeACalendar() {
    #expect(TripTimeline.dayLabel("2026-12-10") == "Thu, Dec 10")
    #expect(TripTimeline.dayLabel("Dec 10") == "Dec 10")
  }
}

@Suite("Pronunciation line")
struct SmallTsuTests {
  @Test func smallTsuDoublesTheConsonant() {
    #expect(Romanizer.readable("watashi o hoteru ni tsure te i~tsu te kudasai") == "Watashi o hoteru ni tsurete itte kudasai")
  }
  @Test func deFormAndNode() {
    #expect(Romanizer.readable("isoi de i masu no de, hoteru made tsure te i~tsu te kudasai") == "Isoide imasu node, hoteru made tsurete itte kudasai")
    #expect(Romanizer.readable("eki de ma~tsu te i masu") == "Eki de matte imasu")
  }
}

@Suite("Log wording")
@MainActor
struct LogWordingTests {
  @Test func stageAndNetworkReadPlainly() {
    #expect(LogRow.kindName("catchUp") == "Catch-up")
    #expect(LogRow.networkName("wifi") == "Wi-Fi")
    #expect(LogRow.networkName("cellular 💸") == "Mobile data · metered")
  }
}

@Suite("Count labels")
struct CountLabelTests {
  @Test func singularWhenOne() {
    #expect(TripSummary.noun(1, "Places") == "Place")
    #expect(TripSummary.noun(1, "Places visited") == "Place visited")
    #expect(TripSummary.noun(1, "Expenses · $12") == "Expense · $12")
    #expect(TripSummary.noun(2, "Places") == "Places")
    #expect(TripSummary.noun(0, "Days") == "Days")
    #expect(TripSummary.noun(1, "Better") == "Better")
  }
}

@Suite("Show where I am")
struct MapLocateTests {
  let shinjuku = MapLocate.Area(centerLat: 35.69, centerLon: 139.70, spanLat: 0.05, spanLon: 0.06)
  let inTokyo = CLLocation(latitude: 35.692, longitude: 139.701)
  let inOhio = CLLocation(latitude: 39.96, longitude: -83.0)

  @Test func asksForPermissionFirst() {
    #expect(MapLocate.action(status: .notDetermined, here: nil, offline: false, areas: [shinjuku]) == .askPermission)
  }
  @Test func deniedPointsToSettings() {
    #expect(MapLocate.action(status: .denied, here: nil, offline: true, areas: [shinjuku]) == .openSettings)
  }
  @Test func allowedButNoFixWaits() {
    #expect(MapLocate.action(status: .authorizedWhenInUse, here: nil, offline: false, areas: []) == .waiting)
  }
  @Test func liveMapMovesToYou() {
    #expect(MapLocate.action(status: .authorizedWhenInUse, here: inOhio, offline: false, areas: [shinjuku]) == .live)
  }
  @Test func offlineInsideSavedMap() {
    #expect(MapLocate.action(status: .authorizedWhenInUse, here: inTokyo, offline: true, areas: [shinjuku]) == .savedArea(0))
  }
  @Test func offlineFarFromSavedMapSaysHowFar() {
    guard case .outsideSaved(let km) = MapLocate.action(status: .authorizedWhenInUse, here: inOhio, offline: true, areas: [shinjuku])
    else { Issue.record("expected outsideSaved"); return }
    #expect(km > 10_000 && km < 11_000)
  }
}
