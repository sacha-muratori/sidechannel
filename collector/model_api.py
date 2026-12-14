"""Ask a model that is not Claude: any server that speaks the OpenAI chat completions format.

That covers local models (Ollama, LM Studio, llama.cpp) and most hosted providers.
The model gets text and returns text. It has no tools and no access to Slack.

Standard library only.
"""
import json
import urllib.error
import urllib.request
from urllib.parse import urlparse

LOCAL_HOSTS = ("localhost", "127.0.0.1", "::1")


def check_base_url(url):
    """Return the address without a trailing slash, or raise when it is not safe to use.

    Slack messages are sent to this address. So it must be https, or plain http only when
    the model runs on this computer.
    """
    url = str(url or "").strip().rstrip("/")
    try:
        parsed = urlparse(url)
    except ValueError:
        parsed = None
    host = (parsed.hostname or "").lower() if parsed else ""
    if not parsed or not host or parsed.username or parsed.query or parsed.fragment:
        raise RuntimeError("model_base_url is not a plain address, for example http://localhost:11434/v1")
    if parsed.scheme == "https" or (parsed.scheme == "http" and host in LOCAL_HOSTS):
        return url
    raise RuntimeError("model_base_url must be https, or http on localhost: messages are sent there")


def is_local(url):
    return (urlparse(str(url or "")).hostname or "").lower() in LOCAL_HOSTS


def chat(base_url, model, prompt, key="", timeout=300, opener=urllib.request.urlopen):
    """Send one prompt, return the answer text. Raises RuntimeError with a short reason."""
    url = check_base_url(base_url) + "/chat/completions"
    body = {"model": str(model), "temperature": 0, "messages": [{"role": "user", "content": prompt}],
            "response_format": {"type": "json_object"}}
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    for attempt in (1, 2):
        req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"), headers=headers, method="POST")
        try:
            with opener(req, timeout=timeout) as resp:
                data = json.loads(resp.read().decode("utf-8", "replace"))
            break
        except urllib.error.HTTPError as e:
            # Some servers do not know response_format: ask once more without it.
            if e.code == 400 and attempt == 1 and "response_format" in body:
                del body["response_format"]
                continue
            # The response body can echo the request: never put it in an error or the log.
            raise RuntimeError("the model server answered HTTP %d" % e.code)
        except (urllib.error.URLError, OSError) as e:
            reason = getattr(e, "reason", e)
            raise RuntimeError("cannot reach the model server at %s: %s" % (urlparse(url).netloc, str(reason)[:120]))
        except json.JSONDecodeError:
            raise RuntimeError("the model server did not answer with JSON")
    try:
        text = data["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError):
        raise RuntimeError("the model server answered without a message")
    if not isinstance(text, str) or not text.strip():
        raise RuntimeError("the model returned no text")
    return text
