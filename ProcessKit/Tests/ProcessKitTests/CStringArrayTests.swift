import Foundation
import Testing

@testable import ProcessKit

@Suite("CStringArray")
struct CStringArrayTests {

    /// Reads a `char **` back into `[String]`, stopping at the NULL terminator.
    private func readBack(
        _ pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    ) -> [String] {
        var result: [String] = []
        var index = 0
        while let element = pointer[index] {
            result.append(String(cString: element))
            index += 1
        }
        return result
    }

    @Test("round-trips a simple array")
    func simpleRoundTrip() {
        withCStringArray(["/bin/zsh", "-l", "-i", "-c", "echo hi"]) { pointer in
            #expect(readBack(pointer) == ["/bin/zsh", "-l", "-i", "-c", "echo hi"])
        }
    }

    @Test("is NULL-terminated at the expected index")
    func nullTerminated() {
        let input = ["a", "bb", "ccc"]
        withCStringArray(input) { pointer in
            #expect(pointer[input.count] == nil)
        }
    }

    @Test("preserves values containing '=' — matters for envp entries")
    func preservesEquals() {
        let env = ["PATH=/usr/bin:/bin", "FOO=a=b=c", "EMPTY="]
        withCStringArray(env) { pointer in
            #expect(readBack(pointer) == env)
        }
    }

    @Test("handles an empty array — just a NULL terminator")
    func emptyArray() {
        withCStringArray([]) { pointer in
            #expect(pointer[0] == nil)
            #expect(readBack(pointer) == [])
        }
    }

    @Test("preserves empty strings and unicode")
    func emptyAndUnicode() {
        let input = ["", "café", "🚀", ""]
        withCStringArray(input) { pointer in
            #expect(readBack(pointer) == input)
        }
    }
}
