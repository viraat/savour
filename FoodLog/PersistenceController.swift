import Combine
import CoreData

final class PersistenceController: ObservableObject {
    static let shared = PersistenceController()

    let container: NSPersistentContainer
    let syncEnabled: Bool
    @Published private(set) var loadError: Error?
    private var cloudHistoryMerger: FoodCloudHistoryMerger?

    init(inMemory: Bool = false, storeURL: URL? = nil) {
        syncEnabled = FoodCloudSyncConfiguration.shouldSync(
            requested: UserDefaults.standard.bool(forKey: FoodCloudSyncConfiguration.enabledKey),
            bundleID: Bundle.main.bundleIdentifier,
            isolatedStore: inMemory || storeURL != nil
        )
        container = syncEnabled
            ? NSPersistentCloudKitContainer(name: "FoodLog")
            : NSPersistentContainer(name: "FoodLog")

        if inMemory {
            container.persistentStoreDescriptions.first?.url = URL(fileURLWithPath: "/dev/null")
        } else if let storeURL {
            container.persistentStoreDescriptions.first?.url = storeURL
        }
        container.persistentStoreDescriptions.first?.shouldAddStoreAsynchronously = false

        if let description = container.persistentStoreDescriptions.first {
            FoodCloudSyncConfiguration.configure(description, syncEnabled: syncEnabled)
        }

        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        container.viewContext.transactionAuthor = FoodCloudSyncConfiguration.transactionAuthor

        loadStores()
    }

    @MainActor
    func retryLoad() {
        guard loadError != nil else { return }
        if container.persistentStoreCoordinator.persistentStores.isEmpty {
            loadStores()
        } else {
            loadError = nil
        }
    }

    private func loadStores() {
        var storeError: Error?
        container.loadPersistentStores { [weak container] _, error in
            if let error {
                storeError = error
                NSLog("Unable to load FoodLog store: %@", error.localizedDescription)
                return
            }

            guard let context = container?.viewContext else { return }
            context.performAndWait {
                do {
                    for store in context.persistentStoreCoordinator?.persistentStores ?? [] {
                        try FoodStoreMigration.runIfNeeded(in: context, store: store) {
                            try Self.migrateLegacyEntries(in: context, store: store)
                        }
                    }
                } catch {
                    NSLog("FoodLog could not finish migrating legacy entries: %@", error.localizedDescription)
                }
            }
        }
        loadError = storeError
        guard storeError == nil else { return }

        if let cloudContainer = container as? NSPersistentCloudKitContainer, cloudHistoryMerger == nil {
            cloudHistoryMerger = FoodCloudHistoryMerger(container: cloudContainer)
#if DEBUG
            // Explicit development-only operation. Never run on ordinary launches
            // or in a TestFlight build; schema promotion is an administrator step.
            if ProcessInfo.processInfo.arguments.contains("--initialize-cloudkit-schema") {
                DispatchQueue.global(qos: .utility).async {
                    do { try cloudContainer.initializeCloudKitSchema(options: []) }
                    catch { NSLog("Savour could not initialize the development CloudKit schema: %@", error.localizedDescription) }
                }
            }
#endif
        }
    }

    struct MigrationReport: Equatable {
        var assignedIDs = 0
        var assignedCreationDates = 0
        var structuredPeople = 0
        var invalidCoordinatesDisabled = 0
    }

    @discardableResult
    // Explicit repairs remain unconditional; only the launch path is gated.
    static func migrateLegacyEntries(in context: NSManagedObjectContext,
                                     store: NSPersistentStore? = nil) throws -> MigrationReport {
        let request: NSFetchRequest<FoodEntry> = FoodEntry.fetchRequest()
        if let store { request.affectedStores = [store] }
        let entries = try context.fetch(request)
        var seenIDs = Set<UUID>()
        var report = MigrationReport()

        for entry in entries {
            if let id = entry.id, seenIDs.insert(id).inserted {
                // Keep the original identity when it is unique.
            } else {
                let id = UUID()
                entry.id = id
                seenIDs.insert(id)
                report.assignedIDs += 1
            }

            if entry.createdAt == nil {
                entry.createdAt = entry.date ?? Date()
                report.assignedCreationDates += 1
            }

            if entry.companionRecords.isEmpty {
                let names = CompanionNames.parse(entry.wrappedPeople)
                if !names.isEmpty {
                    for (index, name) in names.enumerated() {
                        let companion = FoodEntryCompanion(context: context)
                        companion.id = UUID()
                        companion.name = name
                        companion.sortIndex = Int16(clamping: index)
                        companion.entry = entry
                    }
                    report.structuredPeople += 1
                }
            }

            if entry.hasPlaceCoordinates && !Self.validCoordinates(
                latitude: entry.placeLatitude,
                longitude: entry.placeLongitude
            ) {
                entry.hasPlaceCoordinates = false
                report.invalidCoordinatesDisabled += 1
            }
        }

        if context.hasChanges {
            do {
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        }
        return report
    }

    static func validCoordinates(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && (-90 ... 90).contains(latitude)
            && (-180 ... 180).contains(longitude)
    }
}


extension FoodEntry {
    var wrappedID: UUID { id ?? UUID() }
    var wrappedFood: String { food ?? "Untitled entry" }
    var wrappedDate: Date { date ?? Date() }
    var wrappedMealType: String { mealType ?? "Other" }
    var wrappedPlace: String { place ?? "" }
    var wrappedPlaceCity: String { placeCity ?? "" }
    var wrappedPeople: String { people ?? "" }
    var wrappedNote: String { note ?? "" }

    var placeCoordinates: (latitude: Double, longitude: Double)? {
        guard hasPlaceCoordinates,
              PersistenceController.validCoordinates(latitude: placeLatitude, longitude: placeLongitude)
        else { return nil }
        return (placeLatitude, placeLongitude)
    }

    var companionRecords: [FoodEntryCompanion] {
        let records = companions as? Set<FoodEntryCompanion> ?? []
        return records.sorted {
            if $0.sortIndex != $1.sortIndex { return $0.sortIndex < $1.sortIndex }
            return $0.wrappedName.localizedCaseInsensitiveCompare($1.wrappedName) == .orderedAscending
        }
    }

    var companionNames: [String] {
        let storedNames = companionRecords.map(\.wrappedName).filter { !$0.isEmpty }
        return storedNames.isEmpty ? CompanionNames.parse(wrappedPeople) : storedNames
    }

    var companionDisplayText: String {
        companionNames.joined(separator: ", ")
    }

    func replaceCompanions(with names: [String], in context: NSManagedObjectContext) {
        companionRecords.forEach(context.delete)

        let normalizedNames = CompanionNames.normalized(names)
        for (index, name) in normalizedNames.enumerated() {
            let companion = FoodEntryCompanion(context: context)
            companion.id = UUID()
            companion.name = name
            companion.sortIndex = Int16(clamping: index)
            companion.entry = self
        }
        people = normalizedNames.joined(separator: ", ")
    }
}

extension FoodEntryCompanion {
    var wrappedName: String { name ?? "" }
}
