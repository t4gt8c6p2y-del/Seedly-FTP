import SwiftUI
import AVFoundation
import MobileVLCKit

@MainActor
final class PlayerModel: ObservableObject {
    let player = VLCMediaPlayer()
    let surface = UIView()
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var playing = false
    @Published var ahead: Double = 0
    @Published var error: String?

    private var media: VLCMedia?
    private var cache: StreamCache?
    private var server: StreamServer?
    private var ticker: Task<Void, Never>?
    private var resume: Double?
    private var subtitle: URL?
    private var key = ""
    private var closed = false
    var scrubbing = false

    func start(_ file: RemoteFile) async {
        do {
            guard let server = Server.find(file.server) else { throw FTPError("Ce serveur n’existe plus.") }
            key = "pos:" + server.host + file.path
            let saved = UserDefaults.standard.double(forKey: key)
            resume = saved > 0 ? saved : nil
            var size = file.size
            if size <= 0 {
                let reply = try await FTPSession.use(server) { try await $0.run("SIZE \(file.path)", [213]) }
                size = Int64(reply.dropFirst(4)) ?? 0
            }
            guard size > 0 else { throw FTPError("Fichier vide ou taille inconnue.") }
            let cache = try StreamCache(server: server, path: file.path, size: size)
            let proxy = try StreamServer(cache: cache)
            self.cache = cache
            self.server = proxy
            let url = try await proxy.start()
            await cache.start(minutes: UserDefaults.standard.object(forKey: "window") as? Int ?? 5)
            if closed { return stop() }
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let media = VLCMedia(url: url)
            self.media = media
            player.drawable = surface
            self.media?.addOption(":network-caching=400")
            player.media = media
            player.play()
            // Les sous-titres sont cherchés sans retarder la vidéo.
            Task { [weak self] in
                let found = await self?.findSubtitle(for: file, on: server)
                self?.subtitle = found
            }
            UIApplication.shared.isIdleTimerDisabled = true
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.tick()
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func findSubtitle(for file: RemoteFile, on server: Server) async -> URL? {
        do {
            // La liste en cache évite une requête avant de lancer la vidéo.
            var files = ListingCache.load(server.id, file.parent)?.files
            if files == nil { files = try await FTPSession.use(server) { try await $0.list(file.parent) } }
            let base = (file.name as NSString).deletingPathExtension
            guard let sub = files?.first(where: {
                !$0.isDirectory && $0.name.hasPrefix(base) && ["srt", "ass", "ssa", "vtt"].contains($0.ext)
            }) else { return nil }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sub." + sub.ext)
            try await FTPSession.use(server) { try await $0.download(sub, to: url) { _ in } }
            return url
        } catch {
            return nil
        }
    }

    private func tick() async {
        guard let cache else { return }
        duration = Double(media?.length.intValue ?? 0) / 1000
        playing = player.isPlaying
        if duration > 0 && playing {
            if let position = resume {
                player.position = Float(position)
                resume = nil
                time = position * duration
            } else if !scrubbing {
                time = Double(player.time.intValue) / 1000
            }
            if let url = subtitle {
                player.addPlaybackSlave(url, type: .subtitle, enforce: true)
                subtitle = nil
            }
        }
        if player.state == .error { error = "Lecture impossible." }
        do {
            let position = duration > 0 ? (resume ?? time / duration) : 0
            let window = UserDefaults.standard.object(forKey: "window") as? Int ?? 5
            ahead = try await cache.update(position: position, duration: duration, minutes: window)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func toggle() {
        if player.isPlaying { player.pause() } else { player.play() }
        playing.toggle()
    }

    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        time = min(max(0, seconds), duration - 1)
        player.position = Float(time / duration)
    }

    func tracks(audio: Bool) -> [(id: Int32, name: String)] {
        let ids = (audio ? player.audioTrackIndexes : player.videoSubTitlesIndexes) as? [NSNumber] ?? []
        let names = (audio ? player.audioTrackNames : player.videoSubTitlesNames) as? [String] ?? []
        return zip(ids, names).map { (id: $0.int32Value, name: $1) }
    }

    func stop() {
        closed = true
        if duration > 0 {
            let position = time / duration
            if position > 0.02 && position < 0.95 { UserDefaults.standard.set(position, forKey: key) }
            else if position >= 0.95 { UserDefaults.standard.removeObject(forKey: key) }
        }
        ticker?.cancel()
        player.stop()
        server?.stop()
        let old = cache
        cache = nil
        Task { await old?.stop() }
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

struct VideoSurface: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

func clock(_ seconds: Double) -> String {
    let s = Int(max(0, seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

struct PlayerScreen: View {
    let file: RemoteFile
    @StateObject private var model = PlayerModel()
    @Environment(\.dismiss) private var dismiss
    @State private var controls = true

    private var isAudio: Bool { ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma"].contains(file.ext) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(view: model.surface).ignoresSafeArea().allowsHitTesting(false)
            if isAudio { Image(systemName: "music.note").font(.system(size: 90)).foregroundStyle(.secondary) }
            if let error = model.error {
                Text(error).multilineTextAlignment(.center).padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16)).padding()
            } else if !model.playing && model.duration == 0 {
                ProgressView("Ouverture…").controlSize(.large)
            }
            if controls || model.error != nil { overlay }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { controls.toggle() } }
        .preferredColorScheme(.dark)
        .task { await model.start(file) }
        .onDisappear { model.stop() }
    }

    private var overlay: some View {
        VStack {
            HStack {
                Button { dismiss() } label: { Image(systemName: "xmark").padding(10) }
                    .background(.ultraThinMaterial, in: Circle())
                Text(file.name).font(.subheadline).lineLimit(1)
                Spacer()
                Menu {
                    Menu("Audio") {
                        ForEach(model.tracks(audio: true), id: \.id) { track in
                            Button(track.name) { model.player.currentAudioTrackIndex = track.id }
                        }
                    }
                    Menu("Sous-titres") {
                        ForEach(model.tracks(audio: false), id: \.id) { track in
                            Button(track.name) { model.player.currentVideoSubTitleIndex = track.id }
                        }
                    }
                } label: { Image(systemName: "captions.bubble").padding(10) }
                    .background(.ultraThinMaterial, in: Circle())
            }
            Spacer()
            HStack(spacing: 48) {
                Button { model.seek(to: model.time - 10) } label: { Image(systemName: "gobackward.10") }
                Button { model.toggle() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 44)).frame(width: 60)
                }
                Button { model.seek(to: model.time + 10) } label: { Image(systemName: "goforward.10") }
            }
            .font(.title)
            Spacer()
            VStack(spacing: 4) {
                Slider(value: $model.time, in: 0...max(model.duration, 1)) { editing in
                    model.scrubbing = editing
                    if !editing { model.seek(to: model.time) }
                }
                HStack {
                    Text(clock(model.time))
                    Spacer()
                    Text("\(clock(model.ahead)) d’avance")
                    Spacer()
                    Text(clock(model.duration))
                }
                .font(.caption.monospacedDigit())
            }
            .padding()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
        .padding()
        .tint(.white)
        .foregroundStyle(.white)
    }
}
