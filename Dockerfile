# syntax=docker/dockerfile:1.4
FROM python:3.11-slim
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg ca-certificates && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir flask gunicorn "yt-dlp[default]" curl_cffi
WORKDIR /app
COPY <<'PYEOF' /app/app.py
import os, re, json, shutil, tempfile, threading, ipaddress, socket, time, uuid, glob
import urllib.request
from urllib.parse import urlparse
from flask import Flask, request, jsonify, send_file, Response
import yt_dlp

app = Flask(__name__)
INFO = {}   # url -> (ts, info)
JOBS = {}   # id -> dict
LOCK = threading.Lock()
SEM = threading.Semaphore(3)
MAXSIZE = 600 * 1024 * 1024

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

def clean_err(e):
    msg = str(e).strip().splitlines()[-1] if str(e).strip() else "Download failed."
    msg = re.sub(r"\x1b\[[0-9;]*m", "", msg)
    msg = re.sub(r"^ERROR:\s*(\[[^\]]+\]\s*)?", "", msg)
    return msg[:300]

def sweep():
    now = time.time()
    with LOCK:
        for k in [k for k, (t, _) in INFO.items() if now - t > 900]:
            INFO.pop(k, None)
        for k in [k for k, j in JOBS.items() if now - j["ts"] > 900]:
            j = JOBS.pop(k)
            shutil.rmtree(j.get("dir") or "/nonexistent", ignore_errors=True)

def fx_info(url):
    # Fallback for X/Twitter links that guest-token extraction can't see
    # (adult-flagged or otherwise login-gated tweets). Uses the fxtwitter API.
    m = re.search(r"(?:twitter|x)\.com/[^/]+/status(?:es)?/(\d+)", url)
    if not m:
        raise RuntimeError("not a tweet link")
    sid = m.group(1)
    req = urllib.request.Request("https://api.fxtwitter.com/i/status/" + sid,
                                 headers={"User-Agent": "Mozilla/5.0 (compatible; vdl/1.1)"})
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.load(r)
    tw = data.get("tweet") or {}
    media = (tw.get("media") or {}).get("all") or []
    formats, thumb, dur = [], None, None
    for item in media:
        if item.get("type") != "video":
            continue
        thumb = thumb or item.get("thumbnail_url")
        dur = dur or item.get("duration")
        for f in item.get("formats") or []:
            if f.get("container") != "mp4" or not f.get("url"):
                continue
            fm = re.search(r"/vid/(?:avc1/)?(\d+)x(\d+)/", f["url"])
            if not fm:
                continue
            w, h = int(fm.group(1)), int(fm.group(2))
            br = f.get("bitrate") or 0
            formats.append({"format_id": "http-%dp" % h, "url": f["url"], "ext": "mp4",
                            "width": w, "height": h, "vcodec": "h264", "acodec": "aac",
                            "protocol": "https", "container": "mp4",
                            "tbr": br / 1000 if br else None,
                            "filesize_approx": int(br / 8 * dur) if br and dur else None})
    if not formats:
        raise RuntimeError("no video in fx response")
    formats.sort(key=lambda f: f["height"])
    author = (tw.get("author") or {}).get("screen_name") or "x"
    text = (tw.get("text") or "").strip()
    title = (author + ": " + text)[:200] if text else "X video " + sid
    return {"id": sid, "title": title, "duration": dur, "thumbnail": thumb,
            "webpage_url": url, "extractor": "generic", "extractor_key": "Generic",
            "ie_key": "Generic", "formats": formats}

def get_info(url):
    with LOCK:
        hit = INFO.get(url)
    if hit and time.time() - hit[0] < 900:
        return hit[1]
    opts = {"quiet": True, "no_warnings": True, "noplaylist": True, "socket_timeout": 20, "skip_download": True}
    try:
        with yt_dlp.YoutubeDL(opts) as ydl:
            info = ydl.extract_info(url, download=False)
            info = ydl.sanitize_info(info)
    except Exception as e:
        try:
            info = fx_info(url)
        except Exception:
            raise e
    with LOCK:
        INFO[url] = (time.time(), info)
    return info

def qualities(info):
    best = {}
    dur = info.get("duration") or 0
    for f in info.get("formats") or []:
        if f.get("vcodec") in (None, "none"):
            continue
        h = f.get("height")
        if not h:
            continue
        size = f.get("filesize") or f.get("filesize_approx") or (f.get("tbr") and dur and f["tbr"] * 125 * dur) or 0
        if h not in best or size > best[h]:
            best[h] = size
    out = [{"height": h, "size": int(s)} for h, s in sorted(best.items(), reverse=True)]
    return out

@app.get("/")
def index():
    return Response(open(os.path.join(os.path.dirname(__file__), "index.html"), encoding="utf-8").read(), mimetype="text/html")

@app.get("/health")
def health():
    return "ok"

@app.post("/api/info")
def api_info():
    sweep()
    url = extract_url(request.form.get("url"))
    if not url or not safe_url(url):
        return Response("That doesn't look like a valid link.", status=400)
    try:
        info = get_info(url)
    except Exception as e:
        return Response("Couldn't read that one: " + clean_err(e), status=422)
    return jsonify({"url": url, "title": info.get("title") or "video", "duration": info.get("duration"),
                    "thumbnail": info.get("thumbnail"), "qualities": qualities(info)})

def run_job(jid, url, height, audio):
    j = JOBS[jid]
    tmp = tempfile.mkdtemp(prefix="vd_")
    j["dir"] = tmp
    def hook(d):
        if d.get("status") == "downloading":
            fc = d.get("fragment_count")
            tot = d.get("total_bytes") or d.get("total_bytes_estimate")
            if fc:
                j["pct"] = min(99, int((d.get("fragment_index") or 0) * 100 / fc))
            elif tot:
                j["pct"] = min(99, int(d.get("downloaded_bytes", 0) * 100 / tot))
        elif d.get("status") == "finished":
            j["stage"] = "finishing"
    try:
        SEM.acquire()
        try:
            info = get_info(url)
            opts = {"quiet": True, "no_warnings": True, "noplaylist": True, "socket_timeout": 20,
                    "outtmpl": os.path.join(tmp, "%(title).80B [%(id)s].%(ext)s"), "restrictfilenames": True,
                    "concurrent_fragment_downloads": 8, "max_filesize": MAXSIZE, "progress_hooks": [hook],
                    "merge_output_format": "mp4"}
            if audio:
                opts["format"] = "ba/b"
                opts["postprocessors"] = [{"key": "FFmpegExtractAudio", "preferredcodec": "mp3", "preferredquality": "192"}]
            else:
                if height:
                    h = int(height)
                    opts["format"] = (f"bv*[height<={h}][ext=mp4]+ba[ext=m4a]/bv*[height<={h}]+ba/b[height<={h}]/b")
                else:
                    opts["format"] = "bv*[ext=mp4]+ba[ext=m4a]/bv*+ba/b"
            fmts = [opts["format"]] if opts.get("format") else [None]
            if audio:
                fmts = ["bv*[height<=360]+ba", "wv*+ba", "ba/b", "w"]
            last = None
            for f in fmts:
                o = dict(opts)
                if f:
                    o["format"] = f
                try:
                    with yt_dlp.YoutubeDL(o) as ydl:
                        ydl.process_ie_result(dict(info), download=True)
                    last = None
                    break
                except Exception as e:
                    last = e
                    j["pct"] = 0
            if last:
                raise last
        finally:
            SEM.release()
        files = [f for f in glob.glob(os.path.join(tmp, "*")) if not f.endswith((".part", ".ytdl"))]
        if not files:
            raise RuntimeError("No file was produced.")
        j["file"] = max(files, key=os.path.getsize)
        j["status"] = "done"; j["pct"] = 100
    except Exception as e:
        j["status"] = "error"; j["error"] = "Couldn't download that one: " + clean_err(e)

@app.post("/api/start")
def api_start():
    sweep()
    url = extract_url(request.form.get("url"))
    if not url or not safe_url(url):
        return Response("That doesn't look like a valid link.", status=400)
    jid = uuid.uuid4().hex[:16]
    JOBS[jid] = {"ts": time.time(), "status": "running", "pct": 0, "stage": "downloading"}
    threading.Thread(target=run_job, args=(jid, url, request.form.get("height"), request.form.get("audio") == "1"), daemon=True).start()
    return jsonify({"id": jid})

@app.get("/api/status/<jid>")
def api_status(jid):
    j = JOBS.get(jid)
    if not j:
        return jsonify({"status": "error", "error": "Expired, try again."})
    return jsonify({k: j.get(k) for k in ("status", "pct", "stage", "error")})

@app.get("/api/file/<jid>")
def api_file(jid):
    j = JOBS.get(jid)
    if not j or j.get("status") != "done":
        return Response("Not ready.", status=404)
    return send_file(j["file"], as_attachment=True, download_name=os.path.basename(j["file"]))

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", 7860)), threaded=True)
PYEOF
COPY <<'HTMLEOF' /app/index.html
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Video Downloader</title>
<style>
*{box-sizing:border-box}body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0f1115;color:#eee;font-family:-apple-system,system-ui,Segoe UI,Roboto,sans-serif;padding:20px}
.card{width:100%;max-width:520px;background:#1a1d24;border-radius:18px;padding:28px;box-shadow:0 10px 40px #0008}
h1{margin:0 0 6px;font-size:26px}p.s{margin:0 0 20px;color:#9aa3b2;font-size:14px}
input[type=text],select{width:100%;padding:14px;border-radius:10px;border:1px solid #2c3140;background:#0f1115;color:#fff;font-size:16px}
button{width:100%;margin-top:12px;padding:14px;border:0;border-radius:10px;background:#3b82f6;color:#fff;font-size:16px;font-weight:600;cursor:pointer}
button:disabled{opacity:.6;cursor:wait}
label{display:flex;gap:8px;align-items:center;margin-top:12px;color:#9aa3b2;font-size:14px}
#opts{display:none;margin-top:16px}#t{font-size:15px;margin-bottom:10px;word-break:break-word}
#bar{height:6px;background:#2c3140;border-radius:3px;margin-top:14px;overflow:hidden;display:none}#bar i{display:block;height:100%;width:0;background:#3b82f6;transition:width .3s}
#msg{margin-top:14px;font-size:14px;min-height:20px}.err{color:#f87171}.ok{color:#4ade80}
</style></head><body>
<div class="card">
<h1>Video Downloader</h1>
<p class="s">Paste a link to a video (X/Twitter, Instagram, TikTok and more).</p>
<input id="u" type="text" placeholder="https://..." autocomplete="off" autocapitalize="off">
<button id="c">Get video</button>
<div id="opts">
  <div id="t"></div>
  <select id="q"></select>
  <label><input id="a" type="checkbox"> Audio only (MP3)</label>
  <button id="d">Download</button>
</div>
<button id="n" style="display:none;background:#2c3140">Download another video</button>
<div id="bar"><i></i></div>
<div id="msg"></div>
</div>
<script>
const $=id=>document.getElementById(id);let cur='';
const say=(t,c)=>{$('msg').className=c||'';$('msg').textContent=t};
function mb(n){return n?' · ~'+(n>=1e9?(n/1e9).toFixed(1)+' GB':Math.max(1,Math.round(n/1e6))+' MB'):''}
async function check(){
  const url=$('u').value.trim(); if(!url){say('Paste a link first.','err');return}
  $('c').disabled=true;$('opts').style.display='none';$('bar').style.display='none';say('Checking the link...');
  try{
    const fd=new FormData();fd.append('url',url);
    const r=await fetch('/api/info',{method:'POST',body:fd}); if(!r.ok)throw new Error(await r.text());
    const j=await r.json();cur=j.url;$('t').textContent=j.title;
    const q=$('q');q.innerHTML='';
    const b=document.createElement('option');b.value='';b.textContent='Best quality';q.appendChild(b);
    j.qualities.forEach(x=>{const o=document.createElement('option');o.value=x.height;o.textContent=x.height+'p'+mb(x.size);q.appendChild(o)});
    $('opts').style.display='block';$('n').style.display='block';say('');
  }catch(e){say(e.message||'Something went wrong.','err');$('n').style.display='block'}
  $('c').disabled=false;
}
async function dl(){
  $('d').disabled=true;$('c').disabled=true;$('bar').style.display='block';$('bar').firstChild.style.width='3%';say('Downloading...');
  try{
    const fd=new FormData();fd.append('url',cur);fd.append('height',$('q').value);if($('a').checked)fd.append('audio','1');
    const r=await fetch('/api/start',{method:'POST',body:fd}); if(!r.ok)throw new Error(await r.text());
    const {id}=await r.json();
    for(;;){
      await new Promise(s=>setTimeout(s,700));
      const s=await (await fetch('/api/status/'+id)).json();
      if(s.status==='error')throw new Error(s.error||'Failed.');
      $('bar').firstChild.style.width=Math.max(3,s.pct||0)+'%';
      say(s.stage==='finishing'?'Finishing up... '+(s.pct||0)+'%':'Downloading... '+(s.pct||0)+'%');
      if(s.status==='done'){ $('bar').firstChild.style.width='100%'; say('Done. Your download is starting.','ok'); location.href='/api/file/'+id; break }
    }
  }catch(e){say(e.message||'Something went wrong.','err');$('bar').style.display='none'}
  $('d').disabled=false;$('c').disabled=false;
}
function reset(){$('u').value='';cur='';$('opts').style.display='none';$('bar').style.display='none';$('n').style.display='none';say('');$('u').focus()}
$('c').onclick=check;$('d').onclick=dl;$('n').onclick=reset;$('u').addEventListener('keydown',e=>{if(e.key==='Enter')check()});
$('u').addEventListener('input',()=>{$('opts').style.display='none'});
</script></body></html>
HTMLEOF
RUN useradd -m u && chown -R u /app
USER u
CMD ["sh","-c","gunicorn -b 0.0.0.0:${PORT:-7860} -w 1 --threads 16 --timeout 600 app:app"]
