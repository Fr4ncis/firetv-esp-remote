#!/usr/bin/env python3
"""Send command lines to the ESP32 remote and print each reply.

    tools/send.py HOME            one key
    tools/send.py DOWN DOWN SELECT
    tools/send.py "TEXT Hello, world"
    tools/send.py "C 223 1500"    raw consumer usage, held 1.5 s
    tools/send.py LIST PAIR       paired Fire TVs; accept a new one
    tools/send.py "USE 28:84:85:aa:bb:cc"
    tools/send.py "USE NONE"      select no Fire TV
    tools/send.py --check         self-check of the serial protocol
"""
import glob
import os
import re
import select
import sys
import termios
import time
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
    deadline = time.monotonic() + timeout  # a board without firmware prints boot errors without end
    # A command may print detail lines (LIST prints one per device) before its OK/ERR line.
    # Firmware log lines ("# ...") may follow that one in the same read.
    while not (end := re.search(rb"^(OK|ERR).*\n", reply, re.M)):
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            return "ERR no reply"
        reply += os.read(fd, 256)
        if time.monotonic() > deadline:
            return "ERR no reply"
    return reply[:end.end()].decode(errors="replace").strip()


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
        target = last("STATUS").split("target=")[1].split()[0]
        try:
            assert last("PAIR").startswith("OK pairing"), "PAIR"
            states = [l.split()[2] for l in send(fd, "LIST").splitlines() if l.startswith("DEV ")]
            assert set(states) <= {"idle"}, "all idle while pairing"
            assert last("USE NONE") == "OK", "USE NONE"
            status = last("STATUS")
            assert " advertising=0 " in status and " target=none " in status, "nothing selected"
            assert last("HOME") == "ERR not connected", "key with nothing selected"
        finally:
            assert last("USE " + target) == "OK", "reselect"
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
