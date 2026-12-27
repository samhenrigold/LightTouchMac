import ArgumentParser
import Foundation
import LightTouchCore
import SessionKit

struct SiriCheck: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "siri",
        abstract: """
            A base past Setup with Siri (iPhone 4s and 5, iPad 3 from iOS 6, iPad 4): Home held, a question said into \
            its microphone, and the helper's answer to its words read on the screen. Its networks reach nothing but \
            the helper, and what it said is in out.wav. Needs macOS 26 with the recognizer's US English.
            """
    )
    @Argument var base: String
    @Option(help: "Seconds after unlocking before the first question: the Wi-Fi joins first.") var settle = 40
    @OptionGroup var inputs: Inputs

    func run() { siriCheck(self) }
}

func siriCheck(_ args: SiriCheck) -> Never {
    let base = Base(args.base, args.inputs)
    let work = workDirectory(args.inputs, "siri")
    let tools = Tools.resolve(args.inputs, work: work)
    let r = Report()
    let dir = work.appendingPathComponent("siri")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // What is asked, and the answer (SiriServer.answer); the last says the words back.
    let questions = [
        ("What time is it?", #"It.s \d+:\d\d [AP]M"#), ("Who are you?", "running right here"),
        ("The quick brown fox.", "You said.*quick")
    ]
    var steps = siriHomeSteps(base) + ["wait \(args.settle)"]
    // iOS 7 on asks about the computer on its cable, over everything; the app answers it, this driver taps it.
    if base.major >= 7 { steps.append("tapword Trust") }
    // The first hold after a boot may only open Siri.
    steps += ["button 0 1.5", "wait 9", "shot opened", "button 0", "wait 3"]
    for (i, (question, answer)) in questions.enumerated() {
        let sound = dir.appendingPathComponent("question-\(i + 1).wav")
        run(
            "/usr/bin/say",
            ["-v", "Samantha", "-o", sound.path, "--data-format=LEI16@44100", "[[slnc 900]] \(question)"])
        // iOS 9 on looks a name up before it connects, half a minute where nothing answers names.
        steps += [
            "button 0 1.5", "wait 1.4", "mic \(sound.path)",
            "until 60 text \(answer.replacingOccurrences(of: " ", with: "_"))", "shot answer-\(i + 1)",
            "wait 6", "button 0", "wait 3"
        ]
    }
    steps += ["quit", "expectExit 60"]
    var scenario = preparedScenario(base, tools: tools, work: work, name: "siri", steps: steps)
    if var prepared = scenario["prepared"] as? [String: Any] {
        prepared["restricted"] = true
        prepared["audioWAV"] = dir.appendingPathComponent("out.wav").path
        scenario["prepared"] = prepared
    }
    let d = HelperDriver("siri", tools: tools, work: work, scenario: scenario)
    r.check(d.finish(1800) == 0, "scenario completed")
    r.check(
        d.events.find("mic").filter { $0["ok"] as? Bool == true }.count == questions.count, "each question was said")
    let read = d.events.find("until")
    for (i, (question, _)) in questions.enumerated() {
        let e = read.count > i ? read[i] : nil
        let seconds = String(format: "%.1f", e?.double("seconds") ?? -1)
        r.check(e?["met"] as? Bool == true, "\(question) is answered in \(seconds) s (answer-\(i + 1).png)")
    }
    finish(r, work: work)
}

/// To an unlocked Home screen, by the picture as the window shows it: the iPads' panels lie on their side.
private func siriHomeSteps(_ base: Base) -> [String] {
    let slide =
        ["j1ap", "p101ap"].contains(base.board)
        ? "0.3 0.935 0.95 0.935" : base.major >= 7 ? "0.2 0.86 0.9 0.86" : "0.18 0.9 0.92 0.9"
    return [
        "boot", "lit 0.03 900", "waitagent 900", base.major >= 10 ? "wake home" : "wakeshown \(slide)",
        "seen Settings 120"
    ]
}
