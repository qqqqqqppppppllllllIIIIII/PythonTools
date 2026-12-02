# -*- coding: utf-8 -*-
"""CI 用：从 hf-mirror 下载两个 MLC 模型文件到 <repo>/models/{3b,15b}"""
import json
import os
import sys
import time
import threading
import urllib.request

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

BASE = "https://hf-mirror.com"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEST = os.path.join(ROOT, "models")
REPOS = {
    "3b": "mlc-ai/Qwen2.5-Coder-3B-Instruct-q4f16_1-MLC",
    "15b": "mlc-ai/Qwen2.5-Coder-1.5B-Instruct-q4f16_1-MLC",
}
THREADS = 4
lock = threading.Lock()
done_bytes = [0]
done_files = [0]
errors = []


def log(msg):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), msg), flush=True)


def api_files(repo):
    url = "%s/api/models/%s/tree/main?recursive=true" % (BASE, repo)
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = json.load(r)
    return [f for f in data if f.get("type") == "file"]


def fetch(url, dest, size, retries=6):
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    for attempt in range(1, retries + 1):
        try:
            have = os.path.getsize(dest) if os.path.exists(dest) else 0
            if have == size:
                with lock:
                    done_bytes[0] += size
                    done_files[0] += 1
                return
            if have > size:
                os.remove(dest)
                have = 0
            headers = {"User-Agent": "Mozilla/5.0"}
            if have:
                headers["Range"] = "bytes=%d-" % have
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as r:
                with open(dest, "ab" if have else "wb") as f:
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        with lock:
                            done_bytes[0] += len(chunk)
            if os.path.getsize(dest) != size:
                raise IOError("大小不符")
            with lock:
                done_files[0] += 1
                if done_files[0] % 10 == 0:
                    log("进度 %d 文件 / %.2f GiB" % (done_files[0], done_bytes[0] / 1073741824))
            return
        except Exception as e:
            log("重试 %d/%d %s: %s" % (attempt, retries, os.path.basename(dest), e))
            time.sleep(min(3 * attempt, 20))
    with lock:
        errors.append(dest)


def main():
    os.makedirs(DEST, exist_ok=True)
    jobs, total = [], 0
    for tag, repo in REPOS.items():
        files = api_files(repo)
        repo_total = sum(f.get("size", 0) for f in files)
        for f in files:
            jobs.append(("%s/%s/resolve/main/%s" % (BASE, repo, f["path"]),
                         os.path.join(DEST, tag, f["path"]), f.get("size", 0)))
        total += repo_total
        log("%s: %d 个文件, %.2f GiB" % (tag, len(files), repo_total / 1073741824))
    need = total
    log("合计 %.2f GiB" % (need / 1073741824))

    queue = list(jobs)
    qlock = threading.Lock()

    def worker():
        while True:
            with qlock:
                if not queue:
                    return
                url, dest, size = queue.pop(0)
            fetch(url, dest, size)

    threads = [threading.Thread(target=worker) for _ in range(THREADS)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    got = 0
    for _, dest, size in jobs:
        if os.path.exists(dest):
            got += os.path.getsize(dest)
    log("完成: %d/%d 文件, %.2f GiB, 错误 %d" % (done_files[0], len(jobs), got / 1073741824, len(errors)))
    if errors or got != need:
        for e in errors:
            log("失败: " + e)
        log("校验失败: 期望 %d 字节, 实得 %d 字节" % (need, got))
        sys.exit(1)


if __name__ == "__main__":
    main()
