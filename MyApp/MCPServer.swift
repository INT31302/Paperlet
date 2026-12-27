#if os(macOS)
import AppKit
import Foundation
import Network
import Observation

@MainActor
@Observable
final class PaperletMCPServer {
    enum State: Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case error(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    static let shared = PaperletMCPServer()
    static let defaultPort: UInt16 = 41923

    private static let enabledKey = "mcp.serverEnabled"
    private static let portKey = "mcp.serverPort"
    private static let supportedProtocolVersions: [String] = [
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05"
    ]

    var state: State = .stopped
    var lastRequestAt: Date?
    var requestCount: Int = 0

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                start()
            } else {
                stop()
            }
        }
    }

    var port: UInt16 {
        didSet {
            guard port != oldValue else { return }
            UserDefaults.standard.set(Int(port), forKey: Self.portKey)
            if isEnabled {
                restart()
            }
        }
    }

    var endpointURLString: String {
        "http://127.0.0.1:\(activePort)/mcp"
    }

    var activePort: UInt16 {
        if case .running(let runningPort) = state {
            return runningPort
        }
        return port
    }

    var statusLabel: String {
        switch state {
        case .stopped:
            "중지됨"
        case .starting:
            "시작 중…"
        case .running(let runningPort):
            "실행 중 (127.0.0.1:\(runningPort))"
        case .error(let message):
            "오류: \(message)"
        }
    }

    var jsonConfigSnippet: String {
        """
        {
          "mcpServers": {
            "paperlet": {
              "url": "\(endpointURLString)"
            }
          }
        }
        """
    }

    var codexCommandSnippet: String {
        "codex mcp add paperlet --url \(endpointURLString)"
    }

    var codexTomlSnippet: String {
        """
        [mcp_servers.paperlet]
        url = "\(endpointURLString)"
        """
    }

    private weak var store: NoteStore?
    private var openDesktopNoteAction: ((UUID) -> Void)?
    private var closeDesktopNoteAction: ((UUID) -> Void)?
    private var listener: NWListener?
    private var activeConnections: [UUID: MCPHTTPConnection] = [:]
    private var terminatedSessions: Set<String> = []
    private let networkQueue = DispatchQueue(label: "com.paperlet.mcp.network", qos: .userInitiated)

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        }
        let savedPort = defaults.integer(forKey: Self.portKey)
        if (1024...65535).contains(savedPort) {
            self.port = UInt16(savedPort)
        } else {
            self.port = Self.defaultPort
        }
    }

    func attach(store: NoteStore) {
        self.store = store
    }

    func registerWindowActions(
        openDesktopNote: @escaping (UUID) -> Void,
        closeDesktopNote: @escaping (UUID) -> Void
    ) {
        self.openDesktopNoteAction = openDesktopNote
        self.closeDesktopNoteAction = closeDesktopNote
    }

    func startIfEnabled() {
        guard isEnabled else {
            state = .stopped
            return
        }
        start()
    }

    func start() {
        guard listener == nil else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            state = .error("유효하지 않은 포트(\(port))입니다.")
            return
        }

        state = .starting
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let newListener = try NWListener(using: parameters)
            let targetPort = port

            newListener.stateUpdateHandler = { [weak self, weak newListener] newState in
                let serverRef = self
                let listenerRef = newListener
                Task { @MainActor in
                    guard let serverRef, serverRef.listener === listenerRef else { return }
                    switch newState {
                    case .ready:
                        let boundPort = listenerRef?.port?.rawValue ?? targetPort
                        serverRef.state = .running(port: boundPort)
                    case .failed(let error):
                        serverRef.listener?.cancel()
                        serverRef.listener = nil
                        serverRef.state = .error(Self.friendlyErrorMessage(error, port: targetPort))
                    case .waiting(let error):
                        serverRef.state = .error(Self.friendlyErrorMessage(error, port: targetPort))
                    case .cancelled:
                        if serverRef.listener === listenerRef {
                            serverRef.listener = nil
                            if case .error = serverRef.state {
                                break
                            }
                            serverRef.state = .stopped
                        }
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] nwConnection in
                let serverRef = self
                Task { @MainActor in
                    serverRef?.acceptConnection(nwConnection)
                }
            }

            listener = newListener
            newListener.start(queue: networkQueue)
        } catch {
            state = .error("서버를 시작하지 못했습니다: \(error.localizedDescription)")
        }
    }

    func stop() {
        let currentListener = listener
        listener = nil
        currentListener?.stateUpdateHandler = nil
        currentListener?.newConnectionHandler = nil
        currentListener?.cancel()

        let connections = activeConnections.values
        activeConnections.removeAll()
        for connection in connections {
            connection.cancel()
        }

        state = .stopped
    }

    func restart() {
        stop()
        if isEnabled {
            start()
        }
    }

    private func acceptConnection(_ nwConnection: NWConnection) {
        let id = UUID()
        let connection = MCPHTTPConnection(
            id: id,
            connection: nwConnection,
            queue: networkQueue,
            onRequest: { [weak self] request in
                guard let self else {
                    return MCPHTTPResponse.json(status: 503, body: ["error": "Server unavailable"])
                }
                return await self.handleHTTPRequest(request)
            },
            onClose: { [weak self] closedID in
                let serverRef = self
                Task { @MainActor in
                    serverRef?.activeConnections.removeValue(forKey: closedID)
                }
            }
        )
        activeConnections[id] = connection
        connection.start()
    }

    private static func friendlyErrorMessage(_ error: NWError, port: UInt16) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return "포트 \(port)이 이미 사용 중입니다. 다른 포트를 선택해 주세요."
        }
        return error.localizedDescription
    }

    // MARK: - HTTP Routing

    private func handleHTTPRequest(_ request: MCPHTTPRequest) async -> MCPHTTPResponse {
        guard Self.isAllowedHost(request.header("host")) else {
            return MCPHTTPResponse.json(
                status: 403,
                body: ["error": "Forbidden host header"]
            )
        }

        if let origin = request.header("origin"), !Self.isAllowedOrigin(origin) {
            return MCPHTTPResponse.json(
                status: 403,
                body: ["error": "Forbidden origin"]
            )
        }

        let path = request.pathWithoutQuery

        if request.method == "OPTIONS" {
            return MCPHTTPResponse(
                status: 204,
                headers: Self.corsHeaders(origin: request.header("origin")),
                body: Data()
            )
        }

        if request.method == "GET", path == "/health" {
            return MCPHTTPResponse.json(
                status: 200,
                headers: Self.corsHeaders(origin: request.header("origin")),
                body: [
                    "status": "ok",
                    "name": "paperlet",
                    "version": AppUpdater.shared.currentVersion,
                    "endpoint": "/mcp"
                ]
            )
        }

        guard path == "/mcp" || path == "/" else {
            return MCPHTTPResponse.json(
                status: 404,
                headers: Self.corsHeaders(origin: request.header("origin")),
                body: ["error": "Not found. Use POST /mcp"]
            )
        }

        var baseHeaders = Self.corsHeaders(origin: request.header("origin"))

        switch request.method {
        case "GET":
            baseHeaders["Allow"] = "POST, DELETE, OPTIONS"
            return MCPHTTPResponse.json(
                status: 405,
                headers: baseHeaders,
                body: ["error": "SSE stream not offered on GET; use POST /mcp"]
            )
        case "DELETE":
            if let sessionID = request.header("mcp-session-id"), !sessionID.isEmpty {
                terminatedSessions.insert(sessionID)
            }
            return MCPHTTPResponse(status: 204, headers: baseHeaders, body: Data())
        case "POST":
            return handleMCPPost(request, baseHeaders: baseHeaders)
        default:
            baseHeaders["Allow"] = "POST, DELETE, OPTIONS"
            return MCPHTTPResponse.json(
                status: 405,
                headers: baseHeaders,
                body: ["error": "Method not allowed"]
            )
        }
    }

    private func handleMCPPost(_ request: MCPHTTPRequest, baseHeaders: [String: String]) -> MCPHTTPResponse {
        var headers = baseHeaders
        let incomingSessionID = request.header("mcp-session-id")?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let incomingSessionID, !incomingSessionID.isEmpty, terminatedSessions.contains(incomingSessionID) {
            return MCPHTTPResponse.json(
                status: 404,
                headers: headers,
                body: Self.jsonRPCError(id: NSNull(), code: -32001, message: "Session terminated")
            )
        }

        guard !request.body.isEmpty else {
            return MCPHTTPResponse.json(
                status: 400,
                headers: headers,
                body: Self.jsonRPCError(id: NSNull(), code: -32700, message: "Empty request body")
            )
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: request.body, options: [])
        } catch {
            return MCPHTTPResponse.json(
                status: 400,
                headers: headers,
                body: Self.jsonRPCError(id: NSNull(), code: -32700, message: "Invalid JSON: \(error.localizedDescription)")
            )
        }

        lastRequestAt = Date()
        requestCount += 1

        if let batch = parsed as? [Any] {
            guard !batch.isEmpty else {
                return MCPHTTPResponse.json(
                    status: 400,
                    headers: headers,
                    body: Self.jsonRPCError(id: NSNull(), code: -32600, message: "Empty JSON-RPC batch")
                )
            }
            var responses: [[String: Any]] = []
            var assignedSessionID = incomingSessionID
            for element in batch {
                guard let message = element as? [String: Any] else {
                    responses.append(Self.jsonRPCError(id: NSNull(), code: -32600, message: "Invalid Request"))
                    continue
                }
                let result = processJSONRPCMessage(message, sessionID: &assignedSessionID)
                if let response = result {
                    responses.append(response)
                }
            }
            if let assignedSessionID, !assignedSessionID.isEmpty {
                headers["Mcp-Session-Id"] = assignedSessionID
            }
            if responses.isEmpty {
                return MCPHTTPResponse(status: 202, headers: headers, body: Data())
            }
            return MCPHTTPResponse.jsonArray(status: 200, headers: headers, body: responses)
        }

        guard let message = parsed as? [String: Any] else {
            return MCPHTTPResponse.json(
                status: 400,
                headers: headers,
                body: Self.jsonRPCError(id: NSNull(), code: -32600, message: "Invalid Request")
            )
        }

        var assignedSessionID = incomingSessionID
        let response = processJSONRPCMessage(message, sessionID: &assignedSessionID)
        if let assignedSessionID, !assignedSessionID.isEmpty {
            headers["Mcp-Session-Id"] = assignedSessionID
        }
        if let response {
            return MCPHTTPResponse.json(status: 200, headers: headers, body: response)
        } else {
            return MCPHTTPResponse(status: 202, headers: headers, body: Data())
        }
    }

    // MARK: - JSON-RPC 2.0 Dispatch

    private func processJSONRPCMessage(_ message: [String: Any], sessionID: inout String?) -> [String: Any]? {
        let id = message["id"]
        let isNotification = (id == nil)

        guard (message["jsonrpc"] as? String) == "2.0",
              let method = message["method"] as? String else {
            if isNotification { return nil }
            return Self.jsonRPCError(id: id ?? NSNull(), code: -32600, message: "Invalid JSON-RPC 2.0 request")
        }

        let params = message["params"] as? [String: Any] ?? [:]

        // Notifications do not expect a JSON-RPC response body.
        if isNotification {
            return nil
        }

        let requestID = id ?? NSNull()

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiatedVersion: String
            if let requestedVersion, Self.supportedProtocolVersions.contains(requestedVersion) {
                negotiatedVersion = requestedVersion
            } else {
                negotiatedVersion = "2025-03-26"
            }

            if sessionID == nil || sessionID?.isEmpty == true {
                sessionID = UUID().uuidString
            }

            let result: [String: Any] = [
                "protocolVersion": negotiatedVersion,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false]
                ],
                "serverInfo": [
                    "name": "paperlet",
                    "title": "Paperlet Sticky Notes",
                    "version": AppUpdater.shared.currentVersion
                ],
                "instructions": "Paperlet is a macOS Markdown sticky notes app. Use these tools to read, search, create, update, toggle checklist items, delete notes, and open or close floating desktop sticky windows."
            ]
            return Self.jsonRPCResult(id: requestID, result: result)

        case "ping":
            return Self.jsonRPCResult(id: requestID, result: [:])

        case "tools/list":
            return Self.jsonRPCResult(id: requestID, result: ["tools": Self.toolDefinitions()])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return Self.jsonRPCError(id: requestID, code: -32602, message: "Missing required parameter: name")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = executeTool(name: toolName, arguments: arguments)
            return Self.jsonRPCResult(id: requestID, result: toolResult)

        case "resources/list":
            return Self.jsonRPCResult(id: requestID, result: ["resources": listResources()])

        case "resources/read":
            guard let uri = params["uri"] as? String else {
                return Self.jsonRPCError(id: requestID, code: -32602, message: "Missing required parameter: uri")
            }
            switch readResource(uri: uri) {
            case .success(let contents):
                return Self.jsonRPCResult(id: requestID, result: ["contents": contents])
            case .failure(let error):
                return Self.jsonRPCError(id: requestID, code: -32002, message: error.localizedDescription)
            }

        case "prompts/list":
            return Self.jsonRPCResult(id: requestID, result: ["prompts": []])

        default:
            return Self.jsonRPCError(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - MCP Resources

    private func listResources() -> [[String: Any]] {
        guard let store else { return [] }
        var resources: [[String: Any]] = [
            [
                "uri": "paperlet://notes",
                "name": "All Paperlet Notes",
                "description": "JSON summary of all sticky notes in Paperlet",
                "mimeType": "application/json"
            ]
        ]

        let desktopIDs = Set(store.desktopNoteIDs)
        for note in store.notes {
            let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = title.isEmpty ? "Untitled Note (\(note.color.rawValue))" : title
            var desc = "Color: \(note.color.rawValue)"
            if note.pinned { desc += ", pinned" }
            if desktopIDs.contains(note.id) { desc += ", open on desktop" }
            resources.append([
                "uri": "paperlet://notes/\(note.id.uuidString)",
                "name": displayName,
                "description": desc,
                "mimeType": "text/markdown"
            ])
        }
        return resources
    }

    private func readResource(uri: String) -> Result<[[String: Any]], MCPToolError> {
        guard let store else {
            return .failure(.unavailable("Paperlet note store is not ready."))
        }

        if uri == "paperlet://notes" {
            let desktopIDs = Set(store.desktopNoteIDs)
            let payload: [String: Any] = [
                "count": store.notes.count,
                "notes": store.notes.map { Self.serializeNote($0, desktopIDs: desktopIDs) }
            ]
            return .success([
                [
                    "uri": uri,
                    "mimeType": "application/json",
                    "text": Self.encodeJSONString(payload)
                ]
            ])
        }

        let prefix = "paperlet://notes/"
        if uri.hasPrefix(prefix) {
            let rawID = String(uri.dropFirst(prefix.count))
            guard let id = UUID(uuidString: rawID),
                  let note = store.notes.first(where: { $0.id == id }) else {
                return .failure(.notFound("Note not found for URI: \(uri)"))
            }
            let markdown = note.title.isEmpty ? note.text : "# \(note.title)\n\n\(note.text)"
            return .success([
                [
                    "uri": uri,
                    "mimeType": "text/markdown",
                    "text": markdown
                ]
            ])
        }

        return .failure(.notFound("Unknown resource URI: \(uri)"))
    }

    // MARK: - MCP Tools

    private func executeTool(name: String, arguments: [String: Any]) -> [String: Any] {
        guard let store else {
            return Self.toolError("Paperlet note store is not initialized.")
        }
        if store.isStorageLocked {
            return Self.toolError("Paperlet encrypted storage is currently locked (Keychain access required). Approve Keychain access in Paperlet and retry.")
        }

        switch name {
        case "list_notes":
            return toolListNotes(store: store, arguments: arguments)
        case "get_note":
            return toolGetNote(store: store, arguments: arguments)
        case "create_note":
            return toolCreateNote(store: store, arguments: arguments)
        case "update_note":
            return toolUpdateNote(store: store, arguments: arguments)
        case "toggle_task":
            return toolToggleTask(store: store, arguments: arguments)
        case "delete_note":
            return toolDeleteNote(store: store, arguments: arguments)
        case "set_desktop_window":
            return toolSetDesktopWindow(store: store, arguments: arguments)
        default:
            return Self.toolError("Unknown tool: \(name)")
        }
    }

    private func toolListNotes(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        let filterRaw = (arguments["filter"] as? String) ?? "all"
        guard let filter = NoteFilter(rawValue: filterRaw) else {
            return Self.toolError("Invalid filter '\(filterRaw)'. Expected one of: all, pinned, tasks, desktop.")
        }

        let colorFilter: NoteColor?
        if let rawColor = arguments["color"] as? String, !rawColor.isEmpty {
            guard let parsedColor = NoteColor(rawValue: rawColor.lowercased()) else {
                return Self.toolError("Invalid color '\(rawColor)'. Expected one of: butter, rose, sage, sky, lavender.")
            }
            colorFilter = parsedColor
        } else {
            colorFilter = nil
        }

        let sortRaw = (arguments["sort"] as? String) ?? "recentlyUpdated"
        guard let sort = NoteSort(rawValue: sortRaw) else {
            return Self.toolError("Invalid sort '\(sortRaw)'. Expected one of: recentlyUpdated, oldest, title, color.")
        }

        let pinnedFirst = (arguments["pinnedFirst"] as? Bool) ?? true
        let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let desktopIDs = Set(store.desktopNoteIDs)
        let filtered = store.notes.filter { note in
            filter.matches(note, desktopIDs: desktopIDs) &&
            (colorFilter == nil || note.color == colorFilter) &&
            (query.isEmpty || note.title.localizedCaseInsensitiveContains(query) || note.text.localizedCaseInsensitiveContains(query))
        }.sorted {
            sort.precedes($0, $1, pinnedFirst: pinnedFirst)
        }

        let payload: [String: Any] = [
            "count": filtered.count,
            "totalCount": store.notes.count,
            "notes": filtered.map { Self.serializeNote($0, desktopIDs: desktopIDs) }
        ]
        return Self.toolSuccess(payload)
    }

    private func toolGetNote(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        guard let idString = arguments["id"] as? String,
              let id = UUID(uuidString: idString) else {
            return Self.toolError("Invalid or missing 'id' (expected UUID string).")
        }
        guard let note = store.notes.first(where: { $0.id == id }) else {
            return Self.toolError("Note not found: \(idString)")
        }
        let desktopIDs = Set(store.desktopNoteIDs)
        return Self.toolSuccess(Self.serializeNote(note, desktopIDs: desktopIDs))
    }

    private func toolCreateNote(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        let title = (arguments["title"] as? String) ?? ""
        let text = (arguments["text"] as? String) ?? ""
        let pinned = (arguments["pinned"] as? Bool) ?? false
        let openOnDesktop = (arguments["openOnDesktop"] as? Bool) ?? false

        let color: NoteColor
        if let rawColor = arguments["color"] as? String, !rawColor.isEmpty {
            guard let parsedColor = NoteColor(rawValue: rawColor.lowercased()) else {
                return Self.toolError("Invalid color '\(rawColor)'. Expected one of: butter, rose, sage, sky, lavender.")
            }
            color = parsedColor
        } else {
            color = .butter
        }

        let created = store.add(title: title, color: color, pinned: pinned, text: text)
        if openOnDesktop {
            openDesktopNoteAction?(created.id)
        }

        let desktopIDs = Set(store.desktopNoteIDs)
        var result = Self.serializeNote(created, desktopIDs: desktopIDs)
        if openOnDesktop {
            result["desktopWindowRequested"] = true
        }
        return Self.toolSuccess(result)
    }

    private func toolUpdateNote(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        guard let idString = arguments["id"] as? String,
              let id = UUID(uuidString: idString) else {
            return Self.toolError("Invalid or missing 'id' (expected UUID string).")
        }
        guard var note = store.notes.first(where: { $0.id == id }) else {
            return Self.toolError("Note not found: \(idString)")
        }

        if let title = arguments["title"] as? String {
            note.title = title
        }
        if let text = arguments["text"] as? String {
            note.text = text
        }
        if let appendText = arguments["appendText"] as? String, !appendText.isEmpty {
            if note.text.isEmpty {
                note.text = appendText
            } else if note.text.hasSuffix("\n") {
                note.text += appendText
            } else {
                note.text += "\n" + appendText
            }
        }
        if let rawColor = arguments["color"] as? String {
            guard let parsedColor = NoteColor(rawValue: rawColor.lowercased()) else {
                return Self.toolError("Invalid color '\(rawColor)'. Expected one of: butter, rose, sage, sky, lavender.")
            }
            note.color = parsedColor
        }
        if let pinned = arguments["pinned"] as? Bool {
            note.pinned = pinned
        }

        store.update(note)
        let latest = store.notes.first(where: { $0.id == id }) ?? note
        let desktopIDs = Set(store.desktopNoteIDs)
        return Self.toolSuccess(Self.serializeNote(latest, desktopIDs: desktopIDs))
    }

    private func toolToggleTask(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        guard let idString = arguments["id"] as? String,
              let id = UUID(uuidString: idString) else {
            return Self.toolError("Invalid or missing 'id' (expected UUID string).")
        }
        guard var note = store.notes.first(where: { $0.id == id }) else {
            return Self.toolError("Note not found: \(idString)")
        }

        let tasks = note.tasks()
        guard !tasks.isEmpty else {
            return Self.toolError("This note has no Markdown checklist items (- [ ] / - [x]).")
        }

        let targetTask: NoteTask
        if let lineIndex = Self.intValue(arguments["lineIndex"]) {
            guard let match = tasks.first(where: { $0.lineIndex == lineIndex }) else {
                return Self.toolError("No checklist item found at lineIndex \(lineIndex).")
            }
            targetTask = match
        } else if let taskText = (arguments["taskText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !taskText.isEmpty {
            if let exact = tasks.first(where: { $0.text.caseInsensitiveCompare(taskText) == .orderedSame }) {
                targetTask = exact
            } else if let partial = tasks.first(where: { $0.text.localizedCaseInsensitiveContains(taskText) }) {
                targetTask = partial
            } else {
                return Self.toolError("No checklist item matched '\(taskText)'.")
            }
        } else {
            return Self.toolError("Provide either 'lineIndex' or 'taskText' to identify the checklist item.")
        }

        let desiredDone = (arguments["done"] as? Bool) ?? !targetTask.done
        note.setTask(at: targetTask.lineIndex, done: desiredDone)
        store.update(note)

        let latest = store.notes.first(where: { $0.id == id }) ?? note
        let desktopIDs = Set(store.desktopNoteIDs)
        let payload: [String: Any] = [
            "toggledTask": [
                "lineIndex": targetTask.lineIndex,
                "text": targetTask.text,
                "done": desiredDone
            ],
            "note": Self.serializeNote(latest, desktopIDs: desktopIDs)
        ]
        return Self.toolSuccess(payload)
    }

    private func toolDeleteNote(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        guard let idString = arguments["id"] as? String,
              let id = UUID(uuidString: idString) else {
            return Self.toolError("Invalid or missing 'id' (expected UUID string).")
        }
        guard let note = store.notes.first(where: { $0.id == id }) else {
            return Self.toolError("Note not found: \(idString)")
        }

        closeDesktopNoteAction?(id)
        store.delete(note)
        return Self.toolSuccess([
            "deleted": true,
            "id": idString,
            "title": note.title
        ])
    }

    private func toolSetDesktopWindow(store: NoteStore, arguments: [String: Any]) -> [String: Any] {
        guard let idString = arguments["id"] as? String,
              let id = UUID(uuidString: idString) else {
            return Self.toolError("Invalid or missing 'id' (expected UUID string).")
        }
        guard let note = store.notes.first(where: { $0.id == id }) else {
            return Self.toolError("Note not found: \(idString)")
        }
        guard let open = arguments["open"] as? Bool else {
            return Self.toolError("Missing required boolean parameter 'open'.")
        }

        if let alwaysOnTop = arguments["alwaysOnTop"] as? Bool {
            UserDefaults.standard.set(alwaysOnTop, forKey: "paper.desktopNote.\(id.uuidString).alwaysOnTop")
        }
        if let locked = arguments["locked"] as? Bool {
            UserDefaults.standard.set(locked, forKey: "paper.desktopNote.\(id.uuidString).isLocked")
        }

        if open {
            store.setDesktopNoteOpen(id, isOpen: true)
            openDesktopNoteAction?(id)
        } else {
            store.setDesktopNoteOpen(id, isOpen: false)
            closeDesktopNoteAction?(id)
        }

        let desktopIDs = Set(store.desktopNoteIDs)
        return Self.toolSuccess([
            "id": id.uuidString,
            "open": open,
            "alwaysOnTop": UserDefaults.standard.bool(forKey: "paper.desktopNote.\(id.uuidString).alwaysOnTop"),
            "locked": UserDefaults.standard.bool(forKey: "paper.desktopNote.\(id.uuidString).isLocked"),
            "note": Self.serializeNote(note, desktopIDs: desktopIDs)
        ])
    }

    // MARK: - Tool Schemas & Helpers

    private static func toolDefinitions() -> [[String: Any]] {
        let colorEnum = NoteColor.allCases.map(\.rawValue)
        return [
            [
                "name": "list_notes",
                "description": "List and search Paperlet sticky notes with optional filter, color, search query, and sort order.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "filter": [
                            "type": "string",
                            "enum": ["all", "pinned", "tasks", "desktop"],
                            "description": "Note filter category (default: all)."
                        ],
                        "color": [
                            "type": "string",
                            "enum": colorEnum,
                            "description": "Filter by sticky note color."
                        ],
                        "query": [
                            "type": "string",
                            "description": "Case-insensitive search text matching title or body."
                        ],
                        "sort": [
                            "type": "string",
                            "enum": ["recentlyUpdated", "oldest", "title", "color"],
                            "description": "Sort order (default: recentlyUpdated)."
                        ],
                        "pinnedFirst": [
                            "type": "boolean",
                            "description": "Keep pinned notes at the top (default: true)."
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "get_note",
                "description": "Get full details of a single Paperlet sticky note by UUID, including parsed checklist items with line indices.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "UUID of the note."
                        ]
                    ],
                    "required": ["id"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "create_note",
                "description": "Create a new sticky note in Paperlet with Markdown text, optional color, pin state, and optional desktop window.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "title": [
                            "type": "string",
                            "description": "Title of the sticky note."
                        ],
                        "text": [
                            "type": "string",
                            "description": "Markdown body text (supports headings, lists, - [ ] tasks, quotes, inline styles)."
                        ],
                        "color": [
                            "type": "string",
                            "enum": colorEnum,
                            "description": "Sticky note color (default: butter)."
                        ],
                        "pinned": [
                            "type": "boolean",
                            "description": "Pin note to the top of the board (default: false)."
                        ],
                        "openOnDesktop": [
                            "type": "boolean",
                            "description": "Also pop the new note out as a floating desktop sticky window (default: false)."
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "update_note",
                "description": "Update an existing Paperlet sticky note's title, Markdown text, appended text, color, or pin state.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "UUID of the note to update."
                        ],
                        "title": [
                            "type": "string",
                            "description": "New title."
                        ],
                        "text": [
                            "type": "string",
                            "description": "Replacement Markdown body text."
                        ],
                        "appendText": [
                            "type": "string",
                            "description": "Markdown text to append to the end of the note on a new line."
                        ],
                        "color": [
                            "type": "string",
                            "enum": colorEnum,
                            "description": "New sticky note color."
                        ],
                        "pinned": [
                            "type": "boolean",
                            "description": "Updated pinned state."
                        ]
                    ],
                    "required": ["id"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "toggle_task",
                "description": "Check, uncheck, or toggle a Markdown checklist item (- [ ] / - [x]) inside a Paperlet note.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "UUID of the note."
                        ],
                        "lineIndex": [
                            "type": "integer",
                            "description": "0-based line index of the checklist item (returned by list_notes/get_note)."
                        ],
                        "taskText": [
                            "type": "string",
                            "description": "Checklist item text to match if lineIndex is not provided."
                        ],
                        "done": [
                            "type": "boolean",
                            "description": "Explicit target state (true for checked, false for unchecked). Omit to flip."
                        ]
                    ],
                    "required": ["id"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "delete_note",
                "description": "Permanently delete a Paperlet sticky note by UUID.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "UUID of the note to delete."
                        ]
                    ],
                    "required": ["id"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "set_desktop_window",
                "description": "Open or close a note as a floating desktop sticky window, and optionally configure always-on-top and edit lock.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": [
                            "type": "string",
                            "description": "UUID of the note."
                        ],
                        "open": [
                            "type": "boolean",
                            "description": "True to show the note on the desktop; false to close its desktop window."
                        ],
                        "alwaysOnTop": [
                            "type": "boolean",
                            "description": "Optional: float the desktop window above other apps."
                        ],
                        "locked": [
                            "type": "boolean",
                            "description": "Optional: lock desktop window editing while keeping checklist toggles active."
                        ]
                    ],
                    "required": ["id", "open"],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func serializeNote(_ note: StickyNote, desktopIDs: Set<UUID>) -> [String: Any] {
        let tasks = note.tasks().map { task -> [String: Any] in
            [
                "lineIndex": task.lineIndex,
                "text": task.text,
                "done": task.done
            ]
        }
        return [
            "id": note.id.uuidString,
            "title": note.title,
            "text": note.text,
            "color": note.color.rawValue,
            "colorName": note.color.name,
            "pinned": note.pinned,
            "isDesktopOpen": desktopIDs.contains(note.id),
            "updatedAt": isoFormatter.string(from: note.updatedAt),
            "tasks": tasks
        ]
    }

    private static func toolSuccess(_ payload: [String: Any]) -> [String: Any] {
        [
            "content": [
                [
                    "type": "text",
                    "text": encodeJSONString(payload)
                ]
            ],
            "isError": false
        ]
    }

    private static func toolError(_ message: String) -> [String: Any] {
        [
            "content": [
                [
                    "type": "text",
                    "text": message
                ]
            ],
            "isError": true
        ]
    }

    private static func jsonRPCResult(id: Any, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
    }

    private static func jsonRPCError(id: Any, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
    }

    private static func encodeJSONString(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber {
            // Avoid interpreting booleans as integers.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.intValue
        }
        return nil
    }

    // MARK: - Security & CORS Helpers

    private static func isAllowedHost(_ hostHeader: String?) -> Bool {
        guard let raw = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let hostOnly: String
        if raw.hasPrefix("[") {
            if let endBracket = raw.firstIndex(of: "]") {
                hostOnly = String(raw[raw.index(after: raw.startIndex)..<endBracket]).lowercased()
            } else {
                return false
            }
        } else if let colon = raw.firstIndex(of: ":") {
            hostOnly = String(raw[..<colon]).lowercased()
        } else {
            hostOnly = raw.lowercased()
        }
        return hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "::1"
    }

    private static func isAllowedOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func corsHeaders(origin: String?) -> [String: String] {
        var headers: [String: String] = [
            "Access-Control-Allow-Methods": "POST, GET, DELETE, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version",
            "Access-Control-Expose-Headers": "Mcp-Session-Id",
            "Cache-Control": "no-store"
        ]
        if let origin, isAllowedOrigin(origin) {
            headers["Access-Control-Allow-Origin"] = origin
        }
        return headers
    }
}

private enum MCPToolError: LocalizedError {
    case unavailable(String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .notFound(let message):
            message
        }
    }
}

// MARK: - Minimal HTTP/1.1 Connection & Parser (Loopback Only)

nonisolated private struct MCPHTTPRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data

    var pathWithoutQuery: String {
        if let q = target.firstIndex(of: "?") {
            return String(target[..<q])
        }
        return target
    }

    func header(_ lowercasedName: String) -> String? {
        headers[lowercasedName.lowercased()]
    }
}

nonisolated private struct MCPHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func json(status: Int, headers: [String: String] = [:], body: [String: Any]) -> MCPHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [])) ?? Data("{}".utf8)
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json; charset=utf-8"
        return MCPHTTPResponse(status: status, headers: allHeaders, body: data)
    }

    static func jsonArray(status: Int, headers: [String: String] = [:], body: [[String: Any]]) -> MCPHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [])) ?? Data("[]".utf8)
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json; charset=utf-8"
        return MCPHTTPResponse(status: status, headers: allHeaders, body: data)
    }

    func serialize() -> Data {
        var lines = ["HTTP/1.1 \(status) \(Self.reasonPhrase(for: status))"]
        var mergedHeaders = headers
        mergedHeaders["Content-Length"] = "\(body.count)"
        mergedHeaders["Connection"] = "close"
        for (key, value) in mergedHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "OK"
        }
    }
}

nonisolated private enum HTTPParseResult {
    case incomplete
    case complete(MCPHTTPRequest)
    case invalid(status: Int, message: String)
}

nonisolated private enum MCPHTTPParser {
    private static let maxBodyBytes = 4 * 1024 * 1024 // 4 MB
    private static let headerDelimiter = Data("\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8)

    static func parse(_ buffer: Data) -> HTTPParseResult {
        guard let headerEndRange = buffer.range(of: headerDelimiter) else {
            if buffer.count > 64 * 1024 {
                return .invalid(status: 400, message: "Request headers too large")
            }
            return .incomplete
        }

        let headerData = buffer[..<headerEndRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid(status: 400, message: "Malformed HTTP headers")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .invalid(status: 400, message: "Missing request line")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .invalid(status: 400, message: "Malformed request line")
        }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let bodySlice = buffer[headerEndRange.upperBound...]

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           transferEncoding.contains("chunked") {
            switch decodeChunked(Data(bodySlice)) {
            case .incomplete:
                return .incomplete
            case .invalid(let status, let message):
                return .invalid(status: status, message: message)
            case .complete(let decodedBody):
                return .complete(MCPHTTPRequest(method: method, target: target, headers: headers, body: decodedBody))
            }
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsedLength = Int(rawLength), parsedLength >= 0 else {
                return .invalid(status: 400, message: "Invalid Content-Length header")
            }
            contentLength = parsedLength
        } else {
            contentLength = 0
        }

        if contentLength > maxBodyBytes {
            return .invalid(status: 413, message: "Request body exceeds maximum size")
        }

        if bodySlice.count < contentLength {
            return .incomplete
        }

        let body = Data(bodySlice.prefix(contentLength))
        return .complete(MCPHTTPRequest(method: method, target: target, headers: headers, body: body))
    }

    private enum ChunkDecodeResult {
        case incomplete
        case complete(Data)
        case invalid(status: Int, message: String)
    }

    private static func decodeChunked(_ data: Data) -> ChunkDecodeResult {
        var result = Data()
        var index = data.startIndex

        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else {
                return .incomplete
            }
            let sizeData = data[index..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeData, encoding: .ascii) else {
                return .invalid(status: 400, message: "Invalid chunk header")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16), chunkSize >= 0 else {
                return .invalid(status: 400, message: "Malformed chunk size")
            }

            index = lineEnd.upperBound
            if chunkSize == 0 {
                // Ensure final CRLF (or trailing headers ending in CRLF) is present.
                guard data.range(of: crlf, in: index..<data.endIndex) != nil else {
                    return .incomplete
                }
                return .complete(result)
            }

            if result.count + chunkSize > maxBodyBytes {
                return .invalid(status: 413, message: "Chunked request body exceeds maximum size")
            }

            guard data.distance(from: index, to: data.endIndex) >= chunkSize + 2 else {
                return .incomplete
            }

            let chunkEnd = data.index(index, offsetBy: chunkSize)
            result.append(data[index..<chunkEnd])
            let trailingEnd = data.index(chunkEnd, offsetBy: 2)
            guard data[chunkEnd..<trailingEnd] == crlf else {
                return .invalid(status: 400, message: "Missing CRLF after chunk payload")
            }
            index = trailingEnd
        }
    }
}

nonisolated private final class MCPHTTPConnection: @unchecked Sendable {
    let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onRequest: @Sendable (MCPHTTPRequest) async -> MCPHTTPResponse
    private let onClose: @Sendable (UUID) -> Void
    private var buffer = Data()
    private var finished = false

    init(
        id: UUID,
        connection: NWConnection,
        queue: DispatchQueue,
        onRequest: @escaping @Sendable (MCPHTTPRequest) async -> MCPHTTPResponse,
        onClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.onRequest = onRequest
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveMore()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        queue.async { [weak self] in
            self?.finish()
        }
    }

    private func receiveMore() {
        guard !finished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let content, !content.isEmpty {
                self.buffer.append(content)
            }

            switch MCPHTTPParser.parse(self.buffer) {
            case .complete(let request):
                let handler = self.onRequest
                Task {
                    let response = await handler(request)
                    self.queue.async {
                        self.sendAndClose(response)
                    }
                }
            case .invalid(let status, let message):
                let response = MCPHTTPResponse.json(status: status, body: ["error": message])
                self.sendAndClose(response)
            case .incomplete:
                if isComplete || error != nil {
                    self.finish()
                } else {
                    self.receiveMore()
                }
            }
        }
    }

    private func sendAndClose(_ response: MCPHTTPResponse) {
        guard !finished else { return }
        let wireData = response.serialize()
        connection.send(content: wireData, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(id)
    }
}
#endif
