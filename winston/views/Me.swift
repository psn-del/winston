//
//  Me.swift
//  winston
//
//  Created by Igor Marcossi on 24/06/23.
//

import SwiftUI

struct Me: View {
  @State var router: Router
  
  init(router: Router) {
    self._router = .init(initialValue: router)
  }
  
  @State private var loading = false
  @State private var failed = false
  
  private func load(force: Bool) async {
    await MainActor.run {
      loading = true
      failed = false
    }
    let result = await RedditAPI.shared.fetchMe(force: force)
    await MainActor.run {
      loading = false
      failed = result == nil && RedditAPI.shared.me == nil
    }
  }
  
  var body: some View {
    NavigationStack(path: $router.fullPath) {
      Group {
        if let user = RedditAPI.shared.me {
          UserView(user: user)
            .id("me-user-view-\(user.id)")
        } else if loading {
          ProgressView()
            .progressViewStyle(.circular)
            .frame(maxWidth: .infinity, minHeight: .screenH - 200 )
        } else if failed {
          VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
              .fontSize(34, .semibold)
              .foregroundColor(.secondary)
            Text("Couldn't load your profile")
              .fontSize(19, .bold)
            Text("Check your connection and try again.")
              .fontSize(15, .medium)
              .foregroundColor(.secondary)
              .multilineTextAlignment(.center)
            Button("Try Again") {
              Task { await load(force: true) }
            }
            .buttonStyle(.actionOutlined)
          }
          .padding(.horizontal, 28)
          .frame(maxWidth: .infinity, minHeight: .screenH - 200 )
        } else {
          ProgressView()
            .progressViewStyle(.circular)
            .frame(maxWidth: .infinity, minHeight: .screenH - 200 )
        }
      }
      .attachViewControllerToRouter(tabID: .me)
      .injectInTabDestinations()
      .task {
        if RedditAPI.shared.me == nil {
          await load(force: true)
        }
      }
    }
//    .swipeAnywhere()
  }
}

//struct Me_Previews: PreviewProvider {
//  static var previews: some View {
//    Me()
//  }
//}
