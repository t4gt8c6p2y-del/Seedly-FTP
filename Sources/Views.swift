import SwiftUI
import UniformTypeIdentifiers

struct FileRow: View {
    let file: RemoteFile
    var showPath = false

    // Couleur nil : celle choisie dans les réglages.
    private var icon: (String, Color?) {
        if file.isDirectory { return ("folder.fill", nil) }
        switch file.ext {
        case "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "wmv": return ("film", .pink)
        case "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav": return ("music.note", .orange)
        case "jpg", "jpeg", "png", "gif", "heic", "webp": return ("photo", .green)
        case "zip", "rar", "7z", "tar", "gz", "iso": return ("doc.zipper", .brown)
        case "srt", "ass", "vtt": return ("captions.bubble", .teal)
        default: return ("doc.text", .gray)
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon.0).font(.title2).foregroundStyle(icon.1.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tint)).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).lineLimit(2).foregroundStyle(.primary)
                HStack(spacing: 8) {
                    if !file.isDirectory { Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) }
                    if let date = file.date { Text(date, format: .dateTime.day().month().year()) }
                }
                .font(.caption).foregroundStyle(.secondary)
                if showPath {
                    Text(file.parent).font(.caption2).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

/// Une ligne qui ouvre le dossier ou le fichier.
struct FileLink: View {
    let file: RemoteFile
    var showPath = false
    @EnvironmentObject var opener: Opener

    var body: some View {
        if file.isDirectory {
            if let server = Server.find(file.server) {
                NavigationLink { BrowserView(server: server, path: file.path, title: file.name) } label: { FileRow(file: file, showPath: showPath) }
            }
        } else {
            Button { opener.open(file) } label: { FileRow(file: file, showPath: showPath) }
        }
    }
}

struct HomeView: View {
    @EnvironmentObject var favorites: Favorites
    @EnvironmentObject var opener: Opener
    @AppStorage("showPath") private var showPath = false

    var body: some View {
        List {
            ForEach(favorites.files) { file in
                FileLink(file: file, showPath: showPath)
                    .swipeActions { Button("Retirer", role: .destructive) { favorites.remove(file) } }
            }
            .onMove { favorites.files.move(fromOffsets: $0, toOffset: $1) }
        }
        .overlay {
            if favorites.files.isEmpty {
                ContentUnavailableView("Aucun favori", systemImage: "star",
                    description: Text("Dans Fichiers, glisse un élément vers la droite pour l’ajouter ici."))
            }
        }
        .navigationTitle("Favoris")
        .toolbar { if !favorites.files.isEmpty { EditButton() } }
    }
}

enum SortOrder: String, CaseIterable {
    case name = "Nom", date = "Date", size = "Taille"
}

struct BrowserView: View {
    let server: Server
    let path: String
    let title: String
    @EnvironmentObject var favorites: Favorites
    @EnvironmentObject var opener: Opener
    @AppStorage("sort") private var sort = SortOrder.name
    @AppStorage("showHidden") private var showHidden = false
    @State private var seconds: Double?
    @State private var files: [RemoteFile] = []
    @State private var folder = ""
    @State private var search = ""
    @State private var busy = false
    @State private var error: String?
    @State private var renaming: RemoteFile?
    @State private var moving: RemoteFile?
    @State private var deleting: RemoteFile?
    @State private var creating = false
    @State private var importing = false
    @State private var newName = ""

    private var shown: [RemoteFile] {
        files.filter {
            (showHidden || !$0.name.hasPrefix("."))
                && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }
            .sorted { (a: RemoteFile, b: RemoteFile) -> Bool in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                switch sort {
                case .name: return a.name.localizedStandardCompare(b.name) == .orderedAscending
                case .date: return (a.date ?? .distantPast) > (b.date ?? .distantPast)
                case .size: return a.size > b.size
                }
            }
    }

    private func row(_ file: RemoteFile) -> some View {
        FileLink(file: file)
            .swipeActions(edge: .leading) {
                Button { favorites.toggle(file) } label: {
                    Label("Favori", systemImage: favorites.contains(file) ? "star.slash" : "star")
                }.tint(.yellow)
            }
            .swipeActions(allowsFullSwipe: false) {
                Button { deleting = file } label: { Label("Supprimer", systemImage: "trash") }.tint(.red)
            }
            .contextMenu { menu(file) }
    }

    @ViewBuilder
    private func menu(_ file: RemoteFile) -> some View {
        Button { favorites.toggle(file) } label: {
            Label(favorites.contains(file) ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: "star")
        }
        if !file.isDirectory {
            Button { opener.fetch(file, export: true) } label: { Label("Télécharger", systemImage: "square.and.arrow.down") }
        }
        Button { newName = file.name; renaming = file } label: { Label("Renommer", systemImage: "pencil") }
        Button { moving = file } label: { Label("Déplacer", systemImage: "folder") }
        Button(role: .destructive) { deleting = file } label: { Label("Supprimer", systemImage: "trash") }
    }

    private var list: some View {
        let items = shown // un seul tri par mise à jour de l’écran
        return List {
            ForEach(items) { row($0) }
            if let seconds, !items.isEmpty {
                Text("\(items.count) éléments · actualisé en \(String(format: "%.1f", seconds)) s")
                    .font(.footnote).foregroundStyle(.secondary).listRowSeparator(.hidden)
            }
        }
        .overlay {
            if busy && files.isEmpty { ProgressView() }
            else if items.isEmpty && search.isEmpty && !busy && error == nil {
                ContentUnavailableView("Dossier vide", systemImage: "folder")
            }
        }
        .navigationTitle(title)
        .searchable(text: $search, prompt: "Rechercher dans ce dossier")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            if busy && !files.isEmpty { ProgressView() }
            Menu {
                Button { newName = ""; creating = true } label: { Label("Nouveau dossier", systemImage: "folder.badge.plus") }
                Button { importing = true } label: { Label("Envoyer un fichier", systemImage: "square.and.arrow.up") }
                Toggle(isOn: $showHidden) { Label("Éléments cachés", systemImage: "eye") }
                Picker("Trier par", selection: $sort) {
                    ForEach(SortOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }

    var body: some View {
        list
        .alert("Nouveau dossier", isPresented: $creating) {
            TextField("Nom", text: $newName)
            Button("Créer") {
                let target = joinPath(folder, newName)
                if !newName.isEmpty { act { try await $0.makeDirectory(target) } }
            }
            Button("Annuler", role: .cancel) {}
        }
        .alert("Renommer", isPresented: $renaming.isPresent(), presenting: renaming) { file in
            TextField("Nom", text: $newName)
            Button("Renommer") {
                let target = joinPath(file.parent, newName)
                if !newName.isEmpty && !newName.contains("/") && target != file.path { move(file, to: target) }
            }
            Button("Annuler", role: .cancel) {}
        }
        .alert("Supprimer ?", isPresented: $deleting.isPresent(), presenting: deleting) { file in
            Button("Supprimer", role: .destructive) {
                act { try await $0.delete(file) } then: { favorites.remove(file) }
            }
            Button("Annuler", role: .cancel) {}
        } message: { file in
            Text(file.isDirectory ? "Le dossier « \(file.name) » et tout son contenu seront effacés de la seedbox." : "« \(file.name) » sera effacé de la seedbox.")
        }
        .alert("Erreur", isPresented: $error.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .sheet(item: $moving) { file in
            NavigationStack {
                FolderPicker(server: server, path: "", title: "Déplacer vers", cancel: { moving = nil }) { destination in
                    moving = nil
                    let target = joinPath(destination, file.name)
                    if target != file.path { move(file, to: target) }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            let target = joinPath(folder, url.lastPathComponent)
            if files.contains(where: { $0.path == target }) {
                error = "Un fichier porte déjà ce nom ici."
                return
            }
            act { session in
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try await session.upload(url, to: target)
            }
        }
    }

    private func move(_ file: RemoteFile, to target: String) {
        act { try await $0.rename(file.path, to: target) } then: { favorites.move(file, to: target) }
    }

    private func load() async {
        // Affichage immédiat de la dernière liste connue, puis mise à jour.
        if files.isEmpty, let cached = ListingCache.load(server.id, path) {
            folder = cached.folder
            files = cached.files
        }
        busy = true
        defer { busy = false }
        do {
            // Tâche séparée : quitter l’écran ne coupe pas la connexion réutilisable.
            let began = Date()
            let listing = try await Task { try await Listing.fetch(server, path) }.value
            seconds = -began.timeIntervalSinceNow
            folder = listing.folder
            files = listing.files
            let subfolders = listing.files.filter {
                $0.isDirectory && !$0.isLink && (showHidden || !$0.name.hasPrefix("."))
            }
            await Prefetcher.shared.load(subfolders.map { (server, $0.path) })
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func act(_ work: @escaping (FTPSession) async throws -> Void, then: @escaping () -> Void = {}) {
        Task {
            busy = true
            do {
                try await FTPSession.use(server, lane: .browse) { try await work($0) }
                then()
            } catch {
                self.error = error.localizedDescription
            }
            await load()
        }
    }
}

struct FolderPicker: View {
    let server: Server
    let path: String
    let title: String
    let cancel: () -> Void
    let choose: (String) -> Void
    @AppStorage("showHidden") private var showHidden = false
    @State private var folders: [RemoteFile] = []
    @State private var current = ""
    @State private var error: String?

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(folders.filter { showHidden || !$0.name.hasPrefix(".") }) { folder in
                NavigationLink {
                    FolderPicker(server: server, path: folder.path, title: folder.name, cancel: cancel, choose: choose)
                } label: { FileRow(file: folder) }
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Annuler", action: cancel) }
            ToolbarItem(placement: .bottomBar) { Button("Déplacer ici") { choose(current) }.disabled(current.isEmpty) }
        }
        .task {
            do {
                let listing = try await Listing.fetch(server, path)
                current = listing.folder
                folders = listing.files.filter(\.isDirectory)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct SettingsView: View {
    @AppStorage("window") private var window = 5
    @AppStorage("accent") private var accent = "indigo"
    @AppStorage("showPath") private var showPath = false

    var body: some View {
        Form {
            Section("Couleur") {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ForEach(Theme.presets, id: \.self) { name in
                        Button { accent = name } label: {
                            Circle().fill(Theme.color(name)).frame(width: 26, height: 26)
                                .overlay {
                                    if accent == name {
                                        Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.white)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                    ColorPicker("Couleur personnalisée",
                                selection: Binding(get: { Theme.color(accent) }, set: { accent = Theme.hex($0) }),
                                supportsOpacity: false)
                        .labelsHidden()
                }
            }
            Section("Favoris") {
                Toggle("Afficher le chemin du dossier", isOn: $showPath)
            }
            Section {
                LabeledContent("Minutes d’avance") {
                    TextField("5", value: $window, format: .number)
                        .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                }
                Stepper(window <= 0 ? "Sans limite" : "\(window) min", value: $window, in: 0...600)
            } header: { Text("Lecture") } footer: {
                Text("Limite ce qui est téléchargé devant la position de lecture. Avec 0, tout le reste du fichier est téléchargé.")
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .onChange(of: window) { _, value in if value < 0 { window = 0 } }
        .navigationTitle("Réglages")
    }
}
