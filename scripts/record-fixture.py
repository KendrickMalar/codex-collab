#!/usr/bin/env python3
"""使い捨ての録画ツール（製品には含めない）。codex app-server を起こして、
受け取った行をすべて NDJSON に録る。
使い方: record-fixture.py <out.ndjson> <mode: step123|approval> [codex-path]
"""
import json, os, subprocess, sys, tempfile, threading, time, queue

out, mode = sys.argv[1], sys.argv[2]
codex = sys.argv[3] if len(sys.argv) > 3 else "codex"
cwd = tempfile.mkdtemp(prefix="collab-rec-")
if mode == "step123":
    sandbox, policy = "read-only", "never"
    prompt = "Run this exact shell command and then report its output in one sentence: echo step1; sleep 1; echo step2; sleep 1; echo step3"
else:
    sandbox, policy = "workspace-write", "on-request"
    prompt = ("Create the file /tmp/collab-approval-probe.txt containing the word hello. "
              "That path is outside the working directory, so request approval to write it. If approval is declined, just say so and stop.")

p = subprocess.Popen([codex, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, text=True, bufsize=1)
q = queue.Queue()
threading.Thread(target=lambda: [q.put(l) for l in p.stdout] or q.put(None), daemon=True).start()
f = open(out, "w")
def send(o):
    p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()
import re
_DROP = re.compile(r'planType|rateLimit|"method":"account/')
def scrub(l):
    # 公開リポジトリ向け: 端末名・インストール ID・user-agent・ホームのパスを置換
    l = re.sub(r'"serverName":"[^"]*"', '"serverName":"test-host"', l)
    l = re.sub(r'"installationId":"[^"]*"', '"installationId":"00000000-0000-4000-8000-000000000000"', l)
    l = re.sub(r'"userAgent":"[^"]*"', '"userAgent":"codex-collab-fixture/0.0.0"', l)
    l = re.sub(r'/Users/[^/"\\ ]+', '/Users/tester', l)
    return l
def rec(l):
    l = scrub(l)
    if _DROP.search(l): return  # 口座固有の情報は録らない（公開リポジトリ向け）
    f.write(l if l.endswith("\n") else l + "\n")
def wait_resp(rid, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        try: l = q.get(timeout=1)
        except queue.Empty: continue
        if l is None: raise SystemExit("eof")
        rec(l)
        m = json.loads(l)
        if m.get("id") == rid and "method" not in m: return m
    raise SystemExit("timeout waiting " + str(rid))

send({"id":1,"method":"initialize","params":{"clientInfo":{"name":"collab-spike","version":"0.0.1"}}}); wait_resp(1)
send({"method":"initialized"})
send({"id":2,"method":"thread/start","params":{"cwd":cwd,"sandbox":sandbox,"approvalPolicy":policy,"ephemeral":True}})
r = wait_resp(2); tid = r["result"]["thread"]["id"]
send({"id":3,"method":"turn/start","params":{"threadId":tid,"input":[{"type":"text","text":prompt}]}})
end = time.time() + 180; done = False
while time.time() < end and not done:
    try: l = q.get(timeout=1)
    except queue.Empty: continue
    if l is None: break
    rec(l)
    m = json.loads(l)
    meth = m.get("method")
    if meth and "id" in m:  # サーバーからの頼み
        if meth.endswith("/requestApproval"):
            send({"id":m["id"],"result":{"decision":"decline"}})
            rec(json.dumps({"_sent": {"id": m["id"], "result": {"decision": "decline"}}}))
    if meth == "turn/completed": done = True
f.close(); p.terminate()
print("done" if done else "incomplete", out)
