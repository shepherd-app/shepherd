#!/usr/bin/env python3
"""Reads the CSS truth out of the mobile board HTML: renders each board in headless Chrome with a probe script and
saves every text line rect, and every box with a fill, border or radius (rect, radius, padding), in points.

    board-audit-dom.py <boards-dir> <out-dir> [board ...]
"""
import html, json, os, re, subprocess, sys, tempfile

CHROME = os.environ.get("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
PROBE = r"""<script>
window.addEventListener('load',()=>{setTimeout(()=>{
const out=[];const root=document.body;
const R=r=>[r.left,r.top,r.width,r.height].map(v=>Math.round(v*10)/10);
const w=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);let n;
while(n=w.nextNode()){const t=n.textContent.trim();if(!t)continue;const p=n.parentElement;
 if(!p||/^(SCRIPT|STYLE)$/.test(p.tagName))continue;
 const rg=document.createRange();rg.selectNodeContents(n);const rs=[...rg.getClientRects()];if(!rs.length)continue;
 const cs=getComputedStyle(p);
 for(const q of rs){if(q.width<1||q.height<1)continue;
 out.push({k:'text',t:t.slice(0,48),cls:typeof p.className==='string'?p.className:'',tag:p.tagName,r:R(q),fs:parseFloat(cs.fontSize),lh:cs.lineHeight,fw:cs.fontWeight});}}
for(const e of root.querySelectorAll('*')){if(/^(SCRIPT|STYLE|PRE)$/.test(e.tagName))continue;
 const cs=getComputedStyle(e);const r=e.getBoundingClientRect();if(r.width<2||r.height<2)continue;
 const rad=parseFloat(cs.borderTopLeftRadius)||0;const bg=cs.backgroundColor;const hasBg=bg!=='rgba(0, 0, 0, 0)';
 if(hasBg||rad>0||cs.borderTopWidth!=='0px'||cs.boxShadow!=='none')
  out.push({k:'box',cls:typeof e.className==='string'?e.className:'',tag:e.tagName,r:R(r),rad,bg,pad:cs.padding,bw:cs.borderTopWidth,sh:cs.boxShadow!=='none'});}
const pre=document.createElement('pre');pre.id='audit';pre.textContent=JSON.stringify({vw:innerWidth,vh:innerHeight,items:out});document.body.appendChild(pre);
},300)});
</script>"""

def probe(src, dst):
    s = open(src).read()
    s = s.replace("</body>", PROBE + "</body>") if "</body>" in s else s + PROBE
    with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False) as f:
        f.write(s); tmp = f.name
    try:
        dom = subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--virtual-time-budget=4000",
                              "--window-size=1400,1500", "--dump-dom", "file://" + tmp],
                             capture_output=True, text=True, timeout=180).stdout
    finally:
        os.unlink(tmp)
    m = re.search(r'<pre id="audit">(.*?)</pre>', dom, re.S)
    if not m: return None
    data = json.loads(html.unescape(m.group(1)))
    json.dump(data, open(dst, "w"))
    return data

if __name__ == "__main__":
    boards, out = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    names = sys.argv[3:] or sorted(f[:-5] for f in os.listdir(boards) if f.endswith(".html"))
    for n in names:
        dst = os.path.join(out, n + ".json")
        if os.path.exists(dst): continue
        d = probe(os.path.join(boards, n + ".html"), dst)
        print(n, "ok" if d else "FAILED", len(d["items"]) if d else "", flush=True)
