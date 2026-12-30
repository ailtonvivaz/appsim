import Foundation

// A clock read can arrive between a gesture and its reply, between frames,
// or during export. Only the decorative content changes in those cases.
func checkStatusClock() throws {
    func surface(_ time: Any? = nil, visible: Bool = true, top: Int = 62,
                 idiom: String = "phone", revision: Int = 7, sequence: Int = 1) throws -> Geometry {
        var visual: JSON = ["idiom": idiom, "safeArea": ["top": top],
                            "statusBarVisible": visible, "statusBarStyle": "light"]
        visual["statusBarTime"] = time
        let fields: JSON = ["width": 402, "height": 874, "scale": 3, "revision": revision, "visual": visual]
        return try Geometry(["geometry": fields, "sequence": sequence])
    }
    func artwork(_ geometry: Geometry) -> StatusArtwork? {
        StatusArtwork(.dark, on: geometry, framed: true, enabled: true)
    }
    let legacy = try surface()
    guard legacy.statusBarTime == nil, artwork(legacy)?.time == "9:41" else { throw ViewerError.invalid }
    for time in ["0:00", "00:00", "9:05", "09:05", "10:30", "23:59"] {
        let timed = try surface(time)
        guard timed == legacy, timed.statusBarTime == time, artwork(timed)?.time == time,
              artwork(timed)?.ink == .light,
              StatusArtwork(nil, on: timed, framed: true, enabled: true) == nil,
              StatusArtwork(.dark, on: timed, framed: false, enabled: true) == nil,
              StatusArtwork(.dark, on: timed, framed: true, enabled: false) == nil
        else { throw ViewerError.invalid }
    }
    let malformed: [Any] = ["", "1:2", "010:00", "24:00", "23:60", "00:99", "29:59", "0300",
                            "-1:00", "4:00 ", "4:00\n", "0:5x", "x:00", "７:00", "0:٠١", "1：14",
                            false, 941, NSNull(), ["9:41"], String(repeating: "0", count: 2000)]
    for value in malformed {
        let timed = try surface(value)
        guard timed.statusBarTime == nil, artwork(timed) == artwork(legacy) else { throw ViewerError.invalid }
    }
    let before = try surface("23:59"), after = try surface("00:00", sequence: 2)
    let hidden = try surface("00:00", visible: false)
    guard before == after, before.isOlderObservation(than: after), !after.isOlderObservation(than: before),
          artwork(before) != artwork(after), hidden != after, artwork(hidden) == nil,
          artwork(try surface("8:15", top: 20)) == nil, artwork(try surface("8:15", idiom: "pad")) == nil,
          try surface("00:00", revision: 8) != before else { throw ViewerError.invalid }
    let subscription = Subscription()
    let epoch = subscription.inputEpoch
    let source = RecordingSource(subscription, before.pixels(scale: 3))
    subscription.finishGeometryRead(after)
    let probe = subscription.pollGeometry(requestIfDue: false)
    guard !probe.request, probe.value?.statusBarTime == "00:00", subscription.accepts(epoch),
          subscription.pollGeometry(requestIfDue: false).value == nil,
          source == RecordingSource(subscription, after.pixels(scale: 3))
    else { throw ViewerError.invalid }
    subscription.invalidate()
    subscription.finishGeometryRead(before)
    guard subscription.pollGeometry().value == nil else { throw ViewerError.invalid }
}
