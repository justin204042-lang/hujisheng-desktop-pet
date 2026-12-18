import argparse
import json
import sys
import urllib.error
import urllib.request


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input")
    args = parser.parse_args()
    if args.input:
        with open(args.input, "r", encoding="utf-8-sig") as file:
            request_data = json.load(file)
    else:
        request_data = json.loads(sys.stdin.buffer.read().decode("utf-8-sig"))
    body = {
        "messages": request_data.get("messages", []),
        "temperature": request_data.get("temperature", 0.8),
    }
    model = str(request_data.get("model") or "").strip()
    if model:
        body["model"] = model
    body.update(request_data.get("extraBody") or {})

    headers = {
        "Content-Type": "application/json; charset=utf-8",
        "User-Agent": "DesktopPet/14",
    }
    api_key = str(request_data.get("apiKey") or "").strip()
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    headers.update(request_data.get("extraHeaders") or {})

    payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request(
        str(request_data["apiUrl"]),
        data=payload,
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(
            request,
            timeout=float(request_data.get("timeoutSeconds", 30)),
        ) as response:
            result = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {error.code}: {detail}") from error
    except Exception as error:
        raise RuntimeError(str(error)) from error

    content = ""
    choices = result.get("choices") or []
    if choices:
        message = choices[0].get("message") or {}
        content = message.get("content") or ""
        if isinstance(content, list):
            content = "".join(
                item.get("text", "") if isinstance(item, dict) else str(item)
                for item in content
            )
    elif result.get("output_text"):
        content = result["output_text"]

    if content is None:
        content = ""
    print(json.dumps({"ok": True, "content": str(content)}, ensure_ascii=True))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(
            json.dumps({"ok": False, "error": str(error)}, ensure_ascii=True),
            file=sys.stdout,
        )
        sys.exit(1)
