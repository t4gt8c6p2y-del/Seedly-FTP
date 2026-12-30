import SwiftUI

struct Pin: Codable, Identifiable {
    var file: RemoteFile
    var local: String // chemin relatif au dossier Documents
    var done = false
    var id: String { file.id }
}

/// Fichiers et dossiers « conservés sur l’appareil ».
@MainActor
final class OfflineStore: ObservableObject {
    static let shared = OfflineStore()

    @Published private(set) var pins: [Pin] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(pins), forKey: "pins") }
    }
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var errors: [String: String] = [:]
    private var worker: Task<Void, Never>?
    private var current: (id: String, job: Task<Void, Error>)?
    private var tried: Set<String> = []
    private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private init() {
        let data = UserDefaults.standard.data(forKey: "pins") ?? Data()
        pins = (try? JSONDecoder().decode([Pin].self, from: data)) ?? []
    }

    func isPinned(_ file: RemoteFile) -> Bool { pins.contains { $0.id == file.id } }

    /// Le réglage qui couvre ce fichier : le sien ou celui d’un dossier parent.
    func pin(covering file: RemoteFile) -> Pin? {
        pins.first { $0.file.server == file.server && (file.path == $0.file.path || file.path.hasPrefix($0.file.path + "/")) }
    }

    func covers(_ server: UUID, _ path: String) -> Bool {
        pins.contains { $0.file.server == server && (path == $0.file.path || path.hasPrefix($0.file.path + "/")) }
    }

    /// Copie complète présente sur l’appareil.
    func localURL(_ file: RemoteFile) -> URL? {
        guard !file.isDirectory else { return nil }
        // Couvert à la fois par lui-même et par un dossier : quel que soit l’ordre, la copie présente gagne.
        for pin in pins where pin.file.server == file.server
            && (file.path == pin.file.path || file.path.hasPrefix(pin.file.path + "/")) {
            var target = documents.appendingPathComponent(pin.local)
            if file.path != pin.file.path {
                target.appendPathComponent(String(file.path.dropFirst(pin.file.path.count + 1)))
            }
            if FileManager.default.fileExists(atPath: target.path) { return target }
        }
        return nil
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        pins.move(fromOffsets: source, toOffset: destination)
    }

    func keep(_ file: RemoteFile) {
        guard pin(covering: file) == nil, let server = Server.find(file.server) else { return }
        let folder = server.title.replacingOccurrences(of: "/", with: "-")
        var local = folder + "/" + file.name
        var n = 2
        while pins.contains(where: { $0.local == local }) {
            local = folder + "/\(n) - " + file.name
            n += 1
        }
        // Les gros fichiers ne doivent pas partir dans la sauvegarde iCloud.
        var root = documents.appendingPathComponent(folder)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        pins.append(Pin(file: file, local: local))
        tried.remove(file.id)
        sync()
    }

    /// Retire la copie de l’appareil. La seedbox n’est pas touchée.
    func remove(_ file: RemoteFile) {
        guard let i = pins.firstIndex(where: { $0.id == file.id }) else { return }
        let pin = pins.remove(at: i)
        if current?.id == pin.id { current?.job.cancel() }
        let target = documents.appendingPathComponent(pin.local)
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.removeItem(at: target.appendingPathExtension("part"))
        let parent = target.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: parent.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: parent)
        }
        progress[pin.id] = nil
        errors[pin.id] = nil
    }

    func removeAll(of server: UUID) {
        for pin in pins where pin.file.server == server { remove(pin.file) }
    }

    func moved(_ file: RemoteFile, to new: String) {
        // Renommé à l’intérieur d’un dossier conservé : la copie suit, pour rester lue sur l’appareil.
        for pin in pins where pin.file.server == file.server
            && file.path.hasPrefix(pin.file.path + "/") && new.hasPrefix(pin.file.path + "/") {
            let root = documents.appendingPathComponent(pin.local)
            let skip = pin.file.path.count + 1
            let source = root.appendingPathComponent(String(file.path.dropFirst(skip)))
            let target = root.appendingPathComponent(String(new.dropFirst(skip)))
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: source, to: target)
        }
        for i in pins.indices where pins[i].file.server == file.server {
            let path = pins[i].file.path
            if path == file.path || path.hasPrefix(file.path + "/") {
                pins[i].file.path = new + path.dropFirst(file.path.count)
                pins[i].file.name = (pins[i].file.path as NSString).lastPathComponent
            }
        }
    }

    /// Télécharge ce qui manque, un élément après l’autre.
    func sync() {
        guard worker == nil, !pins.isEmpty else { return }
        tried = []
        worker = Task {
            while let pin = pins.first(where: { !tried.contains($0.id) }) {
                tried.insert(pin.id)
                await download(pin)
            }
            worker = nil
        }
    }

    private func download(_ pin: Pin) async {
        guard let server = Server.find(pin.file.server) else { return }
        let id = pin.id
        let file = pin.file
        let target = documents.appendingPathComponent(pin.local)
        let job = Task {
            try await Self.copy(file, to: target, server: server) { value in
                Task { @MainActor in OfflineStore.shared.report(value, for: id) }
            }
        }
        current = (id, job)
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            try await job.value
            errors[id] = nil
            if let i = pins.firstIndex(where: { $0.id == id }), !pins[i].done { pins[i].done = true }
        } catch {
            if !job.isCancelled { errors[id] = error.localizedDescription }
        }
        progress[id] = nil
        current = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func report(_ value: Double, for id: String) {
        if current?.id == id { progress[id] = value }
    }

    private nonisolated static func copy(_ item: RemoteFile, to target: URL, server: Server,
                                         report: @escaping @Sendable (Double) -> Void) async throws {
        var todo: [(file: RemoteFile, url: URL)] = [(item, target)]
        if item.isDirectory { todo = try await contents(of: item.path, at: target, server: server) }
        let total = Double(max(1, todo.reduce(Int64(0)) { $0 + $1.file.size }))
        var before: Int64 = 0
        var shown = 0.0
        for entry in todo {
            try Task.checkCancellation()
            let existing = (try? FileManager.default.attributesOfItem(atPath: entry.url.path)[.size] as? NSNumber)?.int64Value
            if existing == nil || (!entry.file.isLink && existing != entry.file.size) {
                try FileManager.default.createDirectory(at: entry.url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                // Le fichier « .part » permet de reprendre après une coupure.
                let part = entry.url.appendingPathExtension("part")
                try await FTPSession.use(server) { session in
                    try await session.download(entry.file, to: part, resume: true) { bytes in
                        let value = Double(before + bytes) / total
                        if value - shown >= 0.01 {
                            shown = value
                            report(value)
                        }
                    }
                }
                try? FileManager.default.removeItem(at: entry.url)
                try FileManager.default.moveItem(at: part, to: entry.url)
            }
            before += entry.file.size
        }
    }

    private nonisolated static func contents(of folder: String, at target: URL,
                                             server: Server) async throws -> [(file: RemoteFile, url: URL)] {
        // La liste est gardée : le dossier reste consultable hors ligne.
        let listing = try await Listing.fetch(server, folder, lane: .background)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var found: [(file: RemoteFile, url: URL)] = []
        for file in listing.files where !file.name.contains("/") {
            let url = target.appendingPathComponent(file.name)
            if !file.isDirectory { found.append((file, url)) }
            else if !file.isLink { found += try await contents(of: file.path, at: url, server: server) }
        }
        return found
    }
}

struct KeepToggle: View {
    let file: RemoteFile
    @ObservedObject var offline = OfflineStore.shared

    var body: some View {
        Toggle(isOn: Binding(get: { offline.pin(covering: file) != nil },
                             set: { if $0 { offline.keep(file) } else { offline.remove(file) } })) {
            Label("Conserver sur l’appareil", systemImage: "arrow.down.circle")
        }
        // Inclus par un dossier parent : c’est lui qu’il faut décocher.
        .disabled(!offline.isPinned(file) && offline.pin(covering: file) != nil)
    }
}
