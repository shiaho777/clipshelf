import Foundation

protocol HotKeyStore {
    func loadMainHotKey() throws -> HotKeyConfig?
    @discardableResult
    func saveMainHotKey(_ config: HotKeyConfig) throws -> Bool
}

final class JSONHotKeyStore: HotKeyStore {
    private struct HotKeyPayload: Codable {
        let main: HotKeyConfig
    }
    
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    
    init(storageDirectory: URL) {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        fileURL = storageDirectory.appendingPathComponent("hotkeys.json")
    }
    
    func loadMainHotKey() throws -> HotKeyConfig? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        if let payload = try? decoder.decode(HotKeyPayload.self, from: data) {
            return payload.main
        }
        return try decoder.decode(HotKeyConfig.self, from: data)
    }

    @discardableResult
    func saveMainHotKey(_ config: HotKeyConfig) throws -> Bool {
        let payload = HotKeyPayload(main: config)
        let encoded = try encoder.encode(payload)
        try encoded.write(to: fileURL, options: .atomic)
        return true
    }
}
