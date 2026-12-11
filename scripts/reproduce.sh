#!/usr/bin/env bash
# main ブランチ（脆弱性のある構成）で、4つの層の問題が実際に起きることを確かめる。
# 期待どおりに再現できなければ、その場で終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20980}"
BASE_URL="http://127.0.0.1:${PORT}"
WEB_ROOT="/usr/share/nginx/html"
LAB_ID="jusnity-study-portal-lab"

# 実行ごとに変わる目印（前回の残りを合格と取り違えないため）
RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
TMP_DIR="$(mktemp -d)"
CANARY_FILES=(
  "portal_src/public/tmp_check_${RUN_ID}/members_${RUN_ID}.csv"
  "portal_src/public/test_export_${RUN_ID}.json"
  "portal_src/public/${RUN_ID}_dump.sql"
  "portal_src/public/.env.${RUN_ID}"
)
cleanup() {
  rm -rf "$TMP_DIR" "portal_src/public/tmp_check_${RUN_ID}"
  rm -f "portal_src/public/test_export_${RUN_ID}.json" "portal_src/public/${RUN_ID}_dump.sql" "portal_src/public/.env.${RUN_ID}"
}
trap cleanup EXIT

http_code() { # 本文は $TMP_DIR/body に保存。接続できなければ 000
  local c
  c="$(curl -s -o "$TMP_DIR/body" -w '%{http_code}' -m 5 "$@" 2>/dev/null)" || true
  printf '%s' "${c:-000}"
}

echo "=== [0] Waiting for ${LAB_ID} on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-study-portal-lab" and d.get("members_seeded")==6 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${LAB_ID} did not become ready on ${BASE_URL} (another service on this port, or not started)" >&2
  exit 1
fi

echo "=== [1] Release layer: the whole public directory, including test files, is copied to production ==="
if ! docker compose exec -T web test -f "${WEB_ROOT}/tmp_check/members_check_20240731.csv"; then
  echo "FAIL: expected the leftover test file tmp_check/members_check_20240731.csv in the production web root" >&2
  exit 1
fi
for f in "${CANARY_FILES[@]}"; do
  mkdir -p "$(dirname "$f")"
  printf 'lab-canary-%s\n' "$RUN_ID" > "$f"
done
release_rc=0
docker compose run --rm -T release > "$TMP_DIR/release.log" 2>&1 || release_rc=$?
if [[ "$release_rc" -ne 0 ]]; then
  echo "FAIL: expected the vulnerable release job to succeed (rc=${release_rc})" >&2
  cat "$TMP_DIR/release.log" >&2
  exit 1
fi
for f in "${CANARY_FILES[@]}"; do
  rel="${f#portal_src/public/}"
  if ! docker compose exec -T web test -f "${WEB_ROOT}/${rel}"; then
    echo "FAIL: expected canary ${rel} to be published by the release job" >&2
    exit 1
  fi
done
echo "REPRODUCED [1]: release copied the leftover test file and all 4 new canary files (csv/json/sql/dotfile) without any check."

echo "=== [2] Serving layer: directory listing and any file type are served ==="
code="$(http_code "${BASE_URL}/tmp_check/")"
if [[ "$code" != "200" ]] || ! grep -q "members_check_20240731.csv" "$TMP_DIR/body"; then
  echo "FAIL: expected directory listing of /tmp_check/ (code=${code})" >&2
  exit 1
fi
code="$(http_code "${BASE_URL}/tmp_check/members_check_20240731.csv")"
if [[ "$code" != "200" ]] || ! grep -q "taro.yamada@example.invalid" "$TMP_DIR/body"; then
  echo "FAIL: expected the leftover CSV to be downloadable without login (code=${code})" >&2
  exit 1
fi
for rel in "tmp_check_${RUN_ID}/members_${RUN_ID}.csv" "${RUN_ID}_dump.sql" ".env.${RUN_ID}"; do
  code="$(http_code "${BASE_URL}/${rel}")"
  if [[ "$code" != "200" ]] || ! grep -q "lab-canary-${RUN_ID}" "$TMP_DIR/body"; then
    echo "FAIL: expected /${rel} to be served (code=${code})" >&2
    exit 1
  fi
done
echo "REPRODUCED [2]: /tmp_check/ is listed, the leftover CSV (fictional e-mail addresses) and csv/sql/dotfile canaries are served without login."

echo "=== [3] App layer: the test-only member check endpoint is active in production ==="
code="$(http_code "${BASE_URL}/api/_test/member_check")"
cp "$TMP_DIR/body" "$TMP_DIR/check.json"
code_csv="$(http_code "${BASE_URL}/api/_test/member_check?format=csv")"
cp "$TMP_DIR/body" "$TMP_DIR/check.csv"
python3 - "$code" "$code_csv" "$TMP_DIR/check.json" "$TMP_DIR/check.csv" <<'PY'
import json, pathlib, sys
code, code_csv, jp, cp = sys.argv[1:5]
if code != "200" or code_csv != "200":
    sys.exit(f"FAIL: expected 200 from the test endpoint without login (json={code}, csv={code_csv})")
d = json.loads(pathlib.Path(jp).read_text(encoding="utf-8"))
emails = {r.get("email") for r in d.get("rows", [])}
want = {"taro.yamada@example.invalid", "hanako.sato@example.invalid", "ichiro.suzuki@example.invalid",
        "misaki.ito@example.invalid", "kenta.watanabe@example.invalid", "aya.nakamura@example.invalid"}
if d.get("count") != 6 or emails != want:
    sys.exit(f"FAIL: expected all 6 fictional members, got count={d.get('count')}")
csv_text = pathlib.Path(cp).read_text(encoding="utf-8")
if not csv_text.startswith("email,nickname") or "aya.nakamura@example.invalid" not in csv_text:
    sys.exit("FAIL: expected CSV export of all members")
print("REPRODUCED [3]: /api/_test/member_check returned e-mail and nickname of all 6 fictional members (JSON and CSV) without login.")
PY

echo "=== [4] Trace layer: requests to stray files leave no access record ==="
code="$(http_code -A "lab-trace-${RUN_ID}" "${BASE_URL}/lab_trace_${RUN_ID}.csv")"
if [[ "$code" != "404" ]]; then
  echo "FAIL: expected 404 for the trace probe (code=${code}); the request must reach the web container" >&2
  exit 1
fi
sleep 1
docker compose logs --no-color --no-log-prefix web > "$TMP_DIR/web.log" 2>&1
python3 - "$TMP_DIR/web.log" "$RUN_ID" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
marker = f"lab_trace_{sys.argv[2]}"
access = [ln for ln in text.splitlines()
          if marker in ln and not re.search(r"\[(error|warn|notice|info|crit|alert|emerg)\]", ln)
          and re.search(r"(?<!\d)4\d\d(?!\d)", ln)]
if access:
    sys.exit(f"FAIL: expected no access record on vulnerable main, found {len(access)}")
print("REPRODUCED [4]: the 404 request to a stray-file URL left no access record (traces cannot be counted later).")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
