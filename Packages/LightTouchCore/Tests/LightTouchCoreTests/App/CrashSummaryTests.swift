import Foundation
import Testing

@testable import LightTouchCore

/// A crash's call stack summed up as the crashed thread's top frame and its first in the app, binary+offset only.
struct CrashSummaryTests {
    /// Two threads, the second crashed: its top frame is in libsystem, its first app frame two callers down.
    @Test func crashedThreadsTopFrameAndFirstAppFrame() {
        let tree = Data(
            #"""
            {"callStackPerThread":true,"callStacks":[
              {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"LightTouch","offsetIntoBinaryTextSegment":16}]},
              {"threadAttributed":true,"callStackRootFrames":[
                {"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":4660,"address":1,"subFrames":[
                  {"binaryName":"AppKit","offsetIntoBinaryTextSegment":255,"subFrames":[
                    {"binaryName":"LightTouch","offsetIntoBinaryTextSegment":43981,"subFrames":[
                      {"binaryName":"LightTouch","offsetIntoBinaryTextSegment":1}]}]}]}]}]}
            """#.utf8
        )
        #expect(
            CrashSummary.frames(callStackTree: tree, binary: "LightTouch")
                == ["frame": "libsystem_kernel.dylib+0x1234", "appFrame": "LightTouch+0xabcd"]
        )
    }

    @Test func noAppFrameOrNoTree() {
        let tree = Data(
            #"{"callStacks":[{"callStackRootFrames":[{"binaryName":"dyld","offsetIntoBinaryTextSegment":8}]}]}"#.utf8
        )
        #expect(CrashSummary.frames(callStackTree: tree, binary: "LightTouch") == ["frame": "dyld+0x8"])
        #expect(CrashSummary.frames(callStackTree: Data("[]".utf8), binary: "LightTouch").isEmpty)
    }

    /// The helper's crash report: thread 1 faulted in libsystem, called from QEMU; its paths and key stay out.
    @Test func helperCrashReportsFaultingThread() {
        let ips = Data(
            #"""
            {"app_name":"LightTouchDevice","bug_type":"309"}
            {"crashReporterKey":"SECRET","procName":"LightTouchDevice",
             "procPath":"/Users/someone/Light Touch.app/Contents/MacOS/LightTouchDevice",
             "exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},"faultingThread":1,
             "threads":[{"frames":[{"imageOffset":1,"imageIndex":0}]},
               {"frames":[{"imageOffset":4096,"symbol":"_platform_memmove","imageIndex":2},
                          {"imageOffset":43981,"imageIndex":1},{"imageOffset":2,"imageIndex":0}]}],
             "usedImages":[{"name":"LightTouchDevice","path":"/Users/someone/x"},{"name":"libqemu-arm.dylib"},
                           {"name":"libsystem_platform.dylib"}]}
            """#.utf8
        )
        let summary = CrashSummary.report(ips: ips, ours: ["LightTouchDevice", "libqemu-arm.dylib"])
        #expect(
            summary == [
                "process": "LightTouchDevice", "exceptionType": "EXC_BAD_ACCESS", "signal": "SIGSEGV",
                "frame": "libsystem_platform.dylib+0x1000 _platform_memmove", "appFrame": "libqemu-arm.dylib+0xabcd"
            ]
        )
        #expect(!summary.values.contains { $0.contains("someone") || $0.contains("SECRET") })
        #expect(CrashSummary.report(ips: Data("{}".utf8), ours: []).isEmpty)
    }

    /// An uncaught exception's report: its backtrace names where it was thrown, not the abort that followed.
    @Test func uncaughtExceptionUsesItsBacktrace() {
        let ips = Data(
            #"""
            {"app_name":"Light Touch"}
            {"procName":"LightTouch","exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"faultingThread":0,
             "threads":[{"frames":[{"imageOffset":1,"symbol":"__pthread_kill","imageIndex":1}]}],
             "lastExceptionBacktrace":[{"imageOffset":16,"symbol":"__exceptionPreprocess","imageIndex":1},
                                       {"imageOffset":255,"imageIndex":0}],
             "usedImages":[{"name":"LightTouch"},{"name":"CoreFoundation"}]}
            """#.utf8
        )
        let summary = CrashSummary.report(ips: ips, ours: ["LightTouch"])
        #expect(summary["frame"] == "CoreFoundation+0x10 __exceptionPreprocess")
        #expect(summary["throwFrame"] == "LightTouch+0xff")
        #expect(summary["appFrame"] == "LightTouch+0xff")
    }

    /// AppKit's `+[NSApplication _crashOnException:]` traps on EXC_BREAKPOINT/SIGTRAP without `lastExceptionBacktrace`,
    /// putting the real stack in `asiBacktraces` and the exception text in `asi`. CrashSummary resolves the throwing
    /// frames against `usedImages` base addresses and keeps user strings/paths out.
    @Test func appKitCrashOnExceptionUsesASIBacktraceAndSafeExceptionName() {
        let ips = Data(
            #"""
            {"app_name":"Light Touch","bug_type":"309"}
            {"procName":"LightTouch","bundleInfo":{"CFBundleVersion":"1784"},
             "exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,
             "asi":{
               "AppKit":["Crashing on exception: NSInternalInconsistencyException at /Users/alice/Secret.ipsw"],
               "CoreFoundation":["*** Terminating app due to uncaught exception 'NSRangeException', reason: '/Users/alice/private'"]
             },
             "asiBacktraces":[
               "0   CoreFoundation                      0x000000018a0000b0 __exceptionPreprocess + 176\n1   libobjc.A.dylib                     0x0000000189c0003c objc_exception_throw + 60\n2   Foundation                          0x000000018b000120 -[NSAssertionHandler handleFailureInMethod:object:file:lineNumber:description:] + 288\n3   AppKit                              0x000000018d000400 -[NSTableView _verifySelectionIsOK] + 120\n4   LightTouch                          0x0000000104012340 LightTouch + 74560\n5   LightTouch                          0x0000000104002850 main + 64"
             ],
             "threads":[{"frames":[
               {"imageOffset":4038104,"symbol":"+[NSApplication _crashOnException:]","imageIndex":3},
               {"imageOffset":10320,"imageIndex":4}]}],
             "usedImages":[
               {"name":"CoreFoundation","base":6610223104,"size":5242880},
               {"name":"libobjc.A.dylib","base":6606028800,"size":1048576},
               {"name":"Foundation","base":6627000320,"size":5242880},
               {"name":"AppKit","base":6660554752,"size":16777216},
               {"name":"LightTouch","base":4362076160,"size":7864320,"path":"/Users/alice/Light Touch.app/Contents/MacOS/LightTouch"}]}
            """#.utf8
        )
        let summary = CrashSummary.report(ips: ips, ours: ["LightTouch"])
        #expect(summary["process"] == "LightTouch")
        #expect(summary["build"] == "1784")
        #expect(summary["exceptionType"] == "EXC_BREAKPOINT")
        #expect(summary["signal"] == "SIGTRAP")
        #expect(summary["exceptionName"] == "NSRangeException")
        #expect(summary["frame"] == "CoreFoundation+0xb0 __exceptionPreprocess")
        #expect(summary["throwFrame"] == "AppKit+0x400 -[NSTableView _verifySelectionIsOK]")
        #expect(summary["appFrame"] == "LightTouch+0x12340")
        #expect(!summary.values.contains { $0.contains("alice") || $0.contains("Secret") || $0.contains("private") })
    }

    @Test func emptyLastExceptionBacktraceFallsBackToASIBacktrace() {
        let ips = Data(
            #"""
            {"app_name":"Light Touch"}
            {"procName":"LightTouch","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,
             "lastExceptionBacktrace":[],
             "asi":{"AppKit":["Crashing on exception: NSInvalidArgumentException bad /Users/bob/file"]},
             "asiBacktraces":["0   CoreFoundation 0x10000010 __exceptionPreprocess + 16\n1   LightTouch 0x20000340 LightTouch + 832"],
             "threads":[{"frames":[{"imageOffset":10320,"imageIndex":1}]}],
             "usedImages":[
               {"name":"CoreFoundation","base":268435456,"size":65536},
               {"name":"LightTouch","base":536870912,"size":65536}]}
            """#.utf8
        )
        let summary = CrashSummary.report(ips: ips, ours: ["LightTouch"])
        #expect(summary["exceptionName"] == "NSInvalidArgumentException")
        #expect(summary["throwFrame"] == "LightTouch+0x340")
        #expect(summary["appFrame"] == "LightTouch+0x340")
        #expect(!summary.values.contains { $0.contains("bob") })
    }
}
