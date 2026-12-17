import SwiftUI
@preconcurrency import UIKit
@preconcurrency import Vision
import CoreImage
import CoreText
import PhotosUI
import UniformTypeIdentifiers
import PDFKit

// MARK: - Compatibility Helpers
extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

extension String {
    func safeFileName() -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:\n\r")
        let cleaned = components(separatedBy: invalid).joined(separator: "-")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "DocScanPro" : trimmed
    }
}

final class ContinuationBox<T> {
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }
    func resume(returning value: T) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(returning: value)
    }
}

final class ThrowingContinuationBox<T> {
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }
    func resume(returning value: T) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(returning: value)
    }
    func resume(throwing error: Error) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(throwing: error)
    }
}

// MARK: - Models
enum ScanFilter: String, CaseIterable, Identifiable {
    case original, omniFix, noShadow, removeHandwriting, enhanceBW, magicColor
    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "Bản gốc"
        case .omniFix: return "OmniFix"
        case .noShadow: return "Không Bóng"
        case .removeHandwriting: return "Ko Viết Tay"
        case .enhanceBW: return "Làm Trắng"
        case .magicColor: return "Sắc Nét"
        }
    }

    var subtitle: String {
        switch self {
        case .original: return "Document Scanner&PDF"
        case .omniFix: return "Top+ Filter\nExtreme clarity"
        case .noShadow: return "Khử bóng cong mép"
        case .removeHandwriting: return "Xóa mực viết tay"
        case .enhanceBW: return "Đen trắng sắc nét"
        case .magicColor: return "Màu văn bản rõ"
        }
    }

    var badge: String? {
        switch self {
        case .omniFix: return "OmniFix"
        case .original: return "Chole"
        default: return nil
        }
    }

    var accentColor: Color {
        switch self {
        case .omniFix: return Color(red: 0.95, green: 0.35, blue: 0.15)
        case .noShadow: return Color(red: 0.1, green: 0.68, blue: 0.45)
        default: return .blue
        }
    }
}

struct ScanPage: Identifiable {
    let id = UUID()
    var rawImage: UIImage? = nil
    var originalImage: UIImage
    var processedImage: UIImage
    var selectedFilter: ScanFilter = .omniFix
    var ocrText: String? = nil
    var signatureImage: UIImage? = nil
}

final class ScanDocument: ObservableObject {
    let id = UUID()
    @Published var title: String
    @Published var pages: [ScanPage]
    let createdAt = Date()

    init() {
        let f = DateFormatter()
        f.dateFormat = "dd-MM-yy HH.mm"
        self.title = "CamScanner \(f.string(from: Date()))"
        self.pages = []
    }
}

// MARK: - Image Filter Engine
final class ImageFilterEngine: @unchecked Sendable {
    static let shared = ImageFilterEngine()
    private let ciContext = CIContext()

    private lazy var divideKernel: CIColorKernel? = {
        let src = """
        kernel vec4 divideKernel(__sample img, __sample bg) {
            vec3 bgSafe = max(bg.rgb, vec3(0.12));
            vec3 outColor = clamp(img.rgb / bgSafe, 0.0, 1.5);
            return vec4(outColor, 1.0);
        }
        """
        return CIColorKernel(source: src)
    }()

    func apply(filter: ScanFilter, to input: UIImage) -> UIImage {
        let normalized = input.fixedOrientation()
        guard let ciInput = CIImage(image: normalized) else { return normalized }
        let extent = ciInput.extent
        let output: CIImage

        switch filter {
        case .original: output = ciInput
        case .omniFix: output = omniFix(ciInput, extent)
        case .noShadow: output = noShadow(ciInput, extent)
        case .removeHandwriting: output = removeHandwriting(ciInput, extent)
        case .enhanceBW: output = enhanceBW(ciInput, extent)
        case .magicColor: output = magicColor(ciInput, extent)
        }

        guard let cg = ciContext.createCGImage(output, from: output.extent) else {
            return normalized
        }
        return UIImage(cgImage: cg, scale: normalized.scale, orientation: .up)
    }

    private func omniFix(_ image: CIImage, _ extent: CGRect) -> CIImage {
        var img = image
        img = img.applyingFilter("CIHighlightShadowAdjust", parameters: [
            "inputShadowAmount": 0.65,
            "inputHighlightAmount": 0.85
        ])
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.05,
            kCIInputContrastKey: 1.38,
            kCIInputBrightnessKey: 0.06
        ])
        img = img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.2,
            kCIInputIntensityKey: 1.35
        ]).cropped(to: extent)
        img = img.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0.0, y: 0.0),
            "inputPoint1": CIVector(x: 0.25, y: 0.16),
            "inputPoint2": CIVector(x: 0.50, y: 0.54),
            "inputPoint3": CIVector(x: 0.75, y: 0.88),
            "inputPoint4": CIVector(x: 1.0, y: 1.0)
        ])
        return img.cropped(to: extent)
    }

    private func noShadow(_ image: CIImage, _ extent: CGRect) -> CIImage {
        let targetW: CGFloat = 80
        let scale = targetW / max(extent.width, 1)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.0])
            .cropped(to: small.extent)
        let bg = blurred
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: extent)

        var img = divideKernel?.apply(extent: extent, arguments: [image, bg]) ?? image
        img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.25])
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.0,
            kCIInputContrastKey: 1.35,
            kCIInputBrightnessKey: 0.05
        ])
        img = img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.0,
            kCIInputIntensityKey: 1.1
        ]).cropped(to: extent)

        return img.cropped(to: extent)
    }

    private func removeHandwriting(_ image: CIImage, _ extent: CGRect) -> CIImage {
        var img = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 1, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 1, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
        img = img.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 2.2])
            .cropped(to: extent)
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 0.0,
            kCIInputContrastKey: 2.1,
            kCIInputBrightnessKey: 0.12
        ])
        img = img.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0.0, y: 0.0),
            "inputPoint1": CIVector(x: 0.30, y: 0.08),
            "inputPoint2": CIVector(x: 0.55, y: 0.80),
            "inputPoint3": CIVector(x: 0.75, y: 1.0),
            "inputPoint4": CIVector(x: 1.0, y: 1.0)
        ])
        return img.cropped(to: extent)
    }

    private func enhanceBW(_ image: CIImage, _ extent: CGRect) -> CIImage {
        var img = image.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 0.0,
            kCIInputContrastKey: 1.9,
            kCIInputBrightnessKey: 0.12
        ])
        img = img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.0,
            kCIInputIntensityKey: 1.2
        ]).cropped(to: extent)
        if let threshold = CIFilter(name: "CIColorThreshold") {
            threshold.setValue(img, forKey: kCIInputImageKey)
            threshold.setValue(0.52, forKey: "inputThreshold")
            if let out = threshold.outputImage { img = out }
        }
        return img.cropped(to: extent)
    }

    private func magicColor(_ image: CIImage, _ extent: CGRect) -> CIImage {
        var img = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
            "inputShadowAmount": 0.5,
            "inputHighlightAmount": 0.9
        ])
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.25,
            kCIInputContrastKey: 1.28,
            kCIInputBrightnessKey: 0.04
        ])
        img = img.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.5,
            kCIInputIntensityKey: 1.0
        ]).cropped(to: extent)
        return img
    }
}

extension UIImage {
    func fixedOrientation() -> UIImage {
        if imageOrientation == .up { return self }
        UIGraphicsBeginImageContextWithOptions(size, false, scale)
        draw(in: CGRect(origin: .zero, size: size))
        let result = UIGraphicsGetImageFromCurrentImageContext() ?? self
        UIGraphicsEndImageContext()
        return result
    }

    func rotated(quarterTurns: Int) -> UIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        if turns == 0 { return self }
        let radians = CGFloat(turns) * .pi / 2
        let newSize = turns % 2 == 1 ? CGSize(width: size.height, height: size.width) : size
        UIGraphicsBeginImageContextWithOptions(newSize, false, scale)
        guard let ctx = UIGraphicsGetCurrentContext() else { return self }
        ctx.translateBy(x: newSize.width / 2, y: newSize.height / 2)
        ctx.rotate(by: radians)
        draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        let out = UIGraphicsGetImageFromCurrentImageContext() ?? self
        UIGraphicsEndImageContext()
        return out
    }
}

// MARK: - PDF Import & Range Parser
final class PDFImportService: @unchecked Sendable {
    static let shared = PDFImportService()

    func importPDF(url: URL) -> [ScanPage] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let doc = PDFDocument(url: url) else { return [] }
        var pages: [ScanPage] = []

        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let targetW: CGFloat = 2000
            let scale = targetW / max(bounds.width, 1)
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let thumb = page.thumbnail(of: size, for: .mediaBox)
            pages.append(ScanPage(rawImage: thumb, originalImage: thumb, processedImage: thumb, selectedFilter: .original))
        }
        return pages
    }

    func parseRange(_ input: String, total: Int) -> [Int] {
        guard total > 0 else { return [] }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Array(0..<total)
        }
        var result = Set<Int>()
        let normalized = trimmed
            .replacingOccurrences(of: ";", with: ",")
            .replacingOccurrences(of: " ", with: ",")
        let parts = normalized.split(separator: ",")
        for part in parts {
            let p = part.trimmingCharacters(in: .whitespaces)
            if p.contains("-") {
                let segs = p.split(separator: "-")
                if segs.count == 2,
                   let a = Int(segs[0].trimmingCharacters(in: .whitespaces)),
                   let b = Int(segs[1].trimmingCharacters(in: .whitespaces)) {
                    let low = min(a, b), high = max(a, b)
                    for n in low...high where n >= 1 && n <= total {
                        result.insert(n - 1)
                    }
                }
            } else if let n = Int(p), n >= 1, n <= total {
                result.insert(n - 1)
            }
        }
        return result.sorted()
    }
}

// MARK: - Document Detector
final class DocumentDetector: @unchecked Sendable {
    static let shared = DocumentDetector()
    private let ciContext = CIContext()

    func defaultCorners() -> [CGPoint] {
        [
            CGPoint(x: 0.01, y: 0.01),
            CGPoint(x: 0.99, y: 0.01),
            CGPoint(x: 0.99, y: 0.99),
            CGPoint(x: 0.01, y: 0.99)
        ]
    }

    private func quadArea(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count == 4 else { return 0 }
        var area: CGFloat = 0
        for i in 0..<4 {
            let j = (i + 1) % 4
            area += pts[i].x * pts[j].y - pts[j].x * pts[i].y
        }
        return abs(area) * 0.5
    }

    private func expand(_ pts: [CGPoint], factor: CGFloat = 1.025) -> [CGPoint] {
        guard pts.count == 4 else { return pts }
        let cx = pts.map(\.x).reduce(0, +) / 4
        let cy = pts.map(\.y).reduce(0, +) / 4
        return pts.map { p in
            let x = cx + (p.x - cx) * factor
            let y = cy + (p.y - cy) * factor
            return CGPoint(x: min(max(x, 0.0), 1.0),
                           y: min(max(y, 0.0), 1.0))
        }
    }

    func detectCorners(in image: UIImage) async -> [CGPoint] {
        let normalized = image.fixedOrientation()
        guard let cg = normalized.cgImage else { return defaultCorners() }
        let fallback = defaultCorners()

        return await withCheckedContinuation { rawCont in
            let box = ContinuationBox(rawCont)
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNDetectDocumentSegmentationRequest { request, _ in
                    if let obs = request.results?.first as? VNRectangleObservation {
                        let pts = [
                            CGPoint(x: obs.topLeft.x, y: 1 - obs.topLeft.y),
                            CGPoint(x: obs.topRight.x, y: 1 - obs.topRight.y),
                            CGPoint(x: obs.bottomRight.x, y: 1 - obs.bottomRight.y),
                            CGPoint(x: obs.bottomLeft.x, y: 1 - obs.bottomLeft.y)
                        ]
                        if self.quadArea(pts) > 0.35 {
                            box.resume(returning: self.expand(pts, factor: 1.025))
                            return
                        }
                    }
                    box.resume(returning: fallback)
                }
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    box.resume(returning: fallback)
                }
            }
        }
    }

    func perspectiveCrop(image: UIImage, corners: [CGPoint]) -> UIImage {
        let normalized = image.fixedOrientation()
        guard let ci = CIImage(image: normalized), corners.count == 4 else {
            return normalized
        }
        let w = ci.extent.width
        let h = ci.extent.height

        func vec(_ p: CGPoint) -> CIVector {
            CIVector(x: p.x * w, y: h - p.y * h)
        }
        func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot((a.x - b.x) * w, (a.y - b.y) * h)
        }

        let outW = max((dist(corners[0], corners[1]) + dist(corners[3], corners[2])) / 2, 1)
        let outH = max((dist(corners[0], corners[3]) + dist(corners[1], corners[2])) / 2, 1)

        let f = CIFilter(name: "CIPerspectiveCorrection")!
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(vec(corners[0]), forKey: "inputTopLeft")
        f.setValue(vec(corners[1]), forKey: "inputTopRight")
        f.setValue(vec(corners[2]), forKey: "inputBottomRight")
        f.setValue(vec(corners[3]), forKey: "inputBottomLeft")
        guard var out = f.outputImage else { return normalized }

        let sx = outW / max(out.extent.width, 1)
        let sy = outH / max(out.extent.height, 1)
        out = out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
                 .transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        let targetRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        guard let cg = ciContext.createCGImage(out, from: targetRect) else {
            return normalized
        }
        return UIImage(cgImage: cg, scale: normalized.scale, orientation: .up)
    }
}

// MARK: - OCR
final class OCRService: @unchecked Sendable {
    static let shared = OCRService()

    func extractText(from image: UIImage) async throws -> String {
        let normalized = image.fixedOrientation()
        guard let cg = normalized.cgImage else { return "" }

        return try await withCheckedThrowingContinuation { rawCont in
            let box = ThrowingContinuationBox(rawCont)
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest { req, err in
                    if let err = err {
                        box.resume(throwing: err)
                        return
                    }
                    let obs = req.results as? [VNRecognizedTextObservation] ?? []
                    let sorted = obs.sorted { a, b in
                        if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.015 {
                            return a.boundingBox.midY > b.boundingBox.midY
                        }
                        return a.boundingBox.minX < b.boundingBox.minX
                    }
                    let lines = sorted.compactMap { $0.topCandidates(1).first?.string }
                    box.resume(returning: lines.joined(separator: "\n"))
                }
                req.recognitionLevel = .accurate
                req.recognitionLanguages = ["vi-VN", "en-US"]
                req.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                do {
                    try handler.perform([req])
                } catch {
                    box.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - PDF & Image Export
final class PDFExportService: @unchecked Sendable {
    static let shared = PDFExportService()

    func generatePDF(pages: [ScanPage], title: String) throws -> URL {
        let a4 = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let margin: CGFloat = 18
        let renderer = UIGraphicsPDFRenderer(bounds: a4)

        let data = renderer.pdfData { ctx in
            for page in pages {
                ctx.beginPage()
                UIColor.white.setFill()
                ctx.fill(a4)

                let drawRect = a4.insetBy(dx: margin, dy: margin)
                let img = page.processedImage
                let scale = min(drawRect.width / img.size.width, drawRect.height / img.size.height)
                let fitSize = CGSize(width: img.size.width * scale, height: img.size.height * scale)
                let origin = CGPoint(x: drawRect.midX - fitSize.width / 2,
                                     y: drawRect.midY - fitSize.height / 2)
                img.draw(in: CGRect(origin: origin, size: fitSize))

                if let sig = page.signatureImage {
                    let sigW = fitSize.width * 0.28
                    let sigH = sigW * (sig.size.height / max(sig.size.width, 1))
                    let sigRect = CGRect(
                        x: origin.x + fitSize.width * 0.72 - sigW / 2,
                        y: origin.y + fitSize.height * 0.82 - sigH / 2,
                        width: sigW,
                        height: sigH
                    )
                    sig.draw(in: sigRect)
                }

                if let ocr = page.ocrText, !ocr.isEmpty {
                    let pdfCtx = ctx.cgContext
                    pdfCtx.saveGState()
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 1),
                        .foregroundColor: UIColor.clear
                    ]
                    let attrStr = NSAttributedString(string: ocr, attributes: attrs)
                    let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
                    let path = CGPath(rect: drawRect, transform: nil)
                    let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
                    CTFrameDraw(frame, pdfCtx)
                    pdfCtx.restoreGState()
                }
            }
        }

        let safe = title.safeFileName()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).pdf")
        try data.write(to: url, options: .atomic)
        return url
    }

    func exportImages(pages: [ScanPage], title: String) throws -> [URL] {
        let safe = title.safeFileName()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safe)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var urls: [URL] = []
        for (idx, page) in pages.enumerated() {
            if let data = page.processedImage.jpegData(compressionQuality: 0.92) {
                let url = dir.appendingPathComponent("\(safe)_trang_\(idx + 1).jpg")
                try data.write(to: url, options: .atomic)
                urls.append(url)
            }
        }
        return urls
    }
}

// MARK: - Views
struct FilterThumbnailView: View {
    let filter: ScanFilter
    let sourceImage: UIImage
    let isSelected: Bool
    let onTap: () -> Void
    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottom) {
                    Group {
                        if let thumb = thumb {
                            Image(uiImage: thumb).resizable().scaledToFill()
                        } else {
                            Color.gray.opacity(0.25)
                        }
                    }
                    .frame(width: 92, height: 92)
                    .clipped()
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isSelected ? filter.accentColor : Color.clear, lineWidth: 3)
                    )

                    if let badge = filter.badge {
                        Text(badge)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(filter == .omniFix ? .white : .gray)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(filter == .omniFix ? filter.accentColor : Color.white.opacity(0.9))
                            .cornerRadius(4)
                            .padding(.bottom, 4)
                    }
                }
                Text(filter.title)
                    .font(.system(size: 12, weight: isSelected ? .bold : .regular))
                    .foregroundColor(isSelected ? .black : .gray)
                    .lineLimit(1)
            }
            .frame(width: 100)
        }
        .buttonStyle(.plain)
        .task(id: "\(filter.rawValue)-\(sourceImage.hashValue)") {
            let img = sourceImage
            let result = await Task.detached(priority: .userInitiated) {
                ImageFilterEngine.shared.apply(filter: filter, to: img)
            }.value
            self.thumb = result
        }
    }
}

struct CompareView: View {
    let original: UIImage
    let processed: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var slider: CGFloat = 0.5

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Image(uiImage: processed).resizable().scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                    Image(uiImage: original).resizable().scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .mask(
                            HStack(spacing: 0) {
                                Rectangle().frame(width: geo.size.width * slider)
                                Spacer(minLength: 0)
                            }
                        )
                    Rectangle().fill(Color.white).frame(width: 2)
                        .offset(x: (slider - 0.5) * geo.size.width)
                        .overlay(
                            Circle().fill(Color.white).frame(width: 28, height: 28)
                                .overlay(Image(systemName: "arrow.left.and.right").foregroundColor(.black))
                                .offset(x: (slider - 0.5) * geo.size.width)
                        )
                }
                .contentShape(Rectangle())
                .gesture(DragGesture().onChanged { v in
                    slider = min(max(v.location.x / geo.size.width, 0), 1)
                })
            }
            .navigationTitle("So sánh Gốc / Đã lọc")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}

struct CropView: View {
    let image: UIImage
    let onApply: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var corners: [CGPoint] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                GeometryReader { geo in
                    let fit = aspectFitRect(imageSize: image.size, in: geo.size)
                    ZStack {
                        Image(uiImage: image).resizable()
                            .frame(width: fit.width, height: fit.height)
                            .position(x: fit.midX, y: fit.midY)

                        if corners.count == 4 {
                            Path { path in
                                let pts = corners.map { p in
                                    CGPoint(x: fit.minX + p.x * fit.width,
                                            y: fit.minY + p.y * fit.height)
                                }
                                path.move(to: pts[0])
                                for p in pts.dropFirst() { path.addLine(to: p) }
                                path.closeSubpath()
                            }
                            .stroke(Color.green, lineWidth: 2)

                            ForEach(0..<4, id: \.self) { idx in
                                let pt = CGPoint(x: fit.minX + corners[idx].x * fit.width,
                                                 y: fit.minY + corners[idx].y * fit.height)
                                Circle().fill(Color.green).frame(width: 24, height: 24)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                    .position(pt)
                                    .gesture(
                                        DragGesture().onChanged { v in
                                            let nx = (v.location.x - fit.minX) / fit.width
                                            let ny = (v.location.y - fit.minY) / fit.height
                                            corners[idx] = CGPoint(x: min(max(nx, 0), 1),
                                                                   y: min(max(ny, 0), 1))
                                        }
                                    )
                            }
                        }
                    }
                }
                .padding()

                HStack(spacing: 20) {
                    Button {
                        Task { corners = await DocumentDetector.shared.detectCorners(in: image) }
                    } label: {
                        Label("Tự động cắt", systemImage: "wand.and.stars")
                            .padding().background(Color.blue.opacity(0.2)).cornerRadius(10)
                    }

                    Button {
                        let pts = corners.isEmpty ? DocumentDetector.shared.defaultCorners() : corners
                        onApply(DocumentDetector.shared.perspectiveCrop(image: image, corners: pts))
                        dismiss()
                    } label: {
                        Label("Áp dụng", systemImage: "checkmark")
                            .padding().background(Color.green).foregroundColor(.white).cornerRadius(10)
                    }
                }
                .padding(.bottom)
            }
            .navigationTitle("Cắt & Làm phẳng")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() } }
            }
            .task { corners = await DocumentDetector.shared.detectCorners(in: image) }
        }
    }

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2,
                      y: (container.height - h) / 2,
                      width: w, height: h)
    }
}

struct OCRView: View {
    let image: UIImage
    let onSaveText: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loading = true

    var body: some View {
        NavigationStack {
            VStack {
                if loading {
                    ProgressView("Đang nhận dạng văn bản...")
                } else {
                    TextEditor(text: $text)
                        .padding(8)
                        .background(Color.gray.opacity(0.12))
                        .cornerRadius(10)
                        .padding()
                }
            }
            .navigationTitle("Trích xuất văn bản")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { onSaveText(text); dismiss() }.disabled(loading)
                }
            }
            .task {
                do { text = try await OCRService.shared.extractText(from: image) }
                catch { text = "Lỗi OCR: \(error.localizedDescription)" }
                loading = false
            }
        }
    }
}

struct SignatureView: View {
    let onConfirm: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var strokes: [[CGPoint]] = []
    @State private var current: [CGPoint] = []

    var body: some View {
        NavigationStack {
            VStack {
                Text("Vẽ chữ ký vào khung bên dưới").font(.subheadline).foregroundColor(.secondary)
                Canvas { context, _ in
                    for stroke in strokes + [current] {
                        guard stroke.count > 1 else { continue }
                        var path = Path()
                        path.move(to: stroke[0])
                        for p in stroke.dropFirst() { path.addLine(to: p) }
                        context.stroke(path, with: .color(.black),
                                       style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    }
                }
                .frame(height: 220)
                .background(Color.white)
                .cornerRadius(12)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.4)))
                .padding()
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in current.append(v.location) }
                        .onEnded { _ in
                            if !current.isEmpty {
                                strokes.append(current)
                                current = []
                            }
                        }
                )

                HStack {
                    Button("Xóa") { strokes.removeAll(); current.removeAll() }
                        .buttonStyle(.bordered)
                    Button("Chèn chữ ký") {
                        if let img = render() { onConfirm(img); dismiss() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(strokes.isEmpty)
                }
            }
            .navigationTitle("Ký tên")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() } }
            }
        }
    }

    private func render() -> UIImage? {
        let size = CGSize(width: 400, height: 200)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor.clear.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.setStrokeColor(UIColor.black.cgColor)
            cg.setLineWidth(4)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for s in strokes {
                guard let first = s.first else { continue }
                cg.beginPath()
                cg.move(to: first)
                for p in s.dropFirst() { cg.addLine(to: p) }
                cg.strokePath()
            }
        }
    }
}

struct PageManagerView: View {
    @ObservedObject var document: ScanDocument
    let onSelectIndex: (Int) -> Void
    let onImportPDFs: () -> Void
    let onShareFiles: ([URL]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var rangeText = ""
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Nhập & Gộp tài liệu") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            onImportPDFs()
                        }
                    } label: {
                        Label("Nhập nhiều file PDF để gộp", systemImage: "square.and.arrow.down.on.square")
                    }
                }

                Section("Gộp / Tách / Xuất PDF theo khoảng trang") {
                    TextField("Nhập khoảng trang, ví dụ: 1-3, 5, 8", text: $rangeText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        extractRangeToSinglePDF()
                    } label: {
                        Label("Gộp các trang đã chọn thành 1 PDF", systemImage: "doc.on.doc")
                    }
                    .disabled(document.pages.isEmpty)

                    Button {
                        splitRangeIntoFiles()
                    } label: {
                        Label("Tách các trang đã chọn thành PDF riêng", systemImage: "square.split.2x1")
                    }
                    .disabled(document.pages.isEmpty)

                    Button {
                        splitAllPagesIntoFiles()
                    } label: {
                        Label("Tách mỗi trang thành 1 PDF riêng", systemImage: "square.split.2x1")
                    }
                    .disabled(document.pages.isEmpty)

                    Button {
                        exportAllAsSinglePDF()
                    } label: {
                        Label("Xuất toàn bộ thành 1 PDF", systemImage: "doc.richtext")
                    }
                    .disabled(document.pages.isEmpty)

                    Button {
                        exportAllAsImages()
                    } label: {
                        Label("Xuất ảnh JPG các trang", systemImage: "photo.on.rectangle")
                    }
                    .disabled(document.pages.isEmpty)

                    if let msg = statusMessage {
                        Text(msg).font(.footnote).foregroundColor(.secondary)
                    }
                }

                Section("Danh sách trang (kéo để gộp / sắp xếp)") {
                    ForEach(Array(document.pages.enumerated()), id: \.element.id) { index, page in
                        HStack(spacing: 12) {
                            Image(uiImage: page.processedImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 68)
                                .clipped()
                                .cornerRadius(6)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Trang \(index + 1)")
                                    .font(.headline)
                                Text(page.selectedFilter.title)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            Button {
                                onSelectIndex(index)
                                dismiss()
                            } label: {
                                Image(systemName: "eye")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .onDelete { offsets in
                        document.pages.remove(atOffsets: offsets)
                    }
                    .onMove { source, destination in
                        document.pages.move(fromOffsets: source, toOffset: destination)
                    }
                }
            }
            .navigationTitle("Gộp / Tách / Xuất")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Xong") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    EditButton()
                }
            }
        }
    }

    private func exportAllAsSinglePDF() {
        do {
            let url = try PDFExportService.shared.generatePDF(pages: document.pages, title: document.title)
            statusMessage = "Đã xuất toàn bộ (\(document.pages.count)) trang thành PDF."
            onShareFiles([url])
        } catch {
            statusMessage = "Lỗi xuất PDF: \(error.localizedDescription)"
        }
    }

    private func extractRangeToSinglePDF() {
        let indices = PDFImportService.shared.parseRange(rangeText, total: document.pages.count)
        guard !indices.isEmpty else {
            statusMessage = "Không tìm thấy trang hợp lệ."
            return
        }
        let selected = indices.map { document.pages[$0] }
        do {
            let url = try PDFExportService.shared.generatePDF(
                pages: selected,
                title: "\(document.title)_trang_chon"
            )
            statusMessage = "Đã gộp \(selected.count) trang thành PDF."
            onShareFiles([url])
        } catch {
            statusMessage = "Lỗi xuất PDF: \(error.localizedDescription)"
        }
    }

    private func splitRangeIntoFiles() {
        let indices = PDFImportService.shared.parseRange(rangeText, total: document.pages.count)
        guard !indices.isEmpty else {
            statusMessage = "Không tìm thấy trang hợp lệ."
            return
        }
        var urls: [URL] = []
        for idx in indices {
            let page = document.pages[idx]
            do {
                let url = try PDFExportService.shared.generatePDF(
                    pages: [page],
                    title: "\(document.title)_trang_\(idx + 1)"
                )
                urls.append(url)
            } catch {}
        }
        statusMessage = "Đã tách \(urls.count) trang thành file PDF riêng."
        if !urls.isEmpty {
            onShareFiles(urls)
        }
    }

    private func splitAllPagesIntoFiles() {
        guard !document.pages.isEmpty else { return }
        var urls: [URL] = []
        for (idx, page) in document.pages.enumerated() {
            do {
                let url = try PDFExportService.shared.generatePDF(
                    pages: [page],
                    title: "\(document.title)_trang_\(idx + 1)"
                )
                urls.append(url)
            } catch {}
        }
        statusMessage = "Đã tách thành \(urls.count) file PDF."
        if !urls.isEmpty {
            onShareFiles(urls)
        }
    }

    private func exportAllAsImages() {
        do {
            let urls = try PDFExportService.shared.exportImages(pages: document.pages, title: document.title)
            statusMessage = "Đã xuất \(urls.count) ảnh JPG."
            if !urls.isEmpty {
                onShareFiles(urls)
            }
        } catch {
            statusMessage = "Lỗi xuất ảnh: \(error.localizedDescription)"
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = vc.popoverPresentationController {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
            let keyWindow = windows.first { $0.isKeyWindow } ?? windows.first
            popover.sourceView = keyWindow ?? UIView()
            popover.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ScannerEditView: View {
    @ObservedObject var document: ScanDocument
    @State private var currentIndex = 0
    @State private var processing = false
    @State private var showCrop = false
    @State private var showCompare = false
    @State private var showOCR = false
    @State private var showSignature = false
    @State private var showPicker = false
    @State private var showPDFPicker = false
    @State private var showImportMenu = false
    @State private var showPageManager = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var shareItems: [Any] = []
    @State private var showShare = false

    private var currentPage: ScanPage? {
        guard document.pages.indices.contains(currentIndex) else { return nil }
        return document.pages[currentIndex]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topBar

                ZStack {
                    Color(white: 0.94)
                    if let page = currentPage {
                        ZStack(alignment: .topLeading) {
                            Image(uiImage: page.processedImage)
                                .resizable().scaledToFit()
                                .background(Color.white)
                                .shadow(color: .black.opacity(0.12), radius: 8, x: 0, y: 2)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .overlay(alignment: .bottomTrailing) {
                                    if let sig = page.signatureImage {
                                        Image(uiImage: sig).resizable().scaledToFit()
                                            .frame(width: 110).padding(24)
                                    }
                                }

                            Button { deleteCurrent() } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.gray.opacity(0.75))
                                    .clipShape(Circle())
                            }
                            .padding(.leading, 28)
                            .padding(.top, 18)
                        }
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "doc.viewfinder")
                                .font(.system(size: 48)).foregroundColor(.gray)
                            Text("Nhấn 'Nhập' để chọn nhiều ảnh hoặc file PDF")
                                .foregroundColor(.gray)
                        }
                    }

                    if processing {
                        Color.black.opacity(0.35)
                        ProgressView("Đang xử lý...")
                            .padding().background(.ultraThinMaterial).cornerRadius(12)
                    }
                }

                paginationBar
                filterBar
                bottomToolbar
            }
            .background(Color(white: 0.94).ignoresSafeArea())
            .navigationBarHidden(true)
            .preferredColorScheme(.light)
            .confirmationDialog("Nhập tài liệu", isPresented: $showImportMenu, titleVisibility: .visible) {
                Button("Chọn nhiều ảnh từ Thư viện") { showPicker = true }
                Button("Nhập nhiều file PDF (Tệp)") { showPDFPicker = true }
                Button("Gộp / Tách / Sắp xếp / Xuất") { showPageManager = true }
                Button("Hủy", role: .cancel) {}
            }
            .photosPicker(
                isPresented: $showPicker,
                selection: $photoItems,
                maxSelectionCount: 50,
                matching: .images
            )
            .onChangeCompat(of: photoItems) { items in
                guard !items.isEmpty else { return }
                Task { await importPhotos(items) }
            }
            .fileImporter(
                isPresented: $showPDFPicker,
                allowedContentTypes: [.pdf],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    importPDFs(urls)
                case .failure:
                    break
                }
            }
            .sheet(isPresented: $showCrop) {
                if let page = currentPage {
                    CropView(image: page.rawImage ?? page.originalImage) { cropped in
                        updatePage {
                            $0.originalImage = cropped
                            $0.processedImage = ImageFilterEngine.shared.apply(filter: $0.selectedFilter, to: cropped)
                        }
                    }
                }
            }
            .sheet(isPresented: $showCompare) {
                if let page = currentPage {
                    CompareView(original: page.originalImage, processed: page.processedImage)
                }
            }
            .sheet(isPresented: $showOCR) {
                if let page = currentPage {
                    OCRView(image: page.processedImage) { text in updatePage { $0.ocrText = text } }
                }
            }
            .sheet(isPresented: $showSignature) {
                SignatureView { sig in updatePage { $0.signatureImage = sig } }
            }
            .sheet(isPresented: $showPageManager) {
                PageManagerView(
                    document: document,
                    onSelectIndex: { idx in
                        currentIndex = idx
                    },
                    onImportPDFs: {
                        showPDFPicker = true
                    },
                    onShareFiles: { urls in
                        showPageManager = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            shareItems = urls
                            showShare = true
                        }
                    }
                )
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(items: shareItems)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {} label: {
                Image(systemName: "chevron.left").font(.system(size: 20, weight: .medium)).foregroundColor(.black)
            }
            TextField("Tên tài liệu", text: $document.title)
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(.black)
                .multilineTextAlignment(.center)
            Button { showPageManager = true } label: {
                Image(systemName: "doc.on.doc").foregroundColor(.black.opacity(0.8))
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white)
        .overlay(Rectangle().fill(Color.black.opacity(0.06)).frame(height: 1), alignment: .bottom)
    }

    private var paginationBar: some View {
        HStack {
            Spacer()
            HStack(spacing: 22) {
                Button { if currentIndex > 0 { currentIndex -= 1 } } label: {
                    Image(systemName: "arrowtriangle.left.fill")
                        .foregroundColor(currentIndex > 0 ? .black : .gray.opacity(0.35))
                }.disabled(currentIndex == 0)

                Button { showPageManager = true } label: {
                    Text("\(document.pages.isEmpty ? 0 : currentIndex + 1)/\(document.pages.count)")
                        .font(.system(size: 16, weight: .medium)).foregroundColor(.black)
                }

                Button { if currentIndex < document.pages.count - 1 { currentIndex += 1 } } label: {
                    Image(systemName: "arrowtriangle.right.fill")
                        .foregroundColor(currentIndex < document.pages.count - 1 ? .black : .gray.opacity(0.35))
                }.disabled(currentIndex >= document.pages.count - 1)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(Color(white: 0.92)).cornerRadius(10)

            Spacer()

            Button { showCompare = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "book")
                    Text("So sánh").font(.system(size: 15, weight: .medium))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color(white: 0.92)).cornerRadius(10)
            }.disabled(currentPage == nil)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color(white: 0.97))
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(ScanFilter.allCases) { filter in
                    if let page = currentPage {
                        FilterThumbnailView(filter: filter,
                                            sourceImage: page.originalImage,
                                            isSelected: page.selectedFilter == filter) {
                            selectFilter(filter)
                        }
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .background(Color.white)
    }

    private var bottomToolbar: some View {
        HStack(spacing: 0) {
            toolButton("photo.on.rectangle", "Nhập", nil) { showImportMenu = true }
            toolButton("rotate.left", "Trái", nil) { rotateCurrent() }
            toolButton("crop.rotate", "Cắt", nil) { showCrop = true }
            let ocrCount = document.pages.filter { $0.ocrText != nil }.count
            toolButton("text.viewfinder", "Trích xuất vă...", ocrCount > 0 ? "\(ocrCount)" : nil) { showOCR = true }
            toolButton("signature", "Ký tên", nil) { showSignature = true }

            Button { exportPDF() } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .bold)).foregroundColor(.white)
                    .frame(width: 64, height: 44)
                    .background(Color(red: 0.22, green: 0.72, blue: 0.55))
                    .cornerRadius(8)
            }
            .padding(.leading, 8)
            .disabled(document.pages.isEmpty)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .background(Color(white: 0.97))
    }

    private func toolButton(_ icon: String, _ title: String, _ badge: String?, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon).font(.system(size: 22))
                        .foregroundColor(.black.opacity(0.85)).frame(width: 34, height: 28)
                    if let badge = badge {
                        Text(badge).font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                            .frame(width: 18, height: 18).background(Color.red).clipShape(Circle())
                            .offset(x: 6, y: -6)
                    }
                }
                Text(title).font(.system(size: 11, weight: .medium))
                    .foregroundColor(.black.opacity(0.85)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(currentPage == nil && title != "Nhập")
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        processing = true
        defer {
            processing = false
            photoItems = []
        }

        var newPages: [ScanPage] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let raw = UIImage(data: data) else { continue }
            let full = raw.fixedOrientation()
            let result = await Task.detached(priority: .userInitiated) {
                let corners = await DocumentDetector.shared.detectCorners(in: full)
                let cropped = DocumentDetector.shared.perspectiveCrop(image: full, corners: corners)
                let filtered = ImageFilterEngine.shared.apply(filter: .omniFix, to: cropped)
                return (cropped, filtered)
            }.value

            newPages.append(ScanPage(
                rawImage: full,
                originalImage: result.0,
                processedImage: result.1,
                selectedFilter: .omniFix
            ))
        }

        await MainActor.run {
            document.pages.append(contentsOf: newPages)
            if !newPages.isEmpty {
                currentIndex = document.pages.count - 1
            }
        }
    }

    private func importPDFs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        processing = true
        DispatchQueue.global(qos: .userInitiated).async {
            var newPages: [ScanPage] = []
            for url in urls {
                newPages.append(contentsOf: PDFImportService.shared.importPDF(url: url))
            }
            DispatchQueue.main.async {
                document.pages.append(contentsOf: newPages)
                if !newPages.isEmpty {
                    currentIndex = document.pages.count - 1
                }
                processing = false
            }
        }
    }

    private func selectFilter(_ filter: ScanFilter) {
        guard let page = currentPage else { return }
        processing = true
        let img = page.originalImage
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ImageFilterEngine.shared.apply(filter: filter, to: img)
            }.value
            updatePage {
                $0.selectedFilter = filter
                $0.processedImage = result
            }
            processing = false
        }
    }

    private func rotateCurrent() {
        guard let page = currentPage else { return }
        let rotated = page.originalImage.rotated(quarterTurns: 1)
        let filtered = ImageFilterEngine.shared.apply(filter: page.selectedFilter, to: rotated)
        updatePage {
            $0.originalImage = rotated
            $0.processedImage = filtered
        }
    }

    private func deleteCurrent() {
        guard document.pages.indices.contains(currentIndex) else { return }
        document.pages.remove(at: currentIndex)
        currentIndex = max(0, min(currentIndex, document.pages.count - 1))
    }

    private func updatePage(_ mutate: (inout ScanPage) -> Void) {
        guard document.pages.indices.contains(currentIndex) else { return }
        mutate(&document.pages[currentIndex])
    }

    private func exportPDF() {
        do {
            let url = try PDFExportService.shared.generatePDF(pages: document.pages, title: document.title)
            shareItems = [url]
            showShare = true
        } catch {
            print("PDF error: \(error)")
        }
    }
}

@main
struct DocScanProApp: App {
    var body: some Scene {
        WindowGroup {
            ScannerEditView(document: ScanDocument())
        }
    }
}
