import AppKit
import Foundation
import Network
import Observation
import Synchronization

private typealias ShareStatusEntry = (
    link: NetworkLink?,
    preferred: NetworkLink?,
    probe: VolumeProbe,
    /// A wired interface the host also answers over, when the route does not
    /// prefer it. Nil unless the cable probe ran and succeeded.
    cableReachable: NetworkLink?
)

private actor MountOperationRunner {
    func mount(_ mounter: ShareMounting, share: ShareConfiguration, password: String) throws {
        try mounter.mount(share, password: password)
    }

    func unmount(_ mounter: ShareMounting, share: ShareConfiguration, at mountPoint: String, forcing: Bool = true) throws {
        try mounter.unmount(share, at: mountPoint, forcing: forcing)
    }
}

enum ShareRuntimeState: Equatable {
    case disabled
    case unmounted
    case waitingForNetwork
    case mounting
    case mounted
    case unmounting
    case failed(String)

    var label: String {
        switch self {
        case .disabled: return "Disabled"
        case .unmounted: return "Unmounted"
        case .waitingForNetwork: return "Waiting for network"
        case .mounting: return "Mounting"
        case .mounted: return "Mounted"
        case .unmounting: return "Unmounting"
        case .failed: return "Error"
        }
    }

    var symbolName: String {
        switch self {
        case .disabled: return "pause.circle"
        case .unmounted: return "externaldrive.badge.minus"
        case .waitingForNetwork: return "network"
        case .mounting: return "arrow.triangle.2.circlepath"
        case .mounted: return "externaldrive.fill.badge.checkmark"
        case .unmounting: return "eject"
        case .failed: return "externaldrive.badge.exclamationmark"
        }
    }
}

@MainActor
@Observable
final class SMBShareManager: NSObject {
    private(set) var shares: [ShareConfiguration] = []
    private(set) var states: [UUID: ShareRuntimeState] = [:]
    private(set) var restoresFavoritesByDefault = true
    /// The interface each mounted share's SMB session actually uses.
    private(set) var links: [UUID: NetworkLink] = [:]
    /// The interface a new connection to each share's host would take.
    private(set) var preferredLinks: [UUID: NetworkLink] = [:]
    private(set) var usages: [UUID: VolumeUsage] = [:]
    /// Which shares stopped answering, and for how many probes in a row.
    private(set) var health = ShareHealth()
    /// Session traffic per host key while the menu panel samples it.
    private(set) var traffic: [String: TrafficRate] = [:]
    /// False while the system reports no usable network path. Probes and
    /// repairs pause then, because neither can succeed and a repair would
    /// unmount a share that only waits for the link to return.
    private(set) var isNetworkAvailable = true

    @ObservationIgnored private let credentialStore: CredentialStoring
    @ObservationIgnored private let endpointChecker: EndpointChecking
    @ObservationIgnored private let mounter: ShareMounting
    @ObservationIgnored private let finderSidebarRepairer: FinderSidebarRepairing
    @ObservationIgnored private let linkResolver: NetworkLinkResolving
    @ObservationIgnored private let sessionSampler = SMBSessionSampler()
    @ObservationIgnored private let defaults: UserDefaults
    private let saveKey = "shareBeaconShares"
    private let favoriteKey = "shareBeaconRestoresFavorites"
    private let retryInterval: TimeInterval = 60
    private let reachabilityTimeout: TimeInterval = 120
    /// Path changes arrive in bursts. One check a few seconds after the last
    /// change is enough.
    private let networkChangeDebounce: TimeInterval = 3
    @ObservationIgnored private let wakePolicy = WakePolicy()
    @ObservationIgnored private let statusPolicy = StatusRefreshPolicy()

    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var operations: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var adoptedMountPoints: [UUID: String] = [:]
    /// Shares whose host also answers over a cable the route does not prefer.
    /// Remembered only so the hint is logged once per change.
    @ObservationIgnored private var cableReachableLinks: [UUID: NetworkLink] = [:]
    @ObservationIgnored private var manuallyUnmounted: Set<UUID> = []
    /// Mounts started by `repair`. They keep the repair cooldown; a mount the
    /// user asks for clears it.
    @ObservationIgnored private var repairMounts: Set<UUID> = []
    @ObservationIgnored private var isSleeping = false
    @ObservationIgnored private let operationRunner = MountOperationRunner()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var deferredStatusTask: Task<Void, Never>?
    @ObservationIgnored private var lastStatusRefresh = Date.distantPast
    @ObservationIgnored private var networkCheckTask: Task<Void, Never>?
    @ObservationIgnored private var lastNetworkChange = Date.distantPast
    @ObservationIgnored private var trafficTask: Task<Void, Never>?
    @ObservationIgnored private var trafficSamplers = 0
    @ObservationIgnored private var panelRefreshTask: Task<Void, Never>?

    init(
        credentialStore: CredentialStoring = KeychainCredentialStore.shared,
        endpointChecker: EndpointChecking = SMBEndpointChecker(),
        mounter: ShareMounting = NetFSShareMounter(),
        finderSidebarRepairer: FinderSidebarRepairing = FinderSidebarRepairer(),
        linkResolver: NetworkLinkResolving = SystemNetworkLinkResolver(),
        defaults: UserDefaults = .standard
    ) {
        self.credentialStore = credentialStore
        self.endpointChecker = endpointChecker
        self.mounter = mounter
        self.finderSidebarRepairer = finderSidebarRepairer
        self.linkResolver = linkResolver
        self.defaults = defaults
        super.init()
        restoresFavoritesByDefault = defaults.object(forKey: favoriteKey) as? Bool ?? true
        loadShares()
        refreshMountStates()
        startMonitoring()
        appendLog("ShareBeacon started.")
    }

    deinit {
        networkMonitor?.cancel()
        retryTask?.cancel()
        wakeTask?.cancel()
        statusTask?.cancel()
        deferredStatusTask?.cancel()
        networkCheckTask?.cancel()
        trafficTask?.cancel()
        operations.values.forEach { $0.cancel() }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func state(for share: ShareConfiguration) -> ShareRuntimeState {
        states[share.id] ?? (share.isEnabled ? .unmounted : .disabled)
    }

    /// The interface a mounted share is routed through, when it is known.
    func link(for share: ShareConfiguration) -> NetworkLink? {
        state(for: share) == .mounted ? links[share.id] : nil
    }

    /// Whether a cable reaches the share's host while its session still runs
    /// over another link, so a remount would move it to the cable.
    func canMoveToCable(_ share: ShareConfiguration) -> Bool {
        guard let preferred = state(for: share) == .mounted ? preferredLinks[share.id] : nil,
              let current = link(for: share)
        else { return false }
        return preferred.kind == .wired && current.kind != .wired
    }

    func usage(for share: ShareConfiguration) -> VolumeUsage? {
        state(for: share) == .mounted ? usages[share.id] : nil
    }

    func isUnresponsive(_ share: ShareConfiguration) -> Bool {
        state(for: share) == .mounted && health.isUnresponsive(share.id)
    }

    func traffic(forHost host: String) -> TrafficRate? {
        traffic[HostTraffic.hostKey(host)]
    }

    /// Whether a mounted share runs over a link other than the one it expects.
    func isOnUnexpectedLink(_ share: ShareConfiguration) -> Bool {
        !share.linkExpectation.isSatisfied(by: link(for: share))
    }

    func passwordExists(for share: ShareConfiguration) -> Bool {
        credentialStore.hasPassword(for: share)
    }

    func saveShare(_ share: ShareConfiguration, password: String?) throws {
        let existing = shares.first { $0.id == share.id }
        var updated = shares
        if let index = updated.firstIndex(where: { $0.id == share.id }) {
            updated[index] = share
        } else {
            updated.append(share)
        }
        try ShareConfiguration.validate(updated)

        if let password, !password.isEmpty {
            try credentialStore.save(password: password, for: share)
        }

        shares = updated.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        saveShares()
        states[share.id] = share.isEnabled ? .unmounted : .disabled
        appendLog("Saved configuration for \(share.name).")

        let needsReconciliation = existing.map {
            $0.mountIdentity != share.mountIdentity ||
            (password?.isEmpty == false) ||
            ($0.isEnabled && !share.isEnabled) ||
            ($0.autoMount && !share.autoMount)
        } ?? false

        if needsReconciliation,
           let existing,
           MountTable.current().mountPoint(host: existing.host, share: existing.shareName) != nil {
            unmount(existing, thenMount: share.isEnabled && share.autoMount ? share : nil)
        } else if share.isEnabled && share.autoMount {
            mount(share)
        }
    }

    func removeShare(_ share: ShareConfiguration, removeCredential: Bool = true) {
        operations[share.id]?.cancel()
        operations[share.id] = nil
        adoptedMountPoints[share.id] = nil
        if removeCredential,
           !shares.contains(where: {
               $0.id != share.id && $0.credentialAccount == share.credentialAccount
           }) {
            try? credentialStore.deletePassword(for: share)
        }
        if MountTable.current().mountPoint(host: share.host, share: share.shareName) != nil {
            unmount(share)
        }
        shares.removeAll { $0.id == share.id }
        states[share.id] = nil
        cableReachableLinks[share.id] = nil
        saveShares()
        appendLog("Removed \(share.name).")
    }

    func setEnabled(_ enabled: Bool, for share: ShareConfiguration) {
        guard var updated = shares.first(where: { $0.id == share.id }) else { return }
        updated.isEnabled = enabled
        try? saveShare(updated, password: nil)
    }

    func setAutoMount(_ autoMount: Bool, for share: ShareConfiguration) {
        guard var updated = shares.first(where: { $0.id == share.id }) else { return }
        updated.autoMount = autoMount
        try? saveShare(updated, password: nil)
    }

    func sharedCredentials(forHost host: String) -> [SharedCredential] {
        credentialStore.sharedCredentials(forHost: host)
    }

    func updateSharedCredential(_ credential: SharedCredential, password: String) throws {
        try credentialStore.saveSharedCredential(credential, password: password)
        appendLog("Updated shared credential for \(credential.username)@\(credential.host).")
    }

    func deleteSharedCredential(_ credential: SharedCredential) throws {
        try credentialStore.deleteSharedCredential(credential)
        appendLog("Deleted shared credential for \(credential.username)@\(credential.host).")
    }

    func mountAutoMountingShares() {
        refreshMountStates()
        guard syncNetworkAvailability() else { return }
        for share in sharesWaitingForAutoMount {
            mount(share)
        }
        refreshStatus()
    }

    /// Looks at every mounted share off the main actor: the link its session
    /// uses, the link a new connection would take, its free space and whether
    /// it still answers. A share that stops answering is repaired after
    /// `RepairPolicy` has seen enough misses in a row.
    ///
    /// Automatic calls are throttled, because the panel asks every ten
    /// seconds while a mount or a path change can ask at any time, and every
    /// probe is a call into the SMB client. A call that arrives too early is
    /// deferred instead of dropped, so the data still arrives.
    func refreshStatus(force: Bool = false) {
        guard !force else {
            startStatusRefresh()
            return
        }
        guard statusTask == nil else {
            scheduleStatusRefresh(after: 0.5)
            return
        }
        if let delay = statusPolicy.delay(lastRefresh: lastStatusRefresh, now: Date()) {
            scheduleStatusRefresh(after: max(delay, 0.5))
            return
        }
        startStatusRefresh()
    }

    private func scheduleStatusRefresh(after delay: TimeInterval) {
        guard deferredStatusTask == nil else { return }
        deferredStatusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.deferredStatusTask = nil
            self.refreshStatus()
        }
    }

    private func startStatusRefresh() {
        guard statusTask == nil else {
            scheduleStatusRefresh(after: 0.5)
            return
        }
        guard isNetworkAvailable, !isSleeping else { return }
        lastStatusRefresh = Date()
        let targets = shares
            .filter { state(for: $0) == .mounted }
            .map { (id: $0.id, host: $0.host, path: mountPath(for: $0)) }
        let resolver = linkResolver
        let sampler = sessionSampler
        statusTask = Task { [weak self] in
            let report = await Task.detached {
                let sessions = await sampler
                    .sample(maxAge: .seconds(3), timeout: 5)
                    .sessions
                let byPath = Dictionary(
                    sessions.map { (URL(fileURLWithPath: $0.mountPath).standardizedFileURL.path, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                // Resolving a link is cheap but talks to the system, so it
                // stays on this thread. The probes are what can block.
                var routes: [UUID: (link: NetworkLink?, preferred: NetworkLink?)] = [:]
                for target in targets {
                    let preferred = resolver.link(toHost: target.host)
                    let channel = byPath[target.path]?.activeChannel
                    let link = channel?.clientInterface.flatMap(resolver.link(forInterface:))
                        ?? channel.flatMap { resolver.link(toHost: $0.serverAddress) }
                        ?? preferred
                    routes[target.id] = (link, preferred)
                }
                let resolvedRoutes = routes
                let wiredInterfaces = resolver.wiredIPv4Interfaces()
                // Probes block for up to the timeout each. Run them together,
                // so one hung share does not delay the health of the others.
                let collected = Mutex<[UUID: ShareStatusEntry]>([:])
                DispatchQueue.concurrentPerform(iterations: targets.count) { index in
                    let target = targets[index]
                    let probe = VolumeProber.probe(path: target.path)
                    let route = resolvedRoutes[target.id]
                    var cableReachable: NetworkLink?
                    if CableReachability.shouldProbe(link: route?.link, preferred: route?.preferred),
                       let sessionLink = route?.link {
                        // The route prefers something else, but the host might
                        // still answer over a cable. Ask on that interface.
                        for candidate in wiredInterfaces where candidate.interfaceName != sessionLink.interfaceName {
                            if resolver.canReach(
                                host: target.host,
                                port: 445,
                                fromIPv4Address: candidate.ipv4Address,
                                timeout: 1.5
                            ) {
                                cableReachable = resolver.link(forInterface: candidate.interfaceName)
                                break
                            }
                        }
                    }
                    collected.withLock {
                        $0[target.id] = (route?.link, route?.preferred, probe, cableReachable)
                    }
                }
                return collected.withLock { $0 }
            }.value

            guard let self else { return }
            statusTask = nil
            apply(report)
        }
    }

    private func apply(_ report: [UUID: ShareStatusEntry]) {
        let now = Date()
        var stale: [ShareConfiguration] = []
        for share in shares {
            guard let entry = report[share.id] else { continue }
            let old = links[share.id]
            if let new = entry.link, old?.interfaceName != new.interfaceName {
                if !share.linkExpectation.isSatisfied(by: new) {
                    appendLog("\(share.name) is routed over \(new.label) (\(new.interfaceName)), not a wired link.", level: .warning)
                } else if old != nil {
                    appendLog("\(share.name) is now routed over \(new.label) (\(new.interfaceName)).")
                }
            }
            let couldMove = canMoveToCable(share)
            links[share.id] = entry.link
            preferredLinks[share.id] = entry.preferred
            if !couldMove && canMoveToCable(share) {
                appendLog("A cable reaches \(share.host), but \(share.name) still runs over \(entry.link?.label ?? "another link"); remount to move it.")
            }
            let wasCableReachable = cableReachableLinks[share.id]
            cableReachableLinks[share.id] = entry.cableReachable
            if wasCableReachable == nil, let cable = entry.cableReachable {
                appendLog("\(share.name) runs over \(entry.link?.label ?? "another link"), but \(share.host) is also reachable via \(cable.interfaceName) (\(cable.label)).")
            }

            switch entry.probe {
            case .usage(let usage):
                usages[share.id] = usage
                let change = health.record(
                    entry.probe,
                    for: share.id,
                    now: now,
                    isEnabled: share.isEnabled,
                    autoMount: share.autoMount
                )
                if change.recovered {
                    appendLog("\(share.name) is responding again.")
                }
            case .busy:
                // A probe already runs for this share. That says nothing about
                // its health, so the streak stays where it is.
                break
            case .unresponsive, .unavailable:
                if entry.probe == .unavailable {
                    usages[share.id] = nil
                }
                let change = health.record(
                    entry.probe,
                    for: share.id,
                    now: now,
                    isEnabled: share.isEnabled,
                    autoMount: share.autoMount
                )
                if change.becameUnresponsive {
                    appendLog("\(share.name) is not responding.", level: .warning)
                }
                if change.shouldRepair {
                    stale.append(share)
                }
            }
        }
        for share in stale {
            repair(share)
        }
    }

    /// Unmounts a share and mounts it again, which also moves its session to
    /// whatever link the routing table prefers now.
    func remount(_ share: ShareConfiguration) {
        guard state(for: share) == .mounted else {
            mount(share, explicit: true)
            return
        }
        manuallyUnmounted.remove(share.id)
        health.clear(share.id)
        health.resetCooldown(share.id)
        appendLog("Remounting \(share.name).")
        unmount(share, thenMount: share, evenWithoutAutoMount: true)
    }

    /// Gives a share that stopped answering a fresh session without forcing
    /// anything out from under a running copy. When the volume is busy the
    /// unmount fails, which is the answer we want: leave it alone and keep
    /// showing it as not responding.
    private func repair(_ share: ShareConfiguration) {
        guard state(for: share) == .mounted, operations[share.id] == nil else { return }
        guard isNetworkAvailable else { return }
        operations[share.id] = Task { [weak self] in
            guard let self else { return }
            // An unreachable server cannot be helped by a reconnect. Leaving
            // the share mounted avoids the "connection lost" alert and lets
            // it recover on its own when the link returns.
            guard await endpointChecker.isReachable(
                host: share.host,
                port: 445,
                timeout: 2
            ) else {
                operations[share.id] = nil
                health.pauseRepairs(share.id, for: 60)
                appendLog(
                    "\(share.name) is not responding and \(share.host):445 is unreachable; leaving it mounted.",
                    level: .warning
                )
                return
            }
            guard isNetworkAvailable else {
                operations[share.id] = nil
                return
            }
            // The old probe no longer speaks for the share: a fresh session is
            // about to replace it, and a probe that missed its deadline must
            // not keep counting against the new one.
            VolumeProber.clearStuck(path: mountPath(for: share))
            health.noteRepair(
                share.id,
                now: Date(),
                cooldown: health.policy.repairCooldown
            )
            states[share.id] = .unmounting
            do {
                try await operationRunner.unmount(
                    mounter,
                    share: share,
                    at: adoptedMountPoints[share.id] ?? share.normalizedMountPoint,
                    forcing: false
                )
                adoptedMountPoints[share.id] = nil
                operations[share.id] = nil
                appendLog("Unmounted \(share.name) after it stopped responding.", level: .warning)
                guard let current = shares.first(where: { $0.id == share.id }) else {
                    states[share.id] = nil
                    return
                }
                states[share.id] = current.isEnabled ? .unmounted : .disabled
                repairMounts.insert(share.id)
                mount(current, explicit: true)
                repairMounts.remove(share.id)
            } catch {
                operations[share.id] = nil
                states[share.id] = .mounted
                // A busy volume means a copy is running. Keep the longer
                // pause and mark the share unresponsive again, so the panel
                // does not claim it recovered just because unmounting failed.
                health.noteRepair(
                    share.id,
                    now: Date(),
                    cooldown: health.policy.busyCooldown
                )
                _ = health.record(
                    .unresponsive,
                    for: share.id,
                    isEnabled: share.isEnabled,
                    autoMount: share.autoMount
                )
                appendLog("\(share.name) is busy; left it mounted.", level: .warning)
            }
        }
    }

    func mountAll(onHost host: String) {
        for share in shares(onHost: host) where share.isEnabled && state(for: share) != .mounted {
            mount(share, explicit: true)
        }
    }

    func unmountAll(onHost host: String) {
        for share in shares(onHost: host) where state(for: share) == .mounted {
            unmount(share)
        }
    }

    private func shares(onHost host: String) -> [ShareConfiguration] {
        let key = HostTraffic.hostKey(host)
        return shares.filter { HostTraffic.hostKey($0.host) == key }
    }

    // MARK: Panel

    /// Keeps the panel honest while it is open: re-reads the mount table, so a
    /// share mounted in Finder shows up, and probes the mounted shares again
    /// instead of waiting for the one-minute background cycle.
    func startPanelRefresh() {
        guard panelRefreshTask == nil else { return }
        refreshMountStates()
        refreshStatus(force: true)
        panelRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                self.refreshMountStates()
                self.refreshStatus()
            }
        }
    }

    func stopPanelRefresh() {
        panelRefreshTask?.cancel()
        panelRefreshTask = nil
    }

    // MARK: Traffic

    /// Samples session traffic every two seconds while the menu panel is open.
    /// Rates are summed per host, because two shares on one server can be two
    /// sessions with their own counters.
    func startTrafficSampling() {
        trafficSamplers += 1
        guard trafficTask == nil else { return }
        trafficTask = Task { [weak self] in
            guard let sampler = self?.sessionSampler else { return }
            var previous: (sessions: [String: SMBSession], at: ContinuousClock.Instant)?
            while !Task.isCancelled {
                let sample = await sampler.sample(maxAge: .seconds(1), timeout: 3)
                guard let self, !Task.isCancelled else { return }
                let sessions = sample.sessions
                let now = sample.at
                let byPath = Dictionary(
                    sessions.map { (URL(fileURLWithPath: $0.mountPath).standardizedFileURL.path, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                if let previous, !byPath.isEmpty {
                    let seconds = Double((now - previous.at).components.seconds)
                        + Double((now - previous.at).components.attoseconds) / 1e18
                    let sample = HostTraffic.sample(
                        from: previous.sessions,
                        to: byPath,
                        seconds: seconds,
                        over: shares.filter { state(for: $0) == .mounted },
                        path: { mountPath(for: $0) }
                    )
                    traffic = sample.rates
                    noteActivity(in: sample.activeShareIDs)
                } else {
                    traffic = [:]
                }
                previous = (byPath, now)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopTrafficSampling() {
        trafficSamplers = max(0, trafficSamplers - 1)
        guard trafficSamplers == 0 else { return }
        trafficTask?.cancel()
        trafficTask = nil
        traffic = [:]
    }

    /// Bytes moving through a session are proof that the share answers, so a
    /// busy copy never looks hung and never triggers a repair.
    private func noteActivity(in activeShares: Set<UUID>) {
        guard !activeShares.isEmpty else { return }
        for id in activeShares where health.noteActivity(id) {
            guard let share = shares.first(where: { $0.id == id }) else { continue }
            appendLog("\(share.name) is responding again.")
        }
    }

    // MARK: Commands

    /// Runs a `sharebeacon://` command. Settings and Log are left to the caller,
    /// which owns the windows.
    func perform(_ command: ShareBeaconCommand) {
        func matching(_ target: ShareBeaconCommand.Target) -> [ShareConfiguration] {
            shares.filter { ShareBeaconCommand.matches(target, $0) }
        }
        switch command {
        case .mount(let target):
            matching(target).filter { $0.isEnabled }.forEach { mount($0, explicit: true) }
        case .unmount(let target):
            matching(target).filter { state(for: $0) == .mounted }.forEach { unmount($0) }
        case .remount(let target):
            matching(target).filter { $0.isEnabled }.forEach { remount($0) }
        case .open(let name):
            matching(.share(name)).filter { state(for: $0) == .mounted }.forEach { openInFinder($0) }
        case .settings, .log:
            break
        }
    }

    func mountAllEnabled() {
        refreshMountStates()
        for share in shares where share.isEnabled && state(for: share) != .mounted {
            mount(share)
        }
    }

    var sharesWaitingForAutoMount: [ShareConfiguration] {
        shares.filter {
            $0.isEnabled
                && $0.autoMount
                && !manuallyUnmounted.contains($0.id)
                && state(for: $0) != .mounted
        }
    }

    func mountPath(for share: ShareConfiguration) -> String {
        adoptedMountPoints[share.id] ?? share.normalizedMountPoint
    }

    func mount(_ share: ShareConfiguration, explicit: Bool = false) {
        manuallyUnmounted.remove(share.id)
        guard share.isEnabled, operations[share.id] == nil else { return }
        if explicit && !repairMounts.contains(share.id) {
            health.resetCooldown(share.id)
        }

        let table = MountTable.current()
        if let existingPoint = table.mountPoint(host: share.host, share: share.shareName) {
            let configuredPoint = share.normalizedMountPoint
            if existingPoint == configuredPoint {
                adoptedMountPoints[share.id] = nil
                states[share.id] = .mounted
            } else {
                adoptedMountPoints[share.id] = existingPoint
                states[share.id] = .mounted
                appendLog(
                    "\(share.name) is already mounted at \(existingPoint); using the existing mount.",
                    level: .warning
                )
                if restoreFavoriteIfEnabled(for: share, at: existingPoint) {
                    appendLog("Restored Finder favorite for \(share.name).")
                }
            }
            return
        }

        adoptedMountPoints[share.id] = nil
        if explicit {
            states[share.id] = .mounting
            appendLog("Mounting \(share.name) on demand.")
        } else {
            states[share.id] = .waitingForNetwork
            appendLog("Waiting for SMB endpoint \(share.host):445 for \(share.name).")
        }

        operations[share.id] = Task { [weak self] in
            guard let self else { return }
            defer { operations[share.id] = nil }

            if explicit {
                guard await endpointChecker.isReachable(
                    host: share.host,
                    port: 445,
                    timeout: 3
                ) else {
                    states[share.id] = .failed("SMB endpoint \(share.host) is not reachable.")
                    appendLog(
                        "\(share.name): \(share.host):445 is not reachable.",
                        level: .warning
                    )
                    return
                }
            } else {
                let deadline = Date().addingTimeInterval(reachabilityTimeout)
                var reachable = false
                while !Task.isCancelled && Date() < deadline {
                    if await endpointChecker.isReachable(
                        host: share.host,
                        port: 445,
                        timeout: 5
                    ) {
                        reachable = true
                        break
                    }
                    try? await Task.sleep(for: .seconds(5))
                }

                guard !Task.isCancelled else { return }
                guard reachable else {
                    states[share.id] = .failed("SMB endpoint did not become reachable within 120 seconds.")
                    appendLog("Timed out waiting for \(share.host):445.", level: .warning)
                    return
                }
            }

            states[share.id] = .mounting
            appendLog("SMB endpoint is reachable; mounting \(share.name).")

            do {
                guard let password = try credentialStore.password(for: share), !password.isEmpty else {
                    throw ShareBeaconError.credentialMissing
                }
                try await operationRunner.mount(mounter, share: share, password: password)
                states[share.id] = .mounted
                appendLog("Mounted \(share.name) at \(share.normalizedMountPoint).")
                refreshStatus(force: true)
                if restoreFavoriteIfEnabled(for: share, at: nil) {
                    appendLog("Restored Finder favorite for \(share.name).")
                }
            } catch {
                if let existingPoint = MountTable.current().mountPoint(forShareNamed: share.shareName) {
                    let configuredPoint = share.normalizedMountPoint
                    adoptedMountPoints[share.id] = existingPoint == configuredPoint ? nil : existingPoint
                    states[share.id] = .mounted
                    appendLog(
                        "\(share.name) is already mounted at \(existingPoint); using the existing mount.",
                        level: .warning
                    )
                    if restoreFavoriteIfEnabled(
                        for: share,
                        at: existingPoint == configuredPoint ? nil : existingPoint
                    ) {
                        appendLog("Restored Finder favorite for \(share.name).")
                    }
                } else {
                    states[share.id] = .failed(error.localizedDescription)
                    appendLog("Failed mounting \(share.name): \(error.localizedDescription)", level: .error)
                }
            }
        }
    }

    func unmount(_ share: ShareConfiguration) {
        manuallyUnmounted.insert(share.id)
        unmount(share, thenMount: nil)
    }

    private func unmount(
        _ share: ShareConfiguration,
        thenMount replacement: ShareConfiguration?,
        evenWithoutAutoMount: Bool = false,
        forcing: Bool = true
    ) {
        guard operations[share.id] == nil else { return }
        states[share.id] = .unmounting
        operations[share.id] = Task { [weak self] in
            guard let self else { return }
            defer {
                operations[share.id] = nil
                if let replacement,
                   shares.contains(where: { $0.id == replacement.id }),
                   replacement.isEnabled && (replacement.autoMount || evenWithoutAutoMount) {
                    mount(replacement, explicit: evenWithoutAutoMount)
                }
            }

            do {
                try await operationRunner.unmount(
                    mounter,
                    share: share,
                    at: adoptedMountPoints[share.id] ?? share.normalizedMountPoint,
                    forcing: forcing
                )
                adoptedMountPoints[share.id] = nil
                if let current = shares.first(where: { $0.id == share.id }) {
                    states[share.id] = current.isEnabled ? .unmounted : .disabled
                } else {
                    states[share.id] = nil
                }
                appendLog("Unmounted \(share.name).")
            } catch {
                states[share.id] = .failed(error.localizedDescription)
                appendLog("Failed unmounting \(share.name): \(error.localizedDescription)", level: .error)
            }
        }
    }

    func openInFinder(_ share: ShareConfiguration) {
        let path = mountPath(for: share)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func restoreFinderFavorite(_ share: ShareConfiguration) {
        guard state(for: share) == .mounted else { return }
        if finderSidebarRepairer.restoreFavorite(for: share, at: adoptedMountPoints[share.id]) {
            appendLog("Restored Finder favorite for \(share.name).")
        }
    }

    func refreshMountStates() {
        let table = MountTable.current()
        for share in shares {
            if let existingPoint = table.mountPoint(host: share.host, share: share.shareName) {
                adoptedMountPoints[share.id] =
                    existingPoint == share.normalizedMountPoint ? nil : existingPoint
                states[share.id] = .mounted
            } else if operations[share.id] == nil {
                adoptedMountPoints[share.id] = nil
                if case .failed = states[share.id] {
                    continue
                }
                states[share.id] = share.isEnabled ? .unmounted : .disabled
            }
        }
    }

    private func loadShares() {
        guard
            let data = defaults.data(forKey: saveKey),
            let decoded = try? JSONDecoder().decode([ShareConfiguration].self, from: data),
            (try? ShareConfiguration.validate(decoded)) != nil
        else {
            shares = []
            saveShares()
            return
        }
        shares = decoded
    }

    private func saveShares() {
        guard let data = try? JSONEncoder().encode(shares) else { return }
        defaults.set(data, forKey: saveKey)
    }

    func setRestoresFavoritesByDefault(_ enabled: Bool) {
        restoresFavoritesByDefault = enabled
        defaults.set(enabled, forKey: favoriteKey)
    }

    /// Restores the Finder favorite only when the share asks for it. The manual
    /// Add to Finder Favorites action bypasses this and always writes.
    private func restoreFavoriteIfEnabled(for share: ShareConfiguration, at mountPoint: String?) -> Bool {
        guard share.restoresFavorite(generalDefault: restoresFavoritesByDefault) else { return false }
        return finderSidebarRepairer.restoreFavorite(for: share, at: mountPoint)
    }

    private func startMonitoring() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                self.networkPathChanged(available: available)
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.mjoe.sharebeacon.network"))
        networkMonitor = monitor

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(didSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(volumeDidUnmount),
            name: NSWorkspace.didUnmountNotification,
            object: nil
        )

        startRetryTask()

        Task { @MainActor in
            mountAutoMountingShares()
        }
    }

    /// Records a path transition. Probes and repairs pause while the system
    /// has no usable path; the next satisfied event resumes them.
    private func networkPathChanged(available: Bool) {
        lastNetworkChange = Date()
        setNetworkAvailability(available)
        guard available, !isSleeping else { return }
        scheduleNetworkCheck()
    }

    private func setNetworkAvailability(_ available: Bool) {
        guard available != isNetworkAvailable else { return }
        isNetworkAvailable = available
        if available {
            appendLog("Network path is available again.")
        } else {
            appendLog("Network path is unavailable; pausing share checks.", level: .warning)
            networkCheckTask?.cancel()
            networkCheckTask = nil
            deferredStatusTask?.cancel()
            deferredStatusTask = nil
        }
    }

    /// Re-reads the monitor's latest path, in case no event arrived after a
    /// wake. Returns whether the app may touch the network now.
    @discardableResult
    private func syncNetworkAvailability() -> Bool {
        if let status = networkMonitor?.currentPath.status {
            setNetworkAvailability(status == .satisfied)
        }
        return isNetworkAvailable
    }

    /// Coalesces a burst of path changes into one check. While the wake task
    /// runs it only records the change: that task waits for the path to settle
    /// before it reconnects anything.
    private func scheduleNetworkCheck() {
        lastNetworkChange = Date()
        guard wakeTask == nil else { return }
        networkCheckTask?.cancel()
        let debounce = networkChangeDebounce
        networkCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(debounce))
            guard !Task.isCancelled, let self, !self.isSleeping else { return }
            self.networkCheckTask = nil
            self.appendLog("Network path changed; checking configured shares.")
            self.mountAutoMountingShares()
        }
    }

    private func startRetryTask() {
        retryTask?.cancel()
        let retryInterval = self.retryInterval
        retryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(retryInterval))
                guard !Task.isCancelled else { return }
                guard let self, !self.isSleeping else { continue }
                self.mountAutoMountingShares()
            }
        }
    }

    @objc private func didSleep() {
        guard !isSleeping else { return }
        isSleeping = true
        retryTask?.cancel()
        wakeTask?.cancel()
        wakeTask = nil
        networkCheckTask?.cancel()
        networkCheckTask = nil
        deferredStatusTask?.cancel()
        deferredStatusTask = nil
        operations.values.forEach { $0.cancel() }
        operations.removeAll()
        appendLog("Mac is sleeping; pausing share monitoring.")
    }

    /// After a wake the path monitor often reports "satisfied" while Wi-Fi is
    /// still associating or DHCP has not finished. Mounting into that window
    /// fails and costs a reconnect, so this waits for the path to stay quiet
    /// for `wakeStableInterval` before it touches a share.
    @objc private func didWake() {
        isSleeping = false
        appendLog("Mac woke from sleep; resuming share monitoring.")
        startRetryTask()
        lastNetworkChange = Date()
        wakeTask?.cancel()
        let policy = wakePolicy
        wakeTask = Task { @MainActor [weak self] in
            defer { self?.wakeTask = nil }
            try? await Task.sleep(for: .seconds(policy.grace))
            var waited = policy.grace
            while !Task.isCancelled, !policy.shouldGiveUp(waited: waited) {
                guard let self, !self.isSleeping else { return }
                if policy.isSettled(lastChange: self.lastNetworkChange, now: Date()) {
                    self.appendLog("Network path settled; reconnecting shares.")
                    self.mountAutoMountingShares()
                    return
                }
                try? await Task.sleep(for: .seconds(2))
                waited += 2
            }
            guard !Task.isCancelled, let self, !self.isSleeping else { return }
            self.appendLog(
                "Network path did not settle; reconnecting shares anyway.",
                level: .warning
            )
            self.mountAutoMountingShares()
        }
    }

    @objc private func volumeDidUnmount() {
        guard !isSleeping else { return }
        refreshMountStates()
        mountAutoMountingShares()
    }

    private func appendLog(_ message: String, level: LogLevel = .info) {
        AppLogger.shared.record(message, level: level)
    }
}
