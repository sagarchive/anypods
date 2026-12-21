import Testing
@testable import AnyPodsCore

@Suite struct ButtonGridTests {
    private func shape(_ n: Int, _ limit: Int) -> [Int] { ButtonGrid.rows(n, maxPerRow: limit).map(\.count) }

    @Test func fitsInOneRowOrSplitsEvenly() {
        #expect(shape(3, 4) == [3])
        #expect(shape(4, 3) == [2, 2])        // never 3 + 1
        #expect(shape(6, 4) == [3, 3])
        #expect(shape(8, 5) == [4, 4])
        #expect(shape(9, 4) == [3, 3, 3])
        #expect(shape(10, 5) == [5, 5])
        #expect(shape(5, 3) == [3, 2])        // prime: rows differ by one, never a lone button
        #expect(shape(7, 4) == [4, 3])
        #expect(shape(0, 4).isEmpty)
        #expect(ButtonGrid.rows(5, maxPerRow: 3) == [0..<3, 3..<5])
    }
}
