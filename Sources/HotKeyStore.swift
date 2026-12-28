import Foundation

protocol HotKeyStore {
    func loadMainHotKey() throws -> HotKeyConfig?
    @discardableResult
    func saveMainHotKey(_ config: HotKeyConfig) throws -> Bool
    func loadQuickPasteHotKey() throws -> HotKeyConfig?
    @discardableResult
    func saveQuickPasteHotKey(_ config: HotKeyConfig) throws -> Bool
}

final class JSONHotKeyStore: HotKeyStore {
    private struct HotKeyPayload: Codable {
        var main: HotKeyConfig
        var quickPaste: HotKeyConfig?
    }
    
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var lastConfig: HotKeyConfig?
    private var lastQuickPasteConfig: HotKeyConfig?
    
    init(storageDirectory: URL) {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        fileURL = storageDirectory.appendingPathComponent("hotkeys.json")
    }
    
    func loadMainHotKey() throws -> HotKeyConfig? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        if let payload = try? decoder.decode(HotKeyPayload.self, from: data) {
            lastConfig = payload.main
            lastQuickPasteConfig = payload.quickPaste
            return payload.main
        }
        let config = try decoder.decode(HotKeyConfig.self, from: data)
        lastConfig = config
        return config
    }
    
    @discardableResult
    func saveMainHotKey(_ config: HotKeyConfig) throws -> Bool {
        lastConfig = config
        return try savePayload()
    }
    
    func loadQuickPasteHotKey() throws -> HotKeyConfig? {
        return lastQuickPasteConfig
    }
    
    @discardableResult
    func saveQuickPasteHotKey(_ config: HotKeyConfig) throws -> Bool {
        lastQuickPasteConfig = config
        return try savePayload()
    }
    
    private func savePayload() throws -> Bool {
        let payload = HotKeyPayload(
            main: lastConfig ?? .defaultMain,
            quickPaste: lastQuickPasteConfig
        )
        let encoded = try encoder.encode(payload)
        try encoded.write(to: fileURL, options: .atomic)
        return true
    }
}
