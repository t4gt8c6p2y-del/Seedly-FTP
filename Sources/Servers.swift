import SwiftUI
import CryptoKit

struct Server: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var host = ""
    var port: UInt16 = 21
    var user = ""
    var path: String?   // facultatif : les serveurs déjà enregistrés restent lisibles
    var title: String { name.isEmpty ? host : name }
    var password: String { Keychain.read(id.uuidString) }

    static var all: [Server] {
        let data = UserDefaults.standard.data(forKey: "servers") ?? Data()
        return (try? JSONDecoder().decode([Server].self, from: data)) ?? []
    }
    static func find(_ id: UUID?) -> Server? { all.first { $0.id == id } }

    /// Reprend le serveur et les favoris de la première version.
    static func migrate() {
        let d = UserDefaults.standard
        let host = (d.string(forKey: "host") ?? "").trimmingCharacters(in: .whitespaces)
        guard d.data(forKey: "servers") == nil, !host.isEmpty else { return }
        let server = Server(name: "Ma seedbox", host: host,
                            port: UInt16(d.string(forKey: "port") ?? "") ?? 21,
                            user: d.string(forKey: "user") ?? "")
        Keychain.write(Keychain.read("ftp"), server.id.uuidString)
        d.set(try? JSONEncoder().encode([server]), forKey: "servers")
        if let data = d.data(forKey: "favorites"),
           var favorites = try? JSONDecoder().decode([RemoteFile].self, from: data) {
            for i in favorites.indices { favorites[i].server = server.id }
            d.set(try? JSONEncoder().encode(favorites), forKey: "favorites")
        }
    }
}

@MainActor
final class ServerStore: ObservableObject {
    @Published var servers = Server.all {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(servers), forKey: "servers") }
    }
    func save(_ server: Server, password: String) {
        Keychain.write(password, server.id.uuidString)
        if let i = servers.firstIndex(where: { $0.id == server.id }) { servers[i] = server }
        else { servers.append(server) }
        forget(server)
    }
    func delete(_ server: Server) {
        servers.removeAll { $0.id == server.id }
        Keychain.write("", server.id.uuidString)
        forget(server)
    }
    private func forget(_ server: Server) {
        ListingCache.clear(server.id)
        Task { await FTPPool.shared.drop(server.id) }
    }
}

/// Garde les connexions ouvertes pour ne pas se reconnecter à chaque dossier.
actor FTPPool {
    static let shared = FTPPool()

    /// La navigation a sa propre connexion : le préchargement et les transferts ne la prennent pas.
    enum Lane { case browse, background }
    private struct Key: Hashable { let server: UUID; let lane: Lane }
    private var idle: [Key: [(session: FTPSession, since: Date)]] = [:]
    private var opening: Set<Key> = []

    func borrow(_ server: Server, _ lane: Lane) async throws -> FTPSession {
        let key = Key(server: server.id, lane: lane)
        while let entry = idle[key]?.popLast() {
            let age = -entry.since.timeIntervalSinceNow
            if age < 10 { return entry.session }
            if age < 60, await entry.session.ping() { return entry.session }
            entry.session.close()
        }
        return try await FTPSession.open(server)
    }

    /// Prépare une connexion à l’avance : l’identification est une étape lente.
    func warm(_ server: Server, _ lane: Lane) async {
        let key = Key(server: server.id, lane: lane)
        let fresh = idle[key]?.contains { $0.since.timeIntervalSinceNow > -50 } ?? false
        guard !fresh, !opening.contains(key) else { return }
        opening.insert(key)
        if let session = try? await FTPSession.open(server) { give(session, server.id, lane) }
        opening.remove(key)
    }

    /// Empêche le serveur de fermer les connexions en attente.
    func keepAlive() async {
        let waiting = idle
        idle = [:]
        for (key, entries) in waiting {
            for entry in entries {
                if await entry.session.ping() { give(entry.session, key.server, key.lane) }
                else { entry.session.close() }
            }
        }
    }

    func give(_ session: FTPSession, _ id: UUID, _ lane: Lane) {
        let key = Key(server: id, lane: lane)
        if session.broken || (idle[key]?.count ?? 0) >= 2 { session.close(); return }
        idle[key, default: []].append((session, Date()))
    }

    func drop(_ id: UUID) {
        for key in idle.keys where key.server == id {
            idle[key]?.forEach { $0.session.close() }
            idle[key] = nil
        }
    }
}

struct Listing: Codable {
    var folder: String
    var files: [RemoteFile]

    static func fetch(_ server: Server, _ path: String, lane: FTPPool.Lane = .browse) async throws -> Listing {
        let listing = try await FTPSession.use(server, lane: lane) { session -> Listing in
            let folder = try await session.directory(path)
            return Listing(folder: folder, files: try await session.list(folder))
        }
        // Les dossiers préchargés restent sur le disque, pas en mémoire vive.
        ListingCache.save(listing, server.id, path, inMemory: lane == .browse)
        return listing
    }
}

/// Dernières listes connues : sur le disque, et les plus utiles en mémoire.
enum ListingCache {
    private final class Box {
        let listing: Listing
        init(_ listing: Listing) { self.listing = listing }
    }
    private static let memory: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 20
        return cache
    }()

    private static func folder(_ id: UUID) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("listings/" + id.uuidString)
    }
    private static func url(_ id: UUID, _ path: String) -> URL {
        let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder(id).appendingPathComponent(hash + ".json")
    }

    static func load(_ id: UUID, _ path: String) -> Listing? {
        let file = url(id, path)
        if let box = memory.object(forKey: file.path as NSString) { return box.listing }
        guard let data = try? Data(contentsOf: file),
              let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return nil }
        memory.setObject(Box(listing), forKey: file.path as NSString)
        return listing
    }

    static func save(_ listing: Listing, _ id: UUID, _ path: String, inMemory: Bool) {
        try? FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        let data = try? JSONEncoder().encode(listing)
        for name in Set([path, listing.folder]) {
            let file = url(id, name)
            try? data?.write(to: file, options: .atomic)
            if inMemory { memory.setObject(Box(listing), forKey: file.path as NSString) }
            else { memory.removeObject(forKey: file.path as NSString) }
        }
    }

    static func clear(_ id: UUID) {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: folder(id))
    }
}

/// Charge à l’avance les sous-dossiers, un par un.
actor Prefetcher {
    static let shared = Prefetcher()
    private var queue: [(Server, String)] = []
    private var running = false
    private var done: [String: Date] = [:]

    func load(_ folders: [(Server, String)]) {
        queue = Array(folders.prefix(30))
        guard !running else { return }
        running = true
        Task { await work() }
    }

    private func work() async {
        var failures = 0
        while !queue.isEmpty && failures < 3 {
            let (server, path) = queue.removeFirst()
            let key = server.id.uuidString + path
            if let date = done[key], date.timeIntervalSinceNow > -120 { continue }
            do {
                _ = try await Listing.fetch(server, path, lane: .background)
                done[key] = Date()
                failures = 0
            } catch {
                failures += 1
            }
        }
        running = false
    }
}

struct ServersView: View {
    @EnvironmentObject var store: ServerStore
    @EnvironmentObject var favorites: Favorites
    @State private var editing: Server?
    @State private var deleting: Server?

    var body: some View {
        List {
            ForEach(store.servers) { server in row(server) }
        }
        .overlay {
            if store.servers.isEmpty { ContentUnavailableView("Aucun serveur", systemImage: "server.rack") }
        }
        .safeAreaInset(edge: .bottom) { addButton.padding(.bottom, 12) }
        .navigationTitle("Fichiers")
        .sheet(item: $editing) { ServerEditor(server: $0) }
        .alert("Supprimer ce serveur ?", isPresented: $deleting.isPresent(), presenting: deleting) { server in
            Button("Supprimer", role: .destructive) {
                favorites.removeAll(of: server.id)
                OfflineStore.shared.removeAll(of: server.id)
                TagStore.shared.removeAll(of: server.id)
                store.delete(server)
            }
            Button("Annuler", role: .cancel) {}
        } message: { server in
            Text("« \(server.title) », ses favoris et ses tags seront retirés de l’application. Les copies conservées sur l’appareil seront supprimées, rien n’est effacé sur la seedbox.")
        }
    }

    @ViewBuilder
    private var addButton: some View {
        let button = Button { editing = Server() } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill").font(.title3)
                Text("Ajouter un serveur").fontWeight(.semibold)
            }
            .padding(.horizontal, 10)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)

        if #available(iOS 26.0, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent).shadow(radius: 8, y: 4)
        }
    }

    private func row(_ server: Server) -> some View {
        NavigationLink(value: Route(server: server.id, path: server.path ?? "", title: server.title)) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.title)
                    Text(server.host).font(.caption).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "server.rack")
            }
            .padding(.vertical, 4)
        }
        .swipeActions(allowsFullSwipe: false) {
            Button("Supprimer") { deleting = server }.tint(.red)
            Button("Modifier") { editing = server }.tint(.gray)
        }
        .contextMenu {
            Button { editing = server } label: { Label("Modifier", systemImage: "pencil") }
            Button(role: .destructive) { deleting = server } label: { Label("Supprimer", systemImage: "trash") }
        }
    }
}

struct ServerEditor: View {
    @EnvironmentObject var store: ServerStore
    @Environment(\.dismiss) private var dismiss
    @State private var server: Server
    @State private var port: String
    @State private var password: String
    @State private var start: String
    @State private var status = ""

    init(server: Server) {
        _server = State(initialValue: server)
        _port = State(initialValue: String(server.port))
        _password = State(initialValue: server.password)
        _start = State(initialValue: server.path ?? "")
    }

    private var candidate: Server {
        var s = server
        s.host = s.host.trimmingCharacters(in: .whitespaces)
        s.port = UInt16(port) ?? 21
        let folder = start.trimmingCharacters(in: .whitespaces)
        s.path = folder.isEmpty ? nil : folder
        return s
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Nom") { TextField("Ex. Ma seedbox", text: $server.name) }
                Section("Connexion FTP") {
                    TextField("Adresse", text: $server.host).keyboardType(.URL)
                    TextField("Port", text: $port).keyboardType(.numberPad)
                    TextField("Identifiant", text: $server.user)
                    SecureField("Mot de passe", text: $password)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Section("Dossier de départ") {
                    TextField("Ex. /downloads (facultatif)", text: $start)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Section {
                    Button("Tester la connexion") { test() }
                } footer: {
                    Text(status.isEmpty ? "Le FTP simple n’est pas chiffré : évite les Wi-Fi publics." : status)
                }
            }
            .navigationTitle("Serveur")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") {
                        store.save(candidate, password: password)
                        dismiss()
                    }
                    .disabled(candidate.host.isEmpty)
                }
            }
        }
    }

    private func test() {
        status = "Connexion…"
        let target = candidate, secret = password
        Task {
            do {
                var clock = Date()
                let session = try await FTPSession.open(target, password: secret)
                defer { session.close() }
                let login = -clock.timeIntervalSinceNow
                clock = Date()
                _ = try await session.list(target.path ?? "")
                let listing = -clock.timeIntervalSinceNow
                status = String(format: "Réussi. Identification : %.1f s. Liste du dossier : %.1f s.", login, listing)
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
