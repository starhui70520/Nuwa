"""
模块职责：独立于 ArkTS 解码器之外的宿主机 Python 只读离线校验脚本，逐条核验 `ArchiveProbe` 导出的 3 万 / 10 万 / 30 万会话合成 ZIP32/ZIP64 备份包的字节摘要、目录结构与消息内容精确性。
调用链与依赖：在宿主机 Python 3 环境下通过命令行直接执行，仅依赖标准库（`zipfile`、`json.JSONDecoder`、`hashlib`），对从模拟器拉回的导出 ZIP 归档做交叉审计。
核心约束：
1. 全程严格只读流式扫描，不解压落盘、不修改归档文件；`chat_session_index.json` 通过 128 KiB 滑动窗口与 `raw_decode` 增量解析以保持常数级内存占用。
2. 当会话数 >= 65534 时强制校验归档尾部存在 ZIP64 EOCD（`PK\\x06\\x06`）与 Locator（`PK\\x06\\x07`）签名，并逐行比对索引元数据与会话正文的头字段及问答片段。
"""
import argparse
import hashlib
import io
import json
import time
import zipfile
from pathlib import Path


def check(condition, hint):
    """断言条件成立，否则抛出携带具体失败原因的 `ValueError`。"""
    if not condition:
        raise ValueError(hint)


def manifest_rows(stream):
    """基于滑动字符缓冲与 `JSONDecoder.raw_decode` 增量流式解码紧凑 JSON 数组条目，避免一次性载入巨型索引文件。"""
    reader = io.TextIOWrapper(stream, encoding="utf-8")
    decoder = json.JSONDecoder()
    data = ""
    start = 0
    first = True
    while True:
        if len(data) - start < 4096:
            data = data[start:] + reader.read(128 * 1024)
            start = 0
        if len(data) - start == 1 and data[start] == "]":
            check(not reader.read(1), "Unexpected suffix in index")
            return
        check(data[start:start + 1] == ("[" if first else ","), "Malformed index array")
        first = False
        row, start = decoder.raw_decode(data, start + 1)
        yield row


def verify(archive, count):
    """计算归档全文 SHA-256，校验 ZIP64 结构、条目唯一性、`manifest.json` 版本及全部 `count` 条会话索引与消息正文一致性。"""
    started = time.monotonic()
    digest = hashlib.sha256()
    with archive.open("rb") as src:
        for part in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(part)
        src.seek(-128, 2)
        end = src.read()
        is64 = b"PK\x06\x06" in end and b"PK\x06\x07" in end
    check(is64 or count < 65534, "Missing ZIP64 record")
    with zipfile.ZipFile(archive, "r") as zf:
        info = zf.infolist()
        check(len(info) == count + 2 and len(zf.NameToInfo) == len(info), "Missing or duplicate ZIP entry")
        check(json.loads(zf.read("manifest.json"))["export_format_version"] == 3, "Unknown backup version")
        seen = 0
        with zf.open("chat_session_index.json") as index:
            for i, row in enumerate(manifest_rows(index)):
                sid = "d-" + str(i)
                title = "旧档案 TitlePin" if not i else f"短篇 第{i}册"
                check(row["id"] == sid and row["title"] == title and row["message_count"] == 2, f"Wrong row {i}")
                file = info[i + 1]
                check(file.filename == f"chat_sessions/{sid}.json" and file.file_size < 65536, f"Wrong file {i}")
                body = json.loads(zf.read(file))
                check(all(row[key] == body[key] for key in ("id", "title", "inserted_at", "updated_at", "pinned")),
                      f"Header mismatch {i}")
                question, answer = body["messages"]
                check(question["role"] == "USER" and question["id"] == 1 and question["parent_id"] is None and
                      question["fragments"] == [{"type": "REQUEST", "content": f"续写第{i}章"}], f"Wrong question {i}")
                content = f"风吹过青石街道。Jump{i}x" + ("" if i else " 旧档案 BodyPin 🧭")
                check(answer["role"] == "ASSISTANT" and answer["id"] == body["current_message_id"] == 2 and
                      answer["parent_id"] == 1 and answer["fragments"] == [{"type": "RESPONSE", "content": content}],
                      f"Wrong answer {i}")
                seen += 1
        check(seen == count, "Wrong index count")
        return {"sessions": seen, "messages": seen * 2, "entries": len(info), "zip64": is64,
                "bytes": archive.stat().st_size, "sha256": digest.hexdigest(),
                "host_seconds": round(time.monotonic() - started, 3)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", type=Path)
    parser.add_argument("--sessions", required=True, type=int, choices=[30000, 100000, 300000])
    args = parser.parse_args()
    print(json.dumps(verify(args.archive, args.sessions)))
