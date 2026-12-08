"""papyapp - the whole runtime a papy app needs.

An app is a folder with a module.json and an app.py. app.py builds one App,
declares a few routes and maybe a tool or two, and calls serve(). This file does
the HTTP, the JSON, the /tools and /tool contract, and static files, so the app
is business logic and nothing else.

Stdlib only, no install step, Python 3.10+, Windows/macOS/Linux. The point is
that the same app runs under the dev harness (tools/devrun.py) and under the
poweragent dashboard, which mounts GET /tools as the tool list and POST /tool as
the dispatcher, and proxies /api/modules/<app>/* to the app's own paths.

Contract (v1), all JSON:

    GET  /api/health   -> {ok, app, version}
    GET  /tools        -> {ok, tools: [{name, policy, description, parameters}]}
    POST /tool         -> {ok, result} | {ok:false, error}
                          body: {name, args}

Everything else is the app's own business.
"""

import json
import os
import re
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

DEFAULT_PORT = 18000


class Response:
    """What a route returns. A dict becomes JSON; a str becomes text/html."""

    __slots__ = ("status", "body", "content_type", "headers")

    def __init__(self, body=b"", status=200, content_type="application/json",
                 headers=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False).encode("utf-8")
        elif isinstance(body, str):
            body = body.encode("utf-8")
        self.body = body
        self.status = status
        self.content_type = content_type
        self.headers = headers or {}


def json_response(obj, status=200):
    return Response(obj, status)


def text_response(text, status=200, content_type="text/plain; charset=utf-8"):
    return Response(text, status, content_type)


def html_response(text, status=200):
    return Response(text, status, "text/html; charset=utf-8")


class Request:
    __slots__ = ("method", "path", "query", "body", "json", "headers")

    def __init__(self, method, path, query, body, headers):
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.headers = headers
        parsed = None
        if body:
            ctype = ""
            for k, v in headers.items():
                if k.lower() == "content-type":
                    ctype = v
                    break
            if "json" in ctype.lower():
                try:
                    parsed = json.loads(body.decode("utf-8"))
                except Exception:
                    parsed = None
        self.json = parsed if parsed is not None else {}

    def arg(self, name, default=""):
        vals = self.query.get(name)
        return vals[0] if vals else default

    def int_arg(self, name, default=0, lo=None, hi=None):
        try:
            n = int(self.arg(name, default))
        except Exception:
            n = default
        if lo is not None and n < lo:
            n = lo
        if hi is not None and n > hi:
            n = hi
        return n


class App:
    """One papy app: routes, tools, and the server that runs them."""

    def __init__(self, name, version="1.0", label="", description=""):
        self.name = re.sub(r"[^a-z0-9_-]", "", (name or "app").lower())
        self.version = version
        self.label = label or self.name
        self.description = description
        self.started = time.time()
        self.routes = []          # (method, compiled pattern, fn)
        self.tool_defs = {}       # name -> {name,policy,description,parameters,fn}
        self.loops = []           # (seconds, fn) started by serve()
        root = os.environ.get("PAPY_ROOT", "")
        self.root = root          # the poweragent folder when mounted there
        data = os.environ.get("PAPY_DATA", "")
        if not data:
            here = os.path.dirname(os.path.abspath(sys.modules["__main__"].__file__)) \
                if hasattr(sys.modules.get("__main__"), "__file__") else os.getcwd()
            data = os.path.join(here, "data")
        self.data = data
        os.makedirs(self.data, exist_ok=True)

    # ---- declaring -------------------------------------------------------
    def route(self, method, pattern):
        """@app.route('GET', '/latest') - a path, optionally with {name} parts."""
        def deco(fn):
            regex = re.compile("^" + re.sub(r"\{([a-z_]+)\}", r"(?P<\1>[^/]+)", pattern) + "$")
            self.routes.append((method.upper(), regex, fn))
            return fn
        return deco

    def tool(self, name, policy="allow", description="", parameters=None):
        """@app.tool('rss_latest', parameters={...}) - agent-callable."""
        def deco(fn):
            self.tool_defs[name] = {
                "name": name,
                "policy": policy if policy in ("allow", "ask", "deny") else "ask",
                "description": description,
                "parameters": parameters or {"type": "object", "properties": {}, "required": []},
                "fn": fn,
            }
            return fn
        return deco

    def every(self, seconds, fn):
        """app.every(10, self.check_due) - run fn on a daemon thread while serving.

        For an app that has work of its own (watchtower checks pages on an interval).
        Called at import time; the thread starts in serve(), so importing the module
        for a test does not leave a loop running.
        """
        self.loops.append((max(1, int(seconds)), fn))
        return fn

    def _loop(self, seconds, fn):
        while True:
            time.sleep(seconds)
            try:
                fn()
            except Exception:
                traceback.print_exc()

    # ---- dispatch --------------------------------------------------------
    def dispatch(self, req):
        if req.path == "/api/health":
            return json_response({"ok": True, "app": self.name, "version": self.version})
        if req.path == "/tools" and req.method == "GET":
            tools = []
            for t in self.tool_defs.values():
                tools.append({k: t[k] for k in ("name", "policy", "description", "parameters")})
            return json_response({"ok": True, "tools": tools})
        if req.path == "/tool" and req.method == "POST":
            name = str((req.json or {}).get("name", "")).strip()
            args = (req.json or {}).get("args") or {}
            t = self.tool_defs.get(name)
            if not t:
                return json_response({"ok": False, "error": "no such tool: " + name}, 404)
            if not isinstance(args, dict):
                return json_response({"ok": False, "error": "args must be an object"}, 400)
            try:
                result = t["fn"](args)
                return json_response({"ok": True, "result": "" if result is None else str(result)})
            except Exception as exc:
                return json_response({"ok": False, "error": "%s: %s" % (name, exc)}, 500)
        for method, regex, fn in self.routes:
            if method != req.method:
                continue
            m = regex.match(req.path)
            if not m:
                continue
            try:
                out = fn(req, **m.groupdict())
            except Exception as exc:
                traceback.print_exc()
                return json_response({"ok": False, "error": str(exc)}, 500)
            if isinstance(out, Response):
                return out
            if isinstance(out, (dict, list)):
                return json_response(out)
            return text_response("" if out is None else str(out))
        if req.method == "GET" and req.path in ("/", "/index.html"):
            # __file__, not sys.argv[0]: the dashboard starts an app through
            # tools\parun.py, so argv[0] is the runner and the app's own index.html
            # would never be found.
            page = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")
            if os.path.exists(page):
                with open(page, "r", encoding="utf-8") as fh:
                    return html_response(fh.read())
            return json_response({"ok": True, "app": self.name, "label": self.label,
                                  "version": self.version, "tools": len(self.tool_defs)})
        return json_response({"ok": False, "error": "no route: %s %s" % (req.method, req.path)}, 404)

    # ---- serving ---------------------------------------------------------
    def make_handler(self):
        app = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                if os.environ.get("PAPY_VERBOSE"):
                    sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

            def _run(self, method):
                length = 0
                try:
                    length = int(self.headers.get("Content-Length") or 0)
                except Exception:
                    length = 0
                body = self.rfile.read(length) if length else b""
                url = urlparse(self.path)
                req = Request(method, url.path, parse_qs(url.query), body, dict(self.headers))
                try:
                    resp = app.dispatch(req)
                except Exception:
                    traceback.print_exc()
                    resp = json_response({"ok": False, "error": "internal error"}, 500)
                if resp is None:
                    resp = json_response({"ok": False, "error": "empty answer"}, 500)
                self.send_response(resp.status)
                self.send_header("Content-Type", resp.content_type)
                self.send_header("Content-Length", str(len(resp.body)))
                self.send_header("Cache-Control", "no-store")
                for k, v in resp.headers.items():
                    self.send_header(k, v)
                self.end_headers()
                if method != "HEAD" and resp.body:
                    self.wfile.write(resp.body)

            def do_GET(self):
                self._run("GET")

            def do_HEAD(self):
                self._run("HEAD")

            def do_POST(self):
                self._run("POST")

            def do_PUT(self):
                self._run("PUT")

            def do_DELETE(self):
                self._run("DELETE")

        return Handler

    def serve(self, port=None, host=None):
        port = int(port or os.environ.get("PAPY_PORT") or DEFAULT_PORT)
        host = host or os.environ.get("PAPY_HOST") or "127.0.0.1"
        srv = ThreadingHTTPServer((host, port), self.make_handler())
        srv.daemon_threads = True
        for seconds, fn in self.loops:
            t = threading.Thread(target=self._loop, args=(seconds, fn), daemon=True)
            t.start()
        print("papy: %s %s on http://%s:%d  (data: %s)" %
              (self.name, self.version, host, port, self.data), flush=True)
        try:
            srv.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            srv.server_close()

    # ---- data helpers ----------------------------------------------------
    def data_path(self, name):
        return os.path.join(self.data, name)

    def read_json(self, name, default=None):
        path = self.data_path(name)
        if not os.path.exists(path):
            return default
        try:
            with open(path, "r", encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            return default

    def write_json(self, name, obj):
        path = self.data_path(name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(obj, fh, ensure_ascii=False, indent=2)
        os.replace(tmp, path)
