import CoreData
import PhotosUI
import SwiftUI
import UIKit

private struct EditableFoodItem: Identifiable, Equatable {
    let id: UUID
    let text: String

    init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }
}

private struct ReusablePlace: Identifiable {
    let place: String
    let city: String
    let latitude: Double
    let longitude: Double
    let hasCoordinates: Bool
    var count: Int

    var id: String { place.lowercased() }
}

private struct FrequentCompanionGroup: Identifiable {
    let people: [String]
    var count: Int

    var id: String { people.map { $0.lowercased() }.sorted().joined(separator: "|") }
}

private struct FoodEditorHistoryKey: Equatable {
    let excludedEntry: NSManagedObjectID?
    let locale: String
}

private struct FoodEditorHistory {
    let suggestions: FoodSuggestionEngine.Index
    let people: [String]
    let groups: [FrequentCompanionGroup]
    let places: [ReusablePlace]
}

struct FoodEntryEditor: View {
    static let mealTypes = ["Breakfast", "Lunch", "Dinner", "Snack", "Drink", "Other"]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FoodEntry.createdAt, ascending: false)]
    ) private var previousEntries: FetchedResults<FoodEntry>

    let entry: FoodEntry?
    let draftKey: FoodEntryDraftKey
    private let baselineDraft: FoodEntryDraft

    @State private var foodItems: [EditableFoodItem]
    @State private var foodQuery = ""
    @State private var date: Date
    @State private var timeSelection: FoodEntryTimeSelection
    @State private var mealType: String
    @State private var place: String
    @State private var placeCity: String
    @State private var placeLatitude: Double
    @State private var placeLongitude: Double
    @State private var hasPlaceCoordinates: Bool
    @State private var selectedPlaceLabel: String?
    @State private var selectedPlaceSavedName: String?
    @State private var selectedCompanions: [String]
    @State private var companionQuery: String
    @State private var note: String
    @State private var photoData: Data?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showingCamera = false
    @State private var isLoadingPhoto = false
    @State private var photoMessage: String?
    @State private var cameraPhotoTask: Task<Void, Never>?
    @State private var confirmDelete = false
    @State private var confirmCloseDraft = false
    @State private var detailsExpanded: Bool
    @State private var showingDateTimeSheet = false
    @State private var fastingMessage: String?
    @State private var draftError: String?
    @State private var hasSavedDraft: Bool
    @State private var finished = false
    @State private var closedByUser = false
    @State private var didSaveEntry = false
    @StateObject private var draftAutosaver = FoodEntryDraftAutosaver()
    @StateObject private var locationSearch = LocationSearchModel()
    @StateObject private var contactsSearch = ContactsSearchModel()
    @StateObject private var voice = FoodVoiceInput()
    @StateObject private var historyCache = FoodHistoryCache<FoodEditorHistoryKey, FoodEditorHistory>()
    @FocusState private var focusedField: Field?

    private enum Field {
        case food, place, companion, note
    }

    init(entry: FoodEntry?, draftKey overrideDraftKey: FoodEntryDraftKey? = nil) {
        self.entry = entry
        let key = overrideDraftKey ?? entry?.id.map(FoodEntryDraftKey.edit) ?? .new
        self.draftKey = key
        let initialDate = entry?.wrappedDate ?? Date()
        let baseline = FoodEntryDraft(
            food: FoodItemList.joined(FoodItemParser.items(in: entry?.wrappedFood ?? "")),
            date: initialDate,
            mealType: entry?.wrappedMealType ?? MealTypeSuggestion.suggested(for: initialDate),
            place: entry?.wrappedPlace ?? "",
            placeCity: entry?.wrappedPlaceCity ?? "",
            placeLatitude: entry?.placeLatitude ?? 0,
            placeLongitude: entry?.placeLongitude ?? 0,
            hasPlaceCoordinates: entry?.hasPlaceCoordinates ?? false,
            selectedPlaceLabel: entry?.hasPlaceCoordinates == true ? entry?.wrappedPlace : nil,
            selectedPlaceSavedName: entry?.hasPlaceCoordinates == true ? entry?.wrappedPlace : nil,
            companions: entry?.companionNames ?? [],
            companionQuery: "",
            note: entry?.wrappedNote ?? "",
            photoData: entry?.photoData,
            startFastAfterMeal: false,
            detailsExpanded: Self.hasDetails(entry)
        )
        self.baselineDraft = baseline

        let restored: FoodEntryDraft?
        let loadError: String?
        do {
            restored = try FoodEntryDraftStore.shared.draft(for: key)
            loadError = nil
        } catch {
            restored = nil
            loadError = "Draft could not be loaded: \(error.localizedDescription)"
        }
        let initial = restored ?? baseline
        _timeSelection = State(initialValue: FoodEntryTimeSelection(isNewEntry: entry == nil && key == .new,
                                                                   hasRestoredDraft: restored != nil))
        _foodItems = State(initialValue: FoodItemParser.items(in: initial.food).map { EditableFoodItem(text: $0) })
        _date = State(initialValue: initial.date)
        _mealType = State(initialValue: initial.mealType)
        _place = State(initialValue: initial.place)
        _placeCity = State(initialValue: initial.placeCity)
        _placeLatitude = State(initialValue: initial.placeLatitude)
        _placeLongitude = State(initialValue: initial.placeLongitude)
        _hasPlaceCoordinates = State(initialValue: initial.hasPlaceCoordinates)
        _selectedPlaceLabel = State(initialValue: initial.selectedPlaceLabel)
        _selectedPlaceSavedName = State(initialValue: initial.selectedPlaceSavedName)
        _selectedCompanions = State(initialValue: initial.companions)
        _companionQuery = State(initialValue: initial.companionQuery)
        _note = State(initialValue: initial.note)
        _photoData = State(initialValue: initial.photoData)
        _detailsExpanded = State(initialValue: initial.detailsExpanded)
        _draftError = State(initialValue: loadError)
        _hasSavedDraft = State(initialValue: restored != nil)
    }

    private var isRecoveringDraft: Bool {
        if case .edit = draftKey { return entry == nil }
        return false
    }

    private var draftSnapshot: FoodEntryDraft {
        FoodEntryDraft(
            food: food,
            date: date,
            mealType: mealType,
            place: place,
            placeCity: placeCity,
            placeLatitude: placeLatitude,
            placeLongitude: placeLongitude,
            hasPlaceCoordinates: hasPlaceCoordinates,
            selectedPlaceLabel: selectedPlaceLabel,
            selectedPlaceSavedName: selectedPlaceSavedName,
            companions: selectedCompanions,
            companionQuery: companionQuery,
            note: note,
            photoData: photoData,
            // Kept in the draft format to decode older drafts safely; manual
            // fasting has been replaced by computed overnight estimates.
            startFastAfterMeal: false,
            detailsExpanded: detailsExpanded
        )
    }

    private var foodItemTexts: [String] {
        foodItems.map(\.text)
    }

    /// Stored food text: the added items plus anything still being typed.
    private var food: String {
        FoodItemList.joined(foodItemTexts + [foodQuery])
    }

    private var canSave: Bool {
        !food.isEmpty
    }

    private var history: FoodEditorHistory {
        historyCache.value(for: FoodEditorHistoryKey(excludedEntry: entry?.objectID, locale: Locale.current.identifier)) {
            FoodEditorHistory(
                suggestions: FoodSuggestionEngine.Index(sources: previousEntries.compactMap { previousEntry in
                    guard previousEntry.objectID != entry?.objectID else { return nil }
                    return FoodSuggestionSource(mealType: previousEntry.wrappedMealType,
                                                food: previousEntry.wrappedFood, date: previousEntry.wrappedDate)
                }),
                people: rankedPeople, groups: rankedCompanionGroups, places: rankedPlaces
            )
        }
    }

    private var suggestions: [String] {
        history.suggestions.suggestions(mealType: mealType,
                                        currentFood: FoodItemList.suggestionInput(items: foodItemTexts, query: foodQuery))
    }

    private var frequentPeople: [String] {
        let selected = Set(selectedCompanions.map { $0.lowercased() })
        return Array(history.people.filter { !selected.contains($0.lowercased()) }.prefix(6))
    }

    private var frequentCompanionGroups: [FrequentCompanionGroup] {
        let selected = Set(selectedCompanions.map { $0.lowercased() })
        return Array(history.groups.filter { group in
            group.people.contains { !selected.contains($0.lowercased()) }
        }.prefix(4))
    }

    private var frequentPlaces: [ReusablePlace] { Array(history.places.prefix(6)) }

    private var contactSuggestions: [String] {
        let selected = Set(selectedCompanions.map { $0.lowercased() })
        return contactsSearch.suggestions.filter { !selected.contains($0.lowercased()) }
    }

    private var rankedPeople: [String] {
        var counts: [String: (name: String, count: Int)] = [:]
        for previousEntry in previousEntries {
            for name in previousEntry.companionNames {
                let key = name.lowercased()
                let current = counts[key] ?? (name, 0)
                counts[key] = (current.name, current.count + 1)
            }
        }

        return counts.values
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            .map(\.name)
    }

    private var rankedCompanionGroups: [FrequentCompanionGroup] {
        var groups: [String: FrequentCompanionGroup] = [:]

        for previousEntry in previousEntries {
            let people = previousEntry.companionNames
            guard people.count >= 2 else { continue }
            let key = people.map { $0.lowercased() }.sorted().joined(separator: "|")
            if var group = groups[key] {
                group.count += 1
                groups[key] = group
            } else {
                groups[key] = FrequentCompanionGroup(people: people, count: 1)
            }
        }

        return groups.values.filter { $0.count >= 2 }
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.id < $1.id
            }
            .map { $0 }
    }

    private var rankedPlaces: [ReusablePlace] {
        var places: [String: ReusablePlace] = [:]

        for previousEntry in previousEntries {
            let name = previousEntry.wrappedPlace.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let key = name.lowercased()

            if var existing = places[key] {
                existing.count += 1
                if !existing.hasCoordinates, previousEntry.hasPlaceCoordinates {
                    existing = ReusablePlace(
                        place: existing.place,
                        city: previousEntry.wrappedPlaceCity,
                        latitude: previousEntry.placeLatitude,
                        longitude: previousEntry.placeLongitude,
                        hasCoordinates: true,
                        count: existing.count
                    )
                }
                places[key] = existing
            } else {
                places[key] = ReusablePlace(
                    place: name,
                    city: previousEntry.wrappedPlaceCity,
                    latitude: previousEntry.placeLatitude,
                    longitude: previousEntry.placeLongitude,
                    hasCoordinates: previousEntry.hasPlaceCoordinates,
                    count: 1
                )
            }
        }

        return places.values
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.place.localizedCaseInsensitiveCompare($1.place) == .orderedAscending
            }
            .map { $0 }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    whatSection
                    if let draftError {
                        Text(draftError)
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("draft-save-error")
                    }
                    mealAndTimeSection
                    optionalDetails
                }
                .padding(.horizontal, 20)
                .padding(.top, 36)
                .padding(.bottom, 28)
            }
            .background(FoodTheme.background)
            .navigationTitle(isRecoveringDraft ? "Recover draft" : (entry == nil ? "New entry" : "Edit entry"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        voice.cancel()
                        if hasSavedDraft || draftSnapshot != baselineDraft {
                            focusedField = nil
                            confirmCloseDraft = true
                        } else {
                            closeKeepingDraft()
                        }
                    }
                    .tint(FoodTheme.ink)
                    .accessibilityHint("Choose whether to keep unfinished changes")
                }

                if entry != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Delete entry", systemImage: "trash", role: .destructive) {
                                confirmDelete = true
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .accessibilityLabel("Entry actions")
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(entry == nil ? "Add" : "Save", action: save)
                        .fontWeight(.semibold)
                        .disabled(!canSave || didSaveEntry || voice.isBusy)
                }
            }
        }
        .background(FoodTheme.background.ignoresSafeArea())
        .onAppear {
            historyCache.observe(context)
            FoodPhotoVersions.shared.observe(context)
            if hasSavedDraft {
                do { try FoodEntryDraftStore.shared.markActive(draftKey) }
                catch { draftError = "Draft could not be updated: \(error.localizedDescription)" }
            } else if entry == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    focusedField = .food
                }
            }
        }
        .onChange(of: draftSnapshot) { _, snapshot in
            guard !finished, !closedByUser, !didSaveEntry else { return }
            if scenePhase == .active {
                draftAutosaver.schedule {
                    guard !finished, !closedByUser, !didSaveEntry else { return }
                    _ = persistDraft(snapshot, active: true)
                }
            } else {
                _ = persistDraft(snapshot, active: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            historyCache.invalidate()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { historyCache.invalidate() }
            // Keeps the words heard so far, because App lock may close this screen.
            // The permission alert also makes the app inactive; that isn't listening yet.
            if phase != .active { voice.finishImmediately() }
            if phase == .background { voice.cancel() }
            if phase != .active, !finished, !closedByUser, !didSaveEntry {
                _ = persistDraft(draftSnapshot, active: true)
            }
        }
        .onChange(of: locationSearch.resolvedSelection) { _, selection in
            guard let selection else { return }
            applyLocationSelection(selection)
            focusedField = nil
        }
        .onDisappear {
            draftAutosaver.cancel()
            cameraPhotoTask?.cancel()
            cameraPhotoTask = nil
            locationSearch.stop()
            voice.cancel()
            if !finished, !closedByUser, !didSaveEntry {
                _ = persistDraft(draftSnapshot, active: true)
            }
        }
        .sheet(isPresented: $showingDateTimeSheet) {
            FoodLogDateTimeSheet(title: "Date & time", date: date) {
                timeSelection.didSelectDate()
                date = $0
            }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraPicker(isPresented: $showingCamera) { image in
                selectedPhotoItem = nil
                cameraPhotoTask?.cancel()
                isLoadingPhoto = true
                photoMessage = nil
                cameraPhotoTask = Task {
                    defer {
                        if !Task.isCancelled {
                            isLoadingPhoto = false
                            cameraPhotoTask = nil
                        }
                    }
                    let prepared = await PhotoProcessor.prepareAsync(image)
                    guard !Task.isCancelled else { return }
                    if let prepared {
                        photoData = prepared
                    } else {
                        photoMessage = "The photo could not be processed."
                    }
                }
            }
            .ignoresSafeArea()
        }
        .alert("Delete this entry?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive, action: deleteEntry)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also discards an unfinished edit draft for this entry. This cannot be undone.")
        }
        .alert("Close this entry?", isPresented: $confirmCloseDraft) {
            Button("Keep draft", action: closeKeepingDraft)
            Button("Discard draft", role: .destructive, action: discardDraft)
            Button("Continue editing", role: .cancel) {}
        } message: {
            Text("Keep unfinished changes as a draft or discard them. The saved journal entry, if any, will not change.")
        }
        .alert("Could not save", isPresented: Binding(
            get: { fastingMessage != nil }, set: { if !$0 { fastingMessage = nil } }
        )) { Button("OK") { fastingMessage = nil } } message: { Text(fastingMessage ?? "") }
    }

    private var whatSection: some View {
        let suggestions = focusedField == .food ? self.suggestions : []
        return VStack(alignment: .leading, spacing: 14) {
            Text("What did you eat?")
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .foregroundColor(FoodTheme.secondaryText)

            VStack(alignment: .leading, spacing: 12) {
                if !foodItems.isEmpty {
                    FoodItemFlowLayout(spacing: 8) {
                        ForEach(foodItems) { item in
                            foodItemChip(item)
                        }
                    }
                }

                // Multi-line so Return types a newline, which completes the item
                // like a comma, instead of submitting and dismissing the keyboard.
                HStack(alignment: .top, spacing: 8) {
                    TextField(foodItems.isEmpty ? "e.g. dosa" : "Add another item", text: $foodQuery, axis: .vertical)
                        .accessibilityIdentifier("food-description")
                        .font(.system(.title2, design: .rounded).weight(.semibold))
                        .foregroundColor(FoodTheme.ink)
                        .lineLimit(1 ... 3)
                        .textInputAutocapitalization(.sentences)
                        .focused($focusedField, equals: .food)
                        .onChange(of: foodQuery) { _, typed in
                            // A typed or pasted comma or Return completes the item before it.
                            let split = FoodItemList.splitTyped(typed)
                            guard !split.complete.isEmpty || split.remainder != typed else { return }
                            appendFoodItems(split.complete)
                            foodQuery = split.remainder
                        }

                    if FoodVoiceInput.isSupported { voiceButton }
                }

                voiceStatus

                if focusedField == .food, !foodQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("Return or a comma adds each item")
                        .font(.system(.caption, design: .rounded))
                        .foregroundStyle(FoodTheme.secondaryText)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { focusedField = .food }
            .foodPanel(cornerRadius: 22)
            // Tests and VoiceOver read the whole description, not just the field.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("food-items")
            .accessibilityValue(food)

            if !suggestions.isEmpty && focusedField == .food {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Button {
                                applyFoodSuggestion(suggestion)
                            } label: {
                                Text(suggestion)
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            }
                            .foodSecondaryActionStyle()
                            .buttonBorderShape(.roundedRectangle(radius: 10))
                        }
                    }
                }
            }

        }
    }

    private var voiceButton: some View {
        Button(action: toggleVoice) {
            Group {
                switch voice.phase {
                case .idle: Image(systemName: "mic.fill")
                case .listening: Image(systemName: "stop.fill")
                case .starting, .downloading, .matching: ProgressView()
                }
            }
            .font(.system(.body).weight(.semibold))
            .foregroundStyle(voice.phase == .listening ? Color.white : FoodTheme.ink)
            .frame(width: 44, height: 44)
            .background(voice.phase == .listening ? Color.red : FoodTheme.field, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("voice-input")
        .accessibilityLabel(voiceButtonLabel)
    }

    private var voiceButtonLabel: String {
        switch voice.phase {
        case .idle: return "Add food by voice"
        case .listening: return "Stop listening"
        case .starting, .downloading: return "Cancel voice input"
        case .matching: return "Add without waiting"
        }
    }

    @ViewBuilder
    private var voiceStatus: some View {
        switch voice.phase {
        case .idle:
            if let message = voice.message {
                VStack(alignment: .leading, spacing: 6) {
                    voiceCaption(message)
                    if voice.needsSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Settings", destination: settings)
                            .font(.system(.caption, design: .rounded).weight(.semibold))
                    }
                }
            } else if let result = voice.result {
                voiceCaption(voiceSummary(result))
            }
        case .starting: voiceCaption("Starting…")
        case .downloading: voiceCaption("Downloading speech recognition for your language. This only happens once.")
        case .listening: voiceCaption(voice.transcript.isEmpty ? "Listening. Say what you ate." : voice.transcript)
        case .matching: voiceCaption("Matching your foods…")
        }
    }

    private func voiceCaption(_ text: String) -> some View {
        Text(text)
            .font(.system(.caption, design: .rounded))
            .foregroundStyle(FoodTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("voice-status")
    }

    /// Shows the words behind the added items, so a mistake is easy to spot.
    private func voiceSummary(_ result: VoiceFoodResult) -> String {
        var summary = "Heard “\(result.transcript)”."
        let new = result.items.filter { !$0.isKnown }.map(\.name)
        if !new.isEmpty { summary += " New: \(new.joined(separator: ", "))." }
        if !result.leftOut.isEmpty { summary += " Left out: \(result.leftOut.joined(separator: " "))." }
        return summary
    }

    private func toggleVoice() {
        switch voice.phase {
        case .idle:
            focusedField = nil
            let knownFoods = history.suggestions.suggestions(mealType: mealType, currentFood: "", limit: .max)
            voice.start(knownFoods: knownFoods) { appendFoodItems($0.items.map(\.name)) }
        case .listening: voice.finish()
        case .starting, .downloading: voice.cancel()
        case .matching: voice.finishImmediately()
        }
    }

    private func foodItemChip(_ item: EditableFoodItem) -> some View {
        Button {
            removeFoodItem(item)
        } label: {
            HStack(spacing: 6) {
                Text(item.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
            .font(.system(.body, design: .rounded).weight(.semibold))
            .foregroundColor(FoodTheme.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(FoodTheme.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Edit", systemImage: "pencil") { editFoodItem(item) }
            Button("Remove", systemImage: "xmark", role: .destructive) { removeFoodItem(item) }
        }
        .accessibilityLabel("\(item.text), added")
        .accessibilityHint("Removes this item")
        .accessibilityAction(named: "Edit") { editFoodItem(item) }
    }

    private func appendFoodItems(_ newItems: [String]) {
        let existingCount = foodItems.count
        let updated = FoodItemList.adding(newItems, to: foodItemTexts)
        if updated.count > existingCount {
            foodItems.append(contentsOf: updated.dropFirst(existingCount).map { EditableFoodItem(text: $0) })
        }
    }

    private func applyFoodSuggestion(_ suggestion: String) {
        appendFoodItems([suggestion])
        foodQuery = ""
        focusedField = .food
    }

    private func removeFoodItem(_ item: EditableFoodItem) {
        foodItems.removeAll { $0.id == item.id }
    }

    /// Moves an item back into the field, keeping anything already typed.
    private func editFoodItem(_ item: EditableFoodItem) {
        foodItems.removeAll { $0.id == item.id }
        appendFoodItems([foodQuery])
        foodQuery = item.text
        focusedField = .food
    }

    /// Reopening an entry reuses its cached preview; picked or recovered
    /// replacement photos are decoded without occupying the shared cache.
    private func savedPhotoVersion(for photoData: Data) -> UUID? {
        guard let entry, photoData == baselineDraft.photoData else { return nil }
        return FoodPhotoVersions.shared.version(for: entry)
    }

    private var mealAndTimeSection: some View {
        VStack(spacing: 0) {
            whenRow
            Divider().padding(.leading, 16)
            mealMenu
        }
        .foodPanel(cornerRadius: 18)
    }

    private var whenRow: some View {
        Button {
            focusedField = nil
            showingDateTimeSheet = true
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Date & time")
                        .foregroundStyle(FoodTheme.ink)
                    Text("\(FoodLogFormatters.shortDate.string(from: date)) · \(FoodLogFormatters.time.string(from: date))")
                        .foregroundStyle(FoodTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
            .font(.system(.body, design: .rounded).weight(.medium))
            .padding(.horizontal, 16)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Date and time")
        .accessibilityValue("\(FoodLogFormatters.shortDate.string(from: date)), \(FoodLogFormatters.time.string(from: date))")
    }

    private var mealMenu: some View {
        Menu {
            ForEach(Self.mealTypes, id: \.self) { type in
                Button {
                    switchMealType(to: type)
                } label: {
                    if type == mealType {
                        Label(type, systemImage: "checkmark")
                    } else {
                        Label(type, systemImage: FoodTheme.symbol(for: type))
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text("Meal type")
                    .foregroundStyle(FoodTheme.ink)
                Spacer(minLength: 8)
                Image(systemName: FoodTheme.symbol(for: mealType))
                    .foregroundStyle(FoodTheme.color(for: mealType))
                Text(mealType)
                    .foregroundStyle(FoodTheme.secondaryText)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
            .font(.system(.body, design: .rounded).weight(.medium))
            .padding(.horizontal, 16)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Meal type")
        .accessibilityValue(mealType)
    }

    private func switchMealType(to newMealType: String) {
        guard newMealType != mealType else { return }
        mealType = newMealType
        date = timeSelection.dateAfterMealChange(to: newMealType, date: date)
    }

    private var optionalDetails: some View {
        DisclosureGroup(isExpanded: $detailsExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                locationField
                contactsField

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "note.text")
                        .foregroundColor(FoodTheme.secondaryText)
                        .frame(width: 24)
                        .padding(.top, 3)
                    TextField("Anything you want to remember", text: $note, axis: .vertical)
                        .lineLimit(2 ... 5)
                        .focused($focusedField, equals: .note)
                }
                .font(.system(.body, design: .rounded))
                .padding(14)
                .foodPanel(cornerRadius: 14)

                photoSection

            }
            .padding(.top, 14)
        } label: {
            Text("Add details")
                .font(.system(.body, design: .rounded).weight(.semibold))
                .foregroundColor(FoodTheme.secondaryText)
        }
        .tint(FoodTheme.secondaryText)
        .padding(16)
        .foodPanel(cornerRadius: 18)
    }

    private var photoSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let photoData {
                FoodEditorPhoto(data: photoData, savedVersion: savedPhotoVersion(for: photoData))
            }

            HStack(spacing: 10) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        focusedField = nil
                        showingCamera = true
                    } label: {
                        Label("Camera", systemImage: "camera.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .foodSecondaryActionStyle()
                }

                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Label(photoData == nil ? "Photos" : "Replace", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .foodSecondaryActionStyle()
                .task(id: selectedPhotoItem) {
                    guard let item = selectedPhotoItem else { return }
                    cameraPhotoTask?.cancel()
                    cameraPhotoTask = nil
                    isLoadingPhoto = true
                    photoMessage = nil
                    defer {
                        if !Task.isCancelled { isLoadingPhoto = false }
                    }
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            if !Task.isCancelled {
                                photoMessage = "The selected photo could not be loaded."
                            }
                            return
                        }
                        let prepared = await PhotoProcessor.prepareAsync(from: data)
                        guard !Task.isCancelled else { return }
                        if let prepared {
                            photoData = prepared
                        } else {
                            photoMessage = "The selected photo could not be loaded."
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        if !Task.isCancelled {
                            photoMessage = "The selected photo could not be loaded."
                        }
                    }
                }

                if photoData != nil {
                    Button(role: .destructive) {
                        cameraPhotoTask?.cancel()
                        cameraPhotoTask = nil
                        isLoadingPhoto = false
                        photoData = nil
                        selectedPhotoItem = nil
                    } label: {
                        Image(systemName: "trash")
                            .frame(width: 18, height: 18)
                    }
                    .foodSecondaryActionStyle()
                    .accessibilityLabel("Remove photo")
                }
            }

            if isLoadingPhoto {
                ProgressView("Loading photo…")
                    .font(.system(.caption, design: .rounded))
            } else if let photoMessage {
                Text(photoMessage)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(FoodTheme.secondaryText)
            }
        }
    }

    private var contactsField: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "person.2.fill")
                    .foregroundColor(FoodTheme.secondaryText)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Add a companion")
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .foregroundColor(FoodTheme.secondaryText)
                    TextField("Name", text: $companionQuery)
                        .font(.system(.body, design: .rounded))
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .companion)
                        .onChange(of: companionQuery) { _, query in contactsSearch.updateQuery(query) }
                        .onSubmit(addTypedCompanion)
                }

                Button {
                    contactsSearch.setEnabled(true, query: companionQuery)
                } label: {
                    Group {
                        if contactsSearch.isLoading {
                            ProgressView()
                        } else {
                            Image(systemName: contactsSearch.isEnabled ? "person.crop.circle.fill" : "person.crop.circle")
                        }
                    }
                    .foregroundColor(contactsSearch.isEnabled ? FoodTheme.onInk : FoodTheme.secondaryText)
                    .frame(width: 44, height: 44)
                    .background(contactsSearch.isEnabled ? FoodTheme.ink : FoodTheme.field, in: Circle())
                }
                .disabled(contactsSearch.isEnabled || contactsSearch.isLoading)
                .accessibilityLabel(contactsSearch.isEnabled ? "Contact suggestions enabled" : "Enable contact suggestions")
                .accessibilityAddTraits(contactsSearch.isEnabled ? .isSelected : [])
            }
            .padding(14)
            .foodPanel(cornerRadius: 14)

            if !selectedCompanions.isEmpty || !frequentPeople.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(selectedCompanions, id: \.self) { name in
                            companionChip(name, isSelected: true)
                        }

                        ForEach(frequentPeople, id: \.self) { name in
                            companionChip(name, isSelected: false)
                        }
                    }
                }
            }

            if !frequentCompanionGroups.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(frequentCompanionGroups) { group in
                            Button {
                                group.people.forEach(addCompanion)
                            } label: {
                                Label(group.people.joined(separator: " + "), systemImage: "person.2.fill")
                                    .lineLimit(1)
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .foregroundColor(FoodTheme.ink)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 8)
                                    .background(FoodTheme.field, in: Capsule())
                            }
                            .accessibilityHint("Adds each person")
                        }
                    }
                }
            }

            if !companionQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: addTypedCompanion) {
                    Label("Add \(companionQuery.trimmingCharacters(in: .whitespacesAndNewlines))", systemImage: "plus")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .foregroundColor(FoodTheme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(FoodTheme.field, in: Capsule())
                }
            }

            if contactsSearch.isEnabled && focusedField == .companion && !contactSuggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(contactSuggestions.enumerated()), id: \.offset) { index, name in
                        Button {
                            addCompanion(name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.fill")
                                    .foregroundColor(FoodTheme.secondaryText)
                                    .frame(width: 20)
                                Text(name)
                                    .font(.system(.body, design: .rounded).weight(.semibold))
                                    .foregroundColor(FoodTheme.ink)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        if index < contactSuggestions.count - 1 {
                            Divider().padding(.leading, 46)
                        }
                    }
                }
                .foodPanel(cornerRadius: 14)
            }

            if let message = contactsSearch.message {
                Text(message)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(FoodTheme.secondaryText)
                    .padding(.horizontal, 4)
            }

        }
    }

    private func companionChip(_ name: String, isSelected: Bool) -> some View {
        Button {
            if isSelected {
                removeCompanion(name)
            } else {
                addCompanion(name)
            }
        } label: {
            HStack(spacing: 6) {
                Text(name)
                    .lineLimit(1)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                }
            }
            .font(.system(.subheadline, design: .rounded).weight(.semibold))
            .foregroundColor(isSelected ? FoodTheme.onInk : FoodTheme.ink)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(isSelected ? FoodTheme.ink : FoodTheme.field, in: Capsule())
        }
        .accessibilityLabel(isSelected ? "\(name), selected" : name)
        .accessibilityHint(isSelected ? "Removes companion" : "Adds companion")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func addTypedCompanion() {
        addCompanion(companionQuery)
    }

    private func addCompanion(_ name: String) {
        let normalized = CompanionNames.normalized([name])
        guard let name = normalized.first,
              !selectedCompanions.contains(where: {
                  $0.caseInsensitiveCompare(name) == .orderedSame
              })
        else {
            companionQuery = ""
            contactsSearch.updateQuery("")
            return
        }

        selectedCompanions.append(name)
        companionQuery = ""
        contactsSearch.updateQuery("")
        focusedField = .companion
    }

    private func removeCompanion(_ name: String) {
        selectedCompanions.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var locationField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "mappin.and.ellipse")
                    .foregroundColor(FoodTheme.secondaryText)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Where?")
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .foregroundColor(FoodTheme.secondaryText)
                    TextField("Home, restaurant, office…", text: $place)
                        .font(.system(.body, design: .rounded))
                        .focused($focusedField, equals: .place)
                        .onChange(of: place) { _, updatedPlace in
                            locationSearch.updateQuery(updatedPlace)
                            guard selectedPlaceLabel?.caseInsensitiveCompare(updatedPlace) != .orderedSame else {
                                return
                            }
                            clearPlaceMetadata()
                        }
                }

                Button {
                    let enabled = !locationSearch.isEnabled
                    locationSearch.setEnabled(enabled, query: place)
                    if enabled {
                        focusedField = .place
                        locationSearch.requestNearbyRegion()
                    }
                } label: {
                    Group {
                        if locationSearch.isLocating {
                            ProgressView()
                        } else {
                            Image(systemName: "location.fill")
                        }
                    }
                    .foregroundColor(locationSearch.isEnabled ? FoodTheme.onInk : FoodTheme.secondaryText)
                    .frame(width: 44, height: 44)
                    .background(locationSearch.isEnabled ? FoodTheme.ink : FoodTheme.field, in: Circle())
                }
                .accessibilityLabel(locationSearch.isEnabled ? "Disable location suggestions" : "Enable location suggestions")
                .accessibilityAddTraits(locationSearch.isEnabled ? .isSelected : [])
            }
            .padding(14)
            .foodPanel(cornerRadius: 14)

            if !frequentPlaces.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(frequentPlaces) { reusablePlace in
                            let isSelected = place.caseInsensitiveCompare(reusablePlace.place) == .orderedSame
                            Button {
                                applyReusablePlace(reusablePlace)
                            } label: {
                                Text(reusablePlace.place)
                                    .lineLimit(1)
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .foregroundColor(isSelected ? FoodTheme.onInk : FoodTheme.ink)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 8)
                                    .background(isSelected ? FoodTheme.ink : FoodTheme.field, in: Capsule())
                            }
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            }

            if locationSearch.isEnabled && focusedField == .place && !locationSearch.suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(locationSearch.suggestions.enumerated()), id: \.offset) { index, suggestion in
                        Button {
                            place = locationSearch.select(suggestion)
                            focusedField = nil
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "mappin")
                                    .foregroundColor(FoodTheme.secondaryText)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(suggestion.title)
                                        .font(.system(.body, design: .rounded).weight(.semibold))
                                        .foregroundColor(FoodTheme.ink)
                                    if !suggestion.subtitle.isEmpty {
                                        Text(suggestion.subtitle)
                                            .font(.system(.caption, design: .rounded))
                                            .foregroundColor(FoodTheme.secondaryText)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        if index < locationSearch.suggestions.count - 1 {
                            Divider().padding(.leading, 46)
                        }
                    }
                }
                .foodPanel(cornerRadius: 14)
            }

            if let message = locationSearch.message {
                Text(message)
                    .font(.system(.caption, design: .rounded))
                    .foregroundColor(FoodTheme.secondaryText)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func applyLocationSelection(_ selection: LocationSelection) {
        placeCity = selection.city
        placeLatitude = selection.latitude
        placeLongitude = selection.longitude
        hasPlaceCoordinates = true
        selectedPlaceSavedName = selection.displayName
        selectedPlaceLabel = selection.fullAddress
        place = selection.fullAddress
    }

    private func applyReusablePlace(_ reusablePlace: ReusablePlace) {
        placeCity = reusablePlace.city
        placeLatitude = reusablePlace.latitude
        placeLongitude = reusablePlace.longitude
        hasPlaceCoordinates = reusablePlace.hasCoordinates
        selectedPlaceSavedName = reusablePlace.place
        selectedPlaceLabel = reusablePlace.place
        place = reusablePlace.place
        focusedField = nil
    }

    private func clearPlaceMetadata() {
        placeCity = ""
        placeLatitude = 0
        placeLongitude = 0
        hasPlaceCoordinates = false
        selectedPlaceSavedName = nil
        selectedPlaceLabel = nil
    }

    @discardableResult
    private func persistDraft(_ snapshot: FoodEntryDraft, active: Bool) -> Bool {
        draftAutosaver.cancel()
        guard hasSavedDraft || snapshot != baselineDraft else { return true }
        do {
            try FoodEntryDraftStore.shared.save(snapshot, for: draftKey, active: active)
            hasSavedDraft = true
            draftError = nil
            return true
        } catch {
            draftError = "Draft could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    private func closeKeepingDraft() {
        guard !didSaveEntry else { return }
        guard persistDraft(draftSnapshot, active: false) else { return }
        closedByUser = true
        dismiss()
    }

    private func discardDraft() {
        draftAutosaver.cancel()
        do {
            try FoodEntryDraftStore.shared.discard(draftKey)
            finished = true
            dismiss()
        } catch {
            draftError = "Draft could not be discarded: \(error.localizedDescription)"
        }
    }

    private func save() {
        let trimmedFood = food.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFood.isEmpty else { return }
        if let entry, entry.isDeleted || entry.managedObjectContext == nil {
            _ = persistDraft(draftSnapshot, active: false)
            fastingMessage = "This entry was removed on another device. Your changes remain in the draft. Close and reopen the draft to save it as a new entry."
            return
        }

        let target = entry ?? FoodEntry(context: context)
        if target.id == nil { target.id = UUID() }
        if target.createdAt == nil { target.createdAt = Date() }
        target.food = trimmedFood
        target.date = date
        target.mealType = mealType
        target.place = PlaceFormatting.savedPlaceName(
            typedValue: place,
            selectedDisplayName: selectedPlaceSavedName,
            hasCoordinates: hasPlaceCoordinates
        )
        target.placeCity = placeCity
        target.placeLatitude = placeLatitude
        target.placeLongitude = placeLongitude
        target.hasPlaceCoordinates = hasPlaceCoordinates
        target.replaceCompanions(with: selectedCompanions, in: context)
        target.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        target.photoData = photoData

        do {
            if entry != nil { try FastingStore.entryDateChanged(target, in: context) }
            try context.save()
        } catch {
            context.rollback()
            fastingMessage = error.localizedDescription
            return
        }

        didSaveEntry = true
        draftAutosaver.cancel()
        do {
            try FoodEntryDraftStore.shared.discard(draftKey)
            finished = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dismiss()
        } catch {
            draftError = "Entry saved, but its draft could not be cleared: \(error.localizedDescription)"
        }
    }

    private func deleteEntry() {
        guard let entry else { return }
        do {
            try FastingStore.detachEntry(entry, in: context)
            context.delete(entry)
            try context.save()
        } catch {
            context.rollback()
            fastingMessage = error.localizedDescription
            return
        }

        didSaveEntry = true
        draftAutosaver.cancel()
        do {
            try FoodEntryDraftStore.shared.discard(draftKey)
            finished = true
            dismiss()
        } catch {
            draftError = "Entry deleted, but its draft could not be cleared: \(error.localizedDescription)"
        }
    }

    private static func hasDetails(_ entry: FoodEntry?) -> Bool {
        guard let entry else { return false }
        return !entry.wrappedPlace.isEmpty
            || !entry.companionNames.isEmpty
            || !entry.wrappedNote.isEmpty
            || entry.photoData != nil
    }
}

private enum PhotoProcessor {
    static func prepare(_ image: UIImage) -> Data? {
        let maximumDimension: CGFloat = 1_600
        let largestDimension = max(image.size.width, image.size.height)
        guard largestDimension > 0 else { return nil }
        let scale = min(1, maximumDimension / largestDimension)
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: 0.82)
    }

    static func prepareAsync(from data: Data) async -> Data? {
        let work = Task.detached(priority: .userInitiated) { () -> Data? in
            guard !Task.isCancelled, let image = UIImage(data: data) else { return nil }
            return prepare(image)
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    static func prepareAsync(_ image: UIImage) async -> Data? {
        let work = Task.detached(priority: .userInitiated) { () -> Data? in
            guard !Task.isCancelled else { return nil }
            return prepare(image)
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let onImage: (UIImage) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker

        init(parent: CameraPicker) {
            self.parent = parent
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImage(image)
            }
            parent.isPresented = false
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.isPresented = false
        }
    }
}

/// Lays chips out left to right, wrapping onto new rows. A chip wider than the
/// row is given the full row so its text wraps instead of overflowing.
private struct FoodItemFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for (index, size) in zip(row.indices, row.sizes) {
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty { rows.append(Row()) }
            var row = rows.removeLast()
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            row.sizes.append(size)
            rows.append(row)
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}
