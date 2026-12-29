"""A pretend A810 for testing. Usage: fakecam.py FOOTAGE [--speed MB/s] [--drop]
Copies what's known of the real one: signed requests, button pairing, 100-per-page lists, slow Wi-Fi, one live view at a time that
only plays at the address it hands out."""
import argparse, datetime as dt, hashlib, itertools, json, os, random, re, socket, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote
ap = argparse.ArgumentParser(); ap.add_argument('footage'); ap.add_argument('--port', type=int, default=8099); ap.add_argument('--rtsp', type=int, default=8554)
ap.add_argument('--speed', type=float, default=0); ap.add_argument('--drop', action='store_true'); ap.add_argument('--no-previews', action='store_true'); ap.add_argument('--presses', type=int, default=2); A = ap.parse_args()
SALT = '73VpsAfdety8FDd0'; md5 = lambda s: hashlib.md5(s.encode()).hexdigest(); F = lambda n: os.path.join(A.footage, n)
MENU = dict(splittime='60', collision='2', collision_detection_enable='1', collision_detection_sens='2', parking_activity_enable='0', wifiboot='0', gpswatermark='1', wdr='1', volum_mute_enable='0', audioin='1')
SET = {'setsplittime.cgi': ('splittime', 'splittime'), 'setcollision.cgi': ('level', 'collision'), 'setparkingenable.cgi': ('collision_detection_enable',) * 2, 'setparkingsens.cgi': ('collision_detection_sens',) * 2, 'setparkingactivityenable.cgi': ('parking_activity_enable',) * 2, 'setwifiboot.cgi': ('enable', 'wifiboot'), 'setgpswatermarkctrl.cgi': ('enable', 'gpswatermark'), 'setwdr.cgi': ('enable', 'wdr'), 'setspeakermute.cgi': ('volum_mute_enable',) * 2, 'setaudioin.cgi': ('enable', 'audioin')}
S = dict(res='3840x2160P30', skew=12, rec='1', deleted=0, token=None, polls=0, clients=set(), sensor='0', live=False, album='0', photos=1, sent=0, reqs=0)
# Its clock runs 12 seconds fast, and it reports the time in another time zone.
NOW = lambda: dt.datetime.now().replace(microsecond=0) + dt.timedelta(seconds=S['skew'])
now = NOW(); files = {}

def clip(kind, t, scene, num, rear_late=0):
    folder = {'NO': 'Normal', 'EV': 'Event', 'PA': 'Parking'}[kind]
    for side, sub, ty in (('F', 'Front', {'NO': '4', 'EV': '1', 'PA': '2'}[kind]), ('R', 'Rear', {'NO': '8', 'EV': '6', 'PA': '2'}[kind])):
        when = t + dt.timedelta(seconds=rear_late if side == 'R' else 0)
        name = f"{kind}{when:%Y%m%d-%H%M%S}-{num + (rear_late if side == 'R' else 0):06d}{side}.MP4"
        files[f'/mnt/sd/{folder}/{sub}/{name}'] = dict(type=ty, src=F(f'{scene}-{side}.mp4'), name=name, path=f'//mnt/sd/{folder}/{sub}', start=when)
def drive(start, mins, num):
    for i in range(mins): clip('NO', start + dt.timedelta(minutes=i), 'drive', num + i, i % 2)
day = now.replace(hour=0, minute=0, second=0)
T = lambda days, h, m, s=0: day - dt.timedelta(days=days) + dt.timedelta(hours=h, minutes=m, seconds=s)
drive(T(3, 13, 45), 52, 100); drive(T(2, 8, 9), 31, 200); drive(T(2, 17, 20), 34, 300); drive(T(1, 8, 12), 29, 400)
clip('EV', T(1, 8, 26, 4), 'event', 900); clip('EV', T(2, 17, 41, 10), 'event', 901, 1); clip('PA', T(1, 2, 47, 5), 'park', 902); clip('PA', T(2, 21, 14, 30), 'park', 903)
newest = now - dt.timedelta(seconds=20); drive(newest - dt.timedelta(minutes=6), 7, 500)
drops = itertools.count(); growing = threading.Lock(); count = [507]
def grow():
    global newest
    with growing:
        while newest + dt.timedelta(minutes=1) <= NOW(): newest += dt.timedelta(minutes=1); clip('NO', newest, 'drive', count[0]); count[0] += 1
def content(f):
    """What's on the card right now: a clip still being recorded is short and has no index."""
    data = open(f['src'], 'rb').read()
    if '/Normal/' in f['path'] and (NOW() - f['start']).total_seconds() < 60: return data[:32] + b'\0' * 4096 if b'moov' in data[:200] else data[:len(data) // 3]
    return data

tokens = threading.Lock(); clock = [0.0]
def pace(n):
    if not A.speed: return
    with tokens:
        t = max(clock[0], time.time() - .3)  # lets it catch up when the computer oversleeps
        clock[0] = t + n / (A.speed * 1e6); wait = clock[0] - time.time()
    if wait > 0: time.sleep(wait)

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def text(self, o, code=200):
        b = (o if isinstance(o, str) else json.dumps(o)).encode()
        self.send_response(code); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', len(b)); self.end_headers(); self.wfile.write(b)
    def rc(self, c, result=''): self.text({'ResultCode': str(c), 'Result': result})
    def do_GET(self):
        S['reqs'] += 1; path = unquote(self.path)
        if path == '/stats': return self.text(S | {'clients': len(S['clients'])})
        if path.startswith('/cgi-bin/'): return self.cgi(self.path[9:])
        return self.file(re.sub('/+', '/', path))
    def cgi(self, q):
        grow()
        name, _, query = q.partition('?'); P = dict(kv[1:].split('=', 1) for kv in query.split('&') if kv.startswith('-') and '=' in kv)
        if name == 'BindByBanya.cgi':
            if md5(P['usr'] + SALT) != P.get('signkey'): return self.rc(-6678)
            S.update(pending=md5(P['usr'] + str(time.time())), stamp=str(int(time.time())), polls=0)
            return self.rc(0, {'Token': 'temporary', 'timestamp': S['stamp']})
        if name == 'UserconfirmByBanya.cgi':
            if md5(P['timestamp'] + SALT) != P.get('signkey'): return self.rc(-6678)
            S['polls'] += 1
            if S['polls'] < A.presses: return self.rc(-6674)
            S['token'] = S['pending']; return self.rc(0, {'Token': S['token']})
        head, _, key = query.rpartition('&-signkey=')
        if not S['token'] or 'signkey' not in P: return self.rc(-6677)
        if md5(f"{name}?{head}{S['token']}") != key: return self.rc(-6678)
        if name == 'client.cgi': S['clients'].add(P['ip']); return self.rc(0)
        if not S['clients']: return self.rc(-6677)
        if name == 'getfilecount.cgi':
            c = {}
            for f in files.values(): c[f['type']] = c.get(f['type'], 0) + 1
            c['3'] = S['photos']; return self.rc(0, [{'type': '0', 'count': str(sum(c.values()))}] + [{'type': k, 'count': str(v)} for k, v in c.items()])
        if name == 'getfilelist.cgi':
            if P['type'] == '3': L = [dict(path='//mnt/sd/Photo', name=f'PH2026-{i:03d}.JPG', size='25030', type='3') for i in range(S['photos'])]
            else: L = [dict(path=f['path'], name=f['name'], size=str(len(content(f))), type=f['type'], rs='0') for f in sorted(list(files.values()), key=lambda f: f['name']) if f['type'] == P['type']]
            a, b = int(P['start']), int(P['end']); L = L[a:b + 1]
            # The real one leaves a stray comma at the end of its lists.
            return self.text('{"ResultCode":"0","Result":[' + ''.join(json.dumps(x) + ',\n' for x in L) + ']}')
        if name == 'photo.cgi': S['photos'] += 1; return self.rc(0)
        if name == 'setwifistream.cgi': S['sensor'] = P['sensor']; return self.rc(0)
        if name == 'setremoteliveenable.cgi': S['live'] = True; return self.rc(0)
        if name == 'setaccessalbum.cgi': S['album'] = P['enable']; return self.rc(0)
        if name == 'getsdstate.cgi': return self.rc(0, {'sdstate': 'SDOK', 'sdtotal': '122000MB', 'sdused': '86600MB'})
        if name == 'getsystime.cgi': return self.rc(0, {'systime': f'{NOW() + dt.timedelta(hours=8):%Y%m%d%H%M%S}'})
        if name == 'getdeviceattr.cgi': return self.rc(0, {'name': '70mai_A810', 'softversion': 'test'})
        if name == 'getAllMenu.cgi': return self.rc(0, {'video': {k: MENU[k] for k in list(MENU)[:4]}, 'system': {k: MENU[k] for k in list(MENU)[4:]}})
        if name in SET: k, m = SET[name]; MENU[m] = P[k]; return self.rc(0)
        if name == 'getcapability.cgi': return self.rc(0, {'resolution': '3840x2160P30,2560x1440P30,1920x1080P60'})
        if name == 'getparameter.cgi': return self.rc(0, {'value': S['res'], 'videoencode': 'hevc'})
        if name == 'setparameter.cgi': S['res'] = P['value']; return self.rc(0)
        if name == 'getdvrstate.cgi': return self.rc(0, {'recstate': S['rec'], 'mode': 'normal'})
        if name == 'setsystime.cgi': S['skew'] = round((dt.datetime.strptime(P['time'], '%Y%m%d%H%M%S') - dt.datetime.now()).total_seconds()); return self.rc(0)
        if name == 'delete.cgi':
            k = re.sub('/+', '/', unquote(P['path'])) + '/' + P['name']
            if files.pop(k, None) is None: return self.rc(-1)
            S['deleted'] += 1; return self.rc(0)
        return self.rc(-5555)
    def file(self, path):
        m = re.match(r'(.*)/\.s_(\w+)/(.+)\.THM$', path); data = None; q = re.match(r'(.*)/\.s_(\w+)/(.+)\.MP4$', path)
        if q:
            f = files.get(f'{q[1]}/{q[2]}/{q[3]}.MP4')
            if f and not A.no_previews and len(content(f)) == os.path.getsize(f['src']): data = open(f['src'][:-4] + '.small.mp4', 'rb').read()
        elif m:
            f = files.get(f'{m[1]}/{m[2]}/{m[3]}.MP4'); data = f and open(f['src'][:-4] + '.THM', 'rb').read()
        elif path.startswith('/mnt/sd/Photo/'): data = open(F('photo.JPG'), 'rb').read()
        elif path in files:
            data = content(files[path])
        if not data: self.send_error(404); return
        r = re.match(r'bytes=(\d+)-(\d*)', self.headers.get('Range', '')); a, b = (int(r[1]), int(r[2] or len(data) - 1)) if r else (0, len(data) - 1)
        if a >= len(data): self.send_response(416); self.send_header('Content-Length', 0); self.end_headers(); return
        b = min(b, len(data) - 1); body = data[a:b + 1]
        self.send_response(206 if r else 200); self.send_header('Content-Type', 'video/mp4'); self.send_header('Content-Length', len(body))
        if r: self.send_header('Content-Range', f'bytes {a}-{b}/{len(data)}')
        self.end_headers()
        if A.drop and next(drops) % 4 == 3: self.wfile.write(body[:len(body) // 2]); self.wfile.flush(); self.connection.shutdown(socket.SHUT_RDWR); return
        for i in range(0, len(body), 32768): pace(len(body[i:i + 32768])); self.wfile.write(body[i:i + 32768]); S['sent'] += len(body[i:i + 32768])

def nals(b): return [x.rstrip(b'\0') for x in re.split(b'\0\0\1', b)[1:] if x]
def rtsp(c):
    f = c.makefile('rb'); base = f'rtsp://127.0.0.1/{random.randrange(1 << 28):08X}/'; lock = threading.Lock(); playing = threading.Event(); gone = threading.Event()
    hevc = S['sensor'] == '0'; N = nals(open(F('live-F.bin' if hevc else 'live-R.bin'), 'rb').read()); kind = lambda n: (n[0] >> 1) & 63 if hevc else n[0] & 31
    def pump():
        seq, ts = random.randrange(65536), 1000
        def rtp(p, mark):
            nonlocal seq; seq = (seq + 1) & 65535
            pk = bytes([0x80, (0x80 if mark else 0) | 96]) + seq.to_bytes(2, 'big') + (ts & 0xffffffff).to_bytes(4, 'big') + b'DASH' + p
            with lock: c.sendall(b'$\0' + len(pk).to_bytes(2, 'big') + pk)
        try:
            while not gone.is_set():
                for n in N:
                    pic = kind(n) < 32 if hevc else kind(n) in (1, 5); h = 2 if hevc else 1
                    if len(n) <= 1400: rtp(n, pic)
                    else:
                        body, k = n[h:], 1390
                        for i in range(0, len(body), k):
                            se = (0x80 if i == 0 else 0) | (0x40 if i + k >= len(body) else 0)
                            hd = bytes([(n[0] & 0x81) | (49 << 1), n[1], se | kind(n)]) if hevc else bytes([(n[0] & 0xe0) | 28, se | kind(n)])
                            rtp(hd + body[i:i + k], pic and i + k >= len(body))
                    if pic: ts += 7500; time.sleep(1 / 12)
                    if gone.is_set(): return
        except OSError: pass
    try:
        while True:
            line = f.readline().decode().strip()
            if not line: break
            method, url, _ = line.split(' '); hd = {}
            while (l := f.readline().decode().strip()): k, _, v = l.partition(':'); hd[k.lower()] = v.strip()
            def reply(code, extra='', body=''):
                with lock: c.sendall(f"RTSP/1.0 {code}\r\nCSeq: {hd['cseq']}\r\n{extra}{f'Content-Length: {len(body)}' + chr(13) + chr(10) if body else ''}\r\n{body}".encode())
            if method == 'DESCRIBE': reply('200 OK', f'Content-Base: {base}\r\nContent-Type: application/sdp\r\n', f"v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 {'H265' if hevc else 'H264'}/90000\r\na=control:track1\r\nm=audio 0 RTP/AVP 97\r\na=rtpmap:97 mpeg4-generic/16000\r\na=control:track2\r\n")
            elif method == 'SETUP': reply('200 OK' if url == base + 'track1' else '404 Not Found', 'Session: 4F2A;timeout=60\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n')
            elif method == 'PLAY':
                if url != base: reply('404 Stream Not Found')
                else: reply('200 OK'); threading.Thread(target=pump, daemon=True).start()
            else: reply('200 OK')
    except OSError: pass
    finally: gone.set(); c.close()
def rtsp_server():
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('127.0.0.1', A.rtsp)); s.listen(8)
    while True: threading.Thread(target=rtsp, args=(s.accept()[0],), daemon=True).start()
threading.Thread(target=rtsp_server, daemon=True).start()
class Server(ThreadingHTTPServer): daemon_threads = True; request_queue_size = 32; handle_error = lambda *a: None
print('pretend A810 ready', flush=True); Server(('127.0.0.1', A.port), H).serve_forever()
