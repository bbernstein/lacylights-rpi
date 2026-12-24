#!/usr/bin/env bash
#
# Checks the nginx site configs that setup and deploy install on a Pi.
#
# Every config that proxies /graphql must raise client_max_body_size there.
# Project imports send the whole exported project JSON in one GraphQL request,
# and the nginx default (1m) rejects anything larger with 413 before the
# backend sees it. A 1.4 MB export failed this way on a Pi.
#
# It also checks that the two copies of the main site config are identical.
#
# Usage: tests/nginx-config-test.sh

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"

# Smallest limit accepted, in bytes. Large real projects export to several MB.
MIN_BODY_BYTES=$((50 * 1024 * 1024))

# Configs installed on a Pi:
#   nginx/lacylights                         - scripts/deploy.sh
#   config/nginx/sites-available/lacylights  - setup/06-nginx-setup.sh
#   nginx/sites-available/lacylights-captive - setup/02-network-setup.sh
CONFIGS=(
    "nginx/lacylights"
    "config/nginx/sites-available/lacylights"
    "nginx/sites-available/lacylights-captive"
)

FAILURES=0
pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1" >&2; FAILURES=$((FAILURES + 1)); }

# Print the body of the first "location /graphql {" block in a config file.
# Tracks brace depth so nested blocks (if (...) { }) stay inside the block.
# Braces after a # are comments and do not count.
# Limits: reads only the first /graphql block, and its opening brace must be on
# the "location /graphql" line. A # inside a quoted string also counts as the
# start of a comment. All of this matches every config this test checks.
graphql_block() {
    awk '
        !inblock && $0 ~ /^[[:space:]]*location[[:space:]]+\/graphql[[:space:]]*\{/ {
            inblock = 1; depth = 1; next
        }
        inblock {
            line = $0
            sub(/#.*/, "", line)
            opens = gsub(/\{/, "{", line)
            closes = gsub(/\}/, "}", line)
            depth += opens - closes
            if (depth <= 0) exit
            print
        }
    ' "$1"
}

# Convert an nginx size (100m, 512k, 1g, 2048) to bytes; prints nothing if invalid.
size_to_bytes() {
    local size="$1" number unit
    if [[ ! "$size" =~ ^([0-9]+)([kKmMgG]?)$ ]]; then
        return 0
    fi
    number="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[2]}"
    case "$unit" in
        k|K) echo $((number * 1024)) ;;
        m|M) echo $((number * 1024 * 1024)) ;;
        g|G) echo $((number * 1024 * 1024 * 1024)) ;;
        *) echo "$number" ;;
    esac
}

# Classify a client_max_body_size value: prints "invalid", "unlimited" (any
# zero size such as 0, 0k or 0m, which nginx treats as no limit), "small"
# (below MIN_BODY_BYTES) or "ok".
classify_body_size() {
    local bytes
    bytes="$(size_to_bytes "$1")"
    if [ -z "$bytes" ]; then
        echo invalid
    elif [ "$bytes" -eq 0 ]; then
        echo unlimited
    elif [ "$bytes" -lt "$MIN_BODY_BYTES" ]; then
        echo small
    else
        echo ok
    fi
}

# Print the client_max_body_size value of a /graphql block, without comments.
body_size_value() {
    sed -e 's/#.*//' | awk '$1 == "client_max_body_size" { v = $2; sub(/;$/, "", v); print v }' | tail -n 1
}

check_config() {
    local rel="$1" file="$REPO_ROOT/$1" block value
    if [ ! -f "$file" ]; then
        fail "$rel exists"
        return
    fi

    block="$(graphql_block "$file")"
    if [ -z "$block" ]; then
        fail "$rel has a location /graphql block"
        return
    fi

    value="$(printf '%s\n' "$block" | body_size_value)"
    if [ -z "$value" ]; then
        fail "$rel sets client_max_body_size in location /graphql"
        return
    fi

    case "$(classify_body_size "$value")" in
        invalid) fail "$rel client_max_body_size '$value' is a valid nginx size" ;;
        # A zero size disables the check entirely; allowed, but say so.
        unlimited) pass "$rel client_max_body_size $value (unlimited)" ;;
        small) fail "$rel client_max_body_size $value is at least $((MIN_BODY_BYTES / 1024 / 1024))m" ;;
        *) pass "$rel client_max_body_size $value in location /graphql" ;;
    esac
}

# Self-tests of the parsing helpers, so a broken parser cannot pass every config.
self_test() {
    local tmp block
    tmp="$(mktemp)"

    cat > "$tmp" <<'EOF'
server {
    client_max_body_size 200m;
    location /graphql {
        # client_max_body_size 999m;
        proxy_pass http://localhost:4000/graphql;
        if ($request_method = OPTIONS) {
            return 204;
        }
        # A closing brace } in a comment must not end the block
        client_max_body_size 2m;
    }
    location / {
        client_max_body_size 300m;
    }
}
EOF
    block="$(graphql_block "$tmp")"
    rm -f "$tmp"
    if [ "$(printf '%s\n' "$block" | body_size_value)" = "2m" ]; then
        pass "self-test: reads the /graphql value past a nested block and a commented brace, ignoring comments and other blocks"
    else
        fail "self-test: reads the /graphql value past a nested block and a commented brace, ignoring comments and other blocks"
    fi

    if [ "$(size_to_bytes 100m)" = "104857600" ] && [ "$(size_to_bytes 512k)" = "524288" ] \
        && [ "$(size_to_bytes 1g)" = "1073741824" ] && [ "$(size_to_bytes 2048)" = "2048" ] \
        && [ -z "$(size_to_bytes 10mb)" ]; then
        pass "self-test: size_to_bytes handles k/m/g, plain bytes and rejects bad units"
    else
        fail "self-test: size_to_bytes handles k/m/g, plain bytes and rejects bad units"
    fi

    if [ "$(classify_body_size 0)" = "unlimited" ] && [ "$(classify_body_size 0m)" = "unlimited" ] \
        && [ "$(classify_body_size 0k)" = "unlimited" ] && [ "$(classify_body_size 1m)" = "small" ] \
        && [ "$(classify_body_size 100m)" = "ok" ] && [ "$(classify_body_size 100mb)" = "invalid" ]; then
        pass "self-test: classify_body_size treats any zero size as unlimited, flags small and invalid sizes"
    else
        fail "self-test: classify_body_size treats any zero size as unlimited, flags small and invalid sizes"
    fi
}

# The main site config ships twice: deploy.sh installs nginx/lacylights and
# setup/06-nginx-setup.sh installs config/nginx/sites-available/lacylights,
# both to /etc/nginx/sites-available/lacylights. They must stay identical, or a
# Pi gets different proxy timeouts and limits depending on how it was set up.
MAIN_COPIES=(
    "nginx/lacylights"
    "config/nginx/sites-available/lacylights"
)

check_copies_identical() {
    local first="$1" second="$2"
    if cmp -s "$REPO_ROOT/$first" "$REPO_ROOT/$second"; then
        pass "$first and $second are identical"
    else
        fail "$first and $second are identical (diff them and copy the change to both)"
    fi
}

# A Pi's site file is replaced by a platform update only when its SHA-256 is in
# config/nginx/shipped.sha256, so every version that ships must be listed there.
SHIPPED_LIST="config/nginx/shipped.sha256"

check_shipped() {
    local rel="$1" name out line
    name="$(basename "$rel")"
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum "$REPO_ROOT/$rel")"
    else
        out="$(shasum -a 256 "$REPO_ROOT/$rel")"
    fi
    line="${out%% *}  $name"
    if grep -qxF "$line" "$REPO_ROOT/$SHIPPED_LIST" 2>/dev/null; then
        pass "$rel is listed in $SHIPPED_LIST"
    else
        fail "$rel is listed in $SHIPPED_LIST (add this line and keep the older ones: $line)"
    fi
}

echo "nginx config tests"
self_test
for config in "${CONFIGS[@]}"; do
    check_config "$config"
done
check_copies_identical "${MAIN_COPIES[0]}" "${MAIN_COPIES[1]}"
for config in "${CONFIGS[@]}"; do
    check_shipped "$config"
done

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES check(s) failed" >&2
    exit 1
fi
echo "all nginx config checks passed"
