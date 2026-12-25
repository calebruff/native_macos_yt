import AppKit
import SwiftUI
import VelaCore
import VelaState

struct UpdateSheetView: View {
    @Bindable var updater: AppUpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            Divider()
            content
        }
        .padding(22)
        .frame(width: 460)
        .interactiveDismissDisabled(updater.isBusy && !updater.isTerminatingForUpdate)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Group {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "tv.inset.filled")
                        .font(.system(size: 32))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text("Обновление Vela")
                    .font(.title3.weight(.semibold))
                Text("Текущая версия: v\(updater.currentVersion)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch updater.state {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.primary)
                Text("Проверяем наличие обновлений на GitHub…")
                    .font(.body)
                Spacer()
            }
            .padding(.vertical, 8)

            HStack {
                Spacer()
                Button("Отмена") {
                    updater.cancelCheck()
                    updater.isShowingSheet = false
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .keyboardShortcut(.cancelAction)
            }

        case .upToDate(let current):
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.primary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Установлена актуальная версия")
                        .font(.headline)
                    Text("Vela v\(current) уже обновлена до последней доступной версии.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            HStack(spacing: 10) {
                Button("Релизы на GitHub") {
                    NSWorkspace.shared.open(updater.releasesPageURL)
                }
                .buttonStyle(.bordered)
                .tint(.primary)

                Spacer()

                Button {
                    updater.isShowingSheet = false
                } label: {
                    primaryActionLabel("Готово")
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
            }

        case .available(let release):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Доступна версия \(release.tagName)")
                        .font(.headline)

                    if release.isPrerelease {
                        Text("Предрелиз")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(Color.primary.opacity(0.1))
                            )
                    }

                    Spacer()

                    if release.assetSizeBytes > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: release.assetSizeBytes, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ScrollView {
                    Text(renderedReleaseNotes(release.notes.isEmpty ? release.title : release.notes))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .frame(maxHeight: 190)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )

                HStack(spacing: 10) {
                    Button("Позже") {
                        updater.isShowingSheet = false
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .keyboardShortcut(.cancelAction)

                    Button("На GitHub") {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)

                    Spacer()

                    Button {
                        updater.downloadAndInstallUpdate()
                    } label: {
                        primaryActionLabel("Обновить и перезапустить")
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
            }

        case .downloading(let release, let progress):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Загрузка \(release.assetName)…")
                        .font(.headline)
                    Spacer()
                    if let progress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let progress {
                    ProgressView(value: progress)
                        .tint(.primary)
                } else {
                    ProgressView()
                        .tint(.primary)
                }

                HStack {
                    Spacer()
                    Button("Отмена") {
                        updater.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.vertical, 4)

        case .installing(let release, let stage):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.primary)
                    Text("Установка \(release.tagName): \(stage)")
                        .font(.headline)
                }
                Text("Приложение автоматически закроется, обновит Vela.app и запустится заново.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)

        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Не удалось обновить")
                            .font(.headline)
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 10) {
                    Button("Открыть GitHub") {
                        NSWorkspace.shared.open(updater.releasesPageURL)
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)

                    Spacer()

                    Button("Закрыть") {
                        updater.isShowingSheet = false
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                    .keyboardShortcut(.cancelAction)

                    Button {
                        updater.checkForUpdates(presentSheet: true)
                    } label: {
                        primaryActionLabel("Повторить")
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func primaryActionLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.primary))
            .contentShape(Capsule())
    }

    private func renderedReleaseNotes(_ raw: String) -> AttributedString {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )

        var combined = AttributedString()
        for (index, rawLine) in lines.enumerated() {
            if index > 0 {
                combined.append(AttributedString("\n"))
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let formattedLine: String
            var isHeading = false

            if let headingRange = trimmed.range(of: "^#{1,6}\\s+", options: .regularExpression) {
                formattedLine = String(trimmed[headingRange.upperBound...])
                isHeading = true
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                formattedLine = "• " + String(trimmed.dropFirst(2))
            } else {
                formattedLine = rawLine
            }

            var lineAttr: AttributedString
            if let parsed = try? AttributedString(markdown: formattedLine, options: options) {
                lineAttr = parsed
            } else {
                lineAttr = AttributedString(formattedLine)
            }

            for run in lineAttr.runs {
                if let url = run.link {
                    let scheme = url.scheme?.lowercased()
                    if scheme != "http" && scheme != "https" {
                        lineAttr[run.range].link = nil
                    }
                }
            }
            if isHeading {
                lineAttr.inlinePresentationIntent = .stronglyEmphasized
            }
            combined.append(lineAttr)
        }
        return combined
    }
}
