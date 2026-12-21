import Foundation
import CMihomoDNSSystem
import Darwin
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
import SystemConfiguration
import XCTest
@testable import MihomoDNSCore

final class CoreTests: XCTestCase {
    func testPreferencesNotificationsPreferAppliedStateAndIgnoreEmptyFlags() {
        XCTAssertEqual(
            NetworkChangeSignal.fromPreferencesNotification(.commit),
            .preferencesCommit
        )
        XCTAssertEqual(
            NetworkChangeSignal.fromPreferencesNotification(.apply),
            .preferencesApply
        )
        XCTAssertEqual(
            NetworkChangeSignal.fromPreferencesNotification([.commit, .apply]),
            .preferencesApply
        )
        XCTAssertNil(
            NetworkChangeSignal.fromPreferencesNotification(SCPreferencesNotification(rawValue: 0))
        )
    }

    func testSystemConfigurationObserversCanStartAndStopWithoutChangingPreferences() throws {
        let state = NetworkDNSState(
            excludedServers: ["127.0.0.53", "127.0.0.1"],
            fallbackServers: ["1.1.1.1"]
        )
        do {
            try state.start()
        } catch NetworkDNSStateError.dynamicStoreUnavailable {
            throw XCTSkip("SCDynamicStore unavailable in test sandbox")
        }
        state.stop()
    }

    func testPreferencesCommitCallbackFromIsolatedStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferencesPath = root.appendingPathComponent("preferences.plist").path
        let state = NetworkDNSState(
            excludedServers: ["127.0.0.53", "127.0.0.1"],
            fallbackServers: ["1.1.1.1"],
            preferencesID: preferencesPath
        )
        let callback = expectation(description: "SCPreferences commit callback")
        state.setRefreshHandler { signal in
            if signal == .preferencesCommit {
                callback.fulfill()
            }
        }
        do {
            try state.start()
        } catch NetworkDNSStateError.dynamicStoreUnavailable {
            throw XCTSkip("SCDynamicStore unavailable in test sandbox")
        }
        defer { state.stop() }

        guard let writer = SCPreferencesCreate(
            nil,
            "dev.linsheng.mihomo.daemon.tests.preference-writer" as CFString,
            preferencesPath as CFString
        ) else {
            return XCTFail("cannot create isolated preferences writer")
        }
        XCTAssertTrue(SCPreferencesSetValue(writer, "TestMarker" as CFString, UUID().uuidString as CFString))
        guard SCPreferencesCommitChanges(writer) else {
            throw XCTSkip("isolated SCPreferences commit unavailable in test environment")
        }
        wait(for: [callback], timeout: 2)
    }

    func testRouteTableMonitorCanStartAndStop() throws {
        let monitor = RouteTableMonitor { _ in }
        do {
            try monitor.start()
        } catch let RouteTableMonitorError.openFailed(code) {
            monitor.stop()
            throw XCTSkip("PF_ROUTE monitor unavailable in test environment code=\(code)")
        }
        monitor.stop()
    }

    func testRouteTableMessageClassificationFiltersLookupNoise() {
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_type(UInt8(RTM_ADD)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ROUTE)
        )
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_type(UInt8(RTM_REDIRECT)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ROUTE)
        )
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_type(UInt8(RTM_NEWADDR)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ADDRESS)
        )
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_type(UInt8(RTM_IFINFO)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_INTERFACE)
        )
        XCTAssertEqual(mihomo_dns_route_event_mask_for_type(UInt8(RTM_GET)), 0)
        XCTAssertEqual(mihomo_dns_route_event_mask_for_type(UInt8(RTM_MISS)), 0)
    }

    func testClonedAndLinkLayerRoutesAreNotNetworkChanges() {
        let defaultRoute = RTF_UP | RTF_GATEWAY | RTF_STATIC | RTF_PRCLONING
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_message(UInt8(RTM_ADD), Int32(defaultRoute)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ROUTE)
        )
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_message(UInt8(RTM_DELETE), Int32(RTF_UP | RTF_STATIC)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ROUTE)
        )
        // A host route cloned for one destination, as connections create.
        let cloned = RTF_UP | RTF_GATEWAY | RTF_HOST | RTF_WASCLONED | RTF_IFSCOPE
        XCTAssertEqual(mihomo_dns_route_event_mask_for_message(UInt8(RTM_ADD), Int32(cloned)), 0)
        XCTAssertEqual(mihomo_dns_route_event_mask_for_message(UInt8(RTM_DELETE), Int32(cloned)), 0)
        // A neighbour's link-layer entry.
        let neighbour = RTF_UP | RTF_HOST | RTF_LLINFO
        XCTAssertEqual(mihomo_dns_route_event_mask_for_message(UInt8(RTM_ADD), Int32(neighbour)), 0)
        // Flags only qualify route messages.
        XCTAssertEqual(
            mihomo_dns_route_event_mask_for_message(UInt8(RTM_NEWADDR), Int32(RTF_WASCLONED)),
            UInt32(MIHOMO_DNS_ROUTE_EVENT_ADDRESS)
        )
    }

    func testRouteOwnershipRejectsStoppedAndPreexistingTunnels() {
        XCTAssertNil(
            RuntimeRouteOwnership.ownedInterface(
                controllerReachable: false,
                tunEnabled: false,
                visibleInterface: "utun0",
                preexistingInterface: nil
            )
        )
        XCTAssertNil(
            RuntimeRouteOwnership.ownedInterface(
                controllerReachable: true,
                tunEnabled: true,
                visibleInterface: "utun0",
                preexistingInterface: "utun0"
            )
        )
        XCTAssertEqual(
            RuntimeRouteOwnership.ownedInterface(
                controllerReachable: true,
                tunEnabled: true,
                visibleInterface: "utun3",
                preexistingInterface: "utun0"
            ),
            "utun3"
        )
    }

    func testStandbyAcceptsForeignVPNWithoutRelaxingEnhancedTUNHealth() {
        for visible in [nil, "utun9"] as [String?] {
            let owned = RuntimeRouteOwnership.ownedInterface(
                controllerReachable: true, tunEnabled: false,
                visibleInterface: visible, preexistingInterface: visible
            )
            XCTAssertNil(owned)
            XCTAssertTrue(RuntimeReadiness.isReady(
                baseRuntimeReady: true, expectsEnhancedTUN: false,
                tunEnabled: false, ownedRouteReady: owned != nil,
                managesSystemDNS: false, dnsBridgeReady: false
            ))
        }
        for expectsTUN in [false, true] {
            XCTAssertFalse(RuntimeReadiness.isReady(
                baseRuntimeReady: false, expectsEnhancedTUN: expectsTUN,
                tunEnabled: expectsTUN, ownedRouteReady: true,
                managesSystemDNS: expectsTUN, dnsBridgeReady: true
            ))
        }
        XCTAssertFalse(RuntimeReadiness.isReady(
            baseRuntimeReady: true, expectsEnhancedTUN: true,
            tunEnabled: true, ownedRouteReady: false,
            managesSystemDNS: true, dnsBridgeReady: true
        ))
        XCTAssertFalse(RuntimeReadiness.isReady(
            baseRuntimeReady: true, expectsEnhancedTUN: false,
            tunEnabled: true, ownedRouteReady: true,
            managesSystemDNS: false, dnsBridgeReady: false
        ))
        // Standby never owns system DNS.
        XCTAssertFalse(RuntimeReadiness.isReady(
            baseRuntimeReady: true, expectsEnhancedTUN: false,
            tunEnabled: false, ownedRouteReady: false,
            managesSystemDNS: true, dnsBridgeReady: true
        ))
    }

    func testGlobalDNSWithTUNRequiresTheAnsweringBridge() {
        XCTAssertTrue(RuntimeReadiness.isReady(
            baseRuntimeReady: true, expectsEnhancedTUN: true,
            tunEnabled: true, ownedRouteReady: true,
            managesSystemDNS: true, dnsBridgeReady: true
        ))
        XCTAssertFalse(RuntimeReadiness.isReady(
            baseRuntimeReady: true, expectsEnhancedTUN: true,
            tunEnabled: true, ownedRouteReady: true,
            managesSystemDNS: true, dnsBridgeReady: false
        ))
    }

    func testListenerErrorClassificationNeverIncludesArbitraryErrorText() {
        XCTAssertEqual(
            DNSListenerErrorClassifier.fields(for: DNSMessageError.invalidLength),
            "category=malformed_dns"
        )
        XCTAssertEqual(
            DNSListenerErrorClassifier.fields(for: POSIXError(.ECONNRESET)),
            "category=posix code=54"
        )
        let arbitrary = NSError(
            domain: "secret.example.internal",
            code: 7,
            userInfo: [NSLocalizedDescriptionKey: "credential=do-not-log"]
        )
        let fields = DNSListenerErrorClassifier.fields(for: arbitrary)
        XCTAssertEqual(fields, "category=unknown")
        XCTAssertFalse(fields.contains("secret"))
        XCTAssertFalse(fields.contains("credential"))
    }

    func testUnbackedDNSCleanupRequiresExactOwnershipAndPreservesOtherKeys() {
        let addressKey = kSCPropNetDNSServerAddresses as String
        let searchKey = kSCPropNetDNSSearchDomains as String
        let cleaned = ManagedDNSDictionaryCleanup.removingExactServers(
            ["127.0.0.53"],
            from: [
                addressKey: ["127.0.0.53"],
                searchKey: ["corp.example"],
            ]
        )
        XCTAssertNil(cleaned?[addressKey])
        XCTAssertEqual(cleaned?[searchKey] as? [String], ["corp.example"])
        XCTAssertEqual(
            ManagedDNSDictionaryCleanup.removingExactServers(
                ["127.0.0.53"],
                from: [addressKey: ["127.0.0.53"]]
            )?.count,
            0
        )
        XCTAssertNil(
            ManagedDNSDictionaryCleanup.removingExactServers(
                ["127.0.0.53"],
                from: [addressKey: ["127.0.0.53", "8.8.8.8"]]
            )
        )
    }

    func testGlobalDNSCleanupAndRestoreChecksExcludeAppProxyResolver() {
        let addressKey = kSCPropNetDNSServerAddresses as String
        let servers = ["198.18.0.1"]
        // Shape observed in macOS's App Proxy dynamic DNS service. Its
        // address equals TUN DNS, but its ownership and scope are different.
        for identifier: Any in [2, 0, "unknown"] {
            let appDNS: [String: Any] = [addressKey: servers, "ServiceIdentifier": identifier]
            XCTAssertNil(ManagedDNSDictionaryCleanup.removingExactServers(servers, from: appDNS))
            XCTAssertEqual(ManagedDNSDictionaryCleanup.globalServers(in: appDNS), [])
        }
        let physicalDNS: [String: Any] = [addressKey: servers]
        XCTAssertEqual(ManagedDNSDictionaryCleanup.globalServers(in: physicalDNS), servers)
        XCTAssertEqual(ManagedDNSDictionaryCleanup.removingExactServers(servers, from: physicalDNS)?.count, 0)
    }

    func testGlobalDNSAddressMigrationRecognizesOnlyExactUnscopedLegacyOwnership() {
        let key = kSCPropNetDNSServerAddresses as String
        let sets = ManagedDNSDictionaryCleanup.restorationServerSets(for: ["198.18.0.2"])
        XCTAssertEqual(sets, [["198.18.0.2"], ["198.18.0.1"]])
        for address in ["198.18.0.1", "198.18.0.2"] {
            XCTAssertEqual(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [key: [address]]), [address])
            XCTAssertNil(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [
                key: [address], "ServiceIdentifier": 2,
            ]))
            XCTAssertNil(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [key: [address, "8.8.8.8"]]))
        }
        XCTAssertEqual(ManagedDNSDictionaryCleanup.restorationServerSets(for: ["127.0.0.53"]), [["127.0.0.53"]])
    }

    func testStoppedRuntimeVerificationReportsOnlyUnsafeStateNames() {
        let health = NetworkConsistencyHealth(
            controllerReachable: true,
            tunEnabled: true,
            tunInterface: "utun7",
            fakeIPMode: true,
            fakeIPRouteReady: true,
            dnsBridgeReady: true,
            mihomoDNSReady: true,
            systemDNSManaged: true,
            networkConsistent: false
        )

        XCTAssertEqual(
            StoppedRuntimeVerification.blockers(
                agentStopped: false,
                systemDNSRestored: false,
                health: health
            ),
            [
                "agent", "controller", "tun", "tun_interface", "fake_ip_route",
                "dns_bridge", "mihomo_dns", "system_dns_managed",
                "system_dns_restore", "network_consistency",
            ]
        )
    }

    func testStoppedRuntimeVerificationAcceptsFullyRestoredNetwork() {
        let health = NetworkConsistencyHealth(
            controllerReachable: false,
            tunEnabled: false,
            tunInterface: nil,
            fakeIPMode: true,
            fakeIPRouteReady: false,
            dnsBridgeReady: false,
            mihomoDNSReady: false,
            systemDNSManaged: false,
            networkConsistent: true
        )

        XCTAssertTrue(
            StoppedRuntimeVerification.blockers(
                agentStopped: true,
                systemDNSRestored: true,
                health: health
            ).isEmpty
        )
    }

    private func startedHealth(
        controller: Bool = true,
        tun: Bool = false,
        interface: String? = nil,
        route: Bool = false,
        bridge: Bool = false,
        mihomoDNS: Bool = true,
        systemDNS: Bool = false,
        consistent: Bool = true
    ) -> NetworkConsistencyHealth {
        NetworkConsistencyHealth(
            controllerReachable: controller,
            tunEnabled: tun,
            tunInterface: interface,
            fakeIPMode: true,
            fakeIPRouteReady: route,
            dnsBridgeReady: bridge,
            mihomoDNSReady: mihomoDNS,
            systemDNSManaged: systemDNS,
            networkConsistent: consistent
        )
    }

    func testStartedRuntimeVerificationAcceptsReadyStandbyAndEnhancedStates() {
        XCTAssertTrue(
            StartedRuntimeVerification.blockers(
                health: startedHealth(),
                globalDNSFallback: false,
                managesSystemDNS: false,
                expectsEnhancedTUN: false
            ).isEmpty
        )
        XCTAssertTrue(
            StartedRuntimeVerification.blockers(
                health: startedHealth(
                    tun: true, interface: "utun7", route: true, bridge: true, systemDNS: true
                ),
                globalDNSFallback: true,
                managesSystemDNS: true,
                expectsEnhancedTUN: true
            ).isEmpty
        )
    }

    func testStartedRuntimeVerificationNamesAKernelThatHasNotAnsweredDNS() {
        // A core still loading its profile accepts no DNS query yet; the
        // observer then also reports the runtime as inconsistent.
        XCTAssertEqual(
            StartedRuntimeVerification.blockers(
                health: startedHealth(mihomoDNS: false, consistent: false),
                globalDNSFallback: false,
                managesSystemDNS: false,
                expectsEnhancedTUN: false
            ),
            ["mihomo_dns", "network_consistency"]
        )
    }

    func testStartedRuntimeVerificationNamesEveryUnmetModeCondition() {
        XCTAssertEqual(
            StartedRuntimeVerification.blockers(
                health: startedHealth(controller: false),
                globalDNSFallback: true,
                managesSystemDNS: true,
                expectsEnhancedTUN: true
            ),
            ["controller", "system_dns_unmanaged", "dns_bridge", "tun", "tun_interface", "fake_ip_route"]
        )
        XCTAssertEqual(
            StartedRuntimeVerification.blockers(
                health: startedHealth(tun: true, interface: "utun7", route: true, systemDNS: true),
                globalDNSFallback: false,
                managesSystemDNS: true,
                expectsEnhancedTUN: false
            ),
            [
                "system_dns_owner", "system_dns_managed", "standby_tun",
                "standby_tun_interface", "standby_fake_ip_route",
            ]
        )
        XCTAssertEqual(
            StartedRuntimeVerification.blockers(
                health: startedHealth(tun: true, interface: "", route: true, bridge: true, systemDNS: true),
                globalDNSFallback: true,
                managesSystemDNS: true,
                expectsEnhancedTUN: true
            ),
            ["tun_interface"]
        )
    }

    func testResolverTopologyClassifiesGlobalAndScopedResolversWithoutAddresses() {
        let topology = ResolverTopologyObservation.make(
            managedServers: ["127.0.0.53"],
            globalServers: ["127.0.0.53"],
            primaryScopedServers: ["11.11.11.11", "11.11.11.12"],
            scopedServers: [
                ["127.0.0.53"],
                ["11.11.11.11", "11.11.11.12"],
                ["127.0.0.53", "11.11.11.11"],
            ]
        )

        XCTAssertEqual(topology.global, .managed)
        XCTAssertEqual(topology.primaryScoped, .external)
        XCTAssertEqual(topology.scopedTotal, 3)
        XCTAssertEqual(topology.scopedManaged, 1)
        XCTAssertEqual(topology.scopedExternal, 1)
        XCTAssertEqual(topology.scopedMixed, 1)
    }

    func testResolverClassificationTreatsOrderAndDuplicatesAsEquivalent() {
        XCTAssertEqual(
            ResolverServerClassification.classify(
                observed: ["127.0.0.54", "127.0.0.53", "127.0.0.53"],
                managed: ["127.0.0.53", "127.0.0.54"]
            ),
            .managed
        )
        XCTAssertEqual(
            ResolverServerClassification.classify(observed: [], managed: ["127.0.0.53"]),
            .missing
        )
    }

    func testRuntimeDNSHealthSkipsBridgeTimeoutWhenMihomoDNSIsUnavailable() {
        var mihomoProbes = 0
        var bridgeProbes = 0

        let unavailable = RuntimeDNSHealthProbePolicy.evaluate(
            mihomoDNS: {
                mihomoProbes += 1
                return false
            },
            systemDNSBridge: {
                bridgeProbes += 1
                return true
            }
        )
        XCTAssertEqual(
            unavailable,
            RuntimeDNSHealthProbeResult(dnsBridgeReady: false, mihomoDNSReady: false)
        )
        XCTAssertEqual(mihomoProbes, 1)
        XCTAssertEqual(bridgeProbes, 0)

        let ready = RuntimeDNSHealthProbePolicy.evaluate(
            mihomoDNS: {
                mihomoProbes += 1
                return true
            },
            systemDNSBridge: {
                bridgeProbes += 1
                return true
            }
        )
        XCTAssertEqual(
            ready,
            RuntimeDNSHealthProbeResult(dnsBridgeReady: true, mihomoDNSReady: true)
        )
        XCTAssertEqual(mihomoProbes, 2)
        XCTAssertEqual(bridgeProbes, 1)
    }

    func testDNSMetricsAggregatesHealthyTrafficButReportsDegradationPromptly() {
        let healthy = DNSForwardingMetricsSnapshot(
            requests: 20,
            peakInFlight: 3,
            primarySuccesses: 20,
            primaryFailures: 0,
            primaryBypasses: 0,
            fallbackSuccesses: 0,
            fallbackFailures: 0,
            fallbackBlocked: 0
        )
        XCTAssertFalse(
            DNSForwardingMetricsLogPolicy.shouldFlush(
                healthy,
                ticksSinceLastFlush: DNSForwardingMetricsLogPolicy.healthyTickInterval - 1
            )
        )
        XCTAssertTrue(
            DNSForwardingMetricsLogPolicy.shouldFlush(
                healthy,
                ticksSinceLastFlush: DNSForwardingMetricsLogPolicy.healthyTickInterval
            )
        )

        var degraded = healthy
        degraded.primaryFailures = 1
        degraded.fallbackSuccesses = 1
        XCTAssertTrue(
            DNSForwardingMetricsLogPolicy.shouldFlush(degraded, ticksSinceLastFlush: 1)
        )

        degraded = healthy
        degraded.primaryBypasses = 1
        XCTAssertTrue(
            DNSForwardingMetricsLogPolicy.shouldFlush(degraded, ticksSinceLastFlush: 1)
        )
    }

    func testDNSMessageLengthValidation() {
        XCTAssertThrowsError(try DNSMessage.validate(Data(repeating: 0, count: 11)))
        XCTAssertNoThrow(try DNSMessage.validate(Data(repeating: 0, count: 12)))
    }

    func testTruncatedFlag() {
        XCTAssertTrue(DNSMessage.isTruncated(Data([0, 0, 0x02, 0])))
        XCTAssertFalse(DNSMessage.isTruncated(Data([0, 0, 0x01, 0])))
    }

    func testDNSQuestionNameParsing() throws {
        XCTAssertEqual(try DNSMessage.questionName(query(for: "API.Corp.Example")), "api.corp.example")
        XCTAssertThrowsError(try DNSMessage.questionName(Data(repeating: 0, count: 12)))
    }

    func testSplitDNSUsesLongestSuffixThenMatchOrder() {
        let broad = DNSUpstreamSelection(
            interfaceName: "en7",
            serviceID: "vpn-broad",
            servers: ["10.0.0.53"]
        )
        let specificLowPriority = DNSUpstreamSelection(
            interfaceName: "utun7",
            serviceID: "vpn-specific-low",
            servers: ["10.1.0.53"]
        )
        let specificHighPriority = DNSUpstreamSelection(
            interfaceName: "utun8",
            serviceID: "vpn-specific-high",
            servers: ["10.2.0.53"]
        )
        let snapshot = NetworkDNSSnapshot(
            interfaceName: "en0",
            serviceID: "primary",
            servers: ["192.0.2.53"],
            splitRoutes: [
                SplitDNSRoute(domain: "example", matchOrder: 1, upstream: broad),
                SplitDNSRoute(domain: "corp.example", matchOrder: 200, upstream: specificLowPriority),
                SplitDNSRoute(domain: "corp.example", matchOrder: 100, upstream: specificHighPriority),
            ]
        )

        XCTAssertEqual(snapshot.upstream(for: "api.corp.example"), specificHighPriority)
        XCTAssertEqual(snapshot.upstream(for: "public.example"), broad)
        XCTAssertEqual(snapshot.upstream(for: "example.net").interfaceName, "en0")
    }

    func testDNSDiscoveryFallsBackFromDHCPToServiceThenGlobal() {
        let state = NetworkDNSState(
            excludedServers: ["127.0.0.53", "127.0.0.1"],
            fallbackServers: []
        )

        XCTAssertEqual(
            state.selectDiscoveredServers(
                dhcpServers: ["192.0.2.53"],
                serviceServers: ["198.51.100.53"],
                globalServers: ["203.0.113.53"]
            ),
            ["192.0.2.53"]
        )
        XCTAssertEqual(
            state.selectDiscoveredServers(
                dhcpServers: [],
                serviceServers: ["198.51.100.53"],
                globalServers: ["203.0.113.53"]
            ),
            ["198.51.100.53"]
        )
        XCTAssertEqual(
            state.selectDiscoveredServers(
                dhcpServers: ["127.0.0.53"],
                serviceServers: [],
                globalServers: ["203.0.113.53", "203.0.113.53"]
            ),
            ["203.0.113.53"]
        )
    }

    func testConfigurationRejectsRecursiveEndpoint() {
        let shared = Endpoint(host: "127.0.0.1", port: 1054)
        let config = ProxyConfiguration(mihomoDNS: shared, upstreamListen: shared)
        XCTAssertThrowsError(try config.validate()) { error in
            XCTAssertEqual(error as? ConfigurationError, .recursiveEndpoint)
        }
    }

    func testConfigurationJSONRoundTrip() throws {
        let config = ProxyConfiguration(
            fallbackDNSServers: ["1.1.1.1"],
            controllerEndpoint: Endpoint(host: "127.0.0.1", port: 9191),
            controllerSecret: "persistent-secret"
        )
        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(ProxyConfiguration.self, from: data), config)
    }

    func testConfigurationRejectsRemoteControllerAndHeaderInjection() {
        XCTAssertThrowsError(try ProxyConfiguration(
            controllerEndpoint: Endpoint(host: "192.0.2.1", port: 9090)
        ).validate()) { error in
            XCTAssertEqual(error as? ConfigurationError, .invalidControllerEndpoint)
        }
        XCTAssertThrowsError(try ProxyConfiguration(
            controllerSecret: "secret\r\nInjected: true"
        ).validate()) { error in
            XCTAssertEqual(error as? ConfigurationError, .invalidControllerSecret)
        }
    }

    func testGlobalDNSOwnershipMovesWithEnhancedTUN() {
        XCTAssertNoThrow(try ProxyConfiguration(
            manageSystemDNS: true, globalDNSFallbackEnabled: true, enhancedTUNEnabled: true
        ).validate())
        XCTAssertNoThrow(try ProxyConfiguration(
            manageSystemDNS: false, globalDNSFallbackEnabled: false, enhancedTUNEnabled: false
        ).validate())
        for (manage, global, tun) in [
            (false, false, true), (true, false, false), (true, true, false), (false, true, true),
        ] {
            XCTAssertThrowsError(try ProxyConfiguration(
                manageSystemDNS: manage, globalDNSFallbackEnabled: global, enhancedTUNEnabled: tun
            ).validate(), "\(manage) \(global) \(tun)") { error in
                XCTAssertEqual(error as? ConfigurationError, .incompatibleDNSOwnership)
            }
        }
    }

    func testMihomoProcessNeverInheritsSafePaths() {
        let inherited = ["PATH": "/usr/bin", "SAFE_PATHS": "/tmp:/etc"]
        let environment = MihomoSupervisor.processEnvironment(base: inherited)
        XCTAssertNil(environment["SAFE_PATHS"])
        XCTAssertEqual(environment["PATH"], "/usr/bin")
    }

    func testExistingLoopbackAliasIsIgnored() throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .path
        let manager = LoopbackAliasManager(
            interfaceName: "lo0",
            address: "127.0.0.1",
            netmask: "255.0.0.0",
            markerPath: marker
        )
        try manager.ensure()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testPrivilegedLoopbackAliasLifecycle() throws {
        guard ProcessInfo.processInfo.environment["MIHOMO_DNS_PRIVILEGED_TESTS"] == "1" else {
            throw XCTSkip("set MIHOMO_DNS_PRIVILEGED_TESTS=1 and run as root")
        }
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .path
        let manager = LoopbackAliasManager(
            interfaceName: "lo0",
            address: "127.0.0.253",
            netmask: "255.0.0.0",
            markerPath: marker
        )
        if try manager.isPresent() {
            throw XCTSkip("temporary loopback alias is already in use")
        }
        defer { try? manager.removeIfManaged() }

        try manager.ensure()
        XCTAssertTrue(try manager.isPresent())
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        try manager.ensure()
        try manager.removeIfManaged()
        XCTAssertFalse(try manager.isPresent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testGlobalDNSPreferencesApplyAndRestore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferencesPath = root.appendingPathComponent("preferences.plist").path
        let backupPath = root.appendingPathComponent("backup.plist").path
        guard let preferences = SCPreferencesCreate(
            nil,
            "dev.linsheng.mihomo.daemon.tests.seed" as CFString,
            preferencesPath as CFString
        ) else {
            return XCTFail("cannot create test preferences")
        }
        XCTAssertTrue(SCPreferencesSetValue(preferences, kSCPrefCurrentSet, "/Sets/Test" as CFString))
        let dnsPath = "/Sets/Test/Network/Global/DNS" as CFString
        let original = [kSCPropNetDNSServerAddresses as String: ["1.1.1.1"]] as CFDictionary
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, dnsPath, original))
        guard SCPreferencesCommitChanges(preferences) else {
            throw XCTSkip("SCPreferences custom-file commit requires privileged SystemConfiguration access")
        }

        let manager = GlobalDNSPreferences(
            servers: ["127.0.0.53"],
            backupPath: backupPath,
            preferencesID: preferencesPath
        )
        try manager.apply()
        XCTAssertTrue(try manager.isApplied())
        XCTAssertTrue(try manager.containsManagedServerPersistently())
        SCPreferencesSynchronize(preferences)
        let managed = try XCTUnwrap(
            SCPreferencesPathGetValue(preferences, dnsPath) as? [String: Any]
        )
        XCTAssertEqual(managed[kSCPropNetDNSServerAddresses as String] as? [String], ["127.0.0.53"])

        let mixed = [kSCPropNetDNSServerAddresses as String: ["127.0.0.53", "8.8.8.8"]]
            as CFDictionary
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, dnsPath, mixed))
        XCTAssertTrue(SCPreferencesCommitChanges(preferences))
        XCTAssertTrue(try manager.containsManagedServerPersistently())
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, dnsPath, managed as CFDictionary))
        XCTAssertTrue(SCPreferencesCommitChanges(preferences))

        try manager.apply()
        try manager.restore()
        SCPreferencesSynchronize(preferences)
        let restored = SCPreferencesPathGetValue(preferences, dnsPath) as? [String: Any]
        XCTAssertEqual(restored?[kSCPropNetDNSServerAddresses as String] as? [String], ["1.1.1.1"])
        XCTAssertFalse(try manager.containsManagedServerPersistently())
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath))
    }

    func testGlobalDNSUpgradeRestoresLegacyBackupBeforeApplyingLoopbackBridge() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferencesPath = root.appendingPathComponent("preferences.plist").path
        let backupPath = root.appendingPathComponent("backup.plist").path
        let preferences = try XCTUnwrap(SCPreferencesCreate(
            nil, "dev.linsheng.mihomo.tests.dns-upgrade" as CFString, preferencesPath as CFString
        ))
        let dnsPath = "/Sets/Test/Network/Global/DNS" as CFString
        let key = kSCPropNetDNSServerAddresses as String
        let original: [String: Any] = [key: ["192.0.2.53"], "SearchDomains": ["corp.example"]]
        XCTAssertTrue(SCPreferencesSetValue(preferences, kSCPrefCurrentSet, "/Sets/Test" as CFString))
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, dnsPath, original as CFDictionary))
        guard SCPreferencesCommitChanges(preferences) else {
            throw XCTSkip("SCPreferences custom-file commit requires privileged SystemConfiguration access")
        }
        for legacyAddress in ["198.18.0.1", "198.18.0.2"] {
            let old = GlobalDNSPreferences(servers: [legacyAddress], backupPath: backupPath, preferencesID: preferencesPath)
            try old.apply()
            let upgraded = GlobalDNSPreferences(servers: ["127.0.0.53"], backupPath: backupPath, includeLegacyTUNDNS: true, preferencesID: preferencesPath)
            XCTAssertFalse(try upgraded.isApplied(), "Old local address must not satisfy the new DNS health check")
            XCTAssertTrue(try upgraded.containsManagedServerPersistently(), "Legacy DNS must block stopped-state success")
            try upgraded.restore()
            SCPreferencesSynchronize(preferences)
            let restored = try XCTUnwrap(SCPreferencesPathGetValue(preferences, dnsPath) as? [String: Any])
            XCTAssertEqual(restored[key] as? [String], ["192.0.2.53"])
            XCTAssertEqual(restored["SearchDomains"] as? [String], ["corp.example"])
            XCTAssertFalse(try upgraded.containsManagedServerPersistently())
            try upgraded.apply()
            XCTAssertTrue(try upgraded.isApplied())
            try upgraded.restore()
            SCPreferencesSynchronize(preferences)
            XCTAssertEqual((SCPreferencesPathGetValue(preferences, dnsPath) as? [String: Any])?[key] as? [String], ["192.0.2.53"])
        }
    }

    func testDNSPreferencesTargetsPrimaryServiceAndRestoresExactly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferencesPath = root.appendingPathComponent("preferences.plist").path
        let backupPath = root.appendingPathComponent("backup.plist").path
        guard let preferences = SCPreferencesCreate(
            nil,
            "dev.linsheng.mihomo.daemon.tests.service-seed" as CFString,
            preferencesPath as CFString
        ) else {
            return XCTFail("cannot create test preferences")
        }
        XCTAssertTrue(SCPreferencesSetValue(preferences, kSCPrefCurrentSet, "/Sets/Test" as CFString))
        let globalPath = "/Sets/Test/Network/Global/DNS" as CFString
        let servicePath = "/Sets/Test/Network/Service/service-1/DNS" as CFString
        let staleServicePath = "/Sets/Test/Network/Service/service-stale/DNS" as CFString
        let global = [kSCPropNetDNSServerAddresses as String: ["9.9.9.9"]] as CFDictionary
        let service = [
            kSCPropNetDNSServerAddresses as String: ["10.0.0.53"],
            kSCPropNetDNSSearchDomains as String: ["corp.example"],
        ] as CFDictionary
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, globalPath, global))
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, servicePath, service))
        let staleService = [
            kSCPropNetDNSServerAddresses as String: ["127.0.0.53", "8.8.8.8"]
        ] as CFDictionary
        XCTAssertTrue(SCPreferencesPathSetValue(preferences, staleServicePath, staleService))
        guard SCPreferencesCommitChanges(preferences) else {
            throw XCTSkip("SCPreferences custom-file commit requires privileged SystemConfiguration access")
        }

        let manager = GlobalDNSPreferences(
            servers: ["127.0.0.53"],
            backupPath: backupPath,
            preferencesID: preferencesPath,
            primaryServiceIDOverride: "service-1"
        )
        try manager.apply()
        SCPreferencesSynchronize(preferences)
        let managedService = SCPreferencesPathGetValue(preferences, servicePath) as? [String: Any]
        let untouchedGlobal = SCPreferencesPathGetValue(preferences, globalPath) as? [String: Any]
        XCTAssertEqual(
            managedService?[kSCPropNetDNSServerAddresses as String] as? [String],
            ["127.0.0.53"]
        )
        XCTAssertEqual(
            managedService?[kSCPropNetDNSSearchDomains as String] as? [String],
            ["corp.example"]
        )
        XCTAssertEqual(untouchedGlobal?[kSCPropNetDNSServerAddresses as String] as? [String], ["9.9.9.9"])

        try manager.restore()
        SCPreferencesSynchronize(preferences)
        let restored = SCPreferencesPathGetValue(preferences, servicePath) as? [String: Any]
        XCTAssertEqual(restored?[kSCPropNetDNSServerAddresses as String] as? [String], ["10.0.0.53"])
        XCTAssertTrue(try manager.containsManagedServerPersistently())
        XCTAssertTrue(SCPreferencesPathRemoveValue(preferences, staleServicePath))
        XCTAssertTrue(SCPreferencesCommitChanges(preferences))
        XCTAssertFalse(try manager.containsManagedServerPersistently())
        XCTAssertEqual(restored?[kSCPropNetDNSSearchDomains as String] as? [String], ["corp.example"])
    }

    func testDNSRestoreWithoutBackupCleansEveryExactScopeAndPreservesOtherKeys() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferencesPath = root.appendingPathComponent("preferences.plist").path
        let backupPath = root.appendingPathComponent("missing-backup.plist").path
        guard let preferences = SCPreferencesCreate(
            nil,
            "dev.linsheng.mihomo.daemon.tests.unbacked-seed" as CFString,
            preferencesPath as CFString
        ) else {
            return XCTFail("cannot create test preferences")
        }
        XCTAssertTrue(SCPreferencesSetValue(preferences, kSCPrefCurrentSet, "/Sets/Test" as CFString))
        let globalPath = "/Sets/Test/Network/Global/DNS" as CFString
        let stalePath = "/Sets/Test/Network/Service/stale-service/DNS" as CFString
        let mixedPath = "/Sets/Test/Network/Service/mixed-service/DNS" as CFString
        XCTAssertTrue(SCPreferencesPathSetValue(
            preferences,
            globalPath,
            [kSCPropNetDNSServerAddresses as String: ["127.0.0.53"]] as CFDictionary
        ))
        XCTAssertTrue(SCPreferencesPathSetValue(
            preferences,
            stalePath,
            [
                kSCPropNetDNSServerAddresses as String: ["127.0.0.53"],
                kSCPropNetDNSSearchDomains as String: ["corp.example"],
            ] as CFDictionary
        ))
        XCTAssertTrue(SCPreferencesPathSetValue(
            preferences,
            mixedPath,
            [kSCPropNetDNSServerAddresses as String: ["127.0.0.53", "8.8.8.8"]]
                as CFDictionary
        ))
        guard SCPreferencesCommitChanges(preferences) else {
            throw XCTSkip("SCPreferences custom-file commit requires privileged SystemConfiguration access")
        }

        let manager = GlobalDNSPreferences(
            servers: ["127.0.0.53"],
            backupPath: backupPath,
            preferencesID: preferencesPath
        )
        try manager.restore()
        SCPreferencesSynchronize(preferences)

        XCTAssertNil(SCPreferencesPathGetValue(preferences, globalPath))
        let cleaned = try XCTUnwrap(
            SCPreferencesPathGetValue(preferences, stalePath) as? [String: Any]
        )
        XCTAssertNil(cleaned[kSCPropNetDNSServerAddresses as String])
        XCTAssertEqual(
            cleaned[kSCPropNetDNSSearchDomains as String] as? [String],
            ["corp.example"]
        )
        let mixed = try XCTUnwrap(
            SCPreferencesPathGetValue(preferences, mixedPath) as? [String: Any]
        )
        XCTAssertEqual(
            mixed[kSCPropNetDNSServerAddresses as String] as? [String],
            ["127.0.0.53", "8.8.8.8"]
        )
        XCTAssertTrue(try manager.containsManagedServerPersistently())
    }

    func testAsyncFallbackWaitsForEveryPrimaryRequestWithoutOverflowFallback() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let firstPromise = eventLoop.makePromise(of: Data.self)
        let secondPromise = eventLoop.makePromise(of: Data.self)
        let primary = QueuedAsyncForwarder(
            futures: [firstPromise.futureResult, secondPromise.futureResult]
        )
        let fallback = StubAsyncForwarder(
            result: .success(Data(repeating: 2, count: 12))
        )
        let forwarder = FallbackAsyncDNSForwarder(primary: primary, fallback: fallback)

        let first = forwarder.forward(Data(repeating: 0, count: 12), on: eventLoop)
        let second = forwarder.forward(Data(repeating: 0, count: 12), on: eventLoop)
        XCTAssertEqual(primary.callCount, 2)
        XCTAssertEqual(fallback.callCount, 0)

        let firstResponse = Data(repeating: 3, count: 12)
        let secondResponse = Data(repeating: 4, count: 12)
        firstPromise.succeed(firstResponse)
        secondPromise.succeed(secondResponse)
        XCTAssertEqual(try first.wait(), firstResponse)
        XCTAssertEqual(try second.wait(), secondResponse)
        XCTAssertEqual(fallback.callCount, 0)
    }

    func testAsyncFallbackRunsOnlyAfterPrimaryFailure() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let fallbackResponse = Data(repeating: 2, count: 12)
        let primary = StubAsyncForwarder(result: .failure(TestError.unreachable))
        let fallback = StubAsyncForwarder(result: .success(fallbackResponse))
        let forwarder = FallbackAsyncDNSForwarder(primary: primary, fallback: fallback)

        XCTAssertEqual(
            try forwarder.forward(Data(repeating: 0, count: 12), on: eventLoop).wait(),
            fallbackResponse
        )
        XCTAssertEqual(primary.callCount, 1)
        XCTAssertEqual(fallback.callCount, 1)
    }

    func testAsyncFallbackBypassesPrimaryOnlyWhenRuntimeIsUnsafe() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let fallbackResponse = Data(repeating: 2, count: 12)
        let primary = StubAsyncForwarder(result: .success(Data(repeating: 1, count: 12)))
        let fallback = StubAsyncForwarder(result: .success(fallbackResponse))
        let safetyState = NetworkSafetyState()
        let forwarder = FallbackAsyncDNSForwarder(
            primary: primary,
            fallback: fallback,
            primaryAllowed: { _ in safetyState.isRuntimeReady() }
        )

        XCTAssertEqual(
            try forwarder.forward(Data(repeating: 0, count: 12), on: eventLoop).wait(),
            fallbackResponse
        )
        XCTAssertEqual(primary.callCount, 0)
        XCTAssertEqual(fallback.callCount, 1)
    }

    func testFakeIPManagedDomainNeverFallsBackToOriginalDNS() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let primary = StubAsyncForwarder(result: .failure(TestError.unreachable))
        let fallback = StubAsyncForwarder(result: .success(Data(repeating: 2, count: 12)))
        let policy = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
          fake-ip-filter-mode: blacklist
        """)
        let forwarder = FallbackAsyncDNSForwarder(
            primary: primary,
            fallback: fallback,
            fallbackAllowed: { policy.allowsOriginalDNSFallback(for: $0) }
        )

        XCTAssertThrowsError(
            try forwarder.forward(query(for: "managed.example"), on: eventLoop).wait()
        ) { error in
            guard case DNSForwardingError.originalDNSForbidden = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(primary.callCount, 1)
        XCTAssertEqual(fallback.callCount, 0)
    }

    func testUnsafeRuntimeStillBlocksOriginalDNSForFakeIPManagedDomain() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let primary = StubAsyncForwarder(result: .success(Data(repeating: 1, count: 12)))
        let fallback = StubAsyncForwarder(result: .success(Data(repeating: 2, count: 12)))
        let policy = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
        """)
        let forwarder = FallbackAsyncDNSForwarder(
            primary: primary,
            fallback: fallback,
            primaryAllowed: { _ in false },
            fallbackAllowed: { policy.allowsOriginalDNSFallback(for: $0) }
        )

        XCTAssertThrowsError(
            try forwarder.forward(query(for: "managed.example"), on: eventLoop).wait()
        )
        XCTAssertEqual(primary.callCount, 0)
        XCTAssertEqual(fallback.callCount, 0)
    }

    func testUnsafeRuntimeHealthProbeUsesOnlyPrimaryDNS() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let eventLoop = group.next()
        let primaryResponse = Data(repeating: 1, count: 12)
        let primary = StubAsyncForwarder(result: .success(primaryResponse))
        let fallback = StubAsyncForwarder(result: .success(Data(repeating: 2, count: 12)))
        let forwarder = FallbackAsyncDNSForwarder(
            primary: primary,
            fallback: fallback,
            primaryAllowed: { query in query == DNSMessage.runtimeHealthQuery },
            fallbackAllowed: { _ in false }
        )

        XCTAssertEqual(
            try forwarder.forward(DNSMessage.runtimeHealthQuery, on: eventLoop).wait(),
            primaryResponse
        )
        XCTAssertEqual(primary.callCount, 1)
        XCTAssertEqual(fallback.callCount, 0)
    }

    func testFakeIPBlacklistAllowsOriginalDNSOnlyForExplicitFilterMatches() {
        let policy = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
          fake-ip-filter:
            - localhost
            - '*.lan'
            - '+.real.example'
            - '.children.example'
            - 'xbox.*.microsoft.com'
            - 'geosite:private'
        """)

        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "localhost"))
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "router.lan"))
        XCTAssertFalse(policy.allowsOriginalDNSFallback(forDomain: "deep.router.lan"))
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "real.example"))
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "deep.real.example"))
        XCTAssertFalse(policy.allowsOriginalDNSFallback(forDomain: "children.example"))
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "a.children.example"))
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "xbox.live.microsoft.com"))
        XCTAssertFalse(policy.allowsOriginalDNSFallback(forDomain: "managed.example"))
    }

    func testFakeIPWhitelistAndRuleModesRemainFailClosedWhenAmbiguous() {
        let whitelist = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
          fake-ip-filter-mode: whitelist
          fake-ip-filter: ['+.managed.example']
        """)
        XCTAssertFalse(whitelist.allowsOriginalDNSFallback(forDomain: "managed.example"))
        XCTAssertTrue(whitelist.allowsOriginalDNSFallback(forDomain: "real.example"))

        let opaqueWhitelist = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
          fake-ip-filter-mode: whitelist
          fake-ip-filter:
            - 'rule-set:managed'
        """)
        XCTAssertFalse(opaqueWhitelist.allowsOriginalDNSFallback(forDomain: "unknown.example"))

        let ruleMode = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: fake-ip
          fake-ip-filter-mode: rule
          fake-ip-filter:
            - DOMAIN-SUFFIX,internal.example,real-ip
            - MATCH,fake-ip
        """)
        XCTAssertTrue(ruleMode.allowsOriginalDNSFallback(forDomain: "api.internal.example"))
        XCTAssertFalse(ruleMode.allowsOriginalDNSFallback(forDomain: "managed.example"))
    }

    func testNonFakeIPModeAllowsOriginalDNSFallback() {
        let policy = FakeIPDNSPolicy(yaml: """
        dns:
          enhanced-mode: redir-host
        """)
        XCTAssertTrue(policy.allowsOriginalDNSFallback(forDomain: "any.example"))
    }

    func testDNSBridgeFailureRestoresOriginalDNSWithoutRestartingMihomo() {
        var policy = DNSBridgeFailurePolicy(requiredFailures: 3)
        XCTAssertEqual(
            policy.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true),
            .debounce
        )
        XCTAssertEqual(
            policy.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true),
            .debounce
        )
        XCTAssertEqual(
            policy.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true),
            .restoreOriginalDNS
        )
        XCTAssertEqual(
            policy.decide(bridgeReady: true, upstreamRuntimeReady: true, networkOwned: false),
            .none
        )
    }

    func testDNSBridgeFailureDoesNotActWhenMihomoRuntimeIsUnavailable() {
        var policy = DNSBridgeFailurePolicy(requiredFailures: 1)
        XCTAssertEqual(
            policy.decide(bridgeReady: false, upstreamRuntimeReady: false, networkOwned: true),
            .none
        )
    }

    func testRuntimeRecoveryPolicyStartsWaitsAndRecovers() {
        var policy = RuntimeRecoveryPolicy(graceSeconds: 8)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 10), .debounce)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 11), .debounce)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 12), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 13), .wait)
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: true, nowNanoseconds: 14), .recovered)
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: true, nowNanoseconds: 15), .none)
    }

    func testRuntimeRecoveryPolicyFailsAfterGraceWindow() {
        var policy = RuntimeRecoveryPolicy(graceSeconds: 1, requiredFailures: 1)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 20), .start)
        XCTAssertEqual(
            policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 1_000_000_019),
            .wait
        )
        XCTAssertEqual(
            policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 1_000_000_020),
            .failed
        )
    }

    func testRuntimeRecoveryPolicyDoesNotActWithoutManagedNetwork() {
        var policy = RuntimeRecoveryPolicy(graceSeconds: 1)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 1), .none)
    }

    func testFlappingDNSCannotRestartAgainAfterOneSuccessfulProbeOrTemporaryRouteLoss() {
        var policy = RuntimeRecoveryPolicy(graceSeconds: 8, requiredFailures: 2, minimumRestartIntervalSeconds: 60)
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 0), .debounce)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: second), .start)
        XCTAssertEqual(policy.decide(runtimeReady: true, networkOwned: true, nowNanoseconds: 2 * second), .recovered)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 3 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: false, nowNanoseconds: 4 * second), .none)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 60 * second), .cooldown)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 61 * second), .debounce)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 62 * second), .start)
        XCTAssertEqual(policy.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 70 * second), .failed)
    }

    func testPublishedHealthIsServedOnlyWhileFresh() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-\(UUID().uuidString).json")
            .path
        defer { HealthSnapshotStore.remove(at: path) }

        let health = NetworkConsistencyHealth(
            controllerReachable: true,
            tunEnabled: true,
            tunInterface: "utun4",
            fakeIPMode: true,
            fakeIPRouteReady: true,
            dnsBridgeReady: true,
            mihomoDNSReady: true,
            systemDNSManaged: true,
            networkConsistent: true
        )
        let captured = Date()
        let generation = UUID().uuidString
        HealthSnapshotStore.publish(
            HealthSnapshot(health: health, generation: generation, capturedAt: captured),
            to: path
        )
        XCTAssertEqual(
            HealthSnapshotStore.readSnapshot(from: path, now: captured)?.generation,
            generation
        )

        XCTAssertEqual(HealthSnapshotStore.read(from: path, now: captured), health)
        XCTAssertEqual(
            HealthSnapshotStore.read(from: path, now: captured.addingTimeInterval(5)),
            health
        )
        // Past the freshness window the observer is presumed gone, and its last
        // reading describes a runtime that may no longer exist.
        XCTAssertNil(HealthSnapshotStore.read(from: path, now: captured.addingTimeInterval(7)))
        // A reading from the future is a clock change, not a fresh reading.
        XCTAssertNil(HealthSnapshotStore.read(from: path, now: captured.addingTimeInterval(-30)))
    }

    func testConfirmedHealthStaysFreshWithoutARewrite() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-\(UUID().uuidString).json")
            .path
        defer { HealthSnapshotStore.remove(at: path) }
        XCTAssertFalse(HealthSnapshotStore.confirm(at: path), "nothing to confirm before a publish")

        let health = NetworkConsistencyHealth(
            controllerReachable: true,
            tunEnabled: false,
            tunInterface: nil,
            fakeIPMode: true,
            fakeIPRouteReady: true,
            dnsBridgeReady: true,
            mihomoDNSReady: true,
            systemDNSManaged: true,
            networkConsistent: true
        )
        let captured = Date().addingTimeInterval(-60)
        HealthSnapshotStore.publish(
            HealthSnapshot(health: health, generation: "g", capturedAt: captured),
            to: path
        )
        let inode = try XCTUnwrap(
            try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
        )
        let now = Date()
        XCTAssertNil(HealthSnapshotStore.read(from: path, now: now), "a minute-old reading is stale")

        // The observer confirms an unchanged reading in place.
        XCTAssertTrue(HealthSnapshotStore.confirm(at: path, now: now))
        XCTAssertEqual(HealthSnapshotStore.read(from: path, now: now.addingTimeInterval(5)), health)
        XCTAssertNil(HealthSnapshotStore.read(from: path, now: now.addingTimeInterval(7)))
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int,
            inode,
            "confirming does not replace the file"
        )
    }

    func testConfigurationStillDecodesWithoutNewerKeys() throws {
        // A daemon.json written by an older version must keep decoding. Adding
        // `healthSnapshotPath` as a stored property made Codable require the
        // key, so every existing install would have failed to start after
        // upgrading — the end-to-end run caught that, no unit test did.
        let legacy = #"""
        {"systemDNSListen":{"host":"127.0.0.53","port":53},
         "mihomoDNS":{"host":"127.0.0.1","port":1153},
         "upstreamListen":{"host":"127.0.0.1","port":1054},
         "manageSystemDNS":true,"loopbackInterface":"lo0",
         "loopbackAlias":"127.0.0.53","loopbackNetmask":"255.0.0.0",
         "systemDNSBackupPath":"/tmp/mihomo-test/global-dns-backup.plist",
         "aliasMarkerPath":"/tmp/mihomo-test/alias-created",
         "queryTimeoutMilliseconds":5000,"fallbackDNSServers":[]}
        """#
        let configuration = try JSONDecoder().decode(
            ProxyConfiguration.self,
            from: Data(legacy.utf8)
        )
        XCTAssertEqual(configuration.healthSnapshotPath, "/tmp/mihomo-test/runtime-health.json")
        XCTAssertEqual(
            configuration.runtimeReloadRequestPath,
            "/tmp/mihomo-test/runtime-reload.json"
        )
    }

    func testRuntimeReloadRequestIsRootPrivateAndConsumedOnce() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("reload-\(UUID().uuidString).json")
            .path
        defer { RuntimeReloadRequestStore.remove(at: path) }
        let request = RuntimeReloadRequest(generation: UUID().uuidString)

        try RuntimeReloadRequestStore.publish(request, to: path)

        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, NSNumber(value: 0o600))
        XCTAssertEqual(RuntimeReloadRequestStore.consume(from: path), request)
        XCTAssertNil(RuntimeReloadRequestStore.consume(from: path))
    }

    func testPublishedHealthIsAbsentWhenNothingWasWritten() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).json")
            .path
        XCTAssertNil(HealthSnapshotStore.read(from: path))
    }

    func testDNSAcquisitionManagesOnceBridgeAnswers() {
        var policy = DNSAcquisitionPolicy()
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: false, nowNanoseconds: 1),
            .manage
        )
    }

    func testDNSAcquisitionReacquiresBridgeAfterRollbackLatch() {
        // Kernel + Mihomo DNS are healthy, but an earlier rollback removed the
        // loopback alias so the bridge no longer answers and ownership was
        // released. The observer must re-ensure the alias instead of latching
        // into passive observation (the ~76h stuck state seen in the logs).
        var policy = DNSAcquisitionPolicy()
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: false, systemDNSManaged: false, nowNanoseconds: 1),
            .reacquireBridge
        )
    }

    func testDNSAcquisitionRepairsBridgeAndManagesWithinSameAttempt() throws {
        var operations: [String] = []

        let result = try DNSAcquisitionAttempt.run(
            reprobeBridge: true,
            ensureAlias: { operations.append("ensure_alias") },
            bridgeReady: {
                operations.append("probe_bridge")
                return true
            },
            applyDNS: { operations.append("apply_dns") }
        )

        XCTAssertEqual(result, .managed)
        XCTAssertEqual(operations, ["ensure_alias", "probe_bridge", "apply_dns"])
    }

    func testDNSAcquisitionDoesNotClaimDNSWhileRepairedBridgeIsUnavailable() throws {
        var applied = false

        let result = try DNSAcquisitionAttempt.run(
            reprobeBridge: true,
            ensureAlias: {},
            bridgeReady: { false },
            applyDNS: { applied = true }
        )

        XCTAssertEqual(result, .bridgeUnavailable)
        XCTAssertFalse(applied)
    }

    func testDNSAcquisitionWithReadyBridgeDoesNotSpendASecondProbe() throws {
        var probed = false
        var applied = false

        let result = try DNSAcquisitionAttempt.run(
            reprobeBridge: false,
            ensureAlias: {},
            bridgeReady: {
                probed = true
                return false
            },
            applyDNS: { applied = true }
        )

        XCTAssertEqual(result, .managed)
        XCTAssertFalse(probed)
        XCTAssertTrue(applied)
    }

    func testDNSAcquisitionBacksOffInsteadOfThrashingTheLoopbackAlias() {
        // Observed in the field: once taking over system DNS started failing,
        // every tick rolled back (removing the loopback alias) and the next tick
        // re-created it, so 127.0.0.53 was added and removed every ~2 seconds
        // for eight minutes. A failure must buy silence, not an immediate retry.
        var policy = DNSAcquisitionPolicy(initialBackoffSeconds: 5, maximumBackoffSeconds: 120)
        let second: UInt64 = 1_000_000_000

        XCTAssertEqual(
            policy.decide(
                upstreamRuntimeReady: true,
                dnsBridgeReady: true,
                systemDNSManaged: false,
                nowNanoseconds: second
            ),
            .manage
        )
        policy.recordManageFailed(nowNanoseconds: second)

        // The rollback left the bridge down. Without backoff this would return
        // .reacquireBridge on the very next tick and restart the cycle.
        for tick in 2 ... 5 {
            XCTAssertEqual(
                policy.decide(
                    upstreamRuntimeReady: true,
                    dnsBridgeReady: false,
                    systemDNSManaged: false,
                    nowNanoseconds: UInt64(tick) * second
                ),
                .none,
                "tick \(tick) must stay quiet during backoff"
            )
        }
        // Once the window passes it tries again, so a transient conflict still
        // recovers on its own.
        XCTAssertEqual(
            policy.decide(
                upstreamRuntimeReady: true,
                dnsBridgeReady: false,
                systemDNSManaged: false,
                nowNanoseconds: 7 * second
            ),
            .reacquireBridge
        )
    }

    func testDNSAcquisitionBackoffGrowsAndIsCapped() {
        var policy = DNSAcquisitionPolicy(initialBackoffSeconds: 5, maximumBackoffSeconds: 20)
        let second: UInt64 = 1_000_000_000
        policy.recordManageFailed(nowNanoseconds: 0)
        // 5s window.
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: false, nowNanoseconds: 4 * second),
            .none
        )
        policy.recordManageFailed(nowNanoseconds: 0)
        // 10s window now.
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: false, nowNanoseconds: 9 * second),
            .none
        )
        // Keep failing; the delay must saturate at the cap rather than overflow.
        for _ in 0 ..< 40 {
            policy.recordManageFailed(nowNanoseconds: 0)
        }
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: false, nowNanoseconds: 19 * second),
            .none
        )
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: false, nowNanoseconds: 21 * second),
            .manage
        )
    }

    func testDNSAcquisitionSuccessClearsBackoff() {
        var policy = DNSAcquisitionPolicy(initialBackoffSeconds: 60)
        policy.recordManageFailed(nowNanoseconds: 0)
        policy.recordManageSucceeded()
        XCTAssertEqual(policy.consecutiveFailures, 0)
        XCTAssertEqual(
            policy.decide(
                upstreamRuntimeReady: true,
                dnsBridgeReady: true,
                systemDNSManaged: false,
                nowNanoseconds: 1
            ),
            .manage
        )
    }

    func testDNSAcquisitionMaintainsAliasWhileManaged() {
        var policy = DNSAcquisitionPolicy()
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: true, systemDNSManaged: true, nowNanoseconds: 1),
            .maintain
        )
    }

    func testDNSAcquisitionYieldsToBridgeFailurePolicyWhenManagedBridgeDrops() {
        // Managed but the bridge dropped: acquisition stays idle so the
        // dedicated bridge-failure policy owns the restore decision.
        var policy = DNSAcquisitionPolicy()
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: true, dnsBridgeReady: false, systemDNSManaged: true, nowNanoseconds: 1),
            .none
        )
    }

    func testEgressProbeIntervalGatesProbingAndWakeForcesIt() {
        var policy = EgressProbePolicy(intervalSeconds: 60)
        let second: UInt64 = 1_000_000_000
        XCTAssertTrue(policy.isProbeDue(nowNanoseconds: 10 * second, forced: false))
        policy.noteProbeStarted(nowNanoseconds: 10 * second)
        // Inside the interval a second probe must not be spent.
        XCTAssertFalse(policy.isProbeDue(nowNanoseconds: 40 * second, forced: false))
        // A wake forces one regardless of how recently we probed.
        XCTAssertTrue(policy.isProbeDue(nowNanoseconds: 41 * second, forced: true))
        policy.noteProbeStarted(nowNanoseconds: 41 * second)
        XCTAssertFalse(policy.isProbeDue(nowNanoseconds: 60 * second, forced: false))
        XCTAssertTrue(policy.isProbeDue(nowNanoseconds: 101 * second, forced: false))
    }

    func testCountingPoliciesAreCallCountersSoOffTickEvaluationsMustNotChargeThem() {
        // Pins the invariant behind evaluate(chargeFailures:). Both policies
        // count *calls*, not elapsed time: their ~6-second debounce exists only
        // because the 2-second timer used to be the sole caller. Now that wakes
        // and SystemConfiguration changes also drive evaluations, charging them
        // would satisfy the threshold instantly and restart the kernel.
        var runtime = RuntimeRecoveryPolicy(graceSeconds: 8, requiredFailures: 3)
        // Three calls at the *same* instant still reach .start — there is no
        // time gate to save us.
        XCTAssertEqual(runtime.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 1), .debounce)
        XCTAssertEqual(runtime.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 1), .debounce)
        XCTAssertEqual(runtime.decide(runtimeReady: false, networkOwned: true, nowNanoseconds: 1), .start)

        var bridge = DNSBridgeFailurePolicy(requiredFailures: 3)
        for _ in 0 ..< 2 {
            XCTAssertEqual(
                bridge.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true),
                .debounce
            )
        }
        XCTAssertEqual(
            bridge.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true),
            .restoreOriginalDNS
        )
    }

    func testEgressProbeDueStaysSetUntilAProbeActuallyStarts() {
        // A probe that was dropped (one already in flight) must not consume the
        // interval, otherwise the post-wake revalidation is silently skipped.
        var policy = EgressProbePolicy(intervalSeconds: 60)
        let second: UInt64 = 1_000_000_000
        XCTAssertTrue(policy.isProbeDue(nowNanoseconds: 10 * second, forced: false))
        // Caller did not call noteProbeStarted because schedule() returned false.
        XCTAssertTrue(policy.isProbeDue(nowNanoseconds: 11 * second, forced: false))
    }

    func testEgressReadingSequenceAdvancesOnlyOnNewResults() {
        // Regression guard for the defect where the 2s consistency tick folded
        // the same cached probe result repeatedly, reaching the failure
        // threshold off a single probe within seconds.
        let coordinator = EgressProbeCoordinator(
            configuration: ProxyConfiguration(),
            probe: { _ in .unreachable }
        )
        let initial = coordinator.latest()
        XCTAssertEqual(initial.outcome, .unknown)

        let published = expectation(description: "probe published")
        XCTAssertTrue(coordinator.schedule { _ in published.fulfill() })
        wait(for: [published], timeout: 2)

        let first = coordinator.latest()
        XCTAssertEqual(first.outcome, .unreachable)
        XCTAssertNotEqual(first.sequence, initial.sequence)
        // Reading again without a new probe must report the same sequence, so a
        // caller can tell it has already acted on this result.
        XCTAssertEqual(coordinator.latest(), first)
        XCTAssertEqual(coordinator.latest(), first)

        // Invalidation is itself a new observation (the old one is gone).
        coordinator.invalidate()
        let cleared = coordinator.latest()
        XCTAssertEqual(cleared.outcome, .unknown)
        XCTAssertNotEqual(cleared.sequence, first.sequence)
    }

    func testEgressSingleFailedProbeCannotReachRecoveryThreshold() {
        // Drive the policy the way the consistency tick does: many ticks per
        // probe. With one failed probe folded once, recovery must not trigger.
        var policy = EgressProbePolicy(intervalSeconds: 60, requiredFailures: 3)
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: second),
            .none
        )
        // One failed probe, folded exactly once.
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 61 * second),
            .debounce
        )
        // 29 further ticks occur before the next probe; none of them may fold a
        // result, so the policy state must be untouched.
        XCTAssertEqual(policy.consecutiveFailures, 1)
    }

    func testEgressProbeCoordinatorDropsConcurrentScheduleRequest() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let coordinator = EgressProbeCoordinator(
            configuration: ProxyConfiguration(),
            probe: { _ in
                started.signal()
                release.wait()
                return .reachable
            }
        )
        XCTAssertTrue(coordinator.schedule())
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        // A second request while one is in flight is refused, and the caller
        // learns about it so it can retry rather than lose the request.
        XCTAssertFalse(coordinator.schedule())
        release.signal()
    }

    func testEgressProbeRecoversOnlyAfterSustainedFailure() {
        var policy = EgressProbePolicy(requiredFailures: 3)
        // Egress must have worked at least once for a failure to count as a
        // regression.
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: 1),
            .none
        )
        for _ in 0 ..< 2 {
            XCTAssertEqual(
                policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 2),
                .debounce
            )
        }
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 3),
            .sustainedFailure
        )
    }

    func testEgressProbeNeverRecoversWhenPathNeverWorked() {
        // Offline machine or a genuinely dead proxy: every local signal reads
        // healthy, but restarting the runtime cannot help, so we must stay put
        // no matter how long it keeps failing.
        var policy = EgressProbePolicy(requiredFailures: 1)
        for tick in 1 ... 50 {
            XCTAssertEqual(
                policy.decide(
                    outcome: .unreachable,
                    runtimeReady: true,
                    nowNanoseconds: UInt64(tick) * 1_000_000_000
                ),
                .none
            )
        }
        XCTAssertFalse(policy.observedReachable)
    }

    func testEgressProbeRequiresFreshSuccessBeforeRecoveringAgain() {
        // After one recovery the new runtime must prove egress works before
        // another restart can be triggered — this is what forecloses a restart
        // loop, independently of the cooldown.
        var policy = EgressProbePolicy(cooldownSeconds: 600, requiredFailures: 1)
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: second),
            .none
        )
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 2 * second),
            .sustainedFailure
        )
        // Still broken after the restart, and well past the cooldown: no second
        // restart, because egress never came back.
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 900 * second),
            .none
        )
        // It works again, then regresses: now a restart is justified once more.
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: 910 * second),
            .none
        )
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 1_000 * second),
            .sustainedFailure
        )
    }

    func testEgressProbeCooldownHoldsAfterRecovery() {
        var policy = EgressProbePolicy(cooldownSeconds: 600, requiredFailures: 1)
        let second: UInt64 = 1_000_000_000
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: second),
            .none
        )
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: second),
            .sustainedFailure
        )
        // Egress recovers and regresses again inside the cooldown window.
        XCTAssertEqual(
            policy.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: 100 * second),
            .none
        )
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 300 * second),
            .debounce
        )
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 602 * second),
            .sustainedFailure
        )
    }

    func testEgressProbeIgnoresUnknownAndUnhealthyRuntime() {
        var policy = EgressProbePolicy(requiredFailures: 1)
        // No probe result yet, or no real outbound proxy selected.
        XCTAssertEqual(
            policy.decide(outcome: .unknown, runtimeReady: true, nowNanoseconds: 1),
            .none
        )
        // The rest of the runtime is already broken; other policies own that.
        XCTAssertEqual(
            policy.decide(outcome: .unreachable, runtimeReady: false, nowNanoseconds: 2),
            .none
        )
        // A success clears accumulated failures.
        var recovering = EgressProbePolicy(requiredFailures: 2)
        XCTAssertEqual(
            recovering.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: 0),
            .none
        )
        XCTAssertEqual(
            recovering.decide(outcome: .unreachable, runtimeReady: true, nowNanoseconds: 1),
            .debounce
        )
        XCTAssertEqual(
            recovering.decide(outcome: .reachable, runtimeReady: true, nowNanoseconds: 2),
            .none
        )
        XCTAssertEqual(recovering.consecutiveFailures, 0)
    }

    func testEgressProbeCoordinatorPublishesResultAndInvalidateDropsIt() {
        let configuration = ProxyConfiguration()
        let coordinator = EgressProbeCoordinator(
            configuration: configuration,
            probe: { _ in .unreachable }
        )
        XCTAssertEqual(coordinator.latest().outcome, .unknown)

        let published = expectation(description: "probe published")
        coordinator.schedule { _ in published.fulfill() }
        wait(for: [published], timeout: 2)
        XCTAssertEqual(coordinator.latest().outcome, .unreachable)

        // Across a sleep boundary the old measurement no longer describes the
        // current network.
        coordinator.invalidate()
        XCTAssertEqual(coordinator.latest().outcome, .unknown)
    }

    func testEgressProbeCoordinatorDiscardsResultRacingAnInvalidate() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let coordinator = EgressProbeCoordinator(
            configuration: ProxyConfiguration(),
            probe: { _ in
                started.signal()
                release.wait()
                return .reachable
            }
        )
        coordinator.schedule()
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        // Invalidate while the probe is still running: its result describes a
        // network that no longer exists and must not be published.
        coordinator.invalidate()
        release.signal()
        // Give the probe queue a chance to complete before asserting.
        let settled = expectation(description: "probe settled")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertEqual(coordinator.latest().outcome, .unknown)
    }

    func testDNSAcquisitionIdleWhenKernelRuntimeUnavailable() {
        var policy = DNSAcquisitionPolicy()
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: false, dnsBridgeReady: false, systemDNSManaged: false, nowNanoseconds: 1),
            .none
        )
        XCTAssertEqual(
            policy.decide(upstreamRuntimeReady: false, dnsBridgeReady: true, systemDNSManaged: true, nowNanoseconds: 1),
            .none
        )
    }

    func testRotatingFileWriterCapsEachGeneration() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("service.log").path
        let writer = RotatingFileWriter(path: path, maximumFileBytes: 10, retainedFiles: 2)

        XCTAssertTrue(writer.append(Data(repeating: 1, count: 7)))
        XCTAssertTrue(writer.append(Data(repeating: 2, count: 7)))
        XCTAssertTrue(writer.flush())

        let current = try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber
        let rotated = try FileManager.default.attributesOfItem(atPath: "\(path).1")[.size] as? NSNumber
        XCTAssertEqual(current?.intValue, 4)
        XCTAssertEqual(rotated?.intValue, 10)
    }

    func testRestartBackoffIsExponentialAndOpensCircuit() {
        var policy = RestartBackoffPolicy(
            baseDelayMilliseconds: 100,
            maximumDelayMilliseconds: 250,
            maximumFailures: 4,
            stableRuntimeMilliseconds: 1_000
        )

        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .retry(delayMilliseconds: 100, failures: 1))
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .retry(delayMilliseconds: 200, failures: 2))
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .retry(delayMilliseconds: 250, failures: 3))
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 0), .open(failures: 4))
        XCTAssertEqual(policy.recordFailure(runtimeMilliseconds: 1_000), .retry(delayMilliseconds: 100, failures: 1))
    }

    func testProxyServerHostsAreReadFromTheProxiesBlockOnly() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-\(UUID().uuidString).yaml")
            .path
        defer { try? FileManager.default.removeItem(atPath: path) }
        // A `server:` key also appears under other blocks; only the proxies'
        // own servers are dialled, so only those matter.
        let config = """
        mixed-port: 7897
        dns:
          enable: true
          server: 1.1.1.1
        proxies:
          - name: JP
            type: trojan
            server: jp.example.com
            port: 443
          - name: US
            type: vmess
            server: 203.0.113.9
            port: 443
          - name: Dup
            server: jp.example.com
            port: 8443
        rules:
          - MATCH,Proxy
        """
        try config.write(toFile: path, atomically: true, encoding: .utf8)
        let hosts = ProxyServerResolution.serverHosts(configPath: path)
        XCTAssertEqual(hosts, ["jp.example.com", "203.0.113.9"], "deduplicated, proxies block only")
        XCTAssertFalse(hosts.contains("1.1.1.1"), "the DNS block's server is not a proxy server")
    }

    func testALiteralProxyAddressNeedsNoResolution() {
        XCTAssertTrue(ProxyServerResolution.isIPv4("203.0.113.9"))
        XCTAssertFalse(ProxyServerResolution.isIPv4("jp.example.com"))
        XCTAssertFalse(ProxyServerResolution.isIPv4("203.0.113"))
        XCTAssertFalse(ProxyServerResolution.isIPv4("203.0.113.999"))
    }

    func testLoopDetectionIsInertWithoutATunnel() {
        // With no tunnel there is no route to loop through, so the check must
        // not resolve anything or report anything.
        let findings = ProxyServerResolution.loopingServers(
            configPath: "/nonexistent",
            resolver: Endpoint(host: "127.0.0.1", port: 1054),
            tunnelInterface: nil
        )
        XCTAssertTrue(findings.isEmpty)
    }

    func testLoopbackDoesNotRouteThroughATunnel() throws {
        // Sanity-checks the routing lookup the detector relies on: loopback
        // must resolve to lo0 on any machine, tunnel or not.
        let interface = try XCTUnwrap(ProxyServerResolution.routeInterface(for: "127.0.0.1"))
        XCTAssertEqual(interface, "lo0")
    }

    func testErrorAndWarningLinesKeepTheirText() throws {
        let accumulator = SanitizedProcessLogAccumulator(maximumLines: 2)
        let message =
            "level=warning url=https://secret.example/sub?token=credential\n" +
            "level=error dial failed host=private.example proxy=Node-A\n"
        let raw = Data(message.utf8)

        let summary = try XCTUnwrap(accumulator.ingest(raw))
        let text = try XCTUnwrap(String(data: summary, encoding: .utf8))
        XCTAssertTrue(text.contains("event=mihomo_output_summary"))
        XCTAssertTrue(text.contains("lines=2"))
        XCTAssertTrue(text.contains("warning=1"))
        XCTAssertTrue(text.contains("error=1"))

        // The error keeps what identifies the failure: reason, host, proxy.
        XCTAssertTrue(text.contains("dial failed"))
        XCTAssertTrue(text.contains("private.example"))
        XCTAssertTrue(text.contains("proxy=Node-A"))

        // Warnings keep their text too, since the failure that motivated this
        // — a proxy accepting connections and never completing one — reports as
        // a timeout at warning, not as an error.
        XCTAssertTrue(text.contains("level=warning"))
        // Credentials are stripped from both levels regardless.
        XCTAssertFalse(text.contains("credential"))
        XCTAssertTrue(text.contains("https://secret.example/<redacted>"))
        XCTAssertFalse(text.contains("/sub"), "subscription paths are credentials")
    }

    func testWarningRetentionIsBoundedFarBelowErrors() throws {
        // Warnings outnumber errors by roughly two hundred to one, so a window
        // keeps only a sample of them while every count stays exact.
        let accumulator = SanitizedProcessLogAccumulator(
            maximumLines: 200,
            maximumRetainedErrors: 64,
            maximumRetainedWarnings: 4
        )
        let kinds = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        let raw = Data((0 ..< 200).map { "level=warning slow dial via \(kinds[$0 % kinds.count])\n" }
            .joined().utf8)
        let summary = try XCTUnwrap(accumulator.ingest(raw))
        let text = try XCTUnwrap(String(data: summary, encoding: .utf8))
        XCTAssertTrue(text.contains("warning=200"), "the count stays exact")
        XCTAssertEqual(text.components(separatedBy: "slow dial via").count - 1, 4)
        XCTAssertTrue(text.contains("slow dial via alpha repeated=25"))
    }

    func testRepeatedFaultIsKeptOnceWithItsCount() throws {
        // A switch of network interface printed thousands of bind failures that
        // differed only in their time and source port.
        let accumulator = SanitizedProcessLogAccumulator(maximumLines: 300)
        let raw = Data((0 ..< 300).map {
            "time=\"2026-12-18T09:55:\(10 + $0 % 40).\($0)+08:00\" level=warning " +
            "msg=\"[UDP] 198.18.0.1:\(50_000 + $0) --> 8.8.8.8:53 error: listen udp :0: device not configured\"\n"
        }.joined().utf8)
        let summary = try XCTUnwrap(accumulator.ingest(raw))
        let text = try XCTUnwrap(String(data: summary, encoding: .utf8))
        XCTAssertTrue(text.contains("level=warning event=mihomo_output_summary"))
        XCTAssertTrue(text.contains("warning=300"))
        XCTAssertEqual(text.components(separatedBy: "device not configured").count - 1, 1)
        XCTAssertTrue(text.contains("repeated=300"))
    }

    func testHealthyKernelOutputIsNotWritten() throws {
        // Info is counted and never kept, so a window of it records nothing
        // worth a write.
        let accumulator = SanitizedProcessLogAccumulator(maximumLines: 3)
        let raw = Data((0 ..< 3).map { "level=info [TCP] connection \($0) matched\n" }.joined().utf8)
        XCTAssertNil(accumulator.ingest(raw))
        XCTAssertNil(accumulator.finish())

        let errorWindow = SanitizedProcessLogAccumulator(maximumLines: 2)
        let failure = Data("level=info fine\nlevel=error dial failed\n".utf8)
        let summary = try XCTUnwrap(errorWindow.ingest(failure))
        let text = try XCTUnwrap(String(data: summary, encoding: .utf8))
        XCTAssertTrue(text.contains("level=error event=mihomo_output_summary"))
    }

    func testRetainedErrorsDropCredentialsButKeepTheFailure() {
        let redact = SanitizedProcessLogRedaction.redact

        // A subscription URL may carry access material in its path or query.
        let subscription = redact("level=error provider update https://example.com/sub?token=abc123")
        XCTAssertFalse(subscription.contains("abc123"))
        XCTAssertFalse(subscription.contains("/sub"))
        XCTAssertTrue(subscription.contains("https://example.com/<redacted>"))

        // Proxy credentials embedded in a URL.
        let credentials = redact("level=error dial ss://user:hunter2@node.example:8388 failed")
        XCTAssertFalse(credentials.contains("hunter2"))
        XCTAssertTrue(credentials.contains("node.example"))

        // Key/value secrets in any shape.
        XCTAssertFalse(redact("level=error secret=s3cr3tvalue").contains("s3cr3tvalue"))
        XCTAssertFalse(redact("level=error \"password\": \"letmein\"").contains("letmein"))
        XCTAssertFalse(
            redact("level=error uuid=b1e5f4a2-0000-4000-8000-abcdefabcdef").contains("b1e5f4a2")
        )
        XCTAssertFalse(
            redact("Authorization: Bearer short-secret").contains("short-secret")
        )
        XCTAssertFalse(
            redact("proxy-authorization: Basic dXNlcjpwYXNz").contains("dXNlcjpwYXNz")
        )
        XCTAssertFalse(redact("Cookie: session=short-cookie").contains("short-cookie"))
        XCTAssertFalse(
            redact("provider https://only-token@example.com/private").contains("only-token")
        )
        XCTAssertFalse(
            redact("provider https://example.com/sub/path-secret").contains("path-secret")
        )

        // What diagnosis needs survives untouched.
        let failure = redact(
            "level=error connection refused host=www.google.com ip=142.250.72.4 proxy=JP-01"
        )
        XCTAssertTrue(failure.contains("connection refused"))
        XCTAssertTrue(failure.contains("www.google.com"))
        XCTAssertTrue(failure.contains("142.250.72.4"))
        XCTAssertTrue(failure.contains("JP-01"))
    }

    func testRetainedErrorsAreBoundedPerWindow() throws {
        // A persistent fault must not fill the disk; the count stays exact
        // even once the retained sample is capped.
        let accumulator = SanitizedProcessLogAccumulator(
            maximumLines: 100,
            maximumRetainedErrors: 3
        )
        let kinds = ["refused", "reset", "timeout", "unreachable", "closed"]
        let raw = Data((0 ..< 100).map { "level=error failure \(kinds[$0 % kinds.count])\n" }
            .joined().utf8)
        let summary = try XCTUnwrap(accumulator.ingest(raw))
        let text = try XCTUnwrap(String(data: summary, encoding: .utf8))
        XCTAssertTrue(text.contains("error=100"))
        XCTAssertEqual(text.components(separatedBy: "level=error failure").count - 1, 3)
    }

    func testSanitizedProcessLogMigrationRemovesLegacyAndV1GenerationsOnlyOnce() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("mihomo.log").path
        for candidate in [path, "\(path).1", "\(path).2", "\(path).3"] {
            try Data("Authorization: Bearer leaked-short-token\n".utf8)
                .write(to: URL(fileURLWithPath: candidate))
        }
        try Data("old marker\n".utf8).write(
            to: URL(fileURLWithPath: "\(path).sanitized-v1")
        )

        try SanitizedProcessLogMigration.prepare(logPath: path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(path).sanitized-v1"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(path).sanitized-v2"))

        try Data("event=mihomo_output_summary\n".utf8).write(to: URL(fileURLWithPath: path))
        try SanitizedProcessLogMigration.prepare(logPath: path)
        XCTAssertEqual(
            try String(contentsOfFile: path, encoding: .utf8),
            "event=mihomo_output_summary\n"
        )
    }
}

private func query(for domain: String) -> Data {
    var data = Data([
        0x12, 0x34, 0x01, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])
    for label in domain.split(separator: ".") {
        data.append(UInt8(label.utf8.count))
        data.append(contentsOf: label.utf8)
    }
    data.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01])
    return data
}

private enum TestError: Error {
    case unreachable
}

private final class StubAsyncForwarder: AsyncDNSForwarding, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<Data, Error>
    private var calls = 0

    init(result: Result<Data, Error>) {
        self.result = result
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func forward(_ query: Data, on eventLoop: EventLoop) -> EventLoopFuture<Data> {
        lock.lock()
        calls += 1
        lock.unlock()
        return eventLoop.makeFutureWithTask { try self.result.get() }
    }
}

private final class QueuedAsyncForwarder: AsyncDNSForwarding, @unchecked Sendable {
    private let lock = NSLock()
    private var futures: [EventLoopFuture<Data>]
    private var calls = 0

    init(futures: [EventLoopFuture<Data>]) {
        self.futures = futures
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func forward(_ query: Data, on eventLoop: EventLoop) -> EventLoopFuture<Data> {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return futures.removeFirst()
    }
}

extension CoreTests {
    func testBridgeFailureDoesNotRestartHealthyKernelOrRewriteDNSOnEveryProbe() {
        let health = NetworkConsistencyHealth(controllerReachable: true, tunEnabled: true, tunInterface: "utun7",
            fakeIPMode: true, fakeIPRouteReady: true, dnsBridgeReady: false, mihomoDNSReady: true,
            systemDNSManaged: true, networkConsistent: false)
        XCTAssertTrue(health.enhancedKernelReady)
        var bridge = DNSBridgeFailurePolicy(), runtime = RuntimeRecoveryPolicy(), acquisition = DNSAcquisitionPolicy()
        for ready in [false, true, false, true, false, true] {
            XCTAssertNotEqual(bridge.decide(bridgeReady: ready, upstreamRuntimeReady: health.enhancedKernelReady,
                networkOwned: true), .restoreOriginalDNS)
            XCTAssertEqual(runtime.decide(runtimeReady: health.enhancedKernelReady, networkOwned: true, nowNanoseconds: 1), .none)
        }
        for _ in 0..<2 {
            XCTAssertEqual(bridge.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true), .debounce)
        }
        XCTAssertEqual(bridge.decide(bridgeReady: false, upstreamRuntimeReady: true, networkOwned: true), .restoreOriginalDNS)
        acquisition.recordManageFailed(nowNanoseconds: 10_000_000_000)
        for tick in 11...14 {
            XCTAssertEqual(acquisition.decide(upstreamRuntimeReady: true, dnsBridgeReady: true,
                systemDNSManaged: false, nowNanoseconds: UInt64(tick) * 1_000_000_000), .none)
        }
        XCTAssertEqual(acquisition.decide(upstreamRuntimeReady: true, dnsBridgeReady: true,
            systemDNSManaged: false, nowNanoseconds: 15_000_000_000), .manage)
    }
    func testLoopbackFallbackMigrationDoesNotClaimScopedOrMixedLegacyResolvers() {
        let sets = ManagedDNSDictionaryCleanup.restorationServerSets(for: ["127.0.0.53"], includeLegacyTUNDNS: true)
        let key = kSCPropNetDNSServerAddresses as String
        for address in ["127.0.0.53", "198.18.0.1", "198.18.0.2"] {
            XCTAssertEqual(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [key: [address]]), [address])
            XCTAssertNil(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [key: [address], "ServiceIdentifier": 2]))
            XCTAssertNil(ManagedDNSDictionaryCleanup.matchingServers(sets, in: [key: [address, "192.0.2.53"]]))
        }
    }
}

extension CoreTests {
    func testResidentTransitionRetainsAllProcessAndDNSBoundaries() throws {
        let standby = ProxyConfiguration(
            manageSystemDNS: false, globalDNSFallbackEnabled: false,
            enhancedTUNEnabled: false, systemProxyEnabled: true,
            mihomoProcess: .init(), controllerEndpoint: .init(host: "127.0.0.1", port: 19090),
            controllerSecret: "test-only"
        )
        var enhanced = standby
        enhanced.enhancedTUNEnabled = true
        enhanced.enhancedTUNResumeEnabled = true
        enhanced.manageSystemDNS = true
        enhanced.globalDNSFallbackEnabled = true
        try enhanced.validate()
        XCTAssertTrue(standby.permitsResidentTransition(to: enhanced))
        XCTAssertTrue(enhanced.permitsResidentTransition(to: standby))
        XCTAssertEqual(enhanced.systemProxyEnabled, true)
        let mutations: [(inout ProxyConfiguration) -> Void] = [
            { $0.controllerSecret = "changed" },
            { $0.controllerEndpoint = .init(host: "127.0.0.1", port: 19091) },
            { $0.upstreamListen.port = 1055 },
            { $0.mihomoDNS.port = 1154 },
            { $0.systemDNSListen.host = "127.0.0.54" },
            { $0.systemDNSBackupPath += ".other" },
            { $0.aliasMarkerPath += ".other" },
            { $0.loopbackAlias = "127.0.0.54" },
            { $0.mihomoProcess?.binaryPath += ".other" },
            { $0.mihomoProcess?.configPath += ".other" },
            { $0.mihomoProcess?.pidPath += ".other" },
            { $0.fallbackDNSServers = ["192.0.2.53"] },
        ]
        for mutate in mutations {
            var invalid = enhanced
            mutate(&invalid)
            XCTAssertFalse(standby.permitsResidentTransition(to: invalid))
        }
    }

    func testResidentHandoffIsConsumedOnceAndLegacyRequestsStillRestart() throws {
        let generation = UUID().uuidString
        let legacy = try JSONDecoder().decode(RuntimeReloadRequest.self,
            from: Data("{\"generation\":\"\(generation)\"}".utf8))
        XCTAssertNil(legacy.residentTransition)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { RuntimeReloadRequestStore.remove(at: path) }
        let request = RuntimeReloadRequest(generation: generation, residentTransition: true)
        try RuntimeReloadRequestStore.publish(request, to: path)
        XCTAssertEqual(RuntimeReloadRequestStore.consume(from: path), request)
        XCTAssertNil(RuntimeReloadRequestStore.consume(from: path))
        XCTAssertThrowsError(try RuntimeReloadRequestStore.publish(
            .init(generation: "invalid", residentTransition: true), to: path))
    }

    func testResidentSettingsPreserveModeWithoutCopyingPrivilegedFields() throws {
        let profile = "mode: rule\ntun:\n  enable: false\ndns:\n  nameserver: [tcp://127.0.0.1:1054]\n"
        let current = Data(#"{"mode":"Global","ipv6":false,"log-level":"warning","tun":{"enable":true},"secret":"do-not-copy","dns":{"nameserver":["192.0.2.53"]}}"#.utf8)
        let rendered = try MihomoConfigurator.preservingResidentSettings(current, in: profile)
        XCTAssertTrue(rendered.contains("mode: global"))
        XCTAssertTrue(rendered.contains("ipv6: false"))
        XCTAssertTrue(rendered.contains("enable: false"))
        XCTAssertTrue(rendered.contains("tcp://127.0.0.1:1054"))
        XCTAssertFalse(rendered.contains("do-not-copy"))
        XCTAssertFalse(rendered.contains("192.0.2.53"))
        XCTAssertThrowsError(try MihomoConfigurator.preservingResidentSettings(Data("{}".utf8), in: profile))
    }

    func testProxyResolutionDiagnosticsDoNotBlockOrPublishAnInvalidatedRuntime() {
        let probe = ProxyServerResolutionProbe()
        let started = expectation(description: "slow DNS started")
        let release = DispatchSemaphore(value: 0)
        let stale = expectation(description: "stale result must be discarded")
        stale.isInverted = true
        probe.schedule(operation: { cancelled in
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            XCTAssertTrue(cancelled())
            return []
        }, completion: { _ in stale.fulfill() })
        wait(for: [started], timeout: 1)
        // Cancellation must return while the diagnostic is still blocked.
        probe.invalidate()
        release.signal()
        let fresh = expectation(description: "new runtime can diagnose")
        probe.schedule(operation: { cancelled in
            XCTAssertFalse(cancelled())
            return []
        }, completion: { _ in fresh.fulfill() })
        wait(for: [fresh, stale], timeout: 0.2)
    }
}
