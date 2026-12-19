/**
 * @file main.cpp
 * @brief Nuwa PC (Qt 6 Widgets C++) 桌面客户端应用入口。
 *
 * 模块职责：
 * - 配置高分屏非取整缩放策略 (`PassThrough`)、Fusion 跨平台统一控件风格与全局默认中文字体。
 * - 解析便携模式 (`<appDir>/data` 已存在且可写) 或系统用户数据目录 (`AppLocalDataLocation`)，先获取目录级单写实例锁 (`Nuwa::DataDirLock`)，仅在持锁成功后才实例化并展示主窗口 `Nuwa::NuwaMainWindow`、启动 Qt 事件循环。
 *
 * 调用链与依赖：
 * - 上游：操作系统进程启动入口 `main()`。
 * - 下游：`MainWindow.h` (`Nuwa::NuwaMainWindow`)、`KnowledgeDatabase.h` (`Nuwa::DataDirLock`) 及 Qt Widgets (`QApplication`, `QMessageBox`)。
 *
 * 核心约束：必须在 `QApplication` 构造前设置 High-DPI 缩放策略；必须在打开数据库或构造 `NuwaMainWindow` 前持有同一数据目录的排他单写锁，阻断多实例并写覆盖配置或误杀流式会话状态。
 */
#include "MainWindow.h"

#include <QApplication>
#include <QDir>
#include <QFont>
#include <QMessageBox>
#include <memory>

int main(int argc, char *argv[]) {
    QApplication::setHighDpiScaleFactorRoundingPolicy(Qt::HighDpiScaleFactorRoundingPolicy::PassThrough);
    QApplication app(argc, argv);
    app.setStyle(QStringLiteral("Fusion"));
    app.setApplicationName(QStringLiteral("Nuwa PC"));
    app.setFont(QFont(QStringLiteral("Microsoft YaHei UI"), 10));

    const QString dataDir = Nuwa::resolveAppDataDir(QCoreApplication::applicationDirPath());
    auto writerLock = std::make_unique<Nuwa::DataDirLock>(dataDir);
    if (!writerLock->tryAcquire()) {
        QString title = QStringLiteral("Nuwa PC 已在运行");
        QString detail;
        if (writerLock->error() == QLockFile::LockFailedError) {
            detail = QStringLiteral("已有另一个 Nuwa PC 实例正在使用同一数据目录：\n%1\n\n"
                                    "为避免多实例同时写入导致设置被旧配置覆盖或正在生成的回复被误中断，"
                                    "请先关闭已打开的窗口后再启动。")
                         .arg(QDir::toNativeSeparators(dataDir));
            qint64 pid = 0;
            QString host;
            QString ownerApp;
            if (writerLock->ownerInfo(&pid, &host, &ownerApp) && pid > 0) {
                detail += QStringLiteral("\n\n当前占用进程：%1 (PID %2)")
                              .arg(ownerApp.isEmpty() ? QStringLiteral("Nuwa PC") : ownerApp)
                              .arg(pid);
            }
        } else {
            title = QStringLiteral("无法锁定数据目录");
            detail = QStringLiteral("无法在数据目录创建实例锁文件：\n%1\n\n"
                                    "请检查目录读写权限或磁盘空间后重试。")
                         .arg(QDir::toNativeSeparators(dataDir));
        }
        QMessageBox::warning(nullptr, title, detail);
        return 1;
    }

    Nuwa::NuwaMainWindow win(dataDir, nullptr, nullptr, std::move(writerLock));
    win.show();
    return app.exec();
}
