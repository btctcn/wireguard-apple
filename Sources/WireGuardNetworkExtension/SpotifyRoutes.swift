// SPDX-License-Identifier: MIT

import Foundation
import Network
import os

enum SpotifyRoutes {

    static let staticRanges: [IPAddressRange] = [
        "193.182.8.0/21",
        "194.68.28.0/22",
        "194.68.176.0/22",
        "194.71.148.0/22",
        "35.186.224.0/20",
        "35.199.128.0/21",
    ].compactMap { IPAddressRange(from: $0) }

    private static let domains = [
        "spotify.com",
        "open.spotify.com",
        "api.spotify.com",
        "spclient.wg.spotify.com",
        "apresolve.spotify.com",
        "dealer.spotify.com",
    ]

    static func allRanges() -> [IPAddressRange] {
        return Array(Set(staticRanges + resolvedRanges()))
    }

    private static func resolvedRanges() -> [IPAddressRange] {
        let queue = DispatchQueue(label: "SpotifyDNSQueue", attributes: .concurrent)
        var results: [IPAddressRange] = []
        let lock = NSLock()
        let group = DispatchGroup()

        for domain in domains {
            group.enter()
            queue.async {
                let ranges = resolve(hostname: domain)
                lock.lock()
                results.append(contentsOf: ranges)
                lock.unlock()
                group.leave()
            }
        }

        if group.wait(timeout: .now() + 5) == .timedOut {
            wg_log(.error, message: "Spotify DNS: timed out after 5s, using partial results")
        }
        return results
    }

    private static func resolve(hostname: String) -> [IPAddressRange] {
        var hints = addrinfo()
        hints.ai_flags = AI_ALL
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var resultPointer: UnsafeMutablePointer<addrinfo>?
        defer { resultPointer.flatMap { freeaddrinfo($0) } }

        let errorCode = getaddrinfo(hostname, nil, &hints, &resultPointer)
        guard errorCode == 0 else {
            wg_log(.error, message: "Spotify DNS: \(hostname) failed: \(String(cString: gai_strerror(errorCode)))")
            return []
        }

        var ranges: [IPAddressRange] = []
        var next = resultPointer
        while let current = next {
            let info = current.pointee
            if let ip = IPv4Address(addrInfo: info) {
                ranges.append(IPAddressRange(address: ip, networkPrefixLength: 32))
            } else if let ip = IPv6Address(addrInfo: info) {
                ranges.append(IPAddressRange(address: ip, networkPrefixLength: 128))
            }
            next = info.ai_next
        }
        wg_log(.info, message: "Spotify DNS: \(hostname) → \(ranges.map(\.stringRepresentation).joined(separator: ", "))")
        return ranges
    }
}
