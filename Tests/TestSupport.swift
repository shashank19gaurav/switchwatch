import Foundation

/// Minimal synthetic-test harness for this slice. Nonzero failures make the
/// headless `--run-tests` mode exit nonzero.
final class AppTestRunner {
    private let suite: String
    private var checks = 0
    private(set) var failures = 0

    init(_ suite: String) {
        self.suite = suite
    }

    func ok(
        _ condition: Bool,
        _ label: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        checks += 1
        if condition {
            print("ok \(checks) - \(suite): \(label)")
        } else {
            failures += 1
            print("FAIL - \(suite): \(label) [\(file):\(line)]")
        }
    }

    func equal<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ label: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        ok(actual == expected, "\(label) — got \(actual), expected \(expected)", file: file, line: line)
    }

    func finish() -> Int {
        print("\(suite) tests: \(checks) checks, \(failures) failed")
        return failures
    }
}
