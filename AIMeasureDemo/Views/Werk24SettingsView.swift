import SwiftUI

struct Werk24SettingsView: View {
    @ObservedObject var store: Werk24ConfigurationStore
    @Environment(\.dismiss) private var dismiss

    @State private var endpoint = ""
    @State private var accessToken = ""
    @State private var removesStoredToken = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("代理服务") {
                    TextField("https://api.example.com", text: $endpoint)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    SecureField(
                        store.hasAccessToken ? "已保存；留空表示不修改" : "代理访问令牌（可选）",
                        text: $accessToken
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    if store.hasAccessToken {
                        Toggle("删除已保存的代理令牌", isOn: $removesStoredToken)
                    }
                }

                Section("安全说明") {
                    Text("这里填写的是你自己的 HTTPS 代理地址。Werk24 license token、Cognito 密钥或 .werk24 文件只能放在服务端环境变量中，不能复制到 App。")
                        .font(.caption)
                    Text("代理访问令牌仅用于 App 登录你自己的代理，并保存在本机钥匙串；它不是 Werk24 供应商密钥。")
                        .font(.caption)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Werk24 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .onAppear {
                endpoint = store.endpoint
            }
        }
    }

    private func save() {
        do {
            if removesStoredToken {
                store.removeAccessToken()
            }
            try store.save(endpoint: endpoint, accessToken: accessToken)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
