/**
 * @file TestSupport.h
 * @brief Nuwa Qt 桌面端离线测试公共夹具：独立 SQLite 故障注入探针与纯内存 SSE 网络回放桩。
 *
 * 模块职责：
 * - `Probe`：使用与被测库完全隔离的匿名 SQLite 连接执行外部并发改写、表结构破坏或 `RAISE(ABORT)` / `RAISE(IGNORE)` 触发器故障注入。
 * - `MemoryReply` / `Replay`：继承 `QNetworkReply` 与 `QNetworkAccessManager`，在零外部套接字条件下模拟分块到达 (`readyRead` + `finished` 尾块投递)、流挂起、中途断网及 HTTP 错误码。
 * - 提供离线合成消息、记忆条目、`offline()` 设置与 OpenAI SSE 事件帧构造辅助函数。
 *
 * 调用链与依赖：
 * - 上游：`TestCredentials.cpp`、`TestPersistence.cpp`、`TestHistory.cpp` 包含复用。
 * - 下游：`MainWindow.h` 及 `QtTest` 框架。
 *
 * 核心约束：测试全程离线运行，`offline()` 固定指向不可解析的 `.invalid` 保留域且仅通过内存 `Replay` 拦截请求，严禁触达真实网络。
 */
#pragma once

#include "MainWindow.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QMessageBox>
#include <QSqlError>
#include <QSqlQuery>
#include <QTemporaryDir>
#include <QtTest>
#include <cstring>

using namespace Nuwa;

namespace {
/** 独立 SQLite 连接观察与触发器故障注入探针（析构时自动关闭连接并从连接池移除）。 */
// Fault injection and observations use a different connection from the writer.
class Probe {
    const QString name = newId();
    QSqlDatabase db = QSqlDatabase::addDatabase("QSQLITE", name);
public:
    explicit Probe(const QString &path) {
        db.setDatabaseName(path);
        if (!db.open()) QTest::qFail("Could not open temporary database", __FILE__, __LINE__);
    }
    ~Probe() {
        db.close();
        db = {};
        QSqlDatabase::removeDatabase(name);
    }
    bool rejected(const QString &statement) {
        QSqlQuery q(db);
        return !q.exec(statement) && q.lastError().isValid();
    }
    QString sql(const QString &statement) {
        QSqlQuery q(db);
        if (!q.exec(statement)) QTest::qFail(qPrintable(q.lastError().text()), __FILE__, __LINE__);
        return q.isSelect() && q.next() ? q.value(0).toString() : QString();
    }
};

ChatMessage message(const QString &role, const QString &content, const QString &status = "done") {
    ChatMessage m;
    m.role = role;
    m.status = status;
    m.content = content;
    return m;
}

CharacterMemoryEntry memory(const QString &id) {
    CharacterMemoryEntry m;
    m.characterId = "card";
    m.id = id;
    m.content = "remember " + id;
    return m;
}

AppSettings offline(ApiProtocol protocol = ApiProtocol::OpenAI) {
    AppSettings settings;
    settings.authMode = AuthMode::ApiKey;
    settings.apiProtocol = protocol;
    settings.baseUrl = "https://offline.invalid";
    settings.apiModel = "offline-model";
    settings.apiKey = "synthetic";
    settings.systemPrompt = "offline-system";
    settings.thinkingEnabled = false;
    return settings;
}

const QByteArray openText = "data: {\"choices\":[{\"delta\":{\"content\":\"reply\"}}]}\r\n\r\n";
const QByteArray done = "data: [DONE]\n\n";
const QByteArray error = "data: {\"type\":\"error\",\"error\":{\"message\":\"private-marker\"}}\n\n";

struct Response {
    QByteArray bytes;
    int status = 200;
    bool hang = false;
    bool networkError = false;
};

/** 故意将后半段字节延迟至 `finished()` 投递的纯内存 `QNetworkReply`，覆盖流尾边界残余字节解析路径。 */
// The last bytes are deliberately delivered only at finished(). No external sockets.
class MemoryReply final : public QNetworkReply {
    Response response;
    qsizetype offset = 0;
    qsizetype limit = 0;
public:
    MemoryReply(const QNetworkRequest &request, const Response &script, QObject *parent)
        : QNetworkReply(parent), response(script) {
        setOperation(QNetworkAccessManager::PostOperation);
        setRequest(request);
        setUrl(request.url());
        setAttribute(QNetworkRequest::HttpStatusCodeAttribute, response.status);
        setHeader(QNetworkRequest::ContentTypeHeader, "text/event-stream");
        open(QIODevice::ReadOnly | QIODevice::Unbuffered);
        QTimer::singleShot(0, this, [this] {
            if (isFinished()) return;
            limit = response.hang ? response.bytes.size() : response.bytes.size() / 2;
            emit readyRead();
            if (response.hang || isFinished()) return;
            limit = response.bytes.size();
            if (response.networkError) setError(RemoteHostClosedError, "synthetic transport failure");
            setFinished(true);
            emit finished();
        });
    }
    void abort() override {
        if (isFinished()) return;
        setError(OperationCanceledError, "aborted");
        setFinished(true);
        emit finished();
    }
    qint64 bytesAvailable() const override { return limit - offset + QNetworkReply::bytesAvailable(); }
    qint64 readData(char *dest, qint64 capacity) override {
        if (offset == limit) return isFinished() ? -1 : 0;
        const auto size = std::min<qint64>(capacity, limit - offset);
        std::memcpy(dest, response.bytes.constData() + offset, size);
        offset += size;
        return size;
    }
};

/** 记录请求体并按预设队列顺序回放 `MemoryReply` 的离线 `QNetworkAccessManager` 测试替身。 */
class Replay final : public QNetworkAccessManager {
public:
    QList<Response> responses;
    QList<QByteArray> requests;
protected:
    QNetworkReply *createRequest(Operation op, const QNetworkRequest &request, QIODevice *body) override {
        if (op != PostOperation || !body || responses.isEmpty()) QTest::qFail("Unexpected request", __FILE__, __LINE__);
        requests.append(body ? body->readAll() : QByteArray());
        return new MemoryReply(request, responses.isEmpty() ? Response{error} : responses.takeFirst(), this);
    }
};

QByteArray openEvent(const QString &text) {
    const QJsonObject delta{{"content", text}};
    const QJsonObject obj{{"choices", QJsonArray{QJsonObject{{"delta", delta}}}}};
    return "data: " + QJsonDocument(obj).toJson(QJsonDocument::Compact) + "\n\n";
}
} // namespace
