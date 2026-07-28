import Foundation

/// Builds a NULL-terminated C string array (`char **`) from a Swift `[String]` and
/// hands it to `body`.
///
/// `posix_spawn` expects both `argv` and `envp` as `char *[]` terminated by a `NULL`
/// pointer, and every pointer must stay alive for the duration of the call. This helper
/// owns that lifetime: each string is duplicated with `strdup`, the buffer is
/// NULL-terminated, and everything is freed when `body` returns — so the pointers are
/// valid *only* inside `body`. Do not let them escape.
///
/// This is the single most error-prone piece of the spawn layer, so it lives on its own
/// and is tested in isolation.
func withCStringArray<R>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> R
) rethrows -> R {
    let buffer = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(
        capacity: strings.count + 1
    )
    for (index, string) in strings.enumerated() {
        buffer[index] = strdup(string)
    }
    buffer[strings.count] = nil
    defer {
        for index in 0..<strings.count {
            free(buffer[index])
        }
        buffer.deallocate()
    }
    return try body(buffer)
}
