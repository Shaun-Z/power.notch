//
//  SyncDeviceIdentityTests.swift
//
//  TASK-006 / Anchor CODE_REVIEW change request (2): the device identity is either the user's manual
//  override or the hardware-derived ID. When `IOPlatformUUID` is unavailable and there is no override,
//  sync must be DISABLED — there is no random fallback. `resolvedDeviceID(override:hardwareDeviceID:)`
//  is the pure decision function; the IOKit lookup itself stays in the app target (static audit A4/A5).
//

import Foundation
import Testing
@testable import AIUsageCore

struct SyncDeviceIdentityTests {
    private static let hardware = "mac-0123456789abcdef"

    @Test func manualOverrideWinsOverTheHardwareID() {
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "my-mac", hardwareDeviceID: Self.hardware) == "my-mac")
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "my-mac", hardwareDeviceID: nil) == "my-mac")
    }

    @Test func emptyOverrideFallsBackToTheHardwareID() {
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "", hardwareDeviceID: Self.hardware) == Self.hardware)
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "   ", hardwareDeviceID: Self.hardware) == Self.hardware)
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "\n\t ", hardwareDeviceID: Self.hardware) == Self.hardware)
    }

    /// The review's blocking item: no hardware UUID and no override is a hard "no identity", never a
    /// random per-process fallback (a random ID would make every launch look like a new device and, if a
    /// copied snapshot carried it, double count usage).
    @Test func noOverrideAndNoHardwareIDYieldsNoIdentity() {
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "", hardwareDeviceID: nil) == nil)
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "   ", hardwareDeviceID: nil) == nil)
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "\n", hardwareDeviceID: nil) == nil)
    }

    @Test func overrideIsSanitizedLikeEveryOtherDeviceID() {
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "My Mac #1", hardwareDeviceID: nil) == "My-Mac-1")
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "../etc/passwd", hardwareDeviceID: nil) == "etc-passwd")
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "..", hardwareDeviceID: nil) == "device")
        #expect(AIUsageMultiDeviceSync.resolvedDeviceID(override: "  spaced  ", hardwareDeviceID: nil) == "spaced")
        // A sanitized override is still a valid, non-empty identifier (the on-disk filename helper that
        // used to be asserted here was removed with the shared sync folder in TASK-010).
        let sanitized = AIUsageMultiDeviceSync.resolvedDeviceID(override: "Lab Machine/2", hardwareDeviceID: nil)
        #expect(sanitized == "Lab-Machine-2")
        #expect(sanitized?.isEmpty == false)
    }

    @Test func identityIsPureAndDeterministic() {
        let first = AIUsageMultiDeviceSync.resolvedDeviceID(override: "stable-id", hardwareDeviceID: Self.hardware)
        let second = AIUsageMultiDeviceSync.resolvedDeviceID(override: "stable-id", hardwareDeviceID: Self.hardware)
        #expect(first == second)

        let noHardware = AIUsageMultiDeviceSync.resolvedDeviceID(override: "", hardwareDeviceID: nil)
        let noHardwareAgain = AIUsageMultiDeviceSync.resolvedDeviceID(override: "", hardwareDeviceID: nil)
        #expect(noHardware == nil)
        #expect(noHardwareAgain == nil, "a nil identity must not become random on the second call")
    }

    @Test func identityIsNeverAnEmptyString() {
        for override in ["", " ", "..", ".", "///", "\u{0}", "日本語", "-", "---"] {
            let resolved = AIUsageMultiDeviceSync.resolvedDeviceID(override: override, hardwareDeviceID: nil)
            #expect(resolved?.isEmpty != true, "override \(override.debugDescription) resolved to an empty device ID")
        }
    }
}
