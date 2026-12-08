import Foundation
import XCTest
@testable import SpotifyLite

final class SpotifyAPIClientTests: XCTestCase {
    override func tearDown() {
        APIURLProtocolStub.handler = nil
        super.tearDown()
    }

    func testCurrentUserAddsBearerTokenAndDecodesResponse() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: #"{"id":"test-user","display_name":"Test User","product":"premium"}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "access-token"))

        let user = try await api.currentUser()

        XCTAssertEqual(user.id, "test-user")
        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/me")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
    }

    func testSearchUsesStableTypeOrderAnd2026Limit() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: #"{"tracks":{"items":[],"next":null},"artists":{"items":[],"next":null}}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        _ = try await api.search("massive attack", types: [.track, .artist])

        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(recorder.requests.first?.url), resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        XCTAssertEqual(components.path, "/v1/search")
        XCTAssertEqual(query["q"], "massive attack")
        XCTAssertEqual(query["type"], "artist,track")
        XCTAssertEqual(query["limit"], "10")
    }

    func testQuotaExceededIsDistinctAndNeverRetried() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(
                status: 429,
                headers: ["Retry-After": "1"],
                body: #"{"error":{"status":429,"message":"Developer quota reached","reason":"QUOTA_EXCEEDED"}}"#
            )
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let sleepRecorder = APISleepRecorder()
        let api = makeAPI(
            authorizer: APIMockAuthorizer(token: "token"),
            sleeper: { await sleepRecorder.record($0) }
        )

        do {
            _ = try await api.currentUser()
            XCTFail("Expected quotaExceeded")
        } catch let error as SpotifyAPIError {
            XCTAssertEqual(error, .quotaExceeded(message: "Developer quota reached"))
        }
        XCTAssertEqual(recorder.requests.count, 1)
        let recordedSleeps = await sleepRecorder.values
        XCTAssertEqual(recordedSleeps, [])
    }

    func testReadRateLimitHonorsRetryAfterThenRetries() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 429, headers: ["Retry-After": "2"], body: #"{"error":{"status":429,"message":"Slow down"}}"#),
            .init(status: 200, body: #"{"id":"test-user"}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let sleepRecorder = APISleepRecorder()
        let api = makeAPI(
            authorizer: APIMockAuthorizer(token: "token"),
            sleeper: { await sleepRecorder.record($0) }
        )

        _ = try await api.currentUser()

        XCTAssertEqual(recorder.requests.count, 2)
        let recordedSleeps = await sleepRecorder.values
        XCTAssertEqual(recordedSleeps, [2])
    }

    func testMutationRateLimitIsNotRetried() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 429, headers: ["Retry-After": "3"], body: #"{"error":{"status":429,"message":"Slow down"}}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        do {
            try await api.pause(on: "device")
            XCTFail("Expected rateLimited")
        } catch let error as SpotifyAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfter: 3, message: "Slow down"))
        }
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testUnauthorizedResponseForcesOneRefreshAndRetriesOnce() async throws {
        let recorder = APIRequestRecorder { request, index in
            if index == 0 {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer old")
                return .init(status: 401, body: #"{"error":{"status":401,"message":"Expired"}}"#)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new")
            return .init(status: 200, body: #"{"id":"test-user"}"#)
        }
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let authorizer = APIMockAuthorizer(token: "old", refreshedToken: "new")
        let api = makeAPI(authorizer: authorizer)

        _ = try await api.currentUser()

        let refreshCount = await authorizer.refreshCount
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(recorder.requests.count, 2)
    }

    func testRecentlyPlayedFollowsNextAndSkipsMalformedItems() async throws {
        let pageOne = #"{"items":[{"track":{"id":"one","name":"One","uri":"spotify:track:one","duration_ms":100,"explicit":false,"artists":[]}},null],"next":"https://unit.test/v1/me/tracks?offset=2"}"#
        let pageTwo = #"{"items":[{"track":{"id":"two","name":"Two","uri":"spotify:track:two","duration_ms":200,"explicit":false,"artists":[]}}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: pageOne),
            .init(status: 200, body: pageTwo)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let tracks = try await api.recentlyPlayed()

        XCTAssertEqual(tracks.map(\.id), ["one", "two"])
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(recorder.requests.last?.url?.query, "offset=2")
    }

    func testMostRecentlyPlayedReadsPlayedAtAndContext() async throws {
        let body = #"{"items":[{"track":{"id":"one","name":"One","uri":"spotify:track:one","duration_ms":100,"explicit":false,"artists":[]},"played_at":"2026-11-17T08:30:15.123Z","context":{"uri":"spotify:playlist:mix"}}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [.init(status: 200, body: body)])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let recent = try await api.mostRecentlyPlayed()

        XCTAssertEqual(recent?.track.id, "one")
        XCTAssertEqual(recent?.contextURI, "spotify:playlist:mix")
        XCTAssertEqual(recent?.playedAt.timeIntervalSince1970 ?? 0, 1_794_904_215.123, accuracy: 0.001)
        XCTAssertEqual(recorder.requests.first?.url?.query, "limit=1")
    }

    func testSavedTracksPageReturnsImmediatelyWithoutFollowingNext() async throws {
        let pageOne = #"{"items":[{"track":{"id":"one","name":"One","uri":"spotify:track:one","duration_ms":100,"explicit":false,"artists":[]}}],"next":"https://unit.test/v1/me/tracks?offset=50"}"#
        let pageTwo = #"{"items":[{"track":{"id":"two","name":"Two","uri":"spotify:track:two","duration_ms":200,"explicit":false,"artists":[]}}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: pageOne),
            .init(status: 200, body: pageTwo)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let first = try await api.savedTracksPage(after: nil)

        XCTAssertEqual(first.items.map(\.id), ["one"])
        XCTAssertEqual(first.next?.query, "offset=50")
        XCTAssertEqual(recorder.requests.count, 1)

        let second = try await api.savedTracksPage(after: first.next)

        XCTAssertEqual(second.items.map(\.id), ["two"])
        XCTAssertNil(second.next)
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(recorder.requests.last?.url?.query, "offset=50")
    }

    func testCurrentUserPlaylistsDecodesOwnerMetadataForHomeClassification() async throws {
        let body = #"{"items":[{"id":"discover","name":"Discover Weekly","uri":"spotify:playlist:discover","description":"Your weekly mixtape","images":[],"owner":{"id":"spotify","display_name":"Spotify"}}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [.init(status: 200, body: body)])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let playlists = try await api.currentUserPlaylists()

        XCTAssertEqual(playlists.first?.id, "discover")
        XCTAssertEqual(playlists.first?.owner, SpotifyPlaylistOwner(id: "spotify", displayName: "Spotify"))
        XCTAssertEqual(recorder.requests.first?.url?.path, "/v1/me/playlists")
    }

    func testPlaybackQueueDecodesCurrentAndUpcomingTracksLossTolerantly() async throws {
        let body = #"{"currently_playing":{"id":"now","name":"Now","uri":"spotify:track:now","duration_ms":100,"explicit":false,"artists":[]},"queue":[{"id":"next","name":"Next","uri":"spotify:track:next","duration_ms":200,"explicit":false,"artists":[]},null,{"type":"episode"}]}"#
        let recorder = APIRequestRecorder(responses: [.init(status: 200, body: body)])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let queue = try await api.playbackQueue()

        XCTAssertEqual(queue.currentlyPlaying?.id, "now")
        XCTAssertEqual(queue.upcoming.map(\.id), ["next"])
        XCTAssertEqual(recorder.requests.first?.url?.path, "/v1/me/player/queue")
    }

    func testPlaybackStateRetainsContextNeededForSessionRecovery() async throws {
        let body = #"{"device":{"id":"local","is_active":false,"is_private_session":false,"is_restricted":false,"name":"This Mac","type":"computer","supports_volume":true},"repeat_state":"context","shuffle_state":true,"is_playing":false,"progress_ms":42000,"context":{"uri":"spotify:playlist:session"},"item":{"id":"track","name":"Track","uri":"spotify:track:track","duration_ms":180000,"explicit":false,"artists":[]}}"#
        let recorder = APIRequestRecorder(responses: [.init(status: 200, body: body)])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let playback = try await api.playbackState()

        XCTAssertEqual(playback?.contextURI, "spotify:playlist:session")
        XCTAssertEqual(playback?.progressMS, 42_000)
        XCTAssertEqual(playback?.item?.uri, "spotify:track:track")
    }

    func testStartPlaybackEncodesPositionWithContextInSingleRequest() async throws {
        let recorder = APIRequestRecorder(responses: [.init(status: 204, body: "")])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        try await api.play(
            .context(
                uri: "spotify:playlist:session",
                offsetURI: "spotify:track:track",
                positionMS: 42_000
            ),
            on: "fresh-device"
        )

        let request = try XCTUnwrap(recorder.requests.first)
        let body = try XCTUnwrap(requestBodyData(request))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let offset = try XCTUnwrap(json["offset"] as? [String: Any])
        XCTAssertEqual(request.url?.path, "/v1/me/player/play")
        XCTAssertEqual(request.url?.query, "device_id=fresh-device")
        XCTAssertEqual(json["context_uri"] as? String, "spotify:playlist:session")
        XCTAssertEqual(json["position_ms"] as? Int, 42_000)
        XCTAssertEqual(offset["uri"] as? String, "spotify:track:track")
    }

    private func requestBodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }

    func testPlaylistDetailLoadsMetadataAndAllItemPagesLossTolerantly() async throws {
        let detail = #"{"id":"playlist","name":"Updated name","uri":"spotify:playlist:playlist","description":"Detail description","images":[],"items":{"items":[{"item":{"id":"one","name":"One","uri":"spotify:track:one","duration_ms":100,"explicit":false,"artists":[]}},null,{"item":null}],"next":"https://unit.test/v1/playlists/playlist/items?offset=3"}}"#
        let nextPage = #"{"items":[{"item":{"id":"two","name":"Two","uri":"spotify:track:two","duration_ms":200,"explicit":false,"artists":[]}},"unavailable"],"next":null}"#
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: detail),
            .init(status: 200, body: nextPage)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let result = try await api.playlistDetail(for: playlistSummary())

        XCTAssertEqual(result.itemAccess, .available)
        XCTAssertEqual(result.summary.name, "Updated name")
        XCTAssertEqual(result.summary.description, "Detail description")
        XCTAssertEqual(result.tracks.map(\.id), ["one", "two"])
        XCTAssertEqual(recorder.requests.map { $0.url?.path }, [
            "/v1/playlists/playlist",
            "/v1/playlists/playlist/items"
        ])
    }

    func testArtistDiscographyFollowsPagesAndSplitsAlbumsFromSingles() async throws {
        let first = #"{"items":[{"id":"25","name":"25","uri":"spotify:album:25","album_type":"album","artists":[],"images":[],"release_date":"2015-11-20"},"unavailable"],"next":"https://unit.test/v1/artists/adele/albums?offset=10"}"#
        let second = #"{"items":[{"id":"easy","name":"Easy On Me","uri":"spotify:album:easy","album_type":"single","artists":[],"images":[],"release_date":"2021-10-14"},{"id":"25","name":"25","uri":"spotify:album:25","album_type":"album","artists":[],"images":[]}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: first),
            .init(status: 200, body: second)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let result = try await api.artistDiscography(artistID: "adele")

        XCTAssertEqual(result.albums.map(\.id), ["25"])
        XCTAssertEqual(result.singles.map(\.id), ["easy"])
        XCTAssertEqual(result.albums.first?.releaseYear, "2015")
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(recorder.requests.first?.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/v1/artists/adele/albums")
        XCTAssertEqual(components.queryItems?.first { $0.name == "include_groups" }?.value, "album,single")
        XCTAssertEqual(components.queryItems?.first { $0.name == "limit" }?.value, "10")
        XCTAssertEqual(recorder.requests.count, 2)
    }

    func testAlbumDetailFollowsTrackPagesAndAttachesTheAlbum() async throws {
        let album = #"{"id":"25","name":"25","uri":"spotify:album:25","album_type":"album","artists":[{"id":"adele","name":"Adele"}],"images":[],"release_date":"2015-11-20","tracks":{"items":[{"id":"hello","name":"Hello","uri":"spotify:track:hello","duration_ms":295000,"explicit":false,"artists":[]},null],"next":"https://unit.test/v1/albums/25/tracks?offset=1"}}"#
        let nextPage = #"{"items":[{"id":"skyfall","name":"Send My Love","uri":"spotify:track:send","duration_ms":223000,"explicit":false,"artists":[]}],"next":null}"#
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: album),
            .init(status: 200, body: nextPage)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let result = try await api.albumDetail(id: "25")

        XCTAssertEqual(result.album.name, "25")
        XCTAssertEqual(result.album.albumType, "album")
        XCTAssertEqual(result.tracks.map(\.id), ["hello", "skyfall"])
        XCTAssertEqual(result.tracks.map { $0.album?.id }, ["25", "25"])
        XCTAssertEqual(recorder.requests.map { $0.url?.path }, ["/v1/albums/25", "/v1/albums/25/tracks"])
    }

    func testPlaylistDetailReturnsRestrictedStateForDevelopmentMode403() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 403, body: #"{"error":{"status":403,"message":"Only owned or collaborative playlists are available"}}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))
        let summary = playlistSummary()

        let result = try await api.playlistDetail(for: summary)

        XCTAssertEqual(result.summary, summary)
        XCTAssertEqual(result.tracks, [])
        XCTAssertEqual(result.itemAccess, .restricted)
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testPlaylistDetailWithoutItemsReturnsRestrictedMetadata() async throws {
        let recorder = APIRequestRecorder(responses: [
            .init(status: 200, body: #"{"id":"playlist","name":"Visible metadata","uri":"spotify:playlist:playlist","images":[]}"#)
        ])
        APIURLProtocolStub.handler = { try recorder.respond(to: $0) }
        let api = makeAPI(authorizer: APIMockAuthorizer(token: "token"))

        let result = try await api.playlistDetail(for: playlistSummary())

        XCTAssertEqual(result.summary.name, "Visible metadata")
        XCTAssertEqual(result.itemAccess, .restricted)
    }

    private func makeAPI(
        authorizer: some SpotifyAuthorizing,
        sleeper: @escaping SpotifyAPIClient.Sleeper = { _ in }
    ) -> SpotifyAPIClient {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [APIURLProtocolStub.self]
        let session = URLSession(configuration: sessionConfiguration)
        var configuration = SpotifyAPIClient.Configuration()
        configuration.baseURL = URL(string: "https://unit.test/v1/")!
        configuration.maximumRateLimitRetries = 2
        return SpotifyAPIClient(
            authorizer: authorizer,
            session: session,
            configuration: configuration,
            sleeper: sleeper,
            jitter: { 0 }
        )
    }

    private func playlistSummary() -> SpotifyPlaylistSummary {
        SpotifyPlaylistSummary(
            id: "playlist",
            name: "Fallback name",
            uri: "spotify:playlist:playlist",
            description: "Fallback description",
            images: [],
            owner: nil
        )
    }
}

private actor APIMockAuthorizer: SpotifyAuthorizing {
    private var token: String
    private let refreshedToken: String
    private(set) var refreshCount = 0

    init(token: String, refreshedToken: String = "refreshed") {
        self.token = token
        self.refreshedToken = refreshedToken
    }

    func beginAuthorization() async throws {}
    func validAccessToken() async throws -> String { token }
    func signOut() async throws {}

    func refreshAccessToken() async throws -> String {
        refreshCount += 1
        token = refreshedToken
        return refreshedToken
    }
}

private actor APISleepRecorder {
    private(set) var values: [TimeInterval] = []
    func record(_ value: TimeInterval) { values.append(value) }
}

private struct APIStubResponse: Sendable {
    let status: Int
    var headers: [String: String] = [:]
    let body: String
}

private final class APIRequestRecorder: @unchecked Sendable {
    typealias Responder = @Sendable (URLRequest, Int) throws -> APIStubResponse

    private let lock = NSLock()
    private var storedRequests: [URLRequest] = []
    private let responder: Responder

    init(responses: [APIStubResponse]) {
        self.responder = { _, index in
            guard responses.indices.contains(index) else { throw URLError(.badServerResponse) }
            return responses[index]
        }
    }

    init(responder: @escaping Responder) {
        self.responder = responder
    }

    var requests: [URLRequest] {
        lock.withLock { storedRequests }
    }

    func respond(to request: URLRequest) throws -> APIStubResponse {
        let index = lock.withLock {
            let index = storedRequests.count
            storedRequests.append(request)
            return index
        }
        return try responder(request, index)
    }
}

private final class APIURLProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> APIStubResponse)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let stub = try handler(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)
            else { throw URLError(.badServerResponse) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
