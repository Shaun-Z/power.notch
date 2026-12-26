//
//  PowerNotchXPCHelperProtocol.swift
//  PowerNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation

/// The protocol that this service will vend as its API. This protocol will also need to be visible to the process hosting the service.
@objc protocol PowerNotchXPCHelperProtocol {
    // Keyboard backlight / CoreBrightness access (performed by the helper)
    func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Screen brightness access (performed by the helper)
    func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Antigravity CLI usage probe (performed by the non-sandboxed helper)
    func runAntigravityUsageProbe(with reply: @escaping (String?) -> Void)
    // Local Apple Music TTML cache reader (performed by the non-sandboxed helper)
    func fetchAppleMusicCachedTTML(
        title: String,
        artist: String,
        album: String,
        duration: Double,
        with reply: @escaping (String?) -> Void
    )
    // Local Codex workspace credit limit reader (performed by the non-sandboxed helper)
    func fetchCodexLocalCreditSnapshot(
        accountId: String,
        email: String,
        with reply: @escaping (String?) -> Void
    )
    // First call of the private Dock query on a macOS version it has not been checked on. It may crash the helper.
    func tryDockQuery(with reply: @escaping ([Double]?) -> Void)
    #if DEBUG
    // Makes the next trial "crash", report an "error", or give "silence".
    func setDockQueryFault(_ fault: String)
    #endif
}

/*
 To use the service from an application or other process, use NSXPCConnection to establish a connection to the service by doing something like this:

     connectionToService = NSXPCConnection(serviceName: "com.powernotch.app.PowerNotchXPCHelper")
     connectionToService.remoteObjectInterface = NSXPCInterface(with: (any PowerNotchXPCHelperProtocol).self)
     connectionToService.resume()

 Once you have a connection to the service, you can use it like this:

     if let proxy = connectionToService.remoteObjectProxy as? PowerNotchXPCHelperProtocol {
         proxy.performCalculation(firstNumber: 23, secondNumber: 19) { result in
             NSLog("Result of calculation is: \(result)")
         }
     }

 And, when you are finished with the service, clean up the connection like this:

     connectionToService.invalidate()
*/
