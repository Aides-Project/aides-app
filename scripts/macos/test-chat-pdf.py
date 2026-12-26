"""Run with python3 scripts/macos/test-chat-pdf.py /path/to/AidesFormatRunner."""
import json
from pathlib import Path
import struct
import subprocess
import sys


def fixture(width, height, rotation):
    # Black fills just the offset crop box. A missing scale, translation or
    # quarter-turn leaves white pixels even when the output dimensions match.
    paint = f"0 g 11 23 {width} {height} re f\n"
    objects = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {width + 40} {height + 50}] "
        f"/CropBox [11 23 {width + 11} {height + 23}] /Rotate {rotation} "
        "/Resources << >> /Contents 4 0 R >>",
        f"<< /Length {len(paint)} >>\nstream\n{paint}endstream",
    ]
    pdf = "%PDF-1.4\n"
    offsets = []
    for index, item in enumerate(objects, 1):
        offsets.append(len(pdf))
        pdf += f"{index} 0 obj\n{item}\nendobj\n"
    start = len(pdf)
    pdf += "xref\n0 5\n0000000000 65535 f \n"
    pdf += "".join(f"{offset:010d} 00000 n \n" for offset in offsets)
    pdf += f"trailer\n<< /Root 1 0 R /Size 5 >>\nstartxref\n{start}\n%%EOF\n"
    return pdf.encode("ascii")


def check(worker, width, height, rotation, expected):
    data = fixture(width, height, rotation)
    header = json.dumps(dict(profile="chat-pdf", action="inspect", hasSource=True,
                             params={"page": 1}, sizes=[len(data)])).encode()
    reply = subprocess.check_output([worker], input=struct.pack(">I", len(header)) + header + data,
                                    timeout=15)
    end = 4 + int.from_bytes(reply[:4], "big")
    response = json.loads(reply[4:end])
    assert response["result"] == dict(width=expected[0], height=expected[1], page=1, pages=1), response
    size = expected[0] * expected[1]
    assert response["size"] == len(reply) - end == size * 4
    assert reply[end:] == bytes((0, 0, 0, 255)) * size, (width, height, rotation)
    print(f"PASS crop {width}x{height}, rotation {rotation}, all {size} pixels")


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve(strict=True)
    check(binary, 612, 792, 0, (1236, 1600))
    check(binary, 120, 170, 90, (510, 360))
    check(binary, 400, 250, 180, (1200, 750))
    check(binary, 2200, 1100, 270, (800, 1600))
