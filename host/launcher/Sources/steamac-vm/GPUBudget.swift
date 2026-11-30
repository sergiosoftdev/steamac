import Darwin
import Foundation

/// Lowers the GPU budget SteamOS's Vulkan sees (virglrenderer patch 0025) while macOS reports
/// memory pressure. Titles that follow VK_EXT_memory_budget (vkd3d-proton reports it as DXGI's
/// budget, which Unreal sizes and evicts its texture pool by) then give back device memory,
/// which unified memory cannot compress, and the VM's RAM is compressed and swapped less.
/// Normal: the configured budget (`VKR_GPU_BUDGET_MIB`); warning: 3/4 of it; critical: 1/2;
/// never under `floorMiB`. A virglrenderer without the setter leaves the budget as it is.
final class GPUBudgetGovernor {
    private typealias Setter = @convention(c) (UInt32) -> Void
    static let floorMiB = 1536
    private let setter: Setter?
    private let baseMiB: Int
    private var source: DispatchSourceMemoryPressure?
    private(set) var currentMiB: Int

    init(baseMiB: Int) {
        self.baseMiB = baseMiB
        currentMiB = baseMiB
        // RTLD_DEFAULT: libvirglrenderer is loaded with libkrun, before the VM is built.
        setter = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "virgl_renderer_vkr_set_gpu_budget_mib")
            .map { unsafeBitCast($0, to: Setter.self) }
    }

    /// The budget for a pressure level (normal / warning / critical; anything else = normal).
    static func budget(baseMiB: Int, pressure: String) -> Int {
        switch pressure {
        case "critical": max(min(baseMiB, floorMiB), baseMiB / 2)
        case "warning": max(min(baseMiB, floorMiB), baseMiB * 3 / 4)
        default: baseMiB
        }
    }

    func start() {
        guard setter != nil else {
            log("gpu: dynamic budget unavailable (this virglrenderer has no virgl_renderer_vkr_set_gpu_budget_mib)")
            return
        }
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let e = s?.data else { return }
            self?.apply(e.contains(.critical) ? "critical" : e.contains(.warning) ? "warning" : "normal")
        }
        s.resume()
        source = s
        log("gpu: dynamic budget on (\(baseMiB) MiB; warning \(GPUBudgetGovernor.budget(baseMiB: baseMiB, pressure: "warning")), "
            + "critical \(GPUBudgetGovernor.budget(baseMiB: baseMiB, pressure: "critical")) MiB)")
        apply(CrashReporting.HostMemory.pressureLevel())
    }

    private func apply(_ pressure: String) {
        let mib = GPUBudgetGovernor.budget(baseMiB: baseMiB, pressure: pressure)
        guard mib != currentMiB else { return }
        currentMiB = mib
        // 0 = virglrenderer's own clamp (the configured budget).
        setter?(UInt32(mib == baseMiB ? 0 : mib))
        log("gpu: budget \(mib) MiB for SteamOS (host memory pressure \(pressure))")
    }

    /// Control FIFO `gpu-budget LEVEL`: as if macOS had reported LEVEL.
    func control(_ args: [String]) {
        guard let level = args.first, ["normal", "warning", "critical"].contains(level) else {
            log("control: gpu-budget normal|warning|critical"); return
        }
        guard setter != nil else { log("control: gpu-budget: this virglrenderer has no setter"); return }
        apply(level)
    }

    /// --selftest-settings: the levels.
    static func selfCheck() -> [String] {
        var failures: [String] = []
        func expect(_ base: Int, _ pressure: String, _ want: Int) {
            let got = budget(baseMiB: base, pressure: pressure)
            if got != want { failures.append("gpu budget: \(base) MiB at \(pressure) = \(got), expected \(want)") }
        }
        expect(6144, "normal", 6144)
        expect(6144, "unknown", 6144)
        expect(6144, "warning", 4608)
        expect(6144, "critical", 3072)
        expect(2048, "critical", 1536)
        expect(1024, "critical", 1024)
        return failures
    }
}
