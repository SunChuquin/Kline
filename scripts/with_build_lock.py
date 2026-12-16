#!/usr/bin/env python3
"""同机 Xcode 构建互斥锁包装器。

本机 kline_deploy_mac.sh 与 Mac mini 上的 GitHub self-hosted runner 共用一把锁，
避免两路 xcodebuild 同时编译抢 CPU/内存；只做串行化，不共享编译产物。

用法：
    python3 scripts/with_build_lock.py <lock_file> <command> [args...]

使用 fcntl.flock(LOCK_EX)：持锁进程退出/被杀时由内核自动释放，不会留下死锁；
子命令的 stdout/stderr 原样透传，退出码与子命令一致。
"""
import fcntl
import os
import subprocess
import sys
import time


def main() -> int:
    if len(sys.argv) < 3:
        print("用法: python3 scripts/with_build_lock.py <lock_file> <command> [args...]", file=sys.stderr)
        return 2

    lock_file, command = sys.argv[1], sys.argv[2:]
    fd = os.open(lock_file, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"[build-lock] 等待同机其他 Xcode 构建完成（锁：{lock_file}）...", file=sys.stderr, flush=True)
            fcntl.flock(fd, fcntl.LOCK_EX)

        # 写入持锁信息（仅便于排查，不参与锁语义）
        os.ftruncate(fd, 0)
        os.lseek(fd, 0, os.SEEK_SET)
        os.write(fd, f"pid={os.getpid()} started={time.strftime('%Y-%m-%d %H:%M:%S')}\n".encode())
        print(f"[build-lock] 已获取构建锁（pid={os.getpid()}）", file=sys.stderr, flush=True)

        try:
            return subprocess.call(command)
        except FileNotFoundError:
            print(f"[build-lock] 命令不存在: {command[0]}", file=sys.stderr)
            return 127
    finally:
        os.close(fd)


if __name__ == "__main__":
    sys.exit(main())
