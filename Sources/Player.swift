import SwiftUI
import AVKit
import MediaPlayer
import VLCKit

struct TrackChoice: Identifiable, Equatable {
    let id: Int // position dans la liste des pistes, -1 = aucune
    let name: String
}

@MainActor
final class PlayerModel: ObservableObject {
    let player = VLCMediaPlayer()
    let surface = PiPSurface()
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var playing = false
    @Published var ahead: Double = 0
    @Published var error: String?
    @Published var volume: Float = 0
    @Published var muted = false
    @Published var pipReady = false
    @Published var audioTracks: [TrackChoice] = []
    @Published var subtitleTracks: [TrackChoice] = []
    @Published var audioID = -1
    @Published var subtitleID = -1
    @Published var rate: Float = 1
    /// Vrai quand la lecture vient de la copie sur l’appareil.
    @Published private(set) var local = false

    private var media: VLCMedia?
    private var cache: StreamCache?
    private var server: StreamServer?
    private var ticker: Task<Void, Never>?
    private var resume: Double?
    private var subtitle: URL?
    private var key = ""
    private var closed = false
    private var volumeSet = Date.distantPast
    private var seekedAt = Date.distantPast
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
        surface.player = player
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

    private func tick() async {
        update(\.duration, Double(media?.length.intValue ?? 0) / 1000)
        if playing != player.isPlaying {
            playing = player.isPlaying
            surface.refreshPiP()
        }
        update(\.pipReady, surface.canPiP)
        if Date().timeIntervalSince(volumeSet) > 1 {
            update(\.volume, AVAudioSession.sharedInstance().outputVolume)
        }
        if duration > 0 && playing {
            if let position = resume {
                player.position = position
                resume = nil
                time = position * duration
            } else if !scrubbing && Date().timeIntervalSince(seekedAt) > 1 {
                update(\.time, Double(player.time.intValue) / 1000)
            }
            if let url = subtitle {
                player.addPlaybackSlave(url, type: .subtitle, enforce: true)
                subtitle = nil
            }
            let audio = player.audioTracks
            let text = player.textTracks
            update(\.audioTracks, audio.enumerated().map { TrackChoice(id: $0.offset, name: $0.element.trackName) })
            update(\.subtitleTracks, text.enumerated().map { TrackChoice(id: $0.offset, name: $0.element.trackName) })
            update(\.audioID, audio.firstIndex { $0.isSelected } ?? -1)
            update(\.subtitleID, text.firstIndex { $0.isSelected } ?? -1)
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
        surface.refreshPiP()
    }

    func setFill(_ fill: Bool) {
        player.videoFitMode = fill ? .larger : .smaller
    }

    func setVolume(_ value: Float) {
        volumeSet = Date()
        volume = value
        SystemVolume.set(value)
        if muted && value > 0 { toggleMute() }
    }

    func toggleMute() {
        muted.toggle()
        let audio: VLCAudio? = player.audio
        audio?.isMuted = muted
    }

    func selectAudio(_ index: Int) {
        let list = player.audioTracks
        if list.indices.contains(index) { list[index].isSelectedExclusively = true }
    }

    func selectSubtitle(_ index: Int) {
        let list = player.textTracks
        if list.indices.contains(index) { list[index].isSelectedExclusively = true }
        else { player.deselectAllTextTracks() }
    }

    func setRate(_ value: Float) {
        player.rate = value
        rate = value
    }

    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        time = min(max(0, seconds), duration - 1)
        seekedAt = Date()
        player.position = time / duration
    }

    /// Accélération momentanée (appui long), sans changer la vitesse choisie.
    func boost(_ value: Float) { player.rate = value }
    func endBoost() { player.rate = rate }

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
        surface.stopPiP()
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

/// Volume de l’iPhone, piloté par le curseur d’un MPVolumeView invisible.
@MainActor
enum SystemVolume {
    static weak var view: MPVolumeView?
    static func set(_ value: Float) {
        view?.subviews.compactMap { $0 as? UISlider }.first?.value = value
    }
}

struct VolumeHost: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        SystemVolume.view = view
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

/// Curseur fin avec une petite poignée ovale, façon iOS.
struct VolumeBar: View {
    let value: Float
    let change: (Float) -> Void
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let thumb: CGFloat = 20
            let travel = max(geo.size.width - thumb, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(height: 4)
                Capsule().fill(.white).frame(width: travel * CGFloat(value) + thumb / 2, height: 4)
                Capsule().fill(.white)
                    .frame(width: thumb, height: 13)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .scaleEffect(dragging ? 1.3 : 1)
                    .offset(x: travel * CGFloat(value))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged {
                    withAnimation(.snappy(duration: 0.15)) { dragging = true }
                    change(Float(min(max(($0.location.x - thumb / 2) / travel, 0), 1)))
                }
                .onEnded { _ in withAnimation(.snappy) { dragging = false } })
        }
        .frame(height: 30)
    }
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

}

/// Taille commune à tous les boutons ronds du lecteur.
private let buttonSide: CGFloat = 40

/// Rond en verre de taille fixe, identique pour les boutons et les menus.
struct GlassCircleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: buttonSide, height: buttonSide)
            .contentShape(Circle())
            .glassShape(Circle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Réglages audio, sous-titres et vitesse. Isolé pour ne pas clignoter pendant la lecture.
struct TrackMenu: View, Equatable {
    let model: PlayerModel
    let audio: [TrackChoice]
    let subtitles: [TrackChoice]
    let audioID: Int
    let subtitleID: Int
    let rate: Float

    nonisolated static func == (a: TrackMenu, b: TrackMenu) -> Bool {
        a.audio == b.audio && a.subtitles == b.subtitles && a.audioID == b.audioID
            && a.subtitleID == b.subtitleID && a.rate == b.rate
    }

    var body: some View {
        Menu {
            Picker(selection: Binding(get: { audioID }, set: { model.selectAudio($0) })) {
                ForEach(audio) { Text($0.name).tag($0.id) }
            } label: { Label("Audio", systemImage: "waveform") }
            .pickerStyle(.menu)
            Picker(selection: Binding(get: { subtitleID }, set: { model.selectSubtitle($0) })) {
                Text("Aucun").tag(-1)
                ForEach(subtitles) { Text($0.name).tag($0.id) }
            } label: { Label("Sous-titres", systemImage: "captions.bubble") }
            .pickerStyle(.menu)
            Picker(selection: Binding(get: { rate }, set: { model.setRate($0) })) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { Text("\($0.formatted())×").tag($0) }
            } label: { Label("Vitesse", systemImage: "speedometer") }
            .pickerStyle(.menu)
        } label: { Image(systemName: "gearshape.fill") }
        .menuStyle(.button)
        .buttonStyle(GlassCircleStyle())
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
            Picker("Dans ce dossier", selection: Binding(get: { current.path }, set: { path in
                if path != current.path, let file = files.first(where: { $0.path == path }) { select(file) }
            })) {
                ForEach(files) { Text($0.name).tag($0.path) }
            }
        } label: { Image(systemName: "list.and.film") }
        .menuStyle(.button)
        .buttonStyle(GlassCircleStyle())
    }
}

/// Gestes sur l’image : appuis simples, doubles et longs.
struct PlayerGestures: UIViewRepresentable {
    let tap: () -> Void
    let doubleTap: (_ right: Bool) -> Void
    let hold: (_ state: UIGestureRecognizer.State, _ offset: CGSize, _ width: CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let twice = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.twice(_:)))
        twice.numberOfTapsRequired = 2
        let once = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.once))
        once.require(toFail: twice)
        let long = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.long(_:)))
        long.minimumPressDuration = 0.35
        [twice, once, long].forEach { view.addGestureRecognizer($0) }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.parent = self }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PlayerGestures
        private var origin = CGPoint.zero
        init(_ parent: PlayerGestures) { self.parent = parent }

        @objc func once() { parent.tap() }

        @objc func twice(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            parent.doubleTap(gesture.location(in: view).x > view.bounds.width / 2)
        }

        @objc func long(_ gesture: UILongPressGestureRecognizer) {
            guard let view = gesture.view else { return }
            let point = gesture.location(in: view)
            if gesture.state == .began { origin = point }
            parent.hold(gesture.state, CGSize(width: point.x - origin.x, height: point.y - origin.y),
                        view.bounds.width)
        }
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
            .frame(height: 4)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { scrub(Double($0.location.x / width) * duration, false) }
                .onEnded { scrub(Double($0.location.x / width) * duration, true) })
        }
        .frame(height: 20)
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
    @AppStorage("showTotal") private var showTotal = false
    @State private var controls = true
    @State private var fill = false
    @State private var playlist: [RemoteFile] = []
    // Appui long : vitesse en cours, ou position visée pendant l’avance et le recul.
    @State private var holding = false
    @State private var holdRate: Float = 0
    @State private var holdStart: Double = 0
    @State private var target: Double?
    @State private var scrubbingHold = false
    @State private var speedHold = false
    // Retour visuel d’un double appui.
    @State private var flash: (right: Bool, count: Int)?

    private var isAudio: Bool { ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma"].contains(file.ext) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(view: model.surface).ignoresSafeArea().allowsHitTesting(false)
            VolumeHost().frame(width: 1, height: 1).opacity(0.02).allowsHitTesting(false)
            PlayerGestures(tap: { withAnimation { controls.toggle() } }, doubleTap: skip, hold: hold)
                .ignoresSafeArea()
            if isAudio { Image(systemName: "music.note").font(.system(size: 90)).foregroundStyle(.secondary) }
            if let error = model.error {
                Text(error).multilineTextAlignment(.center).padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16)).padding()
            } else if !model.playing && model.duration == 0 {
                ProgressView("Ouverture…").controlSize(.large)
            }
            if controls || model.error != nil {
                // Voile léger : les boutons restent lisibles sur une image claire.
                Color.black.opacity(0.3).ignoresSafeArea().allowsHitTesting(false)
                overlay.dynamicTypeSize(...DynamicTypeSize.large)
            }
            feedback.allowsHitTesting(false)
        }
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

    private var volumeIcon: String {
        if model.muted || model.volume < 0.01 { return "speaker.slash.fill" }
        return model.volume <= 0.65 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"
    }

    private func skip(right: Bool) {
        model.seek(to: model.time + (right ? 10 : -10))
        let count = (flash?.right == right ? flash?.count ?? 0 : 0) + 1
        flash = (right, count)
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if flash?.count == count && flash?.right == right { flash = nil }
        }
    }

    private func hold(_ state: UIGestureRecognizer.State, _ offset: CGSize, _ width: CGFloat) {
        switch state {
        case .began:
            holding = true
            speedHold = false
            scrubbingHold = false
            holdStart = model.time
            controls = false
            setBoost(2)
        case .changed:
            guard holding else { return }
            // La première direction nette choisit : vitesse (haut) ou avance/recul (côtés).
            if !speedHold && !scrubbingHold {
                if abs(offset.width) > 30 && abs(offset.width) > abs(offset.height) {
                    scrubbingHold = true
                    holdRate = 0
                    model.endBoost()
                } else if offset.height < -35 {
                    speedHold = true
                }
            }
            if scrubbingHold {
                // Toute la largeur de l’écran = 4 minutes au maximum.
                let moved = offset.width - (offset.width > 0 ? 30 : -30)
                let span = min(model.duration, 240)
                target = min(max(holdStart + Double(moved / max(width, 1)) * span, 0), model.duration)
            } else {
                let up = -offset.height
                setBoost(up > 140 ? 5 : up > 90 ? 4 : up > 40 ? 3 : 2)
            }
        default:
            if let target { model.seek(to: target) }
            model.endBoost()
            holding = false
            holdRate = 0
            target = nil
        }
    }

    private func setBoost(_ value: Float) {
        guard value != holdRate else { return }
        holdRate = value
        model.boost(value)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    @ViewBuilder
    private var feedback: some View {
        VStack {
            if let target {
                let delta = target - holdStart
                badge("\(clock(target))  (\(delta < 0 ? "−" : "+")\(clock(abs(delta))))")
            } else if holdRate > 0 {
                badge("\(Int(holdRate))×  ▶▶")
                if holdRate == 2 {
                    Text("Glisse vers le haut pour accélérer, sur les côtés pour avancer")
                        .font(.caption2).foregroundStyle(.white.opacity(0.8)).shadow(radius: 2)
                }
            }
            Spacer()
        }
        .padding(.top, 12)
        if let flash {
            HStack {
                if flash.right { Spacer() }
                badge(flash.right ? "+\(flash.count * 10) s  ▶▶" : "◀◀  −\(flash.count * 10) s")
                if !flash.right { Spacer() }
            }
            .padding(.horizontal, 40)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .glassShape(Capsule())
    }

    private var overlay: some View {
        ZStack {
            HStack(spacing: 56) {
                Button { model.seek(to: model.time - 10) } label: { Image(systemName: "gobackward.10") }
                Button { model.toggle() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 46)).frame(width: 52)
                }
                Button { model.seek(to: model.time + 10) } label: { Image(systemName: "goforward.10") }
            }
            .font(.system(size: 30))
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
        HStack(spacing: 8) {
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(GlassCircleStyle())
            HStack(spacing: 0) {
                Button {
                    fill.toggle()
                    model.setFill(fill)
                } label: {
                    capsuleIcon(fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                if !isAudio {
                    Button { model.surface.startPiP() } label: { capsuleIcon("pip.enter") }
                        .disabled(!model.pipReady)
                        .opacity(model.pipReady ? 1 : 0.4)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
            .glassShape(Capsule())
            Spacer()
            HStack(spacing: 8) {
                Text("\(Int((model.volume * 100).rounded())) %").font(.caption.monospacedDigit()).frame(width: 40)
                VolumeBar(value: model.volume) { model.setVolume($0) }
                Button { model.toggleMute() } label: {
                    Image(systemName: volumeIcon).font(.system(size: 15, weight: .semibold))
                        .frame(width: 24, height: buttonSide)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(width: 190, height: buttonSide)
            .glassShape(Capsule())
        }
    }

    private func capsuleIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 16, weight: .semibold))
            .frame(width: 42, height: buttonSide)
            .contentShape(Rectangle())
    }

    private var bottomBar: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text((file.name as NSString).deletingPathExtension)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                TrackMenu(model: model, audio: model.audioTracks, subtitles: model.subtitleTracks,
                          audioID: model.audioID, subtitleID: model.subtitleID, rate: model.rate)
                    .equatable()
                // Le sélecteur AirPlay du système, posé sur un rond de même taille que les autres.
                Button {} label: { Image(systemName: "airplayaudio") }
                    .buttonStyle(GlassCircleStyle())
                    .overlay { RoutePicker().opacity(0.02) }
                PlaylistMenu(files: playlist, current: file, select: select).equatable()
            }
            ProgressBar(time: model.time, duration: model.duration, buffered: model.time + model.ahead) {
                model.scrub(to: $0, ended: $1)
            }
            HStack {
                Text(clock(model.time))
                Spacer()
                if showBuffer {
                    Text(model.local ? "Téléchargé sur l’appareil" : "\(clock(model.ahead)) prétéléchargé à l’avance")
                }
                Spacer()
                // Un appui : temps restant ou durée totale.
                Button { showTotal.toggle() } label: {
                    Text(showTotal ? clock(model.duration) : "-" + clock(model.duration - model.time))
                        .frame(minWidth: 56, minHeight: 24, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        }
    }
}
