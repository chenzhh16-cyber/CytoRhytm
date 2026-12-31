import Foundation
import Combine
import Network
import Security

// Single-user, stateless Streamable HTTP. A connection carries exactly one
// bounded JSON message. No CORS, web pages, remote interfaces, or path tools.
private final class MCPConnection {
    let socket:NWConnection
    let port:UInt16
    let secret:String
    var handler:((MCPObject)->Void)?
    private var buffer = Data()
    private var finished = false

    init(_ socket:NWConnection,_ port:UInt16,_ secret:String) {
        self.socket = socket; self.port = port; self.secret = secret
    }

    func start() {
        socket.start(queue:.main)
        DispatchQueue.main.asyncAfter(deadline:.now()+30) { [weak self] in self?.socket.cancel() }
        read()
    }

    private func read() {
        socket.receive(minimumIncompleteLength:1,maximumLength:16384) { [weak self] data,_,end,error in
            guard let self, !self.finished else {return}
            guard error == nil, let data, !data.isEmpty else {self.socket.cancel(); return}
            self.buffer.append(data)
            if self.parse() {return}
            if end {self.socket.cancel()} else {self.read()}
        }
    }

    private func parse() -> Bool {
        guard let split = buffer.range(of:Data([13,10,13,10])) else {
            if buffer.count > 16384 {return reply(413)}
            return false
        }
        guard split.lowerBound <= 16384, let header = String(data:buffer[..<split.lowerBound],encoding:.ascii)
        else {return reply(400)}
        let lines = header.components(separatedBy:"\r\n")
        let request = lines[0].split(separator:" ")
        guard request.count == 3, request[1] == "/mcp", request[2] == "HTTP/1.1" else {return reply(404)}
        var fields = [String:String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of:":") else {return reply(400)}
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, fields[key] == nil, !key.contains(where:{$0.isWhitespace}) else {return reply(400)}
            fields[key] = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces)
        }
        guard fields["origin"] == nil, let host = fields["host"],
              ["127.0.0.1:\(port)","localhost:\(port)"].contains(host) else {return reply(403)}
        let actual = (fields["authorization"] ?? "").utf8, expected = ("Bearer " + secret).utf8
        guard actual.count == expected.count, zip(actual,expected).reduce(UInt8(0),{$0 | ($1.0 ^ $1.1)}) == 0
        else {return reply(401)}
        guard request[0] == "POST" else {return reply(405)}
        guard fields["transfer-encoding"] == nil, fields["content-encoding"] == nil,
              fields["content-type"]?.lowercased().split(separator:";").first == "application/json",
              let size = fields["content-length"].flatMap(Int.init), size > 0 else {return reply(400)}
        if let version = fields["mcp-protocol-version"], !MCPService.versions.contains(version) {return reply(400)}
        guard size <= 65536 else {return reply(413)}
        let body = buffer[split.upperBound...]
        guard body.count >= size else {return false}
        guard body.count == size, let message = try? JSONSerialization.jsonObject(with:body) as? MCPObject else {return reply(400)}
        handler?(message)
        return true
    }

    @discardableResult func reply(_ status:Int,_ data:Data = Data()) -> Bool {
        guard !finished else {return true}
        finished = true
        let reason = [200:"OK",202:"Accepted",400:"Bad Request",401:"Unauthorized",403:"Forbidden",
                      404:"Not Found",405:"Method Not Allowed",413:"Content Too Large",429:"Too Many Requests"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nCache-Control: no-store\r\n"
        if status == 401 {head += "WWW-Authenticate: Bearer realm=\"CytoRhytm\"\r\n"}
        if status == 405 {head += "Allow: POST\r\n"}
        if !data.isEmpty {head += "Content-Type: application/json\r\n"}
        head += "Content-Length: \(data.count)\r\n\r\n"
        socket.send(content:Data(head.utf8)+data,completion:.contentProcessed { [weak self] _ in self?.socket.cancel() })
        return true
    }
}

private enum MCPAccessKey {
    static func load(rotate:Bool) throws -> String {
        let query:[String:Any] = [kSecClass as String:kSecClassGenericPassword,
                                  kSecAttrService as String:"org.cytorhytm.desktop.mcp",
                                  kSecAttrAccount as String:"local"]
        var get = query
        get[kSecReturnData as String] = true
        var value:CFTypeRef?
        let status = SecItemCopyMatching(get as CFDictionary,&value)
        if status == errSecSuccess, !rotate, let data = value as? Data, data.count == 32 {
            return data.base64EncodedString()
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {throw Failure("Keychain unavailable")}
        var bytes = [UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes) == errSecSuccess else {throw Failure("Random key unavailable")}
        let data = Data(bytes)
        let change = [kSecValueData as String:data]
        let saved = status == errSecSuccess
            ? SecItemUpdate(query as CFDictionary,change as CFDictionary)
            : SecItemAdd(query.merging(change){_,new in new} as CFDictionary,nil)
        guard saved == errSecSuccess else {throw Failure("Cannot save MCP key")}
        return data.base64EncodedString()
    }
}

// All listener, access and draft state lives on the main queue. Costly renders
// run serially off it, with a second authorization check before delivery.
final class MCPService:ObservableObject {
    static let versions = ["2025-11-25","2025-06-18","2025-03-26"]
    static let defaultPort = "48639"
    private static let portKey = "mcp.localPort"
    private static let enabledKey = "mcp.enabled"
    private static let namesKey = "mcp.shareNames"
    private static let analysisKey = "mcp.allowAnalysis"
    private static let editingKey = "mcp.allowEditing"
    private let defaults:UserDefaults
    private let loadKey:(Bool) throws -> String
    @Published private(set) var portText:String

    init(defaults:UserDefaults = .standard, loadKey:@escaping (Bool) throws -> String = MCPAccessKey.load) {
        self.loadKey = loadKey
        self.defaults = defaults
        let saved = defaults.string(forKey:Self.portKey) ?? ""
        portText = Self.parsePort(saved) == nil ? Self.defaultPort : saved
        names = defaults.bool(forKey:Self.namesKey)
        analysis = defaults.bool(forKey:Self.analysisKey)
        editing = defaults.bool(forKey:Self.editingKey)
        applyPermissions()
    }

    private static func parsePort(_ text:String) -> UInt16? {
        guard let port = UInt16(text), port >= 1024, String(port) == text else {return nil}
        return port
    }
    var port:UInt16? {Self.parsePort(portText)}
    func editPort(_ text:String) {
        guard !enabled else {return}
        portText = text.trimmingCharacters(in:.whitespacesAndNewlines)
        problem = nil
        if port != nil {defaults.set(portText,forKey:Self.portKey)}
    }
    @Published private(set) var enabled = false
    @Published private(set) var ready = false
    @Published private(set) var problem:String?
    @Published private(set) var calls:[String] = []
    private var commands = MCPCommands()
    @Published var analysis:Bool {didSet {defaults.set(analysis,forKey:Self.analysisKey); applyPermissions()}}
    @Published var editing:Bool {didSet {defaults.set(editing,forKey:Self.editingKey); applyPermissions()}}
    @Published var names:Bool {didSet {defaults.set(names,forKey:Self.namesKey); applyPermissions()}}

    private func applyPermissions() {
        commands.names = names
        commands.analysis = analysis
        commands.editing = editing
    }

    private var listener:NWListener?
    private var clients = [ObjectIdentifier:MCPConnection]()
    private var secret = ""
    private var epoch = UUID()
    private var running:UUID?
    private weak var workspace:Workspace?
    private let work = DispatchQueue(label:"org.cytorhytm.mcp.render",qos:.userInitiated)

    var url:String {"http://127.0.0.1:\(portText)/mcp"}
    var codexConfig:String {
        "[mcp_servers.cytorhytm]\nurl = \"\(url)\"\nhttp_headers = { Authorization = \"Bearer \(secret)\" }"
    }
    var authorization:String {"Bearer " + secret}

    func restore(_ m:Workspace) {
        if defaults.bool(forKey:Self.enabledKey), !enabled {enable(m)}
    }

    func enable(_ m:Workspace,rotate:Bool = false) {
        guard port != nil else {return}
        shutdown()
        do {try start(m,secret:loadKey(rotate))}
        catch {
            stop()
            problem = m.tr("Check Keychain access and the local port.","请检查钥匙串访问权限和本机端口。")
        }
    }

    func start(_ m:Workspace,secret:String) throws {
        guard !enabled, !secret.isEmpty, let port, let endpoint = NWEndpoint.Port(rawValue:port) else {throw Failure("Invalid MCP configuration")}
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host:.ipv4(.loopback),port:endpoint)
        let server = try NWListener(using:parameters)
        listener = server; workspace = m; self.secret = secret
        enabled = true; problem = nil
        m.checkUMAP()
        m.resetMCPProject = { [weak self] in self?.resetProject() }
        server.stateUpdateHandler = { [weak self, weak server] state in
            guard let self, let server, self.listener === server else {return}
            switch state {
            case .ready:
                self.defaults.set(true,forKey:Self.enabledKey)
                self.ready = true
            case .waiting(let error), .failed(let error):
                self.stop()
                if case .posix(.EADDRINUSE) = error {
                    self.problem = m.tr("Port \(port) is in use. Choose another port, then turn sharing on again.",
                                        "端口 \(port) 已被占用。请换一个端口，再开启共享。")
                } else {
                    self.problem = m.tr("Cannot listen on port \(port). Try another port.",
                                        "无法监听端口 \(port)，请尝试其他端口。")
                }
            default:break
            }
        }
        server.newConnectionHandler = { [weak self,weak server] socket in
            guard let self, let server, self.listener === server, self.clients.count < 8 else {socket.cancel();return}
            let client = MCPConnection(socket,port,secret)
            let key = ObjectIdentifier(socket)
            self.clients[key] = client
            socket.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled:self?.clients.removeValue(forKey:key)
                default:break
                }
            }
            client.handler = { [weak self,weak client] message in
                guard let self, let client, self.clients[key] === client else {return}
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.clients[key] === client else {return}
                    self.handle(message,client)
                }
            }
            client.start()
        }
        server.start(queue:.main)
    }

    // Permissions belong to this Mac. Requests, pending reviews and suggestions
    // belong to the project that created them.
    private func resetProject() {
        commands.revoke()
        commands = MCPCommands()
        applyPermissions()
        epoch = UUID()
        running = nil
        for client in clients.values {client.socket.cancel()}
        clients.removeAll()
        calls = []
        workspace?.cellSuggestions.removeAll()
    }

    func stop() {
        defaults.set(false,forKey:Self.enabledKey)
        shutdown()
    }

    func shutdown() {
        listener?.cancel(); listener = nil
        resetProject()
        workspace?.resetMCPProject = nil
        workspace = nil; secret = ""
        ready = false; enabled = false
    }

    private static func response(_ id:Any,_ result:MCPObject,error:Bool = false) -> Data {
        let object:MCPObject = ["jsonrpc":"2.0","id":id,error ? "error":"result":result]
        return (try? JSONSerialization.data(withJSONObject:object,options:.withoutEscapingSlashes)) ?? Data()
    }

    private static func issue(_ id:Any,_ text:String) -> Data {
        response(id,["isError":true,"content":[["type":"text","text":text]]])
    }

    @MainActor private func handle(_ message:MCPObject,_ client:MCPConnection) {
        let params = message["params"] as? MCPObject ?? [:]
        guard message["jsonrpc"] as? String == "2.0",let method = message["method"] as? String else {client.reply(400);return}
        guard let id = message["id"] else {client.reply(202);return}
        guard id is String || id is NSNumber else {client.reply(400);return}
        func send(_ result:MCPObject) {client.reply(200,Self.response(id,result))}
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            send(["protocolVersion":Self.versions.contains(requested) ? requested : Self.versions[0],
                  "capabilities":["tools":["listChanged":false]],"instructions":MCPExploration.instructions,
                  "serverInfo":["name":"cytorhytm","version":Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "dev"]])
        case "ping":send([:])
        case "tools/list":send(["tools":MCPExploration.tools + MCPCommands.tools.map(\.info)])
        case "tools/call":
            guard let name = params["name"] as? String, MCPCommands.tools.contains(where:{$0.name == name}) || MCPExploration.tools.contains(where:{$0["name"] as? String == name}),
                  params["arguments"] == nil || params["arguments"] is MCPObject else {
                client.reply(200,Self.response(id,["code":-32602,"message":"Invalid tool or arguments"],error:true));return
            }
            let args = params["arguments"] as? MCPObject ?? [:]
            if let m = workspace, MCPCommands.tools.contains(where:{$0.name == name}) {
                do {
                    let output = try commands.call(name,args,m)
                    calls = Array(([name]+calls).prefix(5))
                    send(["content":try MCPAnswer(data:output).content()])
                } catch {client.reply(200,Self.issue(id,error.localizedDescription))}
                return
            }
            guard let m = workspace, let frame = m.frame, !m.importing, m.busy == nil, running == nil else {
                client.reply(200,Self.issue(id,"Open a project and wait for the current operation to finish."));return
            }
            let snapshot = MCPExploration(doc:m.project,channels:frame.channels,population:m.population,linked:m.linked)
            let access = epoch, viewport = m.viewport, request = UUID()
            running = request
            calls = Array(([name]+calls).prefix(5))
            work.async(execute:DispatchWorkItem {
                let output:Data
                var draft:(UUID,[CellTypeSuggestion])?
                do {
                    let answer = try snapshot.call(name,args)
                    output = Self.response(id,["content":try answer.content()])
                    draft = answer.draft
                } catch { output = Self.issue(id,error.localizedDescription) }
                DispatchQueue.main.async { [draft] in
                    if self.running == request {self.running = nil}
                    guard self.epoch == access, self.clients[ObjectIdentifier(client.socket)] === client else {return}
                    guard m.viewport == viewport, m.project.fingerprints == snapshot.doc.fingerprints,
                          m.project.sampleGroups == snapshot.doc.sampleGroups else {
                        client.reply(200,Self.issue(id,"Workspace changed. Refresh explore_project."));return
                    }
                    if let (runID,items) = draft {
                        guard let run = m.project.clusterRuns?.first(where:{$0.id == runID}), run.current(m.project)
                        else {client.reply(200,Self.issue(id,"Clustering changed."));return}
                        var saved = m.cellSuggestions[runID] ?? [:]
                        for item in items {saved[item.group] = item}
                        m.cellSuggestions[runID] = saved
                    }
                    client.reply(200,output)
                }
            })
        default:client.reply(200,Self.response(id,["code":-32601,"message":"Method not found"],error:true))
        }
    }
}
