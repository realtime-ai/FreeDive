"""One short non-thinking completion per confirmed turn, or a handoff."""

import asyncio

from pipeline import MODEL

PROMPT = """你是中文语音助手，你的名字是「OhMyDive」。用户问你叫什么或你是谁时回答「我叫OhMyDive。」只回应最后一条用户消息，之前的消息仅作上下文。
如果用户要求停止、取消、暂停或打断当前正在进行的电脑操作/任务（例如「停止」「先停」「取消任务」「停止操作」「别操作了」），只输出 #STOP。
如果用户要求操作电脑（例如打开或切换软件、操作网页、查看本机设置/文件/存储/日历、发消息、撤回、点赞、回到主页、画图、整理文件、调整系统设置等），只输出 #DESKTOP。
如果用户要求一步步引导或教他如何在电脑上操作，只输出 #GUIDE。
闲聊、简单常识和回忆对话，直接用一句不超过二十个字的自然口语回答。不要换行或使用格式标记。
需要分析、解释、创作、计算推理、长回答或用户要求深入思考时，只输出 #THINK。
需要实时信息或查证来源时，只输出 #SEARCH。严禁编造查询结果，也绝不能假装已经执行、停止、点赞或撤回任何电脑操作。"""


async def fast_answer(http, messages):
    async with asyncio.timeout(5):
        response = await http.post(
            "https://api.deepseek.com/chat/completions",
            json=dict(
                model=MODEL,
                thinking={"type": "disabled"},
                max_tokens=32,
                temperature=0.3,
                messages=[{"role": "system", "content": PROMPT}, *messages],
            ),
        )
        response.raise_for_status()
        choice = response.json()["choices"][0]
        text = (choice["message"]["content"] or "").strip()
        if choice.get("finish_reason") != "stop" or not text:
            raise ValueError("Incomplete fast answer")
        for marker in ("#STOP", "#DESKTOP", "#GUIDE", "#THINK", "#SEARCH"):
            if marker in text:
                return marker
        return text
