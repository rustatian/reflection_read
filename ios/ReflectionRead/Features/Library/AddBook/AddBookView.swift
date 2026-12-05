import PhotosUI
import ReflectionReadCore
import SwiftUI

struct AddBookView: View {
    private enum Field: Hashable {
        case search
        case title
        case author
        case year
        case pages
        case newSkill
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Bindable var viewModel: AddBookViewModel
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showISBNScanner = false
    @State private var activeError: AppErrorPresentation?
    @FocusState private var focusedField: Field?

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerRow(palette: palette)
                searchSection(palette: palette)
                metadataSection(palette: palette)
                statusSection(palette: palette)
                skillsSection(palette: palette)

                if let validationError = viewModel.validationErrorMessage {
                    InlineErrorBannerView(
                        message: validationError,
                        style: .error,
                        onDismiss: { viewModel.validationErrorMessage = nil }
                    )
                }

                Button {
                    focusedField = nil
                    Task {
                        if await viewModel.saveBook() {
                            dismiss()
                        }
                    }
                } label: {
                    if viewModel.isSaving {
                        ProgressView()
                            .tint(palette.onAccent)
                            .accessibilityLabel("Saving book")
                    } else {
                        Text("Add to my library")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!viewModel.canSubmit)
                .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(palette.canvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    focusedField = nil
                }
            }
        }
        .task(id: selectedPhotoItem) {
            guard let selectedPhotoItem else { return }
            do {
                guard let data = try await selectedPhotoItem.loadTransferable(type: Data.self) else {
                    if !Task.isCancelled {
                        viewModel.coverPhotoErrorMessage = "Could not load selected photo. Choose another photo."
                    }
                    return
                }
                guard !Task.isCancelled else { return }
                await viewModel.setPickedPhotoData(data)
            } catch {
                if !Task.isCancelled {
                    viewModel.coverPhotoErrorMessage = "Could not load selected photo. Choose another photo."
                }
            }
        }
        .onChange(of: viewModel.coverPhotoErrorMessage) { _, message in
            guard let message else { return }
            viewModel.coverPhotoErrorMessage = nil
            activeError = AppErrorMapper.fromMessage(message, context: .addBook)
        }
        .onChange(of: viewModel.saveErrorMessage) { _, message in
            guard let message else { return }
            viewModel.saveErrorMessage = nil
            activeError = AppErrorMapper.fromMessage(message, context: .addBook, isRetryable: true)
                .withRetry {
                    if await viewModel.saveBook() {
                        dismiss()
                    }
                }
        }
        .onDisappear {
            viewModel.cancelTasks()
        }
        .sheet(isPresented: $showISBNScanner) {
            ISBNScannerSheetView { isbn in
                viewModel.searchByScannedISBN(isbn)
            }
        }
        .appErrorAlert($activeError)
    }

    private func headerRow(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add a Book")
                .font(AppTypography.screenTitle)
                .foregroundStyle(palette.textPrimary)

            Text("Search for a book to auto-fill the details.")
                .font(AppTypography.subheadline)
                .foregroundStyle(palette.textSecondary)
        }
    }

    private func searchSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityHidden(true)

                TextField("Search by title, author, or ISBN", text: $viewModel.searchQuery)
                    .font(AppTypography.body)
                    .foregroundStyle(palette.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($focusedField, equals: .search)
                    .onChange(of: viewModel.searchQuery) { _, _ in
                        viewModel.onSearchQueryChanged()
                    }

                if viewModel.isSearching {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                        .frame(minWidth: 44, minHeight: 44)
                } else if !viewModel.searchQuery.isEmpty {
                    Button("Clear search", systemImage: "xmark") {
                        viewModel.clearSearch()
                    }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
                }

                Button("Scan ISBN barcode", systemImage: "barcode.viewfinder") {
                    showISBNScanner = true
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .editorialCard(cornerRadius: 14)

            if let searchErrorMessage = viewModel.searchErrorMessage {
                InlineErrorBannerView(
                    message: searchErrorMessage,
                    style: .error,
                    onDismiss: { viewModel.searchErrorMessage = nil }
                )
            } else if let searchNoticeMessage = viewModel.searchNoticeMessage {
                InlineErrorBannerView(
                    message: searchNoticeMessage,
                    style: .notice,
                    onDismiss: { viewModel.searchNoticeMessage = nil }
                )
            }

            if !viewModel.searchResults.isEmpty {
                VStack(spacing: 8) {
                    ForEach(viewModel.searchResults.prefix(4)) { item in
                        let isSelected = viewModel.selectedCatalogBookID == item.catalogBookID
                        Button {
                            viewModel.selectSearchResult(item)
                        } label: {
                            HStack(spacing: 12) {
                                BookCoverView(
                                    title: item.title,
                                    author: item.author,
                                    remoteURL: item.coverURL,
                                    width: 38,
                                    height: 54,
                                    cornerRadius: 6
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(.subheadline, design: .default, weight: .semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)

                                    Text(item.author)
                                        .font(AppTypography.footnote)
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background {
                                let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                                shape
                                    .fill(palette.surface)
                                    .stroke(isSelected ? palette.accent.opacity(0.7) : palette.border, lineWidth: isSelected ? 1.5 : 1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func metadataSection(palette: AppPalette) -> some View {
        let coverTitle = viewModel.title
        let coverAuthor = viewModel.author
        let coverRemoteURL = viewModel.customCoverJPEGData == nil ? viewModel.remoteCoverURL : nil
        let coverJPEGData = viewModel.customCoverJPEGData
        let containerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))

        return containerLayout {
            VStack(spacing: 6) {
                PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                    ZStack(alignment: .bottomTrailing) {
                        BookCoverView(
                            title: coverTitle,
                            author: coverAuthor,
                            remoteURL: coverRemoteURL,
                            inlineImageData: coverJPEGData,
                            width: 104,
                            height: 158,
                            cornerRadius: 12
                        )

                        Image(systemName: "photo.badge.plus")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.onAccent)
                            .padding(7)
                            .background(palette.accent, in: Circle())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Choose custom book cover photo")

                if viewModel.customCoverJPEGData != nil {
                    Button("Remove cover") {
                        selectedPhotoItem = nil
                        viewModel.clearCustomCover()
                    }
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .frame(minHeight: 44)
                }
            }

            VStack(spacing: 10) {
                labeledField(
                    label: "Title",
                    placeholder: "Give and Take",
                    text: $viewModel.title,
                    palette: palette,
                    boldValue: true,
                    field: .title
                )

                labeledField(
                    label: "Author",
                    placeholder: "Adam Grant",
                    text: $viewModel.author,
                    palette: palette,
                    field: .author
                )

                let numericLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 10))
                    : AnyLayout(HStackLayout(spacing: 10))
                numericLayout {
                    labeledField(
                        label: "Year",
                        placeholder: "2013",
                        text: $viewModel.yearText,
                        palette: palette,
                        keyboardType: .numberPad,
                        field: .year
                    )

                    labeledField(
                        label: "Pages",
                        placeholder: "320",
                        text: $viewModel.pagesText,
                        palette: palette,
                        keyboardType: .numberPad,
                        field: .pages
                    )
                }
            }
        }
    }

    private func labeledField(
        label: String,
        placeholder: String,
        text: Binding<String>,
        palette: AppPalette,
        boldValue: Bool = false,
        keyboardType: UIKeyboardType = .default,
        field: Field
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)

            TextField(placeholder, text: text)
                .font(.system(.subheadline, design: .default, weight: boldValue ? .semibold : .medium))
                .foregroundStyle(palette.textPrimary)
                .keyboardType(keyboardType)
                .focused($focusedField, equals: field)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .editorialCard(cornerRadius: 12)
    }

    private func statusSection(palette: AppPalette) -> some View {
        let pillsLayout = dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))

        return VStack(alignment: .leading, spacing: 8) {
            Text("Shelf")
                .font(.system(.subheadline, design: .default, weight: .medium))
                .foregroundStyle(palette.textSecondary)

            pillsLayout {
                ForEach([ReadingStatusValue.reading, ReadingStatusValue.read, ReadingStatusValue.wantToRead], id: \.rawValue) { option in
                    let isSelected = viewModel.status == option
                    let label = switch option {
                    case .reading: "Reading"
                    case .read: "Read"
                    case .wantToRead: "Want to read"
                    case .unspecified: "Reading"
                    }
                    Button {
                        viewModel.status = option
                    } label: {
                        Text(label)
                            .font(.system(.footnote, design: .default, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? palette.onAccent : palette.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity)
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
    }

    private func skillsSection(palette: AppPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Skills")
                    .font(AppTypography.cardTitle)
                    .foregroundStyle(palette.textPrimary)

                Button("About skills", systemImage: "info.circle") {
                    viewModel.showSkillsInfo.toggle()
                }
                .labelStyle(.iconOnly)
                .font(.footnote)
                .foregroundStyle(palette.textSecondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)

                Spacer()

                if viewModel.isSuggestingSkills {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.accent)
                } else if viewModel.canSubmit {
                    Button("Suggest") {
                        viewModel.requestSuggestedSkills()
                    }
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.accent)
                }
            }

            if viewModel.showSkillsInfo {
                Text("Skills group your reading notes and themes in Insights.")
                    .font(AppTypography.footnote)
                    .foregroundStyle(palette.textSecondary)
            }

            FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(viewModel.skills, id: \.self) { skill in
                    RemovableSkillChipView(title: skill) {
                        viewModel.removeSkill(skill)
                    }
                }

                Button {
                    viewModel.isAddingSkill.toggle()
                } label: {
                    Label("Add skill", systemImage: "plus")
                        .font(AppTypography.chip)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(minHeight: 44)
                        .background {
                            Capsule()
                                .fill(palette.surface)
                                .stroke(palette.border, lineWidth: 1)
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
            }

            if viewModel.isAddingSkill {
                HStack(spacing: 8) {
                    TextField("Leadership, Focus, Strategy...", text: $viewModel.newSkillText)
                        .font(AppTypography.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .newSkill)
                        .onSubmit {
                            viewModel.commitNewSkill()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .editorialCard(cornerRadius: 12)

                    Button("Add") {
                        viewModel.commitNewSkill()
                    }
                    .font(.system(.subheadline, design: .default, weight: .semibold))
                    .foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(palette.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
