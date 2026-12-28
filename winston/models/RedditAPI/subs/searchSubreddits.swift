//
//  search_subreddits.swift
//  winston
//
//  Created by Igor Marcossi on 10/07/23.
//

import Foundation
import Alamofire

extension RedditAPI {
  func searchSubreddits(_ query: String) async -> [SubredditData]? {
    await searchSubredditsPage(query)?.communities
  }
  
  func searchSubredditsPage(_ query: String, after: String? = nil) async -> (communities: [SubredditData], after: String?)? {
    let params = SearchSubredditPayload(q: query, after: after ?? "")
    switch await self.doRequest("\(RedditAPI.redditApiURLBase)/subreddits/search.json", method: .get, params: params, paramsLocation: .queryString, decodable: Listing<SubredditData>.self, webSessionAuth: .cookie())  {
    case .success(let data):
      guard let listing = data.data else { return nil }
      return (listing.children?.compactMap { $0.data } ?? [], listing.after)
    case .failure(let error):
      print(error)
      return nil
    }
  }
  
  struct SearchSubredditPayload: Codable {
    var count = 0
    var limit = 100
    var show = "all"
    var q: String
    var after = ""
    var search_query_id = UUID().uuidString
    var typeahead_active = false
    var sr_detail = true
    var sort = "relevance"
    var raw_json = 1
    
    init(q: String, after: String) {
      self.q = q
      self.after = after
    }
  }
}

