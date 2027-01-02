//
//  saveMedia.swift
//  winston
//
//  Created by Igor Marcossi on 12/07/23.
//

import Foundation
import Photos
import UIKit
import Nuke
import AVFoundation

enum MediaType {
    case image
    case video
}

func saveMedia(_ urlString: String, _ mediaType: MediaType, _ completion: ((Bool) -> ())? = nil) {
    guard let url = URL(string: urlString) else { return }

    PHPhotoLibrary.shared().performChanges({
        switch mediaType {
        case .image:
            if let imageData = try? Data(contentsOf: url),
               let image = UIImage(data: imageData) {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
        case .video:
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }) { saved, error in
        if saved {
          completion?(true)
            print("\(mediaType) saved successfully")
        } else if let error = error {
          completion?(false)
            print("Error saving \(mediaType): \(error)")
        } else {
          completion?(false)
            print("Unknown error occurred")
        }
    }
}

func downloadAndSaveImage(url: URL) async throws -> Data? {
  let image = try? await ImagePipeline.shared.image(for: url)
  if (image != nil){
    let data = image!.jpegData(compressionQuality: 1.0)
    return data
  }
  
  return nil
}



// MARK: - Media downloader (watermark-free video and original audio)

enum MediaKind: String, Codable {
  case video
  case audio
}

struct RedditVideoContext: Equatable {
  let dashURL: URL?
  let fallbackURL: URL?
  let hlsURL: URL?
  let hasAudio: Bool?
  let title: String?
}

struct MediaDownloadRequest: Identifiable, Equatable {
  let id = UUID()
  let url: URL?
  let title: String?
  let redditVideo: RedditVideoContext?

  init(url: URL?, title: String? = nil, redditVideo: RedditVideoContext? = nil) {
    self.url = url
    self.title = title
    self.redditVideo = redditVideo
  }

  static func == (lhs: MediaDownloadRequest, rhs: MediaDownloadRequest) -> Bool {
    lhs.id == rhs.id
  }
}

struct MediaPart: Equatable {
  let url: URL
  var alternateURL: URL? = nil
  var isAudioOnly: Bool = false
  var headers: [String: String] = [:]
}

struct MediaCandidate: Equatable {
  let kind: MediaKind
  var parts: [MediaPart]
  let fileExtension: String
  let qualityLabel: String?
  var requiresAudioExtraction: Bool = false
}

struct ResolvedMedia: Equatable {
  let title: String
  let author: String?
  let thumbnailURL: URL?
  let siteName: String
  let sourceURL: URL
  let video: MediaCandidate?
  let audio: MediaCandidate?
  let note: String?
}

enum MediaDownloadError: LocalizedError {
  case emptyLink
  case unsupportedSite
  case noMediaFound
  case httpStatus(Int)
  case blocked(Int)
  case decoding
  case cancelled
  case failed(String)

  var errorDescription: String? {
    switch self {
    case .emptyLink:
      return "Paste a video link first."
    case .unsupportedSite:
      return "Winston can't download from this link. Try TikTok, Instagram, YouTube, X, Facebook, Reddit or Streamable."
    case .noMediaFound:
      return "No video or audio was found at this link."
    case .httpStatus(let code):
      return "The site answered with an error (\(code))."
    case .blocked(let code):
      return "The site refused the request (\(code)). Try again in a little bit."
    case .decoding:
      return "The site sent back something unexpected."
    case .cancelled:
      return "Cancelled."
    case .failed(let message):
      return message
    }
  }
}

enum MediaHTTP {
  static let mobileUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
  static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"

  static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 60
    config.httpAdditionalHeaders = ["Accept-Language": "en-US,en;q=0.9"]
    return URLSession(configuration: config)
  }()

  static func request(_ url: URL, method: String = "GET", headers: [String: String] = [:]) -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.setValue(mobileUserAgent, forHTTPHeaderField: "User-Agent")
    req.setValue("*/*", forHTTPHeaderField: "Accept")
    headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
    return req
  }

  static func downloadRequest(part: MediaPart) -> URLRequest {
    var req = request(part.url)
    part.headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
    return req
  }

  static func validate(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse else { return }
    if (200...299).contains(http.statusCode) { return }
    if http.statusCode == 403 || http.statusCode == 429 { throw MediaDownloadError.blocked(http.statusCode) }
    throw MediaDownloadError.httpStatus(http.statusCode)
  }

  static func data(for url: URL, headers: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> (Data, URLResponse) {
    var req = request(url, headers: headers)
    if let timeout { req.timeoutInterval = timeout }
    do {
      let (data, response) = try await session.data(for: req)
      try validate(response)
      return (data, response)
    } catch let error as MediaDownloadError {
      throw error
    } catch let urlError as URLError {
      if urlError.code == .cancelled { throw CancellationError() }
      throw MediaDownloadError.failed("Couldn't reach the internet. \(urlError.localizedDescription)")
    }
  }

  static func json<T: Decodable>(_ type: T.Type, from url: URL, headers: [String: String] = [:], timeout: TimeInterval? = nil) async throws -> T {
    var merged = headers
    merged["Accept"] = "application/json"
    let (data, _) = try await data(for: url, headers: merged, timeout: timeout)
    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw MediaDownloadError.decoding
    }
  }

  static func expand(_ url: URL) async -> URL {
    var head = request(url, method: "HEAD")
    head.timeoutInterval = 12
    if let (_, response) = try? await session.data(for: head), let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode), let final = response.url, final.absoluteString != url.absoluteString {
      return final
    }
    var get = request(url)
    get.timeoutInterval = 12
    if let (_, response) = try? await session.data(for: get), let http = response as? HTTPURLResponse, (200...399).contains(http.statusCode), let final = response.url, final.absoluteString != url.absoluteString {
      return final
    }
    return url
  }
}

enum MediaSourceDetector {
  enum Source: Equatable {
    case tiktok, instagram, youtube, twitter, facebook, reddit, streamable
    case directVideo, directAudio, direct, unsupported
  }

  static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
  static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus"]

  static func host(of url: URL) -> String {
    (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
  }

  static func source(for url: URL) -> Source {
    let host = host(of: url)
    if host.hasSuffix("tiktok.com") { return .tiktok }
    if host.hasSuffix("instagram.com") || host.hasSuffix("instagr.am") { return .instagram }
    if host.hasSuffix("youtube.com") || host.hasSuffix("youtu.be") || host.hasSuffix("youtube-nocookie.com") { return .youtube }
    if host.hasSuffix("twitter.com") || host.hasSuffix("x.com") || host.hasSuffix("t.co") || host.hasSuffix("fxtwitter.com") || host.hasSuffix("vxtwitter.com") { return .twitter }
    if host.hasSuffix("facebook.com") || host.hasSuffix("fb.watch") || host.hasSuffix("fb.com") { return .facebook }
    if host.hasSuffix("reddit.com") || host == "v.redd.it" || host == "redd.it" { return .reddit }
    if host.hasSuffix("streamable.com") { return .streamable }
    let ext = url.pathExtension.lowercased()
    if videoExtensions.contains(ext) { return .directVideo }
    if audioExtensions.contains(ext) { return .directAudio }
    if !host.isEmpty { return .direct }
    return .unsupported
  }

  static func isSupported(_ url: URL) -> Bool {
    switch source(for: url) {
    case .unsupported, .direct: return false
    default: return true
    }
  }
}

final class MediaResolver {
  static let shared = MediaResolver()
  private init() {}

  func resolve(_ request: MediaDownloadRequest) async throws -> ResolvedMedia {
    if let redditVideo = request.redditVideo {
      do {
        return try await resolveReddit(redditVideo, url: request.url, fallbackTitle: request.title)
      } catch {
        if request.url == nil { throw error }
      }
    }
    guard let url = request.url else { throw MediaDownloadError.emptyLink }
    switch MediaSourceDetector.source(for: url) {
    case .tiktok:
      return try await resolveTikTok(url)
    case .instagram:
      return try await resolveInstagram(url)
    case .youtube:
      return try await resolveYouTube(url)
    case .twitter:
      return try await resolveTwitter(url)
    case .facebook:
      return try await resolveFacebook(url)
    case .reddit:
      return try await resolveRedditURL(url)
    case .streamable:
      return try await resolveStreamable(url)
    case .directVideo:
      return try await resolveDirectVideo(url)
    case .directAudio:
      return try await resolveDirectAudio(url)
    case .direct:
      return try await resolveDirectUnknown(url)
    case .unsupported:
      throw MediaDownloadError.unsupportedSite
    }
  }

  // MARK: TikTok

  private struct TikTokAPIResponse: Decodable {
    let code: Int?
    let msg: String?
    let data: TikTokAPIData?

    private enum CodingKeys: String, CodingKey {
      case code, msg, data
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      code = try? container.decodeIfPresent(Int.self, forKey: .code)
      msg = try? container.decodeIfPresent(String.self, forKey: .msg)
      data = try? container.decodeIfPresent(TikTokAPIData.self, forKey: .data)
    }
  }

  private struct TikTokAPIData: Decodable {
    let id: String?
    let title: String?
    let play: String?
    let hdplay: String?
    let wmplay: String?
    let music: String?
    let cover: String?
    let images: [String]?
    let author: TikTokAPIAuthor?
  }

  private struct TikTokAPIAuthor: Decodable {
    let unique_id: String?
    let nickname: String?
  }

  private func resolveTikTok(_ url: URL) async throws -> ResolvedMedia {
    let target = await MediaHTTP.expand(url)
    let encoded = target.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? target.absoluteString
    guard let apiURL = URL(string: "https://www.tikwm.com/api/?url=\(encoded)&hd=1") else { throw MediaDownloadError.failed("That TikTok link couldn't be read.") }
    let response: TikTokAPIResponse
    do {
      response = try await MediaHTTP.json(TikTokAPIResponse.self, from: apiURL, headers: ["Referer": "https://www.tikwm.com/"])
    } catch {
      throw MediaDownloadError.failed("Couldn't reach TikTok's media service. Check your connection and try again.")
    }
    guard response.code == 0, let data = response.data else {
      throw MediaDownloadError.failed(response.msg?.isEmpty == false ? response.msg! : "TikTok didn't return this video. It may be private or removed.")
    }
    let hdURL = tikwmURL(data.hdplay)
    let playURL = tikwmURL(data.play)
    if let images = data.images, !images.isEmpty, hdURL == nil, playURL == nil {
      throw MediaDownloadError.failed("This TikTok post is a photo post, not a video.")
    }
    guard let videoURL = hdURL ?? playURL else { throw MediaDownloadError.noMediaFound }
    var videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: videoURL)], fileExtension: "mp4", qualityLabel: hdURL != nil ? "No watermark · HD" : "No watermark")
    if let alternate = hdURL != nil ? playURL : nil, alternate != videoURL {
      videoCandidate.parts[0].alternateURL = alternate
    }
    var audioCandidate: MediaCandidate?
    if let musicURL = tikwmURL(data.music) {
      let ext = musicURL.pathExtension.lowercased()
      audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: musicURL)], fileExtension: ext == "mp3" ? "mp3" : "m4a", qualityLabel: "Original sound")
    } else {
      audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: videoURL)], fileExtension: "m4a", qualityLabel: "Original sound", requiresAudioExtraction: true)
    }
    let author = data.author?.unique_id
    let fallbackTitle = author.map { "TikTok video by @\($0)" } ?? "TikTok video"
    return ResolvedMedia(
      title: mediaCleanTitle(data.title, fallback: fallbackTitle),
      author: author.map { "@\($0)" },
      thumbnailURL: tikwmURL(data.cover),
      siteName: "TikTok",
      sourceURL: url,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Video is saved without the TikTok watermark, plus its original sound."
    )
  }

  private func tikwmURL(_ raw: String?) -> URL? {
    guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
    if value.hasPrefix("//") {
      value = "https:" + value
    } else if value.hasPrefix("/") {
      value = "https://www.tikwm.com" + value
    } else if !value.lowercased().hasPrefix("http") {
      value = "https://www.tikwm.com/" + value
    }
    return URL(string: value)
  }

  // MARK: X / Twitter

  private struct FxResponse: Decodable {
    let code: Int?
    let message: String?
    let tweet: FxTweet?
  }

  private struct FxTweet: Decodable {
    let text: String?
    let author: FxAuthor?
    let media: FxMedia?
  }

  private struct FxAuthor: Decodable {
    let name: String?
    let screen_name: String?
  }

  private struct FxMedia: Decodable {
    let videos: [FxVideo]?
  }

  private struct FxVideo: Decodable {
    let url: String?
    let thumbnail_url: String?
    let variants: [FxVariant]?
  }

  private struct FxVariant: Decodable {
    let url: String?
    let bitrate: Int?
    let content_type: String?
  }

  private func resolveTwitter(_ url: URL) async throws -> ResolvedMedia {
    var candidateURL = url
    if extractStatusID(from: url) == nil {
      candidateURL = await MediaHTTP.expand(url)
    }
    guard let statusID = extractStatusID(from: candidateURL) ?? extractStatusID(from: url) else {
      throw MediaDownloadError.noMediaFound
    }
    guard let apiURL = URL(string: "https://api.fxtwitter.com/status/\(statusID)") else { throw MediaDownloadError.noMediaFound }
    let response: FxResponse
    do {
      response = try await MediaHTTP.json(FxResponse.self, from: apiURL)
    } catch {
      throw MediaDownloadError.failed("Couldn't reach X's media service. Check your connection and try again.")
    }
    guard let tweet = response.tweet else {
      throw MediaDownloadError.failed("X didn't return this post. It may be private or deleted.")
    }
    guard let videos = tweet.media?.videos, !videos.isEmpty else {
      throw MediaDownloadError.noMediaFound
    }
    var bestURL: URL?
    var bestBitrate = -1
    for video in videos {
      for variant in video.variants ?? [] {
        guard let raw = variant.url, let variantURL = URL(string: raw) else { continue }
        let type = (variant.content_type ?? "").lowercased()
        let path = variantURL.path.lowercased()
        guard type.contains("mp4") || (path.hasSuffix(".mp4") && !type.contains("mpegurl")) else { continue }
        let bitrate = variant.bitrate ?? 0
        if bitrate > bestBitrate {
          bestBitrate = bitrate
          bestURL = variantURL
        }
      }
      if bestURL == nil, let raw = video.url, let videoURL = URL(string: raw) { bestURL = videoURL }
    }
    guard let videoURL = bestURL else { throw MediaDownloadError.noMediaFound }
    let videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: videoURL)], fileExtension: "mp4", qualityLabel: "No watermark")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: videoURL)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    let author = tweet.author?.screen_name
    let fallbackTitle = author.map { "Video from @\($0) on X" } ?? "Video from X"
    let text = tweet.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return ResolvedMedia(
      title: mediaCleanTitle(text, fallback: fallbackTitle),
      author: author.map { "@\($0)" },
      thumbnailURL: videos.first?.thumbnail_url.flatMap(URL.init(string:)),
      siteName: "X",
      sourceURL: url,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Downloads the original video file from X."
    )
  }

  private func extractStatusID(from url: URL) -> String? {
    let path = url.path
    guard let range = path.range(of: "/status/") else { return nil }
    let rest = path[range.upperBound...]
    let digits = rest.prefix { $0.isNumber }
    return digits.isEmpty ? nil : String(digits)
  }

  // MARK: YouTube (Invidious)

  private struct InvidiousVideoResponse: Decodable {
    let title: String?
    let author: String?
    let videoId: String?
    let adaptiveFormats: [InvidiousFormat]?
    let formatStreams: [InvidiousFormat]?
  }

  private struct InvidiousFormat: Decodable {
    let itag: String?
    let url: String?
    let type: String?
    let qualityLabel: String?
    let bitrateValue: Int
    let container: String?

    private enum CodingKeys: String, CodingKey {
      case itag, url, type, qualityLabel, bitrate, container
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      itag = Self.flexString(container, .itag)
      url = Self.flexString(container, .url)
      type = Self.flexString(container, .type)
      qualityLabel = Self.flexString(container, .qualityLabel)
      bitrateValue = Int(Self.flexString(container, .bitrate) ?? "") ?? 0
      self.container = Self.flexString(container, .container)
    }

    private static func flexString(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
      if let value = try? container.decode(String.self, forKey: key) { return value }
      if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
      if let value = try? container.decode(Double.self, forKey: key) { return String(Int(value)) }
      return nil
    }

    var heightValue: Int {
      guard let label = qualityLabel else { return 0 }
      let digits = label.prefix { $0.isNumber }
      return Int(digits) ?? 0
    }
  }

  private static let invidiousInstances: [String] = [
    "yt.chocolatemoo53.com",
    "invidious.nerdvpn.de",
    "invidious.tiekoetter.com",
    "invidious.privacyredirect.com",
    "inv.nadeko.net",
    "invidious.jing.rocks",
    "invidious.f5.si",
    "yewtu.be",
    "inv.tux.pizza",
    "invidious.materialio.us"
  ]

  private func resolveYouTube(_ url: URL) async throws -> ResolvedMedia {
    guard let videoID = extractYouTubeID(from: url) else { throw MediaDownloadError.noMediaFound }
    var instances = Self.invidiousInstances
    var attempted: Set<String> = []
    var index = 0
    var lastError: Error = MediaDownloadError.failed("YouTube didn't answer. Check your connection and try again.")
    while index < instances.count {
      let instance = instances[index]
      index += 1
      if !attempted.insert(instance).inserted { continue }
      do {
        guard let apiURL = URL(string: "https://\(instance)/api/v1/videos/\(videoID)") else { continue }
        let response = try await MediaHTTP.json(InvidiousVideoResponse.self, from: apiURL, timeout: 12)
        if let resolved = buildYouTubeMedia(response, videoID: videoID, instance: instance, sourceURL: url) {
          return resolved
        }
      } catch {
        lastError = error
      }
      if index == instances.count, attempted.count <= Self.invidiousInstances.count {
        let extra = await fetchInvidiousInstanceList()
        for item in extra where !instances.contains(item) {
          instances.append(item)
        }
      }
    }
    throw lastError
  }

  private func fetchInvidiousInstanceList() async -> [String] {
    guard let url = URL(string: "https://api.invidious.io/instances.json?sort_by=health") else { return [] }
    guard let (data, _) = try? await MediaHTTP.data(for: url, timeout: 12) else { return [] }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
    var hosts: [String] = []
    for entry in json {
      guard let pair = entry as? [Any], pair.count > 1, let info = pair[1] as? [String: Any] else { continue }
      guard (info["api"] as? Bool) == true, (info["type"] as? String) == "https", let uri = info["uri"] as? String else { continue }
      if let host = URL(string: uri)?.host { hosts.append(host) }
    }
    return Array(hosts.prefix(6))
  }

  private func buildYouTubeMedia(_ response: InvidiousVideoResponse, videoID: String, instance: String, sourceURL: URL) -> ResolvedMedia? {
    let formats = response.adaptiveFormats ?? []
    let audioPool = formats.filter { ($0.type ?? "").hasPrefix("audio/mp4") }
    let fallbackAudioPool = formats.filter { ($0.type ?? "").hasPrefix("audio/") }
    let bestAudio = (audioPool.isEmpty ? fallbackAudioPool : audioPool).max { $0.bitrateValue < $1.bitrateValue }
    var audioCandidate: MediaCandidate?
    var audioPart: MediaPart?
    if let audio = bestAudio, let itag = audio.itag, let proxyURL = URL(string: "https://\(instance)/latest_version?id=\(videoID)&itag=\(itag)&local=true") {
      let directURL = audio.url.flatMap { URL(string: $0) }
      let part = MediaPart(url: proxyURL, alternateURL: directURL, isAudioOnly: true, headers: ["Referer": "https://\(instance)/"])
      audioPart = part
      let ext = ((audio.type ?? "").contains("webm") ? "m4a" : "m4a")
      audioCandidate = MediaCandidate(kind: .audio, parts: [part], fileExtension: ext, qualityLabel: "M4A audio")
    }
    let videoPool = formats.filter { ($0.type ?? "").hasPrefix("video/mp4") }
    let avcPool = videoPool.filter { ($0.type ?? "").contains("avc1") }
    let pool = avcPool.isEmpty ? videoPool : avcPool
    let capped = pool.filter { $0.heightValue > 0 && $0.heightValue <= 1080 }
    var videoCandidate: MediaCandidate?
    if let video = (capped.isEmpty ? pool : capped).max(by: { a, b in
      if a.heightValue != b.heightValue { return a.heightValue < b.heightValue }
      return a.bitrateValue < b.bitrateValue
    }), let itag = video.itag, let proxyURL = URL(string: "https://\(instance)/latest_version?id=\(videoID)&itag=\(itag)&local=true") {
      let directURL = video.url.flatMap { URL(string: $0) }
      let videoPart = MediaPart(url: proxyURL, alternateURL: directURL, headers: ["Referer": "https://\(instance)/"])
      if let audioPart {
        videoCandidate = MediaCandidate(kind: .video, parts: [videoPart, audioPart], fileExtension: "mp4", qualityLabel: video.heightValue > 0 ? "\(video.heightValue)p" : "Video")
      } else {
        videoCandidate = MediaCandidate(kind: .video, parts: [videoPart], fileExtension: "mp4", qualityLabel: video.heightValue > 0 ? "\(video.heightValue)p" : "Video")
      }
    } else if let muxed = (response.formatStreams ?? []).first {
      let direct = muxed.url.flatMap { URL(string: $0) }
      if let itag = muxed.itag, let proxyURL = URL(string: "https://\(instance)/latest_version?id=\(videoID)&itag=\(itag)&local=true") {
        videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: proxyURL, alternateURL: direct, headers: ["Referer": "https://\(instance)/"])], fileExtension: "mp4", qualityLabel: muxed.qualityLabel ?? "Video")
      } else if let direct {
        videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: direct)], fileExtension: "mp4", qualityLabel: muxed.qualityLabel ?? "Video")
      }
    }
    guard videoCandidate != nil || audioCandidate != nil else { return nil }
    if audioCandidate == nil, let video = videoCandidate, let firstVideoPart = video.parts.first {
      audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: firstVideoPart.url, alternateURL: firstVideoPart.alternateURL, headers: firstVideoPart.headers)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    }
    return ResolvedMedia(
      title: mediaCleanTitle(response.title, fallback: "YouTube video"),
      author: response.author,
      thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"),
      siteName: "YouTube",
      sourceURL: sourceURL,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Downloads the video with its sound, or the audio track on its own."
    )
  }

  private func extractYouTubeID(from url: URL) -> String? {
    let host = MediaSourceDetector.host(of: url)
    let components = url.pathComponents.filter { $0 != "/" }
    if host.contains("youtu.be") {
      return components.first
    }
    if let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, let id = query.first(where: { $0.name == "v" })?.value, !id.isEmpty {
      return id
    }
    if let index = components.firstIndex(where: { ["shorts", "embed", "live", "v"].contains($0) }), index + 1 < components.count {
      let id = components[index + 1]
      return id.isEmpty ? nil : id
    }
    return nil
  }

  // MARK: Instagram

  private func resolveInstagram(_ url: URL) async throws -> ResolvedMedia {
    let target: URL
    if MediaSourceDetector.host(of: url).contains("instagr.am") {
      target = await MediaHTTP.expand(url)
    } else {
      target = url
    }
    guard let code = extractInstagramCode(from: target) ?? extractInstagramCode(from: url) else {
      throw MediaDownloadError.noMediaFound
    }
    var lastError: Error = MediaDownloadError.failed("Instagram didn't return this post. It may be private or need a login.")
    for kind in ["reel", "p", "reels", "tv"] {
      guard let embedURL = URL(string: "https://www.instagram.com/\(kind)/\(code)/embed/captioned/") else { continue }
      do {
        let (data, _) = try await MediaHTTP.data(for: embedURL, headers: ["Accept": "text/html,application/xhtml+xml", "Referer": "https://www.instagram.com/"])
        guard let html = String(data: data, encoding: .utf8), !html.isEmpty else { continue }
        if let resolved = buildInstagramMedia(html: html, sourceURL: url, code: code) {
          return resolved
        }
      } catch {
        lastError = error
      }
    }
    throw lastError
  }

  private func extractInstagramCode(from url: URL) -> String? {
    let components = url.pathComponents.filter { $0 != "/" }
    if let index = components.firstIndex(where: { ["p", "reel", "reels", "tv"].contains($0.lowercased()) }), index + 1 < components.count {
      let code = components[index + 1]
      return code.isEmpty ? nil : code
    }
    return nil
  }

  private func buildInstagramMedia(html: String, sourceURL: URL, code: String) -> ResolvedMedia? {
    let patterns = [
      #"\\?"video_url\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      #"\\?"playable_url_quality_hd\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      #"\\?"playable_url\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      "<meta[^>]+property=\"og:video\"[^>]+content=\"([^\"]+)\"",
      "<meta[^>]+content=\"([^\"]+)\"[^>]+property=\"og:video\"",
      "<meta[^>]+property=\"og:video:secure_url\"[^>]+content=\"([^\"]+)\""
    ]
    var videoURL: URL?
    for pattern in patterns {
      if let match = mediaRegexFirstMatch(pattern, in: html) {
        let decoded = mediaDecodeJSONEscapes(mediaDecodeHTMLEntities(match)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: decoded), (url.scheme ?? "").hasPrefix("http") {
          videoURL = url
          break
        }
      }
    }
    guard let videoURL else { return nil }
    var authorHandle: String?
    if let username = mediaRegexFirstMatch(#"\\?"username\\?"\s*:\s*\\?"([A-Za-z0-9._]+)"#, in: html) {
      authorHandle = "@\(username)"
    }
    let ogTitle = mediaRegexFirstMatch("<meta[^>]+property=\"og:title\"[^>]+content=\"([^\"]+)\"", in: html).map { mediaDecodeHTMLEntities($0) }
    let headers = ["Referer": "https://www.instagram.com/"]
    let videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: videoURL, headers: headers)], fileExtension: "mp4", qualityLabel: "No watermark")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: videoURL, headers: headers)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    return ResolvedMedia(
      title: mediaCleanTitle(ogTitle, fallback: authorHandle.map { "Instagram reel \($0)" } ?? "Instagram video"),
      author: authorHandle,
      thumbnailURL: nil,
      siteName: "Instagram",
      sourceURL: sourceURL,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Saves the reel and its audio."
    )
  }

  // MARK: Facebook

  private func resolveFacebook(_ url: URL) async throws -> ResolvedMedia {
    let target: URL
    if MediaSourceDetector.host(of: url).contains("fb.watch") {
      target = await MediaHTTP.expand(url)
    } else {
      target = url
    }
    guard var components = URLComponents(string: "https://www.facebook.com/plugins/video.php") else { throw MediaDownloadError.noMediaFound }
    components.queryItems = [
      URLQueryItem(name: "href", value: target.absoluteString),
      URLQueryItem(name: "show_text", value: "false")
    ]
    guard let embedURL = components.url else { throw MediaDownloadError.noMediaFound }
    let (data, _) = try await MediaHTTP.data(for: embedURL, headers: ["Accept": "text/html,application/xhtml+xml", "User-Agent": MediaHTTP.desktopUserAgent, "Referer": "https://www.facebook.com/"])
    guard let html = String(data: data, encoding: .utf8), !html.isEmpty else { throw MediaDownloadError.noMediaFound }
    let patterns = [
      #"\\?"browser_native_hd_url\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      #"\\?"browser_native_sd_url\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      #"\\?"playable_url_quality_hd\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      #"\\?"playable_url\\?"\s*:\s*\\?"((?:\\+/|[^"\\])+)\\?""#,
      "<meta[^>]+property=\"og:video\"[^>]+content=\"([^\"]+)\"",
      "<meta[^>]+property=\"og:video:secure_url\"[^>]+content=\"([^\"]+)\""
    ]
    var videoURL: URL?
    for pattern in patterns {
      if let match = mediaRegexFirstMatch(pattern, in: html) {
        let decoded = mediaDecodeJSONEscapes(mediaDecodeHTMLEntities(match)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: decoded), (url.scheme ?? "").hasPrefix("http") {
          videoURL = url
          break
        }
      }
    }
    guard let videoURL else { throw MediaDownloadError.noMediaFound }
    let titleMatch = mediaRegexFirstMatch("<title>([^<]+)</title>", in: html).map { mediaDecodeHTMLEntities($0) }
    let headers = ["Referer": "https://www.facebook.com/"]
    let videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: videoURL, headers: headers)], fileExtension: "mp4", qualityLabel: "No watermark")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: videoURL, headers: headers)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    return ResolvedMedia(
      title: mediaCleanTitle(titleMatch, fallback: "Facebook video"),
      author: nil,
      thumbnailURL: nil,
      siteName: "Facebook",
      sourceURL: target,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Saves the original video file."
    )
  }

  // MARK: Streamable

  private struct StreamableResponse: Decodable {
    let title: String?
    let thumbnail_url: String?
    let files: StreamableFiles?
  }

  private struct StreamableFiles: Decodable {
    let mp4: StreamableFile?
    let mp4Mobile: StreamableFile?

    private enum CodingKeys: String, CodingKey {
      case mp4, mp4Mobile = "mp4-mobile"
    }
  }

  private struct StreamableFile: Decodable {
    let url: String?
    let width: Int?
    let height: Int?
  }

  private func resolveStreamable(_ url: URL) async throws -> ResolvedMedia {
    let components = url.pathComponents.filter { $0 != "/" }
    let code = components.first(where: { $0 != "embed" && $0 != "e" }) ?? components.first
    guard let code, let apiURL = URL(string: "https://api.streamable.com/videos/\(code)") else {
      throw MediaDownloadError.noMediaFound
    }
    let response: StreamableResponse = try await MediaHTTP.json(StreamableResponse.self, from: apiURL)
    guard let raw = response.files?.mp4?.url ?? response.files?.mp4Mobile?.url else {
      throw MediaDownloadError.noMediaFound
    }
    var value = raw
    if value.hasPrefix("//") { value = "https:" + value }
    if value.hasPrefix("/") { value = "https://streamable.com" + value }
    guard let videoURL = URL(string: value) else { throw MediaDownloadError.noMediaFound }
    let videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: videoURL)], fileExtension: "mp4", qualityLabel: "No watermark")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: videoURL)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    return ResolvedMedia(
      title: mediaCleanTitle(response.title, fallback: "Streamable video"),
      author: nil,
      thumbnailURL: response.thumbnail_url.flatMap { URL(string: $0.hasPrefix("//") ? "https:" + $0 : $0) },
      siteName: "Streamable",
      sourceURL: url,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Saves the original video file."
    )
  }

  // MARK: Reddit

  private struct RedditDASHInfo {
    var videoURL: URL?
    var videoHeight: Int
    var audioURL: URL?
  }

  private struct DASHRepresentation {
    let mimeType: String
    let codecs: String
    let height: Int
    let bandwidth: Int
    let baseURL: String
  }

  private func resolveReddit(_ context: RedditVideoContext, url: URL?, fallbackTitle: String?) async throws -> ResolvedMedia {
    var videoPart: MediaPart?
    var audioPart: MediaPart?
    var quality = "Reddit video"
    let title = mediaCleanTitle(context.title ?? fallbackTitle, fallback: "Reddit video")

    if let dashURL = context.dashURL {
      if let info = try? await parseRedditDASH(dashURL) {
        if let v = info.videoURL {
          videoPart = MediaPart(url: v, alternateURL: context.fallbackURL)
          quality = info.videoHeight > 0 ? "\(info.videoHeight)p" : "Reddit video"
        }
        if let a = info.audioURL {
          audioPart = MediaPart(url: a, isAudioOnly: true)
        }
      }
    }
    if videoPart == nil {
      let videoID = redditVideoID(from: context.fallbackURL) ?? redditVideoID(from: context.dashURL) ?? redditVideoID(from: context.hlsURL) ?? redditVideoID(from: url)
      if let videoID, let dash = URL(string: "https://v.redd.it/\(videoID)/DASHPlaylist.mpd"), let info = try? await parseRedditDASH(dash) {
        if let v = info.videoURL {
          videoPart = MediaPart(url: v, alternateURL: context.fallbackURL)
          quality = info.videoHeight > 0 ? "\(info.videoHeight)p" : "Reddit video"
        }
        if let a = info.audioURL {
          audioPart = MediaPart(url: a, isAudioOnly: true)
        }
      }
    }
    if videoPart == nil, let fallback = context.fallbackURL {
      videoPart = MediaPart(url: fallback)
    }
    guard let videoPart else { throw MediaDownloadError.noMediaFound }
    let parts: [MediaPart] = audioPart.map { [videoPart, $0] } ?? [videoPart]
    let videoCandidate = MediaCandidate(kind: .video, parts: parts, fileExtension: "mp4", qualityLabel: quality)
    var audioCandidate: MediaCandidate?
    if let audioPart {
      audioCandidate = MediaCandidate(kind: .audio, parts: [audioPart], fileExtension: "m4a", qualityLabel: "Original audio")
    } else if context.hasAudio != false {
      audioCandidate = MediaCandidate(kind: .audio, parts: [videoPart], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    }
    return ResolvedMedia(
      title: title,
      author: nil,
      thumbnailURL: nil,
      siteName: "Reddit",
      sourceURL: url ?? videoPart.url,
      video: videoCandidate,
      audio: audioCandidate,
      note: "Downloads the Reddit-hosted video with its sound."
    )
  }

  private func resolveRedditURL(_ url: URL) async throws -> ResolvedMedia {
    let host = MediaSourceDetector.host(of: url)
    if host.hasSuffix("v.redd.it") || host.hasSuffix("redd.it") {
      let videoID = redditVideoID(from: url)
      guard let videoID, let dash = URL(string: "https://v.redd.it/\(videoID)/DASHPlaylist.mpd"), let info = try? await parseRedditDASH(dash), let videoURL = info.videoURL else {
        throw MediaDownloadError.noMediaFound
      }
      var videoPart = MediaPart(url: videoURL)
      var audioPart: MediaPart?
      if let a = info.audioURL { audioPart = MediaPart(url: a, isAudioOnly: true) }
      let parts: [MediaPart] = audioPart.map { [videoPart, $0] } ?? [videoPart]
      let videoCandidate = MediaCandidate(kind: .video, parts: parts, fileExtension: "mp4", qualityLabel: info.videoHeight > 0 ? "\(info.videoHeight)p" : "Reddit video")
      let audioCandidate = audioPart.map { MediaCandidate(kind: .audio, parts: [$0], fileExtension: "m4a", qualityLabel: "Original audio") }
        ?? MediaCandidate(kind: .audio, parts: [videoPart], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
      return ResolvedMedia(title: "Reddit video", author: nil, thumbnailURL: nil, siteName: "Reddit", sourceURL: url, video: videoCandidate, audio: audioCandidate, note: "Downloads the Reddit-hosted video with its sound.")
    }
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw MediaDownloadError.noMediaFound }
    components.host = "www.reddit.com"
    var path = components.path
    while path.hasSuffix("/") { path.removeLast() }
    if !path.hasSuffix(".json") { path += ".json" }
    components.path = path
    components.queryItems = [URLQueryItem(name: "raw_json", value: "1")]
    guard let jsonURL = components.url else { throw MediaDownloadError.noMediaFound }
    let (data, _) = try await MediaHTTP.data(for: jsonURL, headers: ["Accept": "application/json"])
    guard let object = try? JSONSerialization.jsonObject(with: data), let found = findRedditVideoInfo(in: object) else {
      throw MediaDownloadError.noMediaFound
    }
    let context = redditVideoContext(dict: found.video, title: found.title)
    return try await resolveReddit(context, url: url, fallbackTitle: found.title)
  }

  private func redditVideoID(from url: URL?) -> String? {
    guard let url else { return nil }
    let host = MediaSourceDetector.host(of: url)
    guard host.hasSuffix("v.redd.it") || host.hasSuffix("redd.it") else { return nil }
    return url.pathComponents.first(where: { $0 != "/" && !$0.isEmpty })
  }

  private func parseRedditDASH(_ dashURL: URL) async throws -> RedditDASHInfo? {
    let (data, _) = try await MediaHTTP.data(for: dashURL, headers: ["Accept": "application/dash+xml,application/xml,*/*"])
    guard let xml = String(data: data, encoding: .utf8), !xml.isEmpty else { return nil }
    let reps = parseDASHRepresentations(xml)
    guard !reps.isEmpty else { return nil }
    let audioRep = reps.filter { $0.mimeType.lowercased().contains("audio") }.max { $0.bandwidth < $1.bandwidth }
    let videoReps = reps.filter { $0.mimeType.lowercased().contains("video") }
    let avcReps = videoReps.filter { $0.codecs.lowercased().contains("avc1") }
    let pool = avcReps.isEmpty ? videoReps : avcReps
    let capped = pool.filter { $0.height > 0 && $0.height <= 1080 }
    let videoRep = (capped.isEmpty ? pool : capped).max { a, b in
      if a.height != b.height { return a.height < b.height }
      return a.bandwidth < b.bandwidth
    }
    guard let videoRep else { return nil }
    let videoURL = URL(string: videoRep.baseURL, relativeTo: dashURL)?.absoluteURL
    let audioURL = audioRep.flatMap { URL(string: $0.baseURL, relativeTo: dashURL)?.absoluteURL }
    return RedditDASHInfo(videoURL: videoURL, videoHeight: videoRep.height, audioURL: audioURL)
  }

  private func parseDASHRepresentations(_ xml: String) -> [DASHRepresentation] {
    guard let regex = try? NSRegularExpression(pattern: "<Representation\\b([^>]*)>(.*?)</Representation>", options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
    let ns = xml as NSString
    var results: [DASHRepresentation] = []
    for match in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
      guard match.numberOfRanges > 2 else { continue }
      let attrs = ns.substring(with: match.range(at: 1))
      let inner = ns.substring(with: match.range(at: 2))
      guard let base = mediaRegexFirstMatch("<BaseURL>(.*?)</BaseURL>", in: inner)?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty else { continue }
      let mime = mediaRegexAttribute("mimeType", in: attrs) ?? ""
      let codecs = mediaRegexAttribute("codecs", in: attrs) ?? ""
      let height = Int(mediaRegexAttribute("height", in: attrs) ?? "") ?? 0
      let bandwidth = Int(mediaRegexAttribute("bandwidth", in: attrs) ?? "") ?? 0
      results.append(DASHRepresentation(mimeType: mime, codecs: codecs, height: height, bandwidth: bandwidth, baseURL: base))
    }
    return results
  }

  private func findRedditVideoInfo(in value: Any) -> (video: [String: Any], title: String?)? {
    if let dict = value as? [String: Any] {
      for key in ["media", "secure_media"] {
        if let media = dict[key] as? [String: Any], let video = media["reddit_video"] as? [String: Any],
           video["fallback_url"] != nil || video["dash_url"] != nil || video["hls_url"] != nil {
          return (video, dict["title"] as? String)
        }
      }
      if let preview = dict["preview"] as? [String: Any], let video = preview["reddit_video_preview"] as? [String: Any],
         video["fallback_url"] != nil || video["dash_url"] != nil || video["hls_url"] != nil {
        return (video, dict["title"] as? String)
      }
      for (_, child) in dict {
        if let found = findRedditVideoInfo(in: child) { return found }
      }
    } else if let array = value as? [Any] {
      for child in array {
        if let found = findRedditVideoInfo(in: child) { return found }
      }
    }
    return nil
  }

  private func redditVideoContext(dict: [String: Any], title: String?) -> RedditVideoContext {
    RedditVideoContext(
      dashURL: (dict["dash_url"] as? String).flatMap(URL.init(string:)),
      fallbackURL: (dict["fallback_url"] as? String).flatMap(URL.init(string:)),
      hlsURL: (dict["hls_url"] as? String).flatMap(URL.init(string:)),
      hasAudio: dict["has_audio"] as? Bool,
      title: title
    )
  }

  // MARK: Direct links

  private func resolveDirectVideo(_ url: URL) async throws -> ResolvedMedia {
    let ext = url.pathExtension.lowercased()
    let fileExt = ["mp4", "mov", "m4v"].contains(ext) ? ext : "mp4"
    let title = mediaCleanTitle(url.deletingPathExtension().lastPathComponent.removingPercentEncoding, fallback: "Video")
    let videoCandidate = MediaCandidate(kind: .video, parts: [MediaPart(url: url)], fileExtension: fileExt, qualityLabel: "Original file")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: url)], fileExtension: "m4a", qualityLabel: "Original audio", requiresAudioExtraction: true)
    return ResolvedMedia(title: title, author: nil, thumbnailURL: nil, siteName: url.host ?? "Link", sourceURL: url, video: videoCandidate, audio: audioCandidate, note: "Saves the video file as-is, or pulls out its audio.")
  }

  private func resolveDirectAudio(_ url: URL) async throws -> ResolvedMedia {
    let ext = url.pathExtension.lowercased()
    let title = mediaCleanTitle(url.deletingPathExtension().lastPathComponent.removingPercentEncoding, fallback: "Audio")
    let audioCandidate = MediaCandidate(kind: .audio, parts: [MediaPart(url: url)], fileExtension: ext.isEmpty ? "m4a" : ext, qualityLabel: "Original audio")
    return ResolvedMedia(title: title, author: nil, thumbnailURL: nil, siteName: url.host ?? "Link", sourceURL: url, video: nil, audio: audioCandidate, note: "Saves the audio file.")
  }

  private func resolveDirectUnknown(_ url: URL) async throws -> ResolvedMedia {
    var req = MediaHTTP.request(url, method: "HEAD")
    req.timeoutInterval = 12
    let response: URLResponse?
    do {
      response = try await MediaHTTP.session.data(for: req).1
    } catch {
      throw MediaDownloadError.unsupportedSite
    }
    if let finalURL = response?.url, finalURL != url, MediaSourceDetector.source(for: finalURL) != .unsupported {
      return try await resolve(MediaDownloadRequest(url: finalURL, title: nil, redditVideo: nil))
    }
    let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
    if mime.hasPrefix("video/") { return try await resolveDirectVideo(url) }
    if mime.hasPrefix("audio/") { return try await resolveDirectAudio(url) }
    throw MediaDownloadError.unsupportedSite
  }
}

// MARK: - Regex / HTML helpers

private func mediaRegexFirstMatch(_ pattern: String, in text: String) -> String? {
  guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }
  let ns = text as NSString
  guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), match.numberOfRanges > 1 else { return nil }
  let range = match.range(at: 1)
  guard range.location != NSNotFound else { return nil }
  return ns.substring(with: range)
}

private func mediaRegexAttribute(_ name: String, in text: String) -> String? {
  mediaRegexFirstMatch("\(name)=\"([^\"]*)\"", in: text)
}

private func mediaDecodeJSONEscapes(_ raw: String) -> String {
  var value = raw
  for _ in 0..<4 {
    let before = value
    value = value
      .replacingOccurrences(of: "\\/", with: "/")
      .replacingOccurrences(of: "\\\"", with: "\"")
      .replacingOccurrences(of: "\\\\u", with: "\\u")
    if value == before { break }
  }
  if let regex = try? NSRegularExpression(pattern: "\\\\u([0-9a-fA-F]{4})") {
    let ns = value as NSString
    let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length)).reversed()
    for match in matches {
      guard match.numberOfRanges > 1 else { continue }
      let hex = ns.substring(with: match.range(at: 1))
      guard let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) else { continue }
      let replacement = String(Character(scalar))
      if let range = Range(match.range, in: value) {
        value.replaceSubrange(range, with: replacement)
      }
    }
  }
  return value
}

private func mediaDecodeHTMLEntities(_ text: String) -> String {
  text
    .replacingOccurrences(of: "&amp;", with: "&")
    .replacingOccurrences(of: "&quot;", with: "\"")
    .replacingOccurrences(of: "&#39;", with: "'")
    .replacingOccurrences(of: "&lt;", with: "<")
    .replacingOccurrences(of: "&gt;", with: ">")
    .escape
}

private func mediaCleanTitle(_ raw: String?, fallback: String) -> String {
  let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  if trimmed.isEmpty { return fallback }
  return trimmed
}

private func mediaSanitizeFileName(_ raw: String) -> String {
  let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
  var cleaned = raw.components(separatedBy: forbidden).joined(separator: " ")
  while cleaned.contains("  ") { cleaned = cleaned.replacingOccurrences(of: "  ", with: " ") }
  cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
  if cleaned.isEmpty { cleaned = "Winston download" }
  if cleaned.count > 80 { cleaned = String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces) }
  return cleaned
}

// MARK: - AVFoundation processing (mux / audio extraction)

enum MediaProcessor {
  static func mux(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
    let videoAsset = AVURLAsset(url: videoURL)
    let audioAsset = AVURLAsset(url: audioURL)
    let composition = AVMutableComposition()
    let vTracks = try await videoAsset.loadTracks(withMediaType: .video)
    guard let sourceVideo = vTracks.first else {
      throw MediaDownloadError.failed("The downloaded video had no picture.")
    }
    guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
      throw MediaDownloadError.failed("Couldn't prepare the video.")
    }
    let vDuration = try await videoAsset.load(.duration)
    try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: vDuration), of: sourceVideo, at: .zero)
    if let transform = try? await sourceVideo.load(.preferredTransform) {
      compVideo.preferredTransform = transform
    }
    let aTracks = try await audioAsset.loadTracks(withMediaType: .audio)
    if let sourceAudio = aTracks.first, let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
      let aDuration = try await audioAsset.load(.duration)
      let duration = CMTimeCompare(vDuration, aDuration) <= 0 ? vDuration : aDuration
      try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sourceAudio, at: .zero)
    }
    try await export(composition, to: outputURL, presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality], fileType: .mp4)
  }

  static func extractAudio(from videoURL: URL, to outputURL: URL) async throws {
    let asset = AVURLAsset(url: videoURL)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    guard !audioTracks.isEmpty else {
      throw MediaDownloadError.failed("This video has no audio track.")
    }
    try await export(asset, to: outputURL, presets: [AVAssetExportPresetAppleM4A], fileType: .m4a)
  }

  private static func export(_ asset: AVAsset, to outputURL: URL, presets: [String], fileType: AVFileType) async throws {
    var lastError: Error?
    for preset in presets {
      if FileManager.default.fileExists(atPath: outputURL.path) {
        try? FileManager.default.removeItem(at: outputURL)
      }
      guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
      session.outputURL = outputURL
      session.outputFileType = fileType
      session.shouldOptimizeForNetworkUse = true
      let error: Error? = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
        session.exportAsynchronously {
          if session.status == .completed {
            continuation.resume(returning: nil)
          } else {
            continuation.resume(returning: session.error ?? MediaDownloadError.failed("Couldn't process the media file."))
          }
        }
      }
      if error == nil { return }
      lastError = error
    }
    throw lastError ?? MediaDownloadError.failed("Couldn't process the media file.")
  }
}



// MARK: - Reddit post download candidates

extension Post {
  func mediaDownloadRequest() -> MediaDownloadRequest? {
    guard let data = data else { return nil }
    return MediaDownloadRequestBuilder.request(for: data)
  }
}

enum MediaDownloadRequestBuilder {
  static func request(for data: PostData) -> MediaDownloadRequest? {
    if let context = redditVideoContext(from: data) {
      return MediaDownloadRequest(url: nil, title: data.title, redditVideo: context)
    }
    if let crosspost = data.crosspost_parent_list?.first, let crossRequest = request(for: crosspost) {
      return MediaDownloadRequest(url: crossRequest.url, title: data.title.isEmpty ? crossRequest.title : data.title, redditVideo: crossRequest.redditVideo)
    }
    if let url = URL(string: data.url), MediaSourceDetector.isSupported(url) {
      return MediaDownloadRequest(url: url, title: data.title)
    }
    if let previewURL = data.preview?.images?.first?.source?.url.flatMap({ URL(string: $0) }), MediaSourceDetector.isSupported(previewURL) {
      return MediaDownloadRequest(url: previewURL, title: data.title)
    }
    return nil
  }

  static func redditVideoContext(from data: PostData) -> RedditVideoContext? {
    let video = data.media?.reddit_video ?? data.secure_media?.reddit_video
    if let video, video.dash_url != nil || video.fallback_url != nil || video.hls_url != nil {
      return RedditVideoContext(
        dashURL: video.dash_url.flatMap(URL.init(string:)),
        fallbackURL: video.fallback_url.flatMap(URL.init(string:)),
        hlsURL: video.hls_url.flatMap(URL.init(string:)),
        hasAudio: video.has_audio,
        title: data.title
      )
    }
    if let preview = data.preview?.reddit_video_preview, preview.dash_url != nil || preview.fallback_url != nil || preview.hls_url != nil {
      return RedditVideoContext(
        dashURL: preview.dash_url.flatMap(URL.init(string:)),
        fallbackURL: preview.fallback_url.flatMap(URL.init(string:)),
        hlsURL: preview.hls_url.flatMap(URL.init(string:)),
        hasAudio: nil,
        title: data.title
      )
    }
    return nil
  }
}
