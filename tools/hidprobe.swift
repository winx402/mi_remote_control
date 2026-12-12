import CoreGraphics
import Darwin
import Foundation
import IOKit.hid

private func output(_ line: String, to file: FileHandle = .standardOutput) {
    file.write(Data((line + "\n").utf8))
}

private struct ProbeStep {
    let id: String
    let label: String
    var gesture = "短按一次，长按约 1 秒松开，再快速连按两次"

    static let guided = [
        ProbeStep(id: "up", label: "正面 ↑"),
        ProbeStep(id: "down", label: "正面 ↓"),
        ProbeStep(id: "left", label: "正面 ←"),
        ProbeStep(id: "right", label: "正面 →"),
        ProbeStep(id: "ok", label: "正面 OK"),
        ProbeStep(id: "back", label: "返回"),
        ProbeStep(id: "home", label: "主页"),
        ProbeStep(id: "menu", label: "菜单"),
        ProbeStep(id: "vol-up", label: "V+"),
        ProbeStep(id: "vol-down", label: "V−"),
        ProbeStep(id: "mute", label: "静音"),
        ProbeStep(id: "pg-up", label: "PG+"),
        ProbeStep(id: "pg-down", label: "PG−"),
        ProbeStep(id: "voice", label: "白色语音键", gesture: "短按并松开，等约 1 秒后再按一次"),
        ProbeStep(id: "rear-enter", label: "背面 Enter", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "rear-up", label: "背面 ↑", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "rear-down", label: "背面 ↓", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "rear-left", label: "背面 ←", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "rear-right", label: "背面 →", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "rear-a", label: "背面 A", gesture: "短按两次，间隔约 1 秒"),
        ProbeStep(id: "mouse", label: "飞鼠开关键", gesture: "短按一次，观察光标控制有无切换"),
    ]
    static let optional = [
        ProbeStep(id: "mouse-ok", label: "飞鼠模式下的 OK", gesture: "先开飞鼠，再短按 OK 两次"),
        ProbeStep(id: "power", label: "电源", gesture: "短按一次，可能触发 Mac 休眠或电视电源"),
    ]
}

private struct Endpoint {
    let device: IOHIDDevice
    let id: UInt64
    let vendor: UInt32
    let product: UInt32
    let location: UInt32
    let name: String
    let transport: String

    init?(_ device: IOHIDDevice) {
        func number(_ key: String) -> UInt32 {
            (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.uint32Value ?? 0
        }
        guard let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String,
              transport == "USB" || transport.hasPrefix("Bluetooth"),
              (IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) as? NSNumber)?.boolValue != true
        else { return nil }

        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS else { return nil }
        self.device = device
        self.id = id
        self.transport = transport
        name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "未命名设备"
        vendor = number(kIOHIDVendorIDKey)
        product = number(kIOHIDProductIDKey)
        location = number(kIOHIDLocationIDKey)
    }

    static func list() -> [Endpoint] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        return devices.compactMap(Endpoint.init).sorted { $0.id < $1.id }
    }

    func belongsToSameDevice(as selected: Endpoint) -> Bool {
        id == selected.id || (
            location != 0 && location == selected.location &&
            vendor == selected.vendor && product == selected.product && transport == selected.transport
        )
    }

    var description: String {
        let usbID = String(format: "%04X:%04X", vendor, product)
        return "0x\(String(id, radix: 16))  \(usbID)  \(transport)  \(name)"
    }
}

private struct HIDKey: Hashable {
    let endpoint: UInt64
    let report: UInt32
    let page: UInt32
    let usage: UInt32

    var description: String {
        let code = String(format: "报告=%u 页=0x%02X 键码=0x%02X", report, page, usage)
        return "0x\(String(endpoint, radix: 16)) \(code)"
    }
}

private struct ButtonTrace {
    private(set) var downAt: UInt64?
    private var lastRelease: UInt64?
    private(set) var holdsMs: [UInt64] = []
    private(set) var gapsMs: [UInt64] = []
    private(set) var repeatedDowns = 0

    mutating func record(isDown: Bool, at time: UInt64) {
        if isDown {
            guard downAt == nil else {
                repeatedDowns += 1
                return
            }
            if let lastRelease { gapsMs.append((time - lastRelease) / 1_000_000) }
            downAt = time
        } else if let downAt {
            holdsMs.append((time - downAt) / 1_000_000)
            self.downAt = nil
            lastRelease = time
        }
    }
}

private final class Capture {
    private var pressed: Set<HIDKey> = []
    private var traces: [HIDKey: ButtonTrace] = [:]
    private var collecting = false
    private(set) var disconnected = false

    func begin() {
        traces.removeAll()
        collecting = true
    }

    func finish() -> [HIDKey: ButtonTrace] {
        collecting = false
        return traces
    }

    func record(_ key: HIDKey, isDown: Bool, at time: UInt64) {
        let wasDown = pressed.contains(key)
        if isDown { pressed.insert(key) } else { pressed.remove(key) }
        guard collecting else { return }
        // 起步前的按住或上一测试步残留的按键不能算进这一组。
        if traces[key]?.downAt != nil || (isDown && !wasDown) {
            traces[key, default: ButtonTrace()].record(isDown: isDown, at: time)
        }
    }

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        guard usage > 0, usage != UInt32.max, !IOHIDElementIsRelative(element) else { return }
        switch page {
        case 0x01 where (0x81...0x93).contains(usage), 0x07 where usage > 3, 0x09, 0x0C:
            break
        case 0xFF00...0xFFFF where IOHIDElementGetLogicalMin(element) == 0 &&
                                  IOHIDElementGetLogicalMax(element) == 1:
            break
        default:
            return
        }
        var id: UInt64 = 0
        let service = IOHIDDeviceGetService(IOHIDElementGetDevice(element))
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { return }
        let key = HIDKey(endpoint: id, report: IOHIDElementGetReportID(element), page: page, usage: usage)
        record(key, isDown: IOHIDValueGetIntegerValue(value) != 0, at: DispatchTime.now().uptimeNanoseconds)
    }

    static let input: IOHIDValueCallback = { context, result, _, value in
        guard let context, result == kIOReturnSuccess else { return }
        Unmanaged<Capture>.fromOpaque(context).takeUnretainedValue().handle(value)
    }

    static let removed: IOHIDCallback = { context, _, _ in
        guard let context else { return }
        Unmanaged<Capture>.fromOpaque(context).takeUnretainedValue().disconnected = true
        CFRunLoopStop(CFRunLoopGetCurrent())
    }
}

private struct StepResult {
    let step: ProbeStep
    let traces: [HIDKey: ButtonTrace]

    func printResult() {
        guard !traces.isEmpty else {
            output("  未捕获按键")
            return
        }
        for key in traces.keys.sorted(by: { $0.description < $1.description }) {
            guard let trace = traces[key] else { continue }
            let held = trace.holdsMs.map(String.init).joined(separator: ", ")
            let gaps = trace.gapsMs.map(String.init).joined(separator: ", ")
            output("  \(key.description)｜完整按下/松开 \(trace.holdsMs.count) 次｜按住 ms [\(held)]｜松手到再按 ms [\(gaps)]｜重复按下 \(trace.repeatedDowns)\(trace.downAt == nil ? "" : "｜缺松开")")
        }
    }

    static func sharedSignals(in results: [StepResult]) -> [HIDKey: [String]] {
        var labels: [HIDKey: [String]] = [:]
        for result in results {
            for key in result.traces.keys { labels[key, default: []].append(result.step.label) }
        }
        return labels.filter { $0.value.count > 1 }
    }
}

private func runProbe(endpoints: [Endpoint], steps: [ProbeStep], seconds: Double) -> Int32 {
    guard let runLoop = CFRunLoopGetCurrent() else { return 3 }
    let capture = Capture()
    let context = Unmanaged.passUnretained(capture).toOpaque()
    let mode = CFRunLoopMode.defaultMode.rawValue
    let options = IOOptionBits(kIOHIDOptionsTypeNone)
    var opened: [Endpoint] = []
    defer {
        for endpoint in opened {
            IOHIDDeviceUnscheduleFromRunLoop(endpoint.device, runLoop, mode)
            IOHIDDeviceClose(endpoint.device, options)
        }
        withExtendedLifetime(capture) {}
    }
    guard CGPreflightListenEventAccess() else {
        _ = CGRequestListenEventAccess()
        output("需要输入监控权限。在系统设置 → 隐私与安全性 → 输入监控中允许运行工具的终端，重启终端后再试。", to: .standardError)
        return 3
    }
    for endpoint in endpoints {
        let result = IOHIDDeviceOpen(endpoint.device, options)
        guard result == kIOReturnSuccess else {
            output("无法监听 \(endpoint.description)（\(String(format: "0x%08X", result))）。", to: .standardError)
            return 3
        }
        opened.append(endpoint)
        IOHIDDeviceRegisterInputValueCallback(endpoint.device, Capture.input, context)
        IOHIDDeviceRegisterRemovalCallback(endpoint.device, Capture.removed, context)
        IOHIDDeviceScheduleWithRunLoop(endpoint.device, runLoop, mode)
        output("监听 \(endpoint.description)")
    }

    if isatty(STDIN_FILENO) != 0 {
        output("找好方向键、OK 和返回键，用 Mac 的键盘按回车开始测试。")
        guard readLine() != nil else { return 4 }
    }
    if steps.count > 1 {
        output("请先把遥控器切到方向导航模式。跟随提示逐键测试，每键 \(Int(seconds)) 秒，其他键先别按。")
    }
    CFRunLoopRunInMode(.defaultMode, 2, false)
    var results: [StepResult] = []
    for (index, step) in steps.enumerated() {
        guard !capture.disconnected else { break }
        output("\n[\(index + 1)/\(steps.count)] \(step.label) — \(step.gesture)")
        capture.begin()
        CFRunLoopRunInMode(.defaultMode, seconds, false)
        let result = StepResult(step: step, traces: capture.finish())
        results.append(result)
        result.printResult()
    }

    let shared = StepResult.sharedSignals(in: results)
    for key in shared.keys.sorted(by: { $0.description < $1.description }) {
        output("共用事件 \(key.description)｜\(shared[key, default: []].joined(separator: "、"))")
    }
    let complete = results.filter { $0.traces.values.contains(where: { !$0.holdsMs.isEmpty }) }
    output("\n汇总：\(complete.count)/\(results.count) 个测试步骤捕获到完整按下/松开。未捕获的键需复测。语音步骤只检查按键。")
    if capture.disconnected {
        output("设备已断开，以上是部分结果。重连后请重新获取设备 ID。", to: .standardError)
        return 4
    }
    return complete.isEmpty ? 5 : 0
}

private let help = """
遥控器按键测试
  swift run RemoteHIDProbe --list
  swift run RemoteHIDProbe --device 0x设备ID [--key 键名] [--seconds-per-key 4–30]

--list  列出当前连接的外置蓝牙/USB HID 设备，第一列是设备 ID。
--device  监听所选设备。默认逐键测试飞鼠正面和背面常用键，每键 6 秒。
--key  单独复测一个键。power 可能让 Mac 休眠，只有显式选它才会提示测试。
键名：\((ProbeStep.guided + ProbeStep.optional).map(\.id).joined(separator: ", "))
"""

private func run(_ arguments: [String]) -> Int32 {
    if arguments == ["--help"] || arguments == ["-h"] {
        output(help)
        return 0
    }
    if arguments.isEmpty || arguments == ["--list"] {
        let endpoints = Endpoint.list()
        output("设备 ID  VID:PID  连接方式  名称")
        endpoints.forEach { output($0.description) }
        if endpoints.isEmpty { output("当前未枚举到外置蓝牙/USB HID 设备。") }
        return 0
    }
    guard arguments.count.isMultiple(of: 2) else {
        output(help, to: .standardError)
        return 2
    }
    var options: [String: String] = [:]
    for index in stride(from: 0, to: arguments.count, by: 2) {
        let option = arguments[index]
        guard ["--device", "--key", "--seconds-per-key"].contains(option), options[option] == nil else {
            output("无法识别或重复的选项 \(option)\n\(help)", to: .standardError)
            return 2
        }
        options[option] = arguments[index + 1]
    }
    let id = options["--device", default: ""].lowercased()
    guard let registryID = id.hasPrefix("0x") ? UInt64(id.dropFirst(2), radix: 16) : UInt64(id),
          let seconds = Int(options["--seconds-per-key", default: "6"]), (4...30).contains(seconds)
    else {
        output(help, to: .standardError)
        return 2
    }

    var steps = ProbeStep.guided
    if let key = options["--key"] {
        guard let step = (steps + ProbeStep.optional).first(where: { $0.id == key }) else {
            output("没有测试步骤 \(key)\n\(help)", to: .standardError)
            return 2
        }
        steps = [step]
    }
    let endpoints = Endpoint.list()
    guard let selected = endpoints.first(where: { $0.id == registryID }) else {
        output("未找到所选设备。连接并唤醒遥控器，运行 --list 查看当前设备 ID。", to: .standardError)
        return 3
    }
    return runProbe(endpoints: endpoints.filter { $0.belongsToSameDevice(as: selected) },
                    steps: steps, seconds: Double(seconds))
}

exit(run(Array(CommandLine.arguments.dropFirst())))
