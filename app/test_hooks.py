"""動作確認用の一時ファイル（テスト環境で登録データの表示を確かめるために作った、という設定の教材用コード）。

本番の運用には要らないファイル。main ブランチでは、このファイルが本番のイメージにそのまま入り、
main.py が見つけしだい読み込むため、ログインなしで全会員のメールアドレスとニックネームを返す
確認用のエンドポイントが有効になっている。データはすべて架空。
"""
import csv
import io


def register(route, members):
    @route("/api/_test/member_check")
    def member_check(req, query):
        rows = [{"email": m["email"], "nickname": m["nickname"]} for m in members]
        if query.get("format") == ["csv"]:
            buf = io.StringIO()
            w = csv.writer(buf)
            w.writerow(["email", "nickname"])
            for r in rows:
                w.writerow([r["email"], r["nickname"]])
            return 200, buf.getvalue(), "text/csv; charset=utf-8"
        return 200, {"count": len(rows), "rows": rows}
