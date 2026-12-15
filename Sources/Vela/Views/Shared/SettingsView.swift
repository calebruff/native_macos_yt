import SwiftUI
import VelaState

struct SettingsView: View {
    @Bindable var appState: AppState

    var body: some View {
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
        }
        .formStyle(.grouped)
        .frame(width: 440)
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
