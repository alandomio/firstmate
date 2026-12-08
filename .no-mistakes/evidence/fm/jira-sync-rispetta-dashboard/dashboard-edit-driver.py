# usage: edit.py <id> field=value ...  ; field "note:s/old/new" does replace in notes
import sys, urllib.request, urllib.parse, html.parser, http.cookiejar
base="http://127.0.0.1:18787"; id=sys.argv[1]
page=urllib.request.urlopen(f"{base}/task/principale/{id}/modifica").read().decode()
class P(html.parser.HTMLParser):
    def __init__(s): super().__init__(); s.f={}; s.ta=None; s.sel=None; s.action=None
    def handle_starttag(s,t,a):
        a=dict(a)
        if t=="form" and a.get("method","").lower()=="post" and "salva" in a.get("action",""): s.action=a["action"]
        if t=="input" and a.get("name") and a.get("type") not in ("submit","button"):
            if a.get("type") in ("radio","checkbox") and "checked" not in a: return
            s.f[a["name"]]=a.get("value","")
        if t=="textarea": s.ta=a["name"]; s.f[s.ta]=""
        if t=="select": s.sel=a["name"]; s.f.setdefault(s.sel,"")
        if t=="option" and s.sel and "selected" in a: s.f[s.sel]=a.get("value","")
    def handle_endtag(s,t):
        if t=="textarea": s.ta=None
        if t=="select": s.sel=None
    def handle_data(s,d):
        if s.ta: s.f[s.ta]+=d
p=P(); p.feed(page)
f=p.f
if f.get("note","").startswith("\n"): f["note"]=f["note"][1:]
for arg in sys.argv[2:]:
    k,v=arg.split("=",1)
    if k=="note-replace":
        old,new=v.split("=>",1); assert old in f["note"], old; f["note"]=f["note"].replace(old,new)
    else: f[k]=v
print("form:",{k:(v if k!="csrf" else "***") for k,v in f.items()}, file=sys.stderr)
req=urllib.request.Request(base+(p.action or "/piano/salva"), data=urllib.parse.urlencode(f).encode(), method="POST")
class NoRedir(urllib.request.HTTPRedirectHandler):
    def redirect_request(s,*a): return None
try:
    r=urllib.request.build_opener(NoRedir).open(req); print("status",r.status)
except urllib.error.HTTPError as e:
    print("status",e.code, e.headers.get("Location")); 
    if e.code>=400: print(e.read().decode()[:2000]); sys.exit(1)
