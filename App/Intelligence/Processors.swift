import Foundation
import CoreML
import Vision

/// iOS 27 refuses the Neural Engine and the graphics chip to apps in the background, so the analysis at night uses the
/// processor there (slower, but the iPhone lies on the charger).
enum Processors {
    /// Set while the analysis runs in the background.
    nonisolated(unsafe) static var background = false

    static var onlyCPU: Bool {
        guard background else { return false }
        if #available(iOS 27, macOS 27, *) { return true }
        return false
    }

    static func models(cpu: Bool) -> MLModelConfiguration {
        let c = MLModelConfiguration()
        c.computeUnits = cpu ? .cpuOnly : .all
        return c
    }

    /// Vision's own requests: on the processor where they can.
    static func prepare(_ requests: [VNRequest]) {
        guard onlyCPU else { return }
        for r in requests {
            guard let stages = try? r.supportedComputeStageDevices else { continue }
            for (stage, devices) in stages {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) { r.setComputeDevice(cpu, for: stage) }
            }
        }
    }
}
