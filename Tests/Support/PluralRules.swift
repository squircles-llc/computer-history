import Foundation

/// The plural categories of a language (CLDR's `one`, `few`, `other`…), as the system's ICU
/// gives them: the forms a translation of a count must have.
enum PluralRules {
    private typealias Open = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<Int32>) -> OpaquePointer?
    private typealias Keywords = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int32>) -> OpaquePointer?
    private typealias Next = @convention(c) (OpaquePointer, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>) -> UnsafePointer<CChar>?
    private typealias Close = @convention(c) (OpaquePointer) -> Void

    static func categories(of language: String) -> [String] {
        guard let icu = dlopen("/usr/lib/libicucore.A.dylib", RTLD_NOW),
              let open = dlsym(icu, "uplrules_open"), let keywords = dlsym(icu, "uplrules_getKeywords"),
              let next = dlsym(icu, "uenum_next"), let closeEnumeration = dlsym(icu, "uenum_close"), let closeRules = dlsym(icu, "uplrules_close")
        else { return [] }
        var status: Int32 = 0
        let locale = Locale(identifier: language).identifier(.icu)
        guard let rules = unsafeBitCast(open, to: Open.self)(locale, &status), status <= 0 else { return [] }
        defer { unsafeBitCast(closeRules, to: Close.self)(rules) }
        guard let list = unsafeBitCast(keywords, to: Keywords.self)(rules, &status), status <= 0 else { return [] }
        defer { unsafeBitCast(closeEnumeration, to: Close.self)(list) }
        var found: [String] = []
        while let keyword = unsafeBitCast(next, to: Next.self)(list, nil, &status), status <= 0 {
            found.append(String(cString: keyword))
        }
        return found.sorted()
    }
}
