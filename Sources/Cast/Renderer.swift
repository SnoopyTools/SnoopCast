import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A DLNA TV (UPnP MediaRenderer) and the commands we send it.
struct Renderer: Codable, Hashable, Identifiable {
    var id: String              // UDN
    var name: String
    var manufacturer: String
    var model: String
    var location: URL
    var avTransport: URL
    var renderingControl: URL?
    var connectionManager: URL?

    var host: String { location.host ?? "" }

    enum Failure: LocalizedError {
        case notRenderer, soap(String), http(Int)
        var errorDescription: String? {
            switch self {
            case .notRenderer: return "That device can't play videos sent to it."
            case .soap(let m): return "The TV said: \(m)"
            case .http(let c): return "The TV replied with error \(c)."
            }
        }
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        return URLSession(configuration: c)
    }()

    /// Reads a TV's description and finds its control addresses.
    static func load(_ location: URL) async throws -> Renderer {
        let (data, _) = try await session.data(from: location)
        let parsed = DescriptionParser.parse(data)
        let base = parsed.urlBase.flatMap(URL.init(string:)) ?? location
        func resolve(_ s: String?) -> URL? { s.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } }
        guard let av = parsed.services.first(where: { $0.type.contains(":AVTransport:") }),
              let avURL = resolve(av.control) else { throw Failure.notRenderer }
        return Renderer(
            id: parsed.udn ?? location.absoluteString,
            name: parsed.friendlyName ?? location.host ?? "TV",
            manufacturer: parsed.manufacturer ?? "",
            model: parsed.modelName ?? "",
            location: location,
            avTransport: avURL,
            renderingControl: resolve(parsed.services.first { $0.type.contains(":RenderingControl:") }?.control),
            connectionManager: resolve(parsed.services.first { $0.type.contains(":ConnectionManager:") }?.control))
    }

    // MARK: SOAP

    @discardableResult
    func call(_ service: URL, _ type: String, _ action: String, _ args: [(String, String)] = []) async throws -> [String: String] {
        var body = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        body += "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
        body += "<u:\(action) xmlns:u=\"\(type)\">"
        for (k, v) in args { body += "<\(k)>\(Self.escape(v))</\(k)>" }
        body += "</u:\(action)></s:Body></s:Envelope>"
        var req = URLRequest(url: service)
        req.httpMethod = "POST"
        req.httpBody = Data(body.utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(type)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let (data, response) = try await Self.session.data(for: req)
        let fields = LeafParser.parse(data)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if let desc = fields["errorDescription"] ?? fields["faultstring"] { throw Failure.soap(desc) }
            throw Failure.http(http.statusCode)
        }
        return fields
    }

    private static let av = "urn:schemas-upnp-org:service:AVTransport:1"
    private static let rc = "urn:schemas-upnp-org:service:RenderingControl:1"

    func setURI(_ uri: URL, title: String, mime: String, live: Bool = false) async throws {
        try await call(avTransport, Self.av, "SetAVTransportURI", [
            ("InstanceID", "0"), ("CurrentURI", uri.absoluteString),
            ("CurrentURIMetaData", Self.didl(uri: uri, title: title, mime: mime, live: live)),
        ])
    }

    func play() async throws { try await call(avTransport, Self.av, "Play", [("InstanceID", "0"), ("Speed", "1")]) }
    func pause() async throws { try await call(avTransport, Self.av, "Pause", [("InstanceID", "0")]) }
    func stop() async throws { try await call(avTransport, Self.av, "Stop", [("InstanceID", "0")]) }

    func seek(to seconds: Double) async throws {
        try await call(avTransport, Self.av, "Seek", [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", Self.clock(seconds))])
    }

    /// (position, duration) in seconds.
    func position() async throws -> (Double, Double) {
        let r = try await call(avTransport, Self.av, "GetPositionInfo", [("InstanceID", "0")])
        return (Self.seconds(r["RelTime"]), Self.seconds(r["TrackDuration"]))
    }

    /// PLAYING, PAUSED_PLAYBACK, STOPPED, TRANSITIONING, NO_MEDIA_PRESENT
    func state() async throws -> String {
        try await call(avTransport, Self.av, "GetTransportInfo", [("InstanceID", "0")])["CurrentTransportState"] ?? ""
    }

    func volume() async throws -> Int {
        guard let rcURL = renderingControl else { return -1 }
        let r = try await call(rcURL, Self.rc, "GetVolume", [("InstanceID", "0"), ("Channel", "Master")])
        return Int(r["CurrentVolume"] ?? "") ?? -1
    }

    func setVolume(_ v: Int) async throws {
        guard let rcURL = renderingControl else { return }
        try await call(rcURL, Self.rc, "SetVolume", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(max(0, min(100, v))))])
    }

    func setMute(_ on: Bool) async throws {
        guard let rcURL = renderingControl else { return }
        try await call(rcURL, Self.rc, "SetMute", [("InstanceID", "0"), ("Channel", "Master"), ("DesiredMute", on ? "1" : "0")])
    }

    // MARK: Helpers

    static let dlnaFlags = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    static let liveFlags = "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    static func didl(uri: URL, title: String, mime: String, live: Bool = false) -> String {
        let cls = mime.hasPrefix("audio") ? "object.item.audioItem.musicTrack" : "object.item.videoItem"
        let info = "http-get:*:\(mime):\(live ? liveFlags : dlnaFlags)"
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"1\" parentID=\"0\" restricted=\"1\">"
            + "<dc:title>\(escape(title))</dc:title><upnp:class>\(cls)</upnp:class>"
            + "<res protocolInfo=\"\(info)\">\(escape(uri.absoluteString))</res></item></DIDL-Lite>"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func clock(_ s: Double) -> String {
        let t = max(0, Int(s.rounded()))
        return String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }

    static func seconds(_ s: String?) -> Double {
        guard let s, !s.isEmpty, s != "NOT_IMPLEMENTED" else { return 0 }
        var total = 0.0
        for part in s.split(separator: ":") { total = total * 60 + (Double(part) ?? 0) }
        return total
    }
}

// MARK: - XML

/// Pulls the bits we need out of a UPnP device description.
private final class DescriptionParser: NSObject, XMLParserDelegate {
    struct Service { var type = ""; var control = "" }
    var friendlyName, manufacturer, modelName, udn, urlBase: String?
    var services: [Service] = []
    private var text = ""
    private var current: Service?
    private var depthInDevice = 0

    static func parse(_ data: Data) -> DescriptionParser {
        let p = DescriptionParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if local(name) == "service" { current = Service() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local(name) {
        case "friendlyName": if friendlyName == nil { friendlyName = value }
        case "manufacturer": if manufacturer == nil { manufacturer = value }
        case "modelName": if modelName == nil { modelName = value }
        case "UDN": if udn == nil { udn = value }
        case "URLBase": urlBase = value
        case "serviceType": current?.type = value
        case "controlURL": current?.control = value
        case "service": if let c = current { services.append(c) }; current = nil
        default: break
        }
        text = ""
    }

    private func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }
}

/// Collects leaf element texts of a SOAP response by local name.
private final class LeafParser: NSObject, XMLParserDelegate {
    var fields: [String: String] = [:]
    private var text = ""

    static func parse(_ data: Data) -> [String: String] {
        let p = LeafParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p.fields
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) { text = "" }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let key = name.split(separator: ":").last.map(String.init) ?? name
        let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { fields[key] = v }
        text = ""
    }
}
