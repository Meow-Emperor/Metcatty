#!/usr/bin/env python3
# Metcatty — GPL-3.0-or-later.
# Fake OpenAI-compatible endpoint for Catty Agent checks. Standard library only.
#
#   python3 scripts/ai-fake-endpoint.py --port 0 --log-dir /tmp/metcatty-ai-e2e-XXXX
#
# Prints "PORT <n>" once listening. The scenario is the first path segment:
#   http://127.0.0.1:<port>/<scenario>/v1/chat/completions
#
# Scenarios (docs/ai/diagnosis.md §4, docs/ai/netcatty-catty-spec.md §11.2):
#   ok        standard tool call, then a final answer after the tool result
#   lenient   same flow, but tool_calls lack type/id, arguments is an object,
#             content is a part array and role is missing
#   error200  HTTP 200 with {"error": {...}}
#   html      HTTP 200 with an HTML page
#   deepseek  thinking mode: every assistant message with tool_calls must carry
#             reasoning_content when tools are sent, otherwise HTTP 400
#   notools   HTTP 400 "does not support tools" whenever tools are present
#   empty     content null, no tool calls, finish_reason "length"
#   twocalls  two tool calls in one reply; every tool_call must have a result
#   slow      waits 5 s before answering (cancellation)
#   nostream  ignores "stream": true and answers with plain JSON (fallback path)
#   midstream streams some text, then an error frame (error after output)
#   ratelimit every other request is HTTP 429 with Retry-After: 0 (retry path)
#   long      streams a ~5 000-token answer over ~5 s (stream throttle check)
#   dropstream two deltas, then the connection dies mid-body (connection lost after output)
# Any other request with "stream": true gets the same reply as SSE chunks.
import argparse
import json
import os
import socket
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG_PATH = None
RATE_LIMIT_HITS = [0]


def log(entry):
    if not LOG_PATH:
        return
    with open(LOG_PATH, "a", encoding="utf-8") as f:
        f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def tool_call(call_id, command, *, lenient=False):
    if lenient:
        return {"function": {"name": "run_command", "arguments": {"command": command}}}
    return {
        "id": call_id,
        "type": "function",
        "function": {"name": "run_command", "arguments": json.dumps({"command": command})},
    }


def history_problem(messages):
    """Returns an error text when tool_call/tool pairs are broken (OpenAI rejects these)."""
    open_ids = []
    for i, m in enumerate(messages):
        role = m.get("role")
        if role == "assistant":
            if open_ids:
                return f"assistant message at index {i} follows unanswered tool_calls {open_ids}"
            open_ids = [c.get("id") for c in (m.get("tool_calls") or [])]
            if m.get("content", "missing") is None and not open_ids:
                return f"assistant message at index {i} has content null without tool_calls"
        elif role == "tool":
            tid = m.get("tool_call_id")
            if tid not in open_ids:
                return f"tool message at index {i} has no matching tool_call ({tid})"
            open_ids.remove(tid)
        else:
            if open_ids:
                return f"{role} message at index {i} follows unanswered tool_calls {open_ids}"
    return None


def reply_for(scenario, body):
    """Returns (status, payload-dict | str, content_type)."""
    messages = body.get("messages") or []
    has_tools = bool(body.get("tools"))
    last_role = messages[-1].get("role") if messages else None

    problem = history_problem(messages)
    if problem:
        return 400, {"error": {"message": "Invalid messages: " + problem, "type": "invalid_request_error"}}, None

    def answer(message, finish="stop"):
        return 200, {
            "id": "chatcmpl-fake",
            "object": "chat.completion",
            "model": body.get("model", "fake"),
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
        }, None

    if scenario == "error200":
        return 200, {"error": {"message": "You exceeded your current quota.", "type": "insufficient_quota"}}, None
    if scenario == "html":
        return 200, "<html><body><h1>502 Bad Gateway</h1></body></html>", "text/html"
    if scenario == "notools":
        if has_tools:
            return 400, {"error": {"message": "registry.ollama.ai/library/gemma2:latest does not support tools"}}, None
        return answer({"role": "assistant", "content": "Plain answer without tools."})
    if scenario == "empty":
        return answer({"role": "assistant", "content": None}, finish="length")
    if scenario == "slow":
        time.sleep(5)
        return answer({"role": "assistant", "content": "Finally."})
    if scenario == "deepseek":
        if has_tools:
            for i, m in enumerate(messages):
                if m.get("role") == "assistant" and m.get("tool_calls") and not m.get("reasoning_content"):
                    return 400, {"error": {
                        "message": f"Missing `reasoning_content` field in the assistant message at message index {i}.",
                        "type": "invalid_request_error"}}, None
        tool_turns = sum(1 for m in messages if m.get("role") == "tool")
        if last_role == "tool" and tool_turns >= 2:
            return answer({"role": "assistant", "content": "Disk is fine.", "reasoning_content": "Both results look OK."})
        return answer({
            "role": "assistant", "content": "",
            "reasoning_content": f"Step {tool_turns + 1}: need more data.",
            "tool_calls": [tool_call(f"call_ds{tool_turns + 1}", "df -h")],
        }, finish="tool_calls")
    if scenario == "twocalls":
        if last_role == "tool":
            return answer({"role": "assistant", "content": "Both done."})
        return answer({"role": "assistant", "content": None,
                       "tool_calls": [tool_call("call_A", "uptime"), tool_call("call_B", "du -sh /var")]},
                      finish="tool_calls")
    lenient = scenario == "lenient"
    if last_role == "tool":
        if lenient:
            return answer({"content": [{"type": "text", "text": "All "}, {"type": "text", "text": "good."}]})
        return answer({"role": "assistant", "content": "All good."})
    return answer({"role": "assistant", "content": None,
                   "tool_calls": [tool_call("call_1", "uptime", lenient=lenient)]}, finish="tool_calls")


def sse_chunks(payload):
    """Splits a non-streaming chat.completion into Chat Completions SSE chunks."""
    choice = payload["choices"][0]
    msg = choice["message"]
    base = {"id": payload["id"], "object": "chat.completion.chunk", "model": payload["model"]}

    def chunk(delta, finish=None):
        return dict(base, choices=[{"index": 0, "delta": delta, "finish_reason": finish}])

    yield chunk({"role": "assistant"})
    if msg.get("reasoning_content"):
        yield chunk({"reasoning_content": msg["reasoning_content"]})
    content = msg.get("content")
    if isinstance(content, str) and content:
        for i in range(0, len(content), 4):
            yield chunk({"content": content[i:i + 4]})
    elif isinstance(content, list) and content:
        yield chunk({"content": content})  # lenient gateways stream part arrays as-is
    for idx, call in enumerate(msg.get("tool_calls") or []):
        args = call["function"].get("arguments", "")
        if not isinstance(args, str):
            args = json.dumps(args)
        yield chunk({"tool_calls": [{"index": idx, "id": call.get("id"), "type": "function",
                                     "function": {"name": call["function"]["name"], "arguments": ""}}]})
        for i in range(0, len(args), 8):
            yield chunk({"tool_calls": [{"index": idx, "function": {"arguments": args[i:i + 8]}}]})
    yield chunk({}, finish=choice.get("finish_reason") or "stop")
    yield dict(base, choices=[], usage=payload.get("usage"))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep stdout clean
        pass

    def send_body(self, status, data, content_type):
        raw = data.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        parts = [p for p in self.path.split("/") if p]
        if parts and parts[-1] == "models":
            self.send_body(200, json.dumps({"object": "list", "data": [{"id": "fake-model", "object": "model"}]}),
                           "application/json")
        else:
            self.send_body(404, json.dumps({"error": {"message": "404 page not found: " + self.path}}),
                           "application/json")

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length)
        parts = [p for p in self.path.split("/") if p]
        try:
            body = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            body = {}
        log({"path": self.path, "body": body})
        if len(parts) < 3 or parts[-2:] != ["chat", "completions"]:
            self.send_body(404, json.dumps({"error": {"message": "404 page not found: " + self.path}}),
                           "application/json")
            return
        status, payload, content_type = reply_for(parts[0], body)
        scenario = parts[0]
        if scenario == "ratelimit":
            RATE_LIMIT_HITS[0] += 1
            if RATE_LIMIT_HITS[0] % 2 == 1:  # every other request: 429 with Retry-After
                raw = json.dumps({"error": {"message": "Rate limit reached", "type": "rate_limit"}}).encode()
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.send_header("Retry-After", "0")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
        if scenario == "long" and body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for i in range(5000):
                c = {"id": "x", "choices": [{"index": 0, "delta": {"content": "tok%d " % (i % 10)}, "finish_reason": None}]}
                self.wfile.write(("data: " + json.dumps(c) + "\n\n").encode())
                if i % 5 == 0:
                    self.wfile.flush()
                    time.sleep(0.005)
            end = {"id": "x", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}
            self.wfile.write(("data: " + json.dumps(end) + "\n\ndata: [DONE]\n\n").encode())
            self.wfile.flush()
            self.close_connection = True
            return
        if scenario == "midstream" and body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for piece in ["Partial ", "answer"]:
                c = {"id": "x", "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]}
                self.wfile.write(("data: " + json.dumps(c) + "\n\n").encode())
            self.wfile.write(b'data: {"error":{"message":"upstream connection reset","type":"server_error"}}\n\n')
            self.wfile.flush()
            self.close_connection = True
            return
        if scenario == "dropstream" and body.get("stream"):
            # Connection dies mid-body (declared length never arrives): the
            # client sees NSURLErrorNetworkConnectionLost after the first deltas.
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", "1000000")
            self.end_headers()
            for piece in ["Partial ", "answer"]:
                c = {"id": "x", "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]}
                self.wfile.write(("data: " + json.dumps(c) + "\n\n").encode())
            self.wfile.flush()
            time.sleep(0.2)
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        if isinstance(payload, str):
            self.send_body(status, payload, content_type or "text/plain")
            return
        if status == 200 and body.get("stream") and "choices" in payload and scenario != "nostream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            for c in sse_chunks(payload):
                self.wfile.write(("data: " + json.dumps(c) + "\n\n").encode("utf-8"))
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
            return
        self.send_body(status, json.dumps(payload), "application/json")


def main():
    global LOG_PATH
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--log-dir", default=None)
    args = parser.parse_args()
    if args.log_dir:
        os.makedirs(args.log_dir, exist_ok=True)
        LOG_PATH = os.path.join(args.log_dir, "requests.jsonl")
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"PORT {server.server_address[1]}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
