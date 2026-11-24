#!/usr/bin/env python3
"""TASK-418 fixture server (loopback only). Downloads land in ~/Downloads
(Detour has no other download folder), so every name starts with
detour-task418- and the runbook deletes them afterwards.

  /detour-task418-report.pdf      attachment, a small valid PDF (a completed download with a known type)
  /detour-task418-notes.zzqq      attachment, unknown extension (generic document icon)
  /detour-task418-slow.zip        attachment, 2 MB sent over ~120 s (a row still downloading)
  /upload.html     a page with <input type=file id=f> and a drop zone; reports what it got
                   in document.title and #out (name, size, first bytes)

usage: python3 -I fixture_server.py <port>
"""
import http.server
import sys
import time

PDF = (b"%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n"
       b"2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n"
       b"3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj\n"
       b"trailer<</Root 1 0 R>>\n%%EOF\n")

UPLOAD = b"""<!doctype html><meta charset=utf-8><title>upload: none</title>
<style>body{font:14px system-ui;margin:24px}#drop{margin-top:16px;height:160px;border:2px dashed #888;
display:flex;align-items:center;justify-content:center}</style>
<p><input type=file id=f></p><div id=drop>drop a file here</div><pre id=out>none</pre>
<script>
const out = document.getElementById('out');
async function report(kind, file, effect) {
  const head = new TextDecoder().decode(await file.slice(0, 8).arrayBuffer());
  const text = `${kind}: ${file.name} ${file.size} ${JSON.stringify(head)} effect=${effect}`;
  out.textContent = text; document.title = text;
}
document.getElementById('f').addEventListener('change', e => {
  const file = e.target.files[0]; if (file) report('input', file, '-');
});
const drop = document.getElementById('drop');
drop.addEventListener('dragover', e => { e.preventDefault(); });
drop.addEventListener('drop', e => {
  e.preventDefault();
  const file = e.dataTransfer.files[0];
  if (file) report('drop', file, e.dataTransfer.dropEffect + '/' + e.dataTransfer.effectAllowed);
});
</script>
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def attachment(self, name, body, ctype):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Disposition", f'attachment; filename="{name}"')
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/detour-task418-report.pdf":
            self.attachment("detour-task418-report.pdf", PDF, "application/pdf")
        elif self.path == "/detour-task418-notes.zzqq":
            self.attachment("detour-task418-notes.zzqq", b"unknown type\n" * 10, "application/octet-stream")
        elif self.path == "/detour-task418-slow.zip":
            total = 2 * 1024 * 1024
            self.send_response(200)
            self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Disposition", 'attachment; filename="detour-task418-slow.zip"')
            self.send_header("Content-Length", str(total))
            self.end_headers()
            chunk = b"\0" * (total // 120)
            try:
                for _ in range(120):
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    time.sleep(1)
            except (BrokenPipeError, ConnectionResetError):
                pass
        elif self.path in ("/", "/upload.html"):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(UPLOAD)))
            self.end_headers()
            self.wfile.write(UPLOAD)
        else:
            self.send_error(404)

    def do_HEAD(self):
        # WebKit's HTTPS-first fallback in a Private window (seen at runtime:
        # a TLS hello to this port, then HEAD) needs an answer before it
        # loads the http URL.
        self.send_response(200 if self.path in ("/", "/upload.html") or self.path.startswith("/detour-task418-")
                           else 404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, fmt, *args):
        sys.stderr.write("%s\n" % (fmt % args))


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8418
    http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
