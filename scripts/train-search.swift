import Foundation

// Build a sparse logistic regression model from synthetic examples. Never read browser data.
@main struct TrainSearch {
    static func main() throws {
        let lines = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        var counts = [String: Int]()
        let samples = lines.split(separator: "\n").map { line -> ([String], Double) in
            let fields = line.split(separator: "\t")
            precondition(fields.count == 2 && ["ai", "web"].contains(fields[0]))
            let keys = SearchIntent.features(String(fields[1]))
            for key in keys { counts[key, default: 0] += 1 }
            return (keys, fields[0] == "ai" ? 1 : 0)
        }
        // Index recurring features once. Scale each update by feature frequency so
        // common terms and the intercept stay stable as the corpus grows.
        let keys = counts.keys.filter { counts[$0]! >= 2 }.sorted()
        let index = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
        let rows = samples.map { (features, label) in (features.compactMap { index[$0] }, label) }
        let steps = keys.map { 0.5 / (Double(counts[$0]!) + 1) }
        var weights = [Double](repeating: 0, count: keys.count)
        for _ in 0..<160 {
            var gradient = weights.map { -0.25 * $0 }
            for (indices, label) in rows {
                let score = indices.reduce(0.0) { $0 + weights[$1] }
                let error = label - 1 / (1 + exp(-score))
                for i in indices { gradient[i] += error }
            }
            for i in keys.indices { weights[i] += steps[i] * gradient[i] }
        }
        print("extension SearchIntent { static let weights: [String: Int] = [")
        for (key, weight) in zip(keys, weights) {
            print("    \(String(reflecting: key)): \(Int((weight * 100).rounded())),")
        }
        print("] }")
    }
}
