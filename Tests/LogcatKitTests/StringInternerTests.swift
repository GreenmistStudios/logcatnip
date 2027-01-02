import Testing
@testable import LogcatKit

@Suite struct StringInternerTests {
    private func storage(of string: String) -> UnsafeRawPointer? {
        var string = string
        return string.withUTF8 { UnsafeRawPointer($0.baseAddress) }
    }

    /// A fresh heap string, as a parser makes one.
    private func fresh(_ text: String) -> String {
        String(decoding: Array(text.utf8), as: UTF8.self)
    }

    @Test func repeatedLongStringsShareStorage() {
        var interner = StringInterner()
        let first = interner.intern(fresh("ActivityTaskManager"))
        let second = interner.intern(fresh("ActivityTaskManager"))
        #expect(first == second)
        #expect(storage(of: first) == storage(of: second))
        #expect(interner.count == 1)
    }

    @Test func equalButDifferentlyEncodedStringsKeepTheirBytes() {
        var interner = StringInterner()
        _ = interner.intern("NetworkScheduler.Caf\u{E9}")
        let decomposed = interner.intern("NetworkScheduler.Cafe\u{301}")
        #expect(Array(decomposed.utf8) == Array("NetworkScheduler.Cafe\u{301}".utf8))
    }

    @Test func shortStringsAreNotPooled() {
        var interner = StringInterner()
        #expect(interner.intern(fresh("OkHttp")) == "OkHttp")
        #expect(interner.count == 0)
    }

    @Test func stopsGrowingAtTheLimit() {
        var interner = StringInterner(limit: 2)
        for index in 0..<5 {
            #expect(interner.intern(fresh("NetworkScheduler.Service\(index)")) == "NetworkScheduler.Service\(index)")
        }
        #expect(interner.count == 2)
        let pooled = interner.intern(fresh("NetworkScheduler.Service1"))
        #expect(storage(of: pooled) == storage(of: interner.intern(fresh("NetworkScheduler.Service1"))))
    }
}
