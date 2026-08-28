import SwiftUI
import UIKit
import VisionKit

/// SwiftUI bridge for Apple's document camera. VisionKit performs live page tracking,
/// capture-quality checks, perspective correction, and presents a corner editor before
/// returning the rectified page.
struct SystemDocumentScanner: UIViewControllerRepresentable {
    struct Result {
        let firstPage: UIImage
        let pageCount: Int
    }

    @Binding var isPresented: Bool
    let onCompletion: (Result) -> Void
    let onFailure: (Error) -> Void
    let onCancel: () -> Void

    static var isSupported: Bool {
        VNDocumentCameraViewController.isSupported
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(
        _ uiViewController: VNDocumentCameraViewController,
        context: Context
    ) {
        context.coordinator.update(parent: self)
    }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private var parent: SystemDocumentScanner

        init(parent: SystemDocumentScanner) {
            self.parent = parent
        }

        func update(parent: SystemDocumentScanner) {
            self.parent = parent
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            guard scan.pageCount > 0 else {
                complete {
                    self.parent.onFailure(ScannerError.emptyScan)
                }
                return
            }
            let result = Result(
                firstPage: scan.imageOfPage(at: 0),
                pageCount: scan.pageCount
            )
            complete {
                self.parent.onCompletion(result)
            }
        }

        func documentCameraViewControllerDidCancel(
            _ controller: VNDocumentCameraViewController
        ) {
            complete {
                self.parent.onCancel()
            }
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            complete {
                self.parent.onFailure(error)
            }
        }

        private func complete(_ action: @escaping () -> Void) {
            DispatchQueue.main.async {
                self.parent.isPresented = false
                action()
            }
        }
    }
}

private enum ScannerError: LocalizedError {
    case emptyScan

    var errorDescription: String? {
        "系统扫描没有返回页面，请重新扫描。"
    }
}
