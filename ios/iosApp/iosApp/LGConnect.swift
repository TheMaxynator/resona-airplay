import SwiftUI
import AVFoundation
import Security
import Combine

@MainActor
enum LGArtwork {
    static func dataURL(_ image: UIImage) -> String? {
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else { return nil }
        // Renderer defaults follow the phone's screen scale. A 500-point image on a
        // 3x iPhone was 1500px and could silently exceed the receiver's size limit.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        for side in [500.0, 400.0, 320.0, 240.0] {
            let size = CGSize(width: side, height: side)
            let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.black.setFill(); context.fill(CGRect(origin: .zero, size: size))
                let scale = min(size.width / image.size.width, size.height / image.size.height)
                let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
                                      width: drawn.width, height: drawn.height))
            }
            for quality in [0.8, 0.6, 0.4] {
                if let jpeg = rendered.jpegData(compressionQuality: quality), jpeg.count <= 150_000 {
                    return "data:image/jpeg;base64," + jpeg.base64EncodedString()
                }
            }
        }
        return nil
    }
}

struct LGPreparedQueue: Decodable {
    struct Track: Decodable {
        let id: String; let url: String; let title: String; let artist: String
        let artworkUrl: String?; let duration: Double
        let waveformUrl: String?
        let sourceId: String?
        let chapterText: String?
        var payload: [String: Any] {
            ["id": id, "sourceId": sourceId ?? "", "url": url, "title": title, "artist": artist, "artworkRemoteUrl": artworkUrl ?? "",
             "artworkUrl": artworkUrl ?? "", "waveformUrl": waveformUrl ?? "", "chapterText": String((chapterText ?? "").prefix(16000)), "duration": TVPlaybackModel.validTime(duration)]
        }
    }
    let sourceId: String
    let tracks: [Track]
    let index: Int
    let skipped: Int
    let truncated: Bool
}

// Foundation notifications keep the native test host independent of Compose.
// Kotlin resolves the real queue with the signed-in account, without starting a
// second player or exporting API credentials to the television.
@MainActor
private final class LGQueueRequest {
    private var continuation: CheckedContinuation<LGPreparedQueue, Error>?
    private var observer: NSObjectProtocol?
    private var timeout: Task<Void, Never>?
    private let id = UUID().uuidString
    init(_ continuation: CheckedContinuation<LGPreparedQueue, Error>) { self.continuation = continuation }
    static func prepare(sourceID: String, streamURL: String) async throws -> LGPreparedQueue {
        try await withCheckedThrowingContinuation { continuation in
            LGQueueRequest(continuation).start(sourceID: sourceID, streamURL: streamURL)
        }
    }
    private func start(sourceID: String, streamURL: String) {
        observer = NotificationCenter.default.addObserver(forName: Notification.Name("ResonaTVQueueReply"), object: nil, queue: .main) { [self] note in
            let requestID = note.userInfo?["requestId"] as? String
            let error = note.userInfo?["error"] as? String
            let json = note.userInfo?["json"] as? String
            Task { @MainActor in
                guard requestID == id else { return }
                if let error { finish(.failure(LGConnectError.message(error))); return }
                do {
                    guard let json else { throw LGConnectError.message("The queue could not be prepared.") }
                    finish(.success(try JSONDecoder().decode(LGPreparedQueue.self, from: Data(json.utf8))))
                } catch { finish(.failure(error)) }
            }
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            self?.finish(.failure(LGConnectError.message("Preparing the queue took too long. Keep Resona open and try again.")))
        }
        NotificationCenter.default.post(name: Notification.Name("ResonaTVQueueRequest"), object: nil,
                                        userInfo: ["requestId": id, "sourceId": sourceID, "streamUrl": streamURL])
    }
    private func finish(_ result: Result<LGPreparedQueue, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil
        timeout?.cancel(); timeout = nil
        continuation.resume(with: result)
    }
}

struct LGPlaybackSnapshot: Codable {
    struct Chapter: Codable { let position: Double; let title: String }
    struct Bookmark: Codable, Identifiable { let id: String; let position: Double; let label: String }
    struct SleepTimer: Codable { let mode: String; let deadline: Double?; let trackId: String? }
    struct SessionTools: Codable { let resumePosition: Double; let bookmarks: [Bookmark]; let sleepTimer: SleepTimer? }
    struct Track: Codable {
        let id: String; let title: String; let artist: String
        let sourceId: String?; let artworkUrl: String?; let artworkRemoteUrl: String?
        let duration: Double?; let waveformUrl: String?
        let chapters: [Chapter]?
    }
    struct Preferences: Codable { let layout: String; let dim: Double; let progress: Bool }
    struct Capabilities: Codable { let queueEditing: Bool?; let persistentPairing: Bool?; let sessionTools: Bool? }
    let generation: Int
    let appliedSequence: Int?
    let receiverOnline: Bool
    let state: String
    let track: Track?
    let position: Double
    let duration: Double
    let error: String
    let preferences: Preferences
    let index: Int?
    var queue: [Track]?
    let queueVersion: String?
    let queueRevision: Int?
    let capabilities: Capabilities?
    let session: SessionTools?

    // Only the matching receiver instance may supply a queue delta. The version
    // includes its boot identity so revision 1 after a restart is never reused.
    mutating func restoreQueue(from previous: LGPlaybackSnapshot?) throws {
        guard queue == nil, let version = queueVersion else { return }
        guard version == previous?.queueVersion, let cached = previous?.queue else {
            throw LGConnectError.message("The TV queue changed. Reconnect and try again.")
        }
        queue = cached
    }

    func transport(_ type: String) -> [String: Any] {
        var body: [String: Any] = ["type": type, "generation": generation]
        if let track { body["trackId"] = track.id }
        return body
    }
}

enum LGConnectError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

@MainActor
final class LGConnectClient: ObservableObject {
    static let shared = LGConnectClient()
    @Published var address = UserDefaults.standard.string(forKey: "tv.lgAddress") ?? ""
    @Published var code = ""
    @Published private(set) var paired = false
    @Published private(set) var busy = false
    @Published private(set) var message = "Open Resona TV on your LG, then enter its address and pairing code." { didSet { publishRemoteState() } }
    @Published private(set) var snapshot: LGPlaybackSnapshot? { didSet { publishRemoteState() } }
    @Published private(set) var controlsTV = false { didSet {
        UserDefaults.standard.set(controlsTV, forKey: "tv.lgControlsTV"); publishRemoteState()
    } }
    @Published private(set) var reachable = false { didSet { if oldValue != reachable { publishRemoteState() } } }
    private var publishedQueueVersion: String?
    private var commandObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var nextRefresh = Date.distantPast
    private var refreshFailures = 0
    private let session: URLSession
    private var baseURL: URL?
    private var token = ""
    private var timer: Timer?
    private var refreshing = false
    private var isCasting = false
    private weak var castPlayer: AVPlayer?
    private weak var castItem: AVPlayerItem?
    private var rateObservation: NSKeyValueObservation?
    private var artworkObservation: AnyCancellable?
    private var artworkTask: Task<Void, Never>?
    private var artworkRevision = 0
    private var sentArtwork: UIImage?
    private let prepareQueue: (String, String) async throws -> LGPreparedQueue

    init(session: URLSession = .shared, prepareQueue: ((String, String) async throws -> LGPreparedQueue)? = nil) {
        self.session = session
        self.prepareQueue = prepareQueue ?? { try await LGQueueRequest.prepare(sourceID: $0, streamURL: $1) }
    }
    deinit {
        timer?.invalidate()
        if let commandObserver { NotificationCenter.default.removeObserver(commandObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    private func publishRemoteState() {
        var value: [String: Any] = ["active": controlsTV, "online": reachable && paired && snapshot?.receiverOnline == true, "message": message]
        // The Compose player needs no chapters, bookmarks, artwork bytes or
        // stream links. Keep those out of the once-per-second notification.
        func item(_ track: LGPlaybackSnapshot.Track) -> [String: Any] {
            ["id": track.id, "sourceId": track.sourceId ?? "", "title": track.title,
             "artist": track.artist, "duration": track.duration ?? 0,
             "artworkUrl": track.artworkRemoteUrl?.isEmpty == false ? (track.artworkRemoteUrl ?? "") : (track.artworkUrl ?? ""),
             "waveformUrl": track.waveformUrl ?? ""]
        }
        if controlsTV, let snapshot {
            value["track"] = NSNull()
            if let track = snapshot.track { value["track"] = item(track) }
            value["state"] = snapshot.state; value["index"] = snapshot.index ?? -1
            value["position"] = snapshot.position; value["duration"] = snapshot.duration
            value["generation"] = snapshot.generation
            value["queueRevision"] = snapshot.queueRevision ?? -1
            value["queueVersion"] = snapshot.queueVersion
            if snapshot.queueVersion == nil || snapshot.queueVersion != publishedQueueVersion {
                value["queue"] = snapshot.queue?.map(item)
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: value), let json = String(data: data, encoding: .utf8) else { return }
        publishedQueueVersion = controlsTV ? snapshot?.queueVersion : nil
        NotificationCenter.default.post(name: Notification.Name("ResonaTVRemoteState"), object: nil, userInfo: ["json": json])
    }

    func useTVInPlayer() {
        let player = TVPlaybackModel.shared.player
        player?.pause(); castPlayer = player; castItem = player?.currentItem; isCasting = true
        controlsTV = true
        message = reachable ? "Playing on LG TV. Controls and queue now follow the television." : "Reconnecting to LG TV. Open Resona TV on the television."
    }

    func returnToPhone() async {
        guard !busy, controlsTV else { return }
        guard let original = snapshot, let track = original.track, let source = track.sourceId, (Int64(source) ?? 0) > 0 else {
            message = "Open the original online track on your iPhone to play it locally."; return
        }
        busy = true; defer { busy = false }
        do {
            let reply: CommandReply = try await request("/api/command", body: original.transport("pause"))
            guard reply.accepted, reply.generation == original.generation else {
                throw LGConnectError.message("The TV track changed. Try again.")
            }
            // A successful POST acknowledges the command, not the decoder.
            // Wait for the TV to finish pausing and send its actual time.
            let paused = try await waitFor(reply, state: .paused, trackID: track.id)
            guard paused.track?.sourceId == source else { throw LGConnectError.message("The TV track changed. Try again.") }
            controlsTV = false; isCasting = false; rateObservation = nil
            artworkObservation?.cancel(); artworkTask?.cancel()
            NotificationCenter.default.post(name: Notification.Name("ResonaTVReturnLocal"), object: nil,
                userInfo: ["sourceId": source, "title": track.title, "artist": track.artist,
                           "artworkUrl": track.artworkRemoteUrl ?? track.artworkUrl ?? "", "position": paused.position])
            message = "Playback returned to your iPhone."
        } catch let error as LGConnectError { message = error.localizedDescription }
        catch { message = "The TV could not be paused. Reconnect before returning playback to your iPhone." }
    }

    private func receiveRemoteCommand(_ json: String) async {
        guard let data = json.data(using: .utf8), let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = body["type"] as? String else { return }
        if type == "notice" { message = body["message"] as? String ?? ""; return }
        if type == "return-local" { await returnToPhone(); return }
        guard paired, controlsTV, !busy else { message = "Reconnect to your LG before using its controls."; return }
        if type.hasPrefix("queue-") && snapshot?.capabilities?.queueEditing != true {
            message = "Update Resona TV to use the shared queue."; return
        }
        do {
            let _: CommandReply = try await request("/api/command", body: body)
            if type == "queue-add" { message = "Added to the TV queue." }
            else if type == "load" { message = "Playing on LG TV." }
            await refresh(force: true)
        } catch {
            message = error.localizedDescription
            await refresh(force: true)
        }
    }

    static func receiverURL(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: value.contains("://") ? value : "http://" + value),
              components.scheme == "http", components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              ["", "/", "/remote"].contains(components.path), let host = components.host else {
            throw LGConnectError.message("Enter the TV's local IPv4 address, such as 192.168.1.50.")
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard parts.count == 4, numbers.count == 4, numbers.allSatisfy({ (0...255).contains($0) }),
              zip(parts, numbers).allSatisfy({ String($0.1) == String($0.0) }),
              numbers[0] == 10 || (numbers[0] == 192 && numbers[1] == 168) || (numbers[0] == 172 && (16...31).contains(numbers[1])) else {
            throw LGConnectError.message("Use a private home-network IPv4 address for your LG TV.")
        }
        let port = components.port ?? 42700
        guard (1...65535).contains(port), let url = URL(string: "http://\(host):\(port)") else {
            throw LGConnectError.message("The TV address contains an invalid port.")
        }
        return url
    }

    func start() {
        guard timer == nil else { publishedQueueVersion = nil; publishRemoteState(); return }
        commandObserver = NotificationCenter.default.addObserver(forName: Notification.Name("ResonaTVRemoteCommand"), object: nil, queue: .main) { [weak self] note in
            guard let json = note.userInfo?["json"] as? String else { return }
            Task { @MainActor in await self?.receiveRemoteCommand(json) }
        }
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refresh(force: true) }
        }
        if let url = try? Self.receiverURL(address) {
            baseURL = url; token = storedToken(url)
            paired = !token.isEmpty
        }
        controlsTV = paired && UserDefaults.standard.bool(forKey: "tv.lgControlsTV")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard UIApplication.shared.applicationState == .active else { return }
                await self?.refresh()
            }
        }
        publishRemoteState()
        Task { await refresh(force: true) }
    }

    private func request<T: Decodable>(_ route: String, body: [String: Any]? = nil, method: String? = nil, authenticated: Bool = true) async throws -> T {
        guard let baseURL, let url = URL(string: route, relativeTo: baseURL) else { throw LGConnectError.message("Enter the TV address first.") }
        let expectedURL = baseURL, expectedToken = token
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authenticated { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes) }
        let (data, response) = try await session.data(for: request)
        guard self.baseURL == expectedURL, token == expectedToken else { throw CancellationError() }
        guard let response = response as? HTTPURLResponse else { throw LGConnectError.message("The TV did not return a valid response.") }
        guard (200...299).contains(response.statusCode) else {
            if authenticated && response.statusCode == 401 && self.baseURL == expectedURL && token == expectedToken { paired = false; token = ""; reachable = false; removeToken(baseURL) }
            let failure = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw LGConnectError.message(failure?["error"] as? String ?? "The TV could not complete the request.")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private struct PairReply: Decodable { let token: String; let `protocol`: Int }
    private struct CommandReply: Decodable { let accepted: Bool; let generation: Int; let sequence: Int? }
    private struct AcceptedReply: Decodable { let accepted: Bool }

    private func readState() async throws -> LGPlaybackSnapshot {
        let previous = snapshot
        var route = "/api/state?compact=1"
        if let version = previous?.queueVersion, previous?.queue != nil,
           version.range(of: #"^[a-f0-9]{16}:[0-9]+:[0-9]+$"#, options: .regularExpression) != nil {
            route += "&knownQueue=" + version
        }
        var state: LGPlaybackSnapshot = try await request(route)
        try state.restoreQueue(from: previous)
        return state
    }

    func pair() async {
        guard !busy, !paired else { return }; busy = true; defer { busy = false }
        do {
            baseURL = try Self.receiverURL(address)
            let pin = code.replacingOccurrences(of: " ", with: "")
            guard pin.count == 6, pin.allSatisfy({ "0123456789".contains($0) }) else { throw LGConnectError.message("Enter the six-digit code shown on your TV.") }
            let reply: PairReply = try await request("/api/pair", body: ["code": pin, "name": "Resona iPhone"], authenticated: false)
            guard reply.`protocol` == 1, reply.token.count == 64 else { throw LGConnectError.message("The TV receiver uses an unsupported protocol.") }
            snapshot = nil; refreshFailures = 0; nextRefresh = .distantPast
            token = reply.token; paired = true; code = ""
            UserDefaults.standard.set(address, forKey: "tv.lgAddress")
            if let baseURL { storeToken(token, baseURL) }
            message = "Connected to your LG TV."
            let remote = try await readState(); snapshot = remote; reachable = true
        } catch { message = error.localizedDescription }
    }

    func refresh(force: Bool = false) async {
        guard paired, !busy, !refreshing, force || Date() >= nextRefresh else { return }
        refreshing = true; defer { refreshing = false }
        let expectedToken = token
        do {
            let remote = try await readState()
            guard expectedToken == token, !busy else { return }
            refreshFailures = 0; nextRefresh = .distantPast
            snapshot = remote; reachable = true
            if isCasting, let player = castPlayer, player.rate > 0 {
                if remote.track != nil {
                    let _: CommandReply = try await request("/api/command", body: remote.transport("pause"))
                }
                isCasting = false; controlsTV = false
                message = "Playback returned to your iPhone."
            } else if !remote.receiverOnline { message = "Open Resona TV on the television." }
            else if !remote.error.isEmpty { message = remote.error }
            else if message.hasPrefix("Reconnecting") { message = "Reconnected to LG TV." }
        } catch {
            guard !busy, expectedToken == token || !paired else { return }
            reachable = false; refreshFailures += 1
            nextRefresh = Date().addingTimeInterval(min(15, pow(2, Double(min(refreshFailures, 4)))))
            message = paired ? "Reconnecting to LG TV. Playback continues there; open Resona TV if needed." : "Pair this iPhone again using the code on your LG."
        }
    }

    func command(_ type: String, position: Double? = nil, layout: String? = nil, values: [String: Any] = [:]) async {
        guard paired, !busy else { return }
        do {
            var body = values; body["type"] = type
            if let remote = snapshot, ["pause", "play", "next", "previous", "seek", "retry"].contains(type) ||
                (type == "sleep" && values["mode"] as? String == "end-track") {
                body.merge(remote.transport(type)) { captured, _ in captured }
            }
            if let position { body["position"] = max(0, position.isFinite ? position : 0) }
            if let layout { body["preferences"] = ["layout": layout] }
            let _: CommandReply = try await request("/api/command", body: body)
            await refresh(force: true)
        } catch { message = error.localizedDescription }
    }

    func sessionCommand(_ type: String, values: [String: Any] = [:]) async {
        guard let remote = snapshot, remote.capabilities?.sessionTools == true, let track = remote.track else { return }
        var body = values; body["generation"] = remote.generation; body["trackId"] = track.id
        await command(type, values: body)
    }

    private enum TargetState { case prepared, playing, paused }
    @discardableResult
    private func waitFor(_ command: CommandReply, state: TargetState, trackID: String) async throws -> LGPlaybackSnapshot {
        let deadline = Date().addingTimeInterval(state == .paused ? 6 : 14)
        repeat {
            let remote = try await readState()
            snapshot = remote
            guard remote.generation == command.generation, remote.track?.id == trackID else { throw LGConnectError.message("The selected TV track changed. Try again.") }
            guard remote.receiverOnline else { throw LGConnectError.message("Open Resona TV on the television.") }
            if remote.state == "error" { throw LGConnectError.message(remote.error.isEmpty ? "The TV cannot play this stream." : remote.error) }
            // Older TVs omit appliedSequence. Keep state-based verification for those.
            if (remote.appliedSequence ?? Int.max) >= (command.sequence ?? 0) {
                switch state {
                case .prepared where ["ready", "paused", "playing"].contains(remote.state): return remote
                case .playing where remote.state == "playing": return remote
                case .paused where ["paused", "ended"].contains(remote.state): return remote
                default: break
                }
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        } while Date() < deadline
        throw LGConnectError.message("The TV is not ready. If prompted, press OK on the TV remote and try again.")
    }

    func sendCurrentTrack(_ model: TVPlaybackModel) async {
        guard paired, !busy else { return }
        guard model.hasTrack, let player = model.player, let item = player.currentItem,
              let asset = item.asset as? AVURLAsset, let scheme = asset.url.scheme,
              ["https", "http"].contains(scheme) else {
            message = "Choose an online track. Files stored only on the iPhone cannot be sent directly to the TV."; return
        }
        busy = true; message = "Preparing your queue for LG. Keep Resona open…"
        var pausedHere = false, wasPlaying = false
        var prepared: LGPlaybackSnapshot?
        let expectedRevision = snapshot?.queueRevision
        defer { busy = false }
        do {
            let sourceID = model.trackID
            let queue = try await prepareQueue(sourceID, asset.url.absoluteString)
            guard player.currentItem === item, model.trackID == sourceID,
                  queue.sourceId == sourceID, !queue.tracks.isEmpty, queue.tracks.count <= 100,
                  queue.tracks.indices.contains(queue.index) else {
                throw LGConnectError.message("The iPhone queue changed. Send it again.")
            }
            var tracks = queue.tracks.map(\.payload)
            let trackID = queue.tracks[queue.index].id
            let art = model.artwork
            var encoded = art.flatMap(LGArtwork.dataURL)
            if let encoded { tracks[queue.index]["artworkUrl"] = encoded }
            else if !model.artworkURL.isEmpty { tracks[queue.index]["artworkUrl"] = model.artworkURL }
            message = "Preparing \(tracks.count) track(s) on your LG…"
            var load: [String: Any] = ["type": "load", "tracks": tracks, "index": queue.index, "autoplay": false]
            load["queueRevision"] = expectedRevision
            // A full queue plus a large JPEG can exceed the receiver's 512 KiB
            // request cap. Transfer the cover separately using the late-art path.
            if encoded != nil, try JSONSerialization.data(withJSONObject: load, options: .withoutEscapingSlashes).count > 524288 {
                encoded = nil
                tracks[queue.index]["artworkUrl"] = queue.tracks[queue.index].artworkUrl ?? ""
                load["tracks"] = tracks
            }
            let loaded: CommandReply = try await request("/api/command", body: load)
            let target = try await waitFor(loaded, state: .prepared, trackID: trackID)
            prepared = target
            guard player.currentItem === item else { throw LGConnectError.message("The iPhone track changed. Send the new track again.") }
            wasPlaying = player.rate > 0
            let position = TVPlaybackModel.validTime(player.currentTime().seconds)
            player.pause(); pausedHere = true
            var seek = target.transport("seek"); seek["position"] = position
            let _: CommandReply = try await request("/api/command", body: seek)
            let playing: CommandReply = try await request("/api/command", body: target.transport("play"))
            try await waitFor(playing, state: .playing, trackID: trackID)
            guard player.currentItem === item && player.rate == 0 else { throw LGConnectError.message("Playback changed on your iPhone. Send the track again.") }
            castPlayer = player; castItem = item; isCasting = true; reachable = true; controlsTV = true
            artworkObservation?.cancel(); artworkTask?.cancel(); artworkRevision = 0
            sentArtwork = encoded == nil ? nil : art
            artworkObservation = model.$artwork.sink { [weak self, weak model, weak item] image in
                guard let self, let model, let item, self.isCasting,
                      self.castItem === item, self.castPlayer?.currentItem === item,
                      model.player?.currentItem === item else { return }
                self.updateArtwork(image, generation: loaded.generation, trackID: trackID)
            }
            rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
                guard player.rate > 0 else { return }
                Task { @MainActor in await self?.refresh() }
            }
            message = "Playing on your LG. \(tracks.count) track(s) in the TV queue."
            if queue.skipped > 0 { message += " \(queue.skipped) unavailable track(s) skipped." }
            if queue.truncated { message += " The TV queue contains up to 100 tracks around the selected track." }
        } catch {
            if pausedHere, let prepared {
                if snapshot?.generation == prepared.generation {
                    let _: CommandReply? = try? await request("/api/command", body: prepared.transport("pause"))
                }
                if wasPlaying && player.currentItem === item && player.rate == 0 { player.play() }
            }
            isCasting = false; message = error.localizedDescription
        }
    }

    private func updateArtwork(_ image: UIImage?, generation: Int, trackID: String) {
        // A nil image is usually an in-flight download; keep the HTTP cover until
        // the real image arrives. Explicit cover clearing is handled on load.
        guard let image, image !== sentArtwork, let encoded = LGArtwork.dataURL(image) else { return }
        artworkTask?.cancel(); artworkRevision += 1
        let revision = artworkRevision
        artworkTask = Task { [weak self] in
            guard let self else { return }
            do {
                let _: CommandReply = try await request("/api/command", body: ["type": "artwork", "generation": generation,
                    "trackId": trackID, "artworkRevision": revision, "artworkUrl": encoded])
                if !Task.isCancelled { sentArtwork = image }
            } catch { /* The remote URL remains available; audio must keep playing. */ }
        }
    }

    func disconnect() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        let _: AcceptedReply? = try? await request("/api/session", method: "DELETE")
        if let baseURL { removeToken(baseURL) }
        token = ""; paired = false; controlsTV = false; reachable = false; snapshot = nil; isCasting = false; rateObservation = nil
        artworkObservation?.cancel(); artworkObservation = nil; artworkTask?.cancel(); artworkTask = nil; sentArtwork = nil
        message = "Disconnected. Music already playing on the TV continues there."
    }
    func leaveTVControls() {
        guard !busy else { return }
        controlsTV = false; isCasting = false; rateObservation = nil
        artworkObservation?.cancel(); artworkTask?.cancel(); sentArtwork = nil
        message = "Controls are back on iPhone. Playback on the LG has not been changed."
    }
    private func keychainQuery(_ url: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.themaxynator.resona.lgconnect", kSecAttrAccount as String: url.absoluteString]
    }
    private func storedToken(_ url: URL) -> String {
        var query = keychainQuery(url); query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    private func storeToken(_ token: String, _ url: URL) {
        removeToken(url); var query = keychainQuery(url)
        query[kSecValueData as String] = Data(token.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
    private func removeToken(_ url: URL) { SecItemDelete(keychainQuery(url) as CFDictionary) }
}

@MainActor
struct LGConnectSettings: View {
    @ObservedObject var model: TVPlaybackModel
    @StateObject private var client = LGConnectClient.shared
    @State private var position = 0.0
    @State private var seeking = false
    var body: some View {
        Section("LG TV Connect") {
            TextField("TV address, e.g. 192.168.1.50", text: $client.address)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.numbersAndPunctuation)
                .disabled(client.paired || client.busy)
            if !client.paired {
                TextField("Six-digit TV pairing code", text: $client.code).keyboardType(.numberPad)
                Button("Connect to LG") { Task { await client.pair() } }.disabled(client.busy)
            } else {
                Button("Reconnect now") { Task { await client.refresh(force: true) } }
                if let track = client.snapshot?.track { LabeledContent("Playing on LG", value: track.title) }
                if !client.controlsTV && client.snapshot?.track != nil { Button("Use LG in the player") { client.useTVInPlayer() } }
                if client.controlsTV { Button("Listen on iPhone") { Task { await client.returnToPhone() } } }
                Button("Send iPhone queue to LG") { Task { await client.sendCurrentTrack(model) } }
                    .disabled(client.busy || !model.hasTrack || (client.controlsTV && client.snapshot?.track != nil))
                HStack {
                    Button("Previous") { Task { await client.command("previous") } }
                    Spacer()
                    Button(client.snapshot?.state == "playing" ? "Pause" : "Play") {
                        Task { await client.command(client.snapshot?.state == "playing" ? "pause" : "play") }
                    }
                    Spacer()
                    Button("Next") { Task { await client.command("next") } }
                        .disabled((client.snapshot?.index ?? 0) + 1 >= (client.snapshot?.queue?.count ?? 0))
                }.buttonStyle(.borderless).disabled(client.busy || client.snapshot?.track == nil)
                if let remote = client.snapshot, let index = remote.index, let count = remote.queue?.count, count > 0 {
                    LabeledContent("TV queue", value: "\(index + 1) / \(count)")
                }
                if let remote = client.snapshot, remote.duration > 0 {
                    Slider(value: $position, in: 0...max(1, remote.duration), onEditingChanged: { editing in
                        seeking = editing
                        if !editing { Task { await client.command("seek", position: position) } }
                    }).accessibilityLabel("LG playback position")
                    HStack { Text(TVPlaybackModel.timeLabel(position)); Spacer(); Text(TVPlaybackModel.timeLabel(remote.duration)) }
                        .font(.footnote).foregroundColor(.secondary).monospacedDigit()
                    Picker("LG layout", selection: Binding(get: { remote.preferences.layout }, set: { layout in
                        Task { await client.command("preferences", layout: layout) }
                    })) {
                        ForEach(TVLayout.allCases) { Text($0.title).tag($0.rawValue) }
                        if remote.capabilities?.sessionTools == true { Text("Studio").tag("studio") }
                    }
                }
                if let remote = client.snapshot, remote.capabilities?.sessionTools == true {
                    DisclosureGroup("Session & DJ sets") { LGSessionToolsView(client: client, remote: remote) }
                }
                Button("Disconnect iPhone") { Task { await client.disconnect() } }.disabled(client.busy)
            }
            if client.controlsTV && (!client.paired || !client.reachable || client.snapshot?.receiverOnline != true ||
                (client.snapshot?.track?.sourceId ?? "").isEmpty) {
                Button("Use iPhone controls without starting audio") { client.leaveTVControls() }.disabled(client.busy)
            }
            if client.busy { ProgressView() }
            Text(client.message).font(.footnote).foregroundColor(.secondary)
            Text("Sends a snapshot of your Resona queue, up to 100 online tracks. Next, Previous and automatic advancement work on the TV. While LG is selected, the iPhone player and queue control the TV. New tracks can be added or played directly from Resona. Keep Resona open while preparing online streams.")
                .font(.footnote).foregroundColor(.secondary)
        }
        .onAppear { client.start() }
        .onReceive(client.$snapshot) { remote in if !seeking { position = remote?.position ?? 0 } }
    }
}

private struct LGSessionToolsView: View {
    @ObservedObject var client: LGConnectClient
    let remote: LGPlaybackSnapshot
    private var chapters: [LGPlaybackSnapshot.Chapter] { remote.track?.chapters ?? [] }
    private var chapterIndex: Int { chapters.lastIndex(where: { $0.position <= remote.position }) ?? -1 }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !chapters.isEmpty {
                if chapterIndex >= 0 { Text(chapters[chapterIndex].title).font(.subheadline).foregroundColor(.secondary) }
                Menu("Chapters (\(chapters.count))") {
                    ForEach(chapters.indices, id: \.self) { index in
                        Button("\(TVPlaybackModel.timeLabel(chapters[index].position)) · \(chapters[index].title)") {
                            Task { await client.sessionCommand("chapter", values: ["index": index]) }
                        }
                    }
                }
                HStack {
                    Button("Previous chapter") { Task { await client.sessionCommand("chapter", values: ["index": max(0, chapterIndex - 1)]) } }.disabled(chapterIndex <= 0)
                    Spacer()
                    Button("Next chapter") { Task { await client.sessionCommand("chapter", values: ["index": chapterIndex + 1]) } }.disabled(chapterIndex + 1 >= chapters.count)
                }.buttonStyle(.borderless)
            } else { Text("Chapters appear when a track description contains at least two labelled timestamps.").font(.footnote).foregroundColor(.secondary) }
            if let resume = remote.session?.resumePosition, resume > 0 {
                Button("Resume at \(TVPlaybackModel.timeLabel(resume))") { Task { await client.sessionCommand("resume") } }
            }
            Button("Bookmark this moment") { Task { await client.sessionCommand("bookmark-add") } }
            ForEach(remote.session?.bookmarks ?? []) { bookmark in
                HStack {
                    Button(TVPlaybackModel.timeLabel(bookmark.position) + (bookmark.label.isEmpty ? "" : " · " + bookmark.label)) {
                        Task { await client.sessionCommand("bookmark-play", values: ["id": bookmark.id]) }
                    }
                    Spacer()
                    Button { Task { await client.sessionCommand("bookmark-remove", values: ["id": bookmark.id]) } } label: { Image(systemName: "trash") }
                        .accessibilityLabel("Remove bookmark at \(TVPlaybackModel.timeLabel(bookmark.position))")
                }.buttonStyle(.borderless)
            }
            Menu("Appearance preset") {
                Button("Gallery") { Task { await client.command("preset", values: ["name": "gallery"]) } }
                Button("DJ set") { Task { await client.command("preset", values: ["name": "studio"]) } }
                Button("Night") { Task { await client.command("preset", values: ["name": "night"]) } }
            }
            Menu("Sleep timer") {
                Button("Off") { Task { await client.command("sleep", values: ["mode": "off"]) } }
                ForEach([15, 30, 60, 90], id: \.self) { minutes in
                    Button("\(minutes) minutes") { Task { await client.command("sleep", values: ["mode": "minutes", "minutes": minutes]) } }
                }
                Button("At the end of this track") { Task { await client.command("sleep", values: ["mode": "end-track"]) } }
            }
            if let timer = remote.session?.sleepTimer {
                Text(timer.mode == "end-track" ? "Audio pauses after this track." : "Audio pauses in \(max(0, Int(ceil(((timer.deadline ?? 0) / 1000 - Date().timeIntervalSince1970) / 60)))) min.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }.disabled(client.busy || !client.reachable || remote.track == nil).padding(.vertical, 8)
    }
}
