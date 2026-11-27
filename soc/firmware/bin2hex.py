# firmware.bin -> firmware.hex for $readmemh: one 32-bit little-endian word per line, padded to the RAM size
import sys
src, dst, words = sys.argv[1], sys.argv[2], int(sys.argv[3])
data = open(src, "rb").read()
assert len(data) <= 4 * words, f"firmware is {len(data)} bytes, RAM is {4 * words}"
data += b"\0" * (4 * words - len(data))
with open(dst, "w", newline="\n") as f:
    for i in range(0, len(data), 4):
        f.write(f"{int.from_bytes(data[i:i + 4], 'little'):08x}\n")
print(f"{dst}: {len(open(src, 'rb').read())} bytes of code+data")
