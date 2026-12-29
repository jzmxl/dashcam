"""Draws the made-up footage used for testing. Nothing here is real. Usage: footage.py OUT"""
import math, os, subprocess, sys
from concurrent.futures import ProcessPoolExecutor
from PIL import Image, ImageDraw, ImageFont
W, H, S, FPS, LOOP = 1280, 720, 2, 12, 10

def mix(a, b, t): return tuple(int(x + (y - x) * t) for x, y in zip(a, b))
def sky(d, top, low, hz):
    for y in range(0, hz, 4): d.rectangle([0, y, W * S, y + 4], fill=mix(top, low, y / hz))

def car(d, cx, by, w, body, lamp, glass=(32, 42, 54), plate=(242, 207, 80), words=''):
    u = w / 100
    def r(x0, y0, x1, y1, c, rad=0): d.rounded_rectangle([cx + x0 * u, by + y0 * u, cx + x1 * u, by + y1 * u], rad * u, fill=c)
    d.ellipse([cx - 58 * u, by - 8 * u, cx + 58 * u, by + 6 * u], fill=(28, 30, 34))
    r(-42, -14, -24, 0, (16, 18, 20), 3); r(24, -14, 42, 0, (16, 18, 20), 3)
    d.polygon([(cx - 34 * u, by - 78 * u), (cx + 34 * u, by - 78 * u), (cx + 46 * u, by - 46 * u), (cx - 46 * u, by - 46 * u)], fill=mix(body, (0, 0, 0), .35))
    d.polygon([(cx - 29 * u, by - 73 * u), (cx + 29 * u, by - 73 * u), (cx + 39 * u, by - 48 * u), (cx - 39 * u, by - 48 * u)], fill=glass)
    r(-50, -50, 50, -10, body, 8); r(-50, -22, 50, -10, mix(body, (0, 0, 0), .3), 4)
    r(-47, -44, -28, -32, lamp, 3); r(28, -44, 47, -32, lamp, 3); r(-15, -30, 15, -20, plate, 1)
    if words: d.text((cx, by - 25 * u), words, font=ImageFont.load_default(max(8, 6.4 * u)), fill=(20, 20, 20), anchor='mm', stroke_width=max(0, int(u * .12)), stroke_fill=(20, 20, 20))

def road(t, front, brake=False):
    im = Image.new('RGB', (W * S, H * S)); d = ImageDraw.Draw(im); w, h = W * S, H * S; hz = int(h * .5); vx = w * .5
    sky(d, (62, 104, 150) if front else (120, 148, 172), (238, 184, 146) if front else (214, 222, 226), hz)
    for k, (amp, c, base) in enumerate([(70, (124, 118, 140), 40), (55, (72, 92, 98), 12)]):
        d.polygon([(0, hz)] + [(x, hz - base - amp * (1 + math.sin(x / (330 - 90 * k) + k * 2)) ) for x in range(0, w + 41, 40)] + [(w, hz)], fill=c)
    d.rectangle([0, hz, w, h], fill=(70, 96, 72))
    def px(x, z): return vx + x * w * .56 / z
    def py(z): return hz + h * .42 / z
    d.polygon([(px(-1.15, 40), py(40)), (px(1.15, 40), py(40)), (px(1.15, .8), py(.8)), (px(-1.15, .8), py(.8))], fill=(74, 76, 84))
    for x in (-1.05, 1.05): d.polygon([(px(x - .02, 40), py(40)), (px(x + .02, 40), py(40)), (px(x + .02, .8), py(.8)), (px(x - .02, .8), py(.8))], fill=(232, 228, 214))
    move = (t * 4.0) % 2.0
    for n in range(22, -1, -1):
        z = .7 + n * 2 + ((2 - move) if front else move)
        a, b = z, z + .9
        d.polygon([(px(-.025, b), py(b)), (px(.025, b), py(b)), (px(.025, a), py(a)), (px(-.025, a), py(a))], fill=(240, 236, 224))
    tm = (t * 2.0) % 4.0
    for n in range(9, -1, -1):
        z = 1.1 + n * 4 + ((4 - tm) if front else tm)
        for side in (-1, 1):
            x, y, u = px(side * (1.9 + (n % 3) * .3), z), py(z), w * .5 / z
            d.rectangle([x - u * .03, y - u * .55, x + u * .03, y], fill=(66, 54, 46))
            g = mix((44, 84, 62), (120, 140, 140), min(1, z / 45))
            d.ellipse([x - u * .3, y - u * 1.15, x + u * .3, y - u * .4], fill=g); d.ellipse([x - u * .2, y - u * 1.35, x + u * .22, y - u * .8], fill=mix(g, (255, 255, 255), .08))
    z = (2.3 if front else 5.2) + (.2 if front else .8) * math.sin(t * 2 * math.pi / LOOP)
    if brake: z = 6.2 - 4.3 * min(1, max(0, (t - 1.5) / 4)) if t < 7 else 1.9
    if front: car(d, px(.5 if not brake else .22, z), py(z), w * .4 / z * 1.05, (168, 42, 46), (255, 104, 84) if brake and t > 1.5 else (214, 60, 52), words='TE57 CAR')
    else: car(d, px(-.5, z + 1), py(z + 1), w * .4 / z, (226, 230, 234), (255, 246, 210), plate=(240, 240, 240))
    d.text((40, h - 30), '70mai A810  42 MPH  N52.9445 W1.1950', font=ImageFont.load_default(44), fill=(255, 255, 255), anchor='ls')
    return im

def park(t, front):
    im = Image.new('RGB', (W * S, H * S)); d = ImageDraw.Draw(im); w, h = W * S, H * S; hz = int(h * .5)
    sky(d, (18, 28, 48), (64, 78, 104), hz)
    for i, x in enumerate(range(0, w, 420)):
        top = hz - 260 - (i * 97) % 200; d.rectangle([x, top, x + 340, hz], fill=(24, 32, 48))
        for a in range(3):
            for b in range(3):
                if (i + a * 2 + b) % 4 == 0: d.rectangle([x + 40 + a * 100, top + 40 + b * 90, x + 90 + a * 100, top + 90 + b * 90], fill=(238, 196, 116))
    d.rectangle([0, hz, w, h], fill=(56, 62, 76))
    for x in range(-6, 7): d.polygon([(w / 2 + x * 210, hz + 20), (w / 2 + x * 210 + 14, hz + 20), (w / 2 + x * 620 + 34, h), (w / 2 + x * 620, h)], fill=(196, 202, 212))
    if front:
        k = min(1, t / 5) if t < 6 else max(.55, 1 - (t - 6) / 6); s = 420 + 900 * k; car(d, w * .5, hz + 90 + 330 * k, s, (222, 226, 232), (232, 66, 50))
    else: car(d, w * .22, hz + 190, 460, (74, 108, 158), (210, 220, 230))
    return im

SCENES = {'drive-F': lambda t: road(t, True), 'drive-R': lambda t: road(t, False), 'event-F': lambda t: road(t, True, True), 'event-R': lambda t: road(t, False), 'park-F': lambda t: park(t, True), 'park-R': lambda t: park(t, False)}
def one(a):
    name, i, out = a; SCENES[name](i / FPS).resize((W, H), Image.LANCZOS).save(f'{out}/f/{name}-{i:03d}.jpg', quality=92)
def ff(*a): subprocess.run(['ffmpeg', '-loglevel', 'error', '-y', *a], check=True)

def index_last(p):
    '''Moves the index behind the video, wherever ffmpeg put it, and corrects every address in it.'''
    d = open(p, 'rb').read(); i = 0; B = []
    while i < len(d): n = int.from_bytes(d[i:i + 4], 'big'); B.append((d[i + 4:i + 8], i, n)); i += n
    m = next(b for b in B if b[0] == b'moov'); v = next(b for b in B if b[0] == b'mdat')
    if m[1] > v[1]: return
    moov = bytearray(d[m[1]:m[1] + m[2]]); k = 0
    while (k := moov.find(b'stco', k)) >= 0:
        for e in range(int.from_bytes(moov[k + 8:k + 12], 'big')):
            a = k + 12 + e * 4; moov[a:a + 4] = (int.from_bytes(moov[a:a + 4], 'big') - m[2]).to_bytes(4, 'big')
        k += 4
    open(p, 'wb').write(d[:m[1]] + d[m[1] + m[2]:] + moov)

if __name__ == '__main__':
    out = sys.argv[1]; os.makedirs(out + '/f', exist_ok=True)
    with ProcessPoolExecutor() as ex: list(ex.map(one, [(n, i, out) for n in SCENES for i in range(FPS * LOOP)], chunksize=8))
    for n in SCENES:
        front, secs = n.endswith('F'), 60 if n.startswith('drive') else 30
        # The front copies the awkward cases: the index at the end and the "hev1" label iPhones refuse. The rear has the index first.
        video = ['-c:v', 'libx265', '-x265-params', 'log-level=error:keyint=12:min-keyint=12:scenecut=0', '-crf', '24', '-tag:v', 'hev1'] if front else ['-c:v', 'libx264', '-g', '12', '-bf', '2', '-crf', '23', '-movflags', '+faststart']
        ff('-stream_loop', '9', '-framerate', str(FPS), '-i', f'{out}/f/{n}-%03d.jpg', '-f', 'lavfi', '-i', 'anoisesrc=a=0.01:r=16000', '-t', str(secs), '-pix_fmt', 'yuv420p', *video, '-c:a', 'aac', '-ac', '1', f'{out}/{n}.mp4')
        if front: index_last(f'{out}/{n}.mp4')
        # The small copy 70mai's app plays, on cameras that make one.
        ff('-i', f'{out}/{n}.mp4', '-vf', 'scale=640:-2', '-c:v', 'libx264', '-g', '12', '-crf', '30', '-c:a', 'copy', '-movflags', '+faststart', f'{out}/{n}.small.mp4')
        ff('-ss', '3', '-i', f'{out}/{n}.mp4', '-frames:v', '1', '-vf', 'scale=640:-1', '-f', 'mjpeg', f'{out}/{n}.THM')
    ff('-ss', '3', '-i', f'{out}/drive-F.mp4', '-frames:v', '1', '-f', 'mjpeg', f'{out}/photo.JPG')
    ff('-i', f'{out}/drive-F.mp4', '-an', '-c', 'copy', '-t', '10', '-f', 'hevc', f'{out}/live-F.bin')
    ff('-i', f'{out}/drive-R.mp4', '-an', '-t', '10', '-c:v', 'libx264', '-bf', '0', '-g', '12', '-f', 'h264', f'{out}/live-R.bin')
