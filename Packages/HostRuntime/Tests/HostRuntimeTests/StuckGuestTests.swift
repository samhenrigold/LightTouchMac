import HostRuntime
import Testing

@Suite struct StuckGuestTests {
    /// A first boot of 9.3.3 as sampled: 2.1 cores until 75 s, then 0.35 at most, with ten busy seconds at 134 s when
    /// iOS's watchdog starts backboardd again.
    @Test func aGuestThatGoesQuietIsStuckAndOneThatWorksIsNot() {
        var works = StuckGuest()
        var hangs = StuckGuest()
        var stuckAt: Int?
        for second in 1...600 {
            let quiet = Double(max(0, second - 75))
            let restart = Double(min(10, max(0, second - 134)))
            let worksIsStuck = works.check(at: Double(second), wanted: 2.1 * Double(second))
            #expect(!worksIsStuck)
            if hangs.check(at: Double(second), wanted: 2.1 * Double(min(second, 75)) + 0.35 * quiet + 1.75 * restart) {
                stuckAt = stuckAt ?? second
            }
        }
        #expect(stuckAt == 240)
    }
}
