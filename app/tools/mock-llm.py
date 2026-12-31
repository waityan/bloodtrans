#!/usr/bin/env python3
"""OpenAI 兼容 mock：/v1 快响应，/slow/v1 延迟 3 秒，/err/v1 返回 401。
用法: python3 mock-llm.py [port]"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(n) or b"{}")
        if self.path.startswith("/slow/"):
            time.sleep(3)
        if self.path.startswith("/err/"):
            data = json.dumps({"error": {"message": "mock invalid api key"}}).encode()
            self.send_response(401)
        else:
            user = body.get("messages", [{}, {}])[-1].get("content", "")
            data = json.dumps({"choices": [{"message": {
                "content": "[mock译文] " + user}}]}).encode()
            self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *a):
        pass

if __name__ == "__main__":
    HTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 18765), H).serve_forever()
