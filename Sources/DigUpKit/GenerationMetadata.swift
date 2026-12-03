import Foundation

/// What an AI picture generator saved about how it made the picture. Only the positive prompt is indexed as words;
/// the whole thing is what the side pane shows and what the suggestions are drawn from.
public struct GenerationMetadata: Sendable, Equatable {
    public var source: String
    public var positive: String
    public var negative: String?
    public var params: String

    public init(source: String, positive: String, negative: String? = nil, params: String = "") {
        self.source = source
        self.positive = positive
        self.negative = negative
        self.params = params
    }
}

/// The prompt formats Image Sorter already reads, in its order: A1111 parameters, InvokeAI/SwarmUI/NovelAI/Grok
/// JSON, ComfyUI graphs (both the executed prompt and the UI workflow), then a substantial plain EXIF field.
enum GenerationParser {
    static func detect(png: [String: String], fields: [String: String], xmp: XMPFields?, comments: [String])
        -> GenerationMetadata? {
        if let raw = png["parameters"], let found = a1111(raw) { return found }
        if let raw = png["generation_data"], let found = jsonPrompt(raw, source: "Krea") { return found }
        if let raw = png["invokeai_metadata"] ?? png["invokeai_graph"], let found = jsonPrompt(raw, source: "InvokeAI") {
            return found
        }
        for key in ["prompt", "workflow"] {
            if let raw = png[key] {
                if let found = comfy(raw) { return found }
                if key == "workflow", let found = workflow(raw) { return found }
            }
        }
        if let xmp {
            for value in [xmp.description, xmp.userComment].compactMap({ $0 }) {
                if let found = a1111(value) { return found }
                if let found = jsonPrompt(value, source: xmp.creatorTool ?? "XMP") { return found }
            }
            if let value = xmp.description, !value.isEmpty, value.lowercased() != "none" {
                return GenerationMetadata(source: xmp.creatorTool ?? "XMP", positive: value)
            }
        }
        // ComfyUI writes `Prompt:{json}` / `Workflow:{json}` into Make/Model/ImageDescription/UserComment.
        for key in ["Make", "Model", "ImageDescription", "UserComment"] {
            guard let value = fields[key] else { continue }
            if let (kind, json) = splitPayload(value) {
                if kind == "prompt", let found = comfy(json) { return found }
                if kind == "workflow", let found = comfy(json) ?? workflow(json) { return found }
            }
        }
        for raw in comments {
            if let found = a1111(raw) { return found }
            if let found = comfy(raw) { return found }
        }
        for key in ["UserComment", "ImageDescription"] {
            guard let raw = fields[key] else { continue }
            if let found = a1111(raw) { return found }
            if looksLikeComfyUI(raw), let found = comfy(raw) { return found }
            if let found = jsonPrompt(raw, source: "EXIF \(key)") { return found }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count >= 12, text.lowercased() != "none" {
                return GenerationMetadata(source: "EXIF \(key)", positive: text)
            }
        }
        return nil
    }

    static func a1111(_ raw: String) -> GenerationMetadata? {
        guard looksLikeA1111(raw) || raw.contains("\n") else { return nil }
        var positive: [String] = [], negative: [String] = [], params: [String] = []
        var mode = 0
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Negative prompt:") {
                mode = 1
                let rest = String(text.dropFirst("Negative prompt:".count)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { negative.append(rest) }
                continue
            }
            if looksLikeParamLine(text) { mode = 2 }
            switch mode {
            case 0: positive.append(text)
            case 1: if !text.isEmpty { negative.append(text) }
            default: params.append(text)
            }
        }
        let prompt = positive.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }
        return GenerationMetadata(source: "AUTOMATIC1111", positive: prompt,
                                  negative: negative.isEmpty ? nil : negative.joined(separator: "\n"),
                                  params: params.joined(separator: "\n"))
    }

    static func comfy(_ raw: String) -> GenerationMetadata? {
        guard let data = sanitizedJSON(raw).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func text(_ id: String, seen: inout Set<String>) -> String? {
            guard !seen.contains(id), seen.insert(id).inserted,
                  let node = object[id] as? [String: Any] else { return nil }
            let inputs = node["inputs"] as? [String: Any] ?? [:]
            for key in ["text", "string", "value", "text_g", "text_l"] {
                if let value = inputs[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
                if let link = inputs[key] as? [Any], let next = link.first as? String, let value = text(next, seen: &seen) {
                    return value
                }
            }
            // A sampler may point through a reroute or a conditioning node; follow any single link.
            for (_, value) in inputs {
                if let link = value as? [Any], let next = link.first as? String, let found = text(next, seen: &seen) {
                    return found
                }
            }
            return nil
        }
        var positive: String?
        var negative: String?
        for (id, value) in object {
            guard let node = value as? [String: Any],
                  let type = node["class_type"] as? String, type.contains("Sampler") else { continue }
            let inputs = node["inputs"] as? [String: Any] ?? [:]
            if positive == nil, let link = inputs["positive"] as? [Any], let id = link.first as? String {
                var seen = Set<String>()
                positive = text(id, seen: &seen)
            }
            if negative == nil, let link = inputs["negative"] as? [Any], let id = link.first as? String {
                var seen = Set<String>()
                negative = text(id, seen: &seen)
            }
            if positive != nil { break }
        }
        if positive == nil {
            var found: [String] = []
            for (id, value) in object {
                guard let node = value as? [String: Any], let type = node["class_type"] as? String,
                      type.contains("CLIPTextEncode") || type.contains("TextEncode") else { continue }
                var seen = Set<String>()
                if let value = text(id, seen: &seen) { found.append(value) }
            }
            positive = found.joined(separator: "\n\n")
        }
        guard let positive, !positive.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if negative == positive { negative = nil }
        return GenerationMetadata(source: "ComfyUI", positive: positive, negative: negative)
    }

    /// A UI workflow graph (`{"nodes":[...]}`): the text widgets are the prompt when no executed graph is present.
    static func workflow(_ raw: String) -> GenerationMetadata? {
        guard let data = sanitizedJSON(raw).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nodes = object["nodes"] as? [[String: Any]] else { return nil }
        var found: [String] = []
        for node in nodes {
            let type = node["type"] as? String ?? ""
            guard type.contains("Text") || type.contains("Prompt") || type.contains("Encode") else { continue }
            if let values = node["widgets_values"] as? [Any] {
                for value in values {
                    if let text = value as? String, text.count > 8 { found.append(text); break }
                }
            }
        }
        guard !found.isEmpty else { return nil }
        return GenerationMetadata(source: "ComfyUI", positive: found.joined(separator: "\n\n"))
    }

    /// SwarmUI, NovelAI and the generic JSON shapes some writers put in UserComment.
    static func jsonPrompt(_ raw: String, source: String) -> GenerationMetadata? {
        guard let data = sanitizedJSON(raw).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let candidate = (object["sui_image_params"] as? [String: Any]) ?? object
        var positive: String?
        for key in ["prompt", "positive", "full_prompt"] {
            if let value = candidate[key] as? String, !value.isEmpty { positive = value; break }
            if let values = candidate[key] as? [String] { positive = values.joined(separator: ", "); break }
        }
        guard let positive else { return nil }
        var negative: String?
        for key in ["negativeprompt", "negative_prompt", "negative", "full_negative_prompt"] {
            if let value = candidate[key] as? String, !value.isEmpty { negative = value; break }
            if let values = candidate[key] as? [String] { negative = values.joined(separator: ", "); break }
        }
        var params: [String] = []
        for (key, value) in candidate where !["prompt", "positive", "full_prompt", "negativeprompt",
                                              "negative_prompt", "negative", "full_negative_prompt"].contains(key) {
            if let text = value as? String { params.append("\(key): \(text)") }
            else if let number = value as? NSNumber { params.append("\(key): \(number)") }
        }
        return GenerationMetadata(source: source, positive: positive, negative: negative,
                                  params: params.prefix(12).joined(separator: "\n"))
    }

    static func splitPayload(_ raw: String) -> (String, String)? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["prompt:", "workflow:"] {
            // `lowercased()` once, then `hasPrefix`: the `prefix(n).lowercased() == prefix` form made Swift 6.4's
            // release optimizer fail SIL verification (OwnershipModelEliminator) on this function.
            if value.lowercased().hasPrefix(prefix) {
                return (String(prefix.dropLast()), String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    static func looksLikeA1111(_ text: String) -> Bool {
        ["Steps:", "Sampler:", "Seed:", "Negative prompt:", "CFG scale:"].contains { text.contains($0) }
    }

    static func looksLikeComfyUI(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.hasPrefix("{") && value.contains("\"class_type\"") && value.contains("\"inputs\"")
    }

    static func looksLikeParamLine(_ text: String) -> Bool {
        ["Steps:", "Sampler:", "Schedule type:", "CFG scale:", "Seed:", "Size:", "Model hash:", "Model:",
         "VAE:", "Denoising strength:", "Clip skip:", "ENSD:", "Hires upscale:", "Version:",
         "Distilled CFG Scale:"].contains { text.hasPrefix($0) }
    }

    /// JSON writers emit `NaN`/`Infinity`; JSONSerialization refuses them, and the prompt around them is still useful.
    static func sanitizedJSON(_ raw: String) -> String {
        raw.replacingOccurrences(of: ":NaN", with: ":0")
            .replacingOccurrences(of: ":-Infinity", with: ":0")
            .replacingOccurrences(of: ":Infinity", with: ":0")
    }
}
