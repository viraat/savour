import Combine
import Contacts
import UIKit

@MainActor
final class ContactsSearchModel: ObservableObject {
    @Published private(set) var suggestions: [String] = []
    @Published private(set) var photoDataByName: [String: Data] = [:]
    @Published private(set) var photoImagesByName: [String: UIImage] = [:]
    @Published private(set) var isEnabled = false
    @Published private(set) var isLoading = false
    @Published private(set) var message: String?
    @Published private(set) var authorizationStatus: CNAuthorizationStatus

    private let store = CNContactStore()
    private let includesImages: Bool
    private var names: [String] = []
    private var pendingQuery = ""
    private var requestedPhotoNames = Set<String>()
    private var loadedPhotoNames = Set<String>()
    private var hasLoadedAllContacts = false
    private var loadTask: Task<Void, Never>?

    init(includesImages: Bool = false) {
        self.includesImages = includesImages
        authorizationStatus = Self.currentAuthorizationStatus()
    }

    deinit {
        loadTask?.cancel()
    }

    var canRequestAccess: Bool {
        authorizationStatus == .notDetermined
    }

    func loadIfAuthorized(for targetNames: [String]? = nil) {
        if let targetNames {
            requestedPhotoNames.formUnion(Self.normalizedNameKeys(targetNames))
        }
        authorizationStatus = Self.currentAuthorizationStatus()
        guard hasAccess(authorizationStatus) else { return }
        isEnabled = true
        loadContactsIfNeeded(filterToRequestedPhotos: targetNames != nil)
    }

    func photoData(for name: String) -> Data? {
        photoDataByName[name.lowercased()]
    }

    func photoImage(for name: String) -> UIImage? {
        photoImagesByName[name.lowercased()]
    }

    func setEnabled(_ enabled: Bool, query: String, targetNames: [String]? = nil) {
        if let targetNames {
            requestedPhotoNames.formUnion(Self.normalizedNameKeys(targetNames))
        }
        isEnabled = enabled
        message = nil
        pendingQuery = query

        guard enabled else {
            suggestions = []
            return
        }

        let authorization = Self.currentAuthorizationStatus()
        authorizationStatus = authorization
        if hasAccess(authorization) {
            loadContactsIfNeeded(filterToRequestedPhotos: targetNames != nil)
        } else if authorization == .notDetermined {
            requestAccess(filterToRequestedPhotos: targetNames != nil)
        } else {
            isEnabled = false
            message = "Contact access is disabled in Settings."
        }
    }

    func updateQuery(_ query: String) {
        pendingQuery = query
        guard isEnabled else {
            suggestions = []
            return
        }

        let fragment = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fragment.isEmpty else {
            suggestions = []
            return
        }

        suggestions = names.filter {
            $0.localizedCaseInsensitiveContains(fragment)
        }.prefix(5).map { $0 }
    }

    private func requestAccess(filterToRequestedPhotos: Bool) {
        isLoading = true
        let store = self.store
        store.requestAccess(for: .contacts) { [weak self] _, error in
            let authorization = CNContactStore.authorizationStatus(for: .contacts)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLoading = false
                self.authorizationStatus = authorization
                guard error == nil, self.hasAccess(authorization) else {
                    self.isEnabled = false
                    self.message = "Contact access was not granted."
                    return
                }
                self.loadContactsIfNeeded(filterToRequestedPhotos: filterToRequestedPhotos)
            }
        }
    }

    private func loadContactsIfNeeded(filterToRequestedPhotos: Bool) {
        if includesImages && filterToRequestedPhotos {
            loadPhotosForRequestedNamesIfNeeded()
            return
        }

        guard !hasLoadedAllContacts, !isLoading else {
            updateQuery(pendingQuery)
            return
        }

        isLoading = true
        let store = self.store
        let includesImages = self.includesImages
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<([String], [String: Data], [String: UIImage]), Error> in
                do {
                    var fetchedNames: [String] = []
                    var fetchedPhotos: [String: Data] = [:]
                    var fetchedImages: [String: UIImage] = [:]
                    let nameDescriptor = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
                    var keysToFetch: [CNKeyDescriptor] = [nameDescriptor]
                    if includesImages {
                        keysToFetch.append(CNContactThumbnailImageDataKey as CNKeyDescriptor)
                    }
                    let request = CNContactFetchRequest(keysToFetch: keysToFetch)
                    request.unifyResults = true

                    try store.enumerateContacts(with: request) { contact, stop in
                        if Task.isCancelled {
                            stop.pointee = true
                            return
                        }
                        if let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty {
                            fetchedNames.append(name)
                            if includesImages, let photoData = contact.thumbnailImageData {
                                let key = name.lowercased()
                                fetchedPhotos[key] = photoData
                                if let image = UIImage(data: photoData) {
                                    fetchedImages[key] = image
                                }
                            }
                        }
                    }
                    let uniqueNames = Dictionary(grouping: fetchedNames, by: { $0.lowercased() })
                        .compactMap { $0.value.first }
                        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                    return .success((uniqueNames, fetchedPhotos, fetchedImages))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self, !Task.isCancelled else { return }
            self.loadTask = nil
            self.isLoading = false
            switch result {
            case let .success((uniqueNames, fetchedPhotos, fetchedImages)):
                self.names = uniqueNames
                self.photoDataByName = fetchedPhotos
                self.photoImagesByName = fetchedImages
                self.hasLoadedAllContacts = true
                self.updateQuery(self.pendingQuery)
            case .failure:
                self.isEnabled = false
                self.message = "Contacts could not be loaded."
            }
        }
    }

    private func loadPhotosForRequestedNamesIfNeeded() {
        let missing = requestedPhotoNames.subtracting(loadedPhotoNames)
        guard !missing.isEmpty, !isLoading else { return }

        isLoading = true
        let store = self.store
        let targetKeys = missing
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<([String: Data], [String: UIImage]), Error> in
                do {
                    let nameDescriptor = CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
                    let scanRequest = CNContactFetchRequest(keysToFetch: [
                        nameDescriptor,
                        CNContactIdentifierKey as CNKeyDescriptor
                    ])
                    scanRequest.unifyResults = true

                    var matchingIdentifiers: [String] = []
                    try store.enumerateContacts(with: scanRequest) { contact, stop in
                        if Task.isCancelled {
                            stop.pointee = true
                            return
                        }
                        if let name = CNContactFormatter.string(from: contact, style: .fullName),
                           !name.isEmpty,
                           targetKeys.contains(name.lowercased()) {
                            matchingIdentifiers.append(contact.identifier)
                        }
                    }

                    guard !Task.isCancelled, !matchingIdentifiers.isEmpty else {
                        return .success(([:], [:]))
                    }

                    var fetchedPhotos: [String: Data] = [:]
                    var fetchedImages: [String: UIImage] = [:]
                    let predicate = CNContact.predicateForContacts(withIdentifiers: matchingIdentifiers)
                    let matchedContacts = try store.unifiedContacts(
                        matching: predicate,
                        keysToFetch: [nameDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
                    )
                    for contact in matchedContacts {
                        if Task.isCancelled { break }
                        guard let name = CNContactFormatter.string(from: contact, style: .fullName),
                              !name.isEmpty,
                              let photoData = contact.thumbnailImageData else { continue }
                        let key = name.lowercased()
                        fetchedPhotos[key] = photoData
                        if let image = UIImage(data: photoData) {
                            fetchedImages[key] = image
                        }
                    }
                    return .success((fetchedPhotos, fetchedImages))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self, !Task.isCancelled else { return }
            self.loadTask = nil
            self.isLoading = false
            switch result {
            case let .success((fetchedPhotos, fetchedImages)):
                self.loadedPhotoNames.formUnion(targetKeys)
                for (key, data) in fetchedPhotos {
                    self.photoDataByName[key] = data
                }
                for (key, image) in fetchedImages {
                    self.photoImagesByName[key] = image
                }
                if !self.requestedPhotoNames.subtracting(self.loadedPhotoNames).isEmpty {
                    self.loadPhotosForRequestedNamesIfNeeded()
                }
            case .failure:
                self.isEnabled = false
                self.message = "Contacts could not be loaded."
            }
        }
    }

    private static func normalizedNameKeys(_ names: [String]) -> Set<String> {
        Set(names.compactMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : trimmed
        })
    }

    private func hasAccess(_ authorization: CNAuthorizationStatus) -> Bool {
        if authorization == .authorized { return true }
        if #available(iOS 18.0, *), authorization == .limited { return true }
        return false
    }

    private static func currentAuthorizationStatus() -> CNAuthorizationStatus {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--simulate-contacts-denied") {
            return .denied
        }
#endif
        return CNContactStore.authorizationStatus(for: .contacts)
    }
}
