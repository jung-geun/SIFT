import Foundation
import Network

nonisolated protocol IMAPCommandTransport: Sendable {
    var isConnected: Bool { get async }
    func connect(username: String, password: String) async throws
    func execute(_ command: String) async throws -> [String]
    func close() async
}

/// Password approved for this process's live mail session. It is reused only to
/// reconnect the same canonical account after a dropped connection, never persisted,
/// and discarded on explicit disconnect, account change, or credential rejection.
nonisolated struct IMAPSessionCredential: Sendable {
    let account: String
    let password: String
}

nonisolated enum IMAPKeepAlive {
    /// Below common NAT/server idle limits, so an idle session survives instead of
    /// forcing a reconnect that may need the protected credential again.
    static let interval: Duration = .seconds(240)
}

nonisolated enum GmailIMAPError: LocalizedError, Equatable, Sendable {
    case missingCredential
    case invalidResponse
    case authenticationFailed
    /// The IMAP LOGIN command rejected the saved App Password.
    case credentialRejected
    case mailboxReset
    case mutationUnsupported
    case messageIdentityUnavailable
    case unsupportedExtension
    case noSelectableTextPart
    case transport(String)
    var errorDescription: String? {
        errorDescription(language: .current)
    }

    func errorDescription(language: AppLanguage) -> String {
        switch self {
        case .missingCredential:
            return AppLanguage.localized("error.mail.gmailIMAP.missingCredential", defaultValue: "Gmail IMAP credentials are missing.", language: language)
        case .invalidResponse:
            return AppLanguage.localized("error.mail.gmailIMAP.invalidResponse", defaultValue: "Gmail IMAP returned an invalid response.", language: language)
        case .authenticationFailed:
            return AppLanguage.localized("error.mail.gmailIMAP.authenticationFailed", defaultValue: "Gmail IMAP authentication failed.", language: language)
        case .credentialRejected:
            return AppLanguage.localized("error.mail.gmailIMAP.credentialRejected", defaultValue: "Gmail rejected the saved App Password. Replace it in Email Settings.", language: language)
        case .mailboxReset:
            return AppLanguage.localized("error.mail.gmailIMAP.mailboxReset", defaultValue: "The Gmail mailbox changed. Refresh the inbox and try again.", language: language)
        case .mutationUnsupported:
            return AppLanguage.localized("error.mail.gmailIMAP.mutationUnsupported", defaultValue: "This Gmail IMAP server does not support the requested mail action.", language: language)
        case .messageIdentityUnavailable:
            return AppLanguage.localized("error.mail.gmailIMAP.messageIdentityUnavailable", defaultValue: "This cached Gmail message needs a mailbox refresh before it can be changed.", language: language)
        case .unsupportedExtension:
            return AppLanguage.localized("error.mail.gmailIMAP.unsupportedExtension", defaultValue: "Gmail IMAP does not advertise X-GM-EXT-1.", language: language)
        case .noSelectableTextPart:
            return AppLanguage.localized("error.mail.gmailIMAP.noSelectableTextPart", defaultValue: "No readable text content found in this message.", language: language)
        case .transport(let message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !detail.isEmpty else {
                return AppLanguage.localized("error.mail.gmailIMAP.transport", defaultValue: "The Gmail IMAP connection failed. Try again.", language: language)
            }
            return String(format: AppLanguage.localized("error.mail.gmailIMAP.transportDetail", defaultValue: "The Gmail IMAP connection failed. Try again. (%@)", language: language), locale: language.locale, String(detail))
        }
    }

    /// Only permanent SASL/IMAP credential failures pause automatic retries.
    /// Generic `NO` responses can be transient server limits or maintenance.
    static func isPermanentCredentialRejection(in responseLines: [String]) -> Bool {
        responseLines.contains { line in
            let upper = line.uppercased()
            guard upper.contains(" NO ") || upper.contains(" BAD ") else { return false }
            return upper.contains("[AUTHENTICATIONFAILED]")
                || upper.contains("[AUTHORIZATIONFAILED]")
                || upper.contains("[EXPIRED]")
        }
    }
}

nonisolated struct IMAPMessageRecord: Sendable, Equatable {
    let uid: UInt32
    let gmailMessageID: String
    let threadID: String
    let subject: String
    let from: String
    let messageID: String
    let receivedAt: Date
    let isRead: Bool
    let body: String
}

/// Callback state is shared only through the lock; the transport itself is actor-isolated.
nonisolated private final class IMAPTransportCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resolve(_ result: Result<Value, Error>) -> Bool {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            return pending
        }
        guard let pending else { return false }
        pending.resume(with: result)
        return true
    }
}

/// One absolute deadline covers queueing, TLS, greeting, send and the entire response.
nonisolated private final class IMAPTransportOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: Error?
    private var resumeFailure: (@Sendable (Error) -> Void)?
    private var cancelConnection: (@Sendable () -> Void)?
    private var timer: DispatchWorkItem?

    init(timeout: TimeInterval) {
        let timer = DispatchWorkItem { [weak self] in
            self?.abort(GmailIMAPError.transport("IMAP operation timed out"))
        }
        self.timer = timer
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
    }

    func attach(_ connection: any IMAPWireConnection) {
        let alreadyFailed = lock.withLock {
            cancelConnection = { connection.cancel() }
            return failure != nil
        }
        if alreadyFailed { connection.cancel() }
    }

    func abort(_ error: Error) {
        let handlers = lock.withLock { () -> ((@Sendable (Error) -> Void)?, (@Sendable () -> Void)?) in
            guard failure == nil else { return (nil, nil) }
            failure = error
            return (resumeFailure, cancelConnection)
        }
        handlers.1?()
        handlers.0?(error)
    }

    func finish() {
        lock.withLock {
            timer?.cancel()
            timer = nil
            resumeFailure = nil
            cancelConnection = nil
        }
    }

    func wait<Value: Sendable>(
        _ start: (@escaping @Sendable (Result<Value, Error>) -> Bool) -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let completion = IMAPTransportCompletion(continuation)
                let error = lock.withLock {
                    resumeFailure = { completion.resolve(.failure($0)) }
                    return failure
                }
                if let error {
                    completion.resolve(.failure(error))
                } else {
                    start { completion.resolve($0) }
                }
            }
        } onCancel: {
            self.abort(CancellationError())
        }
    }
}

/// Internal wire seam exercises the production deadline and framing paths without live credentials.
nonisolated struct IMAPWireChunk: Sendable {
    let data: Data
    let isComplete: Bool
}

nonisolated protocol IMAPWireConnection: Sendable {
    func start(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void)
    func send(_ data: Data, completion: @escaping @Sendable (Result<Void, Error>) -> Void)
    func receive(_ completion: @escaping @Sendable (Result<IMAPWireChunk, Error>) -> Void)
    func cancel()
}

nonisolated private final class NetworkIMAPWireConnection: Sendable, IMAPWireConnection {
    private let connection: NWConnection

    init(host: String, port: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw GmailIMAPError.invalidResponse }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port,
                                  using: NWParameters(tls: NWProtocolTLS.Options()))
    }

    func start(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: completion(.success(()))
            case .failed: completion(.failure(GmailIMAPError.transport("IMAP TLS connection failed")))
            case .cancelled: completion(.failure(GmailIMAPError.transport("IMAP connection closed")))
            default: break
            }
        }
        connection.start(queue: .global(qos: .utility))
    }

    func send(_ data: Data, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        connection.send(content: data, completion: .contentProcessed { error in
            completion(error == nil ? .success(()) : .failure(GmailIMAPError.transport("IMAP send failed")))
        })
    }

    func receive(_ completion: @escaping @Sendable (Result<IMAPWireChunk, Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, complete, error in
            if error != nil {
                completion(.failure(GmailIMAPError.transport("IMAP receive failed")))
            } else {
                completion(.success(IMAPWireChunk(data: data ?? Data(), isComplete: complete)))
            }
        }
    }

    func cancel() { connection.cancel() }
}

/// Refines `IMAPCommandTransport` to expose a pre-authentication greeting probe.
/// Callers that must inspect legacy-auth support (e.g. `LOGINDISABLED`) before
/// sending credentials use `connectPreAuth()` + `login(username:password:)`
/// instead of the combined `connect(username:password:)`.
nonisolated protocol IMAPPreAuthCapabilityProbing: IMAPCommandTransport {
    /// Opens the TLS connection and returns the greeting lines, without sending `LOGIN`.
    func connectPreAuth() async throws -> [String]
    /// Sends `LOGIN` on a connection already opened by `connect`/`connectPreAuth`.
    func login(username: String, password: String) async throws
}

/// TLS IMAP transport. FIFO turns prevent actor reentrancy from overlapping wire reads.
actor NetworkIMAPCommandTransport: IMAPPreAuthCapabilityProbing {
    private let makeConnection: @Sendable () throws -> any IMAPWireConnection
    private let timeout: TimeInterval
    private var connection: (any IMAPWireConnection)?
    private var tag: UInt64 = 0
    private var decoder = IMAPResponseDecoder()
    private var pendingLines: [String] = []
    private var reachedEOF = false
    private var activeOperation: IMAPTransportOperation?
    private var busy = false
    private var waiters: [(IMAPTransportOperation, @Sendable (Result<Void, Error>) -> Bool)] = []

    init(host: String = "imap.gmail.com", port: UInt16 = 993) {
        makeConnection = { try NetworkIMAPWireConnection(host: host, port: port) }
        timeout = 30
    }

    init(timeout: TimeInterval, makeConnection: @escaping @Sendable () throws -> any IMAPWireConnection) {
        precondition(timeout.isFinite && timeout > 0)
        self.timeout = timeout
        self.makeConnection = makeConnection
    }

    var isConnected: Bool { connection != nil && !reachedEOF }

    func connect(username: String, password: String) async throws {
        let command = try Self.loginCommand(username: username, password: password)
        try await withTurn { transport, operation in
            _ = try await transport.open(operation)
            try await transport.authenticate(command, operation: operation)
        }
    }

    func connectPreAuth() async throws -> [String] {
        try await withTurn { transport, operation in try await transport.open(operation) }
    }

    func login(username: String, password: String) async throws {
        let command = try Self.loginCommand(username: username, password: password)
        try await withTurn { transport, operation in
            try await transport.authenticate(command, operation: operation)
        }
    }

    func execute(_ command: String) async throws -> [String] {
        try Self.validateCommand(command)
        return try await withTurn { transport, operation in
            let response = try await transport.send(command, operation: operation)
            guard Self.status(in: response.last ?? "") == "OK" else { throw GmailIMAPError.invalidResponse }
            return response
        }
    }

    /// Closing interrupts active and queued work, rather than waiting for a silent peer.
    func close() async {
        activeOperation?.abort(GmailIMAPError.transport("IMAP connection closed"))
        for (operation, _) in waiters { operation.abort(GmailIMAPError.transport("IMAP connection closed")) }
        waiters.removeAll()
        disposeConnection()
    }

    private func withTurn<Value: Sendable>(
        _ body: (isolated NetworkIMAPCommandTransport, IMAPTransportOperation) async throws -> Value
    ) async throws -> Value {
        let operation = IMAPTransportOperation(timeout: timeout)
        defer { operation.finish() }
        let _: Void = try await operation.wait { completion in
            if busy {
                waiters.append((operation, completion))
            } else {
                busy = true
                _ = completion(.success(()))
            }
        }
        activeOperation = operation
        if let connection { operation.attach(connection) }
        defer {
            activeOperation = nil
            busy = false
            while !waiters.isEmpty {
                let (_, completion) = waiters.removeFirst()
                if completion(.success(())) {
                    busy = true
                    break
                }
            }
        }
        do {
            try Task.checkCancellation()
            let result = try await body(self, operation)
            if reachedEOF { disposeConnection() }
            return result
        } catch {
            // A partially transmitted/consumed command must never be reused by another turn.
            disposeConnection()
            throw error
        }
    }

    private func disposeConnection() {
        connection?.cancel()
        connection = nil
        decoder = IMAPResponseDecoder()
        pendingLines.removeAll()
        reachedEOF = false
    }

    private func open(_ operation: IMAPTransportOperation) async throws -> [String] {
        disposeConnection()
        let wire = try makeConnection()
        connection = wire
        operation.attach(wire)
        tag = 0
        let _: Void = try await operation.wait { completion in
            wire.start { _ = completion($0) }
        }
        return try await readResponse(until: nil, operation: operation)
    }

    private func authenticate(_ command: String, operation: IMAPTransportOperation) async throws {
        let response = try await send(command, operation: operation)
        guard let terminal = response.last else { throw GmailIMAPError.invalidResponse }
        if Self.status(in: terminal) != "OK" {
            if GmailIMAPError.isPermanentCredentialRejection(in: [terminal]) {
                throw GmailIMAPError.credentialRejected
            }
            throw GmailIMAPError.invalidResponse
        }
    }

    private func send(_ command: String, operation: IMAPTransportOperation) async throws -> [String] {
        guard let wire = connection else { throw GmailIMAPError.transport("IMAP is not connected") }
        guard tag < UInt64.max else { throw GmailIMAPError.invalidResponse }
        tag += 1
        let commandTag = "A" + String(repeating: "0", count: max(0, 4 - String(tag).count)) + String(tag)
        let data = Data("\(commandTag) \(command)\r\n".utf8)
        let _: Void = try await operation.wait { completion in
            wire.send(data) { _ = completion($0) }
        }
        return try await readResponse(until: commandTag, operation: operation)
    }

    private func readResponse(until commandTag: String?, operation: IMAPTransportOperation) async throws -> [String] {
        guard let wire = connection else { throw GmailIMAPError.transport("IMAP is not connected") }
        var lines: [String] = []
        var byteCount = pendingLines.reduce(0) { $0 + $1.utf8.count }
        while true {
            while !pendingLines.isEmpty {
                let line = pendingLines.removeFirst()
                let tokens = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
                guard tokens.count >= 2 else { throw GmailIMAPError.invalidResponse }
                let status = tokens[1].uppercased()
                lines.append(line)
                if let commandTag {
                    if tokens[0] == commandTag {
                        guard ["OK", "NO", "BAD"].contains(status) else { throw GmailIMAPError.invalidResponse }
                        return lines
                    }
                    guard tokens[0] == "*", status != "BYE" else { throw GmailIMAPError.invalidResponse }
                } else {
                    guard tokens[0] == "*", ["OK", "PREAUTH"].contains(status) else {
                        throw GmailIMAPError.invalidResponse
                    }
                    return lines
                }
            }
            guard !reachedEOF else { throw GmailIMAPError.transport("IMAP connection closed") }
            let chunk: IMAPWireChunk = try await operation.wait { completion in
                wire.receive { _ = completion($0) }
            }
            reachedEOF = chunk.isComplete
            guard chunk.data.count <= 8_388_608 - byteCount else { throw GmailIMAPError.invalidResponse }
            byteCount += chunk.data.count
            pendingLines = try decoder.append(chunk.data)
        }
    }

    nonisolated private static func status(in line: String) -> String? {
        let tokens = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        return tokens.count >= 2 ? tokens[1].uppercased() : nil
    }

    nonisolated private static func validateCommand(_ command: String) throws {
        guard !command.isEmpty, command.utf8.count <= 65_536,
              command.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }),
              command.first != " " else { throw GmailIMAPError.invalidResponse }
    }

    nonisolated private static func loginCommand(username: String, password: String) throws -> String {
        let command = "LOGIN \(try quote(username)) \(try quote(password))"
        try validateCommand(command)
        return command
    }

    nonisolated private static func quote(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else {
            throw GmailIMAPError.invalidResponse
        }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Automatic mailbox work leaves two of six per-install Gmail read slots available
/// for foreground actions. Google publishes no per-minute IMAP request quota.
nonisolated enum GmailIMAPReadPriority: Sendable, Equatable {
    case foreground
    case background

    @TaskLocal static var current: Self = .foreground
}

nonisolated struct GmailIMAPReadBudget: Sendable {
    nonisolated static let maximumReadsPerMinute = 6
    nonisolated static let maximumBackgroundReadsPerMinute = 4
    nonisolated static let rollingWindow: TimeInterval = 60
    nonisolated static let boundarySafetyMargin: TimeInterval = 0.1

    private(set) var recentReadAt: [Date]
    private(set) var recentBackgroundReadAt: [Date]

    init(recentReadAt: [Date] = [], recentBackgroundReadAt: [Date] = []) {
        self.recentReadAt = recentReadAt
        self.recentBackgroundReadAt = recentBackgroundReadAt
    }

    mutating func reserve(at now: Date, priority: GmailIMAPReadPriority) -> Date? {
        prune(at: now)
        guard hasCapacity(priority) else { return nil }
        recentReadAt.append(now)
        if priority == .background {
            recentBackgroundReadAt.append(now)
        }
        return now
    }

    mutating func nextAvailableAt(at now: Date, priority: GmailIMAPReadPriority) -> Date {
        prune(at: now)
        guard !hasCapacity(priority) else { return now }
        let blockingReads = priority == .background
            && recentBackgroundReadAt.count >= Self.maximumBackgroundReadsPerMinute
            ? recentBackgroundReadAt
            : recentReadAt
        return (blockingReads.min() ?? now)
            .addingTimeInterval(Self.rollingWindow + Self.boundarySafetyMargin)
    }

    private func hasCapacity(_ priority: GmailIMAPReadPriority) -> Bool {
        recentReadAt.count < Self.maximumReadsPerMinute
            && (priority == .foreground
                || recentBackgroundReadAt.count < Self.maximumBackgroundReadsPerMinute)
    }

    private mutating func prune(at now: Date) {
        recentReadAt.removeAll { now.timeIntervalSince($0) >= Self.rollingWindow }
        recentBackgroundReadAt.removeAll { now.timeIntervalSince($0) >= Self.rollingWindow }
    }
}

actor GmailIMAPReadLimiter {
    nonisolated static let recentReadsPersistenceKey = "pieroot.todo.gmail.readBudget.recentReads.v2"
    nonisolated static let recentBackgroundReadsPersistenceKey =
        "pieroot.todo.gmail.readBudget.recentBackgroundReads.v2"
    nonisolated static let legacyPersistenceKey = "pieroot.todo.gmail.readBudget.nextReadAt.v1"

    private let defaults: UserDefaults
    private var budget: GmailIMAPReadBudget

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var recentReads = defaults.array(forKey: Self.recentReadsPersistenceKey) as? [Date] ?? []
        let recentBackgroundReads =
            defaults.array(forKey: Self.recentBackgroundReadsPersistenceKey) as? [Date] ?? []
        if recentReads.isEmpty,
           let legacyNextReadAt = defaults.object(forKey: Self.legacyPersistenceKey) as? Date {
            let lastLegacyReservation = legacyNextReadAt.addingTimeInterval(-10.1)
            let legacyReadCount = GmailIMAPReadBudget.maximumReadsPerMinute
            recentReads = (0..<legacyReadCount).map { index in
                lastLegacyReservation.addingTimeInterval(-Double(legacyReadCount - index - 1) * 10.1)
            }
            defaults.set(recentReads, forKey: Self.recentReadsPersistenceKey)
            defaults.set(recentBackgroundReads, forKey: Self.recentBackgroundReadsPersistenceKey)
        }
        if defaults.object(forKey: Self.legacyPersistenceKey) != nil {
            defaults.removeObject(forKey: Self.legacyPersistenceKey)
        }
        budget = GmailIMAPReadBudget(
            recentReadAt: recentReads,
            recentBackgroundReadAt: recentBackgroundReads
        )
    }

    func waitUntilAvailable(priority: GmailIMAPReadPriority) async throws {
        while true {
            try Task.checkCancellation()
            let now = Date()
            let availableAt = budget.nextAvailableAt(at: now, priority: priority)
            if availableAt <= now { return }
            try await Task.sleep(for: .seconds(availableAt.timeIntervalSince(now)))
        }
    }

    func reserveReadOperation(
        at now: Date,
        priority: GmailIMAPReadPriority = .foreground
    ) -> Date? {
        guard let reservedAt = budget.reserve(at: now, priority: priority) else { return nil }
        persistBudget()
        return reservedAt
    }


    private func persistBudget() {
        defaults.set(budget.recentReadAt, forKey: Self.recentReadsPersistenceKey)
        defaults.set(budget.recentBackgroundReadAt, forKey: Self.recentBackgroundReadsPersistenceKey)
    }
}

actor GmailIMAPService: MailboxPagingProvider {
    static let shared = GmailIMAPService()
    let provider: MailProvider = .gmail

    private let transport: IMAPCommandTransport
    private let readLimiter: GmailIMAPReadLimiter?
    private static let metadataFetchAttributes = "(UID FLAGS X-GM-MSGID X-GM-THRID INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS (SUBJECT FROM MESSAGE-ID DATE)])"
    private var account: String?
    private var uidValidity: String?
    /// Ascending INBOX UIDs from the last `UID SEARCH ALL`, valid only for `indexValidity`.
    private var uidIndex: [UInt32] = []
    private var indexValidity: String?
    /// Category labels resolved per UID by the last page fetches. A missing key means
    /// "not resolved", which `metadata(_:)` reports as an empty label array.
    private var categoryLabelsByUID: [UInt32: [String]] = [:]
    private var imapCapabilities = Set<String>()
    private var trashMailbox: String?
    private var allMailMailbox: String?
    private var generationToken = 0
    /// One TCP connection cannot interleave two command sequences. Actor reentrancy at
    /// every `await transport.execute` allows exactly that, so whole sequences take turns.
    private var isCommandBusy = false
    private var commandWaiters: [CheckedContinuation<Void, Never>] = []
    private var sessionCredential: IMAPSessionCredential?
    private var keepAliveTask: Task<Void, Never>?

    init() {
        self.transport = NetworkIMAPCommandTransport()
        self.readLimiter = GmailIMAPReadLimiter()
    }

    init(transport: IMAPCommandTransport, readLimiter: GmailIMAPReadLimiter? = nil) {
        self.transport = transport
        self.readLimiter = readLimiter
    }
    var authenticatedAccount: String? {
        get async {
            let generation = generationToken
            guard await transport.isConnected, generation == generationToken else { return nil }
            return account
        }
    }
    var sessionGeneration: Int { generationToken }

    var isAuthenticated: Bool {
        get async { await authenticatedAccount != nil }
    }

    // MARK: - Command serialization
    //
    // Ownership transfers on `resume`, so `isCommandBusy` stays true across handoffs.
    // Cancelled waiters release their turn without issuing any commands.

    private func acquireCommandTurn() async {
        guard isCommandBusy else {
            isCommandBusy = true
            return
        }
        await withCheckedContinuation { commandWaiters.append($0) }
    }

    private func releaseCommandTurn() {
        if commandWaiters.isEmpty {
            isCommandBusy = false
        } else {
            commandWaiters.removeFirst().resume()
        }
    }

    private func acquireReadCommandTurn(requireAuthenticatedAccount: Bool = true) async throws {
        let accountAtRequest = account
        let generationAtRequest = generationToken
        let priority = GmailIMAPReadPriority.current
        while true {
            try Task.checkCancellation()
            try await readLimiter?.waitUntilAvailable(priority: priority)
            await acquireCommandTurn()
            do {
                try Task.checkCancellation()
                if requireAuthenticatedAccount,
                   let accountAtRequest,
                   account != accountAtRequest || generationToken != generationAtRequest {
                    throw CancellationError()
                }
                if requireAuthenticatedAccount, account == nil {
                    throw GmailIMAPError.missingCredential
                }
                if let readLimiter,
                   await readLimiter.reserveReadOperation(at: Date(), priority: priority) == nil {
                    releaseCommandTurn()
                    continue
                }
                return
            } catch {
                releaseCommandTurn()
                throw error
            }
        }
    }

    // MARK: - Public gated entry points
    //
    // Every method that touches `transport` is gated so a whole command sequence takes
    // its turn atomically. Internal `perform…` bodies must call other `perform…` helpers
    // directly, never these gated wrappers — a nested `acquireCommandTurn()` deadlocks.

    func authenticate(email: String, backgroundEnabled: Bool) async throws {
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        try await performAuthenticate(email: email, backgroundEnabled: backgroundEnabled)
    }

    /// Coalesces readiness checks using the existing whole-sequence turn.
    func ensureAuthenticated(email: String, backgroundEnabled: Bool) async throws {
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        guard !IMAPCredentialStore.isCredentialRejected(for: email) else {
            throw GmailIMAPError.credentialRejected
        }
        let connected = await transport.isConnected
        try Task.checkCancellation()
        if account == IMAPCredentialStore.canonicalAccount(email) && connected { return }
        try await performAuthenticate(email: email, backgroundEnabled: backgroundEnabled)
    }

    /// Connection settings require proof of message access, not only a successful LOGIN.
    func validateConnection(email: String, backgroundEnabled: Bool) async throws {
        try await acquireReadCommandTurn(requireAuthenticatedAccount: false)
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        do {
            let canonicalAccount = IMAPCredentialStore.canonicalAccount(email)
            if account == canonicalAccount, await transport.isConnected {
                _ = try await selectInbox(verifyingMessageRetrieval: true)
            } else {
                try await performAuthenticate(
                    email: email,
                    backgroundEnabled: backgroundEnabled,
                    verifyingMessageRetrieval: true
                )
            }
        } catch is CancellationError {
            if !(await transport.isConnected) { await performDisconnect() }
            throw CancellationError()
        } catch {
            await performDisconnect()
            throw error
        }
    }

    func authenticateAndSave(email: String, appPassword: String, backgroundEnabled: Bool) async throws {
        try await acquireReadCommandTurn(requireAuthenticatedAccount: false)
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        do {
            try await performAuthenticateAndSave(email: email, appPassword: appPassword, backgroundEnabled: backgroundEnabled)
        } catch {
            await performDisconnect()
            throw error
        }
    }


    /// Explicit sign-out: the session credential ends with the session.
    func disconnect() async {
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        sessionCredential = nil
        await performDisconnect()
    }

    func fetchInboxPage(after cursor: String?) async throws -> MailboxPage {
        try await acquireReadCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        return try await performFetchInboxPage(after: cursor)
    }

    func fetchInboxUpdates(newerThan cursor: String) async throws -> MailboxPage {
        try await acquireReadCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        return try await performFetchInboxUpdates(newerThan: cursor)
    }

    func fetchInboxMessageIDs() async throws -> Set<String> {
        try await acquireReadCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        return try await performFetchInboxMessageIDs()
    }

    func fetchMessageContent(messageID: String) async throws -> MailboxMessageContent {
        try await acquireReadCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        return try await performFetchMessageContent(messageID: messageID)
    }

    func markAsRead(
        messageID: String,
        expectedGlobalMessageID: String?,
        expectedAccountNamespace: String
    ) async throws {
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        guard let expected = IMAPCredentialStore.canonicalAccount(expectedAccountNamespace) else {
            throw GmailIMAPError.messageIdentityUnavailable
        }
        guard account == expected else { throw GmailIMAPError.authenticationFailed }
        try await performMarkAsRead(
            messageID: messageID,
            expectedGlobalMessageID: expectedGlobalMessageID
        )
    }

    func trashMessage(
        messageID: String,
        expectedGlobalMessageID: String?,
        expectedAccountNamespace: String
    ) async throws {
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        try Task.checkCancellation()
        guard let expected = IMAPCredentialStore.canonicalAccount(expectedAccountNamespace) else {
            throw GmailIMAPError.messageIdentityUnavailable
        }
        guard account == expected else { throw GmailIMAPError.authenticationFailed }
        try await performTrashMessage(
            messageID: messageID,
            expectedGlobalMessageID: expectedGlobalMessageID
        )
    }

    // MARK: - Authentication

    private func performAuthenticate(
        email: String,
        backgroundEnabled _: Bool,
        verifyingMessageRetrieval: Bool = false
    ) async throws {
        await performDisconnect()
        guard let canonical = IMAPCredentialStore.canonicalAccount(email) else {
            throw GmailIMAPError.missingCredential
        }
        if let cached = sessionCredential, cached.account == canonical {
            do {
                try await openSession(email: email, password: cached.password,
                                      verifyingMessageRetrieval: verifyingMessageRetrieval)
                completeSession(account: canonical, password: cached.password)
                return
            } catch GmailIMAPError.credentialRejected {
                // The password may have been replaced elsewhere; only the saved
                // credential can decide whether the account is really rejected.
                sessionCredential = nil
                await performDisconnect()
            }
        } else {
            sessionCredential = nil
        }
        guard let password = try IMAPCredentialStore.credential(for: email) else {
            throw GmailIMAPError.missingCredential
        }
        try await openSession(email: email, password: password,
                              verifyingMessageRetrieval: verifyingMessageRetrieval)
        completeSession(account: canonical, password: password)
    }

    private func openSession(email: String, password: String, verifyingMessageRetrieval: Bool) async throws {
        try await transport.connect(username: email, password: password)
        try await requireGmailExtensions()
        _ = try await selectInbox(verifyingMessageRetrieval: verifyingMessageRetrieval)
    }

    private func completeSession(account canonical: String, password: String) {
        account = canonical
        sessionCredential = IMAPSessionCredential(account: canonical, password: password)
        startKeepAlive()
    }

    private func performAuthenticateAndSave(email: String, appPassword: String, backgroundEnabled: Bool) async throws {
        await performDisconnect()
        sessionCredential = nil
        let normalizedPassword = appPassword.replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPassword.isEmpty else { throw IMAPCredentialError.emptyPassword }
        try await openSession(email: email, password: normalizedPassword, verifyingMessageRetrieval: true)
        try IMAPCredentialStore.save(
            appPassword: normalizedPassword,
            for: email,
            backgroundEnabled: backgroundEnabled,
            clearsRejectionLatch: true
        )
        guard let canonical = IMAPCredentialStore.canonicalAccount(email) else { return }
        completeSession(account: canonical, password: normalizedPassword)
    }

    /// Ends the connection only. A dropped session keeps its approved credential so
    /// quiet sync can reconnect; explicit `disconnect()` discards it.
    private func performDisconnect() async {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        generationToken += 1
        await transport.close()
        account = nil
        uidValidity = nil
        uidIndex = []
        indexValidity = nil
        categoryLabelsByUID = [:]
        imapCapabilities = []
        trashMailbox = nil
        allMailMailbox = nil
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        let generation = generationToken
        keepAliveTask = Task { [weak self] in
            while true {
                do { try await Task.sleep(for: IMAPKeepAlive.interval) } catch { return }
                guard let self, await self.sendKeepAlive(generation: generation) else { return }
            }
        }
    }

    /// Returns false once this session generation ended. Busy sessions already
    /// carry traffic, so the probe never queues behind or delays real commands.
    private func sendKeepAlive(generation: Int) async -> Bool {
        guard generation == generationToken, account != nil else { return false }
        guard !isCommandBusy else { return true }
        await acquireCommandTurn()
        defer { releaseCommandTurn() }
        guard generation == generationToken, account != nil else { return false }
        do {
            _ = try await transport.execute("NOOP")
            return true
        } catch {
            await performDisconnect()
            return false
        }
    }

    /// `X-GM-MSGID`, `X-GM-THRID`, and `X-GM-RAW` all depend on this capability. Failing
    /// the connection is safer than silently assigning Primary when provider-native
    /// classification is unavailable.
    private func requireGmailExtensions() async throws {
        let lines = try await transport.execute("CAPABILITY")
        imapCapabilities = Set(
            lines
                .flatMap { $0.uppercased().split(whereSeparator: \.isWhitespace).map(String.init) }
        )
        guard imapCapabilities.contains("X-GM-EXT-1") else {
            throw GmailIMAPError.unsupportedExtension
        }
    }

    // MARK: - UID index + cursor helpers

    /// Re-selects INBOX, re-reads UIDVALIDITY and rebuilds the ascending UID index.
    /// Returns the current UIDVALIDITY token.
    private func refreshUIDIndex() async throws -> String {
        let validity = try await selectInbox()
        let search = try await transport.execute("UID SEARCH ALL")
        uidIndex = Self.parseUIDs(search).sorted()
        indexValidity = validity
        return validity
    }

    private func selectInbox(verifyingMessageRetrieval: Bool = false) async throws -> String {
        let selected = try await transport.execute("SELECT INBOX")
        guard let validity = IMAPWireSyntax.uidValidity(selected) else {
            throw GmailIMAPError.invalidResponse
        }
        if verifyingMessageRetrieval {
            guard let count = IMAPWireSyntax.messageCount(selected) else {
                throw GmailIMAPError.invalidResponse
            }
            if count > 0 {
                // Sequence '*' reads only the newest message, without listing the entire mailbox.
                // PEEK leaves its read flag unchanged. An empty mailbox needs no FETCH.
                let lines = try await transport.execute("FETCH * \(Self.metadataFetchAttributes)")
                guard let header = lines.first(where: {
                    IMAPWireSyntax.isFetch(IMAPWireSyntax.protocolText($0))
                        && IMAPWireSyntax.literal($0) != nil
                }), Self.parseRecord([header]) != nil else {
                    throw GmailIMAPError.invalidResponse
                }
            }
            try Task.checkCancellation()
        }
        uidValidity = validity
        return validity
    }

    // MARK: - Gmail mailbox mutations

    private enum MutationUIDResolution {
        case resolved(UInt32)
        case noLongerInInbox
    }
    private enum TrashMutationResolution {
        case move(UInt32)
        case complete
    }


    private func performMarkAsRead(
        messageID: String,
        expectedGlobalMessageID: String?
    ) async throws {
        let uid = try Self.uid(from: messageID)
        let resolution = try await resolveMutationUID(
            staleUID: uid,
            expectedGlobalMessageID: expectedGlobalMessageID
        )
        guard case .resolved(let mutationUID) = resolution else {
            throw GmailIMAPError.mailboxReset
        }
        _ = try await transport.execute("UID STORE \(mutationUID) +FLAGS.SILENT (\\Seen)")
    }

    private func performTrashMessage(
        messageID: String,
        expectedGlobalMessageID: String?
    ) async throws {
        guard let expectedGlobalMessageID else {
            throw GmailIMAPError.messageIdentityUnavailable
        }
        let uid = try Self.uid(from: messageID)
        let resolution = try await resolveMutationUID(
            staleUID: uid,
            expectedGlobalMessageID: expectedGlobalMessageID
        )
        let mutationUID: UInt32
        switch resolution {
        case .resolved(let uid):
            mutationUID = uid
        case .noLongerInInbox:
            switch try await resolveTrashMutationAfterLeavingInbox(
                expectedGlobalMessageID: expectedGlobalMessageID
            ) {
            case .move(let uid):
                mutationUID = uid
            case .complete:
                return
            }
        }
        let mailbox = try await resolvedTrashMailbox()
        guard imapCapabilities.contains("MOVE") else {
            throw GmailIMAPError.mutationUnsupported
        }
        _ = try await transport.execute("UID MOVE \(mutationUID) \(Self.quoteMailbox(mailbox))")

        uidIndex.removeAll { $0 == mutationUID }
        categoryLabelsByUID.removeValue(forKey: mutationUID)
    }

    /// Resolves a cached UID against Gmail's immutable `X-GM-MSGID` immediately before
    /// a mutation. Gmail can rebuild a mailbox UID namespace while a row is awaiting
    /// its undo window; finding the immutable ID keeps that deferred action safe.
    ///
    /// An empty successful INBOX search establishes only that the message is no longer
    /// in INBOX; trash mutations must still distinguish All Mail from Trash.
    private func resolveMutationUID(
        staleUID: UInt32,
        expectedGlobalMessageID: String?
    ) async throws -> MutationUIDResolution {
        guard let expectedValidity = uidValidity else {
            throw GmailIMAPError.invalidResponse
        }
        guard let expectedGlobalMessageID,
              IMAPWireSyntax.positiveDecimal(expectedGlobalMessageID, as: UInt64.self) != nil
        else {
            throw GmailIMAPError.messageIdentityUnavailable
        }

        let actualValidity = try await selectInbox()
        if expectedValidity == actualValidity,
           try await matchesGlobalMessageID(
               uid: staleUID,
               expectedGlobalMessageID: expectedGlobalMessageID
           ) {
            return .resolved(staleUID)
        }

        uidIndex = []
        indexValidity = nil
        categoryLabelsByUID = [:]

        let search = try await transport.execute(
            "UID SEARCH X-GM-MSGID \(expectedGlobalMessageID)"
        )
        guard let currentUID = Self.parseUIDs(search).last else {
            return .noLongerInInbox
        }
        guard try await matchesGlobalMessageID(
            uid: currentUID,
            expectedGlobalMessageID: expectedGlobalMessageID
        ) else {
            throw GmailIMAPError.mailboxReset
        }
        return .resolved(currentUID)
    }

    private func resolveTrashMutationAfterLeavingInbox(
        expectedGlobalMessageID: String
    ) async throws -> TrashMutationResolution {
        let allMail = try await resolvedAllMailMailbox()
        _ = try await transport.execute("SELECT \(Self.quoteMailbox(allMail))")
        let allMailSearch = try await transport.execute(
            "UID SEARCH X-GM-MSGID \(expectedGlobalMessageID)"
        )
        if let allMailUID = Self.parseUIDs(allMailSearch).last {
            guard try await matchesGlobalMessageID(
                uid: allMailUID,
                expectedGlobalMessageID: expectedGlobalMessageID
            ) else {
                throw GmailIMAPError.mailboxReset
            }
            return .move(allMailUID)
        }

        let trash = try await resolvedTrashMailbox()
        _ = try await transport.execute("SELECT \(Self.quoteMailbox(trash))")
        let trashSearch = try await transport.execute(
            "UID SEARCH X-GM-MSGID \(expectedGlobalMessageID)"
        )
        guard let trashUID = Self.parseUIDs(trashSearch).last else {
            return .complete
        }
        guard try await matchesGlobalMessageID(
            uid: trashUID,
            expectedGlobalMessageID: expectedGlobalMessageID
        ) else {
            throw GmailIMAPError.mailboxReset
        }
        return .complete
    }

    private func matchesGlobalMessageID(
        uid: UInt32,
        expectedGlobalMessageID: String
    ) async throws -> Bool {
        let lines = try await transport.execute("UID FETCH \(uid) (UID X-GM-MSGID)")
        guard let record = Self.parseRecord(lines) else { return false }
        return record.uid == uid && record.gmailMessageID == expectedGlobalMessageID
    }

    private func resolvedTrashMailbox() async throws -> String {
        if let trashMailbox {
            return trashMailbox
        }

        let lines = try await transport.execute("LIST \"\" \"*\"")
        guard let mailbox = lines
            .first(where: { $0.hasPrefix("* LIST") && $0.uppercased().contains("\\TRASH") })
            .flatMap(Self.lastQuotedString)
        else {
            throw GmailIMAPError.mutationUnsupported
        }
        trashMailbox = mailbox
        return mailbox
    }

    private func resolvedAllMailMailbox() async throws -> String {
        if let allMailMailbox {
            return allMailMailbox
        }

        let lines = try await transport.execute("LIST \"\" \"*\"")
        guard let mailbox = lines
            .first(where: { $0.hasPrefix("* LIST") && $0.uppercased().contains("\\ALL") })
            .flatMap(Self.lastQuotedString)
        else {
            throw GmailIMAPError.mutationUnsupported
        }
        allMailMailbox = mailbox
        return mailbox
    }

    private nonisolated static func uid(from messageID: String) throws -> UInt32 {
        guard let uid = IMAPWireSyntax.positiveDecimal(messageID, as: UInt32.self) else {
            throw GmailIMAPError.invalidResponse
        }
        return uid
    }

    nonisolated static func globalMessageID(from localID: String) -> String? {
        let prefix = "gmail-imap:"
        guard localID.hasPrefix(prefix) else { return nil }
        let globalID = String(localID.dropFirst(prefix.count))
        return globalID.isEmpty ? nil : globalID
    }

    private nonisolated static func quoteMailbox(_ mailbox: String) -> String {
        let sanitized = mailbox
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(sanitized)\""
    }

    private nonisolated static func lastQuotedString(in line: String) -> String? {
        var values: [String] = []
        var current = ""
        var isQuoted = false
        var isEscaped = false

        for character in line {
            if isEscaped {
                current.append(character)
                isEscaped = false
            } else if character == "\\" && isQuoted {
                isEscaped = true
            } else if character == "\"" {
                if isQuoted {
                    values.append(current)
                    current = ""
                }
                isQuoted.toggle()
            } else if isQuoted {
                current.append(character)
            }
        }
        return values.last
    }

    /// nil when the cursor was minted under a different UIDVALIDITY (mailbox reset).
    private nonisolated static func cursorUID(_ cursor: String, validity: String) -> UInt32? {
        let parts = cursor.split(separator: ":")
        guard parts.count == 2, String(parts[0]) == validity else { return nil }
        return UInt32(parts[1])
    }

    // MARK: - Paging

    private func performFetchInboxPage(after cursor: String?) async throws -> MailboxPage {
        guard account != nil else { throw GmailIMAPError.missingCredential }
        let validity = try await refreshUIDIndex()
        let boundary = cursor.flatMap { Self.cursorUID($0, validity: validity) }
        // A cursor from a dead UIDVALIDITY degrades to a head load, and must therefore
        // also publish a fresh newest anchor.
        let isHeadLoad = boundary == nil
        let window = boundary
            .map { limit in Array(uidIndex.filter { $0 < limit }.suffix(MailboxPagingPolicy.pageSize)) }
            ?? Array(uidIndex.suffix(MailboxPagingPolicy.pageSize))

        guard let lowest = window.first, let highest = window.last else {
            return MailboxPage(
                messages: [],
                nextCursor: nil,
                newestCursor: isHeadLoad ? "\(validity):\(uidIndex.last ?? 0)" : nil
            )
        }
        let messages = try await fetchMetadata(for: window)
        let hasOlder = (uidIndex.first ?? lowest) < lowest
        return MailboxPage(
            messages: messages,
            nextCursor: hasOlder ? "\(validity):\(lowest)" : nil,
            newestCursor: isHeadLoad ? "\(validity):\(highest)" : nil
        )
    }

    private func performFetchInboxUpdates(newerThan cursor: String) async throws -> MailboxPage {
        guard account != nil else { throw GmailIMAPError.missingCredential }
        let validity = try await selectInbox()
        guard let boundary = Self.cursorUID(cursor, validity: validity) else {
            // UIDVALIDITY changed. A bounded head page is the new baseline; its
            // fresh cursor is committed after the local page upsert. The old UID
            // namespace must also be reconciled out of the local inbox cache.
            let head = try await performFetchInboxPage(after: nil)
            return MailboxPage(
                messages: head.messages,
                nextCursor: head.nextCursor,
                newestCursor: head.newestCursor,
                hasMoreUpdates: head.hasMoreUpdates,
                removedMessageKeys: head.removedMessageKeys,
                requiresInboxReconcile: true
            )
        }
        guard boundary < UInt32.max else {
            return MailboxPage(messages: [], nextCursor: nil, newestCursor: nil)
        }
        let search = try await transport.execute("UID SEARCH UID \(boundary + 1):*")
        // RFC 3501 `m:*` still returns the last message when m exceeds the highest UID,
        // so the boundary is re-applied here.
        let fresh = Self.parseUIDs(search).sorted().filter { $0 > boundary }
        let window = Array(fresh.prefix(MailboxPagingPolicy.pageSize))
        guard let newest = window.last else {
            return MailboxPage(messages: [], nextCursor: nil, newestCursor: nil)
        }
        if indexValidity == validity {
            uidIndex = Array(Set(uidIndex).union(window)).sorted()
        }
        let messages = try await fetchMetadata(for: window)
        return MailboxPage(
            messages: messages,
            nextCursor: nil,
            newestCursor: "\(validity):\(newest)",
            hasMoreUpdates: fresh.count > window.count
        )
    }

    private func performFetchInboxMessageIDs() async throws -> Set<String> {
        guard account != nil else { throw GmailIMAPError.missingCredential }
        _ = try await refreshUIDIndex()
        return Set(uidIndex.map(String.init))
    }

    private func performFetchMessageContent(messageID: String) async throws -> MailboxMessageContent {
        guard account != nil else { throw GmailIMAPError.missingCredential }
        let uid = try Self.uid(from: messageID)
        let structureLines = try await transport.execute("UID FETCH \(uid) (BODYSTRUCTURE)")

        let parts: [IMAPTextBody.Part]
        do {
            parts = try IMAPTextBody.select(from: structureLines, uid: uid)
        } catch IMAPTextBodyError.noReadableText {
            throw GmailIMAPError.noSelectableTextPart
        }
        let fetchCmd = "UID FETCH \(uid) (UID FLAGS INTERNALDATE X-GM-MSGID X-GM-THRID BODY.PEEK[HEADER] \(IMAPTextBody.fetchAttributes(parts)))"
        let responseLines = try await transport.execute(fetchCmd)
        let lines = IMAPTextBody.ownedResponses(responseLines, uid: uid)
        let decoded = try IMAPTextBody.decode(parts, from: lines)
        let topHeader = lines.compactMap { Self.captureLiteral(in: $0, afterAttribute: "BODY[HEADER]") }.first
        let finalHtml = decoded.html
        let finalText = decoded.text

        let records = Self.parseRecords(lines)
        guard let fallbackRecord = records.first(where: { $0.uid == uid }) else {
            throw GmailIMAPError.invalidResponse
        }
        let topHeaderFields = topHeader.map { Self.parseHeadersAndBody($0).headers } ?? [:]
        let record = IMAPMessageRecord(
            uid: fallbackRecord.uid,
            gmailMessageID: fallbackRecord.gmailMessageID,
            threadID: fallbackRecord.threadID,
            subject: MIMETextDecoder.decodeRFC2047(
                topHeaderFields["subject"] ?? fallbackRecord.subject
            ),
            from: MIMETextDecoder.decodeRFC2047(
                topHeaderFields["from"] ?? fallbackRecord.from
            ),
            messageID: topHeaderFields["message-id"] ?? fallbackRecord.messageID,
            receivedAt: topHeaderFields["date"].flatMap(Self.parseDate)
                ?? fallbackRecord.receivedAt,
            isRead: fallbackRecord.isRead,
            body: finalText
        )

        let metadata = metadata(record, snippet: String(finalText.prefix(200)))
        return MailboxMessageContent(metadata: metadata, body: finalText, htmlBody: finalHtml)
    }


    // MARK: - Metadata + category resolution

    private func fetchMetadata(for uids: [UInt32]) async throws -> [MailboxMessageMetadata] {
        guard let lowest = uids.first, let highest = uids.last else { return [] }
        let range = uids.map(String.init).joined(separator: ",")
        let lines = try await transport.execute(
            "UID FETCH \(range) \(Self.metadataFetchAttributes)"
        )
        try await resolveCategoryLabels(lowest: lowest, highest: highest, window: Set(uids))
        return Self.parseRecords(lines).map { metadata($0) }
    }

    /// Gmail's inbox tabs are not IMAP flags. `X-GM-RAW` is the documented path for
    /// Gmail search syntax, including `category:`. Each query is scoped to the UID
    /// window just fetched so it never scans the whole mailbox.
    private func resolveCategoryLabels(
        lowest: UInt32,
        highest: UInt32,
        window: Set<UInt32>
    ) async throws {
        var resolved = Dictionary(uniqueKeysWithValues: window.map { ($0, [String]()) })
        for entry in Self.categoryQueries {
            let lines = try await transport.execute(
                "UID SEARCH UID \(lowest):\(highest) X-GM-RAW \"\(entry.query)\""
            )
            for uid in Self.parseUIDs(lines) where window.contains(uid) {
                if !resolved[uid, default: []].contains(entry.label) {
                    resolved[uid, default: []].append(entry.label)
                }
            }
        }
        for uid in window {
            categoryLabelsByUID[uid] = resolved[uid] ?? []
        }
    }

    private struct CategoryQuery: Sendable {
        let query: String
        let label: String
    }

    /// `nonisolated` because the app target defaults to MainActor isolation and this
    /// table is read from inside the actor.
    private nonisolated static let categoryQueries: [CategoryQuery] = [
        CategoryQuery(query: "category:primary", label: "CATEGORY_PERSONAL"),
        CategoryQuery(query: "category:promotions", label: "CATEGORY_PROMOTIONS"),
        CategoryQuery(query: "category:social", label: "CATEGORY_SOCIAL"),
        CategoryQuery(query: "category:updates", label: "CATEGORY_UPDATES"),
        CategoryQuery(query: "category:forums", label: "CATEGORY_FORUMS")
    ]

    private func metadata(
        _ record: IMAPMessageRecord,
        snippet: String? = nil
    ) -> MailboxMessageMetadata {
        // A resolved UID yields the full Gmail-API-shaped label set; an unresolved one
        // yields [] so MailboxLocalStore keeps whatever labels are already stored.
        var labels: [String] = []
        if let categories = categoryLabelsByUID[record.uid] {
            labels = ["INBOX"] + (record.isRead ? [] : ["UNREAD"]) + categories
        }
        return MailboxMessageMetadata(
            provider: .gmail,
            providerMessageID: String(record.uid),
            providerGlobalMessageID: record.gmailMessageID,
            sourceAccountNamespace: account ?? "",
            threadID: record.threadID,
            subject: record.subject,
            from: record.from,
            snippet: snippet ?? String(record.body.prefix(200)),
            receivedAt: record.receivedAt,
            isRead: record.isRead,
            isInInbox: true,
            gmailLabelIDs: labels,
            outlookInferenceClassificationRawValue: "",
            providerCategoryNames: [],
            providerFolderID: "INBOX"
        )
    }

    // MARK: - Wire parsing


    private nonisolated static func parseUIDs(_ lines: [String]) -> [UInt32] {
        IMAPWireSyntax.searchUIDs(lines)
    }

    private nonisolated static func parseRecords(_ lines: [String]) -> [IMAPMessageRecord] {
        lines.compactMap { line -> IMAPMessageRecord? in
            let syntax = IMAPWireSyntax.protocolText(line)
            guard IMAPWireSyntax.isFetch(syntax),
                  let uid = captureToken("UID", in: syntax).flatMap({ IMAPWireSyntax.positiveDecimal($0, as: UInt32.self) }),
                  let gmailID = captureToken("X-GM-MSGID", in: syntax),
                  IMAPWireSyntax.positiveDecimal(gmailID, as: UInt64.self) != nil else { return nil }
            let thread = captureToken("X-GM-THRID", in: syntax) ?? ""
            let literal = captureLiteral(in: line) ?? ""
            let parsed = parseHeadersAndBody(literal)
            let body = line.contains("BODY[TEXT]") ? literal : parsed.body
            let isRead = IMAPWireSyntax.hasSeenFlag(syntax)
            return IMAPMessageRecord(
                uid: uid,
                gmailMessageID: gmailID,
                threadID: thread,
                subject: MIMETextDecoder.decodeRFC2047(parsed.headers["subject"] ?? ""),
                from: MIMETextDecoder.decodeRFC2047(parsed.headers["from"] ?? ""),
                messageID: parsed.headers["message-id"] ?? "",
                receivedAt: parsed.headers["date"].flatMap { Self.parseDate($0) }
                    ?? Self.parseIMAPInternalDate(in: line)
                    ?? Date(),
                isRead: isRead,
                body: body
            )
        }
    }

    private nonisolated static func parseHeadersAndBody(_ literal: String) -> (headers: [String: String], body: String) {
        let normalized = literal.replacingOccurrences(of: "\r\n", with: "\n")
        let parts = normalized.split(separator: "\n\n", maxSplits: 1, omittingEmptySubsequences: false)
        let headerBlock = String(parts.first ?? "")
        let body = parts.count == 2 ? String(parts[1]) : ""
        var headers: [String: String] = [:]
        var current: String?
        for rawLine in headerBlock.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if rawLine.first == " " || rawLine.first == "\t", let current {
                headers[current, default: ""] += " " + rawLine.trimmingCharacters(in: .whitespaces)
            } else if let separator = rawLine.firstIndex(of: ":") {
                let key = rawLine[..<separator].lowercased()
                headers[key] = rawLine[rawLine.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                current = key
            }
        }
        return (headers, body)
    }

    private nonisolated static func parseDate(_ value: String) -> Date? {
        let formats = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "d-MMM-yyyy HH:mm:ss Z",
            "dd-MMM-yyyy HH:mm:ss Z"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return date
            }
        }
        return nil
    }

    private nonisolated static func parseIMAPInternalDate(in line: String) -> Date? {
        guard let marker = line.range(of: #"INTERNALDATE\s+""#, options: .regularExpression),
              let end = line[marker.upperBound...].firstIndex(of: "\"")
        else {
            return nil
        }
        return parseDate(String(line[marker.upperBound..<end]))
    }

    private nonisolated static func captureLiteral(in line: String) -> String? {
        IMAPWireSyntax.literal(line)?.text
    }

    private nonisolated static func captureLiteral(in line: String, afterAttribute attribute: String) -> String? {
        IMAPWireSyntax.literal(line, attribute: attribute)?.text
    }


    private nonisolated static func parseRecord(_ lines: [String]) -> IMAPMessageRecord? {
        parseRecords(lines).first
    }

    private nonisolated static func captureToken(_ token: String, in line: String) -> String? {
        IMAPWireSyntax.token(token, in: line)
    }
}

/// Protocol metadata must never be read from quoted strings or message literals.
/// Shared by both providers so UID identity checks use the same wire boundary.
nonisolated enum IMAPWireSyntax {
    static func positiveDecimal<T: FixedWidthInteger & UnsignedInteger>(_ value: String, as: T.Type) -> T? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = T(value), number > 0 else { return nil }
        return number
    }

    static func protocolText(_ line: String) -> String {
        scan(line).syntax
    }

    static func literal(_ line: String, attribute: String? = nil) -> (text: String, length: Int)? {
        let result = scan(line, attribute: attribute, captureLiteral: true)
        guard let text = result.literal else { return nil }
        return (text, result.length)
    }

    private static func scan(_ line: String, attribute: String? = nil, captureLiteral: Bool = false)
        -> (syntax: String, literal: String?, length: Int) {
        let bytes = line.utf8
        var index = bytes.startIndex
        var syntax = ""
        var literal: String?
        var literalLength = 0
        var quoted = false
        var escaped = false
        while index < bytes.endIndex {
            let byte = bytes[index]
            let next = bytes.index(after: index)
            if !quoted && byte == 123 {
                var markerEnd = next
                while markerEnd < bytes.endIndex, (48...57).contains(bytes[markerEnd]) {
                    bytes.formIndex(after: &markerEnd)
                }
                guard markerEnd > next, markerEnd < bytes.endIndex, bytes[markerEnd] == 125,
                      let length = Int(String(decoding: bytes[next..<markerEnd], as: UTF8.self)),
                      length <= IMAPResponseDecoder.maximumLiteralBytes else { break }
                let start = bytes.index(after: markerEnd)
                let end = bytes.index(start, offsetBy: length, limitedBy: bytes.endIndex) ?? bytes.endIndex
                let matchesAttribute = attribute.map {
                    syntax.range(of: NSRegularExpression.escapedPattern(for: $0) + #"(?:<[0-9]+>)?\s*$"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
                } ?? true
                if captureLiteral && literal == nil && matchesAttribute {
                    literal = String(decoding: bytes[start..<end], as: UTF8.self)
                    literalLength = length
                }
                syntax.append(" ")
                index = end
                continue
            }
            if escaped {
                escaped = false
                syntax.append(" ")
            } else if quoted && byte == 92 {
                escaped = true
                syntax.append(" ")
            } else if byte == 34 {
                quoted.toggle()
                syntax.append(" ")
            } else {
                syntax.unicodeScalars.append(UnicodeScalar(quoted || byte > 127 ? 32 : byte))
            }
            index = next
        }
        return (syntax, literal, literalLength)
    }

    static func token(_ name: String, in line: String) -> String? {
        let text = protocolText(line)
        let pattern = "(?i)(?:^|[ (])" + NSRegularExpression.escapedPattern(for: name)
            + #" +([0-9]+)(?=[ )\]]|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func isFetch(_ text: String) -> Bool {
        text.range(of: #"^\* [1-9][0-9]* FETCH \("#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func hasSeenFlag(_ text: String) -> Bool {
        guard let range = text.range(of: #"(?i)(?:^|[ (])FLAGS +\([^)]*\)"#, options: .regularExpression) else { return false }
        return text[range].split(whereSeparator: { $0 == " " || $0 == "(" || $0 == ")" })
            .contains { $0.caseInsensitiveCompare("\\Seen") == .orderedSame }
    }

    static func uidValidity(_ lines: [String]) -> String? {
        for line in lines {
            guard line.range(of: #"^\* OK \[UIDVALIDITY [0-9]+\](?: |$)"#, options: [.regularExpression, .caseInsensitive]) != nil,
                  let value = token("UIDVALIDITY", in: line.replacingOccurrences(of: "[", with: " ")),
                  let validity = positiveDecimal(value, as: UInt32.self) else { continue }
            return String(validity)
        }
        return nil
    }

    /// SELECT must explicitly report EXISTS; a missing count is not an empty mailbox.
    static func messageCount(_ lines: [String]) -> UInt32? {
        for line in lines.reversed() {
            let tokens = line.split(separator: " ")
            guard tokens.count == 3, tokens[0] == "*", tokens[2].uppercased() == "EXISTS" else { continue }
            guard !tokens[1].isEmpty, tokens[1].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return UInt32(tokens[1])
        }
        return nil
    }

    static func searchUIDs(_ lines: [String]) -> [UInt32] {
        var result = Set<UInt32>()
        for line in lines {
            let tokens = line.split(separator: " ")
            guard tokens.count >= 2, tokens[0] == "*", tokens[1].uppercased() == "SEARCH" else { continue }
            for token in tokens.dropFirst(2) {
                guard let uid = positiveDecimal(String(token), as: UInt32.self) else { continue }
                result.insert(uid)
            }
        }
        return result.sorted()
    }
}
