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

struct TestReporter {
    private(set) var passed = 0
    private(set) var failed = 0

    mutating func ok(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
            print("ok \(passed) - \(label)")
        } else {
            fail(label)
        }
    }

    mutating func fail(_ label: String) {
        failed += 1
        print("FAIL - \(label)")
    }

    mutating func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        ok(actual == expected, "\(label) — got \(actual), expected \(expected)")
    }
}
