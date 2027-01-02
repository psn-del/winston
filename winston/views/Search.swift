//
//  Search.swift
//  winston
//
//  Created by Igor Marcossi on 24/06/23.
//

import SwiftUI
import NukeUI
import Defaults

enum SearchType: String, CaseIterable {
  case subreddit = "Subreddit"
  case user = "User"
  case post = "Post"
  
  var label: String {
    switch self {
    case .subreddit: return "Subreddits"
    case .user: return "Users"
    case .post: return "Posts"
    }
  }
  
  var icon: String {
    switch self {
    case .subreddit: return "rectangle.stack"
    case .user: return "person"
    case .post: return "doc.text"
    }
  }
}

struct SearchOption: View {
  var activateSearchType: ()->()
  var active: Bool
  var searchType: SearchType
  var body: some View {
    Text(searchType.rawValue)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(Capsule(style: .continuous).fill(active ? Color.accentColor : .secondary.opacity(0.15)))
      .foregroundColor(active ? .white : .primary)
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke((active ? Color.white : .primary).opacity(0.01), lineWidth: 1))
      .contentShape(Capsule())
      .onTapGesture {
        withAnimation(.interactiveSpring()) {
          activateSearchType()
        }
      }
      .shrinkOnTap()
  }
}

enum SearchTypeArr {
  case subreddit([Subreddit])
  case user([User])
  case post([Post])
}

struct Search: View {
  @State var router: Router
  
  @State private var searchType: SearchType
  @State private var resultsSubs: [Subreddit] = []
  @State private var resultsUsers: [User] = []
  @State private var resultPosts: [Post] = []
  @State private var loading = false
  @State private var loadingMore = false
  @State private var loadMoreFailed = false
  @State private var searchFailed = false
  @State private var searchTask: Task<Void, Never>? = nil
  @State private var activeQuery = ""
  @State private var subsAfter: String? = nil
  @State private var usersAfter: String? = nil
  @State private var postsAfter: String? = nil
  @State private var searchGeneration = 0
  @State private var showClearHistoryConfirm = false
  @State var searchQuery = Debouncer("", delay: 0.25)
  @Namespace private var searchTypeNS
  
  @State private var dummyAllSub: Subreddit? = nil
  @State private var searchViewLoaded: Bool = false
  
  @Default(.PostLinkDefSettings) private var postLinkDefSettings
  @Default(.recentSearches) private var recentSearches
  @Default(.SubredditFeedDefSettings) private var subredditFeedDefSettings
  @Environment(\.useTheme) private var theme
  @Environment(\.contentWidth) private var contentWidth
  
  init(router: Router) {
    self._router = .init(initialValue: router)
    let savedType = SearchType(rawValue: Defaults[.lastSearchType]) ?? .post
    self._searchType = .init(initialValue: savedType)
  }
  
  private var trimmedQuery: String {
    searchQuery.value.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  
  private var resultsCount: Int {
    switch searchType {
    case .subreddit: return resultsSubs.count
    case .user: return resultsUsers.count
    case .post: return resultPosts.count
    }
  }
  
  private var resultsHeaderText: String {
    switch searchType {
    case .subreddit:
      return "\(resultsSubs.count) \(resultsSubs.count == 1 ? "community" : "communities")"
    case .user:
      return "\(resultsUsers.count) \(resultsUsers.count == 1 ? "person" : "people")"
    case .post:
      return "\(resultPosts.count) \(resultPosts.count == 1 ? "post" : "posts")"
    }
  }
  
  private var suggestedQueries: [String] {
    switch searchType {
    case .subreddit: return ["Photography", "Space", "Cooking", "MechanicalKeyboards"]
    case .user: return []
    case .post: return ["Space", "Photography", "Cooking", "Hidden gems"]
    }
  }
  
  private var isAwaitingSearch: Bool {
    loading || activeQuery != trimmedQuery
  }
  
  private func remember(_ term: String) {
    let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    var updated = recentSearches
    updated.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    updated.insert(trimmed, at: 0)
    recentSearches = Array(updated.prefix(8))
  }
  
  private var currentAfter: String? {
    switch searchType {
    case .subreddit: return subsAfter
    case .user: return usersAfter
    case .post: return postsAfter
    }
  }
  
  private func terms(_ needle: String) -> [String] {
    needle.split(whereSeparator: { $0.isWhitespace }).map(String.init)
  }
  
  private func subredditScore(_ sub: Subreddit, needle: String) -> Int {
    guard let data = sub.data else { return 0 }
    let name = (data.display_name ?? sub.id).lowercased()
    let prefixed = (data.display_name_prefixed ?? "").lowercased()
    let title = (data.title ?? "").lowercased()
    let description = "\(data.public_description) \(data.description ?? "")".lowercased()
    if name == needle { return 120 }
    if name.hasPrefix(needle) { return 105 }
    if name.contains(needle) { return 95 }
    if prefixed.contains(needle) { return 85 }
    if title == needle { return 80 }
    if title.hasPrefix(needle) { return 75 }
    if title.contains(needle) { return 70 }
    if description.contains(needle) { return 55 }
    let words = terms(needle)
    guard !words.isEmpty else { return 0 }
    let allFields = "\(name) \(prefixed) \(title) \(description)"
    guard words.allSatisfy({ allFields.contains($0) }) else { return 0 }
    let nameHits = words.filter { name.contains($0) || prefixed.contains($0) }.count
    return 40 + nameHits * 10
  }
  
  private func userScore(_ user: User, needle: String) -> Int {
    guard let name = user.data?.name.lowercased() else { return 0 }
    if name == needle { return 120 }
    if name.hasPrefix(needle) { return 105 }
    if name.contains(needle) { return 90 }
    let words = terms(needle)
    if !words.isEmpty, words.allSatisfy({ name.contains($0) }) { return 55 }
    return 0
  }
  
  private func postScore(_ post: Post, needle: String) -> Int {
    guard let data = post.data else { return 0 }
    let title = data.title.lowercased()
    let sub = data.subreddit.lowercased()
    let prefixed = data.subreddit_name_prefixed.lowercased()
    let body = (data.selftext ?? "").lowercased()
    if title == needle { return 120 }
    if title.hasPrefix(needle) { return 110 }
    if title.contains(needle) { return 95 }
    if sub == needle { return 90 }
    if sub.contains(needle) || prefixed.contains(needle) { return 80 }
    if body.contains(needle) { return 65 }
    let words = terms(needle)
    guard !words.isEmpty else { return 0 }
    let allText = "\(title) \(body) \(sub) \(prefixed)"
    guard words.allSatisfy({ allText.contains($0) }) else { return 0 }
    let contentHits = words.filter { title.contains($0) || body.contains($0) }.count
    let subHits = words.filter { sub.contains($0) || prefixed.contains($0) }.count
    return 35 + contentHits * 8 + subHits * 6
  }
  
  private func bestMatches<T>(_ items: [T], needle: String, score: (T, String) -> Int) -> [T] {
    let scored = items.enumerated().map { item in
      (offset: item.offset, element: item.element, score: score(item.element, needle))
    }
    let withMatches = scored.filter { $0.score > 0 }
    let selected = withMatches.isEmpty ? scored : withMatches
    return selected.sorted { lhs, rhs in
      lhs.score == rhs.score ? lhs.offset < rhs.offset : lhs.score > rhs.score
    }.map(\.element)
  }
  
  private func finishFailure() async {
    guard !Task.isCancelled else { return }
    await MainActor.run {
      guard !Task.isCancelled else { return }
      withAnimation {
        loading = false
        searchFailed = true
      }
    }
  }
  
  func fetch() {
    searchGeneration += 1
    let query = searchQuery.value.trimmingCharacters(in: .whitespacesAndNewlines)
    let needle = SubredditBlocker.phrase(query)
    let type = searchType
    let sort = subredditFeedDefSettings.preferredSearchSort
    searchTask?.cancel()
    guard !query.isEmpty else {
      activeQuery = ""
      withAnimation {
        loading = false
        loadingMore = false
        loadMoreFailed = false
        searchFailed = false
        subsAfter = nil
        usersAfter = nil
        postsAfter = nil
        resultsSubs = []
        resultsUsers = []
        resultPosts = []
      }
      return
    }
    activeQuery = query
    withAnimation {
      loading = true
      loadingMore = false
      loadMoreFailed = false
      searchFailed = false
      subsAfter = nil
      usersAfter = nil
      postsAfter = nil
      resultsSubs = []
      resultsUsers = []
      resultPosts = []
    }
    switch type {
    case .subreddit:
      searchTask = Task(priority: .background) {
        let canonical = SubredditBlocker.canonicalName(query)
        let found = await RedditAPI.shared.searchSubredditsPage(query)
        var subs = found?.communities.map({ Subreddit(data: $0) }) ?? []
        if SubredditBlocker.isValidSubredditName(canonical),
           !subs.contains(where: { SubredditBlocker.namesMatch($0.data?.display_name ?? $0.id, canonical) }),
           let direct = (await RedditAPI.shared.fetchSub(canonical))?.data {
          subs.insert(Subreddit(data: direct), at: 0)
        }
        if Task.isCancelled { return }
        if found == nil && subs.isEmpty {
          await finishFailure()
          return
        }
        let filtered = await SubredditBlocker.shared.filter(subs.map { .subreddit($0) })
        if Task.isCancelled { return }
        let visibleSubs = filtered.compactMap { entity -> Subreddit? in
          if case .subreddit(let sub) = entity {
            return sub
          }
          return nil
        }
        let rankedSubs = bestMatches(visibleSubs, needle: needle, score: subredditScore)
        await MainActor.run {
          guard !Task.isCancelled else { return }
          withAnimation {
            resultsSubs = rankedSubs
            subsAfter = found?.after
            loading = false
          }
        }
      }
    case .user:
      searchTask = Task(priority: .background) {
        guard let found = await RedditAPI.shared.searchUsersPage(query) else {
          await finishFailure()
          return
        }
        if Task.isCancelled { return }
        let users = found.users.map({ User(data: $0) })
        let rankedUsers = bestMatches(users, needle: needle, score: userScore)
        await MainActor.run {
          guard !Task.isCancelled else { return }
          withAnimation {
            resultsUsers = rankedUsers
            usersAfter = found.after
            loading = false
          }
        }
      }
    case .post:
      searchTask = Task(priority: .background) {
        let allSub = dummyAllSub ?? Subreddit(id: "all")
        guard let result = await allSub.fetchPosts(sort: sort, after: nil, searchText: query, limit: 100), let newPosts = result.0 else {
          await finishFailure()
          return
        }
        if Task.isCancelled { return }
        let filteredEntities = await SubredditBlocker.shared.filter(newPosts)
        if Task.isCancelled { return }
        let actualNewPosts = filteredEntities.compactMap { entity in
          if case .post(let post) = entity {
            return post
          }
          return nil
        }
        let rankedPosts = bestMatches(actualNewPosts, needle: needle, score: postScore)
        await MainActor.run {
          guard !Task.isCancelled else { return }
          withAnimation {
            resultPosts = rankedPosts
            postsAfter = result.1
            loading = false
          }
        }
      }
    }
  }
  
  private func rowAppeared(_ index: Int, count: Int) {
    guard index >= count - 3, !loadingMore, !loadMoreFailed, currentAfter != nil else { return }
    loadMore()
  }
  
  private func loadMore() {
    let query = activeQuery
    guard !query.isEmpty, activeQuery == trimmedQuery, !loading, !loadingMore, !loadMoreFailed, !searchFailed else { return }
    guard let after = currentAfter, !after.isEmpty else { return }
    let needle = SubredditBlocker.phrase(query)
    let type = searchType
    let sort = subredditFeedDefSettings.preferredSearchSort
    let generation = searchGeneration
    loadingMore = true
    loadMoreFailed = false
    switch type {
    case .subreddit:
      Task(priority: .background) {
        guard let found = await RedditAPI.shared.searchSubredditsPage(query, after: after) else {
          await MainActor.run {
            if searchGeneration == generation {
              loadingMore = false
              loadMoreFailed = true
            }
          }
          return
        }
        if Task.isCancelled { return }
        let subs = found.communities.map({ Subreddit(data: $0) })
        let filtered = await SubredditBlocker.shared.filter(subs.map { .subreddit($0) })
        let visibleSubs = filtered.compactMap { entity -> Subreddit? in
          if case .subreddit(let sub) = entity {
            return sub
          }
          return nil
        }
        let ranked = bestMatches(visibleSubs, needle: needle, score: subredditScore)
        await MainActor.run {
          guard activeQuery == query, searchType == .subreddit, searchGeneration == generation else { return }
          let existing = Set(resultsSubs.map { $0.id })
          let newOnes = ranked.filter { !existing.contains($0.id) }
          withAnimation {
            resultsSubs.append(contentsOf: newOnes)
            subsAfter = found.after == after ? nil : found.after
            loadingMore = false
          }
        }
      }
    case .user:
      Task(priority: .background) {
        guard let found = await RedditAPI.shared.searchUsersPage(query, after: after) else {
          await MainActor.run {
            if searchGeneration == generation {
              loadingMore = false
              loadMoreFailed = true
            }
          }
          return
        }
        if Task.isCancelled { return }
        let users = found.users.map({ User(data: $0) })
        let ranked = bestMatches(users, needle: needle, score: userScore)
        await MainActor.run {
          guard activeQuery == query, searchType == .user, searchGeneration == generation else { return }
          let existing = Set(resultsUsers.map { $0.id })
          let newOnes = ranked.filter { !existing.contains($0.id) }
          withAnimation {
            resultsUsers.append(contentsOf: newOnes)
            usersAfter = found.after == after ? nil : found.after
            loadingMore = false
          }
        }
      }
    case .post:
      Task(priority: .background) {
        let allSub = dummyAllSub ?? Subreddit(id: "all")
        guard let result = await allSub.fetchPosts(sort: sort, after: after, searchText: query, limit: 100), let newPosts = result.0 else {
          await MainActor.run {
            if searchGeneration == generation {
              loadingMore = false
              loadMoreFailed = true
            }
          }
          return
        }
        if Task.isCancelled { return }
        let filteredEntities = await SubredditBlocker.shared.filter(newPosts)
        let actualNewPosts = filteredEntities.compactMap { entity -> Post? in
          if case .post(let post) = entity {
            return post
          }
          return nil
        }
        let ranked = bestMatches(actualNewPosts, needle: needle, score: postScore)
        await MainActor.run {
          guard activeQuery == query, searchType == .post, searchGeneration == generation else { return }
          let existing = Set(resultPosts.map { $0.id })
          let newOnes = ranked.filter { !existing.contains($0.id) }
          withAnimation {
            resultPosts.append(contentsOf: newOnes)
            postsAfter = result.1 == after ? nil : result.1
            loadingMore = false
          }
        }
      }
    }
  }
  
  private var searchTypeSelector: some View {
    HStack(spacing: 4) {
      ForEach(SearchType.allCases, id: \.self) { type in
        let active = type == searchType
        Button {
          guard searchType != type else { return }
          Hap.shared.play(intensity: 0.7, sharpness: 0.6)
          withAnimation(.snappy(duration: 0.22)) {
            searchType = type
          }
        } label: {
          HStack(spacing: 6) {
            Image(systemName: type.icon)
              .fontSize(13, .semibold)
            Text(type.label)
              .fontSize(14, .semibold)
          }
          .foregroundColor(active ? Color.white : Color.primary.opacity(0.62))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 10)
          .background {
            if active {
              Capsule(style: .continuous)
                .fill(Color.accentColor)
                .matchedGeometryEffect(id: "searchTypePill", in: searchTypeNS)
            }
          }
          .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search \(type.label)")
        .accessibilityAddTraits(active ? .isSelected : [])
      }
    }
    .padding(4)
    .background(Capsule(style: .continuous).fill(Color.secondary.opacity(0.14)))
  }
  
  private var postSortMenu: some View {
    Menu {
      ForEach(Array(SubListingSortOption.allCases), id: \.self) { opt in
        if let children = opt.meta.children {
          Menu {
            ForEach(children, id: \.self.meta.apiValue) { child in
              if let val = child.valueWithParent as? SubListingSortOption {
                Button(child.meta.label, systemImage: child.meta.icon) {
                  subredditFeedDefSettings.preferredSearchSort = val
                }
              }
            }
          } label: {
            Label(opt.meta.label, systemImage: opt.meta.icon)
          }
        } else {
          Button(opt.meta.label, systemImage: opt.meta.icon) {
            subredditFeedDefSettings.preferredSearchSort = opt
          }
        }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: subredditFeedDefSettings.preferredSearchSort.meta.icon)
        Text(subredditFeedDefSettings.preferredSearchSort.meta.label)
      }
      .fontSize(14, .semibold)
      .foregroundColor(Color.accentColor)
    }
  }
  
  @ViewBuilder
  private var searchLanding: some View {
    if !recentSearches.isEmpty {
      Section {
        ForEach(recentSearches, id: \.self) { term in
          Button {
            Hap.shared.play(intensity: 0.5, sharpness: 0.5)
            searchQuery.value = term
          } label: {
            HStack(spacing: 12) {
              Image(systemName: "clock.arrow.circlepath")
                .fontSize(16, .medium)
                .foregroundColor(.secondary)
                .frame(width: 24)
              Text(term)
                .fontSize(16, .medium)
                .foregroundColor(.primary)
                .lineLimit(1)
              Spacer()
              Image(systemName: "arrow.up.left")
                .fontSize(13, .semibold)
                .foregroundColor(.secondary.opacity(0.6))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
              withAnimation {
                recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
              }
            } label: {
              Label("Remove", systemImage: "trash")
            }
          }
        }
      } header: {
        HStack {
          Text("Recent searches")
          Spacer()
          Button("Clear") {
            showClearHistoryConfirm = true
          }
          .fontSize(14, .medium)
          .foregroundColor(Color.accentColor)
          .textCase(nil)
          .buttonStyle(.plain)
        }
      }
    }
    
    Section {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
          Image(systemName: "magnifyingglass")
            .fontSize(18, .semibold)
            .foregroundColor(Color.accentColor)
          Text("Search Reddit")
            .fontSize(20, .bold)
        }
        Text("Find communities, people, and posts across Reddit.")
          .fontSize(15, .medium)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.vertical, 10)
    }
    
    if !suggestedQueries.isEmpty {
      Section {
        ForEach(suggestedQueries, id: \.self) { term in
          Button {
            Hap.shared.play(intensity: 0.5, sharpness: 0.5)
            remember(term)
            searchQuery.value = term
          } label: {
            HStack(spacing: 10) {
              Image(systemName: "arrow.up.right")
                .fontSize(13, .semibold)
                .foregroundColor(.secondary)
                .frame(width: 20)
              Text(term)
                .fontSize(16, .medium)
                .foregroundColor(.primary)
              Spacer()
              Image(systemName: "chevron.right")
                .fontSize(12, .semibold)
                .foregroundColor(.secondary.opacity(0.45))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      } header: {
        Text("Try searching for")
      }
    }
  }
  
  @ViewBuilder
  private var searchContent: some View {
    if isAwaitingSearch {
      Section {
        VStack(spacing: 14) {
          ProgressView()
          Text("Searching Reddit…")
            .fontSize(15, .medium)
            .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
      }
    } else if searchFailed && resultsCount == 0 {
      Section {
        ContentUnavailableView {
          Label("Couldn't search Reddit", systemImage: "wifi.exclamationmark")
        } description: {
          Text("Check your connection and try again.")
        } actions: {
          Button("Try Again") {
            fetch()
          }
          .buttonStyle(.borderedProminent)
        }
      }
    } else if resultsCount == 0 {
      Section {
        ContentUnavailableView.search(text: trimmedQuery)
      }
    } else {
      Section {
        switch searchType {
        case .subreddit:
          ForEach(Array(resultsSubs.enumerated()), id: \.element.id) { index, sub in
            SubredditLink(sub: sub)
              .onAppear {
                rowAppeared(index, count: resultsSubs.count)
              }
          }
        case .user:
          ForEach(Array(resultsUsers.enumerated()), id: \.element.id) { index, user in
            UserLink(user: user)
              .onAppear {
                rowAppeared(index, count: resultsUsers.count)
              }
          }
        case .post:
          ForEach(Array(resultPosts.enumerated()), id: \.element.id) { index, post in
            if let winstonData = post.winstonData {
              PostLink(id: post.id, theme: theme.postLinks, showSub: true, compactPerSubreddit: nil, contentWidth: contentWidth, defSettings: postLinkDefSettings)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .animation(.default, value: resultPosts)
                .environment(\.contextPost, post)
                .environment(\.contextSubreddit, dummyAllSub ?? Subreddit(id: "all"))
                .environment(\.contextPostWinstonData, winstonData)
                .onAppear {
                  rowAppeared(index, count: resultPosts.count)
                }
            }
          }
        }
      } header: {
        HStack(alignment: .firstTextBaseline) {
          Text(resultsHeaderText)
            .fontSize(15, .semibold)
            .foregroundColor(.primary)
          Spacer()
          if searchType == .post {
            postSortMenu
          }
        }
        .textCase(nil)
      }
      
      if loadingMore || loadMoreFailed {
        Section {
          if loadingMore {
            HStack {
              Spacer()
              ProgressView()
              Spacer()
            }
            .padding(.vertical, 10)
          } else {
            Button("Couldn't load more. Try again") {
              loadMoreFailed = false
              loadMore()
            }
            .fontSize(15, .medium)
            .foregroundColor(Color.accentColor)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .buttonStyle(.plain)
          }
        }
      }
    }
  }
  
  var body: some View {
    NavigationStack(path: $router.fullPath) {
      List {
        Group {
          Section {
            searchTypeSelector
              .id("options")
          }
          
          if trimmedQuery.isEmpty {
            searchLanding
          } else {
            searchContent
          }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
      }
      .themedListBG(theme.lists.bg)
      .listStyle(.plain)
      .attachViewControllerToRouter(tabID: .search)
      .injectInTabDestinations()
      .scrollDismissesKeyboard(.automatic)
      .searchable(text: $searchQuery.value, placement: .toolbar)
      .autocorrectionDisabled(true)
      .textInputAutocapitalization(.none)
      .refreshable { fetch() }
      .onSubmit(of: .search) {
        remember(searchQuery.value)
        fetch()
      }
      .navigationTitle("Search")
      .onChange(of: searchType) { newType in
        Defaults[.lastSearchType] = newType.rawValue
        fetch()
      }
      .onChange(of: searchQuery.debounced) { val in
        if val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          searchTask?.cancel()
          activeQuery = ""
          withAnimation {
            resultsSubs = []
            resultsUsers = []
            resultPosts = []
            loading = false
            searchFailed = false
          }
        }
        fetch()
      }
      .onChange(of: subredditFeedDefSettings.preferredSearchSort) { _ in
        if searchType == .post {
          fetch()
        }
      }
      .confirmationDialog("Clear recent searches?", isPresented: $showClearHistoryConfirm, titleVisibility: .visible) {
        Button("Clear", role: .destructive) {
          withAnimation {
            recentSearches = []
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes your recent searches from this device.")
      }
      .onAppear() {
        if !searchViewLoaded {
          dummyAllSub = Subreddit(id: "all")
          searchViewLoaded = true
        }
      }
    }
//    .swipeAnywhere()
  }
}


enum KeywordPopupSheet: String, Identifiable {
  case scrub
  case feed
  
  var id: String { rawValue }
}

struct KeywordPopupsMenu: View {
  @Binding var activeSheet: KeywordPopupSheet?
  
  var body: some View {
    Menu {
      Button("Scrub a word or phrase", systemImage: "eye.slash") {
        activeSheet = .scrub
      }
      Button("Feed for a word or phrase", systemImage: "text.magnifyingglass") {
        activeSheet = .feed
      }
      Divider()
      Button("Download video or audio…", systemImage: "arrow.down.circle") {
        MediaDownloadManager.shared.openEmpty()
      }
    } label: {
      Image(systemName: "text.magnifyingglass")
        .foregroundColor(Color.accentColor)
        .fontSize(17, .bold)
    }
  }
}

struct KeywordPopupsModifier: ViewModifier {
  @State private var activeSheet: KeywordPopupSheet?
  
  func body(content: Content) -> some View {
    content
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          KeywordPopupsMenu(activeSheet: $activeSheet)
        }
      }
      .sheet(item: $activeSheet) { sheet in
        switch sheet {
        case .scrub:
          KeywordScrubSheet()
        case .feed:
          KeywordFeedPromptSheet()
        }
      }
  }
}

extension View {
  func keywordPopups() -> some View {
    modifier(KeywordPopupsModifier())
  }
}

struct KeywordScrubSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Default(.filteredSubredditKeywords) private var filteredSubredditKeywords
  @State private var phrase = ""
  @FocusState private var focused: Bool
  
  private var keyword: String {
    SubredditBlocker.phrase(phrase)
  }
  
  private var alreadyScrubbed: Bool {
    !keyword.isEmpty && SubredditBlocker.activeKeywords().contains(keyword)
  }
  
  private func addKeyword() {
    let value = keyword
    guard !value.isEmpty else { return }
    guard !SubredditBlocker.activeKeywords().contains(value) else {
      phrase = ""
      return
    }
    var updated = filteredSubredditKeywords
    updated.append(value)
    filteredSubredditKeywords = updated
    phrase = ""
  }
  
  private func removeKeyword(_ value: String) {
    let target = SubredditBlocker.phrase(value)
    var updated = filteredSubredditKeywords
    updated.removeAll { SubredditBlocker.phrase($0) == target }
    filteredSubredditKeywords = updated
  }
  
  var body: some View {
    NavigationStack {
      List {
        Section {
          HStack(spacing: 10) {
            TextField("Word or phrase", text: $phrase)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled(true)
              .submitLabel(.done)
              .focused($focused)
              .onSubmit(addKeyword)
            
            Button("Scrub") {
              addKeyword()
            }
            .buttonStyle(.borderedProminent)
            .disabled(keyword.isEmpty || alreadyScrubbed)
          }
          
          if alreadyScrubbed {
            Text("Already scrubbed")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } footer: {
          Text("Hides every subreddit and post that contains this exact word or phrase in a subreddit name, subreddit description, post title, or post text. Matching ignores letter case.")
        }
        
        if !filteredSubredditKeywords.isEmpty {
          Section("Scrubbed") {
            ForEach(Array(filteredSubredditKeywords.enumerated()), id: \.offset) { _, value in
              Text(value)
                .swipeActions {
                  Button(role: .destructive) {
                    removeKeyword(value)
                  } label: {
                    Label("Unscrub", systemImage: "trash")
                  }
                }
                .contextMenu {
                  Button("Unscrub", systemImage: "trash", role: .destructive) {
                    removeKeyword(value)
                  }
                }
            }
          }
        }
      }
      .navigationTitle("Scrub Keyword")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
      .onAppear {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
          focused = true
        }
      }
    }
  }
}

struct KeywordFeedPromptSheet: View {
  @Environment(\.dismiss) private var dismiss
  @State private var phrase = ""
  @FocusState private var focused: Bool
  
  private var keyword: String {
    SubredditBlocker.phrase(phrase)
  }
  
  private func openFeed() {
    let value = keyword
    guard !value.isEmpty else { return }
    dismiss()
    Nav.to(.reddit(.keywordFeed(value)))
  }
  
  var body: some View {
    NavigationStack {
      List {
        Section {
          TextField("Word or phrase", text: $phrase)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .submitLabel(.search)
            .focused($focused)
            .onSubmit(openFeed)
          
          Button("Show matching feed") {
            openFeed()
          }
          .buttonStyle(.borderedProminent)
          .disabled(keyword.isEmpty)
        } footer: {
          Text("Opens a feed with only the subreddits and posts that contain this exact word or phrase in a subreddit name, subreddit description, post title, or post text. Matching ignores letter case.")
        }
      }
      .navigationTitle("Matching Feed")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close") { dismiss() }
        }
      }
      .onAppear {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
          focused = true
        }
      }
    }
  }
}

struct KeywordMatchFeedView: View {
  let keyword: String
  
  @Environment(\.useTheme) private var selectedTheme
  @Environment(\.contentWidth) private var contentWidth
  
  private var normalizedKeyword: String {
    SubredditBlocker.phrase(keyword)
  }
  
  private func caller(_ lastElementId: String?, _ sorting: SubListingSortOption?, _ searchQuery: String?, _ flair: String?) async -> ([RedditEntityType]?, String?)? {
    await SubredditBlocker.shared.matchingPosts(keyword: normalizedKeyword, after: lastElementId, sortOption: sorting ?? .new, contentWidth: contentWidth)
  }
  
  var body: some View {
    RedditListingFeed(
      feedId: "keywordFeed-\(normalizedKeyword)",
      showSubInPosts: true,
      title: "Matches for “\(normalizedKeyword)”",
      theme: selectedTheme.postLinks.bg,
      fetch: caller,
      header: {
        KeywordMatchSubsHeader(keyword: normalizedKeyword)
      },
      initialSorting: .new,
      disableSearch: true,
      bypassBlockingFilter: true
    )
  }
}

struct KeywordMatchSubsHeader: View {
  let keyword: String
  @State private var subreddits: [Subreddit] = []
  
  var body: some View {
    Group {
      if !subreddits.isEmpty {
        VStack(alignment: .leading, spacing: 10) {
          Text("Subreddits")
            .font(.headline)
            .padding(.horizontal, 16)
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
              ForEach(subreddits) { sub in
                KeywordMatchSubChip(sub: sub)
              }
            }
            .padding(.horizontal, 16)
          }
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
      }
    }
    .task(id: keyword) {
      let found = await SubredditBlocker.shared.matchingSubreddits(for: keyword)
      if Task.isCancelled { return }
      await MainActor.run {
        withAnimation {
          subreddits = found
        }
      }
    }
  }
}

struct KeywordMatchSubChip: View {
  let sub: Subreddit
  
  var body: some View {
    if let data = sub.data {
      HStack(spacing: 8) {
        SubredditIcon(subredditIconKit: data.subredditIconKit, size: 32)
        Text("r/\(data.display_name ?? sub.id)")
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
      }
      .padding(.vertical, 8)
      .padding(.horizontal, 12)
      .background(Capsule(style: .continuous).fill(Color.secondary.opacity(0.15)))
      .contentShape(Capsule())
      .onTapGesture {
        Nav.to(.reddit(.subFeed(sub)))
      }
    }
  }
}
