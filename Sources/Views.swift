import SwiftUI
import UniformTypeIdentifiers

struct FileRow: View {
    let file: RemoteFile
    var showPath = false
    @ObservedObject var offline = OfflineStore.shared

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

    @ViewBuilder
    private func status(_ pin: Pin) -> some View {
        if offline.localURL(file) != nil || (file.isDirectory && pin.done && offline.progress[pin.id] == nil) {
            Image(systemName: "arrow.down.circle.fill")
        } else if offline.errors[pin.id] != nil {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        } else {
            Text("\(Int((offline.progress[pin.id] ?? 0) * 100)) %").monospacedDigit()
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
            if let pin = offline.pin(covering: file) {
                Spacer()
                status(pin).font(.caption).foregroundStyle(.secondary)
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
    @ObservedObject var offline = OfflineStore.shared
    @AppStorage("showPath") private var showPath = false

    var body: some View {
        List {
            if !favorites.files.isEmpty {
                Section("Favoris") {
                    ForEach(favorites.files) { file in
                        FileLink(file: file, showPath: showPath)
                            .swipeActions { Button("Retirer", role: .destructive) { favorites.remove(file) } }
                            .contextMenu { KeepToggle(file: file) }
                    }
                    .onMove { favorites.files.move(fromOffsets: $0, toOffset: $1) }
                }
            }
            if !offline.pins.isEmpty {
                Section("Sur l’appareil") {
                    ForEach(offline.pins) { pin in
                        VStack(alignment: .leading, spacing: 4) {
                            FileLink(file: pin.file)
                            if let message = offline.errors[pin.id] {
                                Text(message).font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Retirer", role: .destructive) { offline.remove(pin.file) }
                        }
                        .contextMenu { KeepToggle(file: pin.file) }
                    }
                }
            }
        }
        .overlay {
            if favorites.files.isEmpty && offline.pins.isEmpty {
                ContentUnavailableView("Rien pour l’instant", systemImage: "star",
                    description: Text("Dans Fichiers, glisse un élément vers la droite pour l’ajouter aux favoris."))
            }
        }
        .navigationTitle("Accueil")
        .toolbar { if !favorites.files.isEmpty { EditButton() } }
    }
}

/// « il y a » en secondes, minutes, heures…
func ago(_ date: Date) -> String {
    let s = max(0, Int(-date.timeIntervalSinceNow))
    switch s {
    case ..<60: return "\(s) s"
    case ..<3600: return "\(s / 60) min"
    case ..<86_400: return "\(s / 3600) h"
    case ..<2_592_000: return "\(s / 86_400) j"
    case ..<31_536_000: return "\(s / 2_592_000) mois"
    default: return s < 63_072_000 ? "1 an" : "\(s / 31_536_000) ans"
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
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var movingMany = false
    @State private var deletingMany = false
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
        KeepToggle(file: file)
        Button { newName = file.name; renaming = file } label: { Label("Renommer", systemImage: "pencil") }
        Button { moving = file } label: { Label("Déplacer", systemImage: "folder") }
        Button(role: .destructive) { deleting = file } label: { Label("Supprimer", systemImage: "trash") }
    }

    private var chosen: [RemoteFile] { files.filter { selection.contains($0.id) } }

    private func endSelection() {
        selecting = false
        selection = []
    }

    /// Déplace sans jamais écraser un élément du même nom.
    private func move(_ items: [RemoteFile], into destination: String) {
        let moves = items.map { (file: $0, target: joinPath(destination, $0.name)) }.filter { $0.target != $0.file.path }
        guard !moves.isEmpty else { return }
        act { session in
            let taken = Set(try await session.list(destination).map(\.name))
            if let conflict = moves.first(where: { taken.contains($0.file.name) }) {
                throw FTPError("« \(conflict.file.name) » existe déjà dans ce dossier.")
            }
            for move in moves { try await session.rename(move.file.path, to: move.target) }
        } then: {
            for move in moves {
                favorites.move(move.file, to: move.target)
                OfflineStore.shared.moved(move.file, to: move.target)
            }
        }
    }

    @ToolbarContentBuilder
    private var selectionBar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            let all = !shown.isEmpty && selection.count == shown.count
            Button(all ? "Tout désélectionner" : "Tout sélectionner") {
                selection = all ? [] : Set(shown.map(\.id))
            }
        }
        ToolbarItem(placement: .topBarTrailing) { Button("Terminé") { endSelection() }.fontWeight(.semibold) }
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                let all = chosen.allSatisfy { favorites.contains($0) }
                for file in chosen where all || !favorites.contains(file) { favorites.toggle(file) }
                endSelection()
            } label: { Image(systemName: "star") }
            .disabled(selection.isEmpty)
            Spacer()
            Button {
                let store = OfflineStore.shared
                let all = chosen.allSatisfy { store.isPinned($0) }
                for file in chosen { if all { store.remove(file) } else { store.keep(file) } }
                endSelection()
            } label: { Image(systemName: "arrow.down.circle") }
            .disabled(selection.isEmpty)
            Spacer()
            Button { movingMany = true } label: { Image(systemName: "folder") }
                .disabled(selection.isEmpty)
            Spacer()
            Button {
                opener.export(chosen.filter { !$0.isDirectory })
                endSelection()
            } label: { Image(systemName: "square.and.arrow.up") }
            .disabled(!chosen.contains { !$0.isDirectory })
            Spacer()
            Button(role: .destructive) { deletingMany = true } label: { Image(systemName: "trash") }
                .disabled(selection.isEmpty)
        }
    }

    private var heading: String {
        selecting ? "\(selection.count) sélectionné(s)" : title
    }

    private var table: some View {
        let items = shown // un seul tri par mise à jour de l’écran
        let latest = files.compactMap(\.date).max()
        return List(selection: $selection) {
            ForEach(items) { file in
                // En sélection, un appui coche la ligne au lieu de l’ouvrir.
                if selecting { FileRow(file: file) } else { row(file) }
            }
            if let seconds, !items.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    // Une seule ligne, avec le même séparateur entre chaque information.
                    Text(([items.count == 1 ? "1 élément" : "\(items.count) éléments",
                           "affiché en \(seconds.formatted(.number.precision(.fractionLength(1)))) s"]
                          + (latest.map { ["dernière modification il y a \(ago($0))"] } ?? []))
                        .joined(separator: "  ·  "))
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity)
                }
                .listRowSeparator(.hidden)
                .selectionDisabled()
            }
        }
        .overlay {
            if busy && files.isEmpty { ProgressView() }
            else if items.isEmpty && search.isEmpty && !busy && error == nil {
                ContentUnavailableView("Dossier vide", systemImage: "folder")
            }
        }
    }

    private var list: some View {
        table
        .environment(\.editMode, .constant(selecting ? .active : .inactive))
        .navigationTitle(heading)
        .navigationBarBackButtonHidden(selecting)
        .toolbar(selecting ? .hidden : .visible, for: .tabBar)
        .searchable(text: $search, prompt: "Rechercher dans ce dossier")
        .refreshable { await load() }
        .task { await load() }
        .toolbar {
            if selecting {
                selectionBar
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if busy && !files.isEmpty { ProgressView() }
                                Menu {
                        Button { selecting = true } label: { Label("Sélectionner", systemImage: "checkmark.circle") }
                            .disabled(files.isEmpty)
                        Button { newName = ""; creating = true } label: { Label("Nouveau dossier", systemImage: "folder.badge.plus") }
                        Button { importing = true } label: { Label("Envoyer un fichier", systemImage: "square.and.arrow.up") }
                        Toggle(isOn: $showHidden) { Label("Éléments cachés", systemImage: "eye") }
                        Picker("Trier par", selection: $sort) {
                            ForEach(SortOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
    }

    private var batchActions: some View {
        list
        .sheet(isPresented: $movingMany) {
            NavigationStack {
                FolderPicker(server: server, path: "", title: "Déplacer vers", cancel: { movingMany = false }) { destination in
                    movingMany = false
                    move(chosen, into: destination)
                    endSelection()
                }
            }
        }
        .alert("Supprimer la sélection ?", isPresented: $deletingMany) {
            Button("Supprimer", role: .destructive) {
                let items = chosen
                endSelection()
                act { session in
                    for file in items { try await session.delete(file) }
                } then: {
                    for file in items { favorites.remove(file) }
                }
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("\(selection.count) élément(s) seront effacés de la seedbox, avec le contenu des dossiers.")
        }
    }

    var body: some View {
        batchActions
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
                    move([file], into: destination)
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
        act { try await $0.rename(file.path, to: target) } then: {
            favorites.move(file, to: target)
            OfflineStore.shared.moved(file, to: target)
        }
    }

    private func load() async {
        // Affichage immédiat de la dernière liste connue, puis mise à jour.
        let began = Date()
        let first = files.isEmpty
        if first, let cached = ListingCache.load(server.id, path) {
            folder = cached.folder
            files = cached.files
            seconds = -began.timeIntervalSinceNow
        }
        let fromCache = first && !files.isEmpty
        busy = true
        defer { busy = false }
        do {
            // Tâche séparée : quitter l’écran ne coupe pas la connexion réutilisable.
            let listing = try await Task { try await Listing.fetch(server, path) }.value
            if first && !fromCache { seconds = -began.timeIntervalSinceNow }
            folder = listing.folder
            files = listing.files
            let subfolders = listing.files.filter {
                $0.isDirectory && !$0.isLink && (showHidden || !$0.name.hasPrefix("."))
            }
            await Prefetcher.shared.load(subfolders.map { (server, $0.path) })
        } catch {
            // Dossier conservé sur l’appareil : la liste enregistrée suffit hors ligne.
            let offline = !files.isEmpty && OfflineStore.shared.covers(server.id, folder)
            if !Task.isCancelled && !offline { self.error = error.localizedDescription }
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
    @AppStorage("showBuffer") private var showBuffer = true

    private var choices: [Int] { Set([0, 1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, window]).sorted() }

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
                Picker("Prétélécharger à l’avance", selection: $window) {
                    ForEach(choices, id: \.self) { Text($0 == 0 ? "Sans limite" : "\($0) min").tag($0) }
                }
                Toggle("Afficher le prétéléchargement", isOn: $showBuffer)
            } header: { Text("Lecture") } footer: {
                Text("Limite ce qui est téléchargé devant la position de lecture.")
            }
        }
        .navigationTitle("Réglages")
    }
}
