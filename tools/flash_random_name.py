#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
刷固件时随机蓝牙名工具（适配 v2.6 / v2.6.1 / v2.6.2 / v2.6.3 固件）：
- 每次运行用密码学随机（secrets）生成新蓝牙名 Mouse-XXXX（10 个 ASCII 字符），
  替换固件里现有 10 字符名字槽，重算 ESP32 镜像 XOR 校验和与 SHA-256 并回读校验后刷入 0x10000（保留配对密钥）。
- 刷完后板子无论断电重启多少次都固定使用这个名字，直到下次重刷。
用法：
  python flash_random_name.py COM4
  python tools/flash_random_name.py COM4 --bin path/to/esp32c3_hid_clicker.ino.bin
  如自动检测不到名字槽（固件里有多个 Mouse-XXXX 字符串），可用 --old-name Mouse-XHBU 指定原名。
"""
import os, struct, hashlib, secrets, argparse, subprocess, re

FALLBACK_MARKER = b"Mouse-S101"

def find_name_marker(raw: bytes, explicit_old: str = "") -> bytes:
    if explicit_old:
        try:
            m = explicit_old.encode("ascii")
        except UnicodeEncodeError:
            raise RuntimeError("--old-name 必须全为 ASCII 字母数字（例如 Mouse-XHBU），不能含中文等非 ASCII 字符")
        if len(m) != 10:
            raise RuntimeError("--old-name 必须是恰好 10 个 ASCII 字符（如 Mouse-XHBU）")
        if raw.count(m) != 1:
            raise RuntimeError(f"指定原名字 {explicit_old} 在固件中出现 {raw.count(m)} 次，期望恰好 1 次")
        return m
    if raw.count(FALLBACK_MARKER) == 1:
        return FALLBACK_MARKER
    cands = sorted(set(m.group(0) for m in re.finditer(rb"Mouse-[A-HJ-NP-Z2-9]{4}", raw)))
    exact = [c for c in cands if len(c) == 10 and raw.count(c) == 1]
    if len(exact) == 1:
        return exact[0]
    raise RuntimeError(f"未能唯一确定固件名字槽（候选 {exact}），请用 --old-name 显式指定当前名字（如 Mouse-XHBU）")

def patch_image(raw: bytes, new_name: str, marker: bytes) -> bytes:
    if len(new_name.encode("ascii")) != 10:
        raise RuntimeError("新名字必须为 10 字节")
    patched = bytearray(raw.replace(marker, new_name.encode("ascii"), 1))
    if patched[0] != 0xE9:
        raise RuntimeError("固件镜像头魔数不是 0xE9，不是有效 ESP32 镜像")
    off = 24
    xor_sum = 0xEF
    seg_count = patched[1]
    if seg_count == 0 or seg_count > 32:
        raise RuntimeError(f"镜像段数异常：{seg_count}")
    for _ in range(seg_count):
        if off + 8 > len(patched):
            raise RuntimeError("镜像段表越界")
        _, dlen = struct.unpack("<II", bytes(patched[off:off+8]))
        off += 8 + dlen
    off = 24
    for _ in range(seg_count):
        _, dlen = struct.unpack("<II", bytes(patched[off:off+8]))
        for b in patched[off+8:off+8+dlen]:
            xor_sum ^= b
        off += 8 + dlen
    chk_off = ((off + 15) // 16) * 16 - 1
    if chk_off + 33 > len(patched):
        raise RuntimeError("校验/哈希区域越界")
    patched[chk_off] = xor_sum
    patched[chk_off+1:chk_off+33] = hashlib.sha256(bytes(patched[:chk_off+1])).digest()
    return bytes(patched)

def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    parser = argparse.ArgumentParser(description="Flash ESP32-C3 with a random name baked into firmware")
    parser.add_argument("port", nargs="?", default="COM3", help="串口号，默认 COM3")
    parser.add_argument("--bin", default="", help="固件 app bin 路径（默认自动找脚本目录/当前目录下 esp32c3_hid_clicker.ino.bin）")
    parser.add_argument("--old-name", default="", help="可选：固件当前名字（10字符 ASCII），省略时自动识别")
    parser.add_argument("--esptool", default=os.environ.get("ESPTOOL", "esptool"), help="esptool 可执行命令路径")
    args = parser.parse_args()

    bin_path = args.bin
    if not bin_path:
        for cand in [os.path.join(script_dir, "esp32c3_hid_clicker.ino.bin"), os.path.abspath("esp32c3_hid_clicker.ino.bin")]:
            if os.path.exists(cand):
                bin_path = cand
                break
    if not bin_path or not os.path.exists(bin_path):
        raise FileNotFoundError("找不到固件 bin 文件，请用 --bin 指定 esp32c3_hid_clicker.ino.bin 的完整路径")

    with open(bin_path, "rb") as f:
        raw = f.read()
    chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    new_name = "Mouse-" + "".join(secrets.choice(chars) for _ in range(4))
    marker = find_name_marker(raw, args.old_name)
    out_bytes = patch_image(raw, new_name, marker)

    out_bin = os.path.abspath("_flashed_random_app.bin")
    with open(out_bin, "wb") as f:
        f.write(out_bytes)
    # 回读校验文件确实写入且校验/SHA 自洽
    with open(out_bin, "rb") as f:
        reread = f.read()
    if reread != out_bytes:
        raise RuntimeError("写入临时 bin 文件回读校验失败")

    print(f"固件 {bin_path}：原名 {marker.decode()} -> 新随机名 {new_name}（密码学随机，镜像校验/SHA已重算并回读验证）", flush=True)
    subprocess.run([
        args.esptool, "--chip", "esp32c3", "--port", args.port, "--baud", "460800",
        "write-flash", "--flash-mode", "dio", "--flash-freq", "80m", "--flash-size", "4MB",
        "0x10000", out_bin
    ], check=True)
    print("刷写完成！蓝牙名将固定为", new_name, "（断电重启不变，下次重刷才会变）。", flush=True)

if __name__ == "__main__":
    main()
