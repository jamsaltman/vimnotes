import Foundation
import XCTest
@testable import Vimnotes

final class MessagePackStreamingTests: XCTestCase {
    func testFragmentedRedrawRetainsNestedCellsAndFollowingResponse() throws {
        let cells: [[Any]] = (0..<120).map { [$0.isMultiple(of: 2) ? "界" : "é", $0 % 8] }
        let lines: [[Any]] = (0..<80).map { [1, $0, 0, cells, false] }
        let event: [Any] = ["grid_line"] + lines
        let data = try MessagePack.encode([2, "redraw", [event, ["flush", []]]])
        // Stop in the flush event after the large cell array has already been read.
        var decoder = MessagePack.Decoder()
        let split = data.count - 2
        for start in stride(from: 0, to: split, by: 37) {
            decoder.append(data.subdata(in: start..<min(start + 37, split)))
            XCTAssertNil(try decoder.next())
        }
        decoder.append(data.suffix(from: split) + Data([0x93, 0x01, 0xc0, 0x01]))
        let rpc = try XCTUnwrap(try decoder.next() as? [Any])
        let redraw = try XCTUnwrap(rpc.last as? [[Any]])
        let grid = try XCTUnwrap(redraw.first)
        XCTAssertEqual(grid.count, lines.count + 1)
        for (index, entry) in grid.dropFirst().enumerated() {
            let row = try XCTUnwrap(entry as? [Any])
            XCTAssertEqual(row[1] as? Int, index)
            let decodedCells = try XCTUnwrap(row[3] as? [[Any]])
            XCTAssertEqual(decodedCells.count, cells.count)
            XCTAssertEqual(decodedCells.first?.first as? String, "界")
            XCTAssertEqual(decodedCells.last?.last as? Int, 7)
        }
        XCTAssertEqual(redraw.last?.first as? String, "flush")
        let response = try XCTUnwrap(try decoder.next() as? [Any])
        XCTAssertEqual(response.count, 3)
        XCTAssertTrue(response[1] is NSNull)
        XCTAssertNil(try decoder.next())
    }

    func testMapKeyAndItsPartialValueSurviveCompaction() throws {
        let content = Data(repeating: 0x5a, count: 70_000)
        let packet = try MessagePack.encode(["preview": [["text": content]]])
        var decoder = MessagePack.Decoder()
        for start in stride(from: 0, to: packet.count - 1, by: 113) {
            decoder.append(packet.subdata(in: start..<min(packet.count - 1, start + 113)))
            XCTAssertNil(try decoder.next())
        }
        decoder.append(packet.suffix(1))
        let result = try XCTUnwrap(try decoder.next() as? [String: [[String: Data]]])
        XCTAssertEqual(result["preview"]?.first?["text"], content)
    }
}
