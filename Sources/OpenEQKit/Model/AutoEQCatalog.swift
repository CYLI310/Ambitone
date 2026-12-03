import Foundation

/// Browses the AutoEQ project's database of headphone correction profiles
/// (https://github.com/jaakkopasanen/AutoEq — thousands of measured headphones and IEMs).
public struct AutoEQEntry: Identifiable, Hashable {
    public let name: String
    public let source: String
    public let rig: String?
    public let path: String       // e.g. "oratory1990/over-ear/Sennheiser%20HD%20600"
    public var id: String { path }
    public var detail: String { rig.map { "\(source) · \($0)" } ?? source }
}

public enum AutoEQCatalog {
    static let base = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"

    static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenEQ", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("autoeq-index.md")
    }

    public static func loadIndex(forceRefresh: Bool = false) async throws -> [AutoEQEntry] {
        let cache = cacheURL
        if !forceRefresh,
           let attrs = try? FileManager.default.attributesOfItem(atPath: cache.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 7 * 24 * 3600,
           let text = try? String(contentsOf: cache, encoding: .utf8) {
            let entries = parseIndex(text)
            if !entries.isEmpty { return entries }
        }
        let (data, response) = try await URLSession.shared.data(from: URL(string: base + "INDEX.md")!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) else {
            throw URLError(.badServerResponse)
        }
        try? data.write(to: cache)
        return parseIndex(text)
    }

    public static func parseIndex(_ text: String) -> [AutoEQEntry] {
        // - [Sennheiser HD 600](./oratory1990/over-ear/Sennheiser%20HD%20600) by oratory1990 on GRAS
        var out: [AutoEQEntry] = []
        out.reserveCapacity(9000)
        for line in text.split(separator: "\n") where line.hasPrefix("- [") {
            guard let nameEnd = line.range(of: "]("),
                  let pathEnd = line.range(of: ")", range: nameEnd.upperBound..<line.endIndex) else { continue }
            let name = String(line[line.index(line.startIndex, offsetBy: 3)..<nameEnd.lowerBound])
            var path = String(line[nameEnd.upperBound..<pathEnd.lowerBound])
            if path.hasPrefix("./") { path.removeFirst(2) }
            var rest = line[pathEnd.upperBound...].trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("by ") { rest.removeFirst(3) }
            var source = rest
            var rig: String?
            if let on = rest.range(of: " on ") {
                source = String(rest[..<on.lowerBound])
                rig = String(rest[on.upperBound...])
            }
            out.append(AutoEQEntry(name: name, source: source, rig: rig, path: path))
        }
        return out
    }

    public static func loadProfile(_ entry: AutoEQEntry) async throws -> EqualizerAPO.Document {
        let folder = entry.path.split(separator: "/").last.map(String.init) ?? ""
        guard let url = URL(string: base + entry.path + "/" + folder + "%20ParametricEQ.txt") else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) else {
            throw URLError(.fileDoesNotExist)
        }
        return try EqualizerAPO.parse(text)
    }
}
