# -*- coding: utf-8 -*-
"""CI 用：下载两个 MLC 模型文件到 <repo>/models/{3b,15b}（hf-mirror 优先，失败回退 huggingface）"""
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

MIRROR = "https://hf-mirror.com"
FALLBACK = "https://huggingface.co"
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


def api_files(base, repo):
    url = "%s/api/models/%s/tree/main?recursive=true" % (base, repo)
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = json.load(r)
    return [f for f in data if f.get("type") == "file"]


def fetch(repo, rel, dest, size, retries=8):
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    for attempt in range(1, retries + 1):
        base = FALLBACK if attempt <= retries // 2 else MIRROR
        url = "%s/%s/resolve/main/%s" % (base, repo, rel)
        try:
            if os.path.exists(dest) and os.path.getsize(dest) == size:
                with lock:
                    done_bytes[0] += size
                    done_files[0] += 1
                return
            # 每次都从零下载：镜像对 Range 请求可能返回完整响应，续传会写坏文件
            if os.path.exists(dest):
                os.remove(dest)
            req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
            with urllib.request.urlopen(req, timeout=120) as r:
                with open(dest, "wb") as f:
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        with lock:
                            done_bytes[0] += len(chunk)
            if os.path.getsize(dest) != size:
                raise IOError("大小不符 %d/%d" % (os.path.getsize(dest), size))
            with lock:
                done_files[0] += 1
                if done_files[0] % 10 == 0:
                    log("进度 %d 文件 / %.2f GiB" % (done_files[0], done_bytes[0] / 1073741824))
            return
        except Exception as e:
            log("重试 %d/%d %s (%s): %s" % (attempt, retries, os.path.basename(dest), base, e))
            if os.path.exists(dest):
                try:
                    os.remove(dest)
                except Exception:
                    pass
            time.sleep(min(3 * attempt, 20))
    with lock:
        errors.append(dest)


def main():
    os.makedirs(DEST, exist_ok=True)
    jobs, total = [], 0
    for tag, repo in REPOS.items():
        try:
            files = api_files(FALLBACK, repo)
        except Exception as e:
            log("huggingface API 失败(%s)，改用镜像列表" % e)
            files = api_files(MIRROR, repo)
        repo_total = sum(f.get("size", 0) for f in files)
        for f in files:
            jobs.append((repo, f["path"], os.path.join(DEST, tag, f["path"]), f.get("size", 0)))
        total += repo_total
        log("%s: %d 个文件, %.2f GiB" % (tag, len(files), repo_total / 1073741824))
    log("合计 %.2f GiB" % (total / 1073741824))

    queue = list(jobs)
    qlock = threading.Lock()

    def worker():
        while True:
            with qlock:
                if not queue:
                    return
                repo, rel, dest, size = queue.pop(0)
            fetch(repo, rel, dest, size)

    threads = [threading.Thread(target=worker) for _ in range(THREADS)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    got = 0
    for _, _, dest, size in jobs:
        if os.path.exists(dest):
            got += os.path.getsize(dest)
    log("完成: %d/%d 文件, %.2f GiB, 错误 %d" % (done_files[0], len(jobs), got / 1073741824, len(errors)))
    if errors or got != total:
        for e in errors:
            log("失败: " + e)
        log("校验失败: 期望 %d 字节, 实得 %d 字节" % (total, got))
        sys.exit(1)


if __name__ == "__main__":
    main()
