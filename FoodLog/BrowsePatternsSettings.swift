import Charts
import CoreData
import MapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum PatternRange: Int, CaseIterable {
    case week = 7
    case month = 30
    case all = 0

    var label: String {
        switch self {
        case .week: return "7 days"
        case .month: return "30 days"
        case .all: return "All"
        }
    }
}

private enum PatternDetail: String, Identifiable {
    case overview
    case places
    case people

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .places: return "Eating places"
        case .people: return "People"
        }
    }
}

private struct PatternCacheKey: Equatable {
    let range: Int
    let calendar: Calendar
    let day: Date
    let locale: String
}

/// What the four Patterns sections show for the selected range.
private struct PatternInsights {
    let rhythmDays: [Date]
    let rhythm: [FoodPatterns.RhythmPoint]
    let typicalWindows: [(mealType: String, window: FoodPatterns.TimeWindow)]
    let timeSpreads: [FoodPatterns.TimeSpread]
    let distinctFoods: Int
    let newPlaces: [String]
    let eatenOut: FoodPatterns.Share
    let eatenOutBefore: FoodPatterns.Share?
    let withOthers: FoodPatterns.Share
}

private struct PatternHistory {
    let selectedEntries: [FoodEntry]
    let overnightEstimates: [OvernightFastEstimate]
    let overnightSummary: OvernightFastSummary?
    let daysRepresented: Int
    let peopleCounts: [(String, Int)]
    let insights: PatternInsights
    let dailyCounts: [(Date, Int)]
    let mappedPlaces: [EatingPlacePoint]
    let entriesWithoutCoordinates: [FoodEntry]
    let dailyMaximum: Int
}


struct PatternsView: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.foodAccentColor) private var accentColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \FoodEntry.date, ascending: false)]
    ) private var entries: FetchedResults<FoodEntry>

    @State private var range: PatternRange = .week
    @State private var isBackfillingPlaces = false
    @State private var backfillMessage: String?
    @State private var backfillTask: Task<Void, Never>?
    @State private var selectedDetail: PatternDetail?
    @State private var calendar = Calendar.current
    @StateObject private var contactPhotos = ContactsSearchModel(includesImages: true)

    @StateObject private var historyCache = FoodHistoryCache<PatternCacheKey, PatternHistory>()

    private var history: PatternHistory {
        let now = Date()
        return historyCache.value(for: PatternCacheKey(range: range.rawValue, calendar: calendar,
                                                       day: calendar.startOfDay(for: now),
                                                       locale: Locale.current.identifier)) {
            let selectedEntries: [FoodEntry] = {
                guard range.rawValue > 0,
                      let start = calendar.date(byAdding: .day, value: -(range.rawValue - 1), to: calendar.startOfDay(for: now))
                else { return Array(entries) }
                return entries.filter { $0.wrappedDate >= start }
            }()
            let overnightEstimates: [OvernightFastEstimate] = {
                let estimates = OvernightFasting.estimates(from: Array(entries), calendar: calendar)
                guard range.rawValue > 0,
                      let start = calendar.date(byAdding: .day, value: -(range.rawValue - 1),
                                                to: calendar.startOfDay(for: now)) else { return estimates }
                // Select by the first meal's day, retaining the previous day's last
                // meal even when it falls outside the selected reporting range.
                return estimates.filter { $0.endDate >= start }
            }()
            let daysRepresented: Int = {
                Set(selectedEntries.map { calendar.startOfDay(for: $0.wrappedDate) }).count
            }()
            let peopleCounts: [(String, Int)] = {
                frequency(of: selectedEntries.flatMap(\.companionNames))
            }()
            let insights: PatternInsights = {
                let all = entries.map(\.patternMeal)
                let selected = selectedEntries.map(\.patternMeal)
                let today = calendar.startOfDay(for: now)
                let periodStart = range.rawValue > 0
                    ? calendar.date(byAdding: .day, value: -(range.rawValue - 1), to: today) : nil
                // "New" needs earlier history to compare with; "All" has none.
                let earlier = periodStart.map { start in all.filter { $0.date < start } } ?? []
                let previous: [PatternMeal]? = periodStart.flatMap { start in
                    calendar.date(byAdding: .day, value: -range.rawValue, to: start).map { previousStart in
                        all.filter { $0.date >= previousStart && $0.date < start }
                    }
                }
                let rhythmDays = FoodPatterns.days(endingOn: now, count: 7, calendar: calendar)
                let mainMeals = ["Breakfast", "Lunch", "Dinner"]
                return PatternInsights(
                    rhythmDays: rhythmDays,
                    rhythm: FoodPatterns.rhythm(all, days: rhythmDays, calendar: calendar),
                    typicalWindows: mainMeals.compactMap { meal in
                        FoodPatterns.typicalWindow(selected, mealType: meal, calendar: calendar).map { (meal, $0) }
                    },
                    // Drinks happen all day, so their spread says little.
                    timeSpreads: FoodPatterns.timeSpreads(selected, mealTypes: FoodEntryEditor.mealTypes.filter { $0 != "Drink" },
                                                          calendar: calendar),
                    distinctFoods: FoodPatterns.distinctItemCount(selected),
                    newPlaces: earlier.isEmpty ? [] : FoodPatterns.newPlaces(in: selected, before: earlier),
                    eatenOut: FoodPatterns.eatenOut(selected),
                    eatenOutBefore: previous.flatMap { $0.isEmpty ? nil : FoodPatterns.eatenOut($0) },
                    withOthers: FoodPatterns.withOthers(selected)
                )
            }()
            let dailyCounts: [(Date, Int)] = {
                Dictionary(
                    grouping: selectedEntries,
                    by: { calendar.startOfDay(for: $0.wrappedDate) }
                )
                .map { ($0.key, $0.value.count) }
                .sorted { $0.0 > $1.0 }
            }()
            let mappedPlaces: [EatingPlacePoint] = {
                var points: [String: EatingPlacePoint] = [:]

                for entry in selectedEntries {
                    guard let coordinates = entry.placeCoordinates else { continue }
                    let displayName = PlaceFormatting.conciseName(
                        place: entry.wrappedPlace,
                        city: entry.wrappedPlaceCity
                    )
                    guard !displayName.isEmpty else { continue }

                    let key = "\(displayName.lowercased())|\(coordinates.latitude)|\(coordinates.longitude)"
                    if var point = points[key] {
                        point.count += 1
                        points[key] = point
                    } else {
                        points[key] = EatingPlacePoint(
                            id: key,
                            displayName: displayName,
                            latitude: coordinates.latitude,
                            longitude: coordinates.longitude,
                            count: 1
                        )
                    }
                }

                return points.values.sorted {
                    if $0.count != $1.count { return $0.count > $1.count }
                    return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                }
            }()
            let entriesWithoutCoordinates: [FoodEntry] = {
                entries.filter {
                    !$0.wrappedPlace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPlaceCoordinates
                }
            }()
            return PatternHistory(selectedEntries: selectedEntries,
                                  overnightEstimates: overnightEstimates,
                                  overnightSummary: OvernightFasting.summary(of: overnightEstimates),
                                  daysRepresented: daysRepresented,
                                  peopleCounts: peopleCounts,
                                  insights: insights,
                                  dailyCounts: dailyCounts,
                                  mappedPlaces: mappedPlaces,
                                  entriesWithoutCoordinates: entriesWithoutCoordinates,
                                  dailyMaximum: dailyCounts.map(\.1).max() ?? 1)
        }
    }

    private var selectedEntries: [FoodEntry] { history.selectedEntries }
    private var overnightEstimates: [OvernightFastEstimate] { history.overnightEstimates }
    private var daysRepresented: Int { history.daysRepresented }
    private var peopleCounts: [(String, Int)] { history.peopleCounts }
    private var peopleNames: [String] { peopleCounts.map(\.0) }
    private var insights: PatternInsights { history.insights }
    private var dailyCounts: [(Date, Int)] { history.dailyCounts }
    private var mappedPlaces: [EatingPlacePoint] { history.mappedPlaces }
    private var entriesWithoutCoordinates: [FoodEntry] { history.entriesWithoutCoordinates }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                rangePicker
                summaryLine
                whenSection
                eatingPlacesCard
                shareCaption(whereText)
                if !peopleCounts.isEmpty {
                    peopleCard
                }
                shareCaption(whoText)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(FoodTheme.background)
        .navigationTitle("Patterns")
        .foodCompactPageTitle()
        .toolbar(.visible, for: .navigationBar)
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            calendar = .current
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { calendar = .current; historyCache.invalidate() }
        }
        .onAppear {
            historyCache.observe(context)
            contactPhotos.loadIfAuthorized(for: peopleNames)
        }
        .onChange(of: peopleNames) { _, names in
            contactPhotos.loadIfAuthorized(for: names)
        }
        .onDisappear {
            backfillTask?.cancel()
            backfillTask = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            calendar = .current
            historyCache.invalidate()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            calendar = .current
            historyCache.invalidate()
        }
        .sheet(item: $selectedDetail, onDismiss: {
            backfillTask?.cancel()
            backfillTask = nil
        }, content: detailSheet)
    }

    @ViewBuilder
    private var rangePicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            rangePickerControl.pickerStyle(.menu)
        } else {
            rangePickerControl.pickerStyle(.segmented)
        }
    }

    private var rangePickerControl: some View {
        Picker("Range", selection: $range) {
            ForEach(PatternRange.allCases, id: \.rawValue) { option in
                Text(option.label).tag(option)
            }
        }
    }

    /// One quiet line instead of logging tiles; opens the daily detail.
    private var summaryLine: some View {
        Button {
            selectedDetail = .overview
        } label: {
            HStack(spacing: 6) {
                Text("\(selectedEntries.count) \(selectedEntries.count == 1 ? "meal" : "meals") over \(daysRepresented) \(daysRepresented == 1 ? "day" : "days")")
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
            }
            .font(.system(.subheadline, design: .rounded).weight(.semibold))
            .foregroundStyle(FoodTheme.secondaryText)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .accessibilityLabel("Overview")
        .accessibilityValue("\(selectedEntries.count) meals over \(daysRepresented) days")
        .accessibilityHint("Shows daily activity and summary details")
    }

    /// When: meal times by day, each meal's usual window, and the overnight gap.
    private var whenSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("WHEN", systemImage: "clock")
                .sectionLabel()
            // A week reads well as dots per day; longer ranges as a spread per meal.
            if range == .week {
                FoodRhythmChart(points: insights.rhythm, days: insights.rhythmDays, calendar: calendar, height: 220)
            } else {
                FoodTimeSpreadChart(spreads: insights.timeSpreads, calendar: calendar)
            }

            if range == .week, !insights.typicalWindows.isEmpty {
                VStack(spacing: 8) {
                    ForEach(insights.typicalWindows, id: \.mealType) { item in
                        HStack(spacing: 10) {
                            Image(systemName: FoodTheme.symbol(for: item.mealType))
                                .foregroundStyle(FoodTheme.color(for: item.mealType))
                                .frame(width: 22)
                                .accessibilityHidden(true)
                            Text(item.mealType)
                            Spacer()
                            Text(windowText(item.window))
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                        .font(.system(.subheadline, design: .rounded).weight(.medium))
                        .accessibilityElement(children: .combine)
                    }
                    Text("Usual time: the middle half of logged times.")
                        .font(.system(.caption, design: .rounded))
                        .foregroundStyle(FoodTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()
            if let summary = history.overnightSummary, let latest = overnightEstimates.first {
                HStack(alignment: .top, spacing: 16) {
                    overnightMetric("Average gap", duration: summary.averageDuration)
                    overnightMetric("Latest gap", duration: latest.duration)
                }
                .accessibilityIdentifier("overnight-patterns")
            } else {
                Text("Log meals on consecutive days to see overnight gaps.")
                    .font(.system(.subheadline, design: .rounded))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
        }
        .foregroundStyle(FoodTheme.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .foodPanel(cornerRadius: 20)
    }

    private func overnightMetric(_ title: String, duration: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(FastTimeText.duration(duration))
                .font(.system(.title3, design: .rounded).weight(.semibold))
            Text(title)
                .font(.system(.caption, design: .rounded))
                .foregroundStyle(FoodTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Where: eating out, with the previous period for context, and new places.
    private var whereText: String? {
        let share = insights.eatenOut
        guard share.total > 0 else { return nil }
        var text = "Out for \(share.count) of \(share.total) meals with a place"
        if let before = insights.eatenOutBefore, before.total > 0 {
            text += " (\(before.count) of \(before.total) the \(range == .week ? "week" : "30 days") before)"
        }
        if !insights.newPlaces.isEmpty {
            text += ". New: \(insights.newPlaces.prefix(3).joined(separator: ", "))"
        }
        return text + "."
    }

    /// Who: how often meals were shared.
    private var whoText: String? {
        let share = insights.withOthers
        guard share.total > 0 else { return nil }
        return "With others for \(share.count) of \(share.total) \(share.total == 1 ? "meal" : "meals")."
    }

    @ViewBuilder
    private func shareCaption(_ text: String?) -> some View {
        if let text {
            Text(text)
                .font(.system(.caption, design: .rounded))
                .foregroundStyle(FoodTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .padding(.top, -6)
        }
    }

    private func windowText(_ window: FoodPatterns.TimeWindow) -> String {
        func time(_ minute: Int) -> String {
            let date = calendar.date(byAdding: .minute, value: minute, to: calendar.startOfDay(for: Date())) ?? Date()
            return date.formatted(date: .omitted, time: .shortened)
        }
        return window.start == window.end ? time(window.start) : "\(time(window.start))–\(time(window.end))"
    }

    private var eatingPlacesCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("EATING PLACES", systemImage: "map.fill")
                    .sectionLabel()
                Spacer()
                if !mappedPlaces.isEmpty {
                    Text("\(mappedPlaces.count) \(mappedPlaces.count == 1 ? "place" : "places")")
                        .font(.system(.caption, design: .rounded).weight(.medium))
                        .foregroundStyle(FoodTheme.secondaryText)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FoodTheme.secondaryText)
            }

            if mappedPlaces.isEmpty {
                placesEmptyState
            } else {
                EatingPlacesMap(points: mappedPlaces)
                    .allowsHitTesting(false)
            }
        }
        .padding(17)
        .contentShape(Rectangle())
        .onTapGesture { selectedDetail = .places }
        .foodPanel(cornerRadius: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Eating places")
        .accessibilityHint("Shows a larger map and all eating places")
    }

    @MainActor
    private func backfillOlderPlaces() async {
        guard !isBackfillingPlaces else { return }
        guard let coordinator = context.persistentStoreCoordinator else {
            backfillMessage = "The journal store is unavailable."
            return
        }

        let candidates: [(objectID: NSManagedObjectID, query: String)] = entriesWithoutCoordinates.compactMap { entry in
            guard !entry.objectID.isTemporaryID, !entry.isDeleted else { return nil }
            let query = entry.wrappedPlace.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return nil }
            return (entry.objectID, query)
        }
        guard !candidates.isEmpty else { return }

        isBackfillingPlaces = true
        backfillMessage = nil
        defer {
            isBackfillingPlaces = false
            backfillTask = nil
        }

        var resolvedByQuery: [String: LocationSelection] = [:]
        var unresolvedQueries = Set<String>()
        var updates: [(objectID: NSManagedObjectID, selection: LocationSelection)] = []

        for candidate in candidates {
            if Task.isCancelled { return }
            let key = candidate.query.lowercased()
            let selection: LocationSelection?

            if let cached = resolvedByQuery[key] {
                selection = cached
            } else if unresolvedQueries.contains(key) {
                selection = nil
            } else {
                selection = await PlaceCoordinateBackfill.resolve(candidate.query)
                if Task.isCancelled { return }
                if let selection {
                    resolvedByQuery[key] = selection
                } else {
                    unresolvedQueries.insert(key)
                }
            }

            if let selection {
                updates.append((candidate.objectID, selection))
            }
        }

        guard !Task.isCancelled else { return }

        let backgroundContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        backgroundContext.persistentStoreCoordinator = coordinator
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        backgroundContext.undoManager = nil

        do {
            let updatedCount: Int = try await backgroundContext.perform {
                defer { backgroundContext.reset() }
                var count = 0
                do {
                    for update in updates {
                        try Task.checkCancellation()
                        guard let entry = try? backgroundContext.existingObject(with: update.objectID) as? FoodEntry,
                              !entry.isDeleted,
                              !entry.hasPlaceCoordinates
                        else { continue }
                        entry.placeCity = update.selection.city
                        entry.placeLatitude = update.selection.latitude
                        entry.placeLongitude = update.selection.longitude
                        entry.hasPlaceCoordinates = true
                        count += 1
                    }
                    try Task.checkCancellation()
                    if backgroundContext.hasChanges {
                        try backgroundContext.save()
                    }
                    return count
                } catch {
                    backgroundContext.rollback()
                    throw error
                }
            }
            guard !Task.isCancelled else { return }
            let skippedCount = candidates.count - updatedCount
            if updatedCount == 0 {
                backfillMessage = "No exact place matches were found. Your entries were left unchanged."
            } else if skippedCount > 0 {
                backfillMessage = "Located \(updatedCount) older \(updatedCount == 1 ? "entry" : "entries"). Left \(skippedCount) ambiguous \(skippedCount == 1 ? "place" : "places") unchanged."
            } else {
                backfillMessage = "Located \(updatedCount) older \(updatedCount == 1 ? "entry" : "entries")."
            }
        } catch is CancellationError {
            return
        } catch {
            backfillMessage = "The older places could not be saved."
        }
    }

    private var peopleCard: some View {
        Button {
            selectedDetail = .people
        } label: {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Label("PEOPLE", systemImage: "person.2.fill")
                        .sectionLabel()
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(FoodTheme.secondaryText)
                }

                ForEach(Array(peopleCounts.prefix(5)), id: \.0) { item in
                    HStack(spacing: 12) {
                        ContactAvatar(
                            name: item.0,
                            image: contactPhotos.photoImage(for: item.0)
                        )

                        Text(item.0)
                            .font(.system(.body, design: .rounded).weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Text("\(item.1)")
                            .font(.system(.body, design: .rounded).weight(.bold))
                            .foregroundStyle(FoodTheme.secondaryText)
                    }
                }
            }
            .padding(17)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foodPanel(cornerRadius: 20)
        .accessibilityLabel("People")
        .accessibilityHint("Shows every person and their entry count")
    }

    private var placesEmptyState: some View {
        VStack(spacing: 9) {
            Image(systemName: "mappin.slash")
                .font(.system(size: 28))
                .foregroundStyle(FoodTheme.secondaryText)
            Text(entriesWithoutCoordinates.isEmpty
                 ? "Places selected from MapKit will appear here."
                 : "Older places can be located for this map.")
                .font(.system(.subheadline, design: .rounded).weight(.medium))
                .foregroundStyle(FoodTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
    }

    private func detailSheet(_ detail: PatternDetail) -> some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    detailRangeLabel
                    detailContent(detail)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(FoodTheme.background)
            .navigationTitle(detail.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { selectedDetail = nil }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var detailRangeLabel: some View {
        Text(range.label.uppercased())
            .sectionLabel()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func detailContent(_ detail: PatternDetail) -> some View {
        switch detail {
        case .overview:
            overviewDetail
        case .places:
            placesDetail
        case .people:
            peopleDetail
        }
    }

    private var overviewDetail: some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                expandedMetric(value: selectedEntries.count, label: "Entries", symbol: "square.and.pencil")
                expandedMetric(value: daysRepresented, label: "Days", symbol: "calendar")
                expandedMetric(value: peopleCounts.count, label: "People", symbol: "person.2.fill")
                expandedMetric(value: insights.distinctFoods, label: "Different foods", symbol: "fork.knife")
            }

            if !dailyCounts.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("DAYS WITH ENTRIES").sectionLabel()
                    ForEach(dailyCounts, id: \.0) { day, count in
                        HStack(spacing: 12) {
                            Text(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                .frame(width: 82, alignment: .leading)
                            PatternCountBar(category: day.formatted(date: .abbreviated, time: .omitted),
                                            count: count, maximum: history.dailyMaximum)
                            Text("\(count)")
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                                .foregroundStyle(FoodTheme.secondaryText)
                                .frame(minWidth: 20, alignment: .trailing)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                        .accessibilityValue("\(count) \(count == 1 ? "entry" : "entries")")
                    }
                }
                .padding(17)
                .foodPanel(cornerRadius: 20)
            }
        }
    }

    private func expandedMetric(value: Int, label: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(accentColor)
            Text("\(value)")
                .font(.system(size: 32, weight: .bold, design: .rounded))
            Text(label)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(FoodTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
        .padding(16)
        .foodPanel(cornerRadius: 20)
    }

    private var placesDetail: some View {
        VStack(alignment: .leading, spacing: 16) {
            if mappedPlaces.isEmpty {
                placesEmptyState
                    .padding(17)
                    .foodPanel(cornerRadius: 20)
            } else {
                EatingPlacesMap(points: mappedPlaces, height: 360)
                    .padding(12)
                    .foodPanel(cornerRadius: 20)

                VStack(alignment: .leading, spacing: 14) {
                    Text("PLACES").sectionLabel()
                    ForEach(mappedPlaces) { point in
                        HStack(spacing: 12) {
                            Image(systemName: "mappin.circle.fill")
                                .foregroundStyle(accentColor)
                            Text(point.displayName)
                                .font(.system(.body, design: .rounded).weight(.semibold))
                            Spacer()
                            Text("\(point.count)")
                                .font(.system(.body, design: .rounded).weight(.bold))
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                    }
                }
                .padding(17)
                .foodPanel(cornerRadius: 20)
            }

            if !entriesWithoutCoordinates.isEmpty {
                Button {
                    backfillTask?.cancel()
                    backfillTask = Task { await backfillOlderPlaces() }
                } label: {
                    HStack {
                        Label("Locate older places", systemImage: "location.magnifyingglass")
                        Spacer()
                        if isBackfillingPlaces {
                            ProgressView()
                        } else {
                            Text("\(entriesWithoutCoordinates.count)")
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                    }
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isBackfillingPlaces)
            }

            if let backfillMessage {
                Text(backfillMessage)
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
        }
    }

    private var peopleDetail: some View {
        VStack(alignment: .leading, spacing: 16) {
            rankedDetail(items: peopleCounts, showsAvatars: true)

            if contactPhotos.canRequestAccess {
                Button {
                    contactPhotos.setEnabled(true, query: "", targetNames: peopleNames)
                } label: {
                    Label("Show contact photos", systemImage: "person.crop.circle.badge.checkmark")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if contactPhotos.isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading contact photos")
                }
                .font(.system(.caption, design: .rounded))
                .foregroundStyle(FoodTheme.secondaryText)
            } else if let message = contactPhotos.message {
                Text(message)
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(FoodTheme.secondaryText)
            }
        }
    }

    private func rankedDetail(items: [(String, Int)], showsAvatars: Bool) -> some View {
        let maximum = max(items.map(\.1).max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 16) {
            ForEach(items, id: \.0) { item in
                HStack(spacing: 12) {
                    if showsAvatars {
                        ContactAvatar(name: item.0, image: contactPhotos.photoImage(for: item.0))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(item.0)
                                .font(.system(.body, design: .rounded).weight(.semibold))
                            Spacer()
                            Text("\(item.1)")
                                .font(.system(.body, design: .rounded).weight(.bold))
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                        PatternCountBar(category: item.0, count: item.1, maximum: maximum)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.0)
                .accessibilityValue("Count: \(item.1)")
            }
        }
        .padding(17)
        .foodPanel(cornerRadius: 20)
    }

    private func frequency(of values: [String]) -> [(String, Int)] {
        FoodLogStatistics.frequencies(values).map { ($0.name, $0.count) }
    }
}

/// A historical count, not task progress. Labels and counts remain outside the
/// chart for long names and Dynamic Type; each surrounding row is one complete
/// accessibility element, so VoiceOver doesn't announce the value twice.
private struct PatternCountBar: View {
    @Environment(\.foodAccentColor) private var accentColor
    let category: String
    let count: Int
    let maximum: Int

    var body: some View {
        Chart {
            BarMark(x: .value("Count", count), y: .value("Category", category))
                .foregroundStyle(accentColor)
                .cornerRadius(3)
        }
        .chartXScale(domain: 0...max(1, maximum))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: 12)
        .accessibilityHidden(true)
    }
}

private struct ContactAvatar: View {
    @Environment(\.foodAccentColor) private var accentColor
    let name: String
    let image: UIImage?

    private var initials: String {
        name.split(whereSeparator: \.isWhitespace)
            .prefix(2)
            .compactMap(\.first)
            .map(String.init)
            .joined()
            .uppercased()
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle().fill(accentColor.opacity(0.18))
                    Text(initials.isEmpty ? "?" : initials)
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        .foregroundStyle(accentColor)
                }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(Circle())
        .overlay {
            Circle().stroke(FoodTheme.outline, lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }
}

private struct EatingPlacePoint: Identifiable {
    let id: String
    let displayName: String
    let latitude: Double
    let longitude: Double
    var count: Int

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private struct EatingPlacesMap: View {
    @Environment(\.foodAccentColor) private var accentColor
    let points: [EatingPlacePoint]
    let height: CGFloat

    @State private var position: MapCameraPosition
    @State private var selectedPointID: String?

    init(points: [EatingPlacePoint], height: CGFloat = 205) {
        self.points = points
        self.height = height
        _position = State(initialValue: .region(Self.region(containing: points)))
        _selectedPointID = State(initialValue: points.first?.id)
    }

    private var selectedPoint: EatingPlacePoint? {
        points.first { $0.id == selectedPointID } ?? points.first
    }

    var body: some View {
        VStack(spacing: 10) {
            Map(position: $position, interactionModes: [.pan, .zoom]) {
                ForEach(points) { point in
                    Annotation(point.displayName, coordinate: point.coordinate) {
                        Button {
                            selectedPointID = point.id
                        } label: {
                            Image(systemName: selectedPointID == point.id ? "mappin.circle.fill" : "mappin.circle")
                                .font(.system(size: selectedPointID == point.id ? 27 : 23, weight: .semibold))
                                .foregroundStyle(accentColor)
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(point.displayName)
                        .accessibilityValue("\(point.count) \(point.count == 1 ? "entry" : "entries")")
                        .accessibilityIdentifier("eating-place-map-pin")
                    }
                    // The selected place is named below the map, as before.
                    .annotationTitles(.hidden)
                }
            }
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            if let selectedPoint {
                HStack(spacing: 9) {
                    Image(systemName: "mappin.and.ellipse")
                        .foregroundStyle(accentColor)
                    Text(selectedPoint.displayName)
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text("\(selectedPoint.count)")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        .foregroundStyle(FoodTheme.secondaryText)
                }
            }
        }
        .onChange(of: points.map(\.id)) { _, _ in
            position = .region(Self.region(containing: points))
            if !points.contains(where: { $0.id == selectedPointID }) {
                selectedPointID = points.first?.id
            }
        }
    }

    private static func region(containing points: [EatingPlacePoint]) -> MKCoordinateRegion {
        guard let first = points.first else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
                span: MKCoordinateSpan(latitudeDelta: 100, longitudeDelta: 100)
            )
        }

        let latitudes = points.map(\.latitude)
        let longitudes = points.map(\.longitude)
        let minimumLatitude = latitudes.min() ?? first.latitude
        let maximumLatitude = latitudes.max() ?? first.latitude
        let minimumLongitude = longitudes.min() ?? first.longitude
        let maximumLongitude = longitudes.max() ?? first.longitude

        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (minimumLatitude + maximumLatitude) / 2,
                longitude: (minimumLongitude + maximumLongitude) / 2
            ),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((maximumLatitude - minimumLatitude) * 1.7, 0.025), 120),
                longitudeDelta: min(max((maximumLongitude - minimumLongitude) * 1.7, 0.025), 120)
            )
        )
    }
}

private enum PlaceCoordinateBackfill {
    private final class SearchState: @unchecked Sendable {
        private let lock = NSLock()
        private let search: MKLocalSearch
        private var continuation: CheckedContinuation<LocationSelection?, Never>?
        private var isFinished = false

        init(request: MKLocalSearch.Request) {
            self.search = MKLocalSearch(request: request)
        }

        func start(query: String, continuation: CheckedContinuation<LocationSelection?, Never>) {
            lock.lock()
            if isFinished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            lock.unlock()

            search.start { [weak self] response, error in
                guard let self else { return }
                guard error == nil, let item = response?.mapItems.first else {
                    self.finish(with: nil)
                    return
                }

                let city = PlaceFormatting.city(from: item.placemark)
                let placeName = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let placeName,
                      !placeName.isEmpty,
                      PlaceFormatting.isConfidentBackfillMatch(query: query, resultName: placeName)
                else {
                    self.finish(with: nil)
                    return
                }
                let displayName = PlaceFormatting.conciseName(
                    place: placeName,
                    city: city
                )
                self.finish(with: LocationSelection(
                    displayName: displayName,
                    fullAddress: PlaceFormatting.fullAddress(placeName: placeName, placemark: item.placemark),
                    city: city,
                    latitude: item.placemark.coordinate.latitude,
                    longitude: item.placemark.coordinate.longitude
                ))
            }
        }

        func cancel() {
            search.cancel()
            finish(with: nil)
        }

        private func finish(with selection: LocationSelection?) {
            lock.lock()
            guard !isFinished else {
                lock.unlock()
                return
            }
            isFinished = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: selection)
        }
    }

    static func resolve(_ query: String) async -> LocationSelection? {
        guard !query.isEmpty, !Task.isCancelled else { return nil }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        let state = SearchState(request: request)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.start(query: query, continuation: continuation)
            }
        } onCancel: {
            state.cancel()
        }
    }
}

private struct SavourBackupRestorePreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let preview: SavourRestorePreview
    let coordinator: NSPersistentStoreCoordinator
    let onRestored: (SavourRestoreCounts) -> Void
    @State private var restoring = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("File", value: preview.fileName)
                    LabeledContent("Created") { Text(preview.exportedAt, format: .dateTime.year().month().day().hour().minute()) }
                }
                Section("To restore") {
                    count("Food entries", entity: "FoodEntry")
                    count("People records", entity: "FoodEntryCompanion")
                    LabeledContent("Photos", value: "\(preview.counts.newPhotos)")
                }
                Section {
                    LabeledContent("Identical records", value: "\(preview.counts.totalIdentical)")
                    LabeledContent("Conflicting records", value: "\(preview.counts.totalConflicts)")
                } footer: {
                    Text("Restore adds missing records. Identical records are skipped. Existing entries and their linked people are left unchanged if any part differs. Automatic fasts are recalculated from meal times.")
                }
                Section {
                    Button {
                        restoring = true
                        Task { @MainActor in
                            defer { restoring = false }
                            do { onRestored(try await SavourBackupRestorer.restore(preview, coordinator: coordinator)) }
                            catch { message = error.localizedDescription }
                        }
                    } label: {
                        HStack {
                            Text(restoring ? "Restoring…" : "Restore backup")
                            Spacer()
                            if restoring { ProgressView() }
                        }
                    }
                    .disabled(restoring || preview.counts.totalAdded == 0)
                    .accessibilityIdentifier("backup-confirm-restore")
                }
            }
            .navigationTitle("Restore backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(restoring) }
            }
            .interactiveDismissDisabled(restoring)
            .alert("Restore backup", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    private func count(_ label: String, entity: String) -> some View {
        LabeledContent(label, value: "\(preview.counts.added[entity, default: 0])")
    }
}

struct FoodLogSettingsView: View {
    @AppStorage("foodLogAppearance") private var appearance = 0
    @AppStorage(FoodAccentOption.settingKey) private var accentValue = FoodAccentOption.teal.rawValue
    @AppStorage(BiometricAuthentication.settingKey) private var biometricLockEnabled = false
    @AppStorage(AppRelockDelay.settingKey) private var relockDelaySeconds = 0
    @AppStorage(FastingGoalPreference.hoursKey) private var fastingGoalHours = FastingGoalPreference.defaultHours
    @AppStorage(FastingGoalPreference.enabledKey) private var fastingGoalEnabled = true
    @AppStorage(FastingAverageWindow.settingKey) private var fastingAverageWindowDays = FastingAverageWindow.defaultValue.rawValue
    @State private var biometricAvailability = BiometricAuthentication.availability()

    var body: some View {
        Form {
            Section {
                appearancePicker
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings-appearance")
                accentPicker
            } header: {
                Text("Appearance").foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                NavigationLink("Default meal times") {
                    MealDefaultTimesSettingsView()
                }
                .accessibilityIdentifier("settings-meal-times")
                NavigationLink("Notifications") {
                    FoodReminderSettingsView()
                }
                .accessibilityIdentifier("settings-notifications")
                NavigationLink("Siri & Shortcuts") {
                    FoodShortcutsSettingsView()
                }
                .accessibilityIdentifier("settings-shortcuts")
            } header: {
                Text("Meals").foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                Picker("Average over", selection: $fastingAverageWindowDays) {
                    ForEach(FastingAverageWindow.allCases) { window in
                        Text(window.title).tag(window.rawValue)
                    }
                }
                .accessibilityIdentifier("fasting-average-window")
                Toggle("Show goal in calendar", isOn: $fastingGoalEnabled)
                    .accessibilityIdentifier("fasting-goal-enabled")
                if fastingGoalEnabled {
                    Stepper(value: $fastingGoalHours, in: 1...36, step: 0.5) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Fasting goal")
                            Text(FastTimeText.compactDuration(fastingGoalHours * 3_600))
                                .font(.footnote)
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                    }
                    .accessibilityIdentifier("fasting-goal-hours")
                    .accessibilityValue(FastTimeText.duration(fastingGoalHours * 3_600))
                }
            } header: {
                Text("Fasting").foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                Toggle(isOn: $biometricLockEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("App lock")
                        Text(biometricAvailability.isAvailable
                             ? "Require \(biometricAvailability.name) when opening Savour"
                             : "Face ID or Touch ID is unavailable")
                            .font(.footnote)
                            .foregroundStyle(FoodTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(!biometricAvailability.isAvailable && !biometricLockEnabled)
                .accessibilityIdentifier("settings-app-lock")

                Picker("Relock", selection: $relockDelaySeconds) {
                    ForEach(AppRelockDelay.allCases) { delay in
                        Text(delay.title).tag(delay.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("relock-delay")
            } header: {
                Text("Privacy").foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                NavigationLink("Your data") {
                    FoodLogDataSettingsView()
                }
                .accessibilityIdentifier("settings-your-data")
                NavigationLink("About Savour") {
                    FoodLogAboutView()
                }
                .accessibilityIdentifier("settings-about-savour")
            } footer: {
                VStack(spacing: 8) {
                    Text("Built with ❤️ by Viraat")
                        .accessibilityIdentifier("settings-credit")
                    Text("Savour \(appVersion) (Build \(appBuild))")
                        .accessibilityIdentifier("settings-version")
                }
                .foregroundStyle(FoodTheme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 16)
                // Keeps the last line clear of the floating tab bar/Add button.
                .padding(.bottom, 16)
            }
        }
        .formStyle(.grouped)
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(FoodTheme.background)
        .navigationTitle("Settings")
        .foodCompactPageTitle()
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            biometricAvailability = BiometricAuthentication.availability()
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    private var appearancePicker: some View {
        Picker("Appearance", selection: $appearance) {
            Text("System").tag(0)
            Text("Light").tag(1)
            Text("Dark").tag(2)
        }
    }

    private var accentPicker: some View {
        Picker("Accent color", selection: $accentValue) {
            ForEach(FoodAccentOption.allCases) { option in
                HStack(spacing: 12) {
                    Circle()
                        .fill(option.color)
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                    Text(option.name)
                }
                .tag(option.rawValue)
                .accessibilityLabel(option.name)
            }
        }
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier("settings-accent-color")
    }
}

/// Keeps data operations and their previews scoped to the data page.
private struct FoodLogDataSettingsView: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \FoodEntry.date, ascending: false)])
    private var entries: FetchedResults<FoodEntry>

    @State private var shareFile: FoodLogShareFile?
    @State private var csvFileURL: URL?
    @State private var csvTask: Task<Void, Never>?
    @State private var isExportingCSV = false
    @State private var csvExportMessage: String?
    @State private var backupFile: SavourBackupFile?
    @State private var backupTask: Task<Void, Never>?
    @State private var isExportingBackup = false
    @State private var backupMessage: String?
    @State private var isPickingBackup = false
    @State private var isPreparingRestore = false
    @State private var restorePreview: SavourRestorePreview?
    @State private var showingFileImporter = false
    @State private var isPreparingCSVImport = false
    @State private var csvImportTask: Task<Void, Never>?
    @State private var importPreview: FoodLogCSVImportPreview?
    @State private var importMessage: String?
    @State private var confirmErase = false

    var body: some View {
        Form {
            Section {
                NavigationLink("iCloud sync") { FoodCloudSyncSettingsView() }
                    .accessibilityIdentifier("settings-icloud-sync")
            } header: {
                Text("iCloud").foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                Button {
                    isPickingBackup = false
                    showingFileImporter = true
                } label: {
                    HStack {
                        Text(isPreparingCSVImport ? "Reading CSV…" : "Import CSV")
                        Spacer()
                        if isPreparingCSVImport { ProgressView() }
                    }
                    .foregroundStyle(.primary)
                }
                .disabled(backupBusy)
                .accessibilityIdentifier("settings-import-csv")

                Button(action: exportCSV) {
                    HStack {
                        Text(isExportingCSV ? "Preparing CSV…" : "Export CSV")
                        Spacer()
                        if isExportingCSV {
                            ProgressView()
                        } else {
                            Text("\(entries.count) \(entries.count == 1 ? "entry" : "entries")")
                                .foregroundStyle(FoodTheme.secondaryText)
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("settings-export-csv")
                .disabled(backupBusy)

#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--ui-test-csv-fixture") {
                    Button("Preview CSV fixture", action: previewCSVFixture)
                }
#endif
            } header: {
                Text("CSV").foregroundStyle(FoodTheme.secondaryText)
            } footer: {
                Text("A spreadsheet of each entry's food, date, time, meal, place, people and note. Photos aren't included; use a full backup to keep them.")
                    .foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                Button(action: exportFullBackup) {
                    HStack {
                        Text(isExportingBackup ? "Preparing backup…" : "Export full backup")
                        Spacer()
                        if isExportingBackup { ProgressView() }
                    }
                    .foregroundStyle(.primary)
                }
                .disabled(backupBusy)
                .accessibilityIdentifier("settings-export-backup")

                Button {
                    isPickingBackup = true
                    showingFileImporter = true
                } label: {
                    HStack {
                        Text(isPreparingRestore ? "Reading backup…" : "Restore full backup")
                        Spacer()
                        if isPreparingRestore { ProgressView() }
                    }
                    .foregroundStyle(.primary)
                }
                .disabled(backupBusy)
                .accessibilityIdentifier("settings-restore-backup")
            } header: {
                Text("Full backup").foregroundStyle(FoodTheme.secondaryText)
            } footer: {
                Text("Full backups include photos, places and people. Fasts are recalculated from meal times. Backups aren't encrypted; store them somewhere private.")
                    .foregroundStyle(FoodTheme.secondaryText)
            }

            Section {
                Button(role: .destructive) { confirmErase = true } label: {
                    Text("Erase all entries").foregroundStyle(FoodTheme.destructive)
                }
                    .disabled(entries.isEmpty || backupBusy)
                    .accessibilityIdentifier("settings-erase-entries")
            }
        }
        .formStyle(.grouped)
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(FoodTheme.background)
        .navigationTitle("Your data")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .font(.body)
        .overlay {
            if isExportingCSV {
                ProgressView("Preparing CSV…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityIdentifier("csv-export-progress")
            }
        }
        .onDisappear {
            backupTask?.cancel()
            csvTask?.cancel()
            csvImportTask?.cancel()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                backupTask?.cancel()
                csvTask?.cancel()
                csvImportTask?.cancel()
            }
        }
        .sheet(item: $shareFile, onDismiss: {
            backupFile?.cleanup()
            backupFile = nil
            if let csvFileURL { try? FileManager.default.removeItem(at: csvFileURL) }
            csvFileURL = nil
        }) { file in
            ShareSheet(activityItems: [file.url])
        }
        .alert("CSV export", isPresented: Binding(
            get: { csvExportMessage != nil },
            set: { if !$0 { csvExportMessage = nil } }
        )) { Button("OK") { csvExportMessage = nil } } message: { Text(csvExportMessage ?? "") }
        .alert("Full backup", isPresented: Binding(
            get: { backupMessage != nil },
            set: { if !$0 { backupMessage = nil } }
        )) { Button("OK") { backupMessage = nil } } message: { Text(backupMessage ?? "") }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: isPickingBackup ? [.zip] : [.commaSeparatedText, .plainText]
        ) { result in
            switch result {
            case let .success(url):
                if isPickingBackup { previewFullBackup(url); return }
                previewCSVImport(url)
            case let .failure(error):
                if isPickingBackup { backupMessage = error.localizedDescription }
                else { importMessage = "Could not open the CSV: \(error.localizedDescription)" }
            }
        }
        .sheet(item: $restorePreview) { preview in
            if let coordinator = context.persistentStoreCoordinator {
                SavourBackupRestorePreviewView(preview: preview, coordinator: coordinator) { counts in
                    restorePreview = nil
                    // The launch-time repair is skipped once the store is marked
                    // repaired, so repair restored legacy-shaped records here.
                    do { try PersistenceController.migrateLegacyEntries(in: context) }
                    catch { NSLog("Savour could not repair restored entries: %@", error.localizedDescription) }
                    let meals = counts.added["FoodEntry", default: 0]
                    let people = counts.added["FoodEntryCompanion", default: 0]
                    backupMessage = "Restored \(meals) food entries, \(people) people records and \(counts.newPhotos) photos. \(counts.totalIdentical) identical records skipped; \(counts.totalConflicts) conflicting records left unchanged."
                }
            }
        }
        .sheet(item: $importPreview) { preview in
            FoodLogCSVImportPreviewView(preview: preview) {
                guard let coordinator = context.persistentStoreCoordinator else {
                    throw SavourBackupError.missingCoordinator
                }
                let importedCount = try await FoodLogCSVImporter.commit(preview, coordinator: coordinator)
                importPreview = nil
                importMessage = "Imported \(importedCount) \(importedCount == 1 ? "entry" : "entries")."
            }
        }
        .alert("CSV import", isPresented: Binding(
            get: { importMessage != nil },
            set: { if !$0 { importMessage = nil } }
        )) {
            Button("OK") { importMessage = nil }
        } message: {
            Text(importMessage ?? "")
        }
        .alert("Erase every entry?", isPresented: $confirmErase) {
            Button("Erase all", role: .destructive, action: eraseAll)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes food entries but keeps fasting records and their times. If iCloud sync is enabled, deletion also syncs to your other devices. Export first if you want a food-entry backup.")
        }
    }

    private func exportCSV() {
        guard !backupBusy else { return }
        guard let coordinator = context.persistentStoreCoordinator else {
            csvExportMessage = "The journal store is unavailable."
            return
        }
        isExportingCSV = true
        csvTask = Task { @MainActor in
            defer { isExportingCSV = false; csvTask = nil }
            do {
                let url = try await CSVExporter.export(from: coordinator)
                guard !Task.isCancelled, scenePhase == .active else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                csvFileURL = url
                shareFile = FoodLogShareFile(url: url)
            } catch {
                if !Task.isCancelled, scenePhase == .active { csvExportMessage = error.localizedDescription }
            }
        }
    }

    private func exportFullBackup() {
        guard !backupBusy else { return }
        guard let coordinator = context.persistentStoreCoordinator else {
            backupMessage = SavourBackupError.missingCoordinator.localizedDescription
            return
        }
        isExportingBackup = true
        backupTask = Task { @MainActor in
            defer { isExportingBackup = false; backupTask = nil }
            do {
                let file = try await SavourBackupExporter.export(from: coordinator)
                guard !Task.isCancelled, scenePhase == .active else { file.cleanup(); return }
                backupFile = file
                shareFile = FoodLogShareFile(url: file.url)
            } catch {
                if !Task.isCancelled, scenePhase == .active { backupMessage = error.localizedDescription }
            }
        }
    }

    private var backupBusy: Bool { isExportingCSV || isExportingBackup || isPreparingRestore || isPreparingCSVImport }

    private func previewCSVImport(_ url: URL) {
        guard !backupBusy else { return }
        guard let coordinator = context.persistentStoreCoordinator else {
            importMessage = "Could not preview the CSV: The journal store is unavailable."
            return
        }
        let hasAccess = url.startAccessingSecurityScopedResource()
        isPreparingCSVImport = true
        csvImportTask = Task { @MainActor in
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
                isPreparingCSVImport = false
                csvImportTask = nil
            }
            do {
                let preview = try await FoodLogCSVImporter.preview(url: url, coordinator: coordinator)
                guard !Task.isCancelled, scenePhase == .active else { return }
                importPreview = preview
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, scenePhase == .active {
                    importMessage = "Could not preview the CSV: \(error.localizedDescription)"
                }
            }
        }
    }

    private func previewFullBackup(_ url: URL) {
        guard !backupBusy else { return }
        guard let coordinator = context.persistentStoreCoordinator else {
            backupMessage = SavourBackupError.missingCoordinator.localizedDescription
            return
        }
        let hasAccess = url.startAccessingSecurityScopedResource()
        isPreparingRestore = true
        backupTask = Task { @MainActor in
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
                isPreparingRestore = false
                backupTask = nil
            }
            do {
                let preview = try await SavourBackupRestorer.preview(url: url, coordinator: coordinator)
                guard !Task.isCancelled, scenePhase == .active else { preview.cleanup(); return }
                restorePreview = preview
            } catch {
                if !Task.isCancelled, scenePhase == .active { backupMessage = error.localizedDescription }
            }
        }
    }

#if DEBUG
    private func previewCSVFixture() {
        guard !backupBusy, let existing = entries.first,
              let coordinator = context.persistentStoreCoordinator else { return }
        let duplicate = CSVExporter.row(for: existing)
        var imported = duplicate
        imported[0] = "Imported CSV fixture"
        imported[9] = "A note, with \"quotes\"\nand a new line"
        imported[10] = UUID().uuidString
        var invalid = imported
        invalid[1] = "invalid-date"
        let csv = FoodLogCSVDocument.encodeExtended(dataRows: [duplicate, imported, invalid])
        isPreparingCSVImport = true
        csvImportTask = Task { @MainActor in
            defer {
                isPreparingCSVImport = false
                csvImportTask = nil
            }
            importPreview = try? await FoodLogCSVImporter.preview(
                csv, fileName: "fixture.csv", coordinator: coordinator
            )
        }
    }
#endif

    private func eraseAll() {
        do {
            let entriesToErase = Array(entries)
            try FastingStore.detachEntries(entriesToErase, in: context)
            for entry in entriesToErase {
                context.delete(entry)
            }
            try context.save()
        } catch {
            context.rollback()
            importMessage = error.localizedDescription
            return
        }
        do {
            try FoodEntryDraftStore.shared.discardAll()
        } catch {
            importMessage = "Entries were erased, but unfinished drafts could not be cleared: \(error.localizedDescription)"
        }
    }
}

/// Add external libraries and adapted projects here as they are introduced.
private struct FoodLogAboutView: View {
    var body: some View {
        Form {
            Section {
                Text("Adapted from [Dime](https://github.com/rafsoh/dimeApp)'s open-source SwiftUI code and interaction ideas under GPLv3.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dime-source-link")
                Text("Backup archive reading uses [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 0.9.20 under the MIT license.")
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Credits and licenses").foregroundStyle(FoodTheme.secondaryText)
            }
        }
        .formStyle(.grouped)
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(FoodTheme.background)
        .navigationTitle("About Savour")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .font(.body)
    }
}

struct FoodReminderSettingsView: View {
    @StateObject private var reminder = FoodDailyReminder.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                Toggle("Enable notifications", isOn: Binding(
                    get: { reminder.isEnabled },
                    set: { enabled in Task { await reminder.setEnabled(enabled) } }
                ))
                .disabled(reminder.isUpdating)
                .accessibilityIdentifier("notifications-enabled")
            }
            Section {
                ForEach(reminder.times.indices, id: \.self) { index in
                    DatePicker("Reminder \(index + 1)", selection: Binding(
                        get: { date(minutes: reminder.times.indices.contains(index) ? reminder.times[index] : 480) },
                        set: { date in
                            let components = Calendar.current.dateComponents([.hour, .minute], from: date)
                            Task { await reminder.setMinutes((components.hour ?? 8) * 60 + (components.minute ?? 0), at: index) }
                        }
                    ), displayedComponents: .hourAndMinute)
                    .datePickerStyle(.compact)
                    .disabled(reminder.isUpdating)
                    .deleteDisabled(reminder.times.count == 1 || reminder.isUpdating)
                    .accessibilityIdentifier("notifications-time-\(index + 1)")
                }
                .onDelete { offsets in Task { await reminder.removeReminders(at: offsets) } }
                if reminder.times.count < FoodReminderSchedule.maximumCount {
                    Button {
                        Task { await reminder.addReminder() }
                    } label: { Label("Add reminder", systemImage: "plus") }
                    .disabled(reminder.isUpdating)
                    .accessibilityIdentifier("notifications-add-reminder")
                }
            }

            // iOS lists Savour under Notifications only after permission has been
            // requested; before that the notification-settings URL falls back to
            // the system-wide list. Savour's own Settings page is always specific.
            if reminder.permission != .notDetermined {
                Section {
                    Button("Open Savour in Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .accessibilityIdentifier("notifications-open-settings")
                } footer: {
                    Text(reminder.permission == .denied
                         ? "Notifications are disabled for Savour. Turn them on under Notifications in Savour’s settings."
                         : "Change banners, sounds and badges under Notifications in Savour’s settings.")
                        .foregroundStyle(FoodTheme.secondaryText)
                }
            }
            if let message = reminder.errorMessage {
                Section {
                    Text(message).foregroundStyle(FoodTheme.secondaryText)
                        .accessibilityIdentifier("notifications-error")
                }
            }
        }
        .formStyle(.grouped)
        .textCase(nil)
        .scrollContentBackground(.hidden)
        .background(FoodTheme.background)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reminder.refresh() }
    }

    private func date(minutes: Int) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }
}

private struct MealDefaultTimesSettingsView: View {
    @State private var defaultMealTimes = Dictionary(
        uniqueKeysWithValues: MealDefaultTimes.mealTypes.map { ($0, MealDefaultTimes.date(for: $0)) }
    )

    var body: some View {
        Form {
            Section {
                ForEach(MealDefaultTimes.mealTypes, id: \.self) { meal in
                    DatePicker(
                        meal,
                        selection: defaultTimeBinding(for: meal),
                        displayedComponents: .hourAndMinute
                    )
                    .font(.system(.body, design: .rounded).weight(.medium))
                }
            } footer: {
                Text("Applied when you switch to a different meal type.")
            }
        }
        .navigationTitle("Default meal times")
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func defaultTimeBinding(for mealType: String) -> Binding<Date> {
        Binding(
            get: { defaultMealTimes[mealType] ?? MealDefaultTimes.date(for: mealType) },
            set: { newTime in
                defaultMealTimes[mealType] = newTime
                MealDefaultTimes.set(newTime, for: mealType)
            }
        )
    }
}

enum CSVExporter {
    static func makeFile(from entries: [FoodEntry]) -> URL? {
        try? writeFile(rows: rows(for: entries))
    }

    /// Read only committed entries on a private Core Data queue. Neither
    /// encoding nor writing blocks the UI, and export never saves an edit draft.
    static func export(from coordinator: NSPersistentStoreCoordinator,
                       exportedAt: Date = Date(),
                       temporaryDirectory: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        try Task.checkCancellation()
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
        let url = try await context.perform {
            defer { context.reset() }
            if !coordinator.persistentStores.isEmpty,
               coordinator.persistentStores.allSatisfy(supportsQueryGenerations) {
                try context.setQueryGenerationFrom(.current)
            }
            let request = FoodLogCSVImporter.existingEntriesRequest()
            request.fetchBatchSize = 200
            let entries = try context.fetch(request)
            return try writeFile(rows: rows(for: entries), exportedAt: exportedAt,
                                 temporaryDirectory: temporaryDirectory)
        }
        do {
            try Task.checkCancellation()
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Query generations need an on-disk SQLite store. In-memory SQLite stores
    /// at /dev/null raise an uncatchable exception, so they export without one.
    static func supportsQueryGenerations(_ store: NSPersistentStore) -> Bool {
        store.type == NSSQLiteStoreType && store.url?.path != "/dev/null"
    }

    static func fileName(exportedAt: Date, identifier: UUID) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS'Z'"
        // A unique suffix prevents repeated/concurrent exports overwriting a
        // file still being read by the share sheet.
        return "Savour-\(formatter.string(from: exportedAt))-\(identifier.uuidString).csv"
    }

    static func writeFile(rows: [[String]], exportedAt: Date = Date(),
                          temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                          identifier: UUID = UUID()) throws -> URL {
        let csv = FoodLogCSVDocument.encodeExtended(dataRows: rows)
        let url = temporaryDirectory.appendingPathComponent(fileName(exportedAt: exportedAt, identifier: identifier))
        try Data(csv.utf8).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    static func row(for entry: FoodEntry) -> [String] {
        row(for: entry, formatters: FoodLogCSVDateFormatters())
    }

    static func rows(for entries: [FoodEntry]) -> [[String]] {
        let formatters = FoodLogCSVDateFormatters()
        let encoder = JSONEncoder()
        return entries.map { row(for: $0, formatters: formatters, encoder: encoder) }
    }

    static func row(for entry: FoodEntry, formatters: FoodLogCSVDateFormatters,
                    encoder: JSONEncoder = JSONEncoder()) -> [String] {
        let names = entry.companionNames
        let peopleJSON = (try? encoder.encode(names)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return [
            entry.wrappedFood,
            formatters.dateString(entry.wrappedDate),
            formatters.timeString(entry.wrappedDate),
            entry.wrappedMealType,
            entry.wrappedPlace,
            entry.wrappedPlaceCity,
            entry.hasPlaceCoordinates ? String(entry.placeLatitude) : "",
            entry.hasPlaceCoordinates ? String(entry.placeLongitude) : "",
            names.joined(separator: ", "),
            entry.wrappedNote,
            entry.id?.uuidString ?? "",
            peopleJSON,
            String(entry.wrappedDate.timeIntervalSince1970)
        ]
    }

}

private struct FoodLogCSVImportPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isImporting = false
    @State private var errorMessage: String?
    let preview: FoodLogCSVImportPreview
    let onImport: () async throws -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("\(preview.importableCount) to import · \(preview.duplicateCount) duplicates · \(preview.issues.count) errors")
                    Text("Review \(preview.fileName) before adding entries to your journal.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if preview.isLegacyFormat {
                        Text("Older CSV files store people as one text field. Names containing commas may be split into separate people.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !preview.issues.isEmpty {
                    Section("Validation errors · skipped") {
                        ForEach(preview.issues) { issue in
                            Text(issue.message)
                                .foregroundStyle(.red)
                        }
                    }
                }

                if !preview.rows.isEmpty {
                    Section("Entries") {
                        ForEach(preview.rows) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(row.food).font(.headline)
                                    Spacer()
                                    if row.isDuplicate {
                                        Text("Duplicate").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text("Row \(row.rowNumber) · \(row.dateText) · \(row.meal)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !row.place.isEmpty { Text("Place: \(row.place)") }
                                if !row.people.isEmpty { Text("People: \(row.people)") }
                                if !row.note.isEmpty { Text("Note: \(row.note)") }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                Section {
                    Text("CSV exports do not contain photos.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Import preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "Importing…" : "Import \(preview.importableCount)") {
                        guard !isImporting else { return }
                        isImporting = true
                        Task { @MainActor in
                            defer { isImporting = false }
                            do { try await onImport() }
                            catch { errorMessage = error.localizedDescription }
                        }
                    }
                    .disabled(isImporting || preview.importableCount == 0)
                }
            }
            .interactiveDismissDisabled(isImporting)
            .alert("Import failed", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }
}

/// Item-driven presentation ensures the initial sheet always has a ready file.
private struct FoodLogShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.view.accessibilityIdentifier = "export-share-sheet"
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
