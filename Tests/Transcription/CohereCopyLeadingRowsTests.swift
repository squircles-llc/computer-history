import CoreML
import Foundation
import XCTest

@testable import App

/// `CoherePipeline.copyLeadingRows` gives the values the array's own subscript gives, whatever
/// the array's strides and whether it holds Float32 or Float16.
final class CohereCopyLeadingRowsTests: XCTestCase {

    /// Whole numbers that Float16 holds exactly.
    private func value(row: Int, column: Int) -> Float {
        Float((row * 31 + column * 7) % 2048) - 1024
    }

    /// A `[1, rows, columns]` array with the given strides. The elements between the values
    /// are not numbers, so a copy that reads one of them does not compare equal.
    private func makeArray(rows: Int, columns: Int, strides: [Int], dataType: MLMultiArrayDataType) throws -> MLMultiArray {
        let count = strides[0]
        var plane = [Float](repeating: .nan, count: count)
        for row in 0..<rows {
            for column in 0..<columns { plane[row * strides[1] + column * strides[2]] = value(row: row, column: column) }
        }
        let elementSize = dataType == .float16 ? MemoryLayout<UInt16>.size : MemoryLayout<Float>.size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: count * elementSize, alignment: 64)
        if dataType == .float16 {
            Float16Conversion.fromFloat32(src: plane, dst: storage.bindMemory(to: UInt16.self, capacity: count), count: count)
        } else {
            storage.copyMemory(from: plane, byteCount: count * elementSize)
        }
        return try MLMultiArray(
            dataPointer: storage, shape: [1, rows, columns].map { NSNumber(value: $0) }, dataType: dataType,
            strides: strides.map { NSNumber(value: $0) }, deallocator: { $0.deallocate() })
    }

    private func subscripted(_ array: MLMultiArray, rows: Int, columns: Int) -> [Float] {
        (0..<rows).flatMap { row in (0..<columns).map { array[[0, row, $0] as [NSNumber]].floatValue } }
    }

    func testTheCopyMatchesTheSubscriptForEveryLayout() throws {
        let layouts: [(name: String, rows: Int, columns: Int, strides: [Int])] = [
            ("packed", 6, 5, [30, 5, 1]),
            ("padded rows", 6, 5, [192, 32, 1]),
            ("two columns, padded rows", 200, 2, [6400, 32, 1]),
            ("column-major", 6, 5, [30, 1, 6]),
        ]
        for layout in layouts {
            for dataType in [MLMultiArrayDataType.float32, .float16] {
                let array = try makeArray(rows: layout.rows, columns: layout.columns, strides: layout.strides, dataType: dataType)
                let rows = layout.rows - 2
                let copied = CoherePipeline.copyLeadingRows(array, rows: rows, columns: layout.columns)
                XCTAssertEqual(copied, subscripted(array, rows: rows, columns: layout.columns), "\(layout.name), \(dataType.rawValue)")
                XCTAssertEqual(copied.first, value(row: 0, column: 0))
                XCTAssertEqual(copied.last, value(row: rows - 1, column: layout.columns - 1))
            }
        }
    }

    func testOtherDataTypesAreReadThroughTheSubscript() throws {
        let array = try MLMultiArray(shape: [1, 6, 5], dataType: .double)
        for row in 0..<6 {
            for column in 0..<5 { array[[0, row, column] as [NSNumber]] = NSNumber(value: value(row: row, column: column)) }
        }
        XCTAssertEqual(CoherePipeline.copyLeadingRows(array, rows: 4, columns: 5), subscripted(array, rows: 4, columns: 5))
    }

    func testNoRowsGiveNoValues() throws {
        let array = try makeArray(rows: 2, columns: 5, strides: [32, 16, 1], dataType: .float32)
        XCTAssertEqual(CoherePipeline.copyLeadingRows(array, rows: 0, columns: 5), [])
    }
}
