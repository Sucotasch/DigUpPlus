// `digup engine-updates`: checks the two upstream pieces the embedding engine is pinned to — the llama.cpp build and
// the EmbeddingGemma 2 GGUF files. Run only when the person presses Check for Updates (no background network calls).
import DigUpKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LlamaRuntime

private final class EngineFetchBox: @unchecked Sendable {
    let lock = NSLock()
    let semaphore = DispatchSemaphore(value: 0)
    var data: Data?
    var problem: String?

    func finish(data: Data?, problem: String?) {
        lock.lock()
        self.data = data
        self.problem = problem
        lock.unlock()
        semaphore.signal()
    }

    func result() -> (Data?, String?) {
        lock.lock()
        defer { lock.unlock() }
        return (data, problem)
    }
}

private func fetchEngineData(_ url: URL, accept: String = "application/json", timeout: TimeInterval = 10) throws -> Data {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.setValue("DigUpPlus", forHTTPHeaderField: "User-Agent")
    request.setValue(accept, forHTTPHeaderField: "Accept")
    let box = EngineFetchBox()
    let task = URLSession.shared.dataTask(with: request) { data, response, error in
        if let error {
            box.finish(data: nil, problem: error.localizedDescription)
        } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            box.finish(data: nil, problem: "HTTP \(http.statusCode)")
        } else {
            box.finish(data: data ?? Data(), problem: nil)
        }
    }
    task.resume()
    if box.semaphore.wait(timeout: .now() + timeout + 2) == .timedOut {
        task.cancel()
        throw CLIError("the network check timed out")
    }
    let (data, problem) = box.result()
    if let problem { throw CLIError(problem) }
    guard let data else { throw CLIError("no answer from the network") }
    return data
}

private func fetchEngineJSON(_ url: URL, timeout: TimeInterval = 10) throws -> Any {
    let data = try fetchEngineData(url, timeout: timeout)
    do {
        return try JSONSerialization.jsonObject(with: data)
    } catch {
        throw CLIError("the answer wasn't JSON")
    }
}

private func buildNumber(_ tag: String) -> Int? {
    guard tag.hasPrefix("b"), let value = Int(tag.dropFirst()) else { return nil }
    return value
}

func engineUpdates(_ args: Arguments) throws -> Int32 {
    var errors: [String] = []
    var runtime: [String: Any] = ["current": LlamaEmbedder.buildTag]
    do {
        // The releases Atom feed has no API rate limit (the anonymous GitHub API returns 403 after 60 calls from an IP).
        let url = URL(string: "https://github.com/ggml-org/llama.cpp/releases.atom")!
        let data = try fetchEngineData(url, accept: "application/atom+xml")
        let xml = String(decoding: data, as: UTF8.self)
        var newestTag: String?
        var newestNumber = -1
        for entry in xml.components(separatedBy: "<entry>").dropFirst() {
            guard let start = entry.range(of: "<title>"),
                  let end = entry.range(of: "</title>", range: start.upperBound..<entry.endIndex) else { continue }
            let title = entry[start.upperBound..<end.lowerBound]
            guard let token = title.split(whereSeparator: { $0 == ":" || $0.isWhitespace }).first,
                  let number = buildNumber(String(token)), number > newestNumber else { continue }
            newestTag = String(token)
            newestNumber = number
        }
        if let newestTag {
            let currentNumber = buildNumber(LlamaEmbedder.buildTag) ?? -1
            runtime["latest"] = newestTag
            runtime["updateAvailable"] = newestNumber > currentNumber
            runtime["url"] = "https://github.com/ggml-org/llama.cpp/releases/tag/\(newestTag)"
        } else {
            errors.append("runtime: no llama.cpp build tags in the release feed")
        }
    } catch {
        runtime["error"] = "\(error)"
        errors.append("runtime: \(error)")
    }

    var model: [String: Any] = ["current": ModelFiles.revision, "repository": ModelFiles.repository]
    do {
        let repo = ModelFiles.repository
        let infoURL = URL(string: "https://huggingface.co/api/models/\(repo)")!
        let info = try fetchEngineJSON(infoURL) as? [String: Any] ?? [:]
        let treeURL = URL(string: "https://huggingface.co/api/models/\(repo)/tree/main")!
        let tree = try fetchEngineJSON(treeURL) as? [[String: Any]] ?? []
        var changed: [String] = []
        for file in ModelFiles.all {
            guard let entry = tree.first(where: { ($0["path"] as? String) == file.name }) else {
                changed.append(file.name)
                continue
            }
            let size = (entry["size"] as? NSNumber)?.int64Value
            let oid = (entry["lfs"] as? [String: Any])?["oid"] as? String
            let accepted = file.name == ModelFiles.compatibleMedia.name
                ? [file, ModelFiles.compatibleMedia] : [file]
            if !accepted.contains(where: { $0.bytes == size && $0.sha256 == oid }) { changed.append(file.name) }
        }
        if let latest = info["sha"] as? String {
            model["latest"] = latest
            model["updateAvailable"] = !changed.isEmpty
            model["changedFiles"] = changed
            model["url"] = "https://huggingface.co/\(repo)/commits/main"
        } else {
            model["error"] = "no revision in the Hugging Face answer"
            errors.append("model: no revision in the Hugging Face answer")
        }
    } catch {
        model["error"] = "\(error)"
        errors.append("model: \(error)")
    }
    emit(["event": "engine-updates", "runtime": runtime, "model": model, "errors": errors])
    return 0
}
