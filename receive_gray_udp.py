#!/usr/bin/env python3
"""
Receive and display the OV5640 grayscale-over-UDP stream from the FPGA.

FPGA packet format:
  first packet of frame:  F0 5A A5 0F + width[15:0] + height[15:0] + first line
  remaining packets:     one RGB565 line

The current FPGA design sends grayscale pixels encoded as RGB565 so it remains
compatible with the original OV5640 UDP PC display format.
"""

from __future__ import annotations

import argparse
import os
import socket
import struct
import sys
import time
from collections import Counter
from dataclasses import dataclass
from typing import Optional


FRAME_MAGIC = b"\xf0\x5a\xa5\x0f"
SHIFTED_FRAME_MAGIC = FRAME_MAGIC[1:]
DEFAULT_WIDTH = 640
DEFAULT_HEIGHT = 480
DEFAULT_PORT = 1234
DEFAULT_BOARD_IP = "192.168.1.10"


def rgb565_to_rgb888(src: bytes, width: int, height: int, byte_order: str = "normal", force_gray: bool = False) -> bytes:
    """Convert a width*height RGB565 frame to packed RGB888 bytes."""
    pixel_count = width * height
    expected = pixel_count * 2
    if len(src) < expected:
        raise ValueError(f"frame too short: {len(src)} bytes, expected {expected}")

    out = bytearray(pixel_count * 3)
    j = 0
    for i in range(0, expected, 2):
        if byte_order == "swap":
            hi = src[i + 1]
            lo = src[i]
        else:
            hi = src[i]
            lo = src[i + 1]
        r5 = hi >> 3
        g6 = ((hi & 0x07) << 3) | (lo >> 5)
        b5 = lo & 0x1F

        r = (r5 << 3) | (r5 >> 2)
        g = (g6 << 2) | (g6 >> 4)
        b = (b5 << 3) | (b5 >> 2)
        if force_gray:
            y = (77 * r + 150 * g + 29 * b) >> 8
            r = g = b = y

        out[j] = r
        out[j + 1] = g
        out[j + 2] = b
        j += 3
    return bytes(out)


class TkViewer:
    def __init__(self, width: int, height: int) -> None:
        import tkinter as tk

        self.tk = tk
        self.root = tk.Tk()
        self.root.title("OV5640 Gray UDP Viewer")
        self.label = tk.Label(self.root)
        self.label.pack()
        self.photo = tk.PhotoImage(width=width, height=height)
        self.label.configure(image=self.photo)
        self._closed = False
        self.root.protocol("WM_DELETE_WINDOW", self._close)

    def _close(self) -> None:
        self._closed = True
        self.root.destroy()

    @property
    def closed(self) -> bool:
        return self._closed

    def poll(self) -> None:
        if self._closed:
            return
        try:
            self.root.update_idletasks()
            self.root.update()
        except self.tk.TclError:
            self._closed = True

    def show(self, rgb888: bytes, width: int, height: int) -> None:
        # PPM is accepted by Tk PhotoImage and avoids external image packages.
        ppm = b"P6\n%d %d\n255\n" % (width, height) + rgb888
        self.photo.configure(data=ppm, format="PPM")
        self.poll()


class Cv2Viewer:
    def __init__(self, width: int, height: int) -> None:
        import cv2
        import numpy as np

        self.cv2 = cv2
        self.np = np
        self.closed = False
        cv2.namedWindow("OV5640 Gray UDP Viewer", cv2.WINDOW_NORMAL)
        cv2.resizeWindow("OV5640 Gray UDP Viewer", width, height)
        blank = np.zeros((height, width, 3), dtype=np.uint8)
        cv2.imshow("OV5640 Gray UDP Viewer", blank)
        self.poll()

    def show(self, rgb888: bytes, width: int, height: int) -> None:
        arr = self.np.frombuffer(rgb888, dtype=self.np.uint8).reshape((height, width, 3))
        bgr = self.cv2.cvtColor(arr, self.cv2.COLOR_RGB2BGR)
        self.cv2.imshow("OV5640 Gray UDP Viewer", bgr)
        self.poll()

    def poll(self) -> None:
        key = self.cv2.waitKey(1) & 0xFF
        if key in (27, ord("q")):
            self.closed = True


def create_viewer(kind: str, width: int, height: int):
    if kind in ("auto", "cv2"):
        try:
            return Cv2Viewer(width, height)
        except Exception as exc:
            if kind == "cv2":
                raise
            print(f"[info] OpenCV unavailable, falling back to tkinter: {exc}")
    return TkViewer(width, height)


@dataclass
class FrameAssembler:
    width: int = DEFAULT_WIDTH
    height: int = DEFAULT_HEIGHT
    lines_received: int = 0
    synced: bool = False
    headerless: bool = False

    def __post_init__(self) -> None:
        self.line_bytes = self.width * 2
        self.frame = bytearray(self.line_bytes * self.height)

    def reset_frame(self, width: int, height: int) -> None:
        self.width = width
        self.height = height
        self.line_bytes = width * 2
        self.frame = bytearray(self.line_bytes * height)
        self.lines_received = 0
        self.synced = True
        self.headerless = False

    def push_packet(self, payload: bytes) -> Optional[bytes]:
        if len(payload) >= 8 and payload[:4] == FRAME_MAGIC:
            width, height = struct.unpack(">HH", payload[4:8])
            if width <= 0 or height <= 0:
                self.synced = False
                return None
            self.reset_frame(width, height)
            line = payload[8:]
        elif len(payload) >= 7 and payload[:3] == SHIFTED_FRAME_MAGIC:
            width, height = struct.unpack(">HH", payload[3:7])
            if width <= 0 or height <= 0:
                self.synced = False
                return None
            self.reset_frame(width, height)
            line = payload[7:]
        else:
            if not self.synced:
                if len(payload) < self.line_bytes:
                    return None
                # Some FPGA builds stream one image line per UDP packet without
                # the frame header. In that case, lock to the first full line
                # received and emit a frame every height lines.
                self.lines_received = 0
                self.synced = True
                self.headerless = True
            line = payload

        if len(line) < self.line_bytes:
            # Incomplete UDP payload; wait for the next frame header.
            self.synced = False
            return None

        if self.lines_received >= self.height:
            return None

        start = self.lines_received * self.line_bytes
        self.frame[start:start + self.line_bytes] = line[:self.line_bytes]
        self.lines_received += 1

        if self.lines_received == self.height:
            self.synced = self.headerless
            self.lines_received = 0
            return bytes(self.frame)
        return None


def send_control(board_ip: str, port: int, value: bytes) -> None:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.sendto(value, (board_ip, port))


def save_ppm(path: str, rgb888: bytes, width: int, height: int) -> None:
    with open(path, "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (width, height))
        f.write(rgb888)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Receive OV5640 grayscale RGB565 video from FPGA over UDP."
    )
    parser.add_argument("--bind-ip", default="0.0.0.0", help="local IP to bind")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help="UDP port")
    parser.add_argument("--board-ip", default=DEFAULT_BOARD_IP, help="FPGA board IP")
    parser.add_argument("--no-start", action="store_true", help="do not send start command")
    parser.add_argument("--backend", choices=("auto", "cv2", "tk"), default="auto")
    parser.add_argument("--byte-order", choices=("normal", "swap"), default="normal",
                        help="RGB565 byte order in each UDP line")
    parser.add_argument("--force-gray", action="store_true",
                        help="convert received RGB565 to grayscale on the PC side")
    parser.add_argument("--save-dir", default="", help="optional directory for PPM snapshots")
    parser.add_argument("--save-every", type=int, default=0, help="save every Nth frame")
    parser.add_argument("--debug-packets", action="store_true",
                        help="print UDP payload length histogram and suspicious packet prefixes")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.save_dir:
        os.makedirs(args.save_dir, exist_ok=True)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.bind_ip, args.port))
    sock.settimeout(0.5)

    if not args.no_start:
        send_control(args.board_ip, args.port, b"1")
        print(f"[info] sent START to {args.board_ip}:{args.port}")

    assembler = FrameAssembler()
    viewer = create_viewer(args.backend, DEFAULT_WIDTH, DEFAULT_HEIGHT)
    frame_count = 0
    packet_count = 0
    header_count = 0
    last_payload_len = 0
    length_counts: Counter[int] = Counter()
    debug_printed = 0
    last_report = time.time()
    last_frames = 0
    last_packets = 0

    print(f"[info] listening on {args.bind_ip}:{args.port}")
    print("[info] press Ctrl+C in this terminal, or close the image window, to stop")

    try:
        while True:
            if getattr(viewer, "closed", False):
                break

            try:
                payload, _addr = sock.recvfrom(4096)
            except socket.timeout:
                poll = getattr(viewer, "poll", None)
                if poll is not None:
                    poll()
                now = time.time()
                if now - last_report >= 2.0:
                    print(
                        f"[info] waiting for video packets... "
                        f"packets={packet_count}, frames={frame_count}"
                    )
                    last_report = now
                    last_frames = frame_count
                    last_packets = packet_count
                continue

            packet_count += 1
            last_payload_len = len(payload)
            length_counts[len(payload)] += 1
            if (
                (len(payload) >= 4 and payload[:4] == FRAME_MAGIC) or
                (len(payload) >= 7 and payload[:3] == SHIFTED_FRAME_MAGIC)
            ):
                header_count += 1
            elif args.debug_packets and debug_printed < 20 and len(payload) != assembler.line_bytes:
                print(f"[debug] packet_len={len(payload)}, prefix={payload[:16].hex(' ')}")
                debug_printed += 1

            frame565 = assembler.push_packet(payload)
            if frame565 is None:
                now = time.time()
                if now - last_report >= 2.0:
                    poll = getattr(viewer, "poll", None)
                    if poll is not None:
                        poll()
                    pps = (packet_count - last_packets) / (now - last_report)
                    print(
                        f"[info] receiving packets but no complete frame yet: "
                        f"packets={packet_count}, headers={header_count}, "
                        f"lines={assembler.lines_received}/{assembler.height}, "
                        f"last_len={last_payload_len}, {pps:.0f} packets/s"
                    )
                    if args.debug_packets:
                        print(f"[debug] length_counts={dict(length_counts.most_common(8))}")
                    last_report = now
                    last_frames = frame_count
                    last_packets = packet_count
                continue

            rgb888 = rgb565_to_rgb888(
                frame565,
                assembler.width,
                assembler.height,
                byte_order=args.byte_order,
                force_gray=args.force_gray,
            )
            viewer.show(rgb888, assembler.width, assembler.height)

            frame_count += 1
            if args.save_dir and args.save_every > 0 and frame_count % args.save_every == 0:
                filename = os.path.join(args.save_dir, f"frame_{frame_count:06d}.ppm")
                save_ppm(filename, rgb888, assembler.width, assembler.height)

            now = time.time()
            if now - last_report >= 2.0:
                fps = (frame_count - last_frames) / (now - last_report)
                pps = (packet_count - last_packets) / (now - last_report)
                print(
                    f"[info] {assembler.width}x{assembler.height}, {fps:.1f} fps, "
                    f"{pps:.0f} packets/s, headers={header_count}, last_len={last_payload_len}"
                )
                if args.debug_packets:
                    print(f"[debug] length_counts={dict(length_counts.most_common(8))}")
                last_report = now
                last_frames = frame_count
                last_packets = packet_count
    except KeyboardInterrupt:
        pass
    finally:
        if not args.no_start:
            try:
                send_control(args.board_ip, args.port, b"0")
                print(f"[info] sent STOP to {args.board_ip}:{args.port}")
            except OSError:
                pass
        sock.close()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
