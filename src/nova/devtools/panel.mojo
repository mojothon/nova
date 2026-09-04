# ── DevTools HTML panel ─────────────────────────────────────────────
# Serves a self-contained HTML dashboard at GET /__nova__/ that renders
# the five JSON introspection endpoints (status / routes / requests /
# orm / middleware) in a browser.
#
# Design notes:
#   - No external assets: CSS and JS are inlined, so the panel works
#     fully offline and behind firewalls. A restrictive Content-Security-
#     Policy allows only same-origin connects and inline script/style.
#   - The browser fetches the JSON endpoints itself; the handler is a
#     static document, so it needs no DevTools state and cannot fail on
#     unmounted collections (the routes themselves 404 in that case).
#   - Every value interpolated into the document is HTML-escaped on the
#     client (request paths, SQL, params are attacker-controllable via
#     application logs; an unescaped render would be a stored XSS sink).

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import html as _html_response


def _dt_panel_handler(req: NovaRequest) raises -> Response:
    """Serve the DevTools HTML dashboard."""
    return _html_response(
        """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'data:'; object-src 'none'; base-uri 'none'">
<title>Nova DevTools</title>
<style>
:root{--bg:#0f1420;--panel:#1a2233;--line:#2a3550;--tx:#dbe4f5;--mut:#8b97b0;--acc:#5b9dff;--ok:#3ddc84;--warn:#ffc95b;--err:#ff6b6b}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--tx);font:14px/1.5 -apple-system,'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif}
header{display:flex;align-items:center;gap:16px;padding:14px 20px;background:#121a2b;border-bottom:1px solid var(--line);position:sticky;top:0}
h1{font-size:18px;margin:0;font-weight:600}
.badge{padding:3px 10px;border-radius:999px;font-size:12px;border:1px solid var(--line);color:var(--mut);background:#1a2233}
.badge.on{color:var(--ok);border-color:var(--ok)}
.badge.err{color:var(--err);border-color:var(--err)}
.spacer{flex:1}
button{background:#24324f;color:var(--tx);border:1px solid var(--line);border-radius:6px;padding:6px 12px;cursor:pointer;font-size:13px}
button:hover{border-color:var(--acc)}
label{display:flex;align-items:center;gap:6px;color:var(--mut);font-size:13px;cursor:pointer;user-select:none}
main{padding:20px;max-width:1280px;margin:0 auto}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:12px;margin-bottom:20px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:14px 16px}
.card .k{color:var(--mut);font-size:12px;text-transform:uppercase;letter-spacing:.05em}
.card .v{font-size:26px;font-weight:600;margin-top:4px}
section{background:var(--panel);border:1px solid var(--line);border-radius:10px;margin-bottom:16px;overflow:hidden}
section h2{font-size:12px;margin:0;padding:10px 16px;border-bottom:1px solid var(--line);color:var(--mut);font-weight:600;letter-spacing:.05em;text-transform:uppercase}
table{width:100%;border-collapse:collapse;font-size:13px}
th,td{text-align:left;padding:7px 12px;border-bottom:1px solid #202b42;white-space:nowrap}
th{color:var(--mut);font-weight:500;background:#141c2e}
td.sql,td.path{white-space:pre-wrap;word-break:break-all;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:12px}
tr:last-child td{border-bottom:none}
.empty{color:var(--mut);padding:14px 16px;font-style:italic}
.hint{color:var(--mut);font-size:12px;padding:2px 16px 12px}
.m{display:inline-block;min-width:46px;text-align:center;padding:1px 6px;border-radius:4px;font-size:11px;font-weight:700;color:#0b1220}
.s{display:inline-block;min-width:44px;text-align:center;padding:1px 6px;border-radius:4px;font-size:11px;font-weight:700;color:#0b1220}
.g1{background:#3ddc84}.g0{background:#ffc95b}.g-{background:#ff6b6b}
.g2{background:#7cb8ff}.g4{background:#ffa94d}.g5{background:#ff6b6b}
time{color:var(--mut);font-size:12px;font-variant-numeric:tabular-nums}
.dur{font-variant-numeric:tabular-nums}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
</style>
</head>
<body>
<header>
<h1>Nova DevTools</h1>
<span id="ormBadge" class="badge">ORM profiling off</span>
<span id="err" class="badge err" style="display:none"></span>
<div class="spacer"></div>
<label><input type="checkbox" id="auto" checked> auto-refresh 2s</label>
<button id="refresh">Refresh now</button>
</header>
<main>
<div class="cards">
<div class="card"><div class="k">Routes</div><div class="v" id="cRoutes">-</div></div>
<div class="card"><div class="k">Requests</div><div class="v" id="cRequests">-</div></div>
<div class="card"><div class="k">ORM Queries</div><div class="v" id="cOrm">-</div></div>
<div class="card"><div class="k">Timelines</div><div class="v" id="cMw">-</div></div>
</div>

<section>
<h2>Requests</h2>
<div class="hint">Most recent recorded requests (requires the DevTools middleware, see the JSON endpoints below).</div>
<table><thead><tr><th>Time</th><th>Method</th><th>Path</th><th>Status</th><th>Duration</th></tr></thead>
<tbody id="bReqs"></tbody></table>
</section>

<section>
<h2>Routes</h2>
<table><thead><tr><th>Method</th><th>Path</th><th>Handler</th><th>Description</th></tr></thead>
<tbody id="bRoutes"></tbody></table>
</section>

<section>
<h2>ORM Queries</h2>
<div class="hint">SQL executed through a profiled engine (enable with DevTools.enable_orm_profiling(engine)).</div>
<table><thead><tr><th>Time</th><th>SQL</th><th>Params</th><th>Rows</th><th>Duration</th></tr></thead>
<tbody id="bOrm"></tbody></table>
</section>

<section>
<h2>Middleware</h2>
<table><thead><tr><th>Name</th><th>Count</th><th>Avg ms</th><th>Min ms</th><th>Max ms</th></tr></thead>
<tbody id="bMw"></tbody></table>
</section>
</main>

<script>
'use strict';
var AUTO_MS = 2000;
var timer = null;
var ESC = {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'};
function esc(v){return String(v==null?'':v).replace(/[&<>"']/g,function(c){return ESC[c];});}
function err(msg){var e=document.getElementById('err');e.textContent=msg||'';e.style.display=msg?'inline-block':'none';}
function fmtDur(ms){return (ms==null||isNaN(ms))?'-':Number(ms).toFixed(2)+' ms';}
function mBadge(m){var c={GET:'g1',POST:'g0',PUT:'g2',DELETE:'g-',PATCH:'g0',OPTIONS:'g2',HEAD:'g1'}[m]||'g1';return '<span class="m '+c+'">'+esc(m)+'</span>';}
function sBadge(s){var c=s<300?'g1':s<400?'g0':s<500?'g4':'g5';return '<span class="s '+c+'">'+s+'</span>';}
function fill(id,arr,make){
  var t=document.getElementById(id);
  if(!arr||!arr.length){t.innerHTML='<tr><td class="empty" colspan="9">no data yet</td></tr>';return;}
  var h='';
  for(var i=0;i<arr.length;i++){h+=make(arr[i]);}
  t.innerHTML=h;
}
function render(d){
  var st=d[0]||{};
  document.getElementById('cRoutes').textContent=st.routes_count||0;
  document.getElementById('cRequests').textContent=st.request_logs_count||0;
  document.getElementById('cOrm').textContent=st.orm_logs_count||0;
  document.getElementById('cMw').textContent=st.middleware_timelines_count||0;
  var badge=document.getElementById('ormBadge');
  var on=st.orm_profiling_active?1:0;
  badge.textContent=on?'ORM profiling on':'ORM profiling off';
  badge.className=on?'badge on':'badge';
  fill('bReqs',d[1],function(x){
    return '<tr><td><time>'+esc(x.timestamp)+'</time></td><td>'+mBadge(x.method)+'</td><td class="path">'+esc(x.path)+'</td><td>'+sBadge(x.status)+'</td><td class="dur">'+fmtDur(x.duration_ms)+'</td></tr>';
  });
  fill('bRoutes',d[2],function(x){
    return '<tr><td>'+mBadge(x.method)+'</td><td class="path">'+esc(x.path)+'</td><td class="mono">'+esc(x.handler)+'</td><td>'+esc(x.description)+'</td></tr>';
  });
  fill('bOrm',d[3],function(x){
    var p=x.params;
    return '<tr><td><time>'+esc(x.timestamp)+'</time></td><td class="sql">'+esc(x.sql)+'</td><td class="sql">'+esc(p?JSON.stringify(p):'-')+'</td><td>'+esc(x.row_count)+'</td><td class="dur">'+fmtDur(x.duration_ms)+'</td></tr>';
  });
  fill('bMw',d[4],function(x){
    return '<tr><td class="mono">'+esc(x.name)+'</td><td>'+esc(x.count)+'</td><td class="dur">'+fmtDur(x.avg_ms)+'</td><td class="dur">'+fmtDur(x.min_ms)+'</td><td class="dur">'+fmtDur(x.max_ms)+'</td></tr>';
  });
  err('');
}
function load(){
  Promise.all([
    fetch('/__nova__/status').then(function(r){return r.json();}),
    fetch('/__nova__/requests').then(function(r){return r.json();}),
    fetch('/__nova__/routes').then(function(r){return r.json();}),
    fetch('/__nova__/orm').then(function(r){return r.json();}),
    fetch('/__nova__/middleware').then(function(r){return r.json();})
  ]).then(function(d){render(d);}).catch(function(e){err('devtools endpoints unreachable: '+e);});
}
function schedule(){if(timer){clearInterval(timer);timer=null;}if(document.getElementById('auto').checked){timer=setInterval(load,AUTO_MS);}}
document.getElementById('refresh').addEventListener('click',load);
document.getElementById('auto').addEventListener('change',function(){schedule();load();});
schedule();
load();
</script>
</body>
</html>
"""
    )
