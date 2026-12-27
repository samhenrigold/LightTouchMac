import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import Observation

extension EmulatorController {
    // MARK: - Input
    public typealias Button = DeviceInput.Button
    public func pressHome() { input.tap(.home) }
    public func pressHome(down: Bool) { input.press(.home, down: down) }
    /// Home held for as long as Siri takes to come up.
    public func openSiri() { input.tap(.home, for: 1.5) }
    public func pressLock() { input.tap(.power) }
    public func pressVolumeUp() { input.tap(.volumeUp) }
    public func pressVolumeDown() { input.tap(.volumeDown) }
    public func rotateLeft() { rotation.rotateLeft() }
    public func rotateRight() { rotation.rotateRight() }
    public var shakeGeneration: UInt64 { input.shakeGeneration }
    public func shake() { input.shake() }
    public typealias MotionPose = DeviceInput.MotionPose
    public var motionPose: MotionPose { input.motionPose }
    public func setMotionPose(_ pose: MotionPose) { input.setMotionPose(pose) }
    public func setTilt(angle: Double, pitch: Double = 0) { input.setTilt(angle: angle, pitch: pitch) }
    public func pasteToGuest(_ text: String) { input.paste(text) }
    public func typeText(_ text: String, shiftHeld: Bool) { input.typeText(text, shiftHeld: shiftHeld) }
    public func typeThroughAgent(_ text: String) async -> Bool { await guest.type(text) }

    /// A control request; `done(true)` when the machine applied it (false on a
    /// machine without the control, the iPod, or from a helper that's gone).
    public func control(_ request: LinkRequest, _ done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        bootScope.control(request, on: link, done)
    }

    // MARK: - Compass
    public var hasCompass: Bool { profile.hasCompass }
    public func setCompassHeading(_ degrees: Int) {
        control(.compass(degrees)) { [weak self] applied in if applied { self?.compassHeading = degrees } }
    }

    // Location comes later (a4-iboot's location responder); it will sit here
    // beside the compass as another control request.

    // MARK: - Rotation
    public var rotationDegrees: Int { rotation.degrees }
    public var isLandscape: Bool { rotation.isLandscape }
    public var heldDegrees: Int { rotation.heldDegrees }
    public func toggleRotation() { rotation.toggle() }
    public func rotate(clockwise: Bool) { rotation.rotate(clockwise: clockwise) }
    public var autoRotateEnabled: Bool { rotation.autoRotateEnabled }
    public func toggleAutoRotate() { rotation.toggleAutoRotate() }
    public func startOrientationWatch() {
        if hasGuestTools { rotation.startGuestWatch() } else { rotation.startInterfaceWatch() }
    }
    public func resetRotation() { rotation.reset() }

    // MARK: - Carrier (radio boards)
    public var hasCellular: Bool { carrier.hasCellular }
    public var carrierSettings: CarrierSettings { carrier.carrierSettings }
    @discardableResult
    public func setCarrierSettings(_ settings: CarrierSettings) -> Bool { carrier.setCarrierSettings(settings) }
    public func modem(_ property: String, _ value: String, done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        carrier.modem(property, value, done: done)
    }
    public func modemStatus(_ done: @escaping @MainActor (ModemStatus?) -> Void) { carrier.modemStatus(done) }

    // MARK: - Keyboard passthrough
    public var keyboardInputEnabled: Bool { keyboard.enabled }
    public func toggleKeyboardInput() { keyboard.toggleEnabled() }
    /// Connect Hardware Keyboard (⇧⌘K, per device): unplugged, iOS shows its on-screen keyboard in a text field.
    public var hardwareKeyboardConnected: Bool { keyboard.hardwareConnected }
    public func toggleHardwareKeyboard() { keyboard.toggleHardware() }
    public func sendKey(macKeyCode: UInt16, down: Bool) { keyboard.sendKey(macKeyCode: macKeyCode, down: down) }
}
