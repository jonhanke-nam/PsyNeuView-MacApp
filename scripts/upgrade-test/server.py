"""The test feed (#130): stands in for the public update feed on one CI runner.

Serves https://jonhanke-nam.github.io/PsyNeuView-releases/appcast.xml and the
update files named in it, over HTTPS with the runner's own throwaway
certificate. What it offers, and how badly the connection behaves, is read
from a control file before every answer, so a test can change it as it goes:

    {"items": [{"version", "build", "file", "length", "signature", "channel"}],
     "rate": bytes per second (0: no limit),
     "cut_after": end the next download after this many bytes, once,
     "stall_after": stop sending after this many bytes, but stay connected}

Every request is written to a log the test reads back.
"""
import http.server, json, os, socket, ssl, sys, threading, time

HOST = "jonhanke-nam.github.io"
control_path, files_dir, cert, key, log_path = sys.argv[1:6]
lock = threading.Lock()


def control():
    for _ in range(20):
        try:
            with open(control_path) as f:
                return json.load(f)
        except ValueError:
            time.sleep(0.05)
    return {}


def log(**entry):
    with lock, open(log_path, "a") as f:
        f.write(json.dumps({"at": round(time.time(), 1), **entry}) + "\n")


def feed(items):
    out = []
    for i in items:
        channel = f"<sparkle:channel>{i['channel']}</sparkle:channel>" if i.get("channel") else ""
        out.append(f"""<item><title>Version {i['version']}</title>{channel}
<sparkle:version>{i['build']}</sparkle:version>
<sparkle:shortVersionString>{i['version']}</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
<enclosure url="https://{HOST}/PsyNeuView-releases/files/{i['file']}" length="{i['length']}"
 type="application/octet-stream" sparkle:edSignature="{i['signature']}" /></item>""")
    return ('<?xml version="1.0" encoding="utf-8"?>\n<rss version="2.0" '
            'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
            "<title>PsyNeuView</title>" + "\n".join(out) + "</channel></rss>").encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?")[0]
        c = control()
        if path == "/PsyNeuView-releases/appcast.xml":
            body = feed(c.get("items", []))
            self.send_response(200)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            log(what="feed", versions=[i["version"] for i in c.get("items", [])])
            return
        name = os.path.basename(path)
        full = os.path.join(files_dir, name)
        if not path.startswith("/PsyNeuView-releases/files/") or not os.path.isfile(full):
            log(what="missing", path=self.path)
            return self.send_error(404)
        size = os.path.getsize(full)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(size))
        self.end_headers()
        log(what="download", file=name, size=size)
        sent = 0
        try:
            with open(full, "rb") as f:
                while True:
                    c = control()
                    if c.get("cut_after") is not None and sent >= c["cut_after"]:
                        with lock:
                            c.pop("cut_after")
                            with open(control_path + ".new", "w") as out:
                                json.dump(c, out)
                            os.replace(control_path + ".new", control_path)
                            os.chmod(control_path, 0o666)
                        log(what="cut", file=name, sent=sent)
                        self.connection.shutdown(socket.SHUT_RDWR)
                        return
                    if c.get("stall_after") is not None and sent >= c["stall_after"]:
                        log(what="stalled", file=name, sent=sent)
                        while control().get("stall_after") is not None:
                            time.sleep(0.5)
                        return
                    rate = c.get("rate") or 0
                    block = f.read(max(4096, rate // 5) if rate else 1 << 20)
                    if not block:
                        break
                    self.wfile.write(block)
                    sent += len(block)
                    if rate:
                        time.sleep(len(block) / rate)
            log(what="sent", file=name, sent=sent)
        except OSError as e:
            log(what="hung up", file=name, sent=sent, error=str(e))


class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
server = Server(("::", 443), Handler)
server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
log(what="listening")
server.serve_forever()
