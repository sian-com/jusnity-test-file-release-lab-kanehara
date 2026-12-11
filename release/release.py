#!/usr/bin/env python3
"""リリース工程（教材用）：開発側の公開用ディレクトリを本番の配信ボリュームへ写す。

main ブランチでは、公開用ディレクトリの中身をまるごと写す。何を公開してよいかの一覧も、
余計なファイルがあったら止める点検もない（テスト用の一時ファイルも一緒に本番へ出る）。
"""
import pathlib
import shutil
import sys

SRC = pathlib.Path("/src/public")
DST = pathlib.Path("/srv/www")


def main() -> int:
    if not SRC.is_dir():
        print(f"ERROR: source directory not found: {SRC}", file=sys.stderr)
        return 1
    DST.mkdir(parents=True, exist_ok=True)
    shutil.copytree(SRC, DST, dirs_exist_ok=True)
    n = sum(1 for p in DST.rglob("*") if p.is_file())
    print(f"RELEASED {n} files to {DST} (copied whole directory)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
