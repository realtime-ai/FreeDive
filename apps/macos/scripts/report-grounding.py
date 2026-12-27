"""Render offline evidence for bench-grounding.cjs."""
import json,statistics as stats,base64,html
from pathlib import Path
src=Path("output/playwright/abc")
dest=Path("reports/coordinates/abc")
dest.mkdir(parents=True,exist_ok=True)
raw=(src/'results.jsonl').read_text()
data=[json.loads(t) for t in raw.splitlines()]
assert len(data)==18 and {(r['case'],r['mode']) for r in data}=={(n,m) for n in range(1,7) for m in 'ABC'}
assert all((r['actual']==r['target']['id'])==r['hit'] for r in data)
(dest/'results.jsonl').write_text(raw)
out=['''<!doctype html><html lang=zh><meta charset=utf-8><meta name=viewport content="width=device-width, initial-scale=1"><title>SkyDive · 网页点击实测</title>
<style>
*{box-sizing:border-box}body{font:16px/1.6 system-ui;color:#152e42;background:#f2f6f9;margin:3% auto;width:94%;max-width:1420px}
h1{font-size:32px;margin:8px 0}h2{font-size:20px;margin-top:36px}small,p{color:#496174}
table{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums;background:white}
td,th{padding:12px 10px;text-align:right;white-space:nowrap;border-bottom:1px solid #deebef}th:first-child,td:first-child{text-align:left}tr:last-child td{font-weight:600;background:#ddf6ed}
.grid{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}article{background:white;padding:12px;border-radius:10px;min-width:0}
summary{cursor:zoom-in}summary::marker{content:""}details[open]{position:fixed;inset:0;background:#0a203fee;z-index:5;display:grid;align-content:center;padding:2vw}details[open] summary{cursor:zoom-out;max-width:150vh;margin:auto;width:100%}
.frame{position:relative}img{width:100%;display:block}i{position:absolute;box-shadow:0 0 0 2px #00bd89,0 0 0 3px #fff}em{position:absolute;transform:translate(-50%,-50%);width:10px;height:10px;border-radius:50%;background:#ec4500;border:2px solid white;box-shadow:0 0 0 1px #4a1000}
.good{color:#007354}.bad{color:#bc3100}code{font-size:13px} @media(max-width:960px){.grid{grid-template-columns:1fr}}
</style><body><small>SkyDive　/　网页定位实验　·　2026-12-21　·　deepseek-flash</small>
<h1>编号选择命中 5 次，两种坐标各命中 3 次</h1>
<p>六个目标，每种策略各试一次。A 的端到端中位数最低，C 平均多用 11 毫秒，多命中两个目标。C 的一次误点落在相邻按钮。样本量不足以确定长期胜率。</p>
<div style="overflow:auto"><table><tr><th>定位</th><th>命中</th><th>请求均值</th><th>请求 P50</th><th>总耗时均值</th><th>总耗时 P50</th><th>总耗时最大</th><th>平均偏差</th><th>平均输入 / 输出 token</th></tr>''']
for m,name in zip('ABC',['归一化','图像像素','编号']):
    b=[r for r in data if r['mode']==m]
    def metric(k,f=stats.mean):return f(r[k] for r in b)
    out.append(f"<tr><td>{m} {name}</td><td>{sum(r['hit'] for r in b)}/6</td>")
    for k,f in [('api',stats.mean),('api',stats.median),('total',stats.mean),('total',stats.median),('total',max)]:
        out.append(f"<td>{metric(k,f):.0f} ms</td>")
    out.append(f"<td>{metric('error'):.1f} px</td><td>{metric('input'):.1f} / {metric('output'):.0f}</td></tr>")
out.append('''</table></div><p>绿框为目标 DOM 区域，橙点为实际发给浏览器的点击坐标。点击图片放大，再点收起。框和点只用于复盘。每项时间依次为请求和总耗时。</p>''')
for n in range(1,7):
    b=sorted([r for r in data if r['case']==n],key=lambda r:r['mode'])
    out.append(f"<h2>0{n}　{html.escape(b[0]['goal'])}</h2><div class=grid>")
    for r in b:
        m=r['mode'];t=r['target'];x,y=r['pt']
        pic=base64.b64encode((src/(str((n-1)//2)+('marked' if m=='C' else 'plain')+'.jpg')).read_bytes()).decode()
        status='命中' if r['hit'] else {'blank':'落空','c25':'误点详情','c32':'误点进度'}.get(r['actual'],'误点')
        out.append(f"""<article><b class="{'good' if r['hit'] else 'bad'}">{m}　{status}</b>　<small>{r['api']:.0f} / {r['total']:.0f} ms</small>
<details><summary><div class=frame><img alt="任务 {n} 方案 {m}" src="data:image/jpeg;base64,{pic}"><i style="left:{(t['x']-t['w']/2)/25.6}%;top:{(t['y']-t['h']/2)/14.4}%;width:{t['w']/25.6}%;height:{t['h']/14.4}%"></i><em style="left:{x/25.6}%;top:{y/14.4}%"></em></div></summary></details>
<code>{html.escape(json.dumps(r['args']))}</code>　<small>偏差 {r['error']:.1f} px</small></article>""")
    out.append('</div>')
out.append('''<h2>如何复核</h2>
<p>本机 Chrome 无头模式，三个自建静态网页，视口 2560×1440，等比缩到 JPEG 960×540，质量 60%，low detail。三种方案只上传任务与图片，不附 AX 文本。A 使用 0–1000 网格，B 使用 960×540 像素，C 从可见的 button 和 a 生成编号并点击选中控件中心。所有目标均有编号。模型关闭思考，温度 0，强制工具调用。顺序依次为 ABC、BCA、CAB、CBA、BAC、ACB，串行请求，无重试。</p>
<p>以真实浏览器 click 事件的控件 ID 为准。A 三次未命中均落空，B 误点一次、落空两次，C 误点一次。偏差为视口中点击点与目标中心的欧氏距离，C 选对编号时按定义为零。总耗时从截图到读取点击事件，含本地处理、网络和推理，不含浏览器启动、网页加载或动作后的页面变化。C 提取 DOM 和绘制编号平均 0.45 ms，不含截图、图片编码或 macOS AX 扫描。结果不能直接外推到原生应用或动态页面。</p></body></html>''')
(dest/'index.html').write_text(''.join(out))
