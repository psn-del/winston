//
//  FilteredSubredditsSettings.swift
//  winston
//
//  Created by Ethan Bills on 9/12/23.
//
import SwiftUI
import Defaults

struct FilteredSubredditsSettings: View {
  @Default(.filteredSubreddits) private var filteredSubreddits
  @Default(.filteredSubredditKeywords) private var filteredSubredditKeywords
  @State private var newFilter = ""
  @State private var pendingFilter: FilterKind?
  @Environment(\.useTheme) private var theme

  private enum FilterKind: Equatable {
    case subreddit, genre
  }

  private var addFilterBinding: Binding<Bool> {
    Binding(
      get: { pendingFilter != nil },
      set: { if !$0 { pendingFilter = nil } }
    )
  }

  private func removeSubreddit(at index: Int) {
    var tempSubreddits = filteredSubreddits
    tempSubreddits.remove(at: index)
    filteredSubreddits = tempSubreddits
  }

  private func removeKeyword(at index: Int) {
    var tempKeywords = filteredSubredditKeywords
    tempKeywords.remove(at: index)
    filteredSubredditKeywords = tempKeywords
  }

  private func openAddFilter(_ kind: FilterKind) {
    newFilter = ""
    pendingFilter = kind
  }

  private func addFilter() {
    let value = newFilter.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, let kind = pendingFilter else {
      newFilter = ""
      pendingFilter = nil
      return
    }

    switch kind {
    case .subreddit:
      let name = SubredditBlocker.canonicalName(value)
      if !name.isEmpty, !filteredSubreddits.contains(where: { SubredditBlocker.namesMatch($0, name) }) {
        withAnimation {
          filteredSubreddits.append(name)
        }
      }
    case .genre:
      let keyword = SubredditBlocker.phrase(value)
      if !keyword.isEmpty, !filteredSubredditKeywords.contains(where: { SubredditBlocker.phrase($0) == keyword }) {
        withAnimation {
          filteredSubredditKeywords.append(keyword)
        }
      }
    }

    newFilter = ""
    pendingFilter = nil
  }

  var body: some View {
    Group {
      List {
        Section {
          ForEach(Array(filteredSubreddits.enumerated()), id: \.element) { index, subreddit in
            Text(subreddit)
              .swipeActions {
                Button(action: {
                  withAnimation {
                    removeSubreddit(at: index)
                  }
                }) {
                  Image(systemName: "hand.raised.slash.fill")
                }
                .tint(Color.green)
              }
          }
        } header: {
          Text("Exact Subreddits")
        } footer: {
          Text("Posts from these subreddits are hidden.")
        }
        .themedListSection()

        Section {
          ForEach(Array(filteredSubredditKeywords.enumerated()), id: \.element) { index, keyword in
            Text(keyword)
              .swipeActions {
                Button(action: {
                  withAnimation {
                    removeKeyword(at: index)
                  }
                }) {
                  Image(systemName: "trash.fill")
                }
                .tint(Color.red)
              }
          }
        } header: {
          Text("Blocked Genres")
        } footer: {
          Text("Hides subreddits and posts that contain one of these exact words or phrases in a subreddit name, subreddit description, post title, or post text. Matching ignores letter case.")
        }
        .themedListSection()
      }
      .themedListBG(theme.lists.bg)
      .navigationTitle("Filtered Subreddits & Genres")
      .navigationBarItems(trailing:
        HStack {
          Menu {
            Button("Filter Subreddit", systemImage: "hand.raised.slash") {
              openAddFilter(.subreddit)
            }
            Button("Block Genre Keyword", systemImage: "text.magnifyingglass") {
              openAddFilter(.genre)
            }
          } label: {
            Image(systemName: "plus")
          }
        }
      )
      .navigationViewStyle(StackNavigationViewStyle())
    }
    .alert(
      pendingFilter == .genre ? "Block a genre keyword" : "Filter a subreddit",
      isPresented: addFilterBinding
    ) {
      TextField(pendingFilter == .genre ? "e.g. news" : "Subreddit name", text: $newFilter)
      Button("Add", action: addFilter)
      Button("Cancel", role: .cancel) {
        newFilter = ""
        pendingFilter = nil
      }
    } message: {
      Text(
        pendingFilter == .genre
        ? "Subreddits and posts that contain this exact word or phrase in a subreddit name, description, or post text will be hidden. Matching ignores letter case."
        : "Enter a subreddit you wish to filter."
      )
    }
  }
}
