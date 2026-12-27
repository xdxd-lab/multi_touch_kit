#!/usr/bin/env python3
"""接收 mtk-server 的 TUIO 1.1（/tuio/2Dcur）並印出（只用標準函式庫，內含極簡 OSC 解碼）。

用法：python3 tuio_receiver.py [PORT] [秒數]   預設 3333
"""
import socket
import struct
import sys
import time


MAX_BUNDLE_DEPTH = 16
BUNDLE_HEADER = b"#bundle\0"
CURSOR_ADDRESS = "/tuio/2Dcur"

# 每個更新的觸點都有一筆 set。連同 OSC 字串的終止與補齊位元組一起比對。
SET_PREFIX = CURSOR_ADDRESS.encode("ascii") + b"\0,sifffff\0\0\0\0set\0"
SET_VALUES = struct.Struct(">ifffff")
SET_SIZE = len(SET_PREFIX) + SET_VALUES.size


class OSCDecodeError(ValueError):
    """The datagram is malformed or outside the supported OSC subset."""


def osc_string(data, offset, limit):
    end = data.find(b"\0", offset, limit)
    if end < 0:
        raise OSCDecodeError("missing OSC string terminator")
    next_offset = (end + 4) & ~3
    if next_offset > limit or any(data[end + 1:next_offset]):
        raise OSCDecodeError("invalid OSC string padding")
    try:
        return data[offset:end].decode("utf-8"), next_offset
    except UnicodeDecodeError as exc:
        raise OSCDecodeError("invalid OSC string encoding") from exc


def osc_message(data, offset, limit):
    address, offset = osc_string(data, offset, limit)
    tags, offset = osc_string(data, offset, limit)
    if not address.startswith("/") or not tags.startswith(","):
        raise OSCDecodeError("invalid OSC address or type tags")
    args = []
    for tag in tags[1:]:
        if tag == "s":
            value, offset = osc_string(data, offset, limit)
        elif tag in ("i", "f"):
            if limit - offset < 4:
                raise OSCDecodeError("truncated OSC argument")
            value = struct.unpack_from(">" + tag, data, offset)[0]
            offset += 4
        else:
            raise OSCDecodeError("unsupported OSC argument type")
        args.append(value)
    if offset != limit:
        raise OSCDecodeError("trailing OSC message bytes")
    if address == CURSOR_ADDRESS and args:
        if args[0] == "alive" and any(type(value) is not int for value in args[1:]):
            raise OSCDecodeError("invalid TUIO alive arguments")
        if args[0] == "set" and tags != ",sifffff":
            raise OSCDecodeError("invalid TUIO set arguments")
    return address, args


def osc_packet(data):
    messages = []

    def read(offset, limit, depth):
        if not data.startswith(BUNDLE_HEADER, offset, limit):
            # 元素邊界已對齊。只有格式與長度完全吻合時才一次解出所有數值。
            if limit - offset == SET_SIZE and data.startswith(SET_PREFIX, offset, limit):
                values = SET_VALUES.unpack_from(data, offset + len(SET_PREFIX))
                messages.append((CURSOR_ADDRESS, ["set", *values]))
            else:
                messages.append(osc_message(data, offset, limit))
            return
        if depth >= MAX_BUNDLE_DEPTH or limit - offset < 16:
            raise OSCDecodeError("invalid OSC bundle header or nesting depth")
        offset += 16
        while offset < limit:
            if limit - offset < 4:
                raise OSCDecodeError("truncated OSC element length")
            size = struct.unpack_from(">I", data, offset)[0]
            offset += 4
            if size == 0 or size % 4 or size > limit - offset:
                raise OSCDecodeError("invalid OSC element length")
            read(offset, offset + size, depth + 1)
            offset += size

    read(0, len(data), 0)
    return messages


def receive(sock, duration):
    end = time.monotonic() + duration if duration else None
    bundles = 0
    alive_max = 0
    while end is None or time.monotonic() < end:
        try:
            data, _ = sock.recvfrom(65535)
        except socket.timeout:
            continue
        try:
            messages = osc_packet(data)
        except OSCDecodeError:
            continue
        bundles += 1
        for address, args in messages:
            if address != CURSOR_ADDRESS or not args:
                continue
            if args[0] == "alive":
                alive_max = max(alive_max, len(args) - 1)
                if duration == 0:
                    print(f"alive {args[1:]}")
            elif args[0] == "set" and duration == 0:
                print(f"  set s_id={args[1]} x={args[2]:.3f} y={args[3]:.3f}")
    print(f"共收到 {bundles} 個 bundle，最多同時 {alive_max} 個 cursor")


def main():
    # 被 timeout 或管線結束前立即輸出。
    sys.stdout.reconfigure(line_buffering=True)
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 3333
    duration = float(sys.argv[2]) if len(sys.argv) > 2 else 0
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", port))
        sock.settimeout(0.5)
        print(f"等待 TUIO 127.0.0.1:{sock.getsockname()[1]} …")
        receive(sock, duration)


if __name__ == "__main__":
    main()
