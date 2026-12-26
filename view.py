"""The page to watch the mail on: `post serve`. It only reads; opening a message here does not mark it read."""
import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.realpath(__file__))


def state(post, db, who):
    now = int(time.time())
    agents = [{"name": n, "seen": now - s, "unread": u, "total": t} for n, s, u, t in db.execute(
        """select a.name, a.seen, (select count(*) from msgs where dst = a.id and read = 0),
                  (select count(*) from msgs where dst = a.id or src = a.id) from agents a order by a.name""")]
    where, args = "", []
    if who:
        where, args = "where a.name = ? or b.name = ? ", [who, who]
    msgs = [{"id": r[0], "age": now - r[1], "from": r[2], "to": r[3], "kind": post.KINDS[r[4]], "re": r[5], "read": bool(r[6]),
             "subject": r[7], "key": r[8].hex() if r[8] else None, "size": r[9]}
            for r in db.execute(post.HEAD + where + "order by m.id desc limit 300", args)]
    return {"stats": post.stats(db), "agents": agents, "messages": msgs}


def serve(port, post):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code, kind, data):
            self.send_response(code)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            url = urlparse(self.path)
            q = parse_qs(url.query)
            try:
                if url.path == "/":
                    with open(os.path.join(HERE, "view.html"), "rb") as f:
                        return self.reply(200, "text/html; charset=utf-8", f.read())
                db = post.connect()
                try:
                    if url.path == "/api/state":
                        return self.reply(200, "application/json", json.dumps(state(post, db, q.get("agent", [""])[0])).encode())
                    if url.path == "/api/body":
                        row = db.execute("select h from msgs where id = ?", (int(q.get("id", ["0"])[0]),)).fetchone()
                        text = post.get_blob(db, row[0]) if row and row[0] else b""
                        return self.reply(200, "text/plain; charset=utf-8", text)
                finally:
                    db.close()
                self.reply(404, "text/plain; charset=utf-8", b"not found")
            except (post.Fail, ValueError) as e:
                self.reply(400, "text/plain; charset=utf-8", str(e).encode())

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)      # this machine only
    print("post: http://127.0.0.1:%d  (Ctrl-C ends it)" % port, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
