import SwiftUI
import AVKit
import MediaPlayer
import MobileVLCKit

struct Track: Identifiable, Equatable {
    let id: Int32
    let name: String
}

@MainActor
final class PlayerModel: ObservableObject {
    let player = VLCMediaPlayer()
    let surface = UIView()
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var playing = false
    @Published var ahead: Double = 0
    @Published var error: String?
    @Published var volume: Float = 0
    @Published var muted = false
    @Published var videoSize = CGSize.zero
    @Published var audioTracks: [Track] = []
    @Published var subtitleTracks: [Track] = []
    @Published var audioID: Int32 = -1
    @Published var subtitleID: Int32 = -1
    @Published var rate: Float = 1

    private var media: VLCMedia?
    private var cache: StreamCache?
    private var server: StreamServer?
    private var ticker: Task<Void, Never>?
    private var resume: Double?
    private var subtitle: URL?
    private var key = ""
    private var closed = false
    private var local = false
    private var savedAudio: Int32 = -1
    var scrubbing = false

    func start(_ file: RemoteFile) async {
        key = "pos:" + (Server.find(file.server)?.host ?? "") + file.path
        let saved = UserDefaults.standard.double(forKey: key)
        resume = saved > 0 ? saved : nil
        do {
            if let url = OfflineStore.shared.localURL(file) {
                // Copie sur l’appareil : lecture directe, sans réseau.
                local = true
                subtitle = localSubtitle(for: url)
                play(VLCMedia(url: url))
                return
            }
            guard let server = Server.find(file.server) else { throw FTPError("Ce serveur n’existe plus.") }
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
            play(VLCMedia(url: url))
            // Les sous-titres sont cherchés sans retarder la vidéo.
            Task { [weak self] in
                let found = await self?.findSubtitle(for: file, on: server)
                self?.subtitle = found
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func play(_ media: VLCMedia?) {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        self.media = media
        if !local { self.media?.addOption(":network-caching=400") }
        player.drawable = surface
        player.media = media
        player.play()
        UIApplication.shared.isIdleTimerDisabled = true
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func localSubtitle(for video: URL) -> URL? {
        let folder = video.deletingLastPathComponent()
        let base = video.deletingPathExtension().lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.first { $0.hasPrefix(base) && ["srt", "ass", "ssa", "vtt"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { folder.appendingPathComponent($0) }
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

    /// Ne publie que les vrais changements, pour ne pas redessiner les menus pour rien.
    private func update<T: Equatable>(_ path: ReferenceWritableKeyPath<PlayerModel, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private func tracks(_ ids: Any?, _ names: Any?) -> [Track] {
        let ids = ids as? [NSNumber] ?? []
        let names = names as? [String] ?? []
        return zip(ids, names).map { Track(id: $0.int32Value, name: $1) }
    }

    private func tick() async {
        update(\.duration, Double(media?.length.intValue ?? 0) / 1000)
        update(\.playing, player.isPlaying)
        update(\.volume, AVAudioSession.sharedInstance().outputVolume)
        if duration > 0 && playing {
            if let position = resume {
                player.position = Float(position)
                resume = nil
                time = position * duration
            } else if !scrubbing {
                update(\.time, Double(player.time.intValue) / 1000)
            }
            if let url = subtitle {
                player.addPlaybackSlave(url, type: .subtitle, enforce: true)
                subtitle = nil
            }
            update(\.videoSize, player.videoSize)
            update(\.audioTracks, tracks(player.audioTrackIndexes, player.audioTrackNames))
            update(\.subtitleTracks, tracks(player.videoSubTitlesIndexes, player.videoSubTitlesNames))
            update(\.audioID, player.currentAudioTrackIndex)
            update(\.subtitleID, player.currentVideoSubTitleIndex)
        }
        if player.state == .error { update(\.error, "Lecture impossible.") }
        if local { return update(\.ahead, max(0, duration - time)) }
        guard let cache else { return }
        do {
            let position = duration > 0 ? (resume ?? time / duration) : 0
            let window = UserDefaults.standard.object(forKey: "window") as? Int ?? 5
            update(\.ahead, try await cache.update(position: position, duration: duration, minutes: window))
        } catch {
            self.error = error.localizedDescription
        }
    }

    func toggle() {
        if player.isPlaying { player.pause() } else { player.play() }
        playing.toggle()
    }

    func toggleMute() {
        if muted {
            player.currentAudioTrackIndex = savedAudio
        } else {
            savedAudio = player.currentAudioTrackIndex
            player.currentAudioTrackIndex = -1
        }
        muted.toggle()
    }

    func setRate(_ value: Float) {
        player.rate = value
        rate = value
    }

    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        time = min(max(0, seconds), duration - 1)
        player.position = Float(time / duration)
    }

    func scrub(to seconds: Double, ended: Bool) {
        scrubbing = !ended
        if ended { seek(to: seconds) } else { time = min(max(0, seconds), duration) }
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

/// Curseur du volume de l’iPhone.
struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView()
        view.showsRouteButton = false
        view.tintColor = .white
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

extension View {
    @ViewBuilder
    func glassShape<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 26.0, *) { glassEffect(.regular.interactive(), in: shape) }
        else { background(.ultraThinMaterial, in: shape) }
    }

    /// Bouton rond : sur iOS 26, un menu naît directement du bouton.
    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26.0, *) { buttonStyle(.glass).buttonBorderShape(.circle) }
        else { buttonStyle(.bordered).buttonBorderShape(.circle) }
    }
}

@MainActor
private func circleIcon(_ name: String) -> some View {
    Image(systemName: name).font(.title3).frame(width: 26, height: 30)
}

/// Réglages audio, sous-titres et vitesse. Isolé pour ne pas clignoter pendant la lecture.
struct TrackMenu: View, Equatable {
    let model: PlayerModel
    let audio: [Track]
    let subtitles: [Track]
    let audioID: Int32
    let subtitleID: Int32
    let rate: Float

    nonisolated static func == (a: TrackMenu, b: TrackMenu) -> Bool {
        a.audio == b.audio && a.subtitles == b.subtitles && a.audioID == b.audioID
            && a.subtitleID == b.subtitleID && a.rate == b.rate
    }

    var body: some View {
        Menu {
            Menu {
                ForEach(audio) { track in
                    choice(track.name, track.id == audioID) { model.player.currentAudioTrackIndex = track.id }
                }
            } label: { Label("Audio", systemImage: "waveform") }
            Menu {
                ForEach(subtitles) { track in
                    choice(track.name, track.id == subtitleID) { model.player.currentVideoSubTitleIndex = track.id }
                }
            } label: { Label("Sous-titres", systemImage: "captions.bubble") }
            Menu {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in
                    choice("\(value.formatted())×", value == rate) { model.setRate(value) }
                }
            } label: { Label("Vitesse", systemImage: "speedometer") }
        } label: { circleIcon("gearshape.fill") }
        .menuStyle(.button)
        .glassCircle()
    }

    @ViewBuilder
    private func choice(_ name: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(name, systemImage: "checkmark") } else { Text(name) }
        }
    }
}

/// Les autres vidéos et musiques du même dossier.
struct PlaylistMenu: View, Equatable {
    let files: [RemoteFile]
    let current: RemoteFile
    let select: (RemoteFile) -> Void

    nonisolated static func == (a: PlaylistMenu, b: PlaylistMenu) -> Bool {
        a.files == b.files && a.current == b.current
    }

    var body: some View {
        Menu {
            ForEach(files) { file in
                Button { select(file) } label: {
                    if file.path == current.path { Label(file.name, systemImage: "checkmark") } else { Text(file.name) }
                }
            }
        } label: { circleIcon("list.and.film") }
        .menuStyle(.button)
        .glassCircle()
    }
}

/// Barre de lecture : en blanc la position, en gris ce qui est déjà téléchargé.
struct ProgressBar: View {
    let time: Double
    let duration: Double
    let buffered: Double
    let scrub: (Double, Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let part = { (value: Double) -> CGFloat in
                duration > 0 ? width * CGFloat(min(max(value / duration, 0), 1)) : 0
            }
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2))
                Capsule().fill(.white.opacity(0.5)).frame(width: part(buffered))
                Capsule().fill(.white).frame(width: part(time))
            }
            .frame(height: 6)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { scrub(Double($0.location.x / width) * duration, false) }
                .onEnded { scrub(Double($0.location.x / width) * duration, true) })
        }
        .frame(height: 24)
    }
}

func clock(_ seconds: Double) -> String {
    let s = Int(max(0, seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

struct PlayerScreen: View {
    let file: RemoteFile
    @State private var chosen: RemoteFile?

    var body: some View {
        let current = chosen ?? file
        // Changer d’identité relance un lecteur neuf pour le fichier choisi.
        PlayerView(file: current) { chosen = $0 }.id(current.id)
    }
}

struct PlayerView: View {
    let file: RemoteFile
    let select: (RemoteFile) -> Void
    @StateObject private var model = PlayerModel()
    @Environment(\.dismiss) private var dismiss
    @AppStorage("showBuffer") private var showBuffer = true
    @State private var controls = true
    @State private var fill = false
    @State private var playlist: [RemoteFile] = []

    private var isAudio: Bool { ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma"].contains(file.ext) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                VideoSurface(view: model.surface).scaleEffect(fill ? zoom(in: geo.size) : 1)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            if isAudio { Image(systemName: "music.note").font(.system(size: 90)).foregroundStyle(.secondary) }
            if let error = model.error {
                Text(error).multilineTextAlignment(.center).padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16)).padding()
            } else if !model.playing && model.duration == 0 {
                ProgressView("Ouverture…").controlSize(.large)
            }
            if controls || model.error != nil { overlay }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { controls.toggle() } }
        .statusBarHidden(!controls)
        .preferredColorScheme(.dark)
        .task {
            if let server = file.server {
                playlist = (ListingCache.load(server, file.parent)?.files ?? [])
                    .filter { !$0.isDirectory && mediaExtensions.contains($0.ext) }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            await model.start(file)
        }
        .onDisappear { model.stop() }
    }

    /// Facteur d’agrandissement pour remplir l’écran sans bandes noires.
    private func zoom(in screen: CGSize) -> CGFloat {
        let video = model.videoSize
        guard video.width > 0, video.height > 0, screen.width > 0, screen.height > 0 else { return 1 }
        let x = screen.width / video.width, y = screen.height / video.height
        return max(x, y) / min(x, y)
    }

    private var overlay: some View {
        ZStack {
            HStack(spacing: 56) {
                Button { model.seek(to: model.time - 10) } label: { Image(systemName: "gobackward.10") }
                Button { model.toggle() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 50)).frame(width: 60)
                }
                Button { model.seek(to: model.time + 10) } label: { Image(systemName: "goforward.10") }
            }
            .font(.system(size: 32))
            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .tint(.white)
        .foregroundStyle(.white)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: { circleIcon("xmark") }.glassCircle()
            Button { withAnimation { fill.toggle() } } label: {
                circleIcon(fill ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
            }
            .glassCircle()
            Spacer()
            HStack(spacing: 8) {
                Text("\(Int((model.volume * 100).rounded())) %").font(.subheadline.monospacedDigit()).frame(width: 48)
                VolumeSlider().frame(height: 30)
                Button { model.toggleMute() } label: {
                    Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 26)
                }
            }
            .padding(.horizontal, 12)
            .frame(width: 210, height: 46)
            .glassShape(Capsule())
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                Text((file.name as NSString).deletingPathExtension)
                    .font(.title3.bold()).lineLimit(2)
                Spacer()
                TrackMenu(model: model, audio: model.audioTracks, subtitles: model.subtitleTracks,
                          audioID: model.audioID, subtitleID: model.subtitleID, rate: model.rate)
                    .equatable()
                RoutePicker().frame(width: 26, height: 30).padding(9).glassShape(Circle())
                PlaylistMenu(files: playlist, current: file, select: select).equatable()
            }
            ProgressBar(time: model.time, duration: model.duration, buffered: model.time + model.ahead) {
                model.scrub(to: $0, ended: $1)
            }
            HStack {
                Text(clock(model.time))
                Spacer()
                if showBuffer { Text("\(clock(model.ahead)) prétéléchargé à l’avance") }
                Spacer()
                Text("-" + clock(model.duration - model.time))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
        }
    }
}
