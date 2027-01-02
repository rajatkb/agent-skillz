# cua-driver MCP `browser` tool — working script skeleton (verified 2027-01-01)

Spawns `cua-driver.exe mcp` (Windows PE at `~/.hermes/cua-driver/*/cua-driver.exe`, run from WSL over interop),
speaks line-delimited JSON-RPC on stdio, and drives a driver-owned isolated Chromium via the `browser` tool.

```python
import json, queue, subprocess, threading, time

EXE = "/home/<user>/.hermes/cua-driver/cua-driver-rs-0.91.1-windows-x86_64/cua-driver.exe"

p = subprocess.Popen([EXE, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, text=True, bufsize=1)
q = queue.Queue()
threading.Thread(target=lambda: [q.put(l) for l in p.stdout if l.strip()], daemon=True).start()

def rq(o): p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()

def rd(i, timeout=180):
    end = time.time() + timeout
    while time.time() < end:
        try: d = json.loads(q.get(timeout=max(0.1, end - time.time())))
        except queue.Empty: break
        if d.get("id") == i: return d
    raise TimeoutError(i)

n = 0
def call(name, args):
    global n
    n += 1
    rq({"jsonrpc": "2.0", "id": n, "method": "tools/call",
        "params": {"name": name, "arguments": args}})
    d = rd(n); res = d.get("result", {})
    txt, imgs = "", []
    for c in res.get("content", []) or []:
        if c.get("type") == "text": txt += c.get("text", "")
        elif c.get("type") == "image": imgs.append(c)
    return txt or "", imgs

rq({"jsonrpc": "2.0", "id": 1, "method": "initialize",
    "params": {"protocolVersion": "2025-06-18", "capabilities": {},
               "clientInfo": {"name": "cua-browser-demo", "version": "0.1"}}})
rd(1)
rq({"jsonrpc": "2.0", "method": "notifications/initialized"})
n = 1

def ev(text):
    """browser tool wraps eval output as '1. eval: <json>Tabs: ...' — slice it."""
    i = text.find("eval: ")
    if i == -1: return None
    j = text.find("Tabs:", i)
    s = text[i + 6:j if j != -1 else len(text)].strip()
    try: return json.loads(s)
    except Exception: return s[:300]

def B(steps=None, **kw):
    args = {"profile": "isolated"}
    args.update(kw)
    if steps: args["steps"] = steps
    return call("browser", args)
```

## Verified YouTube flow

```python
# 0) clean any leftover Chrome (isolated browser is a normal chrome.exe)
subprocess.run(["/mnt/c/Windows/System32/taskkill.exe", "/IM", "chrome.exe", "/F"],
               capture_output=True)
time.sleep(1)

B()                                              # launch isolated Chromium  -> Tabs: *t1
B([{"navigate": "https://www.youtube.com/results?search_query=..."}])
time.sleep(8)                                    # SPA: DOM nearly empty before this

t, _ = B([{"eval": "JSON.stringify(Array.from(document.querySelectorAll('a'))"
                   ".map(a=>a.href).filter(h=>h.includes('watch?v=')).slice(0,5))"}])
links = ev(t)                                    # list of watch URLs

B([{"navigate": links[0]}])
time.sleep(8)

# autoplay is blocked in the isolated profile; clicking .ytp-large-play-button does NOT start it.
B([{"cdp": "Runtime.evaluate", "params": {
      "expression": "document.querySelector('video').play(); 'ok'", "userGesture": True}}])

STATE = ("JSON.stringify({ad:!!document.querySelector('.ad-showing'), "
         "t:Math.round((document.querySelector('video')?.currentTime||0)*10)/10, "
         "paused:document.querySelector('video')?.paused, "
         "title:document.title})")
for _ in range(10):                              # pre-roll ads: ad:true -> poll
    time.sleep(4)
    t, _ = B([{"eval": STATE}])
    st = ev(t)
    if isinstance(st, dict) and not st.get("ad") and (st.get("t") or 0) > 1:
        break

t, imgs = B([{"image": True}])                   # PNG screenshot as image content block
if imgs and imgs[0].get("data"):
    import base64; open("/tmp/cua-browser.png", "wb").write(base64.b64decode(imgs[0]["data"]))
```

## Notes

- `tools/list` shows only `apps`, `computer`, `browser`; granular window tools (`get_window_state`, `click`, …)
  still work via `tools/call` but `browser_prepare` etc. are `unknown tool` there — use `browser`.
- Existing-profile attach (`profile:"existing"` / `cua-driver call browser_prepare … existing_profile`) needs
  `cua-driver serve --grant existing-profile`; after granting it hung in testing — prefer `isolated`.
- Kill the isolated browser afterwards with `taskkill.exe /IM chrome.exe /F` (closes all Chrome windows).
