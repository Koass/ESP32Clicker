#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
刷固件时随机蓝牙名工具（适配 v2.6 / v2.6.1 / v2.6.2 固件）：
- 每次运行用密码学随机（secrets）生成新蓝牙名 Mouse-XXXX（10 个 ASCII 字符），
  替换固件里现有 10 字符名字槽，重算 ESP32 镜像 XOR 校验和与 SHA-256 后刷入 0x10000（保留 NVS 配对密钥）。
- 刷完后板子无论断电重启多少次都固定使用这个名字，直到下次重刷。
用法：
  python tools/flash_random_name.py COM3 --bin esp32c3_hid_clicker_template.bin
  如自动检测不到名字槽（固件里有多个 Mouse-XXXX 字符串），可用 --old-name Mouse-XHBU 指定原名字。
"""
import sys, os, struct, hashlib, secrets, argparse, subprocess, re

FALLBACK_MARKER = b"Mouse-S101"

def find_name_marker(raw: bytes, explicit_old: str = "") -> bytes:
    if explicit_old:
        m = explicit_old.encode("ascii")
        if len(m) != 10:
            raise RuntimeError("--old-name 必须是恰好 10 个 ASCII 字符（如 Mouse-XHBU）")
        if raw.count(m) != 1:
            raise RuntimeError(f"指定原名字 {explicit_old} 在固件中出现 {raw.count(m)} 次，期望恰好 1 次")
        return m
    if raw.count(FALLBACK_MARKER) == 1:
        return FALLBACK_MARKER
    # 固件已预烘焙其它随机名（如 Mouse-XHBU）：在二进制中匹配 10 字符 Mouse-XXXX
    cands = sorted(set(m.group(0) for m in re.finditer(rb"Mouse-[A-HJ-NP-Z2-9]{4}", raw)))
    exact = [c for c in cands if len(c) == 10 and raw.count(c) == 1]
    if len(exact) == 1:
        return exact[0]
    raise RuntimeError(f"未能唯一确定固件名字槽（候选 {exact}），请用 --old-name 显式指定当前名字（如 Mouse-XHBU）")

def main():
    parser = argparse.ArgumentParser(description="Flash ESP32-C3 with a random name baked into firmware")
    parser.add_argument("port", nargs="?", default="COM3", help="串口号，默认 COM3")
    parser.add_argument("--bin", default="esp32c3_hid_clicker_template.bin", help="模板或预烘焙 app bin 路径")
    parser.add_argument("--old-name", default="", help="可选：固件当前名字（10字符），省略时自动识别")
    parser.add_argument("--esptool", default=os.environ.get("ESPTOOL", "esptool"), help="esptool 可执行命令路径")
    args = parser.parse_args()

    chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    new_name = "Mouse-" + "".join(secrets.choice(chars) for _ in range(4))
    raw = open(args.bin, "rb").read()
    marker = find_name_marker(raw, args.old_name)
    patched = bytearray(raw.replace(marker, new_name.encode("ascii"), 1))

    off = 24
    xor_sum = 0xEF
    for _ in range(patched[1]):
        _, dlen = struct.unpack("<II", bytes(patched[off:off+8]))
        for b in patched[off+8:off+8+dlen]:
            xor_sum ^= b
        off += 8 + dlen
    chk_off = ((off + 15) // 16) * 16 - 1
    patched[chk_off] = xor_sum
    patched[chk_off+1:chk_off+33] = hashlib.sha256(bytes(patched[:chk_off+1])).digest()

    out_bin = os.path.abspath("_flashed_random_app.bin")
    open(out_bin, "wb").write(bytes(patched))
    print(f"原名 {marker.decode()} -> 新随机名 {new_name}（密码学随机）", flush=True)

    subprocess.run([
        args.esptool, "--chip", "esp32c3", "--port", args.port, "--baud", "460800",
        "write-flash", "--flash-mode", "dio", "--flash-freq", "80m", "--flash-size", "4MB",
        "0x10000", out_bin
    ], check=True)
    print("刷写完成！蓝牙名将固定为", new_name, "（断电重启不变，下次重刷才会变）。", flush=True)

if __name__ == "__main__":
    main()
