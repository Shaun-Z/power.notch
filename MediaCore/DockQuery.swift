import CoreGraphics
import Darwin

/// The private window server call that tells where the Dock is. The app and its helper share it.
struct DockQuery {
    struct Reply: Equatable, Sendable {
        /// In global coordinates with the origin at the top left of the main display.
        var rect: CGRect
        var orientation: Int32

        init(rect: CGRect, orientation: Int32) {
            self.rect = rect
            self.orientation = orientation
        }

        /// Plain numbers, for the way from the helper to the app.
        init?(numbers: [Double]) {
            guard numbers.count == 5, let orientation = Int32(exactly: numbers[4]) else { return nil }
            rect = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            self.orientation = orientation
        }

        var numbers: [Double] {
            [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height, Double(orientation)]
        }
    }

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias GetDockRect = @convention(c) (
        Int32, UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer
    ) -> Int32
    private typealias NotifyProc = @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    private typealias RegisterNotifyProc = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32

    /// The Dock was restarted, and the Dock's rect changed.
    private static let events: [UInt32] = [1200, 1201]

    private let library: UnsafeMutableRawPointer
    private let connection: Int32
    private let getDockRect: GetDockRect

    /// Looks the functions up. Nothing here may be called on a macOS version that `DockQuerySupport` leaves out.
    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY),
              let mainConnection = dlsym(library, "SLSMainConnectionID"),
              let getDockRect = dlsym(library, "SLSGetDockRectWithOrientation")
        else { return nil }
        self.library = library
        connection = unsafeBitCast(mainConnection, to: MainConnection.self)()
        self.getDockRect = unsafeBitCast(getDockRect, to: GetDockRect.self)
    }

    /// `nil` when the call failed, or wrote more than it is known to.
    func read() -> Reply? {
        // More room than the function fills today, so that a later version which writes more cannot do harm.
        let room = 256, mark: UInt8 = 0xA5
        let sizes = [MemoryLayout<CGRect>.size, MemoryLayout<Int32>.size, MemoryLayout<Int32>.size]
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: sizes.count * room, alignment: 16)
        defer { buffer.deallocate() }
        let bytes = buffer.initializeMemory(as: UInt8.self, repeating: mark, count: sizes.count * room)
        for (index, size) in sizes.enumerated() {
            (bytes + index * room).update(repeating: 0, count: size)
        }
        guard getDockRect(connection, buffer, buffer + room, buffer + 2 * room) == 0 else { return nil }
        for (index, size) in sizes.enumerated() {
            guard (size..<room).allSatisfy({ bytes[index * room + $0] == mark }) else { return nil }
        }
        return Reply(
            rect: buffer.loadUnaligned(as: CGRect.self),
            orientation: buffer.loadUnaligned(fromByteOffset: 2 * room, as: Int32.self)
        )
    }

    /// Calls back when the Dock's rect may have changed.
    func registerForChanges(_ notify: @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?) -> Void) {
        guard let register = dlsym(library, "SLSRegisterConnectionNotifyProc") else { return }
        for event in Self.events {
            _ = unsafeBitCast(register, to: RegisterNotifyProc.self)(connection, notify, event, nil)
        }
    }
}
