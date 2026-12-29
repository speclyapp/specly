import Foundation
import SpeclyCore
import SpeclyOpenAPI
import Testing

/// The spec a collection links with `openapi.source`: where it is, its first copy, and why that failed.
@Suite struct LinkedSpecTests {
    private struct Refused: Error, CustomStringConvertible { var description: String { "connect: Connection refused" } }

    private struct StubFetcher: SpecFetcher {
        let reply: @Sendable (FetchRequest) throws -> FetchResponse
        func fetch(_ request: FetchRequest) async throws -> FetchResponse { try reply(request) }
    }

    private static let specURL = URL(string: "http://localhost:3000/openapi.json")!
    private static let spec = Data(#"{"openapi":"3.1.0","info":{"title":"Shop","version":"1"},"paths":{"/items":{"get":{"responses":{"200":{"description":"OK"}}}}}}"#.utf8)

    private func failure(_ status: Int, _ body: Data = Data()) async -> SpecRefetchFailure? {
        let refetcher = SpecRefetcher(fetcher: StubFetcher { _ in FetchResponse(status: status, headers: [], body: body) })
        guard case let .failure(failure) = await refetcher.firstCopy(of: .url(Self.specURL)) else { return nil }
        return failure
    }

    @Test func resolvesEverySourceFormACollectionMayUse() {
        let root = URL(fileURLWithPath: "/tmp/shop", isDirectory: true)
        #expect(SpecSource(linked: " http://localhost:3000/openapi.json ", relativeTo: root) == .url(Self.specURL))
        #expect(SpecSource(linked: "HTTPS://api.example.com/spec", relativeTo: root)?.location.host == "api.example.com")
        #expect(SpecSource(linked: "../openapi.yaml", relativeTo: root)?.location.path == "/tmp/openapi.yaml")
        #expect(SpecSource(linked: "/srv/openapi.yaml", relativeTo: root)?.location.path == "/srv/openapi.yaml")
        #expect(SpecSource(linked: "file:///srv/openapi.yaml", relativeTo: root)?.location.path == "/srv/openapi.yaml")
        #expect(SpecSource(linked: "~/openapi.yaml", relativeTo: root)?.location.path.hasPrefix("/tmp") == false)
        #expect(SpecSource(linked: "  ", relativeTo: root) == nil)
        #expect(SpecSource(linked: "ftp://example.com/openapi.yaml", relativeTo: root) == nil)
    }

    @Test func firstCopyComesWithValidatorsForTheNextCheck() async throws {
        let refetcher = SpecRefetcher(fetcher: StubFetcher { request in
            // Nothing to compare with yet, so the request must not be conditional.
            #expect(!request.headers.contains { $0.name.lowercased().hasPrefix("if-") })
            return FetchResponse(status: 200, headers: [HTTPHeader("ETag", "\"v1\"")], body: Self.spec)
        })
        let copy = try await refetcher.firstCopy(of: .url(Self.specURL)).get()
        #expect(copy.parsed.spec.operations.map(\.path) == ["/items"])
        #expect(copy.validators.etag == "\"v1\"")
        #expect(copy.validators.contentHash == SpecValidators.hash(Self.spec))
    }

    @Test func failureNamesTheURLStatusAndError() async {
        let status = await failure(503)
        #expect(status?.kind == .httpStatus)
        #expect(status?.status == 503)
        #expect(status?.url == Self.specURL)

        let parse = await failure(200, Data("<html></html>".utf8))
        #expect(parse?.kind == .parse)
        #expect(parse?.url == Self.specURL)

        let refetcher = SpecRefetcher(fetcher: StubFetcher { _ in throw Refused() })
        guard case let .failure(network) = await refetcher.firstCopy(of: .url(Self.specURL)) else {
            Issue.record("a refused connection must fail")
            return
        }
        #expect(network.kind == .network)
        #expect(network.status == nil)
        #expect(network.detail == "connect: Connection refused")
    }

    @Test func missingFileFails() async {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/openapi.yaml")
        let refetcher = SpecRefetcher(fetcher: StubFetcher { _ in throw Refused() })
        guard case let .failure(failure) = await refetcher.firstCopy(of: .file(missing)) else {
            Issue.record("a missing file must fail")
            return
        }
        #expect(failure.kind == .fileUnreadable)
        #expect(failure.url == missing)
    }
}
