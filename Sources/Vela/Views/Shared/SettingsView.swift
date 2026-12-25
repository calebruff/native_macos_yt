import SwiftUI
import VelaState

struct SettingsView: View {
    let appState: AppState

    var body: some View {
        @Bindable var updater = appState.updater

        Form {
            Section("Воспроизведение") {
                Toggle(
                    "Блокировать рекламу YouTube",
                    isOn: Binding(
                        get: { appState.isAdBlockEnabled },
                        set: { appState.setAdBlockEnabled($0) }
                    )
                )
                .toggleStyle(.switch)

                Text(statusDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if appState.hasManualAdBlockOverride {
                    Button("Сбросить по умолчанию") {
                        appState.resetAdBlockPreferenceToDefault()
                    }
                }
            }

            Section("Обновления") {
                Toggle("Включать предрелизы", isOn: $updater.includePrereleases)
                    .toggleStyle(.switch)

                Text("Показывать предрелизные сборки при проверке обновлений на GitHub.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 440)
        .frame(minHeight: 340, alignment: .top)
    }

    private var statusDescription: String {
        if appState.isAdBlockUsingPremiumDefault {
            return "Отключено по умолчанию, так как активен YouTube Premium. Вы можете включить блокировку вручную."
        }
        if appState.isAdBlockEnabled {
            return "Активно в плеере: блокируются рекламные запросы, вставки плеера и баннеры. Авторизация Google не затрагивается."
        }
        return "Отключено вручную для текущего аккаунта."
    }
}
