"""Read-only tools. The weather client must never inherit DeepSeek credentials."""

import asyncio
from datetime import datetime, timedelta
import re
from zoneinfo import ZoneInfo

import httpx2

from duplex_voice.policy import compact
from pipeline import MODEL, THINKING


WEATHER = re.compile("天气|气温|温度|下雨|下雪|降雨|降温|带伞|几度|多冷|多热|晴天|有雨")
SEARCH = re.compile("联网|上网|搜一下|搜索|搜一搜|查一下|查查|最新|新闻|实时|热搜|股价")
CHANGE = re.compile("换成|改成|改查|换到|改为|说错了|我说的是|我是说|不对|换个城市")
DAYS = ("今天", "明天", "后天")
# Common locations also avoid ambiguities in short Chinese place names.
CITIES = {
    "北京": (39.9075, 116.3972),
    "上海": (31.2304, 121.4737),
    "深圳": (22.5431, 114.0579),
    "广州": (23.1291, 113.2644),
    "杭州": (30.2741, 120.1551),
    "成都": (30.5728, 104.0668),
    "香港": (22.32, 114.17),
    "南京": (32.06, 118.80),
    "武汉": (30.59, 114.31),
    "重庆": (29.56, 106.55),
    "天津": (39.12, 117.2),
    "苏州": (31.30, 120.58),
    "西安": (34.26, 108.94),
    "长沙": (28.23, 112.94),
    "厦门": (24.48, 118.09),
    "青岛": (36.07, 120.38),
    "纽约": (40.71, -74.01),
    "东京": (35.68, 139.69),
    "伦敦": (51.51, -0.13),
}


def location(text):
    name = compact(text)
    if CHANGE.search(name):
        name = CHANGE.split(name)[-1]
    known = [city for city in CITIES if city in name]
    if known:
        return max(known, key=name.rfind)
    # Only transmit a short place name to geocoding, never a conversation.
    name = re.sub(
        r"联网|上网|搜索|搜一下|天气预报|会不会|怎么样|怎么[样着]|如何|多少|有没有|需要|是不是|现在|今日|明日|今天|明天|后天|早上|晚上|下午|白天|最高|最低|查一下|查一查|看一下|看看|查询|查查|预报|告诉我|请问|麻烦|能不能|帮我|一下|我想知道|当地|这边|这里|所在地|当前|情况|不用了",
        "",
        name,
    )
    name = WEATHER.sub("", name).strip(
        "那个我要请你能帮忙查下看的会有是去吗呢吧啊呀了市"
    )
    if name in {
        "本地",
        "位置",
        "这儿",
        "多少度",
        "那里",
        "家里",
        "哪儿",
        "哪里",
        "所在城市",
        "我的城市",
        "提醒",
        "是不是",
        "是的",
        "什么",
    }:
        return ""
    return name if re.fullmatch(r"[一-龥]{2,8}|[a-z]{3,24}", name) else ""


def sky(code):
    if code in (0, 1, 2, 3):
        return ("晴天", "大致晴朗", "多云", "阴天")[code]
    if code in (45, 48):
        return "有雾"
    if code in (56, 57, 66, 67):
        return "有冻雨"
    if 51 <= code <= 55:
        return "有毛毛雨"
    if 61 <= code <= 65:
        return "有雨"
    if 71 <= code <= 77 or code in (85, 86):
        return "有雪"
    if 80 <= code <= 82:
        return "有阵雨"
    if code >= 95:
        return "有雷雨"
    return "天空状况暂缺"


def degrees(value):
    n = round(float(value))
    if not -100 <= n <= 70:
        raise ValueError("temperature")
    return ("零下" if n < 0 else "") + str(abs(n)) + "度"


async def weather(job, city, day):
    async with httpx2.AsyncClient(timeout=8) as client:
        coords = CITIES.get(city)
        if not coords:
            res = await client.get(
                "https://geocoding-api.open-meteo.com/v1/search",
                params={"name": city, "language": "zh", "count": 10},
            )
            res.raise_for_status()
            candidates = [
                p
                for p in res.json().get("results", [])
                if p["name"].lower().rstrip("市") == city or city.isascii()
            ]
            if not candidates:
                job.append(f"没有找到{city}，请再说一次城市和天气。")
                return
            place = max(candidates, key=lambda p: p.get("population", 0))
            coords = place["latitude"], place["longitude"]
        for attempt in range(2):
            try:
                res = await client.get(
                    "https://api.open-meteo.com/v1/forecast",
                    params={
                        "latitude": coords[0],
                        "longitude": coords[1],
                        "timezone": "auto",
                        "current": "temperature_2m,weather_code",
                        "daily": "temperature_2m_max,temperature_2m_min,weather_code,precipitation_probability_max",
                        "forecast_days": 3,
                    },
                )
                res.raise_for_status()
                data = res.json()
                break
            except (httpx2.TransportError, httpx2.HTTPStatusError):
                if attempt:
                    raise
                await asyncio.sleep(0.3)
    now = datetime.now(ZoneInfo(data["timezone"]))
    daily, current = data["daily"], data["current"]
    expected = str(now.date() + timedelta(days=day))
    if (
        daily["time"][day] != expected
        or data["daily_units"]["temperature_2m_max"] != "°C"
    ):
        raise ValueError("forecast date or unit")
    job.sources = [str(res.url)]
    job.metrics.update(date=expected, timezone=data["timezone"])
    prefix = f"{city}{DAYS[day]}"
    summary = sky(daily["weather_code"][day])
    if day == 0:
        observed = datetime.fromisoformat(current["time"]).replace(tzinfo=now.tzinfo)
        if (
            abs((now - observed).total_seconds()) > 5400
            or data["current_units"]["temperature_2m"] != "°C"
        ):
            raise ValueError("stale conditions")
        prefix = f"{city}现在"
        summary = (
            sky(current["weather_code"]) + "，气温" + degrees(current["temperature_2m"])
        )
    low = degrees(daily["temperature_2m_min"][day])
    high = degrees(daily["temperature_2m_max"][day])
    pop = daily["precipitation_probability_max"][day]
    job.append(f"{prefix}{summary}。")
    detail = f"{DAYS[day]}最低{low}，最高{high}"
    if pop is not None and pop >= 20:
        detail += f"，降水概率最高百分之{int(pop)}"
    job.append(detail + "。")


async def search(job, http, query):
    body = dict(
        model=MODEL,
        **THINKING,
        tools=[{"type": "deepseek_web_search"}],
        messages=[
            {
                "role": "system",
                "content": f"今天是{datetime.now().date()}。请务必使用联网工具检索核实用户的问题。根据来源用不超过三句简短中文口语回答，注明关键信息日期，每句换行，不要列表、链接和格式标记。没有依据就明确说无法核实。",
            },
            {"role": "user", "content": query},
        ],
    )
    res = await http.post(
        "https://api.deepseek.com/v1/chat/completions", json=body, timeout=28
    )
    res.raise_for_status()
    data = res.json()
    choice = data["choices"][0]
    if choice.get("finish_reason") != "stop":
        raise ValueError("Incomplete search")
    msg = choice["message"]
    sources = [
        a.get("url_citation", {}).get("url", "")
        for a in msg.get("annotations", [])
        if a.get("type") == "url_citation"
    ]
    job.sources = list(
        dict.fromkeys(s for s in sources if s.startswith(("https://", "http://")))
    )[:5]
    count = data.get("usage", {}).get("server_tool_use", {}).get("tool_search", 0)
    if not job.sources or not count:
        raise ValueError("missing search evidence")
    job.metrics["searches"] = count
    for line in re.split(r"[\n]+|(?<=[。！？])", msg["content"]):
        job.append(re.sub(r"https?://\S+|[*#`]", "", line))
