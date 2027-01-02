import SwiftUI

/// Recherche dans un dossier et ses sous-dossiers. Le serveur n’est parcouru qu’une fois :
/// continuer à taper ne fait que filtrer ce qui a déjà été lu.
@MainActor
final class SubfolderSearch: ObservableObject {
    @Published private(set) var results: [RemoteFile] = []
    @Published private(set) var scanning = false
    @Published private(set) var folders = 0
    @Published private(set) var note: String?
    /// Texte auquel correspondent les résultats affichés.
    private(set) var text = ""

    private static let maxFolders = 2000 // au-delà, le parcours s’arrête
    private static let maxResults = 500 // au-delà, il faut préciser le texte
    private var found: [RemoteFile] = []
    private var key = ""
    private var task: Task<Void, Never>?

    var truncated: Bool { results.count >= Self.maxResults }

    func search(_ query: String, in root: String, of server: Server, hidden: Bool) {
        text = query
        let wanted = "\(server.id.uuidString)|\(hidden)|\(root)"
        if wanted == key {
            results = Array(matches(found).prefix(Self.maxResults))
        } else {
            key = wanted
            scan(root, of: server, hidden: hidden)
        }
    }

    /// Après un changement sur le serveur : la prochaine recherche relira tout.
    func reset() {
        task?.cancel()
        key = ""
        text = ""
        found = []
        results = []
        folders = 0
        note = nil
        scanning = false
    }

    private func matches(_ files: [RemoteFile]) -> [RemoteFile] {
        let query = text
        return files.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func add(_ files: [RemoteFile]) {
        found += files
        if !truncated { results += matches(files).prefix(Self.maxResults - results.count) }
    }

    private func scan(_ root: String, of server: Server, hidden: Bool) {
        task?.cancel()
        found = []
        results = []
        folders = 0
        note = nil
        scanning = true
        // weak : si l’écran est fermé, le parcours s’arrête tout seul.
        task = Task { [weak self] in
            var queue = [root]
            var next = 0
            var failures = 0
            var unreadable = 0
            while next < queue.count && next < Self.maxFolders && failures < 6 {
                // Deux dossiers à la fois : plus rapide, sans multiplier les connexions.
                let batch = Array(queue[next..<min(next + 2, queue.count)])
                next += batch.count
                let lists = await Self.list(batch, of: server)
                guard let self, !Task.isCancelled else { return }
                for (path, listed) in lists {
                    // Hors ligne ou dossier illisible : dernière liste connue.
                    var files = listed ?? ListingCache.load(server.id, path)?.files ?? []
                    if listed != nil { failures = 0 }
                    else if files.isEmpty { failures += 1; unreadable += 1 }
                    if !hidden { files.removeAll { $0.name.hasPrefix(".") } }
                    // Les liens ne sont pas suivis : ils pourraient tourner en rond.
                    queue += files.filter { $0.isDirectory && !$0.isLink }.map(\.path)
                    self.add(files)
                }
                self.folders = next
            }
            guard let self else { return }
            self.scanning = false
            if failures >= 6 { self.note = "Connexion perdue : résultats incomplets." }
            else if next < queue.count { self.note = "Recherche limitée à \(Self.maxFolders) dossiers." }
            else if unreadable > 0 { self.note = "\(unreadable) dossier(s) illisible(s)." }
        }
    }

    private nonisolated static func list(_ paths: [String], of server: Server) async -> [(String, [RemoteFile]?)] {
        await withTaskGroup(of: (String, [RemoteFile]?).self) { group in
            for path in paths {
                group.addTask { (path, try? await Listing.fetch(server, path, lane: .background).files) }
            }
            var all: [(String, [RemoteFile]?)] = []
            for await item in group { all.append(item) }
            return all
        }
    }
}
