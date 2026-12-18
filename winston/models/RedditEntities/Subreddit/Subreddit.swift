//
//  SubredditData.swift
//  winston
//
//  Created by Igor Marcossi on 26/06/23.
//

import Foundation
import CoreData
import Defaults
import SwiftUI
import SwiftData


typealias Subreddit = GenericRedditEntity<SubredditData, AnyHashable>

extension Subreddit {
  static var prefix = "t5"
  var selfPrefix: String { Self.prefix }
  
  convenience init(data: T) {
    self.init(data: data, typePrefix: "\(Subreddit.prefix)_")
  }
  
  convenience init(id: String) {
    self.init(id: id, typePrefix: "\(Subreddit.prefix)_")
  }
  
  convenience init(entity: CachedSub) {
    self.init(id: entity.uuid ?? UUID().uuidString, typePrefix: "\(Subreddit.prefix)_")
    self.data = SubredditData(entity: entity)
  }
  
  var isFeed: Bool { feedsAndSuch.contains(self.id) }
    
  /// Add a subreddit to the local like list
  /// This is a seperate list from reddits liked intenden for usage with subreddits a user wants to favorite but not subscribe to
  /// returns true if added to favorites and false if removed
  func localFavoriteToggle() -> Bool {
    var likedButNotSubbed = Defaults[.likedButNotSubbed]
    // If the user is not subscribed
    
    // If its already in liked remove it
    if likedButNotSubbed.contains(self) {
      likedButNotSubbed = likedButNotSubbed.filter{ $0.id != self.id }
      return false
    } else { // Else add it
      Defaults[.likedButNotSubbed].append(self)
      return true
    }
  }
  
  func favoriteToggle(entity: CachedSub? = nil) {
    if let entity = entity, let name = data?.display_name {
      let favoritedStatus = entity.user_has_favorited
      if let context = entity.managedObjectContext {
        entity.user_has_favorited = !favoritedStatus
        withAnimation {
          self.data?.user_has_favorited = !favoritedStatus
          try? context.save()
        }
        
        Task {
          let result = await RedditAPI.shared.favorite(!favoritedStatus, subName: name)
          if !result {
            entity.user_has_favorited = favoritedStatus
            withAnimation {
              self.data?.user_has_favorited = favoritedStatus
              try? context.save()
            }
          }
        }
      }
    }
  }
  
  func subscribeToggle(optimistic: Bool = false, _ cb: (()->())? = nil) {
    guard let currentCredentialID = RedditCredentialsManager.shared.selectedCredential?.id else { return }
    
    let context = PersistenceController.shared.container.viewContext
    
    if let data = data {
      @Sendable func doToggle() {
        let fetchRequest = NSFetchRequest<CachedSub>(entityName: "CachedSub")
        fetchRequest.predicate = NSPredicate(format: "winstonCredentialID == %@", currentCredentialID as CVarArg)
        guard let results = (context.performAndWait { return try? context.fetch(fetchRequest) }) else { return }
        let foundSub = context.performAndWait { results.first(where: { $0.name == self.data?.name }) }
        
        withAnimation {
          self.data?.user_is_subscriber?.toggle()
        }
        if let foundSub = foundSub { // when unsubscribe
          context.delete(foundSub)
        } else if let newData = self.data {
          context.performAndWait {
            _ = CachedSub(data: newData, context: context, credentialID: currentCredentialID)
          }
        }
      }
      
      //      let likedButNotSubbed = Defaults[.likedButNotSubbed]
      if optimistic {
        doToggle()
        context.performAndWait {
          withAnimation {
            try? context.save()
          }
        }
      }
      Task(priority: .background) {
        let result = await RedditAPI.shared.subscribe((self.data?.user_is_subscriber ?? false) ? (optimistic ? .sub : .unsub) : (optimistic ? .unsub : .sub), subFullname: data.name)
        context.performAndWait {
          if (result && !optimistic) || (!result && optimistic) {
            doToggle()
          }
          context.performAndWait {
            withAnimation {
              try? context.save()
            }
          }
          cb?()
        }
      }
    }
  }
  
  func refreshSubreddit() async {
    if let data = (await RedditAPI.shared.fetchSub(data?.display_name ?? id))?.data, id != savedKeyword {
      await MainActor.run {
        withAnimation {
          self.data = data
        }
      }
    }
  }
  
  static func fetchAndCacheFlairsFrom(_ subID: String) async {
    if let flairs = await RedditAPI.shared.getFlairs(subID) {
      let context = PersistenceController.shared.container.viewContext
      let fetchRequest = NSFetchRequest<CachedFilter>(entityName: "CachedFilter")
      fetchRequest.predicate = NSPredicate(format: "subID == %@", subID)
      
      let existentFlairs = await context.perform { try? context.fetch(fetchRequest) } ?? []
      
      flairs.forEach { flair in
        context.performAndWait {
          if let foundFlair = existentFlairs.first(where: { $0.text == flair.text }) {
            foundFlair.update(flair)
            return
          }
          
          _ = CachedFilter(context: context, subID: subID, flair)
        }
      }
      
      await context.perform {
        try? context.save()
      }
    }
  }
  
  func fetchAndCacheFlairs() async {
    await Self.fetchAndCacheFlairsFrom(self.data?.display_name ?? self.id)
  }
  
  func fetchRules() async -> RedditAPI.FetchSubRulesResponse? {
    if let data = await RedditAPI.shared.fetchSubRules(data?.display_name ?? id) {
      return data
    }
    return nil
  }
  
  func cacheFlairsFromPosts(_ entities: [RedditEntityType]) {
    let context = PersistenceController.shared.container.viewContext
    let bgContext = PersistenceController.shared.primaryBGContext
    
    let fetchRequest = CachedFilter.fetchRequest()
    fetchRequest.predicate = NSPredicate(format: "subID == %@", self.id)
    
    if let existentFilters = bgContext.performAndWait({ try? bgContext.fetch(fetchRequest) }) {
      entities.forEach { entity in
        if case .post(let post) = entity, let postData = post.data, let flairText = postData.link_flair_text {
          guard !bgContext.performAndWait({(existentFilters.contains { $0.text == flairText })}) else { return }
          context.performAndWait {
            let newFilter = CachedFilter(context: context)
            newFilter.subID = self.id
            newFilter.type = .modFlair
            newFilter.text = flairText
            newFilter.textColor = postData.link_flair_text_color
            newFilter.bgColor = postData.link_flair_background_color
          }
        }
      }
      context.performAndWait { try? context.save() }
    }
  }
  
  func fetchPosts(sort: SubListingSortOption = .best, after: String? = nil, searchText: String? = nil, contentWidth: CGFloat = .screenW, flair: String? = nil) async -> ([RedditEntityType]?, String?)? {
    let response = flair == nil && searchText == nil
    ? await RedditAPI.shared.fetchSubPosts(data?.url ?? (id == "home" ? "" : id), sort: sort, after: after)
    : await RedditAPI.shared.searchInSubreddit(data?.url ?? (id == "home" ? nil : id), RedditAPI.AdvancedPostsSearch(after: after, subreddit: data?.url ?? (id == "home" ? "" : id), flairs: flair == nil ? nil : [flair!], searchQuery: searchText, sortOption: sort))
    if let response, let data = response.0 {
      var isMixed = false
      let datas = data.compactMap {
        if case .second(_) = $0.data {
          isMixed = true
        }
        return $0.data
      }
      var entities = [RedditEntityType]()
      if isMixed {
        entities = datas.compactMap {
          return switch $0 {
          case .first(let postData):
              .post(.init(data: postData, contentWidth: contentWidth))
          case .second(let commentData):
              .comment(.init(data: commentData))
          }
        }
      } else {
        entities = Post.initMultiple(datas: data.compactMap {
          if case .first(let postData) = $0.data {
            return postData
          }
          return nil
        }, sub: self, contentWidth: contentWidth).map { .post($0) }
      }
      
      Task { [entities] in cacheFlairsFromPosts(entities) }
      return (entities, response.1)
    }
    return nil
  }
  
//  func fetchPinnedPosts() async -> [Post]? {
//    if let response = await RedditAPI.shared.fetchSubPosts(data?.url ?? (id == "home" ? "" : id), limit: 10, sort: .best, after: nil, searchText: nil, flair: nil), let data = response.0 {
//      return Post.initMultiple(datas: data.compactMap { $0.data?.stickied == true ? $0.data : nil }, sub: self, contentWidth: .screenW)
//    }
//    return nil
//  }
  
  func fetchSavedMixedMedia(after: String? = nil, searchText: String? = nil, contentWidth: CGFloat = .screenW) async -> [Either<Post, Comment>]? {
    // saved feed is a mix of posts and comments - logic needs to be handled separately
    if let savedMediaData = await RedditAPI.shared.fetchSavedPosts(savedKeyword, after: after, searchText: searchText) {
      await MainActor.run {
        self.loading = false
      }
      
      var comments: [Comment] = []
      
      let selectedTheme = InMemoryTheme.shared.currentTheme
      
      let returnData: [Either<Post, Comment>]? = savedMediaData.map {
        switch $0 {
        case .first(let postData):
          return .first(Post(data: postData, sub: self))
        case .second(let commentData):
          let comment = Comment(data: commentData)
          comments.append(comment)
          return .second(comment)
        }
      }
      
      Task(priority: .background) { [comments] in
        _ = await RedditAPI.shared.updateCommentsWithAvatar(comments: comments, avatarSize: selectedTheme.comments.theme.badge.avatar.size)
      }
      
      return returnData
    }
    return nil
  }
  
  func resetFlairs() {
    let context = PersistenceController.shared.container.newBackgroundContext()
    
    let fetchRequest = NSFetchRequest<NSFetchRequestResult>(entityName: "CachedFilter")
    fetchRequest.predicate = NSPredicate(format: "subID == %@ && type == 'flair'", self.id)
    
    let deleteRequest = NSBatchDeleteRequest(fetchRequest: fetchRequest)
    deleteRequest.resultType = .resultTypeObjectIDs
    
    do {
      // Perform the batch delete
      try context.performAndWait {
        let batchDelete = try context.execute(deleteRequest) as? NSBatchDeleteResult
        
        guard let deleteResult = batchDelete?.result as? [NSManagedObjectID] else { return }
        let deletedObjects: [AnyHashable: Any] = [ NSDeletedObjectsKey: deleteResult ]
        
        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: deletedObjects, into: [context])
      }
    } catch {
      print("Error resetting flairs for \(self.id)")
    }
  }
}

struct CommentContributionSettings: Codable, Hashable {
  let allowed_media_types: [String]?
}

struct SubListingSort: Codable, Identifiable {
  var icon: String
  var value: String
  var id: String {
    value
  }
}

let ablocaq = Array(SubListingSortOption.TopListingSortOption.allCases)[0].valueWithParent

enum SubListingSortOption: Sorting {
  case best, hot, new, controversial, top(TopListingSortOption)
  
  var meta: SortingOption {
    switch self {
    case .best: SortingOption(icon: "trophy", label: "Best", apiValue: "best")
    case .controversial: SortingOption(icon: "figure.fencing", label: "Controversial", apiValue: "controversial")
    case .hot: SortingOption(icon: "flame", label: "Hot", apiValue: "hot")
    case .new: SortingOption(icon: "newspaper", label: "New", apiValue: "new")
    case .top(let subOption): SortingOption(icon: subOption.meta.icon, label: "Top", apiValue: "top/\(subOption.meta.apiValue)", children: Array(TopListingSortOption.allCases))
    }
  }
  
  enum TopListingSortOption: String, Sorting, CaseIterable {
    case hour, day, week, month, year, all

    var valueWithParent: (any Sorting)? {
      SubListingSortOption.top(self)
    }
    
    var meta: SortingOption {
      switch self {
      case .hour: SortingOption(icon: "clock", label: "Hour", apiValue: "hour")
      case .day: SortingOption(icon: "sun.max", label: "Day", apiValue: "day")
      case .week: SortingOption(icon: "clock.arrow.2.circlepath", label: "Week", apiValue: "week")
      case .month: SortingOption(icon: "calendar", label: "Month", apiValue: "month")
      case .year: SortingOption(icon: "globe.americas.fill", label: "Year", apiValue: "year")
      case .all: SortingOption(icon: "arrow.up.circle.badge.clock", label: "All", apiValue: "all")
      }
    }
  }
}

extension SubListingSortOption: CaseIterable {
  static var allCases: [SubListingSortOption] {
    return [.best, .hot, .new, .controversial, .top(.all)]
  }
}

@MainActor
final class SubredditBlocker {
  static let shared = SubredditBlocker()
  
  struct Metadata: Sendable {
    let name: String
    let displayName: String
    let title: String
    let publicDescription: String
    let description: String
    
    init(data: SubredditData) {
      self.name = data.name
      self.displayName = data.display_name ?? ""
      self.title = data.title ?? ""
      self.publicDescription = data.public_description
      self.description = data.description ?? ""
    }
    
    var searchableText: String {
      [name, displayName, title, publicDescription, description].joined(separator: "\n")
    }
  }
  
  private struct CacheEntry {
    let metadata: Metadata?
    let date: Date
  }
  
  private var cache: [String: CacheEntry] = [:]
  private var inFlight: [String: Task<Metadata?, Never>] = [:]
  private let metadataLifetime: TimeInterval = 6 * 60 * 60
  private let failureLifetime: TimeInterval = 5 * 60
  private let maximumCacheSize = 750
  private let maximumConcurrentLookups = 6
  
  nonisolated static func canonicalName(_ raw: String) -> String {
    var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = name.lowercased()
    if lower.hasPrefix("/r/") {
      name = String(name.dropFirst(3))
    } else if lower.hasPrefix("r/") {
      name = String(name.dropFirst(2))
    }
    while name.hasSuffix("/") { name.removeLast() }
    return name
  }
  
  nonisolated static func normalized(_ value: String) -> String {
    value
      .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      .lowercased()
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  
  nonisolated static func phrase(_ raw: String) -> String {
    normalized(raw)
      .split(whereSeparator: { $0.isWhitespace })
      .joined(separator: " ")
  }
  
  nonisolated static func containsExactPhrase(_ text: String, phrase rawPhrase: String) -> Bool {
    let needle = phrase(rawPhrase)
    guard !needle.isEmpty else { return false }
    let haystack = normalized(text)
    var searchStart = haystack.startIndex
    while searchStart < haystack.endIndex, let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
      let beforeOK: Bool = {
        guard range.lowerBound != haystack.startIndex else { return true }
        let previous = haystack[haystack.index(before: range.lowerBound)]
        return !previous.isLetter && !previous.isNumber
      }()
      let afterOK: Bool = {
        guard range.upperBound != haystack.endIndex else { return true }
        let next = haystack[range.upperBound]
        return !next.isLetter && !next.isNumber
      }()
      if beforeOK && afterOK { return true }
      searchStart = haystack.index(after: range.lowerBound)
    }
    return false
  }
  
  nonisolated static func matchesAnyExactPhrase(_ fields: [String], _ keywords: [String]) -> Bool {
    guard !keywords.isEmpty else { return false }
    return keywords.contains { keyword in
      fields.contains { containsExactPhrase($0, phrase: keyword) }
    }
  }
  
  nonisolated static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
    normalized(canonicalName(lhs)) == normalized(canonicalName(rhs))
  }
  
  nonisolated static func isValidSubredditName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 64 else { return false }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
    return name.unicodeScalars.allSatisfy { allowed.contains($0) }
  }
  
  nonisolated static func isExactlyFiltered(_ rawName: String) -> Bool {
    let name = normalized(canonicalName(rawName))
    return Defaults[.filteredSubreddits].contains {
      normalized(canonicalName($0)) == name
    }
  }
  
  nonisolated static func activeKeywords() -> [String] {
    var seen = Set<String>()
    return Defaults[.filteredSubredditKeywords].compactMap { raw in
      let keyword = phrase(raw)
      guard !keyword.isEmpty, seen.insert(keyword).inserted else { return nil }
      return keyword
    }
  }
  
  nonisolated static func isImmediatelyBlocked(_ rawName: String) -> Bool {
    if isExactlyFiltered(rawName) { return true }
    let name = canonicalName(rawName)
    return activeKeywords().contains { containsExactPhrase(name, phrase: $0) }
  }
  
  private nonisolated static func matchesSubreddit(_ data: SubredditData, _ keywords: [String]) -> Bool {
    matchesAnyExactPhrase([
      data.display_name ?? "",
      data.display_name_prefixed ?? "",
      data.title ?? "",
      data.public_description,
      data.description ?? ""
    ], keywords)
  }
  
  private nonisolated static func matchesPost(_ data: PostData, _ keywords: [String]) -> Bool {
    matchesAnyExactPhrase([
      data.subreddit,
      data.subreddit_name_prefixed,
      data.title,
      data.selftext ?? ""
    ], keywords)
  }
  
  private static func matches(_ metadata: Metadata, _ keywords: [String]) -> Bool {
    matchesAnyExactPhrase([metadata.searchableText], keywords)
  }
  
  func filter(_ entities: [RedditEntityType]) async -> [RedditEntityType] {
    let keywords = Self.activeKeywords()
    var staged: [(entity: RedditEntityType, subredditToLookUp: String?)] = []
    staged.reserveCapacity(entities.count)
    
    for entity in entities {
      switch entity {
      case .post(let post):
        guard let data = post.data else {
          staged.append((entity, nil))
          continue
        }
        let subName = data.subreddit
        if Self.isExactlyFiltered(subName) { continue }
        if Self.matchesPost(data, keywords) { continue }
        if keywords.isEmpty {
          staged.append((entity, nil))
        } else {
          let canonical = Self.canonicalName(subName)
          staged.append((entity, Self.isValidSubredditName(canonical) ? canonical : nil))
        }
      case .subreddit(let sub):
        guard let data = sub.data else {
          staged.append((entity, nil))
          continue
        }
        let subName = data.display_name ?? sub.id
        if Self.isExactlyFiltered(subName) { continue }
        if Self.matchesSubreddit(data, keywords) { continue }
        if keywords.isEmpty {
          staged.append((entity, nil))
        } else {
          let canonical = Self.canonicalName(subName)
          staged.append((entity, Self.isValidSubredditName(canonical) ? canonical : nil))
        }
      default:
        staged.append((entity, nil))
      }
    }
    
    guard !keywords.isEmpty else { return staged.map { $0.entity } }
    
    let names = Set(staged.compactMap { $0.subredditToLookUp })
    let metadata = await subredditMetadata(for: names)
    
    return staged.compactMap { item in
      guard let subName = item.subredditToLookUp else { return item.entity }
      if let metadata = metadata[subName], Self.matches(metadata, keywords) { return nil }
      return item.entity
    }
  }
  
  func matching(_ entities: [RedditEntityType], keyword rawKeyword: String) async -> [RedditEntityType] {
    let keyword = Self.phrase(rawKeyword)
    guard !keyword.isEmpty else { return [] }
    let keywords = [keyword]
    var matched: [RedditEntityType] = []
    var needsMetadata: [(entity: RedditEntityType, subName: String)] = []
    
    for entity in entities {
      switch entity {
      case .post(let post):
        guard let data = post.data else { continue }
        if Self.matchesPost(data, keywords) {
          matched.append(entity)
        } else {
          let canonical = Self.canonicalName(data.subreddit)
          if Self.isValidSubredditName(canonical) {
            needsMetadata.append((entity, canonical))
          }
        }
      case .subreddit(let sub):
        guard let data = sub.data else { continue }
        let subName = data.display_name ?? sub.id
        if Self.matchesSubreddit(data, keywords) {
          matched.append(entity)
        } else {
          let canonical = Self.canonicalName(subName)
          if Self.isValidSubredditName(canonical) {
            needsMetadata.append((entity, canonical))
          }
        }
      default:
        break
      }
    }
    
    let names = Set(needsMetadata.map { $0.subName })
    let metadata = await subredditMetadata(for: names)
    
    for item in needsMetadata {
      if let metadata = metadata[item.subName], Self.matches(metadata, keywords) {
        matched.append(item.entity)
      }
    }
    return matched
  }
  
  func matchingSubreddits(for rawKeyword: String) async -> [Subreddit] {
    let keyword = Self.phrase(rawKeyword)
    guard !keyword.isEmpty else { return [] }
    
    var names = Set<String>()
    let canonical = Self.canonicalName(rawKeyword)
    if Self.isValidSubredditName(canonical) {
      names.insert(canonical)
    }
    if let found = await RedditAPI.shared.searchSubreddits(keyword) {
      for data in found {
        if let name = data.display_name, Self.isValidSubredditName(name) {
          names.insert(name)
        }
      }
    }
    guard !names.isEmpty else { return [] }
    
    let nameList = Array(names)
    var matched: [Subreddit] = []
    for batchStart in stride(from: 0, to: nameList.count, by: maximumConcurrentLookups) {
      let batch = Array(nameList[batchStart..<min(batchStart + maximumConcurrentLookups, nameList.count)])
      await withTaskGroup(of: (String, SubredditData?).self) { group in
        for name in batch {
          group.addTask {
            (name, (await RedditAPI.shared.fetchSub(name))?.data)
          }
        }
        for await (name, data) in group {
          guard let data = data else { continue }
          let displayName = data.display_name ?? name
          guard Self.isValidSubredditName(Self.canonicalName(displayName)) else { continue }
          if Self.matchesSubreddit(data, [keyword]) {
            matched.append(Subreddit(data: data))
          }
        }
      }
    }
    return matched.sorted { lhs, rhs in
      (lhs.data?.display_name ?? lhs.id).lowercased() < (rhs.data?.display_name ?? rhs.id).lowercased()
    }
  }
  
  func matchingPosts(keyword rawKeyword: String, after: String? = nil, sortOption: SubListingSortOption = .new, contentWidth: CGFloat = .screenW) async -> ([RedditEntityType]?, String?)? {
    let keyword = Self.phrase(rawKeyword)
    guard !keyword.isEmpty else { return nil }
    let limit = Defaults[.SubredditFeedDefSettings].chunkLoadSize
    let advanced = RedditAPI.AdvancedPostsSearch(after: after, subreddit: "", flairs: nil, searchQuery: keyword, restrictSr: "false", sortOption: sortOption, limit: limit)
    guard let response = await RedditAPI.shared.searchInSubreddit(nil, advanced), let children = response.0 else { return nil }
    let datas = children.compactMap { child -> PostData? in
      if case .first(let postData) = child.data {
        return postData
      }
      return nil
    }
    let posts = Post.initMultiple(datas: datas, sub: nil, contentWidth: contentWidth)
    let entities: [RedditEntityType] = posts.map { .post($0) }
    let matched = await matching(entities, keyword: keyword)
    return (matched, response.1)
  }
  
  private func subredditMetadata(for rawNames: Set<String>) async -> [String: Metadata] {
    let now = Date()
    var result: [String: Metadata] = [:]
    var needed: [String] = []
    
    for name in rawNames {
      let key = Self.normalized(name)
      if let entry = cache[key] {
        let lifetime = entry.metadata == nil ? failureLifetime : metadataLifetime
        if now.timeIntervalSince(entry.date) < lifetime {
          if let metadata = entry.metadata { result[name] = metadata }
          continue
        }
      }
      needed.append(name)
    }
    
    for batchStart in stride(from: 0, to: needed.count, by: maximumConcurrentLookups) {
      let batchEnd = min(batchStart + maximumConcurrentLookups, needed.count)
      let batch = Array(needed[batchStart..<batchEnd])
      await withTaskGroup(of: (String, Metadata?).self) { group in
        for name in batch {
          group.addTask {
            (name, await self.loadMetadata(for: name))
          }
        }
        for await (name, metadata) in group {
          if let metadata = metadata { result[name] = metadata }
        }
      }
    }
    
    return result
  }
  
  private func loadMetadata(for rawName: String) async -> Metadata? {
    let name = Self.canonicalName(rawName)
    guard Self.isValidSubredditName(name) else { return nil }
    let key = Self.normalized(name)
    
    if let entry = cache[key] {
      let lifetime = entry.metadata == nil ? failureLifetime : metadataLifetime
      if Date().timeIntervalSince(entry.date) < lifetime { return entry.metadata }
    }
    
    if let task = inFlight[key] { return await task.value }
    
    let task = Task<Metadata?, Never> {
      guard let data = (await RedditAPI.shared.fetchSub(name))?.data else { return nil }
      return Metadata(data: data)
    }
    inFlight[key] = task
    
    let metadata = await task.value
    inFlight[key] = nil
    cache[key] = CacheEntry(metadata: metadata, date: Date())
    trimCacheIfNeeded()
    return metadata
  }
  
  private func trimCacheIfNeeded() {
    let overflow = cache.count - maximumCacheSize
    guard overflow > 0 else { return }
    let oldest = cache.sorted { $0.value.date < $1.value.date }.prefix(overflow)
    oldest.forEach { cache.removeValue(forKey: $0.key) }
  }
}
