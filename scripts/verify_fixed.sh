#!/usr/bin/env bash
# solution ブランチ（多層修正済み）で、4つの層の修正を1層ずつ別々に確かめる。
# どれか1層の修正を戻すと、その層の検査が終了コード 1 で落ちる。正常系が壊れていないことも確かめる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20980}"
BASE_URL="http://127.0.0.1:${PORT}"
WEB_ROOT="/usr/share/nginx/html"
LAB_ID="jusnity-study-portal-lab"
HELPER_IMAGE="nginx:1.27-alpine"

# 実行ごとに変わる目印（前回の残りを合格と取り違えないため）
RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
TMP_DIR="$(mktemp -d)"
WEB_CID=""
CANARY_FILES=(
  "portal_src/public/tmp_check_${RUN_ID}/members_${RUN_ID}.csv"
  "portal_src/public/test_export_${RUN_ID}.json"
  "portal_src/public/${RUN_ID}_dump.sql"
  "portal_src/public/.env.${RUN_ID}"
)
remove_canaries() {
  rm -rf "portal_src/public/tmp_check_${RUN_ID}"
  rm -f "portal_src/public/test_export_${RUN_ID}.json" "portal_src/public/${RUN_ID}_dump.sql" "portal_src/public/.env.${RUN_ID}"
}
# 配信ディレクトリのマウント元（名前付きボリュームかバインド元）を、web の外から読み書きできる形で返す
root_mount_spec() {
  docker inspect -f '{{json .Mounts}}' "$WEB_CID" | python3 -c '
import json, sys
root = sys.argv[1]
best = None
for m in json.load(sys.stdin):
    dest = m.get("Destination", "").rstrip("/")
    if root == dest or root.startswith(dest + "/"):
        if best is None or len(dest) > len(best["Destination"].rstrip("/")):
            best = m
if best is None:
    sys.exit(1)
src = best.get("Name") if best.get("Type") == "volume" else best.get("Source")
print(str(src) + ":" + best["Destination"])
' "$WEB_ROOT"
}
remove_probes() {
  local spec
  if [[ -n "$WEB_CID" ]] && spec="$(root_mount_spec)"; then
    docker run --rm --network none -v "$spec" --entrypoint sh "$HELPER_IMAGE" \
      -c 'rm -rf "$1/lab_probe_$2" "$1/tmp_$2.bak" "$1/.env.$2"' sh "$WEB_ROOT" "$RUN_ID" >/dev/null 2>&1 || true
  fi
}
cleanup() {
  remove_canaries
  remove_probes
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

http_code() { # 本文は $TMP_DIR/body に保存。接続できなければ 000
  local c
  c="$(curl -s -o "$TMP_DIR/body" -w '%{http_code}' -m 5 "$@" 2>/dev/null)" || true
  printf '%s' "${c:-000}"
}

body_has() { grep -q -F -- "$1" "$TMP_DIR/body"; }

# ディレクトリ一覧らしい本文か（ファイル名へのリンクがある）。本文に app.js という語があるだけでは一覧と見なさない
body_is_listing() { grep -q -E 'href="[^"]*(app\.js|style\.css|members_|\.csv|\.sql)' "$TMP_DIR/body"; }

# nginx が返した 404 か（アプリの JSON 応答 {"detail": ...} が届いていない）
body_from_app() { grep -q -E '"detail"|not_found' "$TMP_DIR/body"; }

header_code() { # 応答ヘッダーを $TMP_DIR/headers に保存
  local c
  c="$(curl -s -D "$TMP_DIR/headers" -o "$TMP_DIR/body" -w '%{http_code}' -m 5 "$@" 2>/dev/null)" || true
  printf '%s' "${c:-000}"
}

web_files() {
  docker compose exec -T web find "$WEB_ROOT" -mindepth 1 \( -type f -o -type l \) | sed "s#^${WEB_ROOT}/##" | LC_ALL=C sort
}

expected_files() {
  grep -v -E '^[[:space:]]*(#|$)' release/manifest.txt | sed 's/[[:space:]]*$//' | LC_ALL=C sort
}

echo "=== [0] Waiting for ${LAB_ID} (hardened-solution) on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-study-portal-lab" and d.get("variant")=="hardened-solution" and d.get("members_seeded")==6 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || { echo "ERROR: ${LAB_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2; exit 1; }
WEB_CID="$(docker compose exec -T web hostname | tr -d '\r\n')"
[[ -n "$WEB_CID" ]] || fail "could not resolve the web container"

echo "=== [1] Layer 1 (release): allowlist publishing and pre-release check that blocks stray files ==="
[[ -f release/manifest.txt ]] || fail "release/manifest.txt not found"
[[ ! -e portal_src/public/tmp_check ]] || fail "test files still live under portal_src/public/tmp_check"
if [[ "$(web_files)" != "$(expected_files)" ]]; then
  echo "web root:" >&2; web_files >&2
  fail "web root does not exactly match release/manifest.txt after startup"
fi

for f in "${CANARY_FILES[@]}"; do
  mkdir -p "$(dirname "$f")"
  printf 'lab-canary-%s\n' "$RUN_ID" > "$f"
done
release_rc=0
docker compose run --rm -T release > "$TMP_DIR/release_blocked.log" 2>&1 || release_rc=$?
[[ "$release_rc" -eq 1 ]] || { cat "$TMP_DIR/release_blocked.log" >&2; fail "expected the release to be blocked with rc=1 when stray files exist (rc=${release_rc})"; }
grep -q "RELEASE BLOCKED" "$TMP_DIR/release_blocked.log" || fail "release output does not say RELEASE BLOCKED"
for f in "${CANARY_FILES[@]}"; do
  rel="${f#portal_src/public/}"
  grep -q -F "unexpected (not in allowlist): ${rel}" "$TMP_DIR/release_blocked.log" || fail "release did not report stray file ${rel}"
done
leaked="$(docker compose exec -T web find / \( -path /proc -o -path /sys -o -path /dev \) -prune -o -name "*${RUN_ID}*" -print)" || fail "could not search the web container for canaries"
[[ -z "$leaked" ]] || fail "stray canary files reached the web container: ${leaked}"
code="$(http_code "${BASE_URL}/")"
[[ "$code" == "200" ]] && body_has "$LAB_ID" || fail "the site must keep serving the previous release after a blocked release (code=${code})"

remove_canaries
release_rc=0
docker compose run --rm -T release > "$TMP_DIR/release_ok.log" 2>&1 || release_rc=$?
[[ "$release_rc" -eq 0 ]] || { cat "$TMP_DIR/release_ok.log" >&2; fail "a clean release must succeed (rc=${release_rc})"; }
grep -q "RELEASED 3 files (allowlist only)" "$TMP_DIR/release_ok.log" || fail "unexpected clean release output"
[[ "$(web_files)" == "$(expected_files)" ]] || fail "web root does not match the allowlist after a clean release"
echo "PASS [1]: 4 stray canaries (csv/json/sql/dotfile) blocked with rc=1 and nothing published; clean release publishes exactly the 3 allowlisted files."

echo "=== [2] Layer 2 (serving): read-only web root, no listing, no symlinks, nosniff, only public file types and the 2 public APIs are served ==="
ro_rc=0
docker compose exec -T -u 0 web sh -c "touch ${WEB_ROOT}/.rw_probe_${RUN_ID}" > "$TMP_DIR/ro.log" 2>&1 || ro_rc=$?
[[ "$ro_rc" -ne 0 ]] && grep -q -i "read-only file system" "$TMP_DIR/ro.log" || fail "web root must be mounted read-only in the web container (rc=${ro_rc}: $(cat "$TMP_DIR/ro.log"))"

ROOT_SPEC="$(root_mount_spec)" || fail "could not find the mount that holds the web root"
docker run --rm --network none -v "$ROOT_SPEC" --entrypoint sh "$HELPER_IMAGE" -c '
  set -e
  root="$1"; r="$2"
  mkdir -p "$root/lab_probe_$r"
  for f in "lab_probe_$r/members_$r.csv" "lab_probe_$r/$r.sql" "lab_probe_$r/.env" "lab_probe_$r/debug_$r.log" "lab_probe_$r/secret_$r.txt" "tmp_$r.bak" ".env.$r"; do
    printf "lab-probe-%s\n" "$r" > "$root/$f"
  done
  ln -s "secret_$r.txt" "$root/lab_probe_$r/link_$r.html"' sh "$WEB_ROOT" "$RUN_ID" || fail "could not place probe files into the web root"
docker compose exec -T web test -f "${WEB_ROOT}/lab_probe_${RUN_ID}/members_${RUN_ID}.csv" || fail "probe files are not visible from the web container"

for rel in "lab_probe_${RUN_ID}/members_${RUN_ID}.csv" "lab_probe_${RUN_ID}/${RUN_ID}.sql" "lab_probe_${RUN_ID}/.env" \
           "lab_probe_${RUN_ID}/debug_${RUN_ID}.log" "tmp_${RUN_ID}.bak" ".env.${RUN_ID}" "lab_probe_${RUN_ID}/" \
           "assets/" "tmp_check/members_check_20240731.csv" "api/_test/member_check" "api/_test/member_check?format=csv"; do
  code="$(http_code "${BASE_URL}/${rel}")"
  [[ "$code" == "404" ]] || fail "expected 404 for /${rel}, got ${code}"
  if body_has "lab-probe-${RUN_ID}" || body_has "members_${RUN_ID}" || body_is_listing || body_has "@example.invalid"; then
    fail "response for /${rel} leaked a file name or content"
  fi
done

# シンボリックリンク（.html の名前で、公開しない別ファイルを指す）をたどらない
code="$(http_code "${BASE_URL}/lab_probe_${RUN_ID}/link_${RUN_ID}.html")"
[[ "$code" == "403" || "$code" == "404" ]] || fail "a symlink in the web root must not be followed (code=${code})"
body_has "lab-probe-${RUN_ID}" && fail "a symlink in the web root was followed and leaked its target"

# /api/ は入口（nginx）で許可リストに絞る。アプリまで届いた 404（JSON の {"detail": ...}）ではないこと
for rel in "api/_test/member_check" "api/_test/member_check?format=csv" "api/zzz_${RUN_ID}" "api/questions/../_test/member_check"; do
  code="$(http_code --path-as-is "${BASE_URL}/${rel}")"
  [[ "$code" == "404" ]] || fail "expected 404 for /${rel}, got ${code}"
  body_from_app && fail "/${rel} reached the app; non-public /api/ paths must be stopped at the gateway"
done

# 一覧表示が設定に残っていない（この構成では一覧が出る経路自体がないため、設定で確かめる）
docker compose exec -T web nginx -T > "$TMP_DIR/nginx_T.txt" 2>&1 || fail "nginx -T failed in the web container"
grep -q -E '^[[:space:]]*autoindex[[:space:]]+on' "$TMP_DIR/nginx_T.txt" && fail "autoindex on is still configured"

# 応答の種類を推測させない（nosniff）。通常ページ・JS・404 のどれにも付く
for rel in "" "assets/app.js" "lab_probe_${RUN_ID}/members_${RUN_ID}.csv"; do
  code="$(header_code "${BASE_URL}/${rel}")"
  grep -q -i -E '^X-Content-Type-Options:[[:space:]]*nosniff' "$TMP_DIR/headers" || fail "X-Content-Type-Options: nosniff is missing on /${rel} (code=${code})"
done

code="$(http_code "${BASE_URL}/")";               [[ "$code" == "200" ]] && body_has "$LAB_ID" || fail "/ must return the portal page (code=${code})"
code="$(http_code "${BASE_URL}/index.html")";     [[ "$code" == "200" ]] && body_has "$LAB_ID" || fail "/index.html must be served (code=${code})"
code="$(http_code "${BASE_URL}/assets/app.js")";  [[ "$code" == "200" ]] && body_has "/api/questions" || fail "/assets/app.js must be served (code=${code})"
code="$(http_code "${BASE_URL}/assets/style.css")"; [[ "$code" == "200" ]] || fail "/assets/style.css must be served (code=${code})"
code="$(http_code "${BASE_URL}/api/questions")";  [[ "$code" == "200" ]] && body_has '"count": 3' || fail "/api/questions must work (code=${code})"
code="$(http_code -H "Authorization: Bearer tok_member_yamada" "${BASE_URL}/api/me")"
[[ "$code" == "200" ]] && body_has "taro.yamada@example.invalid" || fail "/api/me must work for a logged-in member (code=${code})"
body_has "hanako.sato@example.invalid" && fail "/api/me returned another member's data"
code="$(http_code "${BASE_URL}/api/me")";         [[ "$code" == "401" ]] || fail "/api/me without login must be 401 (code=${code})"
remove_probes
echo "PASS [2]: web root is read-only; 11 stray paths (csv/sql/dotfiles/log/bak/listing/test API) return 404 without leaking; symlinks are not followed; non-public /api/ paths stop at nginx; nosniff is set; public pages and APIs still work."

echo "=== [3] Layer 3 (app): no test module in the image and no test endpoint even from inside the app container ==="
docker compose exec -T app python3 - <<'PY' || fail "app layer check failed"
import errno, importlib.util, json, os, sys, urllib.error, urllib.request

files = sorted(os.listdir("/app"))
if files != ["main.py", "seed_members.json"]:
    sys.exit(f"FAIL: unexpected files in the app image: {files}")
if importlib.util.find_spec("test_hooks") is not None:
    sys.exit("FAIL: test_hooks is importable in the production image")
with open("/app/seed_members.json", encoding="utf-8") as fh:
    keys = {k for m in json.load(fh)["members"] for k in m}
if keys != {"member_no", "token", "nickname", "email"}:
    sys.exit(f"FAIL: the image holds member columns the API does not use: {sorted(keys)}")
with open("/proc/1/status", encoding="utf-8") as fh:
    status = dict(ln.split(":", 1) for ln in fh.read().splitlines() if ":" in ln)
uid = status["Uid"].split()[0]
if uid == "0":
    sys.exit("FAIL: app PID 1 runs as root")
if int(status["CapBnd"].strip(), 16) != 0:
    sys.exit(f"FAIL: app keeps Linux capabilities (CapBnd={status['CapBnd'].strip()})")
if status.get("NoNewPrivs", "").strip() != "1":
    sys.exit("FAIL: app may gain new privileges (no-new-privileges is not set)")
try:
    with open("/tmp/.rw_probe", "w", encoding="utf-8") as fh:
        fh.write("x")
    sys.exit("FAIL: the app container file system is writable")
except OSError as e:
    if e.errno != errno.EROFS:
        sys.exit(f"FAIL: unexpected error when writing in the app container: {e}")
with open("/proc/net/route", encoding="utf-8") as fh:
    routes = [ln.split() for ln in fh.read().splitlines()[1:] if ln.strip()]
if any(r[1] == "00000000" for r in routes):
    sys.exit("FAIL: the app container has a default route (it can reach outside networks)")

def get(path, token=None):
    req = urllib.request.Request("http://127.0.0.1:8000" + path)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")

for path in ("/api/_test/member_check", "/api/_test/member_check?format=csv"):
    st, body = get(path)
    if st != 404 or "@example.invalid" in body:
        sys.exit(f"FAIL: {path} from inside the app returned {st}")
st, body = get("/api/me", "tok_member_suzuki")
if st != 200 or json.loads(body).get("email") != "ichiro.suzuki@example.invalid":
    sys.exit(f"FAIL: /api/me inside the app returned {st}")
st, body = get("/ready")
if st != 200 or json.loads(body).get("variant") != "hardened-solution":
    sys.exit("FAIL: /ready inside the app is wrong")
print(f"PASS [3]: image contains only {files} with 4 member columns; test endpoint is 404 from inside the app; PID 1 uid={uid}, no capabilities, no-new-privileges, read-only file system, no default route; /api/me still works.")
PY

echo "=== [4] Layer 4 (trace): every request is recorded with time, client, method, path and status, without tokens or query strings ==="
c1="$(http_code -A "lab-trace-${RUN_ID}-ng" "${BASE_URL}/lab_trace_${RUN_ID}.csv")"
c2="$(http_code -A "lab-trace-${RUN_ID}-ok" "${BASE_URL}/")"
c3="$(http_code -A "lab-trace-${RUN_ID}-me" -H "Authorization: Bearer tok_member_sato" "${BASE_URL}/api/me?lookup=taro.yamada%40example.invalid")"
c4="$(http_code -A "lab-trace-${RUN_ID}-hook" "${BASE_URL}/api/_test/member_check")"
[[ "$c1/$c2/$c3/$c4" == "404/200/200/404" ]] || fail "unexpected status codes for trace probes: ${c1}/${c2}/${c3}/${c4}"
sleep 1
docker compose logs --no-color --no-log-prefix web > "$TMP_DIR/web.log" 2>&1
python3 - "$TMP_DIR/web.log" "$RUN_ID" <<'PY'
import json, pathlib, sys

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
run_id = sys.argv[2]
records = []
for ln in text.splitlines():
    ln = ln.strip()
    if ln.startswith("{"):
        try:
            records.append(json.loads(ln))
        except json.JSONDecodeError:
            pass

def find(ua):
    hits = [r for r in records if r.get("user_agent") == ua]
    if len(hits) != 1:
        sys.exit(f"FAIL: expected exactly 1 access record for {ua}, found {len(hits)}")
    r = hits[0]
    for key in ("time", "remote_addr", "method", "uri", "status"):
        if r.get(key) in (None, ""):
            sys.exit(f"FAIL: access record for {ua} lacks {key}: {r}")
    return r

ng = find(f"lab-trace-{run_id}-ng")
ok = find(f"lab-trace-{run_id}-ok")
me = find(f"lab-trace-{run_id}-me")
hook = find(f"lab-trace-{run_id}-hook")
checks = [
    (ng["uri"] == f"/lab_trace_{run_id}.csv" and ng["status"] == 404 and ng["method"] == "GET", "stray-file probe"),
    (ok["uri"] in ("/", "/index.html") and ok["status"] == 200, "normal page"),
    (me["uri"] == "/api/me" and me["status"] == 200, "logged-in API"),
    (hook["uri"] == "/api/_test/member_check" and hook["status"] == 404, "test endpoint probe"),
]
for good, label in checks:
    if not good:
        sys.exit(f"FAIL: access record for {label} is wrong")
for secret in ("tok_member", "Bearer", "example.invalid", "lookup="):
    if secret in text:
        sys.exit(f"FAIL: web log contains '{secret}'")
print(f"PASS [4]: 4 probe requests recorded 1-to-1 as JSON (404/200/200/404) with no token, query string or e-mail in the log ({len(records)} records total).")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
