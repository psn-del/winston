//
//  Search.swift
//  winston
//
//  Created by Igor Marcossi on 24/06/23.
//

import SwiftUI
import NukeUI
import Defaults

enum SearchType: String {
  case subreddit = "Subreddit"
  case user = "User"
  case post = "Post"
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
  
  @State private var searchType: SearchType = .subreddit
  @State private var resultsSubs: [Subreddit] = []
  @State private var resultsUsers: [User] = []
  @State private var resultPosts: [Post] = []
  @State private var loading = false
  @State private var hideSpinner = false
  @State var searchQuery = Debouncer("", delay: 0.25)
  
  @State private var dummyAllSub: Subreddit? = nil
  @State private var searchViewLoaded: Bool = false
  
  @Default(.PostLinkDefSettings) private var postLinkDefSettings
  @Environment(\.useTheme) private var theme
  @Environment(\.contentWidth) private var contentWidth
  
  init(router: Router) {
    self._router = .init(initialValue: router)
  }
  
  func fetch() {
    if searchQuery.value == "" { return }
    withAnimation {
      loading = true
    }
    switch searchType {
    case .subreddit:
      resultsSubs.removeAll()
      Task(priority: .background) {
        if let subs = await RedditAPI.shared.searchSubreddits(searchQuery.value)?.map({ Subreddit(data: $0) }) {
          let filtered = await SubredditBlocker.shared.filter(subs.map { .subreddit($0) })
          let visibleSubs = filtered.compactMap { entity -> Subreddit? in
            if case .subreddit(let sub) = entity {
              return sub
            }
            return nil
          }
          await MainActor.run {
            withAnimation {
              resultsSubs = visibleSubs
              loading = false
              
              hideSpinner = visibleSubs.isEmpty
            }
          }
        }
      }
    case .user:
      resultsUsers.removeAll()
      Task(priority: .background) {
        if let users = await RedditAPI.shared.searchUsers(searchQuery.value)?.map({ User(data: $0) }) {
          await MainActor.run {
            withAnimation {
              resultsUsers = users
              loading = false
              
              hideSpinner = resultsUsers.isEmpty
            }
          }
        }
      }
    case .post:
      resultPosts.removeAll()
      Task(priority: .background) {
        if let dummyAllSub = dummyAllSub, let result = await dummyAllSub.fetchPosts(searchText: searchQuery.value), let newPosts = result.0 {
          let filteredEntities = await SubredditBlocker.shared.filter(newPosts)
          let actualNewPosts = filteredEntities.compactMap { entity in
            if case .post(let post) = entity {
              return post
            }
            return nil
          }
          await MainActor.run {
            withAnimation {
              resultPosts = actualNewPosts
              loading = false
              
              hideSpinner = resultPosts.isEmpty
            }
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
            HStack {
              SearchOption(activateSearchType: { searchType = .subreddit }, active: searchType == SearchType.subreddit, searchType: .subreddit)
              SearchOption(activateSearchType: { searchType = .user }, active: searchType == SearchType.user, searchType: .user)
              SearchOption(activateSearchType: { searchType = .post }, active: searchType == SearchType.post, searchType: .post)
            }
            .id("options")
          }
          
          Section {
            switch searchType {
            case .subreddit:
              ForEach(resultsSubs) { sub in
                SubredditLink(sub: sub)
              }
            case .user:
              ForEach(resultsUsers) { user in
                UserLink(user: user)
              }
            case .post:
              if let dummyAllSub = dummyAllSub {
                ForEach(resultPosts) { post in
                  if let winstonData = post.winstonData {
                    //                      SwipeRevolution(size: winstonData.postDimensions.size, actionsSet: postSwipeActions, entity: post) { controller in
                    PostLink(id: post.id, theme: theme.postLinks, showSub: true, compactPerSubreddit: nil, contentWidth: contentWidth, defSettings: postLinkDefSettings)
//                    .swipyRev(size: winstonData.postDimensions.size, actionsSet: postSwipeActions, entity: post)
                    //                      }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .animation(.default, value: resultPosts)
                    .environment(\.contextPost, post)
                    .environment(\.contextSubreddit, dummyAllSub)
                    .environment(\.contextPostWinstonData, winstonData)
                  }
                }
              }
            }
          }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
      }
      .themedListBG(theme.lists.bg)
      .listStyle(.plain)
      .loader(loading, hideSpinner && !searchQuery.value.isEmpty)
      .attachViewControllerToRouter(tabID: .search)
      .injectInTabDestinations()
      .scrollDismissesKeyboard(.automatic)
      .searchable(text: $searchQuery.value, placement: .toolbar)
      .autocorrectionDisabled(true)
      .textInputAutocapitalization(.none)
      .refreshable { fetch() }
      .onSubmit(of: .search) { fetch() }
      .navigationTitle("Search")
      .onChange(of: searchType) { _ in fetch() }
      .onChange(of: searchQuery.debounced) { val in
        if val == "" {
          resultsSubs = []
          resultsUsers = []
          resultPosts = []
        }
        fetch()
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
          Text("Hides every subreddit and post that mentions this exact word or phrase in a subreddit name, subreddit description, post title, or post text. Matching ignores case and only matches the whole word or whole phrase.")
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
          Text("Opens a feed with only the subreddits and posts that mention this exact word or phrase in a subreddit name, subreddit description, post title, or post text. Matching ignores case and only matches the whole word or whole phrase.")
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
