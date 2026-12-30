// The page the guest's own Safari shows for `features`: it says what the guest made of a tap, a pinch, a scroll, a turn
// or a key, and what its clock reads, on every version and with no guest agent. It is served through wifi0 alone (a
// guestfwd to this driver), so an answer is also the board's Wi-Fi working. The guest wrote what it says.
import Foundation
import SessionKit

nonisolated final class GuestPage: @unchecked Sendable {
    static let address = "10.0.2.101"
    typealias Report = [String: String]

    private let lock = NSLock()
    private var heard: [Report] = []
    private var commands: [String] = []
    private var server: PageServer!

    init() {
        server = PageServer(address: "127.0.0.1") { [weak self] in self?.answer($0) ?? ("text/plain", "") }
        guard server != nil else { preconditionFailure("no loopback port for the guest's page") }
    }

    /// For wifi0's netdev. The guest's path reaches curl as one quoted word.
    var guestForward: String {
        ",guestfwd=tcp:\(Self.address):80-cmd:/bin/sh -c '"
            + "read -r m p v; while read -r l && [ ${#l} -gt 1 ]; do :; done; "
            + "exec /usr/bin/curl -gsi \"http://127.0.0.1:\(server.port)$p\"'"
    }

    var reports: [Report] { lock.withLock { heard } }
    var last: Report { reports.last ?? [:] }
    /// JavaScript the page runs within a second.
    func run(_ script: String) { lock.withLock { commands.append(script) } }

    private func answer(_ path: String) -> (type: String, body: String) {
        guard path.hasPrefix("/e?") else { return ("text/html; charset=utf-8", Self.html) }
        var report: Report = ["at": "\(Date().timeIntervalSince1970)"]
        for item in URLComponents(string: path)?.queryItems ?? [] { report[item.name] = item.value }
        return lock.withLock {
            heard.append(report)
            defer { commands = [] }
            return ("text/javascript; charset=utf-8", commands.joined(separator: ";"))
        }
    }

    /// The first report after the first `count` that `matches`, waiting up to `seconds`.
    func wait(_ seconds: Double, after count: Int, _ matches: (Report) -> Bool) async -> Report? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if let report = reports.dropFirst(count).first(where: matches) { return report }
            try? await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline && !Task.isCancelled
        return nil
    }

    /// r(kind, more): everything the page knows, as a script's address, whose answer is what to run next. A pinch must
    /// not zoom it, which moves where later taps land: iOS 10 ignores user-scalable=no, so its gesture is refused.
    private static let html = """
        <!DOCTYPE html><html><head><title>Features</title>
        <meta name="viewport" content="width=device-width, user-scalable=no"><style>
        body{margin:0;height:4000px;background:#47a;font:18px Helvetica}
        #i{position:absolute;left:5%;top:10px;width:85%;height:36px;font-size:18px}
        #b{position:absolute;top:70px;left:5%}</style></head><body>
        <input id="i" type="text" autocorrect="off" autocapitalize="off"><div id="b">Features</div><script>
        var i=document.getElementById('i'),kept=[];
        function r(k,x){var s=document.createElement('script');s.src='/e?k='+k+'&o='+(window.orientation||0)
        +'&y='+window.pageYOffset+'&w='+window.innerWidth+'&h='+window.innerHeight+'&t='+(new Date()).getTime()
        +'&v='+encodeURIComponent(i.value)+(x||'');document.body.appendChild(s);
        kept.push(s);if(kept.length>20)document.body.removeChild(kept.shift())}
        function net(n,u){var m=new Image();kept.push(m);m.onload=function(){r('net','&n='+n+'&ok=1')};
        m.onerror=function(){r('net','&n='+n+'&ok=0')};m.src=u}
        document.addEventListener('touchstart',function(e){var t=e.touches[0];
        r('touch','&x='+t.clientX+'&cy='+t.clientY+'&f='+e.touches.length)},false);
        document.addEventListener('gesturestart',function(e){e.preventDefault()},false);
        document.addEventListener('gestureend',function(e){r('pinch','&s='+e.scale)},false);
        window.onscroll=function(){r('scroll')};window.onorientationchange=function(){r('turn')};
        i.onkeyup=function(){r('key')};i.oninput=i.onkeyup;i.onfocus=function(){r('focus')};
        i.onblur=function(){r('blur')};var shaken=0;window.ondevicemotion=function(e){
        var a=e.accelerationIncludingGravity,g=a&&Math.sqrt(a.x*a.x+a.y*a.y+a.z*a.z);
        if(g>16&&new Date()-shaken>1000){shaken=new Date();r('shake','&g='+g)}};setInterval(function(){r('tick')},1000);r('load');
        </script></body></html>
        """
}
