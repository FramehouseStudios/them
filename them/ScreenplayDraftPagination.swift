import Foundation

/// Studio uses a physical-line budget. Each explicit Fountain break starts a
/// fresh budget, while page targets keep their original document line numbers.
struct ScreenplayDraftPagination {
    let estimatedCount: Int
    let explicitPages: [BackendScreenplayPaginationPage]?

    struct Cache {
        private var snapshot: (draft: String, density: Int, layout: ScreenplayDraftPagination)?

        mutating func layout(for draft: String, density: Int) -> ScreenplayDraftPagination {
            if let snapshot, snapshot.density == density, snapshot.draft.utf8.elementsEqual(draft.utf8) {
                return snapshot.layout
            }
            let layout = ScreenplayDraftPagination(draft: draft, density: density)
            snapshot = (draft, density, layout)
            return layout
        }
    }

    init(draft: String, density: Int) {
        let budget = max(1, density)
        let lines = draft.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let sections = lines.split { line in
            line.hasPrefix("===") && line.allSatisfy { $0 == "=" }
        }
        guard sections.first?.count != lines.count else {
            explicitPages = nil
            estimatedCount = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? 0 : 1 + (lines.count - 1) / budget
            return
        }

        var pages: [BackendScreenplayPaginationPage] = []
        for section in sections {
            let hasText: (String) -> Bool = { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard let first = section.firstIndex(where: hasText), let last = section.lastIndex(where: hasText) else { continue }
            for start in stride(from: first, through: last, by: budget) {
                let length = min(budget, last - start + 1)
                pages.append(BackendScreenplayPaginationPage(
                    page: pages.count + 1, startLine: start + 1, endLine: start + length,
                    lineCount: length, preview: nil, estMinutes: Double(length) / 55
                ))
            }
        }
        explicitPages = pages
        estimatedCount = pages.count
    }
}
