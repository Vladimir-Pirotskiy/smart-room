import Foundation
import SwiftUI

/// Which group of controls a light card is showing.
enum LightPanel: Hashable {
    case white, color, scenes
}

/// Discovers WiZ and Yeelight lights on the local network, mirrors their state and sends commands.
/// Commands are queued in WiZ's parameter vocabulary; `YeelightCodec` translates them for Yeelight lights.
/// All access happens on the main thread.
final class LightStore: ObservableObject {
    @Published private(set) var lights: [Light] = []
    @Published private(set) var names: [String: String] = [:]
    @Published private(set) var now = Date()
    @Published private(set) var networkAvailable = true

    /// Rename dialog state. Kept here rather than in view-local @State: the @State macro plugin
    /// ships only with full Xcode, and this project must build with the Command Line Tools alone.
    @Published var renamingMac: String?
    @Published var renameDraft = ""

    /// A tab the user opened on a card without choosing anything in it yet. Cleared as soon as the
    /// lamp's mode changes, so the card otherwise always shows the controls for the active mode.
    @Published private var peekedPanels: [String: LightPanel] = [:]

    private let transport: WizTransport?
    private let yeelight = YeelightTransport()
    private let studio = StudioTransport()
    /// True while the app waits for a press on a studio light's remote, to learn it.
    @Published private(set) var learningRemote = false
    private var learningEnd: DispatchWorkItem?
    /// White scenes running on studio lights: which, since when, and the white the light had.
    private var whiteScenes: [String: (id: Int, started: Date, base: Int)] = [:]
    /// The last levels a white scene or the beat sent each studio light, to skip changes too small to see.
    private var studioShown: [String: (cold: UInt8, warm: UInt8)] = [:]
    /// Candle flicker: where it is and where it is heading, 0...1.
    private var candle: [String: (value: Double, target: Double)] = [:]
    /// What each Yeelight lamp last reported about itself, by property name.
    private var yeelightState: [String: [String: String]] = [:]
    /// The last colour sent to each Yeelight lamp, to read it back exactly: softness is mixed into
    /// the colour these lamps get, and un-mixing a reported colour is only approximate.
    private var yeelightSentColor: [String: (rgb: Int, hue: RGB, softness: Int)] = [:]
    private static let yeelightCommandID = 1
    private static let yeelightPropsID = 2
    private var pollTimer: Timer?
    private var flushTimer: Timer?
    private var flowTimer: Timer?

    /// Flows this app is currently animating: which flow each light runs, and which place it has
    /// among the lights sharing it (see `LightFlow.color(at:place:)`).
    private var flowRuns: [String: (id: String, place: Int)] = [:]
    /// One clock per running flow, shared by its lights so they keep their distance from each other.
    /// `position` is how many hues the flow has travelled; it advances while any of its lamps is lit.
    private var flowClocks: [String: (position: Double, lastTick: Date)] = [:]
    /// Speed the user chose for each flow, percent of normal. Per flow, not per light: lights in
    /// one flow have to move at one speed to stay together.
    @Published private var flowSpeed: [String: Int] = [:]
    /// When each Yeelight lamp was last given a flow step.
    private var lastFlowStep: [String: Date] = [:]
    /// How far apart the flow steps for a Yeelight lamp are; it glides for this long between them.
    private static let lampStepInterval: TimeInterval = 2
    /// The softness the user last chose for each light. Swatches and flows start from it, so colours
    /// come out pastel by default even when the lamp was left on a vivid colour by another app.
    @Published private var softnessChoice: [String: Int] = [:]
    /// Held while a flow runs so App Nap doesn't stall the animation when the window is closed.
    private var flowActivity: NSObjectProtocol?

    /// Parameters waiting to be sent, coalesced per light so slider drags don't flood the lamp.
    private var pending: [String: [String: Any]] = [:]
    /// Last command sent to each light, kept until the lamp acknowledges it.
    private var inflight: [String: (params: [String: Any], sentAt: Date, attempts: Int)] = [:]
    /// While the user is adjusting a light, polled state is ignored so controls don't jump back.
    private var localChangeAt: [String: Date] = [:]

    private static let namesKey = "lightNames"
    private static let knownKey = "knownLights"
    private static let flowsKey = "activeFlows"
    private static let softnessKey = "softness"
    private static let flowSpeedKey = "flowSpeedByFlow"
    private static let flowStep: TimeInterval = 0.25

    init() {
        transport = WizTransport()
        networkAvailable = transport != nil
        names = UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        restoreKnownLights()

        transport?.onMessage = { [weak self] ip, message in
            self?.handle(ip: ip, message: message)
        }
        yeelight.onAdvert = { [weak self] ip, headers in
            self?.handleYeelightAdvert(ip: ip, headers: headers)
        }
        yeelight.onMessage = { [weak self] key, message in
            self?.handleYeelight(key: key, message: message)
        }
        yeelight.onLink = { [weak self] key, isOpen in
            // Search replies don't say whether a flow is running; ask once per connection.
            if isOpen { _ = self?.yeelight.send(key, [(Self.yeelightPropsID, "get_prop", YeelightCodec.stateProps)]) }
        }

        studio.onReady = { [weak self] ready in
            guard let self, ready else { return }
            for light in self.lights where light.kind == .studio { self.update(light.mac) { $0.lastSeen = Date() } }
        }
        studio.onPress = { [weak self] press in self?.handleRemote(press) }
        if lights.contains(where: { $0.kind == .studio }) { studio.start() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.studio.stop()
        }

        let poll = Timer(timeInterval: 4, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(poll, forMode: .common)
        pollTimer = poll

        // .common mode keeps commands flowing while a slider is being dragged.
        let flush = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.flush() }
        RunLoop.main.add(flush, forMode: .common)
        flushTimer = flush

        let flow = Timer(timeInterval: Self.flowStep, repeats: true) { [weak self] _ in self?.tickFlows() }
        RunLoop.main.add(flow, forMode: .common)
        flowTimer = flow

        poll.fire()
    }

    // MARK: - Queries

    func name(for light: Light) -> String {
        names[light.mac] ?? light.defaultName
    }

    func isOnline(_ light: Light) -> Bool {
        light.isOnline(now: now)
    }

    var onlineLights: [Light] { lights.filter { isOnline($0) } }
    var anyOn: Bool { onlineLights.contains { $0.isOn } }

    func panel(for light: Light) -> LightPanel {
        let wanted: LightPanel
        if let peeked = peekedPanels[light.mac] {
            wanted = peeked
        } else {
            switch light.mode {
            case .color: wanted = .color
            case .scene, .flow: wanted = .scenes
            case .white, .unknown: wanted = .white
            }
        }
        return wanted == .color && !light.supportsColor ? .white : wanted
    }

    func showPanel(_ panel: LightPanel, for mac: String) {
        peekedPanels[mac] = panel
    }

    /// True when every reachable lamp already looks the way the preset would make it.
    func isActive(_ preset: RoomPreset) -> Bool {
        let online = onlineLights
        guard !online.isEmpty else { return false }
        return online.allSatisfy { light in
            guard light.isOn, light.dimming == preset.dimming else { return false }
            guard let look = look(preset, for: light) else { return true }
            return light.mode == look
        }
    }

    /// What a preset asks of one light, given what that light can do; nil when only the brightness applies.
    private func look(_ preset: RoomPreset, for light: Light) -> LightMode? {
        if let flowId = preset.flowId, light.supportsColor, LightFlow.named(flowId) != nil { return .flow(id: flowId) }
        if let sceneId = preset.sceneId, light.supportsScenes { return .scene(id: sceneId) }
        if let kelvin = preset.kelvin, light.supportsWhiteTemperature {
            return .white(kelvin: min(max(kelvin, light.minKelvin), light.maxKelvin))
        }
        return nil
    }

    // MARK: - Commands

    func refresh() {
        poll()
    }

    func rename(_ mac: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            names.removeValue(forKey: mac)
        } else {
            names[mac] = trimmed
        }
        UserDefaults.standard.set(names, forKey: Self.namesKey)
        sortLights()
    }

    func beginRename(_ light: Light) {
        renameDraft = name(for: light)
        renamingMac = light.mac
    }

    func commitRename() {
        if let mac = renamingMac {
            rename(mac, to: renameDraft)
        }
        renamingMac = nil
    }

    func forget(_ mac: String) {
        lights.removeAll { $0.mac == mac }
        pending.removeValue(forKey: mac)
        inflight.removeValue(forKey: mac)
        peekedPanels.removeValue(forKey: mac)
        softnessChoice.removeValue(forKey: mac)
        UserDefaults.standard.set(softnessChoice, forKey: Self.softnessKey)
        if flowRuns.removeValue(forKey: mac) != nil { flowsChanged() }
        yeelight.close(mac)
        studio.forget(mac)
        whiteScenes.removeValue(forKey: mac)
        studioShown.removeValue(forKey: mac)
        yeelightState.removeValue(forKey: mac)
        yeelightSentColor.removeValue(forKey: mac)
        persistKnownLights()
    }

    func setPower(_ mac: String, on: Bool) {
        update(mac) { $0.isOn = on }
        enqueue(mac, ["state": on])
    }

    func setDimming(_ mac: String, _ value: Int) {
        guard let light = lights.first(where: { $0.mac == mac }) else { return }
        let clamped = min(max(value, light.minDimming), 100)
        update(mac) {
            $0.dimming = clamped
            $0.isOn = true
        }
        enqueue(mac, ["state": true, "dimming": clamped])
        if pulsing.contains(mac) { saveBaselines() }
    }

    func setKelvin(_ mac: String, _ kelvin: Int) {
        guard let light = lights.first(where: { $0.mac == mac }) else { return }
        let clamped = min(max(kelvin, light.minKelvin), light.maxKelvin)
        update(mac) {
            $0.mode = .white(kelvin: clamped)
            $0.isOn = true
        }
        enqueue(mac, ["state": true, "temp": clamped], replacing: ["r", "g", "b", "c", "w", "sceneId", "flow"])
    }

    /// Softness that swatches and flows will use for this light.
    func preferredSoftness(for mac: String) -> Int {
        softnessChoice[mac] ?? LightFlow.defaultSoftness
    }

    /// Sets a solid colour. `softness` nil uses the light's preferred softness.
    func setColor(_ mac: String, r: Int, g: Int, b: Int, softness: Int? = nil) {
        guard lights.contains(where: { $0.mac == mac }) else { return }
        let soft = min(max(softness ?? preferredSoftness(for: mac), 0), 100)
        update(mac) {
            $0.mode = .color(r: r, g: g, b: b)
            $0.softness = soft
            $0.isOn = true
        }
        enqueue(mac, Self.colorParams(RGB(r: r, g: g, b: b), softness: soft, power: true), replacing: ["temp", "sceneId", "flow"])
    }

    /// How pastel the colour is. Works for a solid colour and for a running flow.
    func setSoftness(_ mac: String, _ value: Int) {
        guard let light = lights.first(where: { $0.mac == mac }) else { return }
        let soft = min(max(value, 0), 100)
        softnessChoice[mac] = soft
        UserDefaults.standard.set(softnessChoice, forKey: Self.softnessKey)
        switch light.mode {
        case .color(let r, let g, let b):
            setColor(mac, r: r, g: g, b: b, softness: soft)
        case .flow:
            update(mac) { $0.softness = soft }
            // Through the coalescing queue, so dragging the slider doesn't flood the lamp.
            lastFlowSoftness[mac] = soft
            if let color = light.flowColor {
                enqueue(mac, Self.colorParams(color, softness: soft, power: false))
            } else {
                localChangeAt[mac] = Date()
            }
        case .white, .scene, .unknown:
            break
        }
    }

    /// Animation speed of what the light is showing, percent of normal — nil when nothing is animating.
    func speed(for light: Light) -> Int? {
        switch light.mode {
        case .flow(let id): return flowSpeed[id] ?? 100
        case .scene: return light.sceneSpeed
        case .white, .color, .unknown: return nil
        }
    }

    func setSpeed(_ mac: String, _ value: Int) {
        guard let light = lights.first(where: { $0.mac == mac }) else { return }
        let speed = min(max(value, LightFlow.speedRange.lowerBound), LightFlow.speedRange.upperBound)
        switch light.mode {
        case .flow(let id):
            flowSpeed[id] = speed
            UserDefaults.standard.set(flowSpeed, forKey: Self.flowSpeedKey)
        case .scene(let id) where light.sceneSpeed != nil:
            update(mac) { $0.sceneSpeed = speed }
            enqueue(mac, ["sceneId": id, "speed": speed], replacing: ["temp", "r", "g", "b", "c", "w"])
        case .scene, .white, .color, .unknown:
            break
        }
    }

    func startFlow(_ mac: String, _ flow: LightFlow) {
        guard let light = lights.first(where: { $0.mac == mac }), light.supportsColor else { return }
        let soft = preferredSoftness(for: mac)
        // Joins the flow where it is now.
        let place = freePlace(for: light, in: flow)
        flowRuns[mac] = (flow.id, place)
        if flowClocks[flow.id] == nil { flowClocks[flow.id] = (0, Date()) }
        let color = flow.color(at: flowClocks[flow.id]?.position ?? 0, place: place)
        update(mac) {
            $0.mode = .flow(id: flow.id)
            $0.flowColor = color
            $0.softness = soft
            $0.isOn = true
        }
        // The first colour goes through the acknowledged queue; tickFlows takes over from there.
        enqueue(mac, Self.colorParams(color, softness: soft, power: true), replacing: ["temp", "sceneId"])
        lastFlowStep[mac] = nil
        flowsChanged()
    }

    private static func colorParams(_ color: RGB, softness: Int, power: Bool) -> [String: Any] {
        // Pastel = the colour LEDs plus an even mix of the lamp's cold and warm white LEDs.
        var params: [String: Any] = ["r": color.r, "g": color.g, "b": color.b, "c": softness, "w": softness]
        if power { params["state"] = true }
        return params
    }

    func setScene(_ mac: String, _ sceneId: Int) {
        guard lights.first(where: { $0.mac == mac })?.supportsScenes == true else { return }
        update(mac) {
            if $0.mode != .scene(id: sceneId) { $0.sceneSpeed = nil }
            $0.mode = .scene(id: sceneId)
            $0.isOn = true
        }
        enqueue(mac, ["state": true, "sceneId": sceneId], replacing: ["temp", "r", "g", "b", "c", "w", "speed"])
        // The lamp says whether this scene is animated (and how fast) in its next status report.
        pollSoonAt = Date().addingTimeInterval(0.6)
    }

    /// Briefly dips the brightness so you can tell which physical lamp this is.
    func identify(_ mac: String) {
        guard let light = lights.first(where: { $0.mac == mac }) else { return }
        switch light.kind {
        case .wiz:
            transport?.send(["method": "pulse", "params": ["delta": -60, "duration": 600]], to: light.ip)
        case .yeelight:
            // Two dips to the lowest brightness in the colour it is showing; the lamp then goes
            // back to what it showed before.
            let step: String
            if case .white(let kelvin) = light.mode {
                step = "2,\(kelvin)"
            } else {
                let tint = light.tintRGB
                step = "1,\(max(Int(tint.r * 255) << 16 | Int(tint.g * 255) << 8 | Int(tint.b * 255), 1))"
            }
            let dips = "300,\(step),1,300,\(step),\(light.dimming)"
            _ = yeelight.send(mac, [(Self.yeelightCommandID, "start_cf", [4, 0, dips])])
        case .studio:
            // Off for half a second and back: the lamp has nothing gentler that it obeys at once.
            guard let remote = light.remote else { return }
            studio.send(remote, light.isOn ? StudioCommand.off : StudioCommand.on)
            studio.send(remote, light.isOn ? StudioCommand.on : StudioCommand.off)
        }
    }

    func setAll(on: Bool) {
        for light in onlineLights {
            setPower(light.mac, on: on)
        }
    }

    /// Makes every lit lamp brighter or dimmer by `delta` percent.
    func nudgeBrightness(_ delta: Int) {
        for light in onlineLights where light.isOn {
            setDimming(light.mac, light.dimming + delta)
        }
    }

    /// Average brightness of the lamps that are on — what a single slider for the room shows.
    var roomBrightness: Int {
        let lit = onlineLights.filter(\.isOn)
        return lit.isEmpty ? 0 : lit.map(\.dimming).reduce(0, +) / lit.count
    }

    /// Brings every lamp that is on to one brightness.
    func setRoomBrightness(_ value: Int) {
        for light in onlineLights where light.isOn {
            setDimming(light.mac, value)
        }
    }

    func toggleAll() {
        setAll(on: !anyOn)
    }

    /// Steps to the next (or previous) mood, starting from the one that is active now: the presets
    /// in order, then the scenes for all lights, then round again.
    func cyclePreset(_ step: Int) {
        let presets = RoomPreset.all, scenes = LightFlow.pairs
        let count = presets.count + scenes.count
        guard count > 0 else { return }
        let current = presets.firstIndex { isActive($0) } ?? scenes.firstIndex { isEverywhere($0) }.map { $0 + presets.count }
        let next: Int
        if let current {
            next = ((current + step) % count + count) % count
        } else {
            next = step >= 0 ? 0 : count - 1
        }
        if next < presets.count {
            apply(presets[next])
        } else {
            startFlowEverywhere(scenes[next - presets.count])
        }
    }

    /// True when every lamp that can show colour is running this flow.
    func isEverywhere(_ flow: LightFlow) -> Bool {
        let lamps = onlineLights.filter(\.supportsColor)
        return !lamps.isEmpty && lamps.allSatisfy { $0.isOn && $0.mode == .flow(id: flow.id) }
    }

    /// Starts a flow on every lamp that can show colour. Each lamp keeps its brightness unless
    /// the flow comes with one of its own.
    func startFlowEverywhere(_ flow: LightFlow) {
        for light in onlineLights where light.supportsColor && light.mode != .flow(id: flow.id) {
            startFlow(light.mac, flow)
            if let dimming = flow.dimming { setDimming(light.mac, dimming) }
        }
    }

    func apply(_ preset: RoomPreset) {
        for light in onlineLights {
            switch look(preset, for: light) {
            case .flow(let id)?:
                // Re-applying the preset shouldn't restart a flow that is already drifting.
                if light.mode != .flow(id: id), let flow = LightFlow.named(id) { startFlow(light.mac, flow) }
            case .scene(let id)?:
                setScene(light.mac, id)
            case .white(let kelvin)?:
                setKelvin(light.mac, kelvin)
            default:
                break
            }
            setDimming(light.mac, preset.dimming)
        }
    }

    // MARK: - Flows

    /// The place a light takes in a flow: a strip goes for the accent palette when the flow has
    /// one, anything else for the main one; whoever finds theirs taken gets the first free place.
    private func freePlace(for light: Light, in flow: LightFlow) -> Int {
        let taken = flowRuns.filter { $0.key != light.mac && $0.value.id == flow.id }.map(\.value.place)
        let wanted = flow.accent != nil && light.isStrip ? 1 : 0
        if !taken.contains(wanted) { return wanted }
        return (0...taken.count).first { !taken.contains($0) } ?? 0
    }

    /// Advances every running flow one small step. Steps are sent unacknowledged: a lost one is
    /// simply superseded by the next. A flow pauses while all its lamps are off or unreachable.
    private func tickFlows() {
        tickWhiteScenes()
        guard !flowRuns.isEmpty else { return }
        let current = Date()
        func isLit(_ mac: String) -> Bool {
            lights.first { $0.mac == mac }.map { $0.isOn && $0.isOnline(now: current) } ?? false
        }
        /// Hues per second.
        func pace(_ flow: LightFlow) -> Double { Double(flowSpeed[flow.id] ?? 100) / 100 / flow.secondsPerColor }

        for (id, clock) in flowClocks {
            guard let flow = LightFlow.named(id), flowRuns.contains(where: { $0.value.id == id && isLit($0.key) }),
                  !(id == LightFlow.music.id && LightFlow.musicHolds)
            else {
                flowClocks[id]?.lastTick = current
                continue
            }
            // Capped so a sleeping Mac or a stalled timer resumes where it left off instead of jumping ahead.
            let elapsed = min(current.timeIntervalSince(clock.lastTick), 1)
            flowClocks[id] = (clock.position + elapsed * pace(flow) * (id == LightFlow.music.id ? musicPace : 1), current)
        }

        for (mac, run) in flowRuns where isLit(mac) {
            guard let light = lights.first(where: { $0.mac == mac }), let flow = LightFlow.named(run.id),
                  let clock = flowClocks[run.id]
            else { continue }
            let position = clock.position
            let color = flow.color(at: position, place: run.place)
            let changed = color != light.flowColor
            update(mac) { $0.flowColor = color }
            // Never interleave with a user command that is still waiting to be sent or acknowledged.
            guard pending[mac] == nil, inflight[mac] == nil else { continue }
            let softness = run.id == LightFlow.music.id ? musicSoftness(light) : light.softness
            switch light.kind {
            case .wiz:
                if changed || lastFlowSoftness[mac] != softness {
                    transport?.send(["method": "setPilot", "params": Self.colorParams(color, softness: softness, power: false)], to: light.ip)
                    lastFlowSoftness[mac] = softness
                }
            case .yeelight:
                // Aimed at where the flow will be one interval from now; the lamp glides there by itself.
                let interval = Self.lampStepInterval
                // A strip following the music is left to it.
                guard current.timeIntervalSince(lastFlowStep[mac] ?? .distantPast) >= interval,
                      current >= (stripBusyUntil[mac] ?? .distantPast)
                else { continue }
                let target = flow.color(at: position + interval * pace(flow), place: run.place)
                let step = YeelightCodec.flowStep(to: target, softness: softness, seconds: interval)
                // A step can wait; what the user asks for can't, so part of the lamp's allowance is kept for that.
                if yeelight.send(mac, [(Self.yeelightCommandID, step.method, step.params)], reserve: 6) {
                    lastFlowStep[mac] = current
                }
            case .studio:
                // White only: colour flows leave it as it is.
                continue
            }
        }
    }

    private var lastFlowSoftness: [String: Int] = [:]

    // MARK: Music

    /// Lights whose brightness is being flashed with the beat.
    private var pulsing: Set<String> = [] {
        didSet { if pulsing != oldValue { saveBaselines() } }
    }
    /// The brightness the user chose for each light the show is moving, kept on disk: if the app
    /// goes away in the middle of a swell, the next launch puts the lights back instead of taking
    /// the swell for the user's choice.
    private static let baselineKey = "showBaseline"
    private var leftover = UserDefaults.standard.dictionary(forKey: LightStore.baselineKey) as? [String: Int] ?? [:]

    private func saveBaselines() {
        var kept = leftover
        for mac in pulsing { kept[mac] = lights.first { $0.mac == mac }?.dimming }
        if kept.isEmpty { UserDefaults.standard.removeObject(forKey: Self.baselineKey) } else { UserDefaults.standard.set(kept, forKey: Self.baselineKey) }
    }

    /// What a light says its brightness is, unless it was left in the middle of the show last time.
    private func brightness(reported: Int, for mac: String, isOn: Bool) -> Int {
        guard let kept = leftover.removeValue(forKey: mac) else { return reported }
        saveBaselines()
        // Through the usual queue: it retries until the light has taken it, and holds off the
        // light's own reports of the old value meanwhile.
        if isOn, kept != reported { DispatchQueue.main.async { [weak self] in self?.setDimming(mac, kept) } }
        return kept
    }
    private var beatsEnd: DispatchWorkItem?

    /// The show's character and strength, chosen by the user.
    var showStyle = ShowStyle.medium
    var showMode = ShowMode.pulse
    var studioPart = StudioPart.auto
    private var profile: ShowProfile { ShowProfile(showMode, showStyle) }
    /// The swell a hit sets off: 1 at its top, fading to 0. And how far the colours still have to
    /// travel for the hits so far, in hues.
    private var swell = 0.0
    private var studioSwell = 0.0
    private var colourPush = 0.0
    /// A snare's touch of white and a drop's burst of light, both 1 at the top and fading.
    private var accent = 0.0
    private var burst = 0.0
    private var burstTicks = 0
    private var beats = 0
    /// How loud the song is against itself, 0...1: as heard, and as the lights show it, which follows slowly.
    private var energyHeard: Double?
    private var energyShown = 1.0
    /// 1 while the beats are coming, 0 a few seconds after the last: the lights rest below the
    /// brightness they were given only while there is a beat to rise from.
    private var beating = 0.0
    private var lastKick = Date.distantPast
    private var swellTimer: Timer?
    private var lastSwellDimming: [String: Int] = [:]
    private var lastSwellColor: [String: RGB] = [:]
    private var pulses = 0

    /// How fast the Spotify scene's colours move, against their usual pace: with the song, in the
    /// modes that follow its loudness.
    private var musicPace: Double {
        guard let heard = energyHeard else { return 1 }
        return max(0.2, 1 + profile.energy * 2 * (heard - 0.6))
    }

    /// The softness a light plays the Spotify scene in: its own, or less while a mode that wants pure colour plays.
    private func musicSoftness(_ light: Light) -> Int {
        energyHeard == nil ? light.softness : min(light.softness, profile.softCap)
    }

    private func runShow() {
        // Strips that are to flash on every hit are asked into their music mode; the others are let out of it.
        let hits = profile.stripHits
        for (mac, run) in flowRuns where run.id == LightFlow.music.id {
            guard let light = lights.first(where: { $0.mac == mac }), light.kind == .yeelight else { continue }
            if hits, light.isOn { yeelight.startMusic(mac) } else if yeelight.isStreaming(mac) { endStripHits(light) }
        }
        if swellTimer == nil {
            swellTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in self?.swellTick() }
        }
        // When the sound stops coming, the lights go back to gliding at the brightness they were given.
        beatsEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.musicBeatsEnded() }
        beatsEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: end)
    }

    /// The lights in the Spotify scene play different parts of the music.
    ///
    /// A hit, with less `strength` in a quiet passage. The colour lights answer as the mode says:
    /// a WiZ light swells — at once to the top, then falling back to rest — and its colour moves
    /// on. A studio light answers as its own part says.
    func musicHit(_ strength: Double, _ hit: ShowHit) {
        guard flowClocks[LightFlow.music.id] != nil else { return }
        let profile = profile
        lastKick = Date()
        if hit == .beat { beats += 1 }
        if hit != .offbeat || profile.offbeat, (studioPart.lift ?? profile.studioLift) > 0 { studioSwell = max(studioSwell, strength) }
        let plays: Bool
        switch hit {
        case .beat: plays = profile.every > 0 && beats % profile.every == 0
        case .offbeat: plays = profile.every > 0 && profile.offbeat
        case .loose: plays = profile.every > 0
        }
        if plays {
            if profile.snap, let clock = flowClocks[LightFlow.music.id] {
                // Straight to the next colour.
                flowClocks[LightFlow.music.id] = (clock.position.rounded(.down) + 1, clock.lastTick)
            } else {
                // Where colour is all a beat moves, it moves a whole step; a swell takes the song's loudness with it.
                colourPush += profile.push * (profile.depth > 1 ? strength : 1)
            }
            if profile.depth > 1 { swell = max(swell, strength) }
            if profile.stripHits { hitStrips(strength) }
        }
        runShow()
        sendSwell()
    }

    /// A hit for the strips that are in their music mode: at once to the top in a colour two hues
    /// ahead of the bulb's, then the strip itself falls back to rest. `hold` keeps it at the top first.
    private func hitStrips(_ strength: Double, hold: Bool = false) {
        guard let flow = LightFlow.named(LightFlow.music.id), let position = flowClocks[flow.id]?.position else { return }
        let profile = profile, now = Date()
        for (mac, run) in flowRuns where run.id == flow.id && yeelight.isStreaming(mac) {
            guard let light = lights.first(where: { $0.mac == mac }), light.isOn, pending[mac] == nil, inflight[mac] == nil else { continue }
            let depth = profile.depth
            let high = min(100, Double(light.dimming) * depth.squareRoot()), low = max(1, high / depth * profile.dark)
            let top = max(1, Int((low + (high - low) * strength).rounded()))
            stripTurn[mac, default: 0] += 1
            let color = flow.color(at: position.rounded(.down) + 2 + Double(stripTurn[mac, default: 0] % 2), place: 0)
            update(mac) { $0.flowColor = color }
            // How long the fall takes: until a tenth of the hit is left, as on the bulbs.
            let fall = Int((log(0.1) / log(profile.fall) * 80).rounded())
            var commands: [(method: String, params: [Any])] = [
                ("set_rgb", [YeelightCodec.rgbValue(color, softness: musicSoftness(light)), "sudden", 0]),
                ("set_bright", [hold ? 100 : top, "sudden", 0]),
            ]
            commands.append(("set_bright", [Int(low.rounded()), "smooth", hold ? 1500 : max(fall, 60)]))
            guard yeelight.stream(mac, commands) else { continue }
            stripLevel[mac] = low / 100
            stripBusyUntil[mac] = now.addingTimeInterval(4)
            pulsing.insert(mac)
        }
    }

    /// A strip leaves its music mode and goes back to the brightness it was given.
    private func endStripHits(_ light: Light) {
        _ = yeelight.stream(light.mac, [("set_bright", [light.dimming, "smooth", 600])])
        yeelight.stopMusic(light.mac)
        stripLevel[light.mac] = nil
        stripBusyUntil[light.mac] = nil
    }

    /// Twice a second while the music sounds: how loud it is against itself.
    func musicEnergy(_ intensity: Double) {
        guard let flow = LightFlow.named(LightFlow.music.id), flowClocks[flow.id] != nil else { return }
        if energyHeard == nil { energyShown = intensity }
        energyHeard = intensity
        runShow()
        // Without beats to move on, a strip follows the song's loudness whenever it has changed enough.
        guard profile.every == 0 else { return }
        let now = Date()
        for (mac, run) in flowRuns where run.id == flow.id {
            guard let light = lights.first(where: { $0.mac == mac }), light.kind == .yeelight, light.isOn, light.isOnline(now: now),
                  pending[mac] == nil, inflight[mac] == nil,
                  now.timeIntervalSince(stripLevelAt[mac] ?? .distantPast) >= 3
            else { continue }
            _ = levelStrip(light, intensity: intensity, glide: 2.5, now: now)
        }
    }

    /// A snare: a touch of white on the colour lights.
    func musicAccent(_ strength: Double) {
        guard flowClocks[LightFlow.music.id] != nil, profile.accent > 0 else { return }
        accent = max(accent, strength)
        runShow()
        sendSwell()
    }

    /// The song takes off: every light jumps towards full and falls back, in a colour from further on.
    func musicDrop() {
        guard let flow = LightFlow.named(LightFlow.music.id), let clock = flowClocks[flow.id], profile.burst > 0 else { return }
        burst = 1
        burstTicks = 0
        flowClocks[flow.id] = (clock.position.rounded(.down) + 2, clock.lastTick)
        runShow()
        sendSwell()
        hitStrips(1, hold: true)
        stepStrips(flow, now: Date(), glide: 0.05, spacing: 0.4, intensity: 1, colourOnly: true)
    }

    /// A kick while there is no steady pulse: light strips take a new colour on one now and then.
    func musicStripsLoose(intensity: Double) {
        guard let flow = LightFlow.named(LightFlow.music.id) else { return }
        let profile = profile
        stepStrips(flow, now: Date(), glide: profile.stripGlide, spacing: max(profile.stripEvery, 1.8), intensity: intensity)
    }

    /// A beat of the steady pulse, `period` seconds long. A light strip moves to a colour from
    /// the other side of the cover on the first beat of every bar or two — as often as the
    /// commands it takes a minute allow — in a short soft glide.
    func musicPulse(period: Double, intensity: Double) {
        guard let flow = LightFlow.named(LightFlow.music.id) else { return }
        pulses += 1
        let profile = profile
        let every = [2, 4, 8, 16].first { Double($0) * period >= profile.stripEvery } ?? 16
        if pulses % every == 0 { stepStrips(flow, now: Date(), glide: min(period * Double(every) * 0.5, profile.stripGlide), spacing: 1.5, intensity: intensity) }
    }

    /// Sets a strip's brightness for how loud the music is, if that has changed enough since it
    /// was last set: a strip in a quiet passage sits at about half of what the user chose.
    private func levelStrip(_ light: Light, intensity: Double, glide: Double, now: Date) -> Bool {
        let mac = light.mac
        let level = 1 - max(profile.energy, 0.5) * (1 - intensity)
        guard abs(level - (stripLevel[mac] ?? 1)) > 0.2 else { return false }
        let bright = max(1, Int((Double(light.dimming) * level).rounded()))
        guard yeelight.send(mac, [(Self.yeelightCommandID, "set_bright", [bright, "smooth", Int(glide * 1000)])], reserve: 6) else { return false }
        stripLevel[mac] = level
        stripLevelAt[mac] = now
        pulsing.insert(mac)
        return true
    }

    /// A strip's turn. Usually a new colour; when the music has grown much louder or quieter since
    /// the strip's brightness was last set, the turn goes to its brightness instead.
    private func stepStrips(_ flow: LightFlow, now: Date, glide: Double, spacing: Double, intensity: Double, colourOnly: Bool = false) {
        guard let position = flowClocks[flow.id]?.position else { return }
        for (mac, run) in flowRuns where run.id == flow.id {
            // A strip in its music mode is played hit by hit instead.
            guard let light = lights.first(where: { $0.mac == mac }), light.kind == .yeelight, light.isOn, light.isOnline(now: now),
                  pending[mac] == nil, inflight[mac] == nil, !yeelight.isStreaming(mac),
                  now.timeIntervalSince(lastFlowStep[mac] ?? .distantPast) >= spacing
            else { continue }
            if !colourOnly, levelStrip(light, intensity: intensity, glide: 0.9, now: now) {
                lastFlowStep[mac] = now
                stripBusyUntil[mac] = now.addingTimeInterval(4)
                continue
            }
            stripTurn[mac, default: 0] += 1
            // Two hues ahead of the bulb, and a hue further at every turn: never the bulb's own colour.
            let color = flow.color(at: position.rounded() + 2 + Double(stripTurn[mac, default: 0] % 2), place: 0)
            update(mac) { $0.flowColor = color }
            let step = YeelightCodec.flowStep(to: color, softness: musicSoftness(light), seconds: glide)
            if yeelight.send(mac, [(Self.yeelightCommandID, step.method, step.params)], reserve: 6) {
                lastFlowStep[mac] = now
                stripBusyUntil[mac] = now.addingTimeInterval(4)
            }
        }
    }

    private var stripTurn: [String: Int] = [:]
    /// The share of its brightness each strip was last set to for the music, and when.
    private var stripLevel: [String: Double] = [:]
    private var stripLevelAt: [String: Date] = [:]
    /// While a strip is following the music, the flow's own slow steps leave it alone.
    private var stripBusyUntil: [String: Date] = [:]

    private func swellTick() {
        let profile = profile
        swell *= profile.fall
        studioSwell *= studioPart.fall ?? profile.fall
        accent *= 0.5
        burst *= 0.88
        burstTicks += 1
        if swell < 0.01 { swell = 0 }
        if studioSwell < 0.01 { studioSwell = 0 }
        if accent < 0.02 { accent = 0 }
        if burst < 0.02 { burst = 0 }
        if let heard = energyHeard { energyShown += (heard - energyShown) * 0.06 }
        beating += ((Date().timeIntervalSince(lastKick) < 2.5 ? 1 : 0) - beating) * 0.15
        sendSwell()
    }

    private func sendSwell() {
        let id = LightFlow.music.id, now = Date()
        guard let clock = flowClocks[id], let flow = LightFlow.named(id) else {
            endSwell()
            return
        }
        let profile = profile
        let move = colourPush * 0.4
        colourPush -= move
        let position = clock.position + move
        flowClocks[id] = (position, clock.lastTick)
        let flash = burst * profile.burst
        // A studio light in plain white breathes with the beat: a small lift, and a larger one on
        // a drop. How much is the mode's choice or the light's own part; a still one is left alone.
        let lift = studioPart.lift ?? profile.studioLift, studioFlash = burst * (studioPart.burst ?? profile.burst)
        for light in lights where light.kind == .studio && light.isOn && light.isOnline(now: now) && pending[light.mac] == nil {
            guard case .white = light.mode, lift > 0 || studioFlash > 0 || lastSwellDimming[light.mac] != nil else { continue }
            let chosen = Double(light.dimming)
            let top = min(100, chosen * (1 + lift)), low = chosen + (top / (1 + lift) - chosen) * beating
            var level = low + (top - low) * studioSwell
            level += (min(100, max(chosen * 1.5, level)) - level) * studioFlash
            let dimming = max(1, Int(level.rounded()))
            guard dimming != lastSwellDimming[light.mac] else { continue }
            lastSwellDimming[light.mac] = dimming
            sendStudio(light, dimming: dimming)
        }
        // How far the song's quiet parts take the brightness down.
        let share = 1 - profile.energy * (1 - energyShown)
        var white = accent * profile.accent
        // A drop opens with three flashes of white in about a second: on for two ticks, dark for three.
        let stutter: Bool? = profile.stutter && burst > 0.25 ? burstTicks % 5 < 2 : nil
        if stutter == true { white = 1 }
        for (mac, run) in flowRuns where run.id == id {
            guard let light = lights.first(where: { $0.mac == mac }), light.kind == .wiz, light.isOn, light.isOnline(now: now),
                  pending[mac] == nil, inflight[mac] == nil
            else { continue }
            // Rest and top sit either side of the brightness the user chose, as far apart as the
            // mode asks and the light allows; without beats the light sits at what was chosen.
            let depth = profile.depth, floor = Double(light.minDimming), chosen = max(Double(light.dimming) * share, floor)
            var low = chosen / depth.squareRoot(), high = chosen * depth.squareRoot()
            if high > 100 { (low, high) = (max(100 / depth, floor), 100) }
            if low < floor { (low, high) = (floor, min(floor * depth, 100)) }
            low = chosen + (low - chosen) * beating
            // A snare shows as white, and lifts a resting light as far as it is white.
            var level = low + (high - low) * max(swell, white)
            level += (100 - level) * flash
            if let stutter { level = stutter ? 100 : floor }
            let dimming = Int(level.rounded())
            var color = flow.color(at: position, place: 0)
            // The card keeps the cover's colour; the white of a snare is gone before it could be read.
            if color != light.flowColor { update(mac) { $0.flowColor = color } }
            if white > 0 {
                func towardsWhite(_ part: Int) -> Int { part + Int((Double(255 - part) * white).rounded()) }
                color = RGB(r: towardsWhite(color.r), g: towardsWhite(color.g), b: towardsWhite(color.b))
            }
            // The lamp's lowest brightness is a tenth; less of the colour itself takes it lower.
            // Whether a lamp dims for that or only keeps the ratio was not measured.
            let kept = profile.dark + (1 - profile.dark) * min(1, max(swell, white, flash) * beating + (1 - beating))
            if kept < 1 {
                func dimmed(_ part: Int) -> Int { Int((Double(part) * kept).rounded()) }
                color = RGB(r: dimmed(color.r), g: dimmed(color.g), b: dimmed(color.b))
            }
            guard dimming != lastSwellDimming[mac] || color != lastSwellColor[mac] else { continue }
            // The white of a snare comes from the lamp's white LEDs as well: far brighter than the colour ones.
            let softness = max(Int(Double(musicSoftness(light)) * kept), Int(white * 100))
            var params = Self.colorParams(color, softness: softness, power: false)
            params["dimming"] = dimming
            transport?.send(["method": "setPilot", "params": params], to: light.ip)
            lastSwellDimming[mac] = dimming
            lastSwellColor[mac] = color
            lastFlowSoftness[mac] = softness
            if dimming != light.dimming { pulsing.insert(mac) }
        }
    }

    private func endSwell() {
        swellTimer?.invalidate()
        swellTimer = nil
        swell = 0
        studioSwell = 0
        colourPush = 0
        accent = 0
        burst = 0
        beating = 0
        energyHeard = nil
        energyShown = 1
    }

    func musicBeatsEnded() {
        beatsEnd?.cancel()
        beatsEnd = nil
        endSwell()
        let macs = pulsing
        pulsing = []
        // Studio lights go back to the brightness on their cards; the beat never changed that.
        for light in lights where light.kind == .studio && light.isOn && lastSwellDimming[light.mac] != nil {
            if case .white = light.mode { sendStudio(light) }
        }
        lastSwellDimming = [:]
        lastSwellColor = [:]
        stripBusyUntil = [:]
        let levels = stripLevel
        stripLevel = [:]
        stripLevelAt = [:]
        for light in lights where light.kind == .yeelight { yeelight.stopMusic(light.mac) }
        for mac in macs {
            guard let light = lights.first(where: { $0.mac == mac }), light.isOn, pending[mac] == nil, inflight[mac] == nil else { continue }
            switch light.kind {
            case .wiz:
                transport?.send(["method": "setPilot", "params": ["dimming": light.dimming]], to: light.ip)
            case .yeelight:
                if levels[mac] != nil { _ = yeelight.send(mac, [(Self.yeelightCommandID, "set_bright", [light.dimming, "smooth", 600])]) }
            case .studio:
                break
            }
        }
    }

    /// Call after `flowRuns` changes: persists it and keeps the App Nap exemption in step.
    private func flowsChanged() {
        flowClocks = flowClocks.filter { clock in flowRuns.contains { $0.value.id == clock.key } }
        UserDefaults.standard.set(flowRuns.mapValues { $0.id }, forKey: Self.flowsKey)
        if flowRuns.isEmpty, whiteScenes.isEmpty, let activity = flowActivity {
            ProcessInfo.processInfo.endActivity(activity)
            flowActivity = nil
        } else if !(flowRuns.isEmpty && whiteScenes.isEmpty), flowActivity == nil {
            flowActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Animating a light flow")
        }
    }

    // MARK: - Sending

    private func enqueue(_ mac: String, _ params: [String: Any], replacing conflicting: [String] = []) {
        var merged = pending[mac] ?? [:]
        for key in conflicting {
            merged.removeValue(forKey: key)
        }
        merged.merge(params) { _, new in new }
        pending[mac] = merged
        localChangeAt[mac] = Date()
    }

    private var pollSoonAt: Date?

    private func flush() {
        let current = Date()
        if let due = pollSoonAt, current >= due {
            pollSoonAt = nil
            poll()
        }

        for (mac, params) in pending {
            guard let light = lights.first(where: { $0.mac == mac }) else {
                pending[mac] = nil
                continue
            }
            switch light.kind {
            case .wiz:
                transport?.send(["method": "setPilot", "params": params], to: light.ip)
                inflight[mac] = (params, current, 1)
                pending[mac] = nil
            case .yeelight:
                // Stays queued while the lamp can't take it — but not for long: a command that
                // lands much later than it was given would be a surprise.
                let waited = current.timeIntervalSince(localChangeAt[mac] ?? .distantPast)
                if sendToYeelight(light, params) || waited > 6 { pending[mac] = nil }
            case .studio:
                // The model already holds what was asked for; the transport sends the latest of it.
                // While a white scene plays, its next step carries a new brightness.
                if !(light.isOn && whiteScenes[mac] != nil) { sendStudio(light) }
                studioShown[mac] = nil
                pending[mac] = nil
                persistKnownLights()
            }
        }

        // UDP gives no delivery guarantee: resend anything the lamp hasn't acknowledged.
        for (mac, entry) in inflight where current.timeIntervalSince(entry.sentAt) > 0.4 {
            guard entry.attempts < 4, let light = lights.first(where: { $0.mac == mac }) else {
                inflight.removeValue(forKey: mac)
                continue
            }
            transport?.send(["method": "setPilot", "params": entry.params], to: light.ip)
            inflight[mac] = (entry.params, current, entry.attempts + 1)
        }
    }

    private func poll() {
        now = Date()
        let request: [String: Any] = ["method": "getPilot", "params": [String: Any]()]
        transport?.broadcast(request)
        // Lamps we already know are also asked directly, in case broadcast is filtered by the router.
        for light in lights where light.kind == .wiz {
            transport?.send(request, to: light.ip)
        }
        let known = lights.filter { $0.kind == .yeelight }
        yeelight.search(alsoAsking: known.map(\.ip))
        for light in known {
            yeelight.open(light.mac, ip: light.ip)
        }
        // A studio light never answers; it counts as reachable while Bluetooth is on.
        if studio.isReady {
            for light in lights where light.kind == .studio { update(light.mac) { $0.lastSeen = now } }
        }
    }

    // MARK: - Studio lights

    /// Starts one of the white scenes on a studio light, from the white it has now.
    func setWhiteScene(_ mac: String, _ id: Int) {
        guard let light = lights.first(where: { $0.mac == mac }), light.hasWhiteScenes, WhiteScene.named(id) != nil else { return }
        var base = whiteScenes[mac]?.base ?? 4600
        if case .white(let kelvin) = light.mode { base = kelvin }
        update(mac) {
            $0.mode = .scene(id: id)
            $0.isOn = true
        }
        whiteScenes[mac] = (id, Date(), base)
        studioShown[mac] = nil
        flowsChanged()
        localChangeAt[mac] = Date()
    }

    private func tickWhiteScenes() {
        guard !whiteScenes.isEmpty else { return }
        let now = Date()
        for (mac, run) in whiteScenes {
            guard let light = lights.first(where: { $0.mac == mac }), light.isOn, light.isOnline(now: now),
                  let scene = WhiteScene.named(run.id), pending[mac] == nil
            else { continue }
            var flicker = candle[mac] ?? (0.5, 0.5)
            if abs(flicker.target - flicker.value) < 0.05 { flicker.target = Double.random(in: 0...1) }
            flicker.value += (flicker.target - flicker.value) * 0.25
            candle[mac] = flicker
            let look = scene.look(at: now.timeIntervalSince(run.started), base: run.base, noise: flicker.value)
            if look.finished {
                // Sunrise is over: the light stays in the white it reached.
                setKelvin(mac, look.kelvin)
                continue
            }
            sendStudioIfVisible(light, dimming: max(1, Int((Double(light.dimming) * look.share).rounded())), kelvin: look.kelvin)
        }
    }

    /// Sends a studio light a brightness and white only when its LED levels change, so a slow
    /// scene costs a packet only when there is something to show; the steps stay as small as the lamp allows.
    private func sendStudioIfVisible(_ light: Light, dimming: Int, kelvin: Int? = nil) {
        var white = whiteScenes[light.mac]?.base ?? 4600
        if case .white(let value) = light.mode { white = value }
        let levels = StudioCodec.levels(dimming: dimming, kelvin: kelvin ?? white)
        if let shown = studioShown[light.mac],
           shown.cold == levels.cold, shown.warm == levels.warm { return }
        studioShown[light.mac] = levels
        sendStudio(light, dimming: dimming, kelvin: kelvin ?? white)
    }

    /// Sends a studio light the state the model holds for it, or the given brightness and white.
    private func sendStudio(_ light: Light, dimming: Int? = nil, kelvin: Int? = nil) {
        guard let remote = light.remote else { return }
        var white = 4600
        switch light.mode {
        case .white(let value): white = value
        case .scene: white = whiteScenes[light.mac]?.base ?? white
        case .flow, .color, .unknown: break
        }
        let levels = StudioCodec.levels(dimming: dimming ?? light.dimming, kelvin: kelvin ?? white)
        studio.set(remote, on: light.isOn, cold: levels.cold, warm: levels.warm)
    }

    /// Waits up to a minute for a press on a studio light's remote, and adds that light.
    func learnRemote() {
        studio.start()
        learningRemote = true
        learningEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.learningRemote = false }
        learningEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: end)
    }

    func stopLearningRemote() {
        learningEnd?.cancel()
        learningRemote = false
    }

    /// A press on a remote: learnt while the app is listening for one, and mirrored on the card of
    /// the light it belongs to, so the card keeps showing what the lamp does.
    private func handleRemote(_ press: StudioPress) {
        func same(_ a: StudioRemote, _ b: StudioRemote) -> Bool { a.uid == b.uid && a.index == b.index && a.deviceType == b.deviceType }
        var light = lights.first { $0.remote.map { same($0, press.remote) } ?? false }
        if light == nil, learningRemote {
            var added = Light.studio(press.remote)
            added.lastSeen = Date()
            lights.append(added)
            sortLights()
            stopLearningRemote()
            light = added
        }
        guard let light, let remote = light.remote else { return }
        let mac = light.mac
        let span = StudioCodec.kelvinRange.upperBound - StudioCodec.kelvinRange.lowerBound
        func white(_ cold: UInt8, _ warm: UInt8) {
            let look = StudioCodec.look(cold: cold, warm: warm)
            update(mac) {
                $0.isOn = cold > 0 || warm > 0
                $0.dimming = look.dimming
                $0.mode = .white(kelvin: look.kelvin)
            }
        }
        func shownKelvin() -> Int {
            if case .white(let value) = lights.first(where: { $0.mac == mac })?.mode { return value }
            return 4600
        }
        switch press.command {
        case StudioCommand.on:
            update(mac) { $0.isOn = true }
        case StudioCommand.off:
            update(mac) { $0.isOn = false }
        case StudioCommand.levels:
            // The first argument says what the button does (codes as in ha-ble-adv's fanlamp.py).
            switch press.args.0 {
            case 0x00, 0x40: white(press.args.1, press.args.2)
            case 0x01: white(127, 127)
            case 0x02: white(255, 255)
            case 0x14, 0x28:
                let step = press.args.0 == 0x14 ? 10 : -10
                update(mac) { $0.dimming = min(max($0.dimming + step, 1), 100); $0.isOn = true }
            case 0x18, 0x24:
                // Which way is warmer was not checked on the lamp; 0x18 is taken as cooler.
                let step = (press.args.0 == 0x18 ? 1 : -1) * span / 10
                let kelvin = min(max(shownKelvin() + step, StudioCodec.kelvinRange.lowerBound), StudioCodec.kelvinRange.upperBound)
                update(mac) { $0.mode = .white(kelvin: kelvin); $0.isOn = true }
            default:
                return
            }
        case StudioCommand.night:
            // Both LEDs at a tenth.
            white(26, 26)
        default:
            // Steps of another size, and buttons for lights this lamp doesn't have: nothing to show for them.
            return
        }
        guard let shown = lights.first(where: { $0.mac == mac }) else { return }
        let levels = StudioCodec.levels(dimming: shown.dimming, kelvin: shownKelvin())
        studio.heardFromRemote(remote, on: shown.isOn, cold: levels.cold, warm: levels.warm)
        pending[mac] = nil
        persistKnownLights()
    }

    // MARK: - Yeelight

    /// Sends what is queued for a Yeelight light. False means it has to stay queued: the lamp is
    /// not connected, or has had as many commands as it accepts for the moment.
    private func sendToYeelight(_ light: Light, _ params: [String: Any]) -> Bool {
        let mac = light.mac
        let commands = YeelightCodec.commands(for: params, lampIsOn: yeelightState[mac]?["power"] == "on", brightness: light.dimming)
        guard !commands.isEmpty else { return true }
        guard yeelight.send(mac, commands.map { (Self.yeelightCommandID, $0.method, $0.params) }) else { return false }
        if let r = params["r"] as? Int, let g = params["g"] as? Int, let b = params["b"] as? Int {
            let hue = RGB(r: r, g: g, b: b), softness = params["c"] as? Int ?? 0
            yeelightSentColor[mac] = (YeelightCodec.rgbValue(hue, softness: softness), hue, softness)
        }
        // Assumed until the lamp confirms, so a command right behind this one isn't another switch-on.
        if let power = params["state"] as? Bool { yeelightState[mac, default: [:]]["power"] = power ? "on" : "off" }
        localChangeAt[mac] = Date()
        // The lamp is gliding towards this now; let it finish before the flow moves it on.
        lastFlowStep[mac] = Date().addingTimeInterval(0.4 - Self.lampStepInterval)
        return true
    }

    private func handleYeelightAdvert(ip: String, headers: [String: String]) {
        guard let key = YeelightCodec.key(forID: headers["id"]) else { return }
        if !lights.contains(where: { $0.mac == key }) {
            lights.append(.yeelight(key: key, ip: ip))
        }
        let before = lights.first { $0.mac == key }
        update(key) { light in
            light.ip = ip
            if let model = headers["model"] { light.module = model }
            if let support = headers["support"] { light.methods = Set(support.split(separator: " ").map(String.init)) }
        }
        if let after = lights.first(where: { $0.mac == key }),
           after.ip != before?.ip || after.module != before?.module || after.methods != before?.methods {
            sortLights()
            persistKnownLights()
        }
        yeelight.open(key, ip: ip)
        yeelightReported(key, headers.filter { YeelightCodec.stateProps.contains($0.key) })
    }

    private func handleYeelight(key: String, message: [String: Any]) {
        if message["method"] as? String == "props", let params = message["params"] as? [String: Any] {
            yeelightReported(key, params.mapValues { "\($0)" })
        } else if message["id"] as? Int == Self.yeelightPropsID, let values = message["result"] as? [Any] {
            yeelightReported(key, Dictionary(uniqueKeysWithValues: zip(YeelightCodec.stateProps, values.map { "\($0)" })))
        }
    }

    /// Folds in what a Yeelight lamp reported — a search reply, a notification or an answer to
    /// get_prop, so possibly only some properties — and mirrors the result onto the light.
    private func yeelightReported(_ key: String, _ props: [String: String]) {
        yeelightState[key, default: [:]].merge(props) { _, new in new }
        guard let state = yeelightState[key] else { return }
        // As for WiZ: what the user just asked for wins over what the lamp still reports.
        let holdOff = pending[key] != nil || (localChangeAt[key].map { Date().timeIntervalSince($0) < 2 } ?? false)
        let run = flowRuns[key], sent = yeelightSentColor[key], flowSoftness = preferredSoftness(for: key)
        update(key) { light in
            light.lastSeen = Date()
            guard !holdOff else { return }
            if let power = state["power"] { light.isOn = power == "on" }
            if let bright = state["bright"].flatMap({ Int($0) }), !pulsing.contains(key) {
                light.dimming = brightness(reported: bright, for: key, isOn: light.isOn)
            }

            // A lamp running one of our flows just reports whatever colour the flow last sent.
            if let run, state["color_mode"] != "2" {
                if light.mode != .flow(id: run.id) { light.softness = flowSoftness }
                light.mode = .flow(id: run.id)
                return
            }
            var color: (hue: RGB, softness: Int)?
            switch state["color_mode"] {
            case "1":
                guard let rgb = state["rgb"].flatMap({ Int($0) }) else { break }
                color = sent?.rgb == rgb ? sent.map { ($0.hue, $0.softness) } : YeelightCodec.color(rgb: rgb)
            case "2":
                if let kelvin = state["ct"].flatMap({ Int($0) }) { light.mode = .white(kelvin: kelvin) }
            case "3":
                if let hue = state["hue"].flatMap({ Int($0) }), let saturation = state["sat"].flatMap({ Int($0) }) {
                    color = YeelightCodec.color(hue: hue, saturation: saturation)
                }
            default:
                break
            }
            if let color {
                light.mode = .color(r: color.hue.r, g: color.hue.g, b: color.hue.b)
                light.softness = color.softness
            }
        }
        now = Date()
    }

    // MARK: - Receiving

    private func handle(ip: String, message: [String: Any]) {
        guard let method = message["method"] as? String else { return }

        if method == "setPilot" {
            if let light = lights.first(where: { $0.ip == ip }) {
                inflight.removeValue(forKey: light.mac)
            }
            return
        }

        guard let result = message["result"] as? [String: Any],
              let mac = result["mac"] as? String
        else {
            if method == "getModelConfig", let result = message["result"] as? [String: Any] {
                applyModelConfig(result, ip: ip)
            }
            return
        }

        switch method {
        case "getPilot":
            applyPilot(result, mac: mac, ip: ip)
        case "getSystemConfig":
            if let module = result["moduleName"] as? String {
                update(mac) { $0.module = module }
                persistKnownLights()
            }
        default:
            break
        }
    }

    private func applyPilot(_ result: [String: Any], mac: String, ip: String) {
        let isNew = !lights.contains { $0.mac == mac }
        if isNew {
            lights.append(Light(mac: mac, ip: ip))
            sortLights()
        }

        let holdOff = localChangeAt[mac].map { Date().timeIntervalSince($0) < 2 } ?? false
        update(mac) { light in
            light.ip = ip
            light.lastSeen = Date()
            guard !holdOff else {
                // Right after picking a scene the only news we take from the lamp is whether it animates.
                if case .scene(let id) = light.mode, light.sceneSpeed == nil, result["sceneId"] as? Int == id {
                    light.sceneSpeed = result["speed"] as? Int
                }
                return
            }

            if let state = result["state"] as? Bool { light.isOn = state }
            // A light flashing with the music reports the flash, not the brightness the user chose.
            if let dimming = result["dimming"] as? Int, !pulsing.contains(mac) {
                light.dimming = brightness(reported: dimming, for: mac, isOn: light.isOn)
            }

            let sceneId = result["sceneId"] as? Int ?? 0
            if sceneId > 0 {
                light.mode = .scene(id: sceneId)
                light.sceneSpeed = result["speed"] as? Int
            } else if let kelvin = result["temp"] as? Int {
                light.mode = .white(kelvin: kelvin)
            } else if let r = result["r"] as? Int, let g = result["g"] as? Int, let b = result["b"] as? Int {
                let white = (result["c"] as? Int ?? 0) + (result["w"] as? Int ?? 0)
                light.softness = min((white + 1) / 2, 100)
                // A lamp running one of our flows just reports whatever colour the flow last sent.
                if let run = self.flowRuns[mac] {
                    light.mode = .flow(id: run.id)
                } else {
                    light.mode = .color(r: r, g: g, b: b)
                }
            }
        }

        let module = lights.first { $0.mac == mac }?.module
        if isNew || module == nil {
            transport?.send(["method": "getSystemConfig", "params": [String: Any]()], to: ip)
            transport?.send(["method": "getModelConfig", "params": [String: Any]()], to: ip)
            persistKnownLights()
        }
        now = Date()
    }

    private func applyModelConfig(_ result: [String: Any], ip: String) {
        // cctRange is [min, warmest native, coolest native, max].
        guard let range = result["cctRange"] as? [Int], let low = range.first, let high = range.last, low < high,
              let mac = lights.first(where: { $0.ip == ip })?.mac
        else { return }
        update(mac) {
            $0.minKelvin = low
            $0.maxKelvin = high
        }
    }

    private func update(_ mac: String, _ change: (inout Light) -> Void) {
        guard let index = lights.firstIndex(where: { $0.mac == mac }) else { return }
        var light = lights[index]
        change(&light)
        // Anything that takes the lamp out of flow mode (a preset, another colour, another app) ends the flow.
        if case .scene = light.mode {} else { light.sceneSpeed = nil }
        if case .scene(let id) = light.mode, id == whiteScenes[mac]?.id {} else if whiteScenes.removeValue(forKey: mac) != nil {
            DispatchQueue.main.async { [weak self] in self?.flowsChanged() }
        }
        if case .flow = light.mode {} else {
            light.flowColor = nil
            if light.mode != .unknown, flowRuns.removeValue(forKey: mac) != nil { flowsChanged() }
        }
        if light != lights[index] {
            if light.mode != lights[index].mode {
                peekedPanels.removeValue(forKey: mac)
            }
            lights[index] = light
        }
    }

    private func sortLights() {
        lights.sort { name(for: $0).localizedStandardCompare(name(for: $1)) == .orderedAscending }
    }

    // MARK: - Persistence

    /// Remembered lights show up immediately (as offline) even before they answer.
    private func persistKnownLights() {
        let known = lights.map { light -> [String: String] in
            var entry = ["mac": light.mac, "ip": light.ip, "module": light.module ?? "", "kind": light.kind.rawValue,
                         "methods": light.methods.sorted().joined(separator: " ")]
            // A studio light can't be asked what it shows, so the last state it was given is kept.
            if light.kind == .studio {
                entry["on"] = light.isOn ? "1" : "0"
                entry["dimming"] = String(light.dimming)
                if case .white(let kelvin) = light.mode { entry["kelvin"] = String(kelvin) }
                if let base = whiteScenes[light.mac]?.base { entry["kelvin"] = String(base) }
            }
            return entry
        }
        UserDefaults.standard.set(known, forKey: Self.knownKey)
    }

    private func restoreKnownLights() {
        guard let known = UserDefaults.standard.array(forKey: Self.knownKey) as? [[String: String]] else { return }
        for entry in known {
            guard let mac = entry["mac"], let ip = entry["ip"] else { continue }
            var light: Light
            switch LightKind(rawValue: entry["kind"] ?? "") {
            case .yeelight: light = .yeelight(key: mac, ip: ip)
            case .studio:
                guard let remote = StudioRemote(key: mac) else { continue }
                light = .studio(remote)
                light.isOn = entry["on"] == "1"
                light.dimming = Int(entry["dimming"] ?? "") ?? 100
                if let kelvin = Int(entry["kelvin"] ?? "") { light.mode = .white(kelvin: kelvin) }
            default: light = Light(mac: mac, ip: ip)
            }
            light.module = entry["module"].flatMap { $0.isEmpty ? nil : $0 }
            light.methods = Set((entry["methods"] ?? "").split(separator: " ").map(String.init))
            light.lastSeen = .distantPast
            lights.append(light)
        }
        sortLights()

        // A flow that was running when the app quit resumes if the lamp is still showing a colour.
        let defaults = UserDefaults.standard
        softnessChoice = defaults.dictionary(forKey: Self.softnessKey) as? [String: Int] ?? [:]
        let saved = defaults.dictionary(forKey: Self.flowsKey) as? [String: String] ?? [:]
        for light in lights {
            guard light.supportsColor, let flow = saved[light.mac].flatMap(LightFlow.named) else { continue }
            flowRuns[light.mac] = (flow.id, freePlace(for: light, in: flow))
            flowClocks[flow.id] = (0, Date())
        }
        flowSpeed = defaults.dictionary(forKey: Self.flowSpeedKey) as? [String: Int] ?? [:]
        if !flowRuns.isEmpty { flowsChanged() }
    }
}
