import SwiftUI

/// Les huit couleurs de tag, indépendantes de la couleur de l’app.
enum FileTag: String, Codable, CaseIterable, Identifiable {
    case red, orange, yellow, green, blue, purple, pink, gray

    var id: String { rawValue }

    var name: String {
        switch self {
        case .red: return "Rouge"
        case .orange: return "Orange"
        case .yellow: return "Jaune"
        case .green: return "Vert"
        case .blue: return "Bleu"
        case .purple: return "Violet"
        case .pink: return "Rose"
        case .gray: return "Gris"
        }
    }

    var color: Color {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return Color(red: 0.55, green: 0.18, blue: 0.96)
        case .pink: return Color(red: 1.0, green: 0.41, blue: 0.71)
        case .gray: return .gray
        }
    }

    /// Pastille en couleur : dans un menu, un symbole ordinaire resterait d’une seule teinte.
    var dot: UIImage {
        UIImage(systemName: "circle.fill")!.withTintColor(UIColor(color), renderingMode: .alwaysOriginal)
    }
}

/// Éléments marqués d’une couleur. La fiche du fichier est gardée pour le lister dans Accueil.
@MainActor
final class TagStore: ObservableObject {
    static let shared = TagStore()

    struct Item: Codable {
        var file: RemoteFile
        var tag: FileTag
    }

    @Published private(set) var items: [String: Item] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "tags") }
    }
    @Published private(set) var names: [String: String] {
        didSet { UserDefaults.standard.set(names, forKey: "tagNames") }
    }
    @Published private(set) var order: [FileTag] {
        didSet { UserDefaults.standard.set(order.map(\.rawValue), forKey: "tagOrder") }
    }

    private init() {
        let data = UserDefaults.standard.data(forKey: "tags") ?? Data()
        items = (try? JSONDecoder().decode([String: Item].self, from: data)) ?? [:]
        names = UserDefaults.standard.dictionary(forKey: "tagNames") as? [String: String] ?? [:]
        let saved = (UserDefaults.standard.stringArray(forKey: "tagOrder") ?? []).compactMap { FileTag(rawValue: $0) }
        order = saved + FileTag.allCases.filter { !saved.contains($0) }
    }

    func title(_ tag: FileTag) -> String { names[tag.rawValue] ?? tag.name }

    /// Un nom vide remet le nom d’origine.
    func rename(_ tag: FileTag, to new: String) {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        names[tag.rawValue] = new.isEmpty || new == tag.name ? nil : new
    }

    func moveTags(fromOffsets source: IndexSet, toOffset destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
    }

    func tag(of file: RemoteFile) -> FileTag? { items[file.id]?.tag }

    func set(_ tag: FileTag?, on file: RemoteFile) {
        items[file.id] = tag.map { Item(file: file, tag: $0) }
    }

    func files(_ tag: FileTag) -> [RemoteFile] {
        items.values.filter { $0.tag == tag }.map(\.file)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func isInside(_ item: RemoteFile, _ file: RemoteFile) -> Bool {
        item.server == file.server && (item.path == file.path || item.path.hasPrefix(file.path + "/"))
    }

    /// Les tags suivent un renommage ou un déplacement, contenu des dossiers compris.
    func move(_ file: RemoteFile, to new: String) {
        var result: [String: Item] = [:]
        for var item in items.values {
            if isInside(item.file, file) {
                item.file.path = new + item.file.path.dropFirst(file.path.count)
                item.file.name = (item.file.path as NSString).lastPathComponent
            }
            result[item.file.id] = item
        }
        items = result
    }

    func remove(_ file: RemoteFile) { items = items.filter { !isInside($0.value.file, file) } }
    func removeAll(of server: UUID) { items = items.filter { $0.value.file.server != server } }
}

/// Sous-menu de choix du tag.
struct TagMenu: View {
    let file: RemoteFile
    @ObservedObject var store = TagStore.shared

    var body: some View {
        Picker(selection: Binding(get: { store.tag(of: file) }, set: { store.set($0, on: file) })) {
            Text("Aucun").tag(FileTag?.none)
            ForEach(store.order) { tag in
                Label { Text(store.title(tag)) } icon: { Image(uiImage: tag.dot) }.tag(FileTag?.some(tag))
            }
        } label: { Label("Tag", systemImage: "tag") }
        .pickerStyle(.menu)
    }
}
