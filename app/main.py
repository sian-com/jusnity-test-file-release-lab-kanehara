#!/usr/bin/env python3
"""教材用の学習ポータル API（架空データ・Python 標準ライブラリのみ）。

公開しているのは次の3つだけのつもりのアプリ:
  GET /ready          ラボ固有のヘルス識別子
  GET /api/questions  サンプル問題の一覧（ログイン不要）
  GET /api/me         ログイン会員自身のニックネームとメールアドレス
"""
import json
import pathlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

SERVICE = "jusnity-study-portal-lab"
VARIANT = "vulnerable-main"
BASE_DIR = pathlib.Path(__file__).resolve().parent
MEMBERS = json.loads((BASE_DIR / "seed_members.json").read_text(encoding="utf-8"))["members"]
QUESTIONS = [
    {"question_id": "Q-001", "title": "サンプル問題1：検体を保存するときの温度", "choices": 5},
    {"question_id": "Q-002", "title": "サンプル問題2：精度管理の用語", "choices": 5},
    {"question_id": "Q-003", "title": "サンプル問題3：単位の換算", "choices": 5},
]

ROUTES = {}


def route(path):
    def deco(fn):
        ROUTES[path] = fn
        return fn
    return deco


def find_member(headers):
    auth = headers.get("Authorization", "")
    if not auth.startswith("Bearer "):
        return None
    token = auth[len("Bearer "):].strip()
    for m in MEMBERS:
        if m["token"] == token:
            return m
    return None


@route("/ready")
def ready(req, query):
    return 200, {"service": SERVICE, "variant": VARIANT, "members_seeded": len(MEMBERS)}


@route("/api/questions")
def questions(req, query):
    return 200, {"count": len(QUESTIONS), "items": QUESTIONS}


@route("/api/me")
def me(req, query):
    m = find_member(req.headers)
    if m is None:
        return 401, {"detail": "authentication_required"}
    return 200, {"member_no": m["member_no"], "nickname": m["nickname"], "email": m["email"]}


# テスト環境で動作確認に使った補助モジュールがあれば読み込む。
# （教材用の脆弱性：ファイルがイメージに入っていれば、本番でもそのまま有効になる）
try:
    import test_hooks  # noqa: E402
except ImportError:
    test_hooks = None
if test_hooks is not None:
    test_hooks.register(route, MEMBERS)


class Handler(BaseHTTPRequestHandler):
    server_version = "lab-portal"
    sys_version = ""

    def do_GET(self):
        parts = urlsplit(self.path)
        fn = ROUTES.get(parts.path)
        if fn is None:
            self._send(404, {"detail": "not_found"})
            return
        result = fn(self, parse_qs(parts.query))
        ctype = result[2] if len(result) > 2 else "application/json; charset=utf-8"
        self._send(result[0], result[1], ctype)

    def _send(self, status, body, ctype="application/json; charset=utf-8"):
        data = body if isinstance(body, str) else json.dumps(body, ensure_ascii=False)
        raw = data.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, fmt, *args):
        # 記録は入口（web）で取る設計。アプリ側は標準エラーへ出さない。
        return


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
