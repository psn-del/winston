//
//  InboxNotification.swift
//  winston
//
//  Created by Igor Marcossi on 10/07/23.
//

import SwiftUI
import Defaults

struct MessageLink: View {
  @State private var pressed = false
  var message: Message
  
  private func destination(for data: MessageData) -> Router.NavDest? {
    guard let subreddit = data.subreddit, let context = data.context, let postID = getPostId(from: context) else {
      return nil
    }
    if let parentID = data.parent_id {
      let actualParentID = parentID.hasPrefix("t3_") ? (data.name ?? parentID) : parentID
      return .reddit(.postHighlighted(Post(id: postID, subID: subreddit), actualParentID))
    }
    return .reddit(.post(Post(id: postID, subID: subreddit)))
  }
  
  var body: some View {
    if let data = message.data {
      let author = data.author ?? "someone"
      let subredditSuffix = data.subreddit.map { " in **r/\($0)**" } ?? ""
      let isPostReply = data.type == "post_reply"
      let isMention = data.type == "username_mention"
      let isMessage = data.type == "message" || data.type == "modmail"
      let headline: String = {
        if isPostReply { return "**u/\(author)** commented on your post\(subredditSuffix)" }
        if isMention { return "**u/\(author)** mentioned you\(subredditSuffix)" }
        if isMessage { return "**u/\(author)** sent you a message" }
        return "**u/\(author)** replied to your comment\(subredditSuffix)"
      }()
      let iconName: String = isPostReply ? "message.circle.fill" : isMention ? "at.circle.fill" : isMessage ? "envelope.fill" : "arrowshape.turn.up.left.circle.fill"
      let iconColor: Color = isPostReply ? Color.accentColor : isMention ? .orange : isMessage ? .blue : .green
      let dest = destination(for: data)
      
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: iconName)
          .fontSize(24, .bold)
          .foregroundColor(iconColor)
        VStack(alignment: .leading, spacing: 3) {
          if isMessage, let subject = data.subject, !subject.isEmpty {
            Text(subject)
              .fontSize(16, .semibold)
              .lineLimit(1)
          }
          Text(headline)
            .fontSize(15)
            .fixedSize(horizontal: false, vertical: true)
          Text((data.body ?? "").md()).lineLimit(2).fontSize(15).opacity(0.75)
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, alignment: .topLeading)
      .themedListRowLikeBG()
      .mask(RR(20, .black))
      .allowsHitTesting(false)
      .compositingGroup()
      .opacity(!(data.new ?? false) ? 0.65 : 1)
      .swipyActions(pressing: $pressed, onTap: {
        if let dest = dest {
          Nav.to(dest)
        }
      }, rightActionIcon: !(data.new ?? false) ? "eye.slash.fill" : "eye.fill", rightActionHandler: {
        Task(priority: .background) {
          await message.toggleRead()
        }
      })
    }
  }
}

//struct InboxNotification_Previews: PreviewProvider {
//    static var previews: some View {
//        InboxNotification()
//    }
//}
