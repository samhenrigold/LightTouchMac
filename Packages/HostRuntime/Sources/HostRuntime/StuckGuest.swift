/// Tells a guest that is stuck from one that is slow. A first start that gets on wants one to two cores all along; one
/// that waits for something that never comes wants a tenth to a third of one. What it wants is the processor time the
/// emulator had plus the time it waited for its turn, which a busy Mac doesn't lessen.
public struct StuckGuest: Sendable {
    /// Under half a core for this long, in seconds.
    public static let limit: Double = 120
    private var since = 0.0, wanted = 0.0

    public init() {}

    /// Whether the guest is stuck, `seconds` into its boot, the emulator having wanted `wanted` seconds of processor.
    public mutating func check(at seconds: Double, wanted: Double) -> Bool {
        guard seconds - since >= Self.limit else { return false }
        defer { (since, self.wanted) = (seconds, wanted) }
        return wanted - self.wanted < (seconds - since) / 2
    }
}
