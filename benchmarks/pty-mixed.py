"""Generate the extra 2.7.2 PTY inputs, independently of any terminal app."""
import hashlib
import json

TARGET_BYTES = 8 * 1024 * 1024


def patterns():
    logs = {key: bytearray() for key in (
        "rgb-log", "synchronized-status", "cjk-accents", "colour-cjk", "cursor-redraw"
    )}
    for i in range(1024):
        fg = f"\x1b[38;2;{37 * i % 256};{i // 4 % 256};{(i * 11 + 13) % 256}m"
        logs["rgb-log"] += f"{fg}node {i}\x1b[0m done\r\n".encode()
        logs["synchronized-status"] += (
            f"\x1b[?2026h\x1b[H\x1b[2K{fg}agent {i}\x1b[0m\r\nok\x1b[?2026l"
        ).encode()
        logs["cjk-accents"] += (
            f"日本語 e\u0301 cafe\u0301 {i:06d} file {i:04d}.py 進度更新 변경 사항\r\n"
        ).encode()
        logs["colour-cjk"] += (
            f"{fg}第 {i} 號\x1b[0m 🎵 行チェック CJK hello {i}\r\n"
        ).encode()
        logs["cursor-redraw"] += (
            f"\x1b[{1 + i % 23};{1 + i % 40}H\x1b[2K\x1b[3{i % 7}m› build {i} …\x1b[0m"
        ).encode()
    return {name: bytes(pattern) for name, pattern in logs.items()}


def payloads():
    return {name: pattern * (TARGET_BYTES // len(pattern)) for name, pattern in patterns().items()}


def metadata():
    return {name: dict(payload_bytes=len(p), payload_sha256=hashlib.sha256(p).hexdigest())
            for name, p in payloads().items()}


if __name__ == "__main__":
    print(json.dumps(metadata(), indent=2))
