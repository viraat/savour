import CoreData
import Foundation

struct FoodLogCSVImportRow: Identifiable, Sendable {
    let rowNumber: Int
    let fields: [String]
    let date: Date
    let companionNames: [String]
    let entryID: UUID?
    let isDuplicate: Bool

    var id: Int { rowNumber }
    var food: String { fields[0] }
    var dateText: String {
        DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
    }
    var meal: String { fields[3] }
    var place: String { fields[4] }
    var people: String { fields[8] }
    var note: String { fields[9] }
}

struct FoodLogCSVImportIssue: Identifiable, Sendable {
    let rowNumber: Int
    let message: String

    var id: Int { rowNumber }
}

struct FoodLogCSVImportPreview: Identifiable, Sendable {
    let id = UUID()
    let fileName: String
    let rows: [FoodLogCSVImportRow]
    let issues: [FoodLogCSVImportIssue]
    let isLegacyFormat: Bool

    var importableCount: Int { rows.filter { !$0.isDuplicate }.count }
    var duplicateCount: Int { rows.count - importableCount }
}

enum FoodLogCSVImporter {
    static func existingEntriesRequest() -> NSFetchRequest<FoodEntry> {
        let request = FoodEntry.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \FoodEntry.date, ascending: false)]
        request.relationshipKeyPathsForPrefetching = ["companions"]
        return request
    }

    /// The UI preview path fetches on the caller's context queue with companions
    /// prefetched. Managed objects never cross queues; the array overload remains
    /// available for callers that already have a suitable snapshot.
    static func preview(_ text: String, fileName: String,
                        in context: NSManagedObjectContext) throws -> FoodLogCSVImportPreview {
        try preview(text, fileName: fileName, existingEntries: context.fetch(existingEntriesRequest()))
    }

    /// Reads and validates a CSV file off the main actor using a private background context.
    static func preview(url: URL,
                        coordinator: NSPersistentStoreCoordinator) async throws -> FoodLogCSVImportPreview {
        try Task.checkCancellation()
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
        return try await context.perform {
            defer { context.reset() }
            try Task.checkCancellation()
            let csv = try String(contentsOf: url, encoding: .utf8)
            try Task.checkCancellation()
            return try preview(csv, fileName: url.lastPathComponent, in: context)
        }
    }

    /// Previews CSV text off the main actor using a private background context.
    static func preview(_ text: String, fileName: String,
                        coordinator: NSPersistentStoreCoordinator) async throws -> FoodLogCSVImportPreview {
        try Task.checkCancellation()
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
        return try await context.perform {
            defer { context.reset() }
            try Task.checkCancellation()
            return try preview(text, fileName: fileName, in: context)
        }
    }

    static func preview(
        _ text: String,
        fileName: String,
        existingEntries: [FoodEntry]
    ) throws -> FoodLogCSVImportPreview {
        let rawRows = try CSVCodec.decode(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text)
        guard let columns = rawRows.first else { throw CSVCodecError.missingHeader }
        guard columns == FoodLogCSVDocument.header || columns == FoodLogCSVDocument.extendedHeader else {
            throw CSVCodecError.invalidHeader
        }

        let isLegacyFormat = columns == FoodLogCSVDocument.header
        let formatters = FoodLogCSVDateFormatters()
        let encoder = JSONEncoder()
        var identities = FoodLogCSVIdentities(existingRows: existingEntries.lazy.map {
            CSVExporter.row(for: $0, formatters: formatters, encoder: encoder)
        })
        var rows: [FoodLogCSVImportRow] = []
        var issues: [FoodLogCSVImportIssue] = []

        for (index, fields) in rawRows.dropFirst().enumerated() {
            try Task.checkCancellation()
            let rowNumber = index + 2
            do {
                try FoodLogCSVDocument.validate(fields, rowNumber: rowNumber, columnCount: columns.count,
                                                formatters: formatters)
                let date: Date
                if isLegacyFormat {
                    let dateText = "\(fields[1]) \(fields[2])"
                    guard let parsed = formatters.legacyDate(dateText) else {
                        throw CSVCodecError.invalidDate(row: rowNumber)
                    }
                    date = parsed
                } else {
                    guard let timestamp = Double(fields[12]) else {
                        throw CSVCodecError.invalidTimestamp(row: rowNumber)
                    }
                    date = Date(timeIntervalSince1970: timestamp)
                }

                let entryID = isLegacyFormat ? nil : UUID(uuidString: fields[10])
                let companionNames: [String]
                if isLegacyFormat {
                    companionNames = CompanionNames.parse(fields[8])
                } else {
                    companionNames = try JSONDecoder().decode([String].self, from: Data(fields[11].utf8))
                }

                let duplicate = identities.contains(fields, entryID: entryID, isLegacyFormat: isLegacyFormat)
                rows.append(FoodLogCSVImportRow(
                    rowNumber: rowNumber,
                    fields: fields,
                    date: date,
                    companionNames: companionNames,
                    entryID: entryID,
                    isDuplicate: duplicate
                ))
                if !duplicate {
                    identities.insert(fields, entryID: entryID, isLegacyFormat: isLegacyFormat)
                }
            } catch {
                issues.append(FoodLogCSVImportIssue(rowNumber: rowNumber, message: error.localizedDescription))
            }
        }

        return FoodLogCSVImportPreview(
            fileName: fileName,
            rows: rows,
            issues: issues,
            isLegacyFormat: isLegacyFormat
        )
    }

    /// Commits a CSV preview off the main actor using a private background context.
    @discardableResult
    static func commit(_ preview: FoodLogCSVImportPreview,
                       coordinator: NSPersistentStoreCoordinator) async throws -> Int {
        try Task.checkCancellation()
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.undoManager = nil
        return try await context.perform {
            defer { context.reset() }
            try Task.checkCancellation()
            return try commit(preview, to: context)
        }
    }

    @discardableResult
    static func commit(_ preview: FoodLogCSVImportPreview, to context: NSManagedObjectContext) throws -> Int {
        let existingEntries = try context.fetch(existingEntriesRequest())
        let formatters = FoodLogCSVDateFormatters()
        let encoder = JSONEncoder()
        var identities = FoodLogCSVIdentities(existingRows: existingEntries.lazy.map {
            CSVExporter.row(for: $0, formatters: formatters, encoder: encoder)
        })
        var count = 0

        for row in preview.rows where !row.isDuplicate {
            do {
                try Task.checkCancellation()
            } catch {
                context.rollback()
                throw error
            }
            let duplicate = identities.contains(row.fields, entryID: row.entryID,
                                                isLegacyFormat: preview.isLegacyFormat)
            guard !duplicate else { continue }

            let entryID = row.entryID ?? UUID()
            let entry = FoodEntry(context: context)
            entry.id = entryID
            entry.createdAt = Date()
            entry.food = row.food
            entry.date = row.date
            entry.mealType = row.meal
            entry.place = row.place
            entry.placeCity = row.fields[5]
            if let latitude = Double(row.fields[6]), let longitude = Double(row.fields[7]) {
                entry.hasPlaceCoordinates = true
                entry.placeLatitude = latitude
                entry.placeLongitude = longitude
            } else {
                entry.hasPlaceCoordinates = false
            }
            entry.replaceCompanions(with: row.companionNames, in: context)
            entry.note = row.note

            identities.insert(row.fields, entryID: entryID, isLegacyFormat: preview.isLegacyFormat)
            count += 1
        }

        if count > 0 {
            do {
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        }
        return count
    }
}
