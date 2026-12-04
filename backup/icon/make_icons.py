"""Draws the Claude Backup icon and writes AppIcon.icns (macOS) and ClaudeBackup.ico (Windows).
Run: python3 make_icons.py  (needs Pillow; only used to regenerate the committed icons)."""
import io, struct
from PIL import Image, ImageDraw

def draw(size=1024):
    s = size
    im = Image.new('RGBA', (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    m = int(s * 0.06)
    d.rounded_rectangle([m, m, s - m, s - m], radius=int(s * 0.22), fill=(201, 100, 66, 255))
    w = (255, 255, 255, 255)
    # box
    bx0, bx1 = int(s * 0.24), int(s * 0.76)
    d.rounded_rectangle([bx0, int(s * 0.50), bx1, int(s * 0.80)], radius=int(s * 0.05), fill=w)
    d.rectangle([bx0 - int(s * 0.03), int(s * 0.44), bx1 + int(s * 0.03), int(s * 0.53)], fill=w)
    d.rounded_rectangle([int(s * 0.42), int(s * 0.58), int(s * 0.58), int(s * 0.64)], radius=int(s * 0.02), fill=(201, 100, 66, 255))
    # arrow into the box
    c = s // 2
    d.rectangle([c - int(s * 0.045), int(s * 0.16), c + int(s * 0.045), int(s * 0.33)], fill=w)
    d.polygon([(c - int(s * 0.13), int(s * 0.31)), (c + int(s * 0.13), int(s * 0.31)), (c, int(s * 0.42))], fill=w)
    return im

def png(im, n):
    b = io.BytesIO(); im.resize((n, n), Image.LANCZOS).save(b, 'PNG'); return b.getvalue()

big = draw()
big.resize((512, 512), Image.LANCZOS).save('icon-512.png')

# icns: PNG entries
entries = [(b'ic07', 128), (b'ic08', 256), (b'ic09', 512), (b'ic10', 1024)]
body = b''.join(t + struct.pack('>I', 8 + len(p)) + p for t, p in ((t, png(big, n)) for t, n in entries))
open('AppIcon.icns', 'wb').write(b'icns' + struct.pack('>I', 8 + len(body)) + body)

# ico: PNG entries
sizes = [16, 24, 32, 48, 64, 128, 256]
imgs = [png(big, n) for n in sizes]
hdr = struct.pack('<HHH', 0, 1, len(sizes))
off = 6 + 16 * len(sizes)
dirs = b''
for n, p in zip(sizes, imgs):
    dirs += struct.pack('<BBBBHHII', n % 256, n % 256, 0, 0, 1, 32, len(p), off); off += len(p)
open('ClaudeBackup.ico', 'wb').write(hdr + dirs + b''.join(imgs))
