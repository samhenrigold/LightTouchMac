// What a crash's call stack says with nothing about the Mac or its user in it: the crashed thread's top frame and its
// first frame in Light Touch's own code, each image+offset, which the release's dSYMs symbolicate. Two sources: the
// app's hangs and CPU spikes from MetricKit (MXCallStackTree.jsonRepresentation(), where a root frame's first subframe
// is its caller), and every one of its processes' crashes from macOS's crash reports (.ips), which macOS writes for a
// sandboxed child too: MetricKit sees the app's own process only.

import Foundation

public nonisolated enum CrashSummary {
    /// "frame" (the crashed thread's top) and "appFrame" (its first in `binary`), each "name+0xoffset"; either is
    /// missing when the tree has none.
    public static func frames(callStackTree json: Data, binary: String) -> [String: String] {
        guard let tree = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
            let stacks = tree["callStacks"] as? [[String: Any]],
            let crashed = stacks.first(where: { $0["threadAttributed"] as? Bool == true }) ?? stacks.first
        else { return [:] }
        var frames: [[String: Any]] = []
        var next = (crashed["callStackRootFrames"] as? [[String: Any]])?.first
        while let frame = next {
            frames.append(frame)
            next = (frame["subFrames"] as? [[String: Any]])?.first
        }
        func text(_ frame: [String: Any]) -> String? {
            guard let name = frame["binaryName"] as? String,
                let offset = frame["offsetIntoBinaryTextSegment"] as? Int
            else { return nil }
            return "\(name)+0x\(String(offset, radix: 16))"
        }
        var summary: [String: String] = [:]
        summary["frame"] = frames.first.flatMap(text)
        summary["appFrame"] = frames.first { $0["binaryName"] as? String == binary }.flatMap(text)
        return summary
    }

    /// A macOS crash report (a JSON header line, then the JSON report): "process" (the executable's name),
    /// "exceptionType" and "signal", and "frame" and "appFrame" as above, from the uncaught exception's backtrace when
    /// there was one (`lastExceptionBacktrace`, or `asiBacktraces` for AppKit's `+[NSApplication _crashOnException:]`),
    /// else the faulting thread, its first in one of `ours`, each with its symbol when the report has one. Exception
    /// reports also carry "throwFrame" (the first frame past ObjC exception-throwing boilerplate) and "exceptionName"
    /// (the safe exception class identifier from `asi`, never its reason message). Nothing else of the report (its
    /// paths, its crash reporter key, its abort message) is read.
    public static func report(ips: Data, ours: Set<String>) -> [String: String] {
        guard let contents = String(data: ips, encoding: .utf8), let newline = contents.firstIndex(of: "\n"),
            let report = try? JSONSerialization.jsonObject(with: Data(contents[contents.index(after: newline)...].utf8))
                as? [String: Any],
            let threads = report["threads"] as? [[String: Any]]
        else { return [:] }
        let images = (report["usedImages"] as? [[String: Any]] ?? []).map { entry in
            UsedImage(
                name: entry["name"] as? String,
                base: (entry["base"] as? NSNumber)?.uint64Value,
                size: (entry["size"] as? NSNumber)?.uint64Value
            )
        }
        let faulting = report["faultingThread"] as? Int ?? 0
        let (frames, fromException) = resolveFrames(
            report: report, threads: threads, faulting: faulting, images: images)
        let exception = report["exception"] as? [String: Any]
        var summary: [String: String] = [:]
        summary["process"] = report["procName"] as? String
        summary["build"] = (report["bundleInfo"] as? [String: Any])?["CFBundleVersion"] as? String
        summary["exceptionType"] = exception?["type"] as? String
        summary["signal"] = exception?["signal"] as? String
        summary["exceptionName"] = exceptionName(from: report["asi"] as? [String: [String]])
        summary["frame"] = frames.first?.formatted
        if fromException,
            let thrown = frames.first(where: { !isExceptionMachinery($0.symbol) }),
            thrown.formatted != frames.first?.formatted
        {
            summary["throwFrame"] = thrown.formatted
        }
        summary["appFrame"] = frames.first { ours.contains($0.image) }?.formatted
        return summary
    }

    private struct UsedImage {
        let name: String?
        let base: UInt64?
        let size: UInt64?
    }

    private struct ResolvedFrame {
        let image: String
        let symbol: String?
        let formatted: String
    }

    private static func resolveFrames(
        report: [String: Any],
        threads: [[String: Any]],
        faulting: Int,
        images: [UsedImage]
    ) -> (frames: [ResolvedFrame], fromException: Bool) {
        if let raw = report["lastExceptionBacktrace"] as? [[String: Any]], !raw.isEmpty {
            let resolved = raw.compactMap { resolveStructuredFrame($0, images: images) }
            if !resolved.isEmpty { return (resolved, true) }
        }
        if let backtraces = report["asiBacktraces"] as? [String], let first = backtraces.first {
            let resolved = parseASIBacktrace(first, images: images)
            if !resolved.isEmpty { return (resolved, true) }
        }
        let raw = threads.indices.contains(faulting) ? threads[faulting]["frames"] as? [[String: Any]] ?? [] : []
        return (raw.compactMap { resolveStructuredFrame($0, images: images) }, false)
    }

    private static func resolveStructuredFrame(_ frame: [String: Any], images: [UsedImage]) -> ResolvedFrame? {
        guard let index = frame["imageIndex"] as? Int, images.indices.contains(index),
            let name = images[index].name,
            let offset = (frame["imageOffset"] as? NSNumber)?.uint64Value
        else { return nil }
        let symbol = frame["symbol"] as? String
        let suffix = symbol.map { " \($0)" } ?? ""
        let formatted = String("\(name)+0x\(String(offset, radix: 16))\(suffix)".prefix(200))
        return ResolvedFrame(image: name, symbol: symbol, formatted: formatted)
    }

    /// Parses macOS `asiBacktraces` lines (`<index> <image> 0x<addr> <symbol> + <offset>`) by resolving each runtime
    /// address against `usedImages` base/size ranges into `image+0xoffset [symbol]`.
    private static func parseASIBacktrace(_ text: String, images: [UsedImage]) -> [ResolvedFrame] {
        var resolved: [ResolvedFrame] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line.first?.isNumber == true else { continue }
            guard let addressRange = firstHexAddressToken(in: line),
                let address = UInt64(line[addressRange].dropFirst(2), radix: 16)
            else { continue }
            let prefix = line[..<addressRange.lowerBound].trimmingCharacters(in: .whitespaces)
            let binaryHint = prefix.drop(while: \.isNumber).trimmingCharacters(in: .whitespaces)
            guard let matched = matchImage(address: address, hint: binaryHint, images: images) else { continue }
            let offset = address - matched.base
            let rest = line[addressRange.upperBound...].trimmingCharacters(in: .whitespaces)
            let symbol = cleanASISymbol(rest, imageName: matched.name)
            let suffix = symbol.map { " \($0)" } ?? ""
            let formatted = String("\(matched.name)+0x\(String(offset, radix: 16))\(suffix)".prefix(200))
            resolved.append(ResolvedFrame(image: matched.name, symbol: symbol, formatted: formatted))
        }
        return resolved
    }

    /// Finds the first whitespace-delimited `0x<hex>` token in `line`.
    private static func firstHexAddressToken(in line: String) -> Range<String.Index>? {
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, line[index].isWhitespace { index = line.index(after: index) }
            let start = index
            while index < line.endIndex, !line[index].isWhitespace { index = line.index(after: index) }
            let token = line[start..<index]
            if token.hasPrefix("0x"), token.count > 2, token.dropFirst(2).allSatisfy(\.isHexDigit) {
                return start..<index
            }
        }
        return nil
    }

    private static func matchImage(
        address: UInt64,
        hint: String,
        images: [UsedImage]
    ) -> (name: String, base: UInt64)? {
        for image in images {
            guard let name = image.name, let base = image.base, let size = image.size, size > 0 else { continue }
            if address >= base, address - base < size { return (name, base) }
        }
        // Fallback when `size` is absent: highest base <= address whose name matches the line's binary column.
        var best: (name: String, base: UInt64)?
        for image in images {
            guard let name = image.name, name == hint, let base = image.base, address >= base else { continue }
            if best == nil || base > best!.base { best = (name, base) }
        }
        return best
    }

    private static func cleanASISymbol(_ rest: String, imageName: String) -> String? {
        guard !rest.isEmpty else { return nil }
        let symbol: String
        if let plus = rest.range(of: " + ", options: .backwards),
            rest[plus.upperBound...].allSatisfy(\.isNumber)
        {
            symbol = String(rest[..<plus.lowerBound]).trimmingCharacters(in: .whitespaces)
        } else {
            symbol = rest
        }
        guard !symbol.isEmpty, symbol != imageName, symbol != "???", !symbol.hasPrefix("0x") else { return nil }
        return symbol
    }

    private static func isExceptionMachinery(_ symbol: String?) -> Bool {
        guard let symbol else { return false }
        let exact: Set<String> = [
            "__exceptionPreprocess", "objc_exception_throw", "_CFThrowFormattedException", "-[NSException raise]"
        ]
        if exact.contains(symbol) { return true }
        return symbol.hasPrefix("+[NSException raise:") || symbol.hasPrefix("-[NSAssertionHandler handleFailureIn")
    }

    /// Extracts only a safe ASCII ObjC exception class name (e.g. `NSRangeException`) from `asi`, never reason text.
    private static func exceptionName(from asi: [String: [String]]?) -> String? {
        guard let asi else { return nil }
        let orderedKeys =
            ["CoreFoundation", "AppKit"]
            + asi.keys.sorted().filter {
                $0 != "CoreFoundation" && $0 != "AppKit"
            }
        for key in orderedKeys {
            for line in asi[key] ?? [] {
                if let name = extractQuotedExceptionName(from: line) ?? extractNSExceptionToken(from: line) {
                    return name
                }
            }
        }
        return nil
    }

    private static func extractQuotedExceptionName(from line: String) -> String? {
        guard let marker = line.range(of: "uncaught exception '") else { return nil }
        let rest = line[marker.upperBound...]
        guard let end = rest.firstIndex(of: "'") else { return nil }
        let candidate = String(rest[..<end])
        return isSafeExceptionIdentifier(candidate) ? candidate : nil
    }

    private static func extractNSExceptionToken(from line: String) -> String? {
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, !isIdentifierChar(line[index]) { index = line.index(after: index) }
            let start = index
            while index < line.endIndex, isIdentifierChar(line[index]) { index = line.index(after: index) }
            let token = String(line[start..<index])
            if token.hasPrefix("NS"), token.hasSuffix("Exception"), token.count > 11,
                isSafeExceptionIdentifier(token)
            {
                return token
            }
        }
        return nil
    }

    private static func isIdentifierChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
    }

    private static func isSafeExceptionIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64, let first = value.first, first.isASCII, first.isLetter else {
            return false
        }
        return value.allSatisfy(isIdentifierChar)
    }
}
