import argparse
import json
import re
import sys
import urllib.request


def chat(api_url, api_key, model, messages, temperature=0.8, timeout=60):
    body = {"messages": messages, "temperature": temperature}
    if model:
        body["model"] = model
    headers = {
        "Content-Type": "application/json; charset=utf-8",
        "User-Agent": "DesktopPet/14",
    }
    if api_key:
        headers["Authorization"] = "Bearer " + api_key
    data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(api_url, data=data, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        result = json.loads(resp.read().decode("utf-8"))
    content = ""
    choices = result.get("choices") or []
    if choices:
        message = choices[0].get("message") or {}
        content = message.get("content") or ""
    elif result.get("output_text"):
        content = result["output_text"]
    return content


def tts(tts_url, text, ref_audio, prompt_text, audio_path, timeout=300, text_lang="en"):
    lang = (text_lang or "en").strip() or "en"
    payload = {
        "text": text,
        "text_lang": lang,
        "media_type": "wav",
        "streaming_mode": False,
    }
    # piper 轻量模型不需要参考音频/参考文本；旧版 GPT-SoVITS 仍需要。
    if ref_audio:
        payload["ref_audio_path"] = ref_audio
        payload["prompt_lang"] = lang
    if prompt_text:
        payload["prompt_text"] = prompt_text
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        tts_url, data=data, headers={"Content-Type": "application/json"}, method="POST"
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        audio = resp.read()
    with open(audio_path, "wb") as f:
        f.write(audio)


def parse_bilingual(reply):
    zh = ""
    en = ""
    try:
        clean = reply.strip()
        clean = re.sub(r"^```(?:json)?\s*", "", clean)
        clean = re.sub(r"\s*```$", "", clean)
        if not clean.startswith("{"):
            m = re.search(r"\{.*\}", clean, re.S)
            if m:
                clean = m.group(0)
        obj = json.loads(clean)
        zh = obj.get("zh") or ""
        en = obj.get("en") or ""
    except Exception:
        zh = reply.strip()
    return zh, en


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input")
    args = parser.parse_args()
    with open(args.input, "r", encoding="utf-8-sig") as f:
        cfg = json.load(f)

    sys_msg = (cfg.get("persona") or "").strip()
    wording = (cfg.get("wordingPrompt") or "").strip()
    user_msg = "提醒时间：%s；提醒内容：%s" % (cfg["time"], cfg["text"])
    messages = []
    if sys_msg:
        messages.append({"role": "system", "content": sys_msg})
    if wording:
        messages.append({"role": "system", "content": wording})
    messages.append({"role": "user", "content": user_msg})
    reply = chat(
        cfg["apiUrl"],
        cfg.get("apiKey") or "",
        cfg.get("model") or "",
        messages,
    )
    zh, en = parse_bilingual(reply)

    audio = ""
    spoken = en or zh
    if spoken:
        try:
            tts(
                cfg["ttsUrl"],
                spoken,
                cfg.get("refAudio") or "",
                cfg.get("promptText") or "",
                cfg["audioPath"],
                text_lang=(cfg.get("ttsLang") or "en"),
            )
            audio = cfg["audioPath"]
        except Exception:
            audio = ""

    result = {"ok": True, "zh": zh, "en": en, "audio": audio}
    with open(cfg["resultPath"], "w", encoding="utf-8") as f:
        json.dump(result, f, ensure_ascii=False)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        result_path = None
        try:
            idx = sys.argv.index("--input") + 1
            with open(sys.argv[idx], "r", encoding="utf-8-sig") as f:
                result_path = json.load(f).get("resultPath")
        except Exception:
            pass
        if result_path:
            try:
                with open(result_path, "w", encoding="utf-8") as f:
                    json.dump({"ok": False, "zh": "", "en": "", "audio": ""}, f, ensure_ascii=False)
            except Exception:
                pass
        print(json.dumps({"ok": False, "error": str(error)}, ensure_ascii=True))
        sys.exit(1)
