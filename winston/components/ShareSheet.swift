//
//  ShareSheet.swift
//  winston
//
//  Created by Daniel Inama on 31/08/23.
//

import SwiftUI
import LinkPresentation
import Photos
import Observation
import QuickLook

struct ShareSheet: UIViewControllerRepresentable {
  var items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
    controller.title = "Test"
    return controller
  }
  
  func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
    
  }
  
}

/// Image that you can share using a Share Sheet
/// This will also display all the metadata correctly
class ShareImage: UIActivityItemProvider {
  var image: UIImage
  
  override var item: Any {
    get {
      return self.image
    }
  }
  
  override init(placeholderItem: Any) {
    guard let image = placeholderItem as? UIImage else {
      fatalError("Couldn't create image from provided item")
    }
    
    self.image = image
    super.init(placeholderItem: placeholderItem)
  }
  
  @available(iOS 13.0, *)
  override func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
    
    let metadata = LPLinkMetadata()
    metadata.title = "Image"
    
    var thumbnail: NSSecureCoding = NSNull()
    if let imageData = self.image.pngData() {
      thumbnail = NSData(data: imageData)
    }
    
    metadata.imageProvider = NSItemProvider(item: thumbnail, typeIdentifier: "public.png")
    
    return metadata
  }
  
}

class ShareUtils {
  static func shareItem(item: String, sourceView: UIView? = nil) {
    guard let url = URL(string: item) else { return }
    
    DispatchQueue.main.async {
      let activityViewController = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      
      // Set the source view for iPad
      if let popoverController = activityViewController.popoverPresentationController {
        popoverController.sourceView = sourceView ?? UIApplication.shared.firstKeyWindow
        popoverController.sourceRect = sourceView?.bounds ?? CGRect(x: UIScreen.main.bounds.midX, y: UIScreen.main.bounds.midY, width: 0, height: 0)
        popoverController.permittedArrowDirections = []
      }
      
      topMostViewController()?.present(activityViewController, animated: true, completion: nil)
    }
  }
  
  private static func topMostViewController(from base: UIViewController? = UIApplication.shared.firstKeyWindow?.rootViewController) -> UIViewController? {
    var current = base
    while let presented = current?.presentedViewController {
      current = presented
    }
    if let nav = current as? UINavigationController {
      return topMostViewController(from: nav.visibleViewController ?? nav)
    }
    if let tab = current as? UITabBarController {
      return topMostViewController(from: tab.selectedViewController ?? tab)
    }
    return current
  }
}



// MARK: - Media download manager

struct MediaDownloadJob: Identifiable, Equatable {
  enum Status: Equatable {
    case preparing
    case downloading(progress: Double)
    case processing
    case saving
    case completed(URL)
    case failed(String)
  }

  let id: UUID
  let title: String
  let kind: MediaKind
  let siteName: String
  let sourceURL: URL
  var status: Status = .preparing
  var fileName: String? = nil
  var savedToPhotos: Bool = false

  var isRunning: Bool {
    switch status {
    case .completed, .failed: return false
    default: return true
    }
  }
}

struct MediaDownloadedFile: Identifiable, Equatable, Hashable {
  let url: URL
  let name: String
  let size: Int64
  let createdAt: Date

  var id: String { url.path }
  var isVideo: Bool { ["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) }
}

final class FileDownloadOperation: NSObject, URLSessionDownloadDelegate {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<URL, Error>?
  private var session: URLSession?
  private var task: URLSessionDownloadTask?
  private var destination: URL = URL(fileURLWithPath: "/tmp/winston-download")
  private var progressHandler: ((Double) -> Void)?
  private var lastReportedProgress: Double = -1
  private var finished = false

  func start(request: URLRequest, destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
      lock.lock()
      self.continuation = continuation
      self.destination = destination
      self.progressHandler = progress
      self.lastReportedProgress = -1
      lock.unlock()

      let config = URLSessionConfiguration.default
      config.requestCachePolicy = .reloadIgnoringLocalCacheData
      config.timeoutIntervalForRequest = 60
      config.timeoutIntervalForResource = 900

      let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
      self.session = session
      let task = session.downloadTask(with: request)
      self.task = task
      task.resume()
    }
  }

  func cancel() {
    lock.lock()
    let task = self.task
    let session = self.session
    let pending = finished ? nil : continuation
    if !finished {
      finished = true
      continuation = nil
    }
    lock.unlock()
    task?.cancel()
    session?.invalidateAndCancel()
    pending?.resume(throwing: CancellationError())
  }

  private func complete(_ result: Result<URL, Error>) {
    lock.lock()
    if finished {
      lock.unlock()
      return
    }
    finished = true
    let pending = continuation
    continuation = nil
    lock.unlock()
    switch result {
    case .success(let url):
      pending?.resume(returning: url)
    case .failure(let error):
      pending?.resume(throwing: error)
    }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    lock.lock()
    let handler = progressHandler
    let shouldReport = progress - lastReportedProgress >= 0.01 || progress >= 1
    if shouldReport { lastReportedProgress = progress }
    lock.unlock()
    if shouldReport { handler?(progress) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      complete(.failure(http.statusCode == 403 || http.statusCode == 429 ? MediaDownloadError.blocked(http.statusCode) : MediaDownloadError.httpStatus(http.statusCode)))
      session.invalidateAndCancel()
      return
    }
    do {
      let fm = FileManager.default
      if fm.fileExists(atPath: destination.path) {
        try fm.removeItem(at: destination)
      }
      try fm.moveItem(at: location, to: destination)
      complete(.success(destination))
    } catch {
      complete(.failure(error))
    }
    session.invalidateAndCancel()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      if let urlError = error as? URLError, urlError.code == .cancelled {
        complete(.failure(CancellationError()))
      } else {
        complete(.failure(error))
      }
    }
    session.invalidateAndCancel()
  }
}

@Observable
final class MediaDownloadManager {
  static let shared = MediaDownloadManager()

  var isPresented = false
  var request: MediaDownloadRequest?
  var isResolving = false
  var resolved: ResolvedMedia?
  var resolveError: String?
  var jobs: [MediaDownloadJob] = []
  var history: [MediaDownloadedFile] = []

  @ObservationIgnored private var resolveTask: Task<Void, Never>?
  @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var activeOperations: [UUID: FileDownloadOperation] = [:]

  private init() {
    refreshHistory()
  }

  // MARK: Presentation

  func open(_ request: MediaDownloadRequest?) {
    self.request = request
    self.resolved = nil
    self.resolveError = nil
    self.isResolving = false
    self.isPresented = true
    refreshHistory()
    if let request, request.url != nil || request.redditVideo != nil {
      resolveCurrent()
    }
  }

  func openEmpty() {
    open(nil)
  }

  func resolveLink(_ text: String) {
    var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      resolved = nil
      resolveError = MediaDownloadError.emptyLink.errorDescription
      return
    }
    if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
      trimmed = "https://\(trimmed)"
    }
    guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty, host.contains(".") else {
      resolved = nil
      resolveError = "That doesn't look like a link. Paste a full video link."
      return
    }
    request = MediaDownloadRequest(url: url, title: nil, redditVideo: nil)
    resolveCurrent()
  }

  func resolveCurrent() {
    guard let request else { return }
    resolveTask?.cancel()
    resolved = nil
    resolveError = nil
    isResolving = true
    resolveTask = Task { [weak self] in
      do {
        let media = try await MediaResolver.shared.resolve(request)
        if Task.isCancelled { return }
        await MainActor.run {
          guard let self else { return }
          self.resolved = media
          self.isResolving = false
        }
      } catch {
        if Task.isCancelled || error is CancellationError { return }
        let message: String
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
          message = description
        } else {
          message = error.localizedDescription
        }
        await MainActor.run {
          guard let self else { return }
          self.resolveError = message
          self.isResolving = false
        }
      }
    }
  }

  // MARK: Downloading

  func download(_ kind: MediaKind) {
    guard let media = resolved else { return }
    let candidate = kind == .video ? media.video : media.audio
    guard let candidate else { return }
    let job = MediaDownloadJob(id: UUID(), title: media.title, kind: kind, siteName: media.siteName, sourceURL: media.sourceURL, status: .preparing)
    jobs.insert(job, at: 0)
    let jobID = job.id
    let task = Task { [weak self] in
      guard let self else { return }
      await self.run(jobID: jobID, media: media, candidate: candidate)
    }
    runningTasks[jobID] = task
  }

  func cancelJob(_ id: UUID) {
    activeOperations[id]?.cancel()
    runningTasks[id]?.cancel()
    activeOperations[id] = nil
    runningTasks[id] = nil
    removeJob(id)
  }

  func deleteHistory(_ file: MediaDownloadedFile) {
    try? FileManager.default.removeItem(at: file.url)
    let removeCompleted: () -> Void = { [weak self] in
      self?.jobs.removeAll { job in
        if case .completed(let url) = job.status { return url.path == file.url.path }
        return false
      }
    }
    if Thread.isMainThread { removeCompleted() } else { DispatchQueue.main.async(execute: removeCompleted) }
    refreshHistory()
  }

  func refreshHistory() {
    let dir = MediaDownloadManager.downloadsDirectory
    let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
    let files: [MediaDownloadedFile] = urls.compactMap { url in
      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
      return MediaDownloadedFile(url: url, name: url.lastPathComponent, size: Int64(values?.fileSize ?? 0), createdAt: values?.creationDate ?? Date())
    }.sorted { $0.createdAt > $1.createdAt }
    let apply: () -> Void = { [weak self] in self?.history = files }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  private func run(jobID: UUID, media: ResolvedMedia, candidate: MediaCandidate) async {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("winston-media-\(jobID.uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: tempDir)
      runningTasks[jobID] = nil
      activeOperations[jobID] = nil
    }
    do {
      let fileURL = try await buildOutput(candidate: candidate, media: media, jobID: jobID, tempDir: tempDir)
      if candidate.kind == .video {
        update(jobID) { $0.status = .saving }
        let savedToPhotos = await MediaDownloadManager.saveVideoToPhotos(fileURL)
        update(jobID) {
          $0.savedToPhotos = savedToPhotos
          $0.fileName = fileURL.lastPathComponent
          $0.status = .completed(fileURL)
        }
      } else {
        update(jobID) {
          $0.fileName = fileURL.lastPathComponent
          $0.status = .completed(fileURL)
        }
      }
      refreshHistory()
    } catch {
      if error is CancellationError || (error as? URLError)?.code == .cancelled {
        removeJob(jobID)
      } else {
        let message: String
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
          message = description
        } else {
          message = error.localizedDescription
        }
        update(jobID) { $0.status = .failed(message) }
      }
    }
  }

  private func buildOutput(candidate: MediaCandidate, media: ResolvedMedia, jobID: UUID, tempDir: URL) async throws -> URL {
    let outputDir = MediaDownloadManager.downloadsDirectory
    let ext = candidate.fileExtension.isEmpty ? (candidate.kind == .video ? "mp4" : "m4a") : candidate.fileExtension
    let baseName = MediaDownloadManager.sanitizedBaseName(media.title, fallback: "\(media.siteName) \(candidate.kind.rawValue)")
    let destination = outputDir.appendingPathComponent(MediaDownloadManager.uniqueFileName(base: baseName, ext: ext))

    if candidate.kind == .audio && !candidate.requiresAudioExtraction {
      guard let part = candidate.parts.first else { throw MediaDownloadError.noMediaFound }
      let tempFile = tempDir.appendingPathComponent("audio-download.\(ext)")
      _ = try await download(part: part, to: tempFile, jobID: jobID, base: 0, span: 0.9)
      try moveFile(tempFile, to: destination)
      return destination
    }

    if candidate.parts.count <= 1 {
      guard let part = candidate.parts.first else { throw MediaDownloadError.noMediaFound }
      let tempFile = tempDir.appendingPathComponent("download.\(ext)")
      _ = try await download(part: part, to: tempFile, jobID: jobID, base: 0, span: candidate.kind == .video ? 0.85 : 0.75)
      if candidate.kind == .audio && candidate.requiresAudioExtraction {
        update(jobID) { $0.status = .processing }
        try await MediaProcessor.extractAudio(from: tempFile, to: destination)
      } else {
        try moveFile(tempFile, to: destination)
      }
      return destination
    }

    var downloaded: [URL] = []
    let totalShare: Double = candidate.kind == .video ? 0.85 : 0.7
    let share = totalShare / Double(max(candidate.parts.count, 1))
    for (index, part) in candidate.parts.enumerated() {
      let partExt = part.isAudioOnly ? "m4a" : "mp4"
      let tempFile = tempDir.appendingPathComponent("part-\(index).\(partExt)")
      _ = try await download(part: part, to: tempFile, jobID: jobID, base: Double(index) * share, span: share)
      downloaded.append(tempFile)
    }
    guard downloaded.count >= 2 else {
      throw MediaDownloadError.failed("Couldn't combine the video and audio.")
    }
    let tempMuxed = tempDir.appendingPathComponent("muxed.mp4")
    update(jobID) { $0.status = .processing }
    try await MediaProcessor.mux(videoURL: downloaded[0], audioURL: downloaded[1], outputURL: tempMuxed)
    if candidate.kind == .audio {
      try await MediaProcessor.extractAudio(from: tempMuxed, to: destination)
    } else {
      try moveFile(tempMuxed, to: destination)
    }
    return destination
  }

  private func download(part: MediaPart, to destination: URL, jobID: UUID, base: Double, span: Double) async throws -> URL {
    let operation = FileDownloadOperation()
    activeOperations[jobID] = operation
    do {
      return try await runOperation(operation, part: part, destination: destination, jobID: jobID, base: base, span: span)
    } catch {
      if error is CancellationError { throw error }
      if let alternate = part.alternateURL, alternate != part.url {
        let retryPart = MediaPart(url: alternate, alternateURL: nil, isAudioOnly: part.isAudioOnly, headers: part.headers)
        let retryOperation = FileDownloadOperation()
        activeOperations[jobID] = retryOperation
        return try await runOperation(retryOperation, part: retryPart, destination: destination, jobID: jobID, base: base, span: span)
      }
      throw error
    }
  }

  private func runOperation(_ operation: FileDownloadOperation, part: MediaPart, destination: URL, jobID: UUID, base: Double, span: Double) async throws -> URL {
    let request = MediaHTTP.downloadRequest(part: part)
    update(jobID) { $0.status = .downloading(progress: base) }
    return try await withTaskCancellationHandler {
      try await operation.start(request: request, destination: destination) { [weak self] progress in
        let value = base + min(max(progress, 0), 1) * span
        self?.update(jobID) { job in
          job.status = .downloading(progress: value)
        }
      }
    } onCancel: {
      operation.cancel()
    }
  }

  private func moveFile(_ source: URL, to destination: URL) throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: destination.path) {
      try fm.removeItem(at: destination)
    }
    try fm.moveItem(at: source, to: destination)
  }

  private func update(_ id: UUID, _ mutate: @escaping (inout MediaDownloadJob) -> Void) {
    let apply: () -> Void = { [weak self] in
      guard let self, let index = self.jobs.firstIndex(where: { $0.id == id }) else { return }
      mutate(&self.jobs[index])
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  private func removeJob(_ id: UUID) {
    let apply: () -> Void = { [weak self] in self?.jobs.removeAll { $0.id == id } }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }

  private static func saveVideoToPhotos(_ fileURL: URL) async -> Bool {
    let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    var status = current
    if current == .notDetermined {
      status = await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
          continuation.resume(returning: newStatus)
        }
      }
    }
    guard status == .authorized || status == .limited else { return false }
    do {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        PHPhotoLibrary.shared().performChanges({
          PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }, completionHandler: { success, error in
          if success {
            continuation.resume()
          } else {
            continuation.resume(throwing: error ?? MediaDownloadError.failed("Couldn't save the video to Photos."))
          }
        })
      }
      return true
    } catch {
      return false
    }
  }

  // MARK: Files

  static var downloadsDirectory: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
    if !FileManager.default.fileExists(atPath: dir.path) {
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }

  static func sanitizedBaseName(_ raw: String, fallback: String) -> String {
    let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
    var cleaned = raw.components(separatedBy: forbidden).joined(separator: " ")
    while cleaned.contains("  ") {
      cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
    }
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty { cleaned = fallback }
    if cleaned.count > 80 {
      cleaned = String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces)
    }
    return cleaned.isEmpty ? "Winston download" : cleaned
  }

  static func uniqueFileName(base: String, ext: String) -> String {
    let dir = downloadsDirectory
    let safeExt = ext.isEmpty ? "mp4" : ext
    var name = "\(base).\(safeExt)"
    var index = 2
    while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
      name = "\(base) \(index).\(safeExt)"
      index += 1
    }
    return name
  }
}

// MARK: - Media downloader sheet

private func mediaFormatBytes(_ bytes: Int64) -> String {
  let formatter = ByteCountFormatter()
  formatter.allowedUnits = [.useMB, .useKB, .useGB]
  formatter.countStyle = .file
  return formatter.string(fromByteCount: bytes)
}

struct MediaDownloaderSheet: View {
  @State private var manager = MediaDownloadManager.shared
  @Environment(\.dismiss) private var dismiss
  @State private var linkText: String = ""
  @State private var didLoadRequest = false
  @State private var previewURL: URL?
  @FocusState private var linkFocused: Bool

  var body: some View {
    NavigationStack {
      Form {
        linkSection
        if manager.isResolving {
          resolvingSection
        }
        if let error = manager.resolveError, !manager.isResolving {
          errorSection(error)
        }
        if let media = manager.resolved, !manager.isResolving {
          foundSection(media)
        }
        if !manager.jobs.isEmpty {
          jobsSection
        }
        if !manager.history.isEmpty {
          historySection
        }
      }
      .navigationTitle("Download Media")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { manager.isPresented = false }
        }
      }
      .onAppear {
        guard !didLoadRequest else { return }
        didLoadRequest = true
        linkText = manager.request?.url?.absoluteString ?? ""
        if manager.request == nil {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            linkFocused = true
          }
        }
      }
      .onChange(of: manager.request?.id) { _, _ in
        linkText = manager.request?.url?.absoluteString ?? ""
      }
      .quickLookPreview($previewURL)
    }
  }

  private func checkLink() {
    linkFocused = false
    manager.resolveLink(linkText)
  }

  private var linkSection: some View {
    Section {
      HStack(spacing: 8) {
        TextField("Paste a video link", text: $linkText)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled(true)
          .submitLabel(.go)
          .focused($linkFocused)
          .onSubmit { checkLink() }
        Button("Paste") {
          if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
            linkText = pasted
            checkLink()
          }
        }
        .buttonStyle(.bordered)
      }
      Button {
        checkLink()
      } label: {
        HStack(spacing: 8) {
          if manager.isResolving {
            ProgressView()
          } else {
            Image(systemName: "magnifyingglass")
          }
          Text(manager.isResolving ? "Checking link…" : "Check link")
        }
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manager.isResolving)
    } header: {
      Text("Link")
    } footer: {
      Text("TikTok, Instagram, YouTube, X, Facebook, Reddit and Streamable links work. TikTok, Instagram and Facebook videos are saved without watermarks, and any video can also be saved as audio only.")
    }
  }

  private var resolvingSection: some View {
    Section {
      HStack(spacing: 12) {
        ProgressView()
        Text("Finding the video and its audio…")
          .foregroundStyle(.secondary)
      }
    }
  }

  private func errorSection(_ error: String) -> some View {
    Section {
      Label(error, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.red)
    }
  }

  private func foundSection(_ media: ResolvedMedia) -> some View {
    Section {
      HStack(alignment: .top, spacing: 12) {
        if let thumbURL = media.thumbnailURL {
          AsyncImage(url: thumbURL) { phase in
            switch phase {
            case .success(let image):
              image.resizable().scaledToFill()
            default:
              Color.secondary.opacity(0.15)
            }
          }
          .frame(width: 64, height: 64)
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(media.title)
            .font(.headline)
            .lineLimit(2)
          if let author = media.author, !author.isEmpty {
            Text(author)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          Text(media.siteName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          if let note = media.note {
            Text(note)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }

      if let video = media.video {
        Button {
          manager.download(.video)
        } label: {
          mediaActionRow(icon: "arrow.down.circle.fill", title: "Download Video", subtitle: videoSubtitle(video))
        }
        .buttonStyle(.plain)
      }

      if let audio = media.audio {
        Button {
          manager.download(.audio)
        } label: {
          mediaActionRow(icon: "music.note.circle.fill", title: "Download Audio", subtitle: audioSubtitle(audio))
        }
        .buttonStyle(.plain)
      } else if media.video != nil {
        Text("This post has no audio to download.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    } header: {
      Text("Found")
    }
  }

  private func mediaActionRow(icon: String, title: String, subtitle: String) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon)
        .font(.title2)
        .foregroundStyle(Color.accentColor)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.body.weight(.semibold))
          .foregroundStyle(.primary)
        Text(subtitle)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Image(systemName: "chevron.right")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.tertiary)
    }
    .contentShape(Rectangle())
  }

  private func videoSubtitle(_ video: MediaCandidate) -> String {
    var parts: [String] = []
    if let quality = video.qualityLabel { parts.append(quality) }
    parts.append("MP4")
    if video.parts.count > 1 { parts.append("with sound") }
    return parts.joined(separator: " · ")
  }

  private func audioSubtitle(_ audio: MediaCandidate) -> String {
    var parts: [String] = []
    if let quality = audio.qualityLabel { parts.append(quality) }
    parts.append(audio.fileExtension.uppercased())
    return parts.joined(separator: " · ")
  }

  private var jobsSection: some View {
    Section("Downloads") {
      ForEach(manager.jobs) { job in
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 10) {
            Image(systemName: job.kind == .video ? "film" : "music.note")
              .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
              Text(job.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
              Text(jobStatusText(job))
                .font(.caption)
                .foregroundStyle(jobStatusColor(job))
                .lineLimit(2)
            }
            Spacer()
            jobTrailing(job)
          }
          if case .downloading(let progress) = job.status {
            ProgressView(value: min(max(progress, 0), 1))
              .progressViewStyle(.linear)
          }
        }
        .padding(.vertical, 2)
      }
    }
  }

  @ViewBuilder
  private func jobTrailing(_ job: MediaDownloadJob) -> some View {
    switch job.status {
    case .preparing, .downloading, .processing, .saving:
      Button("Cancel") { manager.cancelJob(job.id) }
        .font(.caption)
        .buttonStyle(.bordered)
    case .completed(let url):
      HStack(spacing: 10) {
        if job.savedToPhotos {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
        }
        ShareLink(item: url) {
          Image(systemName: "square.and.arrow.up")
        }
        .buttonStyle(.borderless)
      }
    case .failed:
      Image(systemName: "exclamationmark.circle.fill")
        .foregroundStyle(.red)
    }
  }

  private func jobStatusText(_ job: MediaDownloadJob) -> String {
    switch job.status {
    case .preparing:
      return "Preparing…"
    case .downloading(let progress):
      return "Downloading \(Int(min(max(progress, 0), 1) * 100))%"
    case .processing:
      return "Processing…"
    case .saving:
      return "Saving to Photos…"
    case .completed(let url):
      if job.savedToPhotos {
        return "Saved to Photos and Files · \(url.lastPathComponent)"
      }
      return "Saved to Files · \(url.lastPathComponent)"
    case .failed(let message):
      return message
    }
  }

  private func jobStatusColor(_ job: MediaDownloadJob) -> Color {
    if case .failed = job.status { return .red }
    return .secondary
  }

  private var historySection: some View {
    Section("Saved files") {
      ForEach(manager.history) { file in
        HStack(spacing: 10) {
          Button {
            previewURL = file.url
          } label: {
            HStack(spacing: 10) {
              Image(systemName: file.isVideo ? "film" : "music.note")
                .foregroundStyle(.secondary)
              VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                  .font(.subheadline)
                  .lineLimit(1)
                Text("\(mediaFormatBytes(file.size)) · Files › Downloads")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          ShareLink(item: file.url) {
            Image(systemName: "square.and.arrow.up")
          }
          .buttonStyle(.borderless)
        }
        .swipeActions {
          Button(role: .destructive) {
            manager.deleteHistory(file)
          } label: {
            Label("Delete", systemImage: "trash")
          }
        }
        .contextMenu {
          Button(role: .destructive) {
            manager.deleteHistory(file)
          } label: {
            Label("Delete", systemImage: "trash")
          }
        }
      }
    }
  }
}

struct MediaDownloaderSheetModifier: ViewModifier {
  @State private var manager = MediaDownloadManager.shared

  func body(content: Content) -> some View {
    content.sheet(isPresented: Binding(get: { manager.isPresented }, set: { manager.isPresented = $0 })) {
      MediaDownloaderSheet()
    }
  }
}

extension View {
  func mediaDownloaderSheet() -> some View {
    modifier(MediaDownloaderSheetModifier())
  }
}
