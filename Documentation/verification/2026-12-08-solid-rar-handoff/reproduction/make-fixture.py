from pathlib import Path
import os
import random
import struct
import subprocess
import tempfile
import zlib

root = Path('/private/tmp/cooviewer-solid-handoff-fixture')
root.mkdir(exist_ok=False)
books = root / 'books'
books.mkdir()
rar = os.environ.get('RAR', 'rar')

def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

def image(index):
    rgb = bytes(((31 + 37 * index) % 240, (53 + 61 * index) % 240, (87 + 29 * index) % 240))
    pixels = (b'\0' + rgb * 128) * 168
    geometry = struct.pack('>IIBBBBB', 128, 168, 8, 2, 0, 0, 0)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', geometry) + chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b'')

def archive(where, book, names):
    subprocess.run([rar, 'a', '-ma5', '-m3', '-md4m', '-s', '-ds', '-mt1', '-qo-', '-cfg-', '-idq', str(books / book), *names], cwd=where, check=True)

with tempfile.TemporaryDirectory(dir=root) as temp:
    parts = Path(temp)
    a = [f'00-{i:03}.png' for i in range(3)]
    for i, name in enumerate(a):
        (parts / name).write_bytes(image(i))
    archive(parts, 'A.cbr', a)
    prefix = '000-prefix.bin'
    rng = random.Random(442211)
    with (parts / prefix).open('wb') as out:
        for _ in range(1000):
            block = rng.randbytes(43000)
            out.write(block)
            out.write(block[:5000])
    pages = [f'page-{i:03}.png' for i in range(30)]
    for i, name in enumerate(pages):
        (parts / name).write_bytes(image(i + 8))
    archive(parts, 'B.cbr', [prefix, *pages])

for filename in ('scenarios.txt', 'ui-scenarios.txt'):
    (root / filename).write_text('run-8-fresh-1\nrun-8-cache-1\nrun-5-fresh-1\nrun-5-cache-1\n')
print(books)
