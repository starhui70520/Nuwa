import SwiftUI

extension View {
    /// iOS 15 accepts the alert builder but cannot present an editable text field in it.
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
