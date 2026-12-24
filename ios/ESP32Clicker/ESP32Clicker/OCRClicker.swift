import Foundation
import UIKit
import Vision
import SwiftUI

struct OCRTextItem: Identifiable {
    let id = UUID()
    let text: String
    let confidence: Float
    let xPercent: Double
    let yPercent: Double
    // 左上角原点的归一化矩形 (0~1)，用于界面上可选的框选预览
    let normBox: CGRect
}

final class OCRViewModel: ObservableObject {
    @Published var sourceImage: UIImage? = nil
    @Published var items: [OCRTextItem] = []
    @Published var isProcessing = false
    @Published var statusText = "尚未识别文字"
    @Published var selectedID: UUID? = nil
    @Published var keyword: String = ""
    @Published var fineOffsetX: Double = 0
    @Published var fineOffsetY: Double = 0

    var filteredItems: [OCRTextItem] {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        if kw.isEmpty { return items }
        return items.filter { $0.text.localizedCaseInsensitiveContains(kw) }
    }

    var selectedItem: OCRTextItem? {
        let list = filteredItems
        if let id = selectedID, let found = list.first(where: { $0.id == id }) {
            return found
        }
        return list.first
    }

    func finalPercents(for item: OCRTextItem) -> (Double, Double) {
        let x = min(100.0, max(0.0, item.xPercent + fineOffsetX))
        let y = min(100.0, max(0.0, item.yPercent + fineOffsetY))
        return (x, y)
    }

    func pasteFromClipboard() {
        if let img = UIPasteboard.general.image {
            recognize(image: img)
        } else {
            statusText = "剪贴板里没有图片：请先截屏后拷贝图片，或点右侧相册选截图"
        }
    }

    func recognize(image: UIImage) {
        sourceImage = image
        isProcessing = true
        statusText = "正在识别屏幕文字..."
        selectedID = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let found = self.performOCR(image)
            DispatchQueue.main.async {
                self.items = found
                self.isProcessing = false
                self.selectedID = found.first?.id
                self.statusText = found.isEmpty ? "未识别到文字（请用清晰的完整截图）" : "共识别出 \(found.count) 处文字（点下方文字可选中）"
            }
        }
    }

    private func performOCR(_ image: UIImage) -> [OCRTextItem] {
        guard let cgImage = image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.006

        let orientation = Self.cgOrientation(for: image.imageOrientation)
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results else { return [] }

        var result: [OCRTextItem] = []
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox // Vision 原点为左下角
            // 转换为左上角原点归一化矩形
            let topY = 1.0 - bb.maxY
            let box = CGRect(x: bb.minX, y: topY, width: bb.width, height: bb.height)
            let xPct = Double(box.midX) * 100.0
            let yPct = Double(box.midY) * 100.0
            result.append(OCRTextItem(text: top.string, confidence: top.confidence, xPercent: xPct, yPercent: yPct, normBox: box))
        }
        // 按从上到下、同行从左到右排序，符合屏幕阅读顺序
        result.sort { a, b in
            if abs(a.yPercent - b.yPercent) > 1.5 {
                return a.yPercent < b.yPercent
            }
            return a.xPercent < b.xPercent
        }
        return result
    }

    private static func cgOrientation(for orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

struct ImagePickerSheet: UIViewControllerRepresentable {
    let onPick: (UIImage) -> Void
    @Environment(\.presentationMode) private var presentationMode

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = context.coordinator
        picker.allowsEditing = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, presentationMode: presentationMode)
    }

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onPick: (UIImage) -> Void
        var presentationMode: Binding<PresentationMode>

        init(onPick: @escaping (UIImage) -> Void, presentationMode: Binding<PresentationMode>) {
            self.onPick = onPick
            self.presentationMode = presentationMode
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage {
                onPick(img)
            }
            presentationMode.wrappedValue.isPresented = false
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            presentationMode.wrappedValue.isPresented = false
        }
    }
}
