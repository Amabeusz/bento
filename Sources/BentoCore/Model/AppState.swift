import Foundation

public struct AppState: Codable, Equatable, Sendable {
    public var autoTiling = true
    public var keepAwake = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoTiling = try c.decodeIfPresent(Bool.self, forKey: .autoTiling) ?? true
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? false
    }

    public static func load(path: String) -> AppState {
        guard let data = FileManager.default.contents(atPath: path),
              let state = try? JSONDecoder().decode(AppState.self, from: data)
        else { return AppState() }
        return state
    }

    public func save(path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
