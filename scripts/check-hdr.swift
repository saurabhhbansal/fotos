// HDR photos keep their brightness when the viewer reads them. macOS only (the simulator does not apply gain maps):
//   swiftc -parse-as-library App/Viewer/HDRPhoto.swift scripts/check-hdr.swift -o /tmp/check-hdr && /tmp/check-hdr
import CoreImage
import Foundation
import ImageIO

@main struct CheckHDR {
    static func main() {
        var failed = 0, count = 0
        func check(_ ok: Bool, _ what: String) { count += 1; if !ok { failed += 1; print("FAILED: \(what)") } }
        let ctx = CIContext(), p3 = CGColorSpace(name: CGColorSpace.displayP3)!, linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        for (width, height) in [(600, 400), (5_000, 400), (400, 5_000)] {
            let frame = CGRect(x: 0, y: 0, width: width, height: height), half = CGRect(x: 0, y: 0, width: width / 2, height: height)
            let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: frame)
            let sdr = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: half).composited(over: grey)
            let hdr = CIImage(color: CIColor(red: 4, green: 4, blue: 4, colorSpace: linear)!).cropped(to: half).composited(over: grey)
            let files = [("jpeg", ctx.jpegRepresentation(of: sdr, colorSpace: p3, options: [.hdrImage: hdr])),
                         ("heic", ctx.heifRepresentation(of: sdr, format: .RGBA8, colorSpace: p3, options: [.hdrImage: hdr]))]
            for (kind, data) in files {
                let name = "\(kind) \(width)×\(height)"
                guard let data else { check(false, "\(name) is made"); continue }
                let got = HDRPhoto.decode(data, maxPixels: 4096)
                check((got?.contentHeadroom ?? 0) > 3.5, "\(name): bright parts stay bright (\(got?.contentHeadroom ?? 0))")
                check(got?.colorSpace.map { $0.isHDR() } == true, "\(name): marked as HDR")
                check(got.map { max($0.width, $0.height) } == min(4096, max(width, height)), "\(name): size")
            }
            if let plain = ctx.jpegRepresentation(of: sdr, colorSpace: p3, options: [:]) {
                check(HDRPhoto.decode(plain, maxPixels: 4096) == nil, "an ordinary photo \(width)×\(height) is left to the normal way")
            }
        }
        print(failed == 0 ? "HDR: \(count) checks passed" : "HDR: \(failed) of \(count) checks failed")
        exit(failed == 0 ? 0 : 1)
    }
}
