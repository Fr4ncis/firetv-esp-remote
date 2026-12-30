#!/usr/bin/env python3
"""Send command lines to the ESP32 remote and print each reply.

    tools/send.py HOME            one key
    tools/send.py DOWN DOWN SELECT
    tools/send.py "TEXT Hello, world"
    tools/send.py "C 223 1500"    raw consumer usage, held 1.5 s
    tools/send.py LIST PAIR       paired Fire TVs; accept a new one
    tools/send.py "USE 28:84:85:aa:bb:cc"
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
    # A command may print detail lines (LIST prints one per device) before its OK/ERR line.
    while not reply.endswith(b"\n") or not reply.splitlines()[-1].startswith((b"OK", b"ERR")):
        if not select.select([fd], [], [], timeout)[0]:
            return "ERR no reply"
        reply += os.read(fd, 256)
    return reply.decode(errors="replace").strip()


if __name__ == "__main__":
    args = sys.argv[1:] or sys.exit(__doc__)
    fd = open_port()
    if args == ["--check"]:
        last = lambda command: send(fd, command).splitlines()[-1]  # skip detail lines
        assert last("STATUS").startswith("OK connected="), "STATUS"
        assert last("ADVERTISE").startswith(("OK ", "ERR no Fire TV selected")), "ADVERTISE"
        assert last("LIST").startswith("OK "), "LIST"
        for command in ("USE", "USE 00:11:22:33:44:55", "FORGET nope", "NAME 00:11:22:33:44:55 x"):
            assert last(command) == "ERR not a paired address", command
        assert last("TEXT") == "ERR no text", "empty TEXT"
        assert last("TEXT caf\u00e9") == "ERR unsupported character", "non-ASCII TEXT"
        assert last("NOPE") == "ERR unknown command", "unknown command"
        assert last("C zz") == "ERR bad usage", "bad hex"
        assert last("K 100") == "ERR bad usage", "keyboard usage over 0xFF"
        print("protocol ok")
    else:
        failed = False
        for line in args:
            reply = send(fd, line)
            print(f"{line}: {reply}")
            failed |= not reply.startswith("OK")
        sys.exit(failed)
