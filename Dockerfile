# syntax=docker/dockerfile:1.4
FROM python:3.11-slim
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg ca-certificates && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir flask gunicorn "yt-dlp[default]" curl_cffi
WORKDIR /app
COPY <<'PYEOF' /app/app.py
import os, re, shutil, tempfile, threading, ipaddress, socket, subprocess, glob
from urllib.parse import urlparse
from flask import Flask, request, jsonify, send_file, after_this_request, Response

app = Flask(__name__)
SEM = threading.Semaphore(3)
MAXSIZE = "600M"

def safe_url(u):
    p = urlparse(u)
    if p.scheme not in ("http", "https") or not p.hostname:
        return False
    try:
        for fam, _, _, _, sa in socket.getaddrinfo(p.hostname, None):
            ip = ipaddress.ip_address(sa[0])
            if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved:
                return False
    except Exception:
        return False
    return True

def extract_url(text):
    m = re.search(r"https?://[^\s]+", text or "")
    return m.group(0) if m else None

@app.get("/")
def index():
    return Response(open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read(), mimetype="text/html")

@app.get("/health")
def health():
    return "ok"

@app.post("/api/download")
def download():
    url = extract_url(request.form.get("url"))
    audio = request.form.get("audio") == "1"
    if not url or not safe_url(url):
        return Response("That doesn't look like a valid link.", status=400)
    if not SEM.acquire(blocking=False):
        return Response("Busy, try again in a minute.", status=429)
    tmp = tempfile.mkdtemp(prefix="vd_")
    try:
        out = os.path.join(tmp, "%(title).80B [%(id)s].%(ext)s")
        cmd = ["yt-dlp", "--no-playlist", "--no-warnings", "--max-filesize", MAXSIZE,
               "--socket-timeout", "20", "-o", out, "--restrict-filenames"]
        if audio:
            cmd += ["-x", "--audio-format", "mp3"]
        else:
            cmd += ["-f", "bv*[ext=mp4]+ba[ext=m4a]/bv*+ba/b", "--merge-output-format", "mp4"]
        cmd.append(url)
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=240)
        except subprocess.TimeoutExpired:
            shutil.rmtree(tmp, ignore_errors=True); SEM.release()
            return Response("Timed out. The video may be too long.", status=504)
        files = [f for f in glob.glob(os.path.join(tmp, "*")) if not f.endswith(".part")]
        if r.returncode != 0 or not files:
            err = (r.stderr or "").strip().splitlines()
            msg = err[-1] if err else "Download failed."
            msg = re.sub(r"^ERROR:\s*(\[[^\]]+\]\s*)?", "", msg)[:300]
            shutil.rmtree(tmp, ignore_errors=True); SEM.release()
            return Response("Couldn't download that one: " + msg, status=422)
        f = max(files, key=os.path.getsize)
        @after_this_request
        def cleanup(resp):
            shutil.rmtree(tmp, ignore_errors=True); SEM.release()
            return resp
        return send_file(f, as_attachment=True, download_name=os.path.basename(f))
    except Exception as e:
        shutil.rmtree(tmp, ignore_errors=True); SEM.release()
        return Response("Error: %s" % e, status=500)

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", 7860)))
PYEOF
COPY <<'HTMLEOF' /app/index.html
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Video Downloader</title>
<style>
*{box-sizing:border-box}body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0f1115;color:#eee;font-family:-apple-system,system-ui,Segoe UI,Roboto,sans-serif;padding:20px}
.card{width:100%;max-width:520px;background:#1a1d24;border-radius:18px;padding:28px;box-shadow:0 10px 40px #0008}
h1{margin:0 0 6px;font-size:26px}p{margin:0 0 20px;color:#9aa3b2;font-size:14px}
input[type=text]{width:100%;padding:14px;border-radius:10px;border:1px solid #2c3140;background:#0f1115;color:#fff;font-size:16px}
button{width:100%;margin-top:12px;padding:14px;border:0;border-radius:10px;background:#3b82f6;color:#fff;font-size:16px;font-weight:600;cursor:pointer}
button:disabled{opacity:.6;cursor:wait}
label{display:flex;gap:8px;align-items:center;margin-top:12px;color:#9aa3b2;font-size:14px}
#msg{margin-top:16px;font-size:14px;min-height:20px}.err{color:#f87171}.ok{color:#4ade80}
</style></head><body>
<div class="card">
<h1>Video Downloader</h1>
<p>Paste a link to a video (X/Twitter, Reddit, Streamable and many more), then download.</p>
<input id="u" type="text" placeholder="https://..." autocomplete="off" autocapitalize="off">
<label><input id="a" type="checkbox"> Audio only (MP3)</label>
<button id="b">Download</button>
<div id="msg"></div>
</div>
<script>
const b=document.getElementById('b'),m=document.getElementById('msg'),u=document.getElementById('u');
async function go(){
  const url=u.value.trim(); if(!url){m.className='err';m.textContent='Paste a link first.';return}
  b.disabled=true;m.className='';m.textContent='Fetching the video, this can take up to a minute...';
  try{
    const fd=new FormData();fd.append('url',url);if(document.getElementById('a').checked)fd.append('audio','1');
    const r=await fetch('/api/download',{method:'POST',body:fd});
    if(!r.ok){throw new Error(await r.text())}
    const cd=r.headers.get('content-disposition')||'';const mm=cd.match(/filename\*?=(?:UTF-8'')?"?([^";]+)/i);
    const name=mm?decodeURIComponent(mm[1]):'video.mp4';
    const blob=await r.blob();const a=document.createElement('a');
    a.href=URL.createObjectURL(blob);a.download=name;document.body.appendChild(a);a.click();a.remove();
    m.className='ok';m.textContent='Done: '+name;
  }catch(e){m.className='err';m.textContent=e.message||'Something went wrong.'}
  b.disabled=false;
}
b.onclick=go;u.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
</script></body></html>
HTMLEOF
RUN useradd -m u && chown -R u /app
USER u
CMD ["sh","-c","gunicorn -b 0.0.0.0:${PORT:-7860} -w 2 --threads 4 --timeout 300 app:app"]
