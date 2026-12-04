//
//  SrtURL.swift
//  swift-srt
//
//  The srt:// address form that libsrt's tools, ffmpeg and VLC share:
//  srt://host:port?streamid=camera-1&passphrase=...&latency=200. One value
//  says how to meet the peer and with what options, and can be written back
//  out for a log or a list of recent streams.
//

import Foundation

public struct SrtURL: Sendable, Equatable, CustomStringConvertible {

    /// How the two ends meet; libsrt's `mode=`.
    public enum Mode: String, Sendable {
        /// We call `host`.
        case caller
        /// We wait on `port`, on every address or on `localAddress`.
        case listener
        /// Both call each other, from `localPort` here.
        case rendezvous
    }

    public var mode: Mode
    /// The peer, for a caller or a rendezvous; empty for a listener.
    public var host: String
    /// The peer's port, or the port listened on.
    public var port: UInt16
    /// `port=`: the local port a rendezvous binds; `port` by default.
    public var localPort: UInt16?
    /// `adapter=`: the one local address a listener binds.
    public var localAddress: String?
    public var options: SrtOptions

    public init(mode: Mode, host: String = "", port: UInt16, localPort: UInt16? = nil, localAddress: String? = nil,
                options: SrtOptions = SrtOptions()) {
        self.mode = mode
        self.host = host
        self.port = port
        self.localPort = localPort
        self.localAddress = localAddress
        self.options = options
    }

    /// Parses `srt://host:port?key=value&...`. With no host, or `mode=listener`,
    /// it is a listener. An IPv6 address goes in brackets. The keys are
    /// libsrt's: `mode`, `streamid`, `passphrase`, `pbkeylen`, `latency`,
    /// `rcvlatency`, `peerlatency`, `port`, `adapter`, `conntimeo`,
    /// `peeridletimeo`, `payloadsize`, `kmrefreshrate`, `kmpreannounce`, `maxbw`.
    /// `sendqueuebytes` and `maxmessagesize` are SwiftSrt-specific limits.
    /// Throws `SrtError.invalidURL` for anything else.
    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), components.scheme?.lowercased() == "srt" else {
            throw SrtError.invalidURL("not an srt:// address: \(trimmed)")
        }
        guard let port = components.port.flatMap({ UInt16(exactly: $0) }) else {
            throw SrtError.invalidURL("no port in \(trimmed)")
        }
        var host = components.host ?? ""
        /// An IPv6 address comes with or without its brackets, by Foundation
        /// version; the manager takes it either way, and it is written back
        /// with them. A listener written as 0.0.0.0 means any.
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "0.0.0.0" || host == "::" { host = "" }

        var mode: Mode = host.isEmpty ? .listener : .caller
        var localPort: UInt16?
        var localAddress: String?
        var options = SrtOptions()
        var receive: Int64?, peer: Int64?

        for item in components.queryItems ?? [] {
            let value = item.value ?? ""
            func number<T: LosslessStringConvertible>(_: T.Type = T.self) throws -> T {
                guard let number = T(value) else { throw SrtError.invalidURL("\(item.name) cannot take \(value)") }
                return number
            }
            switch item.name.lowercased() {
            case "mode":
                guard let parsed = Mode(rawValue: value.lowercased()) else { throw SrtError.invalidURL("mode cannot take \(value)") }
                mode = parsed
            case "streamid": options.streamId = value
            case "passphrase": options.passphrase = value
            case "pbkeylen":
                guard let length = SrtKeyLength(rawValue: try number(Int.self)) else { throw SrtError.invalidURL("pbkeylen is 16, 24 or 32") }
                options.keyLength = length
            case "latency": options.latency = .milliseconds(try number(Int64.self))
            case "rcvlatency": receive = try number()
            case "peerlatency": peer = try number()
            case "port": localPort = try number()
            case "adapter": localAddress = value
            case "conntimeo": options.connectTimeout = .milliseconds(try number(Int64.self))
            case "peeridletimeo": options.peerIdleTimeout = .milliseconds(try number(Int64.self))
            case "payloadsize": options.payloadSize = try number()
            case "maxbw":
                let rate: Int = try number()
                guard rate == -1 || rate > 0 else { throw SrtError.invalidURL("maxbw must be -1 or a positive byte rate") }
                options.maximumBandwidth = rate == -1 ? nil : rate
            case "sendqueuebytes": options.sendQueueBytes = try number()
            case "maxmessagesize": options.maximumMessageSize = try number()
            case "kmrefreshrate": options.keyRefreshRate = try number()
            case "kmpreannounce": options.keyPreAnnounce = try number()
            default: throw SrtError.invalidURL("unknown key \(item.name)")
            }
        }
        /// One latency each way here; the larger of the two libsrt knobs.
        if receive != nil || peer != nil { options.latency = .milliseconds(max(receive ?? 0, peer ?? 0)) }

        if mode != .listener, host.isEmpty { throw SrtError.invalidURL("\(mode.rawValue) needs a host") }
        if mode == .listener { host = "" }

        self.init(mode: mode, host: host, port: port, localPort: localPort, localAddress: localAddress, options: options)
    }

    /// The address written back out, every option that is not the default
    /// in the query, the passphrase as given.
    public var description: String { text(redacted: false) }

    /// The same with the passphrase replaced, for a log or a screen.
    public var redacted: String { text(redacted: true) }

    private func text(redacted: Bool) -> String {
        var query: [String] = []
        let defaults = SrtOptions()
        if mode == .rendezvous || (mode == .listener && !host.isEmpty) { query.append("mode=\(mode.rawValue)") }
        if let streamId = options.streamId { query.append("streamid=\(Self.escape(streamId))") }
        if let passphrase = options.passphrase { query.append("passphrase=\(redacted ? "•••••" : Self.escape(passphrase))") }
        if let keyLength = options.keyLength { query.append("pbkeylen=\(keyLength.rawValue)") }
        if options.latency != defaults.latency { query.append("latency=\(options.latency.milliseconds)") }
        if let localPort { query.append("port=\(localPort)") }
        if let localAddress { query.append("adapter=\(localAddress)") }
        if options.connectTimeout != defaults.connectTimeout { query.append("conntimeo=\(options.connectTimeout.milliseconds)") }
        if options.peerIdleTimeout != defaults.peerIdleTimeout { query.append("peeridletimeo=\(options.peerIdleTimeout.milliseconds)") }
        if options.payloadSize != defaults.payloadSize { query.append("payloadsize=\(options.payloadSize)") }
        if let rate = options.maximumBandwidth { query.append("maxbw=\(rate)") }
        if options.sendQueueBytes != defaults.sendQueueBytes { query.append("sendqueuebytes=\(options.sendQueueBytes)") }
        if options.maximumMessageSize != defaults.maximumMessageSize { query.append("maxmessagesize=\(options.maximumMessageSize)") }
        if options.keyRefreshRate != defaults.keyRefreshRate { query.append("kmrefreshrate=\(options.keyRefreshRate)") }
        if options.keyPreAnnounce != defaults.keyPreAnnounce { query.append("kmpreannounce=\(options.keyPreAnnounce)") }

        let authority = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "srt://\(authority):\(port)" + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
    }

    private static func escape(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
