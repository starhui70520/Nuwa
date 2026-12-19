import SwiftUI
import UIKit

/// 模块职责：实现设置页内的“问题反馈与日志上报”子页面（与 Web 端 `FeedbackReportPage.tsx` 1:1 对齐），支持问题分类选择、复现描述、可选附带脱敏运行日志预览上传、记录码生成复制以及一键唤起手机 QQ 加群交流（未装 QQ 自动回退复制群号）。
/// 调用链与依赖：上游由 `SettingsView` 导航挂载；下游依赖 `AppLogStore.shared`（日志缓存与远程上报）、`SettingsStore` 与 `UIApplication.shared.open`。
/// 核心约束：日志开关默认开启但允许用户随时预览最近 15 条即将上传的脱敏日志或手动关闭附带日志；提交期间或描述为空时禁用提交按钮防止重复上报。
struct FeedbackReportView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject private var logStore = AppLogStore.shared
    @Environment(\.nuwaFontScale) private var fontScale

    private static let qqGroupNumber = "4502059"
    private static let qqGroupUrl = URL(
        string: "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=4502059&card_type=group&source=qrcode"
    )

    @State private var issueType = AppLogStore.issueTypeOptions[0]
    @State private var descriptionText = ""
    @State private var contactText = ""
    @State private var includeLogs = true
    @State private var showLogPreview = false
    @State private var submitting = false
    @State private var submitError: String?
    @State private var reportCode: String?
    @State private var copied = false
    @State private var qqCopied = false
    @State private var qqHint: String?

    let cardBg: Color
    let fieldBg: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let reportCode {
                VStack(spacing: 14) {
                    Text("日志上报成功")
                        .font(NuwaFont.navTitle(fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)

                    Text("请将下方记录码发给开发者，我们会根据记录码快速定位并修复您遇到的问题。")
                        .font(NuwaFont.caption(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)
                        .multilineTextAlignment(.center)

                    Text(reportCode)
                        .font(NuwaFont.sized(22, weight: .bold, design: .monospaced, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = reportCode
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                        } label: {
                            Text(copied ? "已复制记录码" : "复制记录码")
                                .font(NuwaFont.sized(14, weight: .semibold, scale: fontScale))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(Color.nuwaBrand, in: Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle())

                        Button {
                            self.reportCode = nil
                            descriptionText = ""
                            submitError = nil
                        } label: {
                            Text("继续提交")
                                .font(NuwaFont.pill(fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .nuwaPillSurface()
                        }
                        .buttonStyle(NuwaTactileButtonStyle())
                    }
                }
                .padding(20)
                .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                qqGroupCard(hasReportCode: true)
            } else {
                qqGroupCard(hasReportCode: false)

                VStack(alignment: .leading, spacing: 14) {
                    Text("遇到的问题")
                        .font(NuwaFont.captionMedium(fontScale))
                        .foregroundStyle(Color.nuwaLabelSecondary)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(AppLogStore.issueTypeOptions, id: \.self) { opt in
                            let selected = issueType == opt
                            Button {
                                issueType = opt
                            } label: {
                                Text(opt)
                                    .font(NuwaFont.sized(12, weight: selected ? .semibold : .regular, scale: fontScale))
                                    .foregroundStyle(selected ? Color.nuwaBrandText : Color.nuwaLabelPrimary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity)
                                    .nuwaPillSurface(selected: selected)
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("详细描述")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                        if #available(iOS 16.0, *) {
                            TextField("请描述复现步骤或异常现象...", text: $descriptionText, axis: .vertical)
                                .lineLimit(3...6)
                                .font(NuwaFont.sublabel(fontScale))
                                .padding(12)
                                .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            NuwaLegacyMultilineTextField(
                                placeholder: "请描述复现步骤或异常现象...",
                                text: $descriptionText,
                                uiFont: UIFont.systemFont(ofSize: 14 * fontScale),
                                minLines: 3,
                                maxLines: 6
                            )
                            .padding(12)
                            .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("联系方式（可选）")
                            .font(NuwaFont.captionMedium(fontScale))
                            .foregroundStyle(Color.nuwaLabelSecondary)
                        TextField("邮箱 / 微信 / GitHub ID", text: $contactText)
                            .font(NuwaFont.sublabel(fontScale))
                            .padding(.horizontal, 12)
                            .frame(minHeight: max(42, 28 + 14 * fontScale))
                            .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    Toggle(isOn: $includeLogs) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("附带设备信息与最近运行日志（\(logStore.logs.count) 条）")
                                .font(NuwaFont.sublabel(fontScale))
                                .foregroundStyle(Color.nuwaLabelPrimary)
                            Text("已自动脱敏 API Key 与令牌")
                                .font(NuwaFont.badge(fontScale))
                                .foregroundStyle(Color.nuwaLabelTertiary)
                        }
                    }
                    .tint(Color.nuwaBrand)

                    if includeLogs && !logStore.logs.isEmpty {
                        Button {
                            withAnimation { showLogPreview.toggle() }
                        } label: {
                            HStack {
                                Text(showLogPreview ? "收起日志预览" : "查看即将上传的日志")
                                    .font(NuwaFont.badge(fontScale))
                                    .foregroundStyle(Color.nuwaBrandText)
                                Spacer()
                                Image(systemName: showLogPreview ? "chevron.up" : "chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(Color.nuwaBrandText)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.99))

                        if showLogPreview {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(logStore.logs.suffix(15)) { entry in
                                    Text("[\(entry.level.rawValue.uppercased())] \(entry.source): \(entry.message)")
                                        .font(NuwaFont.sized(11, design: .monospaced, scale: fontScale))
                                        .foregroundStyle(Color.nuwaLabelSecondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(fieldBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    if let submitError {
                        Text(submitError)
                            .font(NuwaFont.caption(fontScale))
                            .foregroundStyle(.red)
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            if submitting {
                                ProgressView().tint(.white).controlSize(.small)
                            }
                            Text(submitting ? "正在上报..." : "提交反馈并生成记录码")
                                .font(NuwaFont.sized(15, weight: .semibold, scale: fontScale))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: max(46, 30 + 16 * fontScale))
                        .background(
                            (submitting || descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                ? Color.nuwaBrand.opacity(0.4)
                                : Color.nuwaBrand,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.98))
                    .disabled(submitting || descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(16)
                .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func qqGroupCard(hasReportCode: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("官方反馈交流 QQ 群")
                    .font(NuwaFont.sized(14, weight: .semibold, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                Text(
                    hasReportCode
                        ? "群号：\(Self.qqGroupNumber) · 可直接进群发送上方记录码"
                        : "群号：\(Self.qqGroupNumber) · 欢迎进群反馈问题或交流使用"
                )
                .font(NuwaFont.badge(fontScale))
                .foregroundStyle(Color.nuwaLabelSecondary)
            }

            HStack(spacing: 10) {
                Button {
                    openQQGroup()
                } label: {
                    Text("打开 QQ 加群")
                        .font(NuwaFont.sized(13, weight: .semibold, scale: fontScale))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.nuwaBrand, in: Capsule())
                }
                .buttonStyle(NuwaTactileButtonStyle())

                Button {
                    copyQQGroupNumber(notInstalledFallback: false)
                } label: {
                    Text(qqCopied ? "已复制群号" : "复制群号")
                        .font(NuwaFont.sized(13, weight: .medium, scale: fontScale))
                        .foregroundStyle(Color.nuwaLabelPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .nuwaPillSurface()
                }
                .buttonStyle(NuwaTactileButtonStyle())
            }

            if let qqHint {
                Text(qqHint)
                    .font(NuwaFont.badge(fontScale))
                    .foregroundStyle(Color.nuwaBrandText)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func openQQGroup() {
        guard let url = Self.qqGroupUrl else {
            copyQQGroupNumber(notInstalledFallback: true)
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened {
                DispatchQueue.main.async {
                    copyQQGroupNumber(notInstalledFallback: true)
                }
            }
        }
    }

    private func copyQQGroupNumber(notInstalledFallback: Bool) {
        UIPasteboard.general.string = Self.qqGroupNumber
        qqCopied = true
        qqHint = notInstalledFallback
            ? "未检测到手机 QQ，已复制群号 \(Self.qqGroupNumber)，可在 QQ 搜索加群"
            : "已复制 QQ 群号 \(Self.qqGroupNumber)，可在 QQ 搜索加群"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            qqCopied = false
            qqHint = nil
        }
    }

    private func submit() async {
        let trimmed = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            submitError = "请简要描述您遇到的问题"
            return
        }
        submitting = true
        submitError = nil
        defer { submitting = false }
        do {
            let result = try await logStore.submitReport(
                issueType: issueType,
                description: trimmed,
                contact: contactText,
                includeLogs: includeLogs,
                settings: settings
            )
            reportCode = result.code
            copied = false
        } catch {
            submitError = error.localizedDescription
        }
    }
}
