import Cocoa
import ServiceManagement

final class Sampler {
    private var previous: [[UInt32]] = []
    let totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824

    func cpu() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var size: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &size) == KERN_SUCCESS, let info else { return 0 }
        let states = Int(CPU_STATE_MAX)
        let current = (0..<Int(count)).map { core in
            (0..<states).map { UInt32(bitPattern: info[core * states + $0]) }
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(size) * MemoryLayout<integer_t>.stride))

        var busy = 0.0, total = 0.0
        if previous.count == current.count {
            for (old, new) in zip(previous, current) {
                let delta = (0..<states).map { Double(new[$0] &- old[$0]) }
                let sum = delta.reduce(0, +)
                total += sum
                busy += sum - delta[Int(CPU_STATE_IDLE)]
            }
        }
        previous = current
        return total > 0 ? busy / total * 100 : 0
    }

    func ramGB() -> Double {
        var stats = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &size)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pages = Double(stats.internal_page_count) - Double(stats.purgeable_count)
            + Double(stats.wire_count) + Double(stats.compressor_page_count)
        return pages * Double(vm_kernel_page_size) / 1_073_741_824
    }

    func pressure() -> Int32 {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return level
    }
}

final class SpikeLog {
    let url: URL
    private let queue = DispatchQueue(label: "sysmon.log", qos: .utility)
    private let formatter = ISO8601DateFormatter()

    init() {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SysMon")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("app-spikes.csv")
        formatter.timeZone = .current
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "time,trigger,cpu_percent,ram_gb,pressure,thermal,rank,app,processes,app_cpu_percent,app_ram_mb\n"
                .write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func record(trigger: String, summary: String, byMemory: Bool) {
        let time = formatter.string(from: Date())
        queue.async { [url] in
            let rows = self.topTasks(byMemory: byMemory).enumerated()
                .map { "\(time),\(trigger),\(summary),\($0.offset + 1),\($0.element)\n" }
                .joined()
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(rows.utf8))
        }
    }

    private func topTasks(byMemory: Bool) -> [String] {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Awwo", "pid=,pcpu=,rss=,comm="]
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var apps: [String: (count: Int, cpu: Double, mb: Double)] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let part = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard part.count == 4, let pid = Int32(part[0]), pid != process.processIdentifier,
                  let cpu = Double(part[1]), let rss = Double(part[2]) else { continue }
            let name = appName(String(part[3]))
            var total = apps[name] ?? (0, 0, 0)
            total.count += 1
            total.cpu += cpu
            total.mb += footprintMB(pid) ?? rss / 1024
            apps[name] = total
        }

        return apps
            .sorted { byMemory ? $0.value.mb > $1.value.mb : $0.value.cpu > $1.value.cpu }
            .prefix(5)
            .map { name, total in
                let quoted = name.replacingOccurrences(of: "\"", with: "\"\"")
                return String(format: "\"%@\",%d,%.1f,%.0f", quoted, total.count, total.cpu, total.mb)
            }
    }

    private func appName(_ path: String) -> String {
        let parts = path.split(separator: "/")
        if let bundle = parts.first(where: { $0.hasSuffix(".app") }) {
            return String(bundle.dropLast(4))
        }
        return parts.last.map(String.init) ?? path
    }

    private func footprintMB(_ pid: Int32) -> Double? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let sampler = Sampler()
    private let log = SpikeLog()
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var cpuHighSince: Date?
    private var lastLogged = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open Spike Log", action: #selector(openLog), keyEquivalent: "l")
        openItem.target = self
        loginItem.target = self
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(openItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit SysMon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        update()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.update() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
    }

    private func update() {
        let cpu = sampler.cpu()
        let ram = sampler.ramGB()
        let level = sampler.pressure()
        let pressure = level >= 4 ? "critical" : level >= 2 ? "warning" : "normal"
        let thermal = ["nominal", "fair", "serious", "critical"][ProcessInfo.processInfo.thermalState.rawValue]
        let color: NSColor = level >= 4 ? .systemRed : level >= 2 ? .systemOrange : .labelColor

        item.button?.attributedTitle = NSAttributedString(
            string: String(format: "CPU %3.0f%%  RAM %.1f GB", cpu, ram),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular), .foregroundColor: color])
        statusLine.title = String(format: "Pressure: %@   Thermal: %@   Total: %.0f GB", pressure, thermal, sampler.totalGB)

        let now = Date()
        cpuHighSince = cpu > 90 ? (cpuHighSince ?? now) : nil
        let cpuSpike = cpuHighSince.map { now.timeIntervalSince($0) >= 10 } ?? false
        let ramSpike = level >= 2
        guard cpuSpike || ramSpike, now.timeIntervalSince(lastLogged) >= 60 else { return }
        lastLogged = now

        let summary = String(format: "%.0f,%.1f,%@,%@", cpu, ram, pressure, thermal)
        if cpuSpike { log.record(trigger: "cpu", summary: summary, byMemory: false) }
        if ramSpike { log.record(trigger: "ram", summary: summary, byMemory: true) }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(log.url)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        if service.status == .enabled {
            try? service.unregister()
        } else {
            try? service.register()
        }
        loginItem.state = service.status == .enabled ? .on : .off
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
