// `digup export-tags`: a `.xmp` sidecar beside every tagged file, never a write to the media. The sidecar is the
// default; an in-file write is a separate opt-in and not in this build (docs/people-tags-plan.md, D6).

import DigUpKit
import Foundation

func exportTags(_ args: Arguments) throws {
    if args.flags.contains("--in-file") {
        throw CLIError("the in-file export is not in this build yet; the sidecar is the default")
    }
    let store = try args.store()
    let dryRun = args.flags.contains("--dry-run")
    var written = 0, failed = 0
    for path in try store.taggedFiles() {
        let tags = try store.tags(ofFileAt: path).map(\.name)
        guard !tags.isEmpty else { continue }
        if dryRun {
            print(path)
            written += 1
            continue
        }
        do {
            try XMPSidecar.write(tags: tags, for: path)
            written += 1
        } catch {
            print("skip \(path): \(error)")
            failed += 1
        }
    }
    print("\(written) sidecars \(dryRun ? "would be written" : "written")" + (failed > 0 ? ", \(failed) failed" : ""))
}
