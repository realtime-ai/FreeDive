// Local UI smoke check for SkyDive floating panel.
import AppKit
import Foundation

struct CheckError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &result)
    return result
}

func nodes(_ element: AXUIElement) -> [AXUIElement] {
    var result = [AXUIElement]()
    var pending = [element]
    while let current = pending.popLast(), result.count < 400 {
        if result.contains(where: { CFEqual($0, current) }) { continue }
        result.append(current)
        if let children = read(current, kAXChildrenAttribute) as? [AXUIElement] {
            pending.append(contentsOf: children.reversed())
        }
    }
    return result
}

func check() throws {
    guard AXIsProcessTrusted() else { throw CheckError("终端需要辅助功能权限才能运行面板检查") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "dist/OhMyDive.app/Contents/MacOS/SkyDive")
    process.environment = ["HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8"]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    defer { if process.isRunning { process.terminate() } }

    let app = AXUIElementCreateApplication(process.processIdentifier)
    func wait(_ message: String, match: ([AXUIElement]) -> Bool) throws {
        let end = ProcessInfo.processInfo.systemUptime + 10
        while process.isRunning && ProcessInfo.processInfo.systemUptime < end {
            if let w = (read(app, kAXWindowsAttribute) as? [AXUIElement])?.first,
               read(w, kAXTitleAttribute) as? String == "OhMyDive", match(nodes(w)) {
                return
            }
            Thread.sleep(forTimeInterval: 0.06)
        }
        throw CheckError("未通过面板检查 · " + message)
    }

    func press(_ label: String) throws {
        try wait(label) { elements in
            guard let button = elements.first(where: {
                read($0, kAXRoleAttribute) as? String == kAXButtonRole &&
                read($0, kAXDescriptionAttribute) as? String == label &&
                read($0, kAXEnabledAttribute) as? Bool == true
            }) else { return false }
            return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        }
    }

    try press("收起")
    try press("展开 OhMyDive")
    try press("设置")
    try press("设置")
    print("SkyDive floating panel smoke check passed.")
    if CommandLine.arguments.contains("--voice") {
        try press("双工语音")
        let end = ProcessInfo.processInfo.systemUptime + 120
        while process.isRunning && ProcessInfo.processInfo.systemUptime < end {
            let windows = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            if let console = windows.first(where: { read($0, kAXTitleAttribute) as? String == "OhMyDive · 双工语音" }) {
                let controls = nodes(console)
                let labels = controls.flatMap { e in [String(kAXDescriptionAttribute),String(kAXTitleAttribute),String(kAXValueAttribute)].compactMap { read(e,$0) as? String } }
                if labels.contains("重新连接") { throw CheckError("语音引擎启动失败") }
                if controls.contains(where: { node in
                    (read(node,kAXDescriptionAttribute) as? String == "开始通话" ||
                     read(node,kAXTitleAttribute) as? String == "开始通话") &&
                        read(node,kAXEnabledAttribute) as? Bool == true
                }) {
                    guard !labels.contains(where: { $0.contains("播报") || $0.contains("音色") || $0.contains("TTS") }) else { throw CheckError("不应显示朗读设置") }
                    print("Voice console ready, microphone not opened.")
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw CheckError("未找到就绪的语音控制台")
    }
}

setbuf(stdout, nil)
do { try check() }
catch { print(error.localizedDescription); exit(1) }
