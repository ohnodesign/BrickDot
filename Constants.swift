// Constants.swift
import Foundation

enum Constants {
    // Generic starter set for new installs. Users add their own in
    // Settings; existing users keep the list saved under servicesKey.
    private static let defaultServices: [String] = [
        "DESIGN",
        "PHOTO",
        "SALES"
    ]

    private static let servicesKey = "user.services"

    static var services: [String] {
        get {
            if let saved = UserDefaults.standard.stringArray(forKey: servicesKey) {
                return saved
            }
            UserDefaults.standard.set(defaultServices, forKey: servicesKey)
            return defaultServices
        }
        set {
            UserDefaults.standard.set(newValue, forKey: servicesKey)
            ServiceListSync.push()
        }
    }

    /// True once the user has changed the service list from the defaults.
    static var servicesCustomized: Bool {
        guard let saved = UserDefaults.standard.stringArray(forKey: servicesKey) else { return false }
        return saved != defaultServices
    }

    /// Whether `list` is just the starter set, which iCloud should not merge in.
    static func isDefaultServiceList(_ list: [String]) -> Bool { list == defaultServices }

    static let defaultRate: Double = 125

    // MARK: Billing date default per service
    //
    // Photography bills on the shoot date even when galleries and video take
    // weeks; a brochure bills only once it's finished. Services listed here
    // default new entries to "bill on completion" — the entry can still be
    // flipped either way. Stored by name, compared case-insensitively.
    private static let completionServicesKey = "user.services.billOnCompletion"

    static var completionServices: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: completionServicesKey) ?? []) }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: completionServicesKey)
            ServiceListSync.push()
        }
    }

    static func billsOnCompletion(_ service: String) -> Bool {
        completionServices.contains { $0.caseInsensitiveCompare(service) == .orderedSame }
    }
}

// MARK: - iCloud sync of the service list

extension Notification.Name {
    /// Posted on the main queue when another device's service list arrives.
    static let servicesDidChange = Notification.Name("servicesDidChange")
}

/// Keeps the service list and the bill-on-completion defaults the same on every
/// device, through iCloud key-value storage.
///
/// Both lived only in UserDefaults, which never leaves the device, so the iPhone
/// kept five services while the Mac had the full list. UserDefaults stays the
/// local copy every reader uses; this mirrors it to iCloud under the same keys.
///
/// Until a device has received another device's list once, anything arriving is
/// merged with its own (union, case-insensitive) rather than replacing it, so
/// the first sync never drops services from either side. After that, iCloud's
/// copy replaces the local one, which is what lets a deletion propagate.
/// "Seen" is only set from an external-change notification: reading back this
/// device's own earlier write must not count.
enum ServiceListSync {
    private static let store = NSUbiquitousKeyValueStore.default
    private static let servicesKey = "user.services"
    private static let completionKey = "user.services.billOnCompletion"
    private static let seenRemoteKey = "user.services.icloudSeenRemote"
    private static var observer: NSObjectProtocol?

    /// Call once at launch. Merges with whatever iCloud already has, then
    /// listens for changes from other devices.
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            queue: .main
        ) { _ in
            pull(fromOtherDevice: true)
        }
        store.synchronize()
        pull(fromOtherDevice: false)
    }

    /// Mirrors the local lists to iCloud. Called by the `Constants` setters.
    static func push() {
        let defaults = UserDefaults.standard
        if let services = defaults.stringArray(forKey: servicesKey) {
            store.set(services, forKey: servicesKey)
        }
        store.set(defaults.stringArray(forKey: completionKey) ?? [], forKey: completionKey)
        store.synchronize()
    }

    private static func pull(fromOtherDevice: Bool) {
        let defaults = UserDefaults.standard
        let localServices = defaults.stringArray(forKey: servicesKey)
        let localCompletion = defaults.stringArray(forKey: completionKey) ?? []

        guard let remoteServices = store.array(forKey: servicesKey) as? [String] else {
            // Nothing in iCloud yet, or not delivered yet: offer ours.
            if localServices != nil { push() }
            return
        }
        let remoteCompletion = store.array(forKey: completionKey) as? [String] ?? []

        let services: [String]
        let completion: [String]
        if defaults.bool(forKey: seenRemoteKey) {
            services = remoteServices
            completion = remoteCompletion
        } else {
            // A fresh install's starter set shouldn't be merged into a real list.
            let local = localServices.map { Constants.isDefaultServiceList($0) ? [] : $0 } ?? []
            services = union(remoteServices, local)
            completion = union(remoteCompletion, localCompletion)
            if fromOtherDevice { defaults.set(true, forKey: seenRemoteKey) }
        }

        defaults.set(services, forKey: servicesKey)
        defaults.set(completion.sorted(), forKey: completionKey)
        if services != remoteServices || Set(completion) != Set(remoteCompletion) {
            push()
        }
        NotificationCenter.default.post(name: .servicesDidChange, object: nil)
    }

    /// `first` in order, then anything in `second` it lacks (ignoring case).
    private static func union(_ first: [String], _ second: [String]) -> [String] {
        var result = first
        for item in second where !result.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
            result.append(item)
        }
        return result
    }
}
