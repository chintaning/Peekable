import AppKit
import PeekCore
import SwiftUI
import UniformTypeIdentifiers

struct PeekPanelView: View {
    @ObservedObject var viewModel: PeekViewModel
    let onClose: () -> Void

    @State private var focusSearchTrigger = 0
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Group {
                if viewModel.isLoading {
                    loadingState
                } else if let error = viewModel.errorMessage {
                    errorState(error)
                } else if viewModel.sourceURL == nil {
                    dropzoneState
                } else {
                    FileTreeView(
                        viewModel: viewModel,
                        focusSearchTrigger: focusSearchTrigger
                    )
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.32))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(.dark)
        .overlay(alignment: .bottom) {
            if let toast = viewModel.statusToast {
                Text(toast)
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThickMaterial, in: Capsule())
                    .shadow(radius: 4)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: viewModel.statusToast)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .background(hiddenShortcutButtons)
    }

    private var hiddenShortcutButtons: some View {
        Group {
            Button("") { focusSearchTrigger += 1 }
                .keyboardShortcut("f", modifiers: .command)
            Button("") { viewModel.showHidden.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Button("") { viewModel.copySelectedToClipboard() }
                .keyboardShortcut("c", modifiers: .command)
            Button("") { viewModel.openInTerminal(viewModel.selectedNode) }
                .keyboardShortcut("t", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")

            if viewModel.canGoBack {
                Button {
                    viewModel.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Back to parent")
            }

            if let url = viewModel.sourceURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
            } else {
                Image(systemName: "eye.circle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(viewModel.summary?.title ?? "Peekable")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let summary = viewModel.summary {
                    HStack(spacing: 6) {
                        Text("\(summary.itemCount) items")
                        Text("·")
                        Text(ByteCountFormatter.string(fromByteCount: summary.totalSize, countStyle: .file))
                        if case .archive(let format) = summary.kind {
                            Text("·")
                            Text(format)
                            if let compressed = summary.compressedSize,
                               let ratio = summary.compressionRatioPercent {
                                Text("(\(ByteCountFormatter.string(fromByteCount: compressed, countStyle: .file)), \(ratio)% saved)")
                            }
                        }
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer()

            if viewModel.sourceURL != nil {
                Menu {
                    Picker("Sort By", selection: $viewModel.sortOrder) {
                        ForEach(PeekSortOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Sort By: \(viewModel.sortOrder.rawValue)")

                Button {
                    viewModel.showHidden.toggle()
                } label: {
                    Image(systemName: viewModel.showHidden ? "eye" : "eye.slash")
                        .font(.system(size: 12))
                        .foregroundStyle(viewModel.showHidden ? .primary : .secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Toggle Hidden Files (⌘⇧.)")

                Button {
                    viewModel.isPinned.toggle()
                } label: {
                    Image(systemName: viewModel.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 12))
                        .foregroundStyle(viewModel.isPinned ? Color.accentColor : .secondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(viewModel.isPinned ? "Unpin HUD" : "Pin HUD (stay open on focus loss)")

                if case .archive = viewModel.summary?.kind {
                    Button {
                        viewModel.extractAllArchive()
                    } label: {
                        if viewModel.isExtractingAll {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Extract All", systemImage: "archivebox")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.isExtractingAll)
                }

                Button {
                    viewModel.openSelected()
                } label: {
                    Text("Open")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Open selected item (Return)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("Reading contents…")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundStyle(.yellow)
            Text("Unable to Peek")
                .font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("Choose Another Folder or Archive…") {
                presentOpenPanel()
            }
            .buttonStyle(.bordered)
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dropzoneState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "folder.badge.questionmark")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)

            Text("Drop a Folder or Archive Here")
                .font(.system(size: 15, weight: .semibold))

            if viewModel.finderPermissionDenied {
                Text("Allow Peekable to control Finder in System Settings → Privacy & Security → Automation to peek Finder selections automatically.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            } else {
                Text("Supports folders and .zip, .tar, .tar.gz, .tar.bz2, .tar.xz, .7z, .rar archives.\nOr select an item in Finder and press \(AppSettings.shared.hotkeyDisplayString).")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button("Choose Folder or Archive…") {
                presentOpenPanel()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                )
                .padding(20)
        )
    }

    private func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            .folder,
            .zip,
            UTType(filenameExtension: "tar") ?? .archive,
            UTType(filenameExtension: "gz") ?? .archive,
            UTType(filenameExtension: "tgz") ?? .archive
        ]
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.load(url: url)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            Task { @MainActor in
                if PeekEngine.isSupported(url: url) {
                    viewModel.load(url: url)
                } else {
                    viewModel.showToast("Unsupported format: \(url.lastPathComponent)")
                }
            }
        }
        return true
    }
}
