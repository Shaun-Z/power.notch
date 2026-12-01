//
//  WidgetPayloadCompatibilityTests.swift
//
//  TASK-009 spec 4 — widget payload Codable with the new optional `deviceHistories`.
//  The payload `schemaVersion` is not bumped (stays 4) and the widget does not enforce equality, so the
//  required behaviours are: new payload round-trips, an old payload decodes with `deviceHistories == nil`,
//  and a differing version still decodes faithfully. Hostile input must decode to nil, never throw.
//

import Foundation
import Testing
@testable import AIUsageCore

struct WidgetPayloadCompatibilityTests {
    private let stamp = Date(timeIntervalSince1970: 1_800_000_000)  // whole seconds: stable through ISO8601

    private func isoDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func isoEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func decode(_ json: String) -> AIUsageWidgetPayload? {
        try? isoDecoder().decode(AIUsageWidgetPayload.self, from: Data(json.utf8))
    }

    private func point(_ key: String, tokens: Int64, cost: Double, requests: Int) -> AIUsageWidgetDailyPoint {
        AIUsageWidgetDailyPoint(dayKey: key, tokens: tokens, cost: cost, requests: requests)
    }

    private func device(_ id: String, name: String, local: Bool, tokens: Int64) -> AIUsageWidgetDeviceHistory {
        AIUsageWidgetDeviceHistory(
            deviceID: id,
            displayName: name,
            platform: "macos",
            isLocal: local,
            updatedAt: stamp,
            dailyHistory: [point("2026-11-30", tokens: tokens, cost: 0.5, requests: 2)],
            hourlyHistory: [point("2026-11-30T10", tokens: tokens, cost: 0.5, requests: 2)]
        )
    }

    private func payload(deviceHistories: [AIUsageWidgetDeviceHistory]?) -> AIUsageWidgetPayload {
        let page = AIUsageWidgetProviderPage(
            id: "claude",
            displayName: "Claude",
            shortName: "Claude",
            iconAssetName: "ProviderIcon-claude",
            symbolName: "sparkles",
            accentRed: 0.88, accentGreen: 0.52, accentBlue: 0.36,
            innerRed: 0.36, innerGreen: 0.78, innerBlue: 1.0,
            planName: "Max",
            accountLabel: nil,
            sourceLabel: "oauth",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: stamp,
            ringGroups: [],
            balance: nil,
            dailyHistory: [point("2026-11-30", tokens: 1_000, cost: 0.5, requests: 2)],
            hourlyHistory: [point("2026-11-30T10", tokens: 1_000, cost: 0.5, requests: 2)],
            costCurrencySymbol: "$",
            deviceHistories: deviceHistories
        )
        return AIUsageWidgetPayload(
            schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
            updatedAt: stamp,
            showRemainingPercent: true,
            hideAccountEmails: false,
            providers: [page]
        )
    }

    /// A payload-shaped document WITHOUT `deviceHistories`, i.e. what an older app build writes.
    private var legacyPayloadJSON: String {
        """
        {"schemaVersion": \(AIUsageWidgetSharedConstants.currentSchemaVersion),
         "updatedAt": "2027-01-15T08:00:00Z",
         "showRemainingPercent": true,
         "hideAccountEmails": false,
         "providers": [{"id": "claude",
                        "displayName": "Claude", "shortName": "Claude",
                        "iconAssetName": "ProviderIcon-claude", "symbolName": "sparkles",
                        "accentRed": 0.88, "accentGreen": 0.52, "accentBlue": 0.36,
                        "innerRed": 0.36, "innerGreen": 0.78, "innerBlue": 1.0,
                        "planName": "Max", "sourceLabel": "oauth",
                        "ringGroups": [],
                        "dailyHistory": [{"dayKey": "2026-11-30", "tokens": 1000, "cost": 0.5, "requests": 2}],
                        "hourlyHistory": [],
                        "costCurrencySymbol": "$"}]}
        """
    }

    // MARK: - P1 round-trip

    @Test func payloadWithDeviceHistoriesRoundTrips() throws {
        let devices = [
            device("mac-local", name: "Studio", local: true, tokens: 1_000),
            device("peer-a", name: "Alpha", local: false, tokens: 250)
        ]
        let original = payload(deviceHistories: devices)
        let data = try isoEncoder().encode(original)
        let decoded = try isoDecoder().decode(AIUsageWidgetPayload.self, from: data)

        #expect(decoded.schemaVersion == original.schemaVersion)
        let decodedDevices = try #require(decoded.providers.first?.deviceHistories,
                                         "deviceHistories did not survive the round trip")
        #expect(decodedDevices == devices, "device histories changed across encode/decode")
        #expect(decodedDevices.first?.isLocal == true)
        #expect(decodedDevices.first?.dailyHistory.first?.tokens == 1_000)
        #expect(decoded.providers.first?.dailyHistory == original.providers.first?.dailyHistory)
    }

    // MARK: - P2/P3 absent vs empty

    @Test func legacyPayloadWithoutDeviceHistoriesDecodesWithNilField() throws {
        let decoded = try #require(decode(legacyPayloadJSON), "an old payload must still decode")
        let page = try #require(decoded.providers.first)
        #expect(page.deviceHistories == nil, "an absent field must be nil, not an empty array")
        #expect(page.dailyHistory.count == 1, "existing trend data must survive")
        #expect(decoded.providers.count == 1)
    }

    @Test func explicitEmptyDeviceHistoriesStaysDistinctFromNil() throws {
        let json = legacyPayloadJSON.replacingOccurrences(
            of: "\"costCurrencySymbol\": \"$\"}]",
            with: "\"costCurrencySymbol\": \"$\", \"deviceHistories\": []}]"
        )
        let decoded = try #require(decode(json))
        let page = try #require(decoded.providers.first)
        #expect(page.deviceHistories?.isEmpty == true, "an explicit empty list must decode as empty, not nil")
    }

    // MARK: - P4/P5 version tolerance (no equality enforcement)

    @Test func differingSchemaVersionStillDecodesWithoutEnforcement() throws {
        for version in [AIUsageWidgetSharedConstants.currentSchemaVersion + 1,
                        AIUsageWidgetSharedConstants.currentSchemaVersion - 1,
                        0] {
            let json = legacyPayloadJSON.replacingOccurrences(
                of: "\"schemaVersion\": \(AIUsageWidgetSharedConstants.currentSchemaVersion)",
                with: "\"schemaVersion\": \(version)"
            )
            let decoded = try #require(decode(json), "schemaVersion \(version) must still decode")
            #expect(decoded.schemaVersion == version, "the decoder must report the version it read")
            #expect(decoded.providers.count == 1, "a differing version must not drop content")
        }
    }

    // MARK: - P6 hostile input

    @Test func corruptPayloadsDecodeToNil() {
        let truncated = String(legacyPayloadJSON.prefix(legacyPayloadJSON.count / 2))
        for input in ["", "{}", "{not json", truncated, "[]", "null", #"{"schemaVersion": "four"}"#] {
            #expect(decode(input) == nil, "input \(String(input.prefix(20)).debugDescription) must decode to nil")
        }
    }

    // MARK: - P7 forward compatibility

    @Test func unknownKeysInsideADeviceEntryAreIgnored() throws {
        // Forward compatibility: a newer app may add a field to a device history. An older decoder must
        // ignore it and keep the device, not fail the whole payload (which would blank the widget).
        let data = try isoEncoder().encode(payload(deviceHistories: [
            device("mac-local", name: "Studio", local: true, tokens: 10)
        ]))
        var text = String(decoding: data, as: UTF8.self)
        text = text.replacingOccurrences(
            of: "\"deviceID\":\"mac-local\"",
            with: "\"futureDeviceField\":\"x\",\"deviceID\":\"mac-local\""
        )
        let decoded = try #require(try? isoDecoder().decode(AIUsageWidgetPayload.self, from: Data(text.utf8)),
                                  "an unknown key on a device entry must be ignored")
        #expect(decoded.providers.first?.deviceHistories?.count == 1,
                "an unknown key must not drop the device")
        #expect(decoded.providers.first?.deviceHistories?.first?.displayName == "Studio")
    }

    // MARK: - P8 size sanity

    @Test func eightDevicesAcrossTwoProvidersEncodeAndDecode() throws {
        var devices: [AIUsageWidgetDeviceHistory] = []
        for index in 0..<8 {
            devices.append(AIUsageWidgetDeviceHistory(
                deviceID: "device-\(index)",
                displayName: "Device \(index)",
                platform: index == 0 ? "macos" : "linux",
                isLocal: index == 0,
                updatedAt: stamp,
                dailyHistory: (0..<31).map { point("2026-11-\(String(format: "%02d", $0 + 1))", tokens: 1_000, cost: 0.1, requests: 1) },
                hourlyHistory: (0..<24).map { point("2026-11-30T\(String(format: "%02d", $0))", tokens: 100, cost: 0.01, requests: 1) }
            ))
        }
        let data = try isoEncoder().encode(payload(deviceHistories: devices))
        #expect(data.count < 2_000_000, "payload grew to \(data.count) bytes")
        let decoded = try isoDecoder().decode(AIUsageWidgetPayload.self, from: data)
        #expect(decoded.providers.first?.deviceHistories?.count == 8)
        #expect(decoded.providers.first?.deviceHistories?.first?.dailyHistory.count == 31)
    }
}
