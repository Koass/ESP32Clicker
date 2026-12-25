#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
刷固件时随机蓝牙名工具（适配 v2.6 固件）：
- 每次运行时生成一个随机蓝牙名（Mouse-XXXX），写入固件模板占位符 Mouse-S101，
  并重算 ESP32 镜像 XOR 校验和与 SHA-256 哈希后刷入 0x10000（保留 NVS 蓝牙配对密钥）。
- 刷完后板子无论断电重启多少次都固定使用这个名字，直到下次重新运行本脚本才会换新的随机名。
用法：
  python tools/flash_random_name.py COM3 --bin path/to/esp32c3_hid_clicker_template.bin
"""
import sys, os, struct, hashlib, random, subprocess, argparse

MARKER = b"Mouse-S101"

def main():
    parser = argparse.ArgumentParser(description="Flash ESP32-C3 v2.6 with a random name baked into firmware")
    parser.add_argument("port", nargs="?", default="COM3", help="串口号，默认 COM3")
    parser.add_argument("--bin", default="esp32c3_hid_clicker_template.bin", help="含 Mouse-S101 占位符的模板 app bin 路径")
    parser.add_argument("--esptool", default=os.environ.get("ESPTOOL", "esptool"), help="esptool 可执行命令路径")
    args = parser.parse_args()

    chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    new_name = "Mouse-" + "".join(random.choice(chars) for _ in range(4))
    raw = open(args.bin, "rb").read()
    if raw.count(MARKER) != 1:
        raise RuntimeError("模板固件中必须恰好包含一次占位符 Mouse-S101（请使用 v2.6 模板固件）")

    patched = bytearray(raw.replace(MARKER, new_name.encode("ascii"), 1))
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
    print("本次刷入的随机蓝牙名为：", new_name, flush=True)

    subprocess.run([
        args.esptool, "--chip", "esp32c3", "--port", args.port, "--baud", "460800",
        "write-flash", "--flash-mode", "dio", "--flash-freq", "80m", "--flash-size", "4MB",
        "0x10000", out_bin
    ], check=True)
    print("刷写完成！蓝牙名将固定为", new_name, "（断电重启不变，下次重刷才会变）。", flush=True)

if __name__ == "__main__":
    main()
