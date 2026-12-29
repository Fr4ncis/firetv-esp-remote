#!/usr/bin/env python3
"""Send command lines to the ESP32 remote and print each reply.

    tools/send.py HOME            one key
    tools/send.py DOWN DOWN SELECT
    tools/send.py "TEXT Hello, world"
    tools/send.py "C 223 1500"    raw consumer usage, held 1.5 s
    tools/send.py --check         self-check of the serial protocol
"""
import glob
import os
import select
import sys
import termios
import tty


def open_port():
    ports = glob.glob("/dev/cu.usbmodem*")
    port = os.environ.get("REMOTE_PORT") or (ports[0] if ports else sys.exit("no /dev/cu.usbmodem* port"))
    fd = os.open(port, os.O_RDWR | os.O_NOCTTY)
    tty.setraw(fd)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd


def send(fd, line, timeout=20):
    os.write(fd, line.encode() + b"\n")
    reply = b""
    while not reply.endswith(b"\n"):
        if not select.select([fd], [], [], timeout)[0]:
            return "ERR no reply"
        reply += os.read(fd, 256)
    return reply.decode(errors="replace").strip()


if __name__ == "__main__":
    args = sys.argv[1:] or sys.exit(__doc__)
    fd = open_port()
    if args == ["--check"]:
        assert send(fd, "STATUS").startswith("OK connected="), "STATUS"
        assert send(fd, "ADVERTISE") in ("OK advertising", "OK already connected"), "ADVERTISE"
        assert send(fd, "TEXT") == "ERR no text", "empty TEXT"
        assert send(fd, "TEXT caf\u00e9") == "ERR unsupported character", "non-ASCII TEXT"
        assert send(fd, "NOPE") == "ERR unknown command", "unknown command"
        assert send(fd, "C zz") == "ERR bad usage", "bad hex"
        assert send(fd, "K 100") == "ERR bad usage", "keyboard usage over 0xFF"
        print("protocol ok")
    else:
        failed = False
        for line in args:
            reply = send(fd, line)
            print(f"{line}: {reply}")
            failed |= not reply.startswith("OK")
        sys.exit(failed)
