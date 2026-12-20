import SampleKit

@main struct SnapshotWatch {
    static func main() async throws {
        let result = try await WatchDemo.run()
        print("Before notification: \(result.before)")
        print("Same handle:         \(result.retained)")
        print("Reopened:            \(result.reopened)")
    }
}
