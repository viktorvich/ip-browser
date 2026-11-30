import ImageIO
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// A web page's «choose file»: a photo from the library or any file from Files. Every image,
/// whichever way it came, is re-encoded without its metadata (location, camera, dates) before the
/// page gets it, as the privacy policy says; other files go as they are.
///
/// Every presentation gets a unique request ID bound to its profile session and WKWebView so
/// late async callbacks after switching profiles or closing tabs can never leak files into
/// another request or profile.
final class UploadPicker: NSObject, UIDocumentPickerDelegate, PHPickerViewControllerDelegate {
    private struct Request {
        let id: UUID
        let sessionID: UUID?
        weak var webView: WKWebView?
        weak var presenter: UIViewController?
        weak var presented: UIViewController?
        let completion: ([URL]?) -> Void
    }

    private var active: Request?

    func present(
        from host: UIViewController, sourceView: UIView, multiple: Bool,
        sessionID: UUID?, webView: WKWebView,
        completion: @escaping ([URL]?) -> Void
    ) {
        cancelAll()
        let reqID = UUID()
        let sheet = UIAlertController(title: L("attach"), message: nil, preferredStyle: .actionSheet)
        active = Request(
            id: reqID, sessionID: sessionID, webView: webView, presenter: host, presented: sheet,
            completion: completion)
        sheet.addAction(
            UIAlertAction(title: L("attach.photo"), style: .default) { [weak self, weak host] _ in
                guard let self, self.active?.id == reqID else { return }
                var c = PHPickerConfiguration()
                c.filter = .images
                c.selectionLimit = multiple ? 0 : 1
                let picker = PHPickerViewController(configuration: c)
                picker.delegate = self
                self.active?.presented = picker
                host?.present(picker, animated: true)
            })
        sheet.addAction(
            UIAlertAction(title: L("attach.file"), style: .default) { [weak self, weak host] _ in
                guard let self, self.active?.id == reqID else { return }
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
                picker.allowsMultipleSelection = multiple
                picker.delegate = self
                self.active?.presented = picker
                host?.present(picker, animated: true)
            })
        sheet.addAction(
            UIAlertAction(title: L("cancel"), style: .cancel) { [weak self] _ in
                self?.finish(requestID: reqID, urls: nil)
            })
        sheet.popoverPresentationController?.sourceView = sourceView
        host.present(sheet, animated: true)
    }

    /// Cancel any active upload request belonging to the given profile session or webView.
    func cancel(sessionID: UUID? = nil, webView: WKWebView? = nil) {
        guard let req = active else { return }
        if let sessionID, req.sessionID != sessionID { return }
        if let webView, req.webView !== webView { return }
        cancelAll()
    }

    func cancelAll() {
        guard let req = active else { return }
        active = nil
        if let presented = req.presented, presented.presentingViewController != nil {
            presented.dismiss(animated: false)
        }
        req.completion(nil)
    }

    private func finish(requestID: UUID, urls: [URL]?) {
        guard let req = active, req.id == requestID else {
            Self.cleanup(urls)
            return
        }
        active = nil
        guard req.webView != nil else {
            Self.cleanup(urls)
            req.completion(nil)
            return
        }
        req.completion(urls)
    }

    private static func cleanup(_ urls: [URL]?) {
        guard let urls else { return }
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        for u in urls {
            let parent = u.deletingLastPathComponent().standardizedFileURL
            if parent.path.hasPrefix(tmp) && parent.path != tmp {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let reqID = active?.id else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let files = urls.compactMap(Self.cleaned)
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    Self.cleanup(files)
                    return
                }
                self.finish(requestID: reqID, urls: files.isEmpty ? nil : files)
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard let reqID = active?.id else { return }
        finish(requestID: reqID, urls: nil)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let reqID = active?.id
        picker.dismiss(animated: true)
        guard let reqID else { return }
        if results.isEmpty {
            finish(requestID: reqID, urls: nil)
            return
        }
        let group = DispatchGroup()
        let lock = NSLock()
        var files: [URL] = []
        for result in results {
            group.enter()
            result.itemProvider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                defer { group.leave() }
                // The provider's file is gone when this returns: the cleaned copy is made now.
                guard let url, let image = try? Self.stripMetadata(from: url) else { return }
                lock.lock()
                files.append(image)
                lock.unlock()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else {
                Self.cleanup(files)
                return
            }
            self.finish(requestID: reqID, urls: files.isEmpty ? nil : files)
        }
    }

    /// A picked file as the page gets it: an image re-encoded without metadata, anything else as it
    /// is. An image that cannot be re-encoded is not given at all (it would carry its metadata).
    static func cleaned(_ url: URL) -> URL? {
        let type =
            (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        guard let type, type.conforms(to: .image) else { return url }
        return try? stripMetadata(from: url)
    }

    /// The pixels again, with only what is needed to show them (orientation, animation timing):
    /// no GPS, EXIF, TIFF, IPTC or maker data.
    static func stripMetadata(from source: URL) throws -> URL {
        guard let image = CGImageSourceCreateWithURL(source as CFURL, nil), let type = CGImageSourceGetType(image)
        else { throw AppError.message("image") }
        let count = CGImageSourceGetCount(image)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        guard count > 0, let writer = CGImageDestinationCreateWithURL(destination as CFURL, type, count, nil) else {
            throw AppError.message("image")
        }
        for i in 0..<count {
            guard let pixels = CGImageSourceCreateImageAtIndex(image, i, nil) else { throw AppError.message("image") }
            let original = CGImageSourceCopyPropertiesAtIndex(image, i, nil) as? [CFString: Any] ?? [:]
            var kept: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.94]
            for key in [kCGImagePropertyOrientation, kCGImagePropertyGIFDictionary] {
                if let value = original[key] { kept[key] = value }
            }
            CGImageDestinationAddImage(writer, pixels, kept as CFDictionary)
        }
        guard CGImageDestinationFinalize(writer) else { throw AppError.message("image") }
        return destination
    }
}
