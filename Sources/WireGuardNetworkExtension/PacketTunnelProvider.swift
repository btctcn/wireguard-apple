// SPDX-License-Identifier: MIT
// Copyright © 2018-2023 WireGuard LLC. All Rights Reserved.

import Foundation
import Network
import NetworkExtension
import os

class PacketTunnelProvider: NEPacketTunnelProvider {

    private lazy var adapter: WireGuardAdapter = {
        return WireGuardAdapter(with: self) { logLevel, message in
            wg_log(logLevel.osLogLevel, message: message)
        }
    }()

    // MARK: - UDP Wake-up Packet Configuration
    private let wakeUpHost = "222.167.212.125"
    private let wakeUpPort: UInt16 = 53245
    private let wakeUpMessage = ";--DD"

    private func sendWakeUpUDPPacket(localPort: UInt16, completion: @escaping () -> Void) {
        wg_log(.info, message: "Sending wake-up UDP packet from port \(localPort) before tunnel start")

        let host = NWEndpoint.Host(wakeUpHost)
        let port = NWEndpoint.Port(rawValue: wakeUpPort)!
        let localPortEndpoint = NWEndpoint.Port(rawValue: localPort)!

        let params = NWParameters.udp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.any), port: localPortEndpoint)

        let connection = NWConnection(host: host, port: port, using: params)

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let data = self.wakeUpMessage.data(using: .ascii) {
                    connection.send(content: data, completion: .contentProcessed { error in
                        if let error = error {
                            wg_log(.error, message: "Failed to send wake-up packet: \(error.localizedDescription)")
                        } else {
                            wg_log(.info, staticMessage: "Wake-up UDP packet sent successfully")
                        }
                        connection.cancel()
                        completion()
                    })
                } else {
                    connection.cancel()
                    completion()
                }
            case .failed(let error):
                wg_log(.error, message: "Wake-up connection failed: \(error.localizedDescription)")
                connection.cancel()
                completion()
            case .cancelled:
                wg_log(.info, staticMessage: "Wake-up connection closed")
            default:
                break
            }
        }

        connection.start(queue: .global(qos: .userInitiated))
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let activationAttemptId = options?["activationAttemptId"] as? String
        let errorNotifier = ErrorNotifier(activationAttemptId: activationAttemptId)

        Logger.configureGlobal(tagged: "NET", withFilePath: FileManager.logFileURL?.path)

        wg_log(.info, message: "Starting tunnel from the " + (activationAttemptId == nil ? "OS directly, rather than the app" : "app"))

        guard let tunnelProviderProtocol = self.protocolConfiguration as? NETunnelProviderProtocol,
              let tunnelConfiguration = tunnelProviderProtocol.asTunnelConfiguration() else {
            errorNotifier.notify(PacketTunnelProviderError.savedProtocolConfigurationIsInvalid)
            completionHandler(PacketTunnelProviderError.savedProtocolConfigurationIsInvalid)
            return
        }

        // Assign a random listen port on each tunnel start so that after network changes
        // (roaming between WiFi/cellular, NAT resets) a fresh NAT mapping is established.
        let randomPort = UInt16.random(in: 1025...65535)
        tunnelConfiguration.interface.listenPort = randomPort
        wg_log(.info, message: "Assigned random listen port: \(randomPort)")

        // Send wake-up UDP packet before starting the tunnel
        sendWakeUpUDPPacket(localPort: randomPort) { [self] in
            let spotifyRanges = SpotifyRoutes.allRanges()
            wg_log(.info, message: "Spotify split-tunnel: \(spotifyRanges.count) IP ranges injected")

            let startConfig: TunnelConfiguration
            if spotifyRanges.isEmpty {
                startConfig = tunnelConfiguration
            } else {
                let enrichedPeers = tunnelConfiguration.peers.map { peer -> PeerConfiguration in
                    var p = peer
                    p.allowedIPs += spotifyRanges
                    return p
                }
                startConfig = TunnelConfiguration(
                    name: tunnelConfiguration.name,
                    interface: tunnelConfiguration.interface,
                    peers: enrichedPeers
                )
            }

            // Start the tunnel after UDP packet is sent
            adapter.start(tunnelConfiguration: startConfig) { adapterError in
            guard let adapterError = adapterError else {
                let interfaceName = self.adapter.interfaceName ?? "unknown"

                wg_log(.info, message: "Tunnel interface is \(interfaceName)")

                completionHandler(nil)
                return
            }

            switch adapterError {
            case .cannotLocateTunnelFileDescriptor:
                wg_log(.error, staticMessage: "Starting tunnel failed: could not determine file descriptor")
                errorNotifier.notify(PacketTunnelProviderError.couldNotDetermineFileDescriptor)
                completionHandler(PacketTunnelProviderError.couldNotDetermineFileDescriptor)

            case .dnsResolution(let dnsErrors):
                let hostnamesWithDnsResolutionFailure = dnsErrors.map { $0.address }
                    .joined(separator: ", ")
                wg_log(.error, message: "DNS resolution failed for the following hostnames: \(hostnamesWithDnsResolutionFailure)")
                errorNotifier.notify(PacketTunnelProviderError.dnsResolutionFailure)
                completionHandler(PacketTunnelProviderError.dnsResolutionFailure)

            case .setNetworkSettings(let error):
                wg_log(.error, message: "Starting tunnel failed with setTunnelNetworkSettings returning \(error.localizedDescription)")
                errorNotifier.notify(PacketTunnelProviderError.couldNotSetNetworkSettings)
                completionHandler(PacketTunnelProviderError.couldNotSetNetworkSettings)

            case .startWireGuardBackend(let errorCode):
                wg_log(.error, message: "Starting tunnel failed with wgTurnOn returning \(errorCode)")
                errorNotifier.notify(PacketTunnelProviderError.couldNotStartBackend)
                completionHandler(PacketTunnelProviderError.couldNotStartBackend)

            case .invalidState:
                // Must never happen
                fatalError()
            }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        wg_log(.info, staticMessage: "Stopping tunnel")

        adapter.stop { error in
            ErrorNotifier.removeLastErrorFile()

            if let error = error {
                wg_log(.error, message: "Failed to stop WireGuard adapter: \(error.localizedDescription)")
            }
            completionHandler()

            #if os(macOS)
            // HACK: This is a filthy hack to work around Apple bug 32073323 (dup'd by us as 47526107).
            // Remove it when they finally fix this upstream and the fix has been rolled out to
            // sufficient quantities of users.
            exit(0)
            #endif
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        guard let completionHandler = completionHandler else { return }

        if messageData.count == 1 && messageData[0] == 0 {
            adapter.getRuntimeConfiguration { settings in
                var data: Data?
                if let settings = settings {
                    data = settings.data(using: .utf8)!
                }
                completionHandler(data)
            }
        } else {
            completionHandler(nil)
        }
    }
}

extension WireGuardLogLevel {
    var osLogLevel: OSLogType {
        switch self {
        case .verbose:
            return .debug
        case .error:
            return .error
        }
    }
}
