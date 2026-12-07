import Foundation
import Network
import Observation

/// Tiny HTTP server so you can send FLAC files from a phone or computer on the same network.
/// Runs only while the "Add your own files" screen is open and needs the PIN in the address.
@MainActor @Observable
final class UploadServer {
    private(set) var address: String?
    private(set) var pin = ""
    var received: [String] = []
    /// Files arriving now (name -> 0...1), and what happened to recent ones, newest first.
    private(set) var inProgress: [String: Double] = [:]
    private(set) var recent: [UploadResult] = []
    private(set) var error: String?
    var onFile: (@MainActor () -> Void)?

    private var listener: NWListener?
    private let port: UInt16 = 8080
    /// A sender that goes quiet this long (phone locked, Wi-Fi gone) is dropped, so the TV never shows
    /// "Receiving" for an upload that will not finish.
    var idleTimeout: TimeInterval = 30
    nonisolated static let maxBytes = 1_500_000_000

    func start() {
        stop()
        pin = String(format: "%04d", Int.random(in: 0...9999))
        error = nil; received = []; inProgress = [:]; recent = []
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true      // reopening the screen right away must not hit "address in use"
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            let pin = self.pin, timeout = idleTimeout
            let sink = Sink(self)
            l.newConnectionHandler = { @Sendable conn in
                guard !sink.lockedOut else { conn.cancel(); return }
                let handler = UploadConnection(conn, pin: pin, sink: sink, idleTimeout: timeout)
                handler.start()
            }
            l.stateUpdateHandler = { @Sendable st in
                if case .failed(let e) = st { Task { @MainActor in sink.server?.error = e.localizedDescription } }
            }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
            address = Self.localIPv4().map { "http://\($0):\(port)/\(pin)/" }
            if address == nil { error = "Connect the Apple TV to your network first." }
        } catch { self.error = error.localizedDescription }
    }

    func stop() { listener?.cancel(); listener = nil }

    fileprivate func lockOut() {
        address = nil
        error = "Too many wrong PINs were tried, so receiving stopped. Leave this screen and open it again for a new PIN."
        Diag.error("upload server: stopped after \(Sink.maxWrongPINs) wrong PINs")
    }

    fileprivate func progress(_ name: String, _ f: Double) { inProgress[name] = f }
    fileprivate func finished(_ name: String, saved: String?, reason: String?) {
        inProgress[name] = nil
        recent.insert(UploadResult(name: name, error: reason), at: 0)
        recent = Array(recent.prefix(6))
        if let saved { received.append(saved); onFile?() }
    }

    nonisolated static func localIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (i.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !ip.hasPrefix("169.254") { best = best ?? ip }
        }
        return best
    }
}

struct UploadResult: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let error: String?     // nil: received
}

/// Hands results from background queues back to the main-actor server.
final class Sink: @unchecked Sendable {
    weak var server: UploadServer?
    init(_ s: UploadServer) { server = s }

    /// The PIN has 4 digits: after this many wrong guesses the address stops working,
    /// so guessing it on the network has about a 0.1% chance.
    static let maxWrongPINs = 10
    private let lock = NSLock()
    private var wrongPINs = 0
    var lockedOut: Bool { lock.withLock { wrongPINs >= Self.maxWrongPINs } }

    func wrongPIN() {
        let now = lock.withLock { wrongPINs += 1; return wrongPINs == Self.maxWrongPINs }
        guard now else { return }
        Task { @MainActor in
            server?.stop()
            server?.lockOut()
        }
    }

    func progress(_ name: String, _ f: Double) { Task { @MainActor in server?.progress(name, f) } }
    func got(_ name: String, saved: String) { Task { @MainActor in server?.finished(name, saved: saved, reason: nil) } }
    func rejected(_ name: String, _ reason: String) { Task { @MainActor in server?.finished(name, saved: nil, reason: reason) } }
}

/// One HTTP connection: parses the request head, then streams an upload body to disk.
final class UploadConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let pin: String
    private let sink: Sink
    private var buffer = Data()
    private var file: FileHandle?
    private var tmp: URL?
    private var remaining = 0
    private var total = 0
    private var reported = -1          // last progress step sent (percent)
    private var name = ""
    private var display = ""           // file name as sent, for the TV's status list
    private var responding = false     // a reply is on its way: ignore anything else the client sends
    private var idle: DispatchWorkItem?
    private let q = DispatchQueue(label: "earproof.upload")

    private let idleTimeout: TimeInterval

    init(_ conn: NWConnection, pin: String, sink: Sink, idleTimeout: TimeInterval) {
        self.conn = conn; self.pin = pin; self.sink = sink; self.idleTimeout = idleTimeout
    }

    func start() {
        conn.start(queue: q)
        q.async { [self] in armIdleTimer() }
        receive()
    }

    /// Runs on `q`. Restarted whenever data arrives.
    private func armIdleTimer() {
        idle?.cancel()
        let item = DispatchWorkItem { [self] in
            guard !responding else { return }
            if file != nil {
                Diag.error("upload: \(display) timed out after \(Int(idleTimeout)) s without data")
                sink.rejected(display, "Timed out: nothing arrived for \(Int(idleTimeout)) seconds")
                try? file?.close(); file = nil
            }
            respond(408, "Timed out")
        }
        idle = item
        q.asyncAfter(deadline: .now() + idleTimeout, execute: item)
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, isDone, err in
            if let data, !data.isEmpty { armIdleTimer(); handle(data) }
            // Closed or failed: stop here. Asking again on a closed connection returns at once, forever.
            if err != nil || isDone {
                if file != nil { sink.rejected(display, "Connection lost") }
                if !responding { cleanup() }       // otherwise the reply's completion cleans up
                return
            }
            if conn.state != .cancelled { receive() }
        }
    }

    private func handle(_ data: Data) {
        if responding { return }
        if file != nil { write(data); return }
        buffer.append(data)
        guard let r = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16_384 { respond(431, "Header too large") }
            return
        }
        let head = String(decoding: buffer[..<r.lowerBound], as: UTF8.self)
        let rest = buffer[r.upperBound...]
        buffer = Data()
        route(head, body: Data(rest))
    }

    private func route(_ head: String, body: Data) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return respond(400, "Bad request") }
        let method = String(parts[0])
        let comps = URLComponents(string: String(parts[1]))
        let path = comps?.path ?? "/"
        let seg = path.split(separator: "/").map(String.init)
        guard seg.first == pin else {
            // Only a number in the PIN's place is a guess; browsers also ask for /favicon.ico and the like.
            if let s = seg.first, !s.isEmpty, s.allSatisfy(\.isNumber) { sink.wrongPIN(); return respond(403, "Wrong PIN") }
            return respond(404, "Not found")
        }
        var length = 0
        for l in lines.dropFirst() {
            let kv = l.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].lowercased() == "content-length" { length = Int(kv[1]) ?? 0 }
        }
        if method == "GET", seg.count == 1 { return respond(200, UploadPage.html, type: "text/html; charset=utf-8") }
        if method == "POST", seg.count == 2, seg[1] == "upload" {
            let raw = comps?.queryItems?.first { $0.name == "name" }?.value ?? "track.flac"
            display = (raw as NSString).lastPathComponent
            guard length > 0 else {
                sink.rejected(display, "Empty or unsupported upload")
                return respond(411, "Content-Length required")
            }
            guard length <= UploadServer.maxBytes else {
                sink.rejected(display, "Too large (limit 1.5 GB)")
                return respond(413, "File too large")
            }
            name = LocalLibrary.safeName(raw)
            let t = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            FileManager.default.createFile(atPath: t.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: t) else {
                sink.rejected(display, "Could not save on the Apple TV")
                return respond(500, "Cannot write")
            }
            tmp = t; file = h; remaining = length; total = length
            sink.progress(display, 0)
            write(body)
            return
        }
        respond(404, "Not found")
    }

    private func write(_ data: Data) {
        let chunk = data.prefix(remaining)
        do { try file?.write(contentsOf: chunk) } catch {
            // Usually a full disk. A truncated FLAC can still open, so never keep it.
            try? file?.close(); file = nil
            sink.rejected(display, "Not enough space on the Apple TV")
            return respond(507, "Not enough space")
        }
        remaining -= chunk.count
        let pct = total > 0 ? (total - remaining) * 100 / total : 100
        if pct >= reported + 2 { reported = pct; sink.progress(display, Double(pct) / 100) }   // a few dozen updates per file
        if remaining <= 0 { finish() }
    }

    private func finish() {
        try? file?.close(); file = nil
        guard let t = tmp else { return }
        defer { tmp = nil }
        guard LocalLibrary.isValidFLAC(t) else {
            try? FileManager.default.removeItem(at: t)
            sink.rejected(display, "Not a FLAC file")
            return respond(400, "Not a readable FLAC file")
        }
        let dest = LocalLibrary.uniqueURL(name)
        do { try FileManager.default.moveItem(at: t, to: dest) } catch {
            sink.rejected(display, "Could not save on the Apple TV")
            return respond(500, "Cannot save")
        }
        sink.got(display, saved: dest.lastPathComponent)
        respond(200, "ok")
    }

    private func respond(_ code: Int, _ text: String, type: String = "text/plain; charset=utf-8") {
        guard !responding else { return }
        responding = true
        let body = Data(text.utf8)
        let status = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 408: "Request Timeout", 411: "Length Required",
                      413: "Payload Too Large", 431: "Header Too Large", 500: "Server Error", 507: "Insufficient Storage"][code] ?? "Error"
        var out = Data("HTTP/1.1 \(code) \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { [self] _ in cleanup() })
    }

    private func cleanup() {
        idle?.cancel(); idle = nil
        try? file?.close(); file = nil
        if let t = tmp { try? FileManager.default.removeItem(at: t); tmp = nil }
        conn.cancel()
    }
}

enum UploadPage {
    static let html = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>EarProof – add FLAC files</title>
    <style>body{font:17px -apple-system,Helvetica,sans-serif;background:linear-gradient(#33373e,#2a2824) fixed;color:#eee;margin:0;padding:24px;max-width:640px;margin:auto;min-height:100vh}
    h1{margin-top:0}.drop{border:2px dashed #8e8e93;border-radius:16px;padding:40px;text-align:center}
    button{font:inherit;padding:12px 20px;border-radius:12px;border:0;background:#e5e5ea;color:#111}
    li{margin:8px 0}progress{width:100%}.err{color:#fca5a5}.ok{color:#86efac}</style></head><body>
    <h1>EarProof</h1><p>Send FLAC files to your Apple TV. Only lossless FLAC works.</p>
    <div class="drop" id="drop"><p>Drop FLAC files here</p><input type="file" id="f" accept=".flac,audio/flac" multiple hidden>
    <button onclick="document.getElementById('f').click()">Choose files</button></div><ul id="list"></ul>
    <script>
    const list=document.getElementById('list');
    // One file at a time: each gets the full connection and the TV shows them in order.
    let queue=Promise.resolve();
    function send(file){const li=document.createElement('li');li.textContent=file.name+' ';const p=document.createElement('progress');p.max=1;p.value=0;li.appendChild(p);
      const w=document.createElement('span');w.textContent=' waiting';li.appendChild(w);list.appendChild(li);
      queue=queue.then(()=>new Promise(done=>{w.remove();
      const x=new XMLHttpRequest();x.open('POST',location.pathname.replace(/\\/?$/,'/')+'upload?name='+encodeURIComponent(file.name));
      x.upload.onprogress=e=>{if(e.lengthComputable)p.value=e.loaded/e.total};
      x.onload=()=>{p.remove();const s=document.createElement('span');s.className=x.status==200?'ok':'err';s.textContent=x.status==200?'✓ received':'✗ '+x.responseText;li.appendChild(s);done()};
      x.onerror=()=>{p.remove();li.append('✗ failed');done()};x.send(file)}))}
    const go=fs=>[...fs].forEach(send);
    document.getElementById('f').onchange=e=>go(e.target.files);
    const d=document.getElementById('drop');d.ondragover=e=>{e.preventDefault()};d.ondrop=e=>{e.preventDefault();go(e.dataTransfer.files)};
    </script></body></html>
    """
}
