import Foundation
import Network

/// Télécharge un fichier par blocs, au fil de la lecture.
actor StreamCache {
    private let server: Server
    private let path: String
    let size: Int64
    private let chunk: Int64 = 512 * 1024
    private let url: URL
    private let handle: FileHandle
    private var have = IndexSet()
    private var demand: Int?
    private var playByte: Int64 = 0
    private var duration: Double = 0
    private var minutes = 5
    private var errors = 0
    private var failure: Error?
    private var task: Task<Void, Never>?
    private var stopped = false
    private var tailTask: Task<Void, Never>?
    /// Premier bloc de la fin du fichier, tant qu’il se charge à part.
    private var tailStart: Int?
    private var last: Int { Int((size - 1) / chunk) }

    static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("stream") }

    init(server: Server, path: String, size: Int64) throws {
        self.server = server
        self.path = path
        self.size = size
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        url = Self.folder.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forUpdating: url)
    }

    func start(minutes: Int) {
        self.minutes = minutes
        // Les lecteurs lisent souvent l’index en fin de fichier : on le charge en parallèle.
        if last > 8 {
            tailStart = last - 3
            tailTask = Task { await loadTail(from: last - 3) }
        }
        task = Task { await loop() }
    }

    func stop() {
        stopped = true
        task?.cancel()
        tailTask?.cancel()
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    /// Met à jour la position et renvoie les secondes disponibles d'avance.
    func update(position: Double, duration: Double, minutes: Int) throws -> Double {
        if let failure { throw failure }
        self.duration = duration
        self.minutes = minutes
        playByte = min(size - 1, max(0, Int64(position * Double(size))))
        let i = firstMissing(from: Int(playByte / chunk))
        let ahead = max(0, min(size, Int64(i) * chunk) - playByte)
        return duration > 0 ? Double(ahead) / Double(size) * duration : 0
    }

    func read(at offset: Int64, through end: Int64) async throws -> Data {
        let i = Int(offset / chunk)
        if !have.contains(i) { demand = i; errors = 0; failure = nil }
        while !have.contains(i) {
            if stopped { throw CancellationError() }
            if let failure { throw failure }
            if demand == nil { demand = i }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        if stopped { throw CancellationError() }
        try handle.seek(toOffset: UInt64(offset))
        let count = min(end - offset + 1, Int64(i + 1) * chunk - offset)
        return try handle.read(upToCount: Int(count)) ?? Data()
    }

    /// Dernier bloc qu'on a le droit de précharger.
    private var limit: Int {
        if minutes == 0 { return last }
        let from = Int(playByte / chunk)
        if duration <= 0 { return min(last, from + 32) }
        let window = Double(minutes) * 60 * Double(size) / duration
        let end = min(Double(size - 1), Double(playByte) + window)
        return Int(Int64(end) / chunk)
    }

    /// Premier bloc non téléchargé à partir de i, sans parcourir bloc par bloc.
    private func firstMissing(from i: Int) -> Int {
        have.rangeView.first { $0.contains(i) }?.upperBound ?? i
    }

    /// Bloc attendu que la boucle principale doit aller chercher.
    private var wanted: Int? {
        if let d = demand, have.contains(d) { demand = nil }
        if let d = demand, let t = tailStart, d >= t { return nil }
        return demand
    }

    private func next() -> Int? {
        if let d = wanted { return d }
        let from = Int(playByte / chunk), to = limit
        let i = firstMissing(from: from)
        guard from <= to, i <= to else { return nil }
        // Petite marge pour ne pas se reconnecter à chaque bloc.
        let margin = to == last ? 0 : min(16, (to - from) / 4)
        return i <= to - margin ? i : nil
    }

    private func loadTail(from start: Int) async {
        try? await fetch(from: start, isTail: true)
        tailStart = nil
    }

    private func loop() async {
        while !Task.isCancelled && !stopped {
            guard let start = next() else {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            do {
                try await fetch(from: start)
            } catch {
                if Task.isCancelled { return }
                errors += 1
                if errors >= 5 { failure = error }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func fetch(from start: Int, isTail: Bool = false) async throws {
        // Connexion déjà authentifiée, puis une autre préparée pour le prochain saut.
        let session = try await FTPPool.shared.borrow(server, .background)
        let spare = server
        Task { await FTPPool.shared.warm(spare, .background) }
        defer { session.close() }
        let data = try await session.openTransfer("RETR \(path)", offset: Int64(start) * chunk)
        defer { data.close() }
        var i = start
        var pending = Data()
        while !stopped {
            guard let part = try await data.receive() else { throw FTPError("Transfert interrompu.") }
            pending.append(part)
            while true {
                let length = Int(min(chunk, size - Int64(i) * chunk))
                if pending.count < length || stopped { break }
                try handle.seek(toOffset: UInt64(Int64(i) * chunk))
                try handle.write(contentsOf: pending.prefix(length))
                pending = Data(pending.dropFirst(length))
                have.insert(i)
                errors = 0
                if let d = demand, have.contains(d) { demand = nil }
                i += 1
                if i > last || have.contains(i) { return }
                if isTail { continue }
                if let d = wanted {
                    if d < i || d > i + 4 { return }
                } else if i > limit {
                    return
                }
            }
        }
    }
}

/// Petit serveur HTTP local : VLC lit le cache comme une vidéo en ligne.
final class StreamServer {
    private let listener: NWListener
    private let cache: StreamCache
    private let token = UUID().uuidString
    private let queue = DispatchQueue(label: "http")

    init(cache: StreamCache) throws {
        self.cache = cache
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.serve(Socket(connection)) }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready: once.done = true; c.resume()
                case .failed(let e): once.done = true; c.resume(throwing: e)
                case .cancelled: once.done = true; c.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: self.queue)
        }
        return URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/\(token)")!
    }

    func stop() { listener.cancel() }

    private func serve(_ socket: Socket) async {
        defer { socket.close() }
        do {
            try await socket.connect()
            var request = Data()
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard let part = try await socket.receive(), request.count < 16384 else { return }
                request.append(part)
            }
            let lines = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
            guard lines[0].contains(token) else { return }
            let size = cache.size
            var start: Int64 = 0, end = size - 1, partial = false
            if let range = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
               let spec = range.components(separatedBy: "=").last {
                let bounds = spec.components(separatedBy: "-")
                if let a = Int64(bounds[0]) {
                    start = a
                    if bounds.count > 1, let b = Int64(bounds[1]) { end = min(b, end) }
                    partial = true
                }
            }
            guard start <= end else {
                try await socket.send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\n\r\n".utf8), last: true)
                return
            }
            var head = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
            head += "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
            head += "Content-Length: \(end - start + 1)\r\n"
            if partial { head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
            try await socket.send(Data((head + "\r\n").utf8))
            if lines[0].hasPrefix("HEAD") { return }
            var offset = start
            while offset <= end {
                let data = try await cache.read(at: offset, through: end)
                if data.isEmpty { return }
                try await socket.send(data)
                offset += Int64(data.count)
            }
        } catch {
            // VLC ferme la connexion à chaque saut : rien à faire.
        }
    }
}
