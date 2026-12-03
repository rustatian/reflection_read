import ReflectionReadCore
import SwiftUI

struct BookProgressSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let book: LocalBook
    let onSave: (UpdateBookMutation) async -> String?

    @State private var status: ReadingStatusValue
    @State private var currentPageText: String
    @State private var totalPagesText: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(
        book: LocalBook,
        onSave: @escaping (UpdateBookMutation) async -> String?
    ) {
        self.book = book
        self.onSave = onSave
        _status = State(initialValue: book.status == .unspecified ? .reading : book.status)
        _currentPageText = State(initialValue: String(book.currentPage))
        _totalPagesText = State(initialValue: book.pageCount.map(String.init) ?? "")
    }

    private var parsedCurrentPage: Int {
        max(0, Int(currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
    }

    private var parsedTotalPages: Int? {
        let trimmed = totalPagesText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed), value >= 1 else { return nil }
        return value
    }

    private var previewPercent: Int {
        if status == .read { return 100 }
        guard let total = parsedTotalPages, total > 0, parsedCurrentPage > 0 else { return 0 }
        if parsedCurrentPage >= total { return 100 }
        return min(100, max(0, Int((Double(parsedCurrentPage) * 100.0 / Double(total)).rounded())))
    }

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.title)
                            .font(AppTypography.sectionTitle)
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)

                        Text(book.author)
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)
                    }

                    BookProgressBarView(percent: previewPercent, isCompleted: status == .read)

                    HStack(spacing: 8) {
                        ForEach([ReadingStatusValue.reading, ReadingStatusValue.read, ReadingStatusValue.wantToRead], id: \.rawValue) { option in
                            let isSelected = status == option
                            Button {
                                applyStatusSelection(option)
                            } label: {
                                Text(statusLabel(option))
                                    .font(.system(.footnote, design: .default, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 40)
                                    .background {
                                        Capsule()
                                            .fill(isSelected ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.surfaceSecondary))
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Current page")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)

                            TextField("0", text: $currentPageText)
                                .font(.system(.title3, design: .default, weight: .semibold).monospacedDigit())
                                .foregroundStyle(palette.textPrimary)
                                .keyboardType(.numberPad)
                                .accessibilityLabel("Current page")
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .editorialCard(cornerRadius: 12)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Total pages")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)

                            TextField("320", text: $totalPagesText)
                                .font(.system(.title3, design: .default, weight: .semibold).monospacedDigit())
                                .foregroundStyle(palette.textPrimary)
                                .keyboardType(.numberPad)
                                .accessibilityLabel("Total pages")
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .editorialCard(cornerRadius: 12)
                    }

                    if let total = parsedTotalPages, total > 1 {
                        Slider(
                            value: Binding(
                                get: { Double(min(parsedCurrentPage, total)) },
                                set: { newValue in
                                    let page = Int(newValue.rounded())
                                    currentPageText = String(page)
                                    if page >= total {
                                        status = .read
                                    } else if status == .read {
                                        status = .reading
                                    }
                                }
                            ),
                            in: 0...Double(total),
                            step: 1
                        )
                        .tint(palette.accent)
                        .accessibilityLabel("Reading progress")
                        .accessibilityValue("\(previewPercent) percent")
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(AppTypography.footnote)
                            .foregroundStyle(palette.destructive)
                    }

                    Button {
                        Task {
                            await saveChanges()
                        }
                    } label: {
                        if isSaving {
                            ProgressView()
                                .tint(palette.onAccent)
                        } else {
                            Text("Save progress")
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isSaving)
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Update progress")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func statusLabel(_ status: ReadingStatusValue) -> String {
        switch status {
        case .reading: "Reading"
        case .read: "Read"
        case .wantToRead: "Want to read"
        case .unspecified: "Reading"
        }
    }

    private func applyStatusSelection(_ newStatus: ReadingStatusValue) {
        status = newStatus
        if newStatus == .read, let total = parsedTotalPages {
            currentPageText = String(total)
        } else if newStatus == .wantToRead {
            currentPageText = "0"
        }
    }

    private func saveChanges() async {
        errorMessage = nil

        let trimmedCurrent = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedPage = Int(trimmedCurrent.isEmpty ? "0" : trimmedCurrent),
              (0...Int(Int32.max)).contains(parsedPage) else {
            errorMessage = "Current page must be between 0 and \(Int32.max)."
            return
        }

        let trimmedTotal = totalPagesText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageCountPatch: PatchValue<Int>
        let effectiveTotal: Int?
        if trimmedTotal.isEmpty {
            pageCountPatch = book.pageCount == nil ? .unchanged : .clear
            effectiveTotal = nil
        } else if let total = Int(trimmedTotal), (1...Int(Int32.max)).contains(total) {
            pageCountPatch = total == book.pageCount ? .unchanged : .set(total)
            effectiveTotal = total
        } else {
            errorMessage = "Total pages must be between 1 and \(Int32.max)."
            return
        }

        let effectivePage = effectiveTotal.map { min(parsedPage, $0) } ?? parsedPage
        let now = Date()
        let startedAtPatch: PatchValue<Date>
        let finishedAtPatch: PatchValue<Date>
        switch status {
        case .reading:
            startedAtPatch = book.startedAt == nil ? .set(now) : .unchanged
            finishedAtPatch = book.finishedAt == nil ? .unchanged : .clear
        case .read:
            startedAtPatch = book.startedAt == nil ? .set(now) : .unchanged
            finishedAtPatch = book.finishedAt == nil ? .set(now) : .unchanged
        case .wantToRead, .unspecified:
            startedAtPatch = book.startedAt == nil ? .unchanged : .clear
            finishedAtPatch = book.finishedAt == nil ? .unchanged : .clear
        }

        let mutation = UpdateBookMutation(
            id: book.id,
            pageCount: pageCountPatch,
            currentPage: effectivePage,
            status: status,
            startedAt: startedAtPatch,
            finishedAt: finishedAtPatch
        )

        isSaving = true
        let error = await onSave(mutation)
        isSaving = false
        if let error {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}
