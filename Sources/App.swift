import SwiftUI
import QuickLook
import Security

enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "fr.perso.seedbox",
         kSecAttrAccount as String: account]
    }
    static func read(_ account: String) -> String {
        var q = query(account)
        q[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    static func write(_ value: String, _ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

@MainActor
final class Favorites: ObservableObject {
    @Published var files: [RemoteFile] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(files), forKey: "favorites") }
    }
    init() {
        Server.migrate()
        let data = UserDefaults.standard.data(forKey: "favorites") ?? Data()
        files = (try? JSONDecoder().decode([RemoteFile].self, from: data)) ?? []
    }
    func contains(_ file: RemoteFile) -> Bool { files.contains { $0.id == file.id } }
    func toggle(_ file: RemoteFile) {
        if contains(file) { unfavorite(file) } else { files.append(file) }
    }
    /// Retire seulement cet élément : les favoris rangés dans un dossier restent.
    func unfavorite(_ file: RemoteFile) { files.removeAll { $0.id == file.id } }
    /// Élément effacé de la seedbox : lui et son contenu sortent des favoris.
    func remove(_ file: RemoteFile) {
        files.removeAll { $0.server == file.server && ($0.path == file.path || $0.path.hasPrefix(file.path + "/")) }
    }
    func removeAll(of server: UUID) { files.removeAll { $0.server == server } }
    func move(_ file: RemoteFile, to new: String) {
        let old = file.path
        files = files.map { item in
            var f = item
            if f.server == file.server && (f.path == old || f.path.hasPrefix(old + "/")) {
                f.path = new + f.path.dropFirst(old.count)
                f.name = (f.path as NSString).lastPathComponent
            }
            return f
        }
    }
}

extension Binding {
    /// Vrai tant qu’une valeur optionnelle est présente.
    func isPresent<T>() -> Binding<Bool> where Value == T? {
        Binding<Bool>(get: { wrappedValue != nil }, set: { if !$0 { wrappedValue = nil } })
    }
}

struct SharedFiles: Identifiable {
    let urls: [URL]
    var id: [URL] { urls }
}

let mediaExtensions: Set<String> = ["mkv", "mp4", "m4v", "mov", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mpg", "mpeg",
                                    "vob", "3gp", "ogv", "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma"]

/// Ouvre un fichier : lecteur pour les médias, aperçu pour le reste.
@MainActor
final class Opener: ObservableObject {
    @Published var video: RemoteFile?
    @Published var preview: URL?
    @Published var share: SharedFiles?
    @Published var progress: Double?
    @Published var error: String?
    private var task: Task<Void, Never>?

    private let text: Set<String> = ["nfo", "log", "ini", "conf", "cfg", "srt", "ass", "ssa", "vtt", "md", "sfv", "yml", "yaml", "sh", "py"]

    func open(_ file: RemoteFile) {
        if mediaExtensions.contains(file.ext) { video = file } else { fetch(file, export: false) }
    }

    func fetch(_ file: RemoteFile, export: Bool) {
        task?.cancel()
        // Déjà sur l’appareil : rien à télécharger.
        let local = OfflineStore.shared.localURL(file)
        if let local, export || !text.contains(file.ext) {
            if export { share = SharedFiles(urls: [local]) } else { preview = local }
            return
        }
        // Copie locale : pas de fenêtre « Téléchargement… ».
        progress = local == nil ? 0 : nil
        task = Task {
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("files/" + UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let asText = !export && text.contains(file.ext)
                let url = folder.appendingPathComponent(asText ? file.name + ".txt" : file.name)
                if let local = OfflineStore.shared.localURL(file) {
                    try FileManager.default.copyItem(at: local, to: url)
                } else {
                    try await Self.download(file, to: url) { value in
                        Task { @MainActor [weak self] in
                            if self?.progress != nil { self?.progress = value }
                        }
                    }
                }
                try Task.checkCancellation()
                progress = nil
                if export { share = SharedFiles(urls: [url]) } else { preview = url }
            } catch {
                if !Task.isCancelled {
                    progress = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }

    /// Télécharge plusieurs fichiers puis ouvre la feuille de partage.
    func export(_ files: [RemoteFile]) {
        guard !files.isEmpty else { return }
        task?.cancel()
        progress = files.allSatisfy({ OfflineStore.shared.localURL($0) != nil }) ? nil : 0
        task = Task {
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("files/" + UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var urls: [URL] = []
                let count = Double(files.count)
                for (index, file) in files.enumerated() {
                    var url = folder.appendingPathComponent(file.name)
                    // Même nom dans deux dossiers différents : chacun son sous-dossier.
                    if urls.contains(where: { $0.lastPathComponent == file.name }) {
                        let other = folder.appendingPathComponent(String(index))
                        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                        url = other.appendingPathComponent(file.name)
                    }
                    if let local = OfflineStore.shared.localURL(file) {
                        try FileManager.default.copyItem(at: local, to: url)
                    } else {
                        try await Self.download(file, to: url) { value in
                            Task { @MainActor [weak self] in
                                if self?.progress != nil { self?.progress = (Double(index) + value) / count }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    urls.append(url)
                }
                progress = nil
                share = SharedFiles(urls: urls)
            } catch {
                if !Task.isCancelled {
                    progress = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private nonisolated static func download(_ file: RemoteFile, to url: URL,
                                             report: @escaping @Sendable (Double) -> Void) async throws {
        guard let server = Server.find(file.server) else { throw FTPError("Ce serveur n’existe plus.") }
        try await FTPSession.use(server) { session in
            var shown = 0.0
            try await session.download(file, to: url) { bytes in
                let value = file.size > 0 ? Double(bytes) / Double(file.size) : 0
                if value - shown > 0.01 {
                    shown = value
                    report(value)
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        progress = nil
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

@main
struct SeedboxApp: App {
    @StateObject private var favorites = Favorites()
    @StateObject private var opener = Opener()
    @StateObject private var store = ServerStore()

    init() {
        // Nettoie les fichiers temporaires de la session précédente.
        for name in ["stream", "files"] {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name))
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(favorites)
                .environmentObject(opener)
                .environmentObject(store)
        }
    }
}

/// Couleur de l’app : un nom prédéfini ou « #RRVVBB » choisi librement.
enum Theme {
    static let presets = ["indigo", "blue", "teal", "green", "orange", "red", "pink", "purple"]

    static func color(_ value: String) -> Color {
        if value.hasPrefix("#"), let n = Int(value.dropFirst(), radix: 16) {
            return Color(red: Double(n >> 16 & 255) / 255, green: Double(n >> 8 & 255) / 255,
                         blue: Double(n & 255) / 255)
        }
        switch value {
        case "blue": return .blue
        case "teal": return .teal
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "pink": return .pink
        case "purple": return .purple
        default: return .indigo
        }
    }

    static func hex(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        let byte = { (v: CGFloat) -> Int in Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }
}

struct RootView: View {
    @EnvironmentObject var opener: Opener
    @Environment(\.scenePhase) private var phase
    @AppStorage("accent") private var accent = "indigo"
    @State private var homePath = NavigationPath()

    var body: some View {
        TabView {
            NavigationStack(path: $homePath) {
                HomeView(path: $homePath)
                    .folderDestinations()
                    .navigationDestination(for: FileTag.self) { TagFolderView(tag: $0, path: $homePath) }
            }
                .tabItem { Label("Accueil", systemImage: "star.fill") }
            NavigationStack { ServersView().folderDestinations() }
                .tabItem { Label("Fichiers", systemImage: "folder.fill") }
            NavigationStack { SettingsView() }
                .tabItem { Label("Réglages", systemImage: "gearshape.fill") }
        }
        .fullScreenCover(item: $opener.video) { PlayerScreen(file: $0) }
        // Précharge la racine de chaque serveur dès le lancement.
        .task { await Prefetcher.shared.load(Server.all.map { ($0, $0.path ?? "") }) }
        // Connexions prêtes au retour dans l’app, puis entretenues.
        .task(id: phase) {
            guard phase == .active else { return }
            for server in Server.all { await FTPPool.shared.warm(server, .browse) }
            OfflineStore.shared.sync()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                if !Task.isCancelled { await FTPPool.shared.keepAlive() }
            }
        }
        .quickLookPreview($opener.preview)
        .sheet(item: $opener.share) { ShareSheet(urls: $0.urls) }
        .overlay {
            if let progress = opener.progress {
                VStack(spacing: 16) {
                    ProgressView(value: min(progress, 1)) { Text("Téléchargement…") }
                    Button("Annuler") { opener.cancel() }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding(40)
            }
        }
        .alert("Erreur", isPresented: $opener.error.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: { Text(opener.error ?? "") }
        .tint(Theme.color(accent))
    }
}
