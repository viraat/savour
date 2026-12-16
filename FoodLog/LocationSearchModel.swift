import Combine
import CoreLocation
import MapKit

struct LocationSelection: Equatable, Sendable {
    let displayName: String
    let fullAddress: String
    let city: String
    let latitude: Double
    let longitude: Double
}

enum PlaceFormatting {
    static func city(from placemark: MKPlacemark) -> String {
        placemark.locality ?? placemark.subAdministrativeArea ?? placemark.administrativeArea ?? ""
    }

    static func conciseName(place: String, city: String) -> String {
        let trimmedPlace = place.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCity = city.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeName = trimmedPlace
            .split(separator: ",", omittingEmptySubsequences: true)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmedPlace

        guard !trimmedCity.isEmpty,
              placeName.caseInsensitiveCompare(trimmedCity) != .orderedSame
        else { return placeName }
        return "\(placeName), \(trimmedCity)"
    }

    static func fullAddress(placeName: String, addressParts: [String]) -> String {
        var seen = Set<String>()
        let parts = ([placeName] + addressParts).compactMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
        return parts.joined(separator: ", ")
    }

    static func fullAddress(placeName: String, placemark: MKPlacemark) -> String {
        let street = [placemark.subThoroughfare, placemark.thoroughfare]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return fullAddress(
            placeName: placeName,
            addressParts: [
                street,
                placemark.subLocality ?? "",
                placemark.locality ?? "",
                placemark.administrativeArea ?? "",
                placemark.postalCode ?? "",
                placemark.country ?? ""
            ]
        )
    }

    static func isConfidentBackfillMatch(query: String, resultName: String) -> Bool {
        let queryName = query.split(separator: ",", maxSplits: 1).first.map(String.init) ?? query
        let normalizedQuery = normalizedName(queryName)
        let genericLabels: Set<String> = [
            "home", "myhome", "myplace", "work", "office", "school", "gym",
            "restaurant", "cafe", "coffeeshop", "friendshouse", "parentshouse"
        ]
        guard !genericLabels.contains(normalizedQuery) else { return false }
        return normalizedQuery == normalizedName(resultName)
    }

    static func savedPlaceName(
        typedValue: String,
        selectedDisplayName: String?,
        hasCoordinates: Bool
    ) -> String {
        let typed = typedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasCoordinates,
              let selectedDisplayName,
              !selectedDisplayName.isEmpty
        else { return typed }
        return selectedDisplayName
    }

    private static func normalizedName(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }
}

@MainActor
final class LocationSearchModel: NSObject, ObservableObject {
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var isLocating = false
    @Published private(set) var isEnabled = false
    @Published private(set) var message: String?
    @Published private(set) var resolvedSelection: LocationSelection?

    private let completer = MKLocalSearchCompleter()
    private let locationManager = CLLocationManager()
    private var localSearch: MKLocalSearch?
    private var acceptedPlace: String?
    private var waitingForAuthorization = false

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = .pointOfInterest
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    deinit {
        completer.delegate = nil
        completer.cancel()
        localSearch?.cancel()
        locationManager.delegate = nil
        locationManager.stopUpdatingLocation()
    }

    func updateQuery(_ query: String) {
        guard isEnabled else {
            suggestions = []
            completer.cancel()
            return
        }

        if query == acceptedPlace {
            acceptedPlace = nil
            return
        }

        message = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            suggestions = []
            completer.cancel()
            return
        }
        completer.queryFragment = trimmed
    }

    func setEnabled(_ enabled: Bool, query: String) {
        isEnabled = enabled
        message = nil

        if enabled {
            updateQuery(query)
        } else {
            waitingForAuthorization = false
            isLocating = false
            suggestions = []
            stop()
        }
    }

    func select(_ completion: MKLocalSearchCompletion) -> String {
        let temporaryName = completion.title.trimmingCharacters(in: .whitespacesAndNewlines)
        acceptedPlace = temporaryName
        suggestions = []
        completer.cancel()
        localSearch?.cancel()
        message = nil

        let search = MKLocalSearch(request: MKLocalSearch.Request(completion: completion))
        localSearch = search
        search.start { [weak self, weak search] response, error in
            let selection: LocationSelection?
            if error == nil, let item = response?.mapItems.first {
                let city = PlaceFormatting.city(from: item.placemark)
                let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName = (name?.isEmpty == false) ? name! : temporaryName
                selection = LocationSelection(
                    displayName: PlaceFormatting.conciseName(place: resolvedName, city: city),
                    fullAddress: PlaceFormatting.fullAddress(placeName: resolvedName, placemark: item.placemark),
                    city: city,
                    latitude: item.placemark.coordinate.latitude,
                    longitude: item.placemark.coordinate.longitude
                )
            } else {
                selection = nil
            }
            Task { @MainActor [weak self, weak search] in
                guard let self, self.localSearch === search else { return }
                self.localSearch = nil

                guard let selection else {
                    self.message = "More details for this place could not be loaded."
                    return
                }

                self.acceptedPlace = selection.fullAddress
                self.resolvedSelection = selection
            }
        }

        return temporaryName
    }

    func requestNearbyRegion() {
        guard isEnabled else { return }
        message = nil
        waitingForAuthorization = true

#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--simulate-location-denied") {
            waitingForAuthorization = false
            message = "Location access is disabled in Settings. Search still works."
            return
        }
#endif

        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            requestLocation()
        case .denied:
            waitingForAuthorization = false
            message = "Location access is disabled in Settings. Search still works."
        case .restricted:
            waitingForAuthorization = false
            message = "Location access is unavailable. Search still works."
        @unknown default:
            waitingForAuthorization = false
            message = "Location access is unavailable. Search still works."
        }
    }

    func stop() {
        completer.cancel()
        localSearch?.cancel()
        localSearch = nil
        locationManager.stopUpdatingLocation()
    }

    private func requestLocation() {
        isLocating = true
        locationManager.requestLocation()
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        guard waitingForAuthorization else { return }
        switch status {
        case .authorizedAlways, .authorizedWhenInUse:
            requestLocation()
        case .denied:
            waitingForAuthorization = false
            message = "Location access is disabled in Settings. Search still works."
        case .restricted:
            waitingForAuthorization = false
            message = "Location access is unavailable. Search still works."
        case .notDetermined:
            break
        @unknown default:
            waitingForAuthorization = false
        }
    }

    private func handleLocationUpdate(_ location: CLLocation?) {
        waitingForAuthorization = false
        isLocating = false
        guard isEnabled, let location else { return }
        completer.region = MKCoordinateRegion(
            center: location.coordinate,
            latitudinalMeters: 20_000,
            longitudinalMeters: 20_000
        )
    }

    private func handleLocationFailure() {
        waitingForAuthorization = false
        isLocating = false
        guard isEnabled else { return }
        message = "Nearby results are unavailable. Search still works."
    }
}

extension LocationSearchModel: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = Array(completer.results.prefix(5))
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.suggestions = self.isEnabled ? results : []
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.suggestions = []
        }
    }
}

extension LocationSearchModel: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.handleAuthorizationChange(status)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor [weak self] in
            self?.handleLocationUpdate(latest)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleLocationFailure()
        }
    }
}
