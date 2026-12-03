import SwiftUI

struct LibraryShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    let onSelectProfile: () -> Void

    @State private var selectedFilter: LibraryFilter = .reading
    @State private var showAddBookNotice = false

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        HStack(spacing: 8) {
                            BrandBookMarkView(size: 20)
                            Text("Reflection Read")
                                .font(AppTypography.brandWordmark)
                                .foregroundStyle(palette.textPrimary)
                        }

                        Spacer()

                        Button("Open profile", systemImage: "person.circle", action: onSelectProfile)
                            .labelStyle(.iconOnly)
                            .font(.title3)
                            .foregroundStyle(palette.textPrimary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                    }

                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("My Library")
                                .font(AppTypography.screenTitle)
                                .foregroundStyle(palette.textPrimary)

                            Text("Books, notes and reflections that help me grow.")
                                .font(AppTypography.subheadline)
                                .foregroundStyle(palette.textSecondary)
                        }

                        Spacer()

                        Button("Add a book", systemImage: "plus") {
                            showAddBookNotice = true
                        }
                        .labelStyle(.iconOnly)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(palette.onAccent)
                        .frame(width: 52, height: 52)
                        .background {
                            Circle()
                                .fill(palette.accentGradient)
                        }
                    }

                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(LibraryFilter.allCases) { filter in
                                let isSelected = selectedFilter == filter
                                Button {
                                    selectedFilter = filter
                                } label: {
                                    Text(filter.title)
                                        .font(.system(.subheadline, design: .default, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 44)
                                        .background {
                                            Capsule()
                                                .fill(isSelected ? AnyShapeStyle(palette.accentGradient) : AnyShapeStyle(palette.surfaceSecondary))
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                    }
                    .scrollIndicators(.hidden)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "books.vertical")
                                .font(.title3)
                                .foregroundStyle(palette.accent)
                                .accessibilityHidden(true)

                            Text("Your bookshelf is ready")
                                .font(AppTypography.cardTitle)
                                .foregroundStyle(palette.textPrimary)
                        }

                        Text("Add your current book to record voice or text thoughts offline and build structured reflections as you read.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .editorialCard(cornerRadius: 20)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(palette.canvas.ignoresSafeArea())
            .toolbarVisibility(.hidden, for: .navigationBar)
            .alert("Add a Book", isPresented: $showAddBookNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Book search and library sync are implemented in the next milestone.")
            }
        }
    }
}
