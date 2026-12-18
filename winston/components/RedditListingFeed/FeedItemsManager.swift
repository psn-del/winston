//
//  FeedItemsManager.swift
//  winston
//
//  Created by Igor Marcossi on 26/01/24.
//

import SwiftUI
import Defaults
import Nuke

@Observable
class FeedItemsManager<S> {
    typealias ItemsFetchFn = (_ lastElementId: String?, _ sorting: S?, _ searchQuery: String?, _ flair: String?) async -> (entities: [RedditEntityType]?, after: String?)?
    
    enum DisplayMode: String { case loading, empty, items, endOfFeed, error }
    
    private var currentTask: Task<(), Never>? = nil
    var displayMode: DisplayMode = .loading
    var loadingPinned = false
    var pinnedPosts: [Post] = []
    var entities: [RedditEntityType] = []
    var loadedEntitiesIds: Set<String> = []
    var lastElementId: String? = nil
    var sorting: S? {
        willSet { withAnimation { displayMode = .loading } }
    }
    var searchQuery = Debouncer("")
    var selectedFilter: ShallowCachedFilter? {
        willSet { withAnimation { displayMode = .loading } }
    }
    var chunkSize: Int
    private var onScreenEntities: [(entity: RedditEntityType, index: Int)] = []
    private var fetchFn: ItemsFetchFn
    private let bypassBlockingFilter: Bool
    private let prefetchRange = 2
    
    init(sorting: S?, bypassBlockingFilter: Bool = false, fetchFn: @escaping ItemsFetchFn) {
        self.sorting = sorting
        self.bypassBlockingFilter = bypassBlockingFilter
        self.fetchFn = fetchFn
        self.chunkSize = Defaults[.SubredditFeedDefSettings].chunkLoadSize
    }
    
    func fetchCaller(loadingMore: Bool) async {
        if !loadingMore, let currentTask, !currentTask.isCancelled {
            currentTask.cancel()
        }
        
        let searchQuery = selectedFilter?.type == .custom ? selectedFilter?.text : searchQuery.debounced.isEmpty ? nil : searchQuery.debounced
        let filter = selectedFilter?.type != .custom ? selectedFilter?.text : nil
        let maximumAutomaticPages = 8
        var cursor = loadingMore ? self.lastElementId : nil
        var fetchedPageCount = 0
        var visibleEntities: [RedditEntityType] = []
        var lastAfter: String? = cursor
        var reachedEnd = false
        var failed = false
        
        while fetchedPageCount < maximumAutomaticPages, !Task.isCancelled {
            guard let (fetchedEntities, after) = await fetchFn(cursor, sorting, searchQuery, filter), let fetchedEntities else {
                failed = true
                break
            }
            
            fetchedPageCount += 1
            let filteredEntities = bypassBlockingFilter ? fetchedEntities : await SubredditBlocker.shared.filter(fetchedEntities)
            visibleEntities.append(contentsOf: filteredEntities)
            lastAfter = after
            
            let pageEnded = fetchedEntities.count < chunkSize || after == nil || after == cursor
            if pageEnded {
                reachedEnd = true
                break
            }
            if !visibleEntities.isEmpty { break }
            cursor = after
        }
        
        if Task.isCancelled { return }
        
        if failed && visibleEntities.isEmpty {
            withAnimation { displayMode = .error }
            self.currentTask = nil
            return
        }
        
        if !loadingMore {
            let newLoadedEntitiesIds = Set(visibleEntities.map { $0.fullname })
            withAnimation {
                displayMode = visibleEntities.isEmpty ? .empty : reachedEnd ? .endOfFeed : .items
                entities = visibleEntities
                lastElementId = lastAfter
                loadedEntitiesIds = newLoadedEntitiesIds
            }
            self.currentTask = nil
            return
        }
        
        var newLoadedEntitiesIds = loadedEntitiesIds
        var newEntities = entities
        
        visibleEntities.forEach { ent in
            if newLoadedEntitiesIds.contains(ent.fullname) { return }
            newLoadedEntitiesIds.insert(ent.fullname)
            newEntities.append(ent)
        }
        
        DispatchQueue.main.async { [newEntities, newLoadedEntitiesIds] in
            withAnimation {
                if reachedEnd {
                    self.displayMode = .endOfFeed
                } else if newEntities.isEmpty {
                    self.displayMode = .empty
                } else {
                    self.displayMode = .items
                }
                self.entities = newEntities
                self.lastElementId = lastAfter
                self.loadedEntitiesIds = newLoadedEntitiesIds
            }
        }
        
        self.currentTask = nil
    }
    
    func elementAppeared(entity: RedditEntityType, index: Int) async {
        if displayMode != .endOfFeed, entities.count > 0, index >= entities.count - 7, currentTask == nil {
            self.currentTask = Task { await fetchCaller(loadingMore: true) }
        }
        
        let start = index - prefetchRange < 0 ? 0 : index - prefetchRange
        let end = index + (prefetchRange + 1) > entities.count ? entities.count : index + (prefetchRange + 1)
        let toPrefetch = start < end ? Array(entities[start..<end]) : []
        let reqs = getImgReqsFrom(toPrefetch)
        
        Post.prefetcher.startPrefetching(with: reqs)
    }
    
    func elementDisappeared(entity: RedditEntityType, index: Int) async {
        let reqs = getImgReqsFrom([entity])
        Post.prefetcher.stopPrefetching(with: reqs)
    }
    
    private func getImgReqsFrom(_ entities: [RedditEntityType]) -> [ImageRequest] {
        entities.reduce([] as [ImageRequest]) { partialResult, entity in
            var newPartial = partialResult
            switch entity {
            case .post(let post):
                if let avatarImgReq = post.winstonData?.avatarImageRequest {
                    newPartial.append(avatarImgReq)
                }
                if let extractedMedia = post.winstonData?.extractedMedia {
                    switch extractedMedia {
                    case .comment(let comment):
                        break
                    case .imgs(let imgsExtracted):
                        newPartial = newPartial + imgsExtracted.map { $0.request }
                    case .link(let link):
                        if let imgReq = link.imageReq {
                            newPartial.append(imgReq)
                        }
                        break
                    case .video(let video):
                        break
                    case .yt(let video):
                        newPartial.append(video.thumbnailRequest)
                    case .streamable(_):
                        break
                    case .repost(_):
                        break
                    case .post(_):
                        break
                    case .subreddit(_):
                        break
                    case .user(_):
                        break
                    }
                }
                break
            default: break
            }
            return newPartial
        }
    }
}
