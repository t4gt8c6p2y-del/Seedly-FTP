import SwiftUI
import UniformTypeIdentifiers

struct FileRow: View {
    let file: RemoteFile
    var showPath = false
    @ObservedObject var offline = OfflineStore.shared
    @ObservedObject var tags = TagStore.shared
    @AppStorage("tagColors") private var tagColors = true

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
            // Le tag l’emporte sur la couleur de l’app et sur celle du type de fichier.
            let color = (tagColors ? tags.tag(of: file)?.color : nil) ?? icon.1
            Image(systemName: icon.0).font(.title2).foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tint)).frame(width: 30)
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
            if let server = file.server {
                NavigationLink(value: Route(server: server, path: file.path, title: file.name)) {
                    FileRow(file: file, showPath: showPath)
                }
            }
        } else {
            Button { opener.open(file) } label: { FileRow(file: file, showPath: showPath) }
        }
    }
}

/// Un dossier à ouvrir, avec éventuellement l’élément à y repérer.
struct Route: Hashable {
    let server: UUID
    let path: String
    let title: String
    var highlight: String?
}

extension View {
    func folderDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            if let server = Server.find(route.server) {
                BrowserView(server: server, path: route.path, title: route.title, highlight: route.highlight)
            }
        }
    }
}

extension NavigationPath {
    /// Ouvre le dossier qui contient l’élément, qui y sera surligné.
    mutating func reveal(_ file: RemoteFile) {
        guard let server = Server.find(file.server) else { return }
        let name = (file.parent as NSString).lastPathComponent
        append(Route(server: server.id, path: file.parent,
                     title: name.isEmpty || name == "/" ? server.title : name, highlight: file.id))
    }
}

struct HomeView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject var favorites: Favorites
    @EnvironmentObject var opener: Opener
    @ObservedObject var offline = OfflineStore.shared
    @ObservedObject var tags = TagStore.shared
    @AppStorage("showPath") private var showPath = false
    // En @State et non en @AppStorage : sinon le pliage n’est pas animé.
    @State private var closed = Set(UserDefaults.standard.stringArray(forKey: "closedSections") ?? [])
    @State private var renamedTag: FileTag?
    @State private var tagName = ""
    @StateObject private var actions = FileActions()

    var body: some View {
        List {
            favoritesSection
            offlineSection
            tagsSection
        }
        // Ce style de liste fait glisser les lignes quand on plie ou déplie une catégorie.
        .listStyle(.sidebar)
        .animation(.default, value: closed)
        .navigationTitle("Accueil")
        .toolbar {
            if actions.busy { ProgressView() }
            EditButton()
        }
        .fileDialogs(actions, favorites: favorites)
        .alert("Nom du tag", isPresented: $renamedTag.isPresent(), presenting: renamedTag) { tag in
            TextField(tag.name, text: $tagName)
            Button("Renommer") { tags.rename(tag, to: tagName) }
            Button("Annuler", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var favoritesSection: some View {
        if !favorites.files.isEmpty {
            Section(isExpanded: expanded("favorites")) {
                ForEach(favorites.files) { file in
                    FileLink(file: file, showPath: showPath)
                        .swipeActions {
                            Button(role: .destructive) { favorites.unfavorite(file) } label: {
                                Label("Retirer", systemImage: "star.slash")
                            }
                        }
                        .contextMenu { menu(file) }
                }
                .onMove { favorites.files.move(fromOffsets: $0, toOffset: $1) }
            } header: { Text("Favoris") }
        }
    }

    @ViewBuilder
    private var offlineSection: some View {
        if !offline.pins.isEmpty {
            Section(isExpanded: expanded("offline")) {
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
                    .contextMenu { menu(pin.file) }
                }
                .onMove { offline.move(fromOffsets: $0, toOffset: $1) }
            } header: { Text("Sur l’appareil") }
        }
    }

    private var tagsSection: some View {
        Section(isExpanded: expanded("tags")) {
            ForEach(tags.order) { tag in tagFolder(tag) }
                .onMove { tags.moveTags(fromOffsets: $0, toOffset: $1) }
        } header: { Text("Tags") }
    }

    private func tagFolder(_ tag: FileTag) -> some View {
        NavigationLink(value: tag) {
            HStack(spacing: 14) {
                Image(systemName: "circle.fill").foregroundStyle(tag.color).frame(width: 30)
                Text(tags.title(tag))
                Spacer()
                Text("\(tags.files(tag).count)").foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button { tagName = tags.title(tag); renamedTag = tag } label: { Label("Renommer", systemImage: "pencil") }
        }
    }

    /// Catégorie dépliée ou non, retenue d’une fois sur l’autre.
    private func expanded(_ key: String) -> Binding<Bool> {
        Binding(get: { !closed.contains(key) }, set: { value in
            withAnimation {
                if value { closed.remove(key) } else { closed.insert(key) }
                UserDefaults.standard.set(Array(closed), forKey: "closedSections")
            }
        })
    }

    private func menu(_ file: RemoteFile) -> some View {
        FileMenu(file: file, actions: actions, favorites: favorites, opener: opener, reveal: { path.reveal($0) })
    }
}

/// Le « dossier » d’un tag : tout ce qui porte cette couleur.
struct TagFolderView: View {
    let tag: FileTag
    @Binding var path: NavigationPath
    @EnvironmentObject var favorites: Favorites
    @EnvironmentObject var opener: Opener
    @ObservedObject var tags = TagStore.shared
    @AppStorage("showPath") private var showPath = false
    @StateObject private var actions = FileActions()

    var body: some View {
        let files = tags.files(tag)
        return List {
            ForEach(files) { file in
                FileLink(file: file, showPath: showPath)
                    .swipeActions {
                        Button { tags.set(nil, on: file) } label: { Label("Retirer", systemImage: "tag.slash") }
                            .tint(.gray)
                    }
                    .contextMenu {
                        FileMenu(file: file, actions: actions, favorites: favorites, opener: opener,
                                 reveal: { path.reveal($0) })
                    }
            }
        }
        .overlay {
            if files.isEmpty {
                ContentUnavailableView("Dossier vide", systemImage: "tag",
                    description: Text("Reste appuyé sur un fichier ou un dossier, puis choisis ce tag."))
            }
        }
        .navigationTitle(tags.title(tag))
        .navigationBarTitleDisplayMode(.inline)
        .fileDialogs(actions, favorites: favorites)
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
    var highlight: String? = nil
    @EnvironmentObject var favorites: Favorites
    @EnvironmentObject var opener: Opener
    @AppStorage("accent") private var accent = "indigo"
    @State private var flash: String?
    @State private var revealed = false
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
    @State private var creating = false
    @State private var importing = false
    @StateObject private var actions = FileActions()
    @AppStorage("deepSearch") private var deepSearch = false
    @StateObject private var crawler = SubfolderSearch()
    @ObservedObject private var tags = TagStore.shared

    /// Vrai quand la recherche porte aussi sur les sous-dossiers.
    private var searchingDeep: Bool { deepSearch && !search.isEmpty }
    private var searchKey: String { searchingDeep ? "\(folder)|\(showHidden)|\(search)" : "" }
    private var candidates: [RemoteFile] {
        if searchingDeep { return crawler.results }
        return files.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    private var shown: [RemoteFile] {
        candidates.filter { showHidden || !$0.name.hasPrefix(".") || $0.id == highlight }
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
        FileLink(file: file, showPath: searchingDeep)
            .swipeActions(edge: .leading) {
                Button { favorites.toggle(file) } label: {
                    Label("Favori", systemImage: favorites.contains(file) ? "star.slash" : "star")
                }.tint(.yellow)
            }
            .swipeActions(allowsFullSwipe: false) {
                Button { actions.deleting = file } label: { Label("Supprimer", systemImage: "trash") }.tint(.red)
            }
            .contextMenu { FileMenu(file: file, actions: actions, favorites: favorites, opener: opener) }
    }

    private var chosen: [RemoteFile] {
        (searchingDeep ? crawler.results : files).filter { selection.contains($0.id) }
    }

    private func runSearch() {
        crawler.search(search, in: folder.isEmpty ? path : folder, of: server, hidden: showHidden)
    }

    /// Le contenu du serveur a pu changer : on relit tout.
    private func rescan() {
        crawler.reset()
        if searchingDeep { runSearch() }
    }

    private func setSelecting(_ on: Bool) {
        withAnimation(.snappy(duration: 0.35)) {
            selecting = on
            selection = []
        }
    }

    private func endSelection() { setSelecting(false) }

    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            let all = !shown.isEmpty && selection.count == shown.count
            Button(all ? "Tout désélectionner" : "Tout sélectionner") {
                selection = all ? [] : Set(shown.map(\.id))
            }
        }
        ToolbarItem(placement: .topBarTrailing) { Button("Terminé") { endSelection() }.fontWeight(.semibold) }
    }

    /// Actions sur la sélection : notre propre barre, qui glisse à la place des onglets.
    private var selectionBar: some View {
        // Si tout est déjà en favori, le bouton retire : étoile barrée.
        let starred = !selection.isEmpty && chosen.allSatisfy { favorites.contains($0) }
        return HStack(spacing: 0) {
            moreMenu
            barButton("arrow.down.circle", "Conserver sur l’appareil") {
                let store = OfflineStore.shared
                let all = chosen.allSatisfy { store.isPinned($0) }
                for file in chosen { if all { store.remove(file) } else { store.keep(file) } }
                endSelection()
            }
            barButton("square.and.arrow.up", "Partager", disabled: !chosen.contains { !$0.isDirectory }) {
                opener.export(chosen.filter { !$0.isDirectory })
                endSelection()
            }
            barButton(starred ? "star.slash" : "star", "Favoris") {
                for file in chosen where starred || !favorites.contains(file) { favorites.toggle(file) }
                endSelection()
            }
            barButton("trash", "Supprimer", role: .destructive) { deletingMany = true }
        }
        .font(.title3)
        .frame(height: 62)
        .glassShape(Capsule())
        .padding(.horizontal, 21)
    }

    /// Les actions sans bouton à elles : tag et déplacement.
    private var moreMenu: some View {
        Menu {
            Menu {
                Button("Aucun") { tagSelection(nil) }
                ForEach(tags.order) { tag in
                    Button { tagSelection(tag) } label: {
                        Label { Text(tags.title(tag)) } icon: { Image(uiImage: tag.dot) }
                    }
                }
            } label: { Label("Tag", systemImage: "tag") }
            Button { movingMany = true } label: { Label("Déplacer", systemImage: "folder") }
        } label: {
            Image(systemName: "ellipsis")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .disabled(selection.isEmpty)
        .accessibilityLabel("Autres actions")
    }

    private func tagSelection(_ tag: FileTag?) {
        for file in chosen { tags.set(tag, on: file) }
        endSelection()
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        let bar = VStack(spacing: 0) {
            Spacer(minLength: 0)
            if selecting { selectionBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        if #available(iOS 26.0, *) {
            // Comme les onglets : à 21 pt du bas de l’écran.
            bar.padding(.bottom, 21).ignoresSafeArea(.container, edges: .bottom)
        } else {
            bar
        }
    }

    private func barButton(_ icon: String, _ label: String, role: ButtonRole? = nil, disabled: Bool? = nil,
                           action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: icon)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .tint(role == .destructive ? Color.red : nil)
        .disabled(disabled ?? selection.isEmpty)
        .accessibilityLabel(label)
    }

    private var heading: String {
        selecting ? "\(selection.count) sélectionné(s)" : title
    }

    private var table: some View {
        let items = shown // un seul tri par mise à jour de l’écran
        let latest = files.compactMap(\.date).max()
        return ScrollViewReader { proxy in
            rows(items, latest: latest)
                .onChange(of: files, initial: true) { locate(proxy) }
        }
    }

    private func rows(_ items: [RemoteFile], latest: Date?) -> some View {
        return List(selection: selecting ? $selection : nil) {
            ForEach(items) { file in
                // En sélection, un appui coche la ligne au lieu de l’ouvrir.
                Group {
                    if selecting { FileRow(file: file, showPath: searchingDeep) } else { row(file) }
                }
                .listRowBackground(flash == file.id ? Theme.color(accent).opacity(0.3) : nil)
            }
            if searchingDeep {
                searchStatus(items.count)
            } else if let seconds, !items.isEmpty {
                folderStatus(items.count, seconds: seconds, latest: latest)
            }
        }
        .overlay {
            if busy && files.isEmpty { ProgressView() }
            else if searchingDeep && items.isEmpty && !crawler.scanning && crawler.text == search {
                ContentUnavailableView.search(text: search)
            }
            else if items.isEmpty && search.isEmpty && !busy && actions.error == nil {
                ContentUnavailableView("Dossier vide", systemImage: "folder")
            }
        }
    }

    private func folderStatus(_ count: Int, seconds: Double, latest: Date?) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            // Une seule ligne, avec le même séparateur entre chaque information.
            Text(([count == 1 ? "1 élément" : "\(count) éléments",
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

    private func searchStatus(_ count: Int) -> some View {
        VStack(spacing: 4) {
            if crawler.scanning {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Recherche dans les sous-dossiers… (\(crawler.folders) lus)")
                }
            } else {
                Text(count == 1 ? "1 résultat" : "\(count) résultats")
            }
            if crawler.truncated { Text("Seuls les premiers résultats sont affichés : précise ta recherche.") }
            if let note = crawler.note { Text(note) }
        }
        .font(.caption2).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .listRowSeparator(.hidden)
        .selectionDisabled()
    }

    /// « Voir dans le dossier parent » : défile jusqu’à l’élément et le surligne un instant.
    private func locate(_ proxy: ScrollViewProxy) {
        guard let highlight, !revealed, files.contains(where: { $0.id == highlight }) else { return }
        revealed = true
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000) // la liste doit d’abord s’afficher
            withAnimation {
                proxy.scrollTo(highlight, anchor: .center)
                flash = highlight
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withAnimation { flash = nil }
        }
    }

    private var list: some View {
        table
        .environment(\.editMode, .constant(selecting ? .active : .inactive))
        .navigationTitle(heading)
        .navigationBarBackButtonHidden(selecting)
        .background(TabBarVisibility(hidden: selecting))
        // Les dernières lignes restent au-dessus de la barre.
        .safeAreaInset(edge: .bottom) {
            if selecting { Color.clear.frame(height: 56) }
        }
        .overlay { selectionOverlay }
        .searchable(text: $search, prompt: deepSearch ? "Rechercher avec les sous-dossiers" : "Rechercher dans ce dossier")
        .refreshable { await load(); rescan() }
        .task { await load() }
        .toolbar {
            if selecting {
                selectionToolbar
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if (busy || actions.busy) && !files.isEmpty { ProgressView() }
                                Menu {
                        Button { setSelecting(true) } label: { Label("Sélectionner", systemImage: "checkmark.circle") }
                            .disabled(files.isEmpty)
                        Button { actions.newName = ""; creating = true } label: { Label("Nouveau dossier", systemImage: "folder.badge.plus") }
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

    private var searched: some View {
        list
        .task(id: searchKey) { await searchAfterTyping() }
        .onChange(of: searchingDeep) { searchModeChanged() }
    }

    private func searchAfterTyping() async {
        guard searchingDeep else { return }
        try? await Task.sleep(nanoseconds: 300_000_000) // laisse finir la frappe
        if !Task.isCancelled { runSearch() }
    }

    private func searchModeChanged() {
        selection = []
        if !searchingDeep && crawler.scanning { crawler.reset() }
    }

    private var batchActions: some View {
        searched
        .sheet(isPresented: $movingMany) {
            NavigationStack {
                FolderPicker(server: server, path: "", title: "Déplacer vers", cancel: { movingMany = false }) { destination in
                    movingMany = false
                    actions.move(chosen, into: destination, favorites: favorites)
                    endSelection()
                }
            }
        }
        .alert("Supprimer la sélection ?", isPresented: $deletingMany) {
            Button("Supprimer", role: .destructive) {
                let items = chosen
                endSelection()
                actions.delete(items, favorites: favorites)
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("\(selection.count) élément(s) seront effacés de la seedbox, avec le contenu des dossiers.")
        }
    }

    var body: some View {
        batchActions
        .alert("Nouveau dossier", isPresented: $creating) {
            TextField("Nom", text: $actions.newName)
            Button("Créer") {
                let name = actions.newName
                let target = joinPath(folder, name)
                if !name.isEmpty { actions.run(on: server.id) { try await $0.makeDirectory(target) } }
            }
            Button("Annuler", role: .cancel) {}
        }
        // Renommer, déplacer, supprimer et erreurs : communs avec les favoris.
        .fileDialogs(actions, favorites: favorites)
        .onChange(of: actions.revision) { Task { await load(); rescan() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            let target = joinPath(folder, url.lastPathComponent)
            if files.contains(where: { $0.path == target }) {
                actions.error = "Un fichier porte déjà ce nom ici."
                return
            }
            actions.run(on: server.id) { session in
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try await session.upload(url, to: target)
            }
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
            if !Task.isCancelled && !offline { actions.error = error.localizedDescription }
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
    @AppStorage("tagColors") private var tagColors = true
    @AppStorage("deepSearch") private var deepSearch = false
    @State private var typing = false
    @State private var typed = ""

    private static let durations = [0, 1, 2, 3, 5, 10, 15, 20, 30]

    private func duration(_ minutes: Int) -> String { minutes == 0 ? "Sans limite" : "\(minutes) min" }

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
                Picker("Rechercher", selection: $deepSearch) {
                    Text("Dans le dossier seulement").tag(false)
                    Text("Dossier et sous-dossiers").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: { Text("Recherche") } footer: {
                Text("Avec les sous-dossiers, la première recherche parcourt le serveur et peut prendre un moment.")
            }
            Section {
                Toggle("Colorer selon le tag", isOn: $tagColors)
            } header: { Text("Tags") } footer: {
                Text("Les dossiers et fichiers tagués prennent la couleur de leur tag.")
            }
            Section {
                LabeledContent("Prétélécharger à l’avance") {
                    Menu {
                        Picker("Durée", selection: $window) {
                            ForEach(Self.durations, id: \.self) { Text(duration($0)).tag($0) }
                        }
                        Button { typed = ""; typing = true } label: {
                            Label(Self.durations.contains(window) ? "Manuel…" : "Manuel (\(window) min)…",
                                  systemImage: Self.durations.contains(window) ? "pencil" : "checkmark")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(duration(window))
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .menuOrder(.fixed)
                }
                Toggle("Afficher le prétéléchargement", isOn: $showBuffer)
            } header: { Text("Lecture") } footer: {
                Text("Limite ce qui est téléchargé devant la position de lecture.")
            }
        }
        .navigationTitle("Réglages")
        .alert("Durée en minutes", isPresented: $typing) {
            TextField("Minutes", text: $typed).keyboardType(.numberPad)
            Button("OK") { if let minutes = Int(typed), minutes > 0 { window = min(minutes, 600) } }
            Button("Annuler", role: .cancel) {}
        }
    }
}

/// Masque la barre d’onglets directement avec UIKit : le réglage SwiftUI restait sans effet
/// dans les sous-dossiers, et les boutons de sélection passaient dessous.
struct TabBarVisibility: UIViewControllerRepresentable {
    let hidden: Bool

    final class Controller: UIViewController {
        private var hidden = false

        func update(_ value: Bool) {
            guard value != hidden else { return }
            hidden = value
            apply(value)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if hidden { apply(true) }
        }

        // La barre revient toujours quand on quitte l’écran.
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if hidden { apply(false) }
        }

        private func apply(_ value: Bool) {
            guard let tabs = tabBarController else { return }
            // Après la mise à jour SwiftUI, sinon l’animation est avalée.
            DispatchQueue.main.async {
                if #available(iOS 18.0, *) {
                    tabs.setTabBarHidden(value, animated: true)
                } else {
                    UIView.transition(with: tabs.view, duration: 0.3, options: .transitionCrossDissolve,
                                      animations: { tabs.tabBar.isHidden = value }, completion: nil)
                }
            }
        }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.update(hidden) }
}
