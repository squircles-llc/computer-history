import Foundation

/// The folder of the checkout the tests were built from, for the tests that read its files:
/// the sources, the string catalogs and the scripts.
///
/// The scheme gives it to the test process as `REPOSITORY_FOLDER`. A path the compiler writes
/// into the test binary (`#filePath`) does not name it: a build that shares compiled results
/// between checkouts maps each checkout's folder to one name that stands for any of them.
enum RepositoryFolder {
    static let url: URL = {
        guard let path = ProcessInfo.processInfo.environment["REPOSITORY_FOLDER"], !path.isEmpty else {
            preconditionFailure("The scheme's test action sets REPOSITORY_FOLDER to the project's folder.")
        }
        return URL(filePath: path, directoryHint: .isDirectory)
    }()
}
