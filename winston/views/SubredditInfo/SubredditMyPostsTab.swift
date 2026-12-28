//
//  SubredditMyPostsTab.swift
//  winston
//
//  Created by Igor Marcossi on 19/07/23.
//

import SwiftUI
import Defaults

struct SubredditMyPostsTab: View {
  var subreddit: Subreddit
  
  @State private var posts: [Post] = []
  @State private var loading = false
  @State private var failed = false
  @State private var loaded = false
  @Environment(\.useTheme) private var theme
  @Environment(\.contentWidth) private var contentWidth
  @Default(.PostLinkDefSettings) private var postLinkDefSettings
  
  private func load() async {
    await MainActor.run {
      loading = true
      failed = false
    }
    let username = RedditAPI.shared.me?.data?.name ?? RedditCredentialsManager.shared.selectedCredential?.userName
    guard let username = username, !username.isEmpty else {
      await MainActor.run {
        loading = false
        failed = true
      }
      return
    }
    if let result = await subreddit.fetchPosts(sort: .new, searchText: "author:\(username)", contentWidth: contentWidth, limit: 25), let entities = result.0 {
      let fetchedPosts = entities.compactMap { entity -> Post? in
        if case .post(let post) = entity {
          return post
        }
        return nil
      }
      await MainActor.run {
        posts = fetchedPosts
        loading = false
        failed = false
        loaded = true
      }
    } else {
      await MainActor.run {
        loading = false
        failed = true
      }
    }
  }
  
  var body: some View {
    Section {
      if loading || (!loaded && !failed) {
        ProgressView()
          .frame(maxWidth: .infinity, minHeight: 160)
          .listRowBackground(Color.clear)
          .onAppear {
            if !loading && !loaded && !failed {
              Task { await load() }
            }
          }
      } else if failed {
        VStack(spacing: 12) {
          Image(systemName: "wifi.exclamationmark")
            .fontSize(30, .semibold)
            .foregroundColor(.secondary)
          Text("Couldn't load your posts")
            .fontSize(17, .bold)
          Text("Check your connection and try again.")
            .fontSize(14, .medium)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
          Button("Try Again") {
            Task { await load() }
          }
          .buttonStyle(.actionOutlined)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 24)
        .listRowBackground(Color.clear)
      } else if posts.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "doc.text")
            .fontSize(28, .semibold)
            .foregroundColor(.secondary)
          Text("No posts here yet")
            .fontSize(17, .bold)
          Text("You haven't posted in r/\(subreddit.data?.display_name ?? subreddit.id).")
            .fontSize(14, .medium)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 24)
        .listRowBackground(Color.clear)
      } else {
        ForEach(posts) { post in
          if let winstonData = post.winstonData {
            PostLink(id: post.id, theme: theme.postLinks, showSub: false, compactPerSubreddit: nil, contentWidth: contentWidth, defSettings: postLinkDefSettings)
              .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
              .environment(\.contextPost, post)
              .environment(\.contextSubreddit, subreddit)
              .environment(\.contextPostWinstonData, winstonData)
          }
        }
      }
    }
  }
}
