#!/usr/bin/env python3
"""リリース工程（教材用・修正版）：許可リストに載ったファイルだけを本番の配信ボリュームへ出す。

1. release/manifest.txt（許可リスト）を読む。絶対パス・`..`・ドットで始まる名前は受け付けない。
2. 公開用ディレクトリ（/src/public）を点検する。許可リストに無いファイル・シンボリックリンク・
   許可リストにあるのに無いファイルが1つでもあれば「RELEASE BLOCKED」と出し、本番には何も書かずに終了コード 1 で止まる。
3. 点検に通ったときだけ、許可リストのファイルを配信ボリューム内の一時ディレクトリ（.release-staging）へ写し、
   許可リストと完全に一致するかを確かめる。写している途中や点検で失敗したら一時ディレクトリを消して止まり、
   公開中の版には手を付けない。
4. 一時ディレクトリの点検に通ったら、公開中の版を .release-previous へ退避し、新しい版を rename で入れ替える。
   入れ替えに失敗したら退避した版を戻す。入れ替えは rename の繰り返しで、完全な原子的置き換えではない。
5. 入れ替えたあとの配信ボリュームが許可リストと完全に一致するかを確かめる。
"""
import os
import pathlib
import shutil
import sys

SRC = pathlib.Path("/src/public")
DST = pathlib.Path("/srv/www")
MANIFEST = pathlib.Path("/release/manifest.txt")
STAGE = DST / ".release-staging"
PREVIOUS = DST / ".release-previous"


def load_manifest() -> set[str]:
    allowed: set[str] = set()
    for raw in MANIFEST.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        p = pathlib.PurePosixPath(line)
        if p.is_absolute() or any(part in ("", ".", "..") or part.startswith(".") for part in p.parts):
            raise ValueError(f"invalid manifest entry: {line!r}")
        allowed.add(p.as_posix())
    if not allowed:
        raise ValueError("manifest is empty")
    return allowed


def scan(root: pathlib.Path) -> tuple[set[str], list[str]]:
    files: set[str] = set()
    problems: list[str] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        base = pathlib.Path(dirpath)
        for name in list(dirnames):
            if (base / name).is_symlink():
                problems.append(f"symlink: {(base / name).relative_to(root).as_posix()}")
        for name in filenames:
            path = base / name
            rel = path.relative_to(root).as_posix()
            if path.is_symlink() or not path.is_file():
                problems.append(f"not a regular file: {rel}")
            else:
                files.add(rel)
    return files, problems


def remove(path: pathlib.Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)


def main() -> int:
    if not SRC.is_dir():
        print(f"RELEASE BLOCKED: source directory not found: {SRC}", file=sys.stderr)
        return 1
    try:
        allowed = load_manifest()
    except (OSError, ValueError) as e:
        print(f"RELEASE BLOCKED: manifest error: {e}", file=sys.stderr)
        return 1

    found, problems = scan(SRC)
    unexpected = sorted(found - allowed)
    missing = sorted(allowed - found)
    if unexpected or missing or problems:
        print("RELEASE BLOCKED: the public directory does not match release/manifest.txt", file=sys.stderr)
        for rel in unexpected:
            print(f"  unexpected (not in allowlist): {rel}", file=sys.stderr)
        for rel in missing:
            print(f"  missing (listed but not found): {rel}", file=sys.stderr)
        for msg in problems:
            print(f"  {msg}", file=sys.stderr)
        print("nothing was published", file=sys.stderr)
        return 1

    DST.mkdir(parents=True, exist_ok=True)
    for leftover in (STAGE, PREVIOUS):
        remove(leftover)

    # 一時ディレクトリへ写して点検する（ここで失敗しても公開中の版はそのまま）
    try:
        for rel in sorted(allowed):
            target = STAGE / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(SRC / rel, target)
            os.chmod(target, 0o644)
        staged, stage_problems = scan(STAGE)
        if staged != allowed or stage_problems:
            raise RuntimeError(f"staged={sorted(staged)} problems={stage_problems}")
    except (OSError, RuntimeError) as e:
        remove(STAGE)
        print(f"RELEASE BLOCKED: staging failed ({e}); nothing was published", file=sys.stderr)
        return 1

    # 公開中の版を退避し、新しい版を rename で入れ替える。失敗したら退避した版を戻す
    PREVIOUS.mkdir()
    moved_out: list[str] = []
    moved_in: list[str] = []
    try:
        for child in sorted(DST.iterdir()):
            if child.name in (STAGE.name, PREVIOUS.name):
                continue
            child.rename(PREVIOUS / child.name)
            moved_out.append(child.name)
        for child in sorted(STAGE.iterdir()):
            child.rename(DST / child.name)
            moved_in.append(child.name)
    except OSError as e:
        for name in moved_in:
            remove(DST / name)
        for name in moved_out:
            (PREVIOUS / name).rename(DST / name)
        remove(STAGE)
        remove(PREVIOUS)
        print(f"RELEASE FAILED: swap failed ({e}); the previous release was restored", file=sys.stderr)
        return 1
    remove(STAGE)
    remove(PREVIOUS)

    published, post_problems = scan(DST)
    if published != allowed or post_problems:
        print(f"RELEASE VERIFY FAILED: published={sorted(published)} problems={post_problems}", file=sys.stderr)
        return 1
    print(f"RELEASED {len(published)} files (allowlist only)")
    return 0

if __name__ == "__main__":
    sys.exit(main())
