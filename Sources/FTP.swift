import Foundation
import Network

struct FTPError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RemoteFile: Identifiable, Codable, Hashable {
    var path: String
    var name: String
    var isDirectory: Bool
    var size: Int64
    var date: Date?
    var isLink = false
    var server: UUID?
    var id: String { (server?.uuidString ?? "") + path }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var parent: String { (path as NSString).deletingLastPathComponent }
}

func joinPath(_ directory: String, _ name: String) -> String {
    directory.hasSuffix("/") ? directory + name : directory + "/" + name
}

/// Drapeau partagé entre les rappels d’une connexion.
final class Once: @unchecked Sendable { var done = false }

/// Connexion TCP utilisable avec async/await.
final class Socket {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "socket")
    private var finished = false
    var timeout: Double = 30

    init(_ connection: NWConnection) { self.connection = connection }
    convenience init(host: NWEndpoint.Host, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // les commandes FTP sont courtes : on les envoie sans attendre
        self.init(NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp)))
    }

    /// Adresse IP réellement jointe.
    var remoteHost: NWEndpoint.Host? {
        if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint { return host }
        return nil
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = Once()
            connection.stateUpdateHandler = { [connection] state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; c.resume()
                case .failed(let e), .waiting(let e): once.done = true; connection.cancel(); c.resume(throwing: e)
                case .cancelled: once.done = true; c.resume(throwing: FTPError("Le serveur ne répond pas."))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 15) { [connection] in if !once.done { connection.cancel() } }
        }
    }

    /// Renvoie nil à la fin du flux.
    func receive() async throws -> Data? {
        if finished { return nil }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
                let watchdog = DispatchWorkItem { [connection] in connection.cancel() }
                queue.asyncAfter(deadline: .now() + timeout, execute: watchdog)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    watchdog.cancel()
                    if complete { self.finished = true }
                    if let data, !data.isEmpty { c.resume(returning: data) }
                    else if let error { c.resume(throwing: error) }
                    else if complete { c.resume(returning: nil) }
                    else { c.resume(returning: Data()) }
                }
            }
        } onCancel: { [connection] in connection.cancel() }
    }

    func send(_ data: Data?, last: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: last ? .finalMessage : .defaultMessage,
                            isComplete: last, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }

    func close() { connection.cancel() }
}

final class FTPSession {
    private let control: Socket
    private let server: Server
    private var buffer = Data()
    private var home = "/"
    private var usesEPSV = true
    private var clockOffset: TimeInterval?
    /// Vrai si la session ne doit plus être réutilisée.
    var broken = false

    private init(_ server: Server) {
        self.server = server
        control = Socket(host: NWEndpoint.Host(server.host), port: server.port)
    }

    static func open(_ server: Server, password: String? = nil) async throws -> FTPSession {
        guard !server.host.isEmpty, server.port > 0 else { throw FTPError("Adresse du serveur manquante.") }
        let s = FTPSession(server)
        do {
            try await s.control.connect()
            try await s.expect([2])
            let user = server.user.isEmpty ? "anonymous" : server.user
            let answer = try await s.run("USER \(user)", [230, 331])
            if answer.hasPrefix("331") { try await s.run("PASS \(password ?? server.password)", [2]) }
            _ = try? await s.run("OPTS UTF8 ON", [2])
            try await s.run("TYPE I", [2])
            let parts = try await s.run("PWD", [257]).components(separatedBy: "\"")
            s.home = parts.count > 1 ? parts[1] : "/"
            return s
        } catch {
            s.close()
            throw error
        }
    }

    /// Emprunte une connexion déjà ouverte : pas de nouvelle authentification.
    static func use<T>(_ server: Server, lane: FTPPool.Lane = .background,
                       _ body: (FTPSession) async throws -> T) async throws -> T {
        let s = try await FTPPool.shared.borrow(server, lane)
        do {
            let value = try await body(s)
            await FTPPool.shared.give(s, server.id, lane)
            return value
        } catch {
            s.close()
            throw error
        }
    }

    /// Vérifie vite qu’une connexion en attente répond encore.
    func ping() async -> Bool {
        control.timeout = 4
        defer { control.timeout = 30 }
        return (try? await run("NOOP", [2])) != nil
    }

    func close() { control.close() }

    private func readLine() async throws -> String {
        while true {
            if let i = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<i])
                buffer = Data(buffer[(i + 1)...])
                let text = String(data: line, encoding: .utf8) ?? String(data: line, encoding: .isoLatin1) ?? ""
                return text.trimmingCharacters(in: .newlines)
            }
            guard let data = try await control.receive() else { throw FTPError("Le serveur a fermé la connexion.") }
            buffer.append(data)
        }
    }

    /// Lit une réponse et vérifie son code (2 = toute réponse 2xx).
    @discardableResult
    func expect(_ accepted: [Int]) async throws -> String {
        var line = try await readLine()
        let code = String(line.prefix(3))
        while !(line.hasPrefix(code + " ") || line == code) { line = try await readLine() }
        guard let n = Int(code), accepted.contains(n) || accepted.contains(n / 100) else {
            throw FTPError("Réponse du serveur : \(line)")
        }
        return line
    }

    private func write(_ command: String) async throws {
        guard !command.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else { throw FTPError("Nom non valide.") }
        try await control.send(Data((command + "\r\n").utf8))
    }

    @discardableResult
    func run(_ command: String, _ accepted: [Int]) async throws -> String {
        try await write(command)
        return try await expect(accepted)
    }

    func openTransfer(_ command: String, offset: Int64 = 0) async throws -> Socket {
        var found: UInt16?
        if usesEPSV {
            if let reply = try? await run("EPSV", [229]) {
                found = reply.components(separatedBy: "|").dropFirst(3).first.flatMap { UInt16($0) }
            }
            usesEPSV = found != nil
        }
        let port: UInt16
        if let found {
            port = found
        } else {
            let reply = try await run("PASV", [227])
            let numbers = reply.dropFirst(4).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard numbers.count >= 6, let p = UInt16(exactly: numbers[4] * 256 + numbers[5]), p > 0 else {
                throw FTPError("Mode passif refusé.")
            }
            port = p
        }
        // Même adresse IP que la connexion principale : pas de nouvelle résolution de nom,
        // et on ignore l’IP (souvent interne) renvoyée par PASV.
        let data = Socket(host: control.remoteHost ?? NWEndpoint.Host(server.host), port: port)
        do {
            try await data.connect()
            if offset > 0 { try await run("REST \(offset)", [350]) }
            try await run(command, [1])
            return data
        } catch {
            data.close()
            throw error
        }
    }

    /// Vide : dossier de connexion. Un chemin relatif part de ce dossier.
    func directory(_ requested: String) async throws -> String {
        if requested.isEmpty { return home }
        return requested.hasPrefix("/") ? requested : joinPath(home, requested)
    }

    func list(_ requested: String) async throws -> [RemoteFile] {
        let path = try await directory(requested)
        try await run("CWD \(path)", [2])
        // -a : inclut les éléments cachés (.config, etc.).
        let raw = try await lines("LIST -a")
        var files = raw.compactMap { Self.parseLIST($0, in: path) }
        // Format inconnu : on essaie la commande normalisée.
        if !raw.contains(where: { line in line.first.map { "d-l".contains($0) } ?? false }) {
            files = ((try? await lines("MLSD")) ?? []).compactMap { Self.parseMLSD($0, in: path) }
        }
        // LIST donne l’heure du serveur, MDTM l’heure universelle : on mesure l’écart une fois.
        let timed = { (date: Date) -> Bool in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            return parts.hour != 0 || parts.minute != 0
        }
        if clockOffset == nil,
           let sample = files.first(where: { !$0.isDirectory && !$0.isLink && $0.date.map(timed) == true }),
           let listed = sample.date {
            var offset: TimeInterval = 0
            if let reply = try? await run("MDTM \(sample.path)", [213]),
               let exact = Self.mlsdDate.date(from: String(reply.dropFirst(4).prefix(14))) {
                let difference = (exact.timeIntervalSince(listed) / 900).rounded() * 900
                if abs(difference) <= 50_400 { offset = difference }
            }
            clockOffset = offset
        }
        let offset = clockOffset ?? 0
        return files.map { file in
            var f = file
            f.server = server.id
            if let date = f.date, timed(date) { f.date = date.addingTimeInterval(offset) }
            return f
        }
    }

    private func lines(_ command: String) async throws -> [String] {
        let data = try await openTransfer(command)
        defer { data.close() }
        var raw = Data()
        while let part = try await data.receive() { raw.append(part) }
        // À fermer tout de suite : certains serveurs attendent cela avant de répondre.
        data.close()
        try await expect([2])
        let text = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1) ?? ""
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    // Créer un DateFormatter par ligne ralentit beaucoup les gros dossiers.
    private static func formatter(_ format: String, utc: Bool = false) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if utc { f.timeZone = TimeZone(identifier: "UTC") }
        f.dateFormat = format
        return f
    }
    private static let mlsdDate = formatter("yyyyMMddHHmmss", utc: true)
    private static let recentDate = formatter("MMM d HH:mm yyyy")
    private static let oldDate = formatter("MMM d yyyy")

    private static func parseMLSD(_ line: String, in directory: String) -> RemoteFile? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        let name = String(line[line.index(after: space)...])
        var facts: [String: String] = [:]
        for fact in line[..<space].split(separator: ";") {
            let pair = fact.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { facts[pair[0].lowercased()] = String(pair[1]) }
        }
        let type = (facts["type"] ?? "file").lowercased()
        if type == "cdir" || type == "pdir" || name == "." || name == ".." { return nil }
        let link = type.contains("link")
        return RemoteFile(path: joinPath(directory, name), name: name,
                          isDirectory: type == "dir" || (link && (name as NSString).pathExtension.isEmpty),
                          size: Int64(facts["size"] ?? "") ?? 0,
                          date: mlsdDate.date(from: String((facts["modify"] ?? "").prefix(14))), isLink: link)
    }

    private static func parseLIST(_ line: String, in directory: String) -> RemoteFile? {
        let p = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true).map(String.init)
        guard p.count == 9, let type = p[0].first, "d-l".contains(type) else { return nil }
        var name = p[8]
        if type == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
        if name == "." || name == ".." { return nil }
        let recent = p[7].contains(":")
        let year = Calendar.current.component(.year, from: Date())
        let f = recent ? recentDate : oldDate
        var date = f.date(from: "\(p[5]) \(p[6]) \(p[7])" + (recent ? " \(year)" : ""))
        if recent, let d = date, d > Date().addingTimeInterval(86400) {
            date = Calendar.current.date(byAdding: .year, value: -1, to: d)
        }
        return RemoteFile(path: joinPath(directory, name), name: name,
                          isDirectory: type == "d" || (type == "l" && (name as NSString).pathExtension.isEmpty),
                          size: Int64(p[4]) ?? 0, date: date, isLink: type == "l")
    }

    func download(_ file: RemoteFile, to url: URL, resume: Bool = false,
                  progress: (Int64) -> Void) async throws {
        let present = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let start = resume && present > 0 && present < file.size ? present : 0
        if start == 0 { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        let data = try await openTransfer("RETR \(file.path)", offset: start)
        defer { data.close() }
        var received = start
        while let part = try await data.receive() {
            try handle.write(contentsOf: part)
            received += Int64(part.count)
            progress(received)
        }
        data.close()
        if file.size > 0 && received < file.size { throw FTPError("Téléchargement incomplet.") }
        if (try? await expect([2])) == nil { broken = true }
    }

    func upload(_ url: URL, to path: String) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try await openTransfer("STOR \(path)")
        defer { data.close() }
        while let part = try handle.read(upToCount: 65536), !part.isEmpty {
            try Task.checkCancellation()
            try await data.send(part)
        }
        try await data.send(nil, last: true)
        try await expect([2])
    }

    func rename(_ from: String, to: String) async throws {
        try await run("RNFR \(from)", [350])
        try await run("RNTO \(to)", [2])
    }

    func makeDirectory(_ path: String) async throws { try await run("MKD \(path)", [2]) }

    func delete(_ file: RemoteFile) async throws {
        // Un lien est supprimé sans toucher à sa cible.
        if file.isDirectory && !file.isLink {
            for child in try await list(file.path) { try await delete(child) }
            try await run("CWD /", [2])
            try await run("RMD \(file.path)", [2])
        } else {
            try await run("DELE \(file.path)", [2])
        }
    }
}
