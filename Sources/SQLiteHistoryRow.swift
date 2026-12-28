import Foundation
import SQLite3

extension SQLiteHistoryStore {
    func readRow(_ stmt: OpaquePointer, knownID: UUID? = nil) -> ClipboardItem? {
        guard let id = knownID ?? columnText(stmt, 0).flatMap(UUID.init(uuidString:)),
              let typeStr = columnText(stmt, 3), let type = ClipboardItem.ItemType(rawValue: typeStr)
        else { return nil }

        var content = columnText(stmt, 1) ?? ""
        var rtfData: Data?
        if let blob = sqlite3_column_blob(stmt, 2) {
            let len = sqlite3_column_bytes(stmt, 2)
            rtfData = Data(bytes: blob, count: Int(len))
        }
        let isEnc = sqlite3_column_int(stmt, 16) != 0
        if isEnc {
            if sqlite3_column_type(stmt, 14) != SQLITE_NULL,
               let blob = sqlite3_column_blob(stmt, 14) {
                let len = sqlite3_column_bytes(stmt, 14)
                let encData = Data(bytes: blob, count: Int(len))
                if let dec = try? EncryptionService.shared.decrypt(encData),
                   let str = String(data: dec, encoding: .utf8) {
                    content = str
                }
            }
            if sqlite3_column_type(stmt, 15) != SQLITE_NULL,
               let blob = sqlite3_column_blob(stmt, 15) {
                let len = sqlite3_column_bytes(stmt, 15)
                let encData = Data(bytes: blob, count: Int(len))
                rtfData = try? EncryptionService.shared.decrypt(encData)
            }
        }
        let timestamp = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 4))
        let isPinned = sqlite3_column_int(stmt, 5) != 0
        let useCount = Int(sqlite3_column_int(stmt, 6))
        let imageHash = columnText(stmt, 7)
        let imageFileName = columnText(stmt, 8)
        let ocrText = columnText(stmt, 9)
        let sourceBundleID = columnText(stmt, 10)
        let sourceAppName = columnText(stmt, 11)
        let isSensitive = sqlite3_column_int(stmt, 12) != 0
        var expiresAt: Date?
        if sqlite3_column_type(stmt, 13) != SQLITE_NULL {
            expiresAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 13))
        }
        let isScreenshot = sqlite3_column_count(stmt) > 17 && sqlite3_column_int(stmt, 17) != 0

        return ClipboardItem(
            id: id, content: content, rtfData: rtfData, type: type,
            timestamp: timestamp, isPinned: isPinned, useCount: useCount,
            imageHash: imageHash, imageFileName: imageFileName, ocrText: ocrText,
            sourceBundleID: sourceBundleID, sourceAppName: sourceAppName,
            isSensitive: isSensitive, expiresAt: expiresAt,
            isScreenshot: isScreenshot, compactText: knownID == nil
        )
    }

    func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }
}
