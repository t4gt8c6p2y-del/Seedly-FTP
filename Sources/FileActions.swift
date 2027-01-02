import SwiftUI

/// Renommer, déplacer, supprimer : les mêmes actions depuis Fichiers et depuis les favoris.
@MainActor
final class FileActions: ObservableObject {
    @Published var renaming: RemoteFile?
    @Published var moving: RemoteFile?
    @Published var deleting: RemoteFile?
    @Published var newName = ""
    @Published var error: String?
    @Published private(set) var busy = false
    /// Augmente après chaque action : la liste affichée se recharge.
    @Published private(set) var revision = 0

    /// Exécute une commande sur la seedbox.
    func run(on id: UUID?, _ work: @escaping (FTPSession) async throws -> Void,
             then: @escaping () -> Void = {}) {
        guard let server = Server.find(id) else {
            error = "Ce serveur n’existe plus."
            return
        }
        busy = true
        Task {
            do {
                try await FTPSession.use(server, lane: .browse) { try await work($0) }
                then()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
            revision += 1
        }
    }

    func rename(_ file: RemoteFile, favorites: Favorites) {
        guard !newName.isEmpty, !newName.contains("/") else { return }
        apply([(file: file, target: joinPath(file.parent, newName))], favorites: favorites)
    }

    /// Un élément déjà contenu dans un dossier de la même sélection suit ce dossier.
    private func topLevel(_ items: [RemoteFile]) -> [RemoteFile] {
        items.filter { item in !items.contains { $0.isDirectory && item.path.hasPrefix($0.path + "/") } }
    }

    func move(_ items: [RemoteFile], into destination: String, favorites: Favorites) {
        apply(topLevel(items).map { (file: $0, target: joinPath(destination, $0.name)) }, favorites: favorites)
    }

    /// Déplace ou renomme sans jamais écraser un élément du même nom.
    private func apply(_ pairs: [(file: RemoteFile, target: String)], favorites: Favorites) {
        let moves = pairs.filter { $0.target != $0.file.path }
        guard let first = moves.first else { return }
        let destination = (first.target as NSString).deletingLastPathComponent
        run(on: first.file.server) { session in
            var taken = Set(try await session.list(destination).map(\.name))
            // insert échoue aussi quand deux éléments déplacés portent le même nom.
            for move in moves {
                let name = (move.target as NSString).lastPathComponent
                if !taken.insert(name).inserted {
                    throw FTPError("« \(name) » existe déjà dans ce dossier ou deux fois dans la sélection.")
                }
            }
            for move in moves { try await session.rename(move.file.path, to: move.target) }
        } then: {
            for move in moves {
                favorites.move(move.file, to: move.target)
                OfflineStore.shared.moved(move.file, to: move.target)
                TagStore.shared.move(move.file, to: move.target)
            }
        }
    }

    func delete(_ selected: [RemoteFile], favorites: Favorites) {
        let items = topLevel(selected)
        guard let first = items.first else { return }
        run(on: first.server) { session in
            for file in items { try await session.delete(file) }
        } then: {
            for file in items {
                favorites.remove(file)
                TagStore.shared.remove(file)
            }
        }
    }
}

/// Menu d’appui long d’un fichier, identique dans Fichiers et dans les favoris.
struct FileMenu: View {
    let file: RemoteFile
    let actions: FileActions
    let favorites: Favorites
    let opener: Opener
    /// Fourni depuis Accueil seulement : ouvre le dossier qui contient l’élément.
    var reveal: ((RemoteFile) -> Void)? = nil

    var body: some View {
        let starred = favorites.contains(file)
        if let reveal {
            Button { reveal(file) } label: { Label("Voir dans le dossier parent", systemImage: "arrow.turn.left.up") }
        }
        Button { favorites.toggle(file) } label: {
            Label(starred ? "Retirer des favoris" : "Ajouter aux favoris",
                  systemImage: starred ? "star.slash" : "star")
        }
        TagMenu(file: file)
        if !file.isDirectory {
            Button { opener.fetch(file, export: true) } label: { Label("Partager", systemImage: "square.and.arrow.up") }
        }
        KeepToggle(file: file)
        Button { actions.newName = file.name; actions.renaming = file } label: { Label("Renommer", systemImage: "pencil") }
        Button { actions.moving = file } label: { Label("Déplacer", systemImage: "folder") }
        Button(role: .destructive) { actions.deleting = file } label: { Label("Supprimer", systemImage: "trash") }
    }
}

private struct FileDialogs: ViewModifier {
    @ObservedObject var actions: FileActions
    let favorites: Favorites

    func body(content: Content) -> some View {
        content
            .alert("Renommer", isPresented: $actions.renaming.isPresent(), presenting: actions.renaming) { file in
                TextField("Nom", text: $actions.newName)
                Button("Renommer") { actions.rename(file, favorites: favorites) }
                Button("Annuler", role: .cancel) {}
            }
            .alert("Supprimer ?", isPresented: $actions.deleting.isPresent(), presenting: actions.deleting) { file in
                Button("Supprimer", role: .destructive) { actions.delete([file], favorites: favorites) }
                Button("Annuler", role: .cancel) {}
            } message: { file in
                Text(file.isDirectory ? "Le dossier « \(file.name) » et tout son contenu seront effacés de la seedbox." : "« \(file.name) » sera effacé de la seedbox.")
            }
            .sheet(item: $actions.moving) { file in
                if let server = Server.find(file.server) {
                    NavigationStack {
                        FolderPicker(server: server, path: "", title: "Déplacer vers", cancel: { actions.moving = nil }) { destination in
                            actions.moving = nil
                            actions.move([file], into: destination, favorites: favorites)
                        }
                    }
                }
            }
            .alert("Erreur", isPresented: $actions.error.isPresent()) {
                Button("OK", role: .cancel) {}
            } message: { Text(actions.error ?? "") }
    }
}

extension View {
    func fileDialogs(_ actions: FileActions, favorites: Favorites) -> some View {
        modifier(FileDialogs(actions: actions, favorites: favorites))
    }
}
