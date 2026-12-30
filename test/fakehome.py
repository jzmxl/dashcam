"""A pretend Home Assistant (port 8123) and Synology NAS (port 5000) for testing. Usage: fakehome.py FOLDER"""
import datetime as dt, json, math, os, sys, threading, urllib.parse as U
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ROOT = sys.argv[1]; os.makedirs(ROOT, exist_ok=True)
PATH = [(52.9536, -1.1505), (52.9560, -1.1610), (52.9571, -1.1745), (52.9530, -1.1870), (52.9445, -1.1950), (52.9360, -1.2030), (52.9270, -1.2130), (52.9225, -1.2150)]
class Base(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, o, c=200):
        b = json.dumps(o).encode(); self.send_response(c); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', len(b)); self.end_headers(); self.wfile.write(b)
def where(t):
    """Out and back along the same road every 30 minutes, with a two-minute stop at the far end."""
    k = (t.minute % 30 + t.second / 60) / 14; k = min(k, 1) if k * 14 < 16 else max(0, 1 - (k * 14 - 16) / 14)
    x = k * (len(PATH) - 1); i = min(int(x), len(PATH) - 2); a, b = PATH[i], PATH[i + 1]; return a[0] + (b[0] - a[0]) * (x - i), a[1] + (b[1] - a[1]) * (x - i)
class HA(Base):
    def do_GET(self):
        if self.headers.get('Authorization') != 'Bearer good': return self.out({'message': 'no'}, 401)
        u = U.urlparse(self.path)
        car = lambda t: {'entity_id': 'device_tracker.car', 'state': 'not_home', 'attributes': {'latitude': where(t)[0], 'longitude': where(t)[1], 'friendly_name': 'Test Car Location'}, 'last_updated': t.astimezone(dt.timezone.utc).isoformat(timespec='microseconds')}
        if u.path == '/api/states': return self.out([car(dt.datetime.now()), {'entity_id': 'device_tracker.phone', 'state': 'home', 'attributes': {'friendly_name': 'No position'}}, {'entity_id': 'light.x', 'state': 'on', 'attributes': {}}])
        if u.path.startswith('/api/history/period/'):
            p = lambda s: dt.datetime.fromisoformat(s.replace('Z', '+00:00')).astimezone().replace(tzinfo=None)
            q = U.parse_qs(u.query); t, e = p(U.unquote(u.path.split('/')[-1])), min(p(q['end_time'][0]), dt.datetime.now()); L = []
            ids = q['filter_entity_id'][0].split(',')
            while t < e: L.append(car(t)); t += dt.timedelta(seconds=16)
            def says(name, every, f):
                R = []; x = p(U.unquote(u.path.split('/')[-1]))
                while x < e: R.append({'entity_id': 'sensor.car_' + name, 'state': f(x), 'attributes': {}, 'last_updated': x.astimezone(dt.timezone.utc).isoformat(timespec='microseconds')}); x += dt.timedelta(seconds=every)
                return R
            m = lambda x: x.minute % 30 + x.second / 60
            more = {'sensor.car_battery': lambda: says('battery', 120, lambda x: str(round(92 - m(x) * .7, 1))), 'sensor.car_engine_speed': lambda: says('engine_speed', 60, lambda x: '2640.0' if 5 <= m(x) < 10 or 18 <= m(x) < 22 else '0.0'),
                    'sensor.car_car_reported_at': lambda: says('car_reported_at', 16, lambda x: (x - dt.timedelta(seconds=4)).astimezone(dt.timezone.utc).isoformat(timespec='seconds'))}
            return self.out(([L] if 'device_tracker.car' in ids else []) + [more[i]() for i in ids if i in more])
        self.out({}, 404)
class DSM(Base):
    def do_POST(self):
        u = U.urlparse(self.path); n = int(self.headers['Content-Length'])
        if 'multipart' in self.headers.get('Content-Type', ''):
            q = U.parse_qs(u.query)
            m = self.headers['Content-Type'].split('boundary=')[1].encode(); f = {}; name = None
            for part in self.rfile.read(n).split(b'--' + m)[1:-1]:
                head, _, body = part.strip(b'\r\n').partition(b'\r\n\r\n') if not part.endswith(b'\r\n') else part[2:-2].partition(b'\r\n\r\n')
                h = head.decode(); k = h.split('name="')[1].split('"')[0]; f[k] = body
                if 'filename="' in h: name = h.split('filename="')[1].split('"')[0]
            if q['_sid'] != ['S1'] or self.headers.get('X-SYNO-TOKEN') != 'T1': return self.out({'success': False, 'error': {'code': 119}})
            if not f['path'].decode().startswith('/home/'): return self.out({'success': False, 'error': {'code': 408}})
            d = ROOT + f['path'].decode(); os.makedirs(d, exist_ok=True); open(os.path.join(d, os.path.basename(name)), 'wb').write(f['file']); return self.out({'success': True})
        q = {k: v[0] for k, v in U.parse_qs(self.rfile.read(n).decode()).items()}
        if q['method'] == 'login':
            if q['passwd'] != 'p&ss word': return self.out({'success': False, 'error': {'code': 400}})
            if q['account'] == 'otp' and q.get('otp_code') != '123456' and q.get('device_id') != 'D1': return self.out({'success': False, 'error': {'code': 403}})
            return self.out({'success': True, 'data': {'sid': 'S1', 'synotoken': 'T1', **({'did': 'D1'} if 'otp_code' in q else {})}})
        if q.get('_sid') != 'S1': return self.out({'success': False, 'error': {'code': 119}})
        p = json.loads(q['path'])[0]; r = ROOT + p
        self.out({'success': True, 'data': {'files': [{'path': p, 'additional': {'size': os.path.getsize(r)}} if os.path.exists(r) else {'path': p, 'code': 408}]}})
for port, h in ((8123, HA), (5000, DSM)):
    s = ThreadingHTTPServer(('127.0.0.1', port), h); s.daemon_threads = True; threading.Thread(target=s.serve_forever).start()
print('pretend home ready', flush=True)
