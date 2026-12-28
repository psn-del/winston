//
//  SubredditInfo.swift
//  winston
//
//  Created by Igor Marcossi on 01/07/23.
//

import SwiftUI
import SwiftDate
import Defaults
import AlertToast

enum SubInfoTabs: String, CaseIterable, Identifiable {
  var id: Self {
    return self
  }
  
  case info = "Info"
  case rules = "Rules"
  case myposts = "My posts"
}

struct SubredditInfo: View {
  var subreddit: Subreddit
  
  @State private var selectedTab: SubInfoTabs = .info
  @State private var loadingInfo = false
  @State private var failedInfo = false
  @State private var infoRequested = false
  @State private var addedToFavs = false
  @Default(.likedButNotSubbed) var likedButNotSubbed
  @Environment(\.useTheme) private var theme
  var body: some View {
    let isliked = likedButNotSubbed.contains(subreddit)
    List {
      Group {
        if let data = subreddit.data {
          VStack(spacing: 12) {
            SubredditIcon(subredditIconKit: data.subredditIconKit, size: 125)
            
            VStack {
              Text("r/\(data.display_name ?? "")")
                .fontSize(22, .bold)
              Text("Created \(data.created == nil ? "at some point" : Date(timeIntervalSince1970: TimeInterval(data.created!)).toFormat("MMM dd, yyyy"))")
                .fontSize(16, .medium)
                .opacity(0.5)
              HStack{
                SubscribeButton(subreddit: subreddit)
                
              }
            }
            //            .toast(isPresenting: $addedToFavs){
            //              AlertToast(displayMode: .hud, type: .systemImage("star.fill", Color.blue), title: "Added to Favorites")
            //            }
            
            Picker("", selection: $selectedTab) {
              ForEach(SubInfoTabs.allCases) { tab in
                Text(tab.rawValue)
              }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: .infinity)
          }
          .id("header")
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
          .toolbar{
            ToolbarItem(){
              Button{
                Task{
                  if !(data.user_has_favorited ?? false) {
                    let liked = subreddit.localFavoriteToggle()
                    if liked {
                      addedToFavs.toggle()
                    }
                  } else {
                    subreddit.favoriteToggle()
                  }
                }
              } label: {
                Label("Favorites", systemImage: (isliked || (data.user_has_favorited ?? false)) ? "star.fill" : "star")
                  .foregroundColor(.blue)
                  .labelStyle(.iconOnly)
              }
            }
          }
          
          switch selectedTab {
          case .info:
            SubredditInfoTab(subreddit: subreddit)
              .listRowBackground(Color.clear)
              .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
          case .myposts:
            SubredditMyPostsTab(subreddit: subreddit)
          case .rules:
            SubredditRulesTab(subreddit: subreddit)
          }
        } else if failedInfo {
          VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
              .fontSize(30, .semibold)
              .foregroundColor(.secondary)
            Text("Couldn't load this community")
              .fontSize(18, .bold)
            Text("Check your connection and try again.")
              .fontSize(14, .medium)
              .foregroundColor(.secondary)
              .multilineTextAlignment(.center)
            Button("Try Again") {
              loadingInfo = true
              failedInfo = false
              Task {
                await subreddit.refreshSubreddit()
                loadingInfo = false
                failedInfo = subreddit.data == nil
              }
            }
            .buttonStyle(.actionOutlined)
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 48)
          .padding(.horizontal, 24)
          .listRowBackground(Color.clear)
        } else {
          ProgressView()
            .frame(maxWidth: .infinity, minHeight: 300)
            .listRowBackground(Color.clear)
        }
      }
      .listRowSeparator(.hidden)
    }
    .themedListBG(theme.lists.bg)
    .navigationBarTitleDisplayMode(.inline)
    .task(id: subreddit.id) {
      if subreddit.data == nil && !infoRequested {
        infoRequested = true
        loadingInfo = true
        failedInfo = false
        await subreddit.refreshSubreddit()
        loadingInfo = false
        failedInfo = subreddit.data == nil
      }
    }
  }
}
//
//struct SubredditInfo_Previews: PreviewProvider {
//    static var previews: some View {
//        SubredditInfo()
//    }
//}
