"""Mach-O stand-ins for the release tests: only the bytes the release scripts read."""

ARM64, X86_64 = 0x0100000C, 0x01000007


def macho(cputype, body=b""):
    """A thin 64-bit Mach-O stand-in: the magic, the CPU type, then `body`."""
    return b"\xcf\xfa\xed\xfe" + cputype.to_bytes(4, "little") + b"\0" * 24 + body


def fat(*slices):
    """What `lipo -create` makes of thin slices: a big-endian fat header, then each slice."""
    header = (0xCAFEBABE).to_bytes(4, "big") + len(slices).to_bytes(4, "big")
    offset, entries, body = 4096, b"", b""
    for data in slices:
        entries += b"".join(n.to_bytes(4, "big") for n in (int.from_bytes(data[4:8], "little"), 0,
                                                              offset + len(body), len(data), 12))
        body += data
    return (header + entries).ljust(offset, b"\0") + body
