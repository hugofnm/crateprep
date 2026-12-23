import Foundation
import Testing
@testable import CratePrepCore

@Suite struct SoulseekTests {
    @Test func decodesSlskdSearch() throws {
        let json = #"""
        {"id":"5f0c","searchText":"a b","state":"Completed, TimedOut","isComplete":true,"responses":[
          {"username":"dj","hasFreeUploadSlot":true,"uploadSpeed":1000,"queueLength":0,"files":[
            {"code":1,"extension":"flac","filename":"Music\\a\\b.flac","size":123,"length":200,"bitDepth":16,"sampleRate":44100}]}]}
        """#
        let search = try JSONDecoder().decode(SlskdSearchResponse.self, from: Data(json.utf8))
        #expect(search.isCompleted)
        let peer = try #require(search.responses?.first)
        #expect(peer.hasFreeUploadSlot == true)
        #expect(peer.files?.first?.fileExtension == "flac")
    }

    @Test func recognizesRunningSearch() throws {
        let search = try JSONDecoder().decode(SlskdSearchResponse.self, from: Data(#"{"id":"1","state":"InProgress"}"#.utf8))
        #expect(!search.isCompleted)
    }
}
