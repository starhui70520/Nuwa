/// 模块职责：提供跨 iOS 15 至 iOS 26 的单行文本输入弹窗兼容修饰器（`nuwaTextPrompt`）。
/// 调用链与依赖：供会话重命名、分组/记忆编辑等轻量输入场景调用，无外部服务依赖。
/// 核心约束与不变量：iOS 16+ 直接复用系统原生 `alert` 内嵌 `TextField`；iOS 15 因系统 `Alert` 不支持可编辑文本框，自动回退为带 `NavigationView` 工具栏的 `sheet` 表单。

import SwiftUI

extension View {
    /// 弹出带单行文本输入框的确认弹窗；在 iOS 15 上自动降级为模态表单页以确保输入框可编辑。
    /// - Parameters:
    ///   - title: 弹窗标题。
    ///   - isPresented: 控制弹窗显隐的绑定状态。
    ///   - text: 输入框绑定的可变文本。
    ///   - placeholder: 输入框占位提示语。
    ///   - message: 可选的补充说明文案。
    ///   - cancel: 取消按钮文案。
    ///   - confirm: 确认按钮文案。
    ///   - onCancel: 点击取消时的回调。
    ///   - onConfirm: 点击确认时携带当前输入文本的回调。
    @ViewBuilder
    func nuwaTextPrompt(
        _ title: String, isPresented: Binding<Bool>, text: Binding<String>,
        placeholder: String, message: String? = nil, cancel: String, confirm: String,
        onCancel: @escaping () -> Void = {}, onConfirm: @escaping (String) -> Void
    ) -> some View {
        if #available(iOS 16.0, *) {
            alert(title, isPresented: isPresented) {
                TextField(placeholder, text: text)
                Button(cancel, role: .cancel, action: onCancel)
                Button(confirm) { onConfirm(text.wrappedValue) }
            } message: {
                if let message { Text(message) }
            }
        } else {
            sheet(isPresented: isPresented) {
                NavigationView {
                    Form {
                        Section {
                            TextField(placeholder, text: text)
                                .disableAutocorrection(true)
                                .textInputAutocapitalization(.never)
                        } footer: {
                            if let message { Text(message) }
                        }
                    }
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(cancel) {
                                onCancel()
                                isPresented.wrappedValue = false
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(confirm) {
                                onConfirm(text.wrappedValue)
                                isPresented.wrappedValue = false
                            }
                        }
                    }
                }
                .navigationViewStyle(.stack)
            }
        }
    }
}
