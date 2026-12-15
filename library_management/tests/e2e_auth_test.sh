
#!/usr/bin/env bash

# ==========================================================
# Authentication Service - End-to-End Integration Tests
# Architecture: Client -> Nginx -> Auth Service / Textbook
# ==========================================================

set -Eeuo pipefail

# Configuration
BASE_URL="${BASE_URL:-http://localhost}"
USERNAME="${TEST_USERNAME:-test_admin}"
PASSWORD="${TEST_PASSWORD:-securepassword123}"

# Temporary response files
LOGIN_BODY=$(mktemp)
NO_TOKEN_BODY=$(mktemp)
VALID_TOKEN_BODY=$(mktemp)
REFRESH_BODY=$(mktemp)
REPLAY_BODY=$(mktemp)
LOGOUT_BODY=$(mktemp)
POST_LOGOUT_BODY=$(mktemp)

cleanup() {
    rm -f "$LOGIN_BODY" "$NO_TOKEN_BODY" \
          "$VALID_TOKEN_BODY" "$REFRESH_BODY" \
          "$REPLAY_BODY" "$LOGOUT_BODY" \
          "$POST_LOGOUT_BODY"
}
trap cleanup EXIT

# Test counters
PASSED=0
FAILED=0

# ----------------------------------------------------------
# Helpers
# ----------------------------------------------------------

pass() {
    echo "  [PASS] $1"
    ((PASSED+=1))
}

fail() {
    echo "  [FAIL] $1"
    ((FAILED+=1))
}

assert_status() {
    local actual="$1"
    local expected="$2"
    local description="$3"

    if [[ "$actual" == "$expected" ]]; then
        pass "$description (HTTP $actual)"
    else
        fail "$description (Expected HTTP $expected, got $actual)"
    fi
}

assert_json_field() {
    local json_file="$1"
    local field="$2"
    local description="$3"

    if jq -e "$field" "$json_file" >/dev/null 2>&1; then
        pass "$description"
    else
        fail "$description"
    fi
}

request() {
    local output_file="$1"
    shift

    curl -sS \
        --connect-timeout 5 \
        --max-time 30 \
        -o "$output_file" \
        -w '%{http_code}' \
        "$@"
}

print_summary() {
    echo
    echo "=========================================================="
    echo "                  TEST SUMMARY"
    echo "=========================================================="
    echo "Passed: $PASSED"
    echo "Failed: $FAILED"
    echo "Total:  $((PASSED + FAILED))"
    echo "=========================================================="

    if (( FAILED > 0 )); then
        echo "[RESULT] END-TO-END TESTS FAILED"
        exit 1
    fi

    echo "[RESULT] ALL END-TO-END TESTS PASSED"
}

# Check dependencies
for cmd in curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[ERROR] Required command not found: $cmd"
        exit 1
    fi
done

echo
echo "=========================================================="
echo "       AUTHENTICATION SERVICE E2E TEST SUITE"
echo "=========================================================="
echo "Target: $BASE_URL"
echo "User:   $USERNAME"
echo

# ==========================================================
# TEST 1: LOGIN
# ==========================================================

echo "[TEST 1] Login and obtain JWT tokens"

LOGIN_STATUS=$(request "$LOGIN_BODY" \
    -X POST "$BASE_URL/api/v1/auth/login" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg u "$USERNAME" --arg p "$PASSWORD" \
        '{username: $u, password: $p}')") || {
    echo "[ERROR] Cannot connect to login endpoint"
    exit 1
}

assert_status "$LOGIN_STATUS" "200" "Login"

ACCESS_TOKEN=$(jq -r '.access_token // empty' "$LOGIN_BODY")
REFRESH_TOKEN=$(jq -r '.refresh_token // empty' "$LOGIN_BODY")

if [[ -n "$ACCESS_TOKEN" && -n "$REFRESH_TOKEN" ]]; then
    pass "Access and refresh tokens received"
else
    fail "Login response does not contain both tokens"
    echo "Response:"
    jq . "$LOGIN_BODY" 2>/dev/null || cat "$LOGIN_BODY"
    print_summary
fi

# ==========================================================
# TEST 2: DOWNSTREAM WITHOUT TOKEN
# ==========================================================

echo
echo "[TEST 2] Access downstream service without JWT"

NO_TOKEN_STATUS=$(request "$NO_TOKEN_BODY" \
    "$BASE_URL/api/v1/textbook_rental") || {
    echo "[ERROR] Cannot connect to downstream endpoint"
    exit 1
}

assert_status "$NO_TOKEN_STATUS" "401" \
    "Unauthenticated downstream request rejected"

if [[ "$NO_TOKEN_STATUS" == "401" ]]; then
    if jq -e '.error' "$NO_TOKEN_BODY" >/dev/null 2>&1; then
        pass "Unauthorized JSON error returned"
    else
        fail "Unauthorized response does not contain error field"
    fi
fi

# ==========================================================
# TEST 3: DOWNSTREAM WITH VALID ACCESS TOKEN
# ==========================================================

echo
echo "[TEST 3] Access downstream service with JWT"

VALID_TOKEN_STATUS=$(request "$VALID_TOKEN_BODY" \
    "$BASE_URL/api/v1/textbook_rental" \
    -H "Authorization: Bearer $ACCESS_TOKEN") || {
    echo "[ERROR] Cannot connect to downstream endpoint"
    exit 1
}

assert_status "$VALID_TOKEN_STATUS" "200" \
    "Authenticated downstream request accepted"

if [[ "$VALID_TOKEN_STATUS" == "200" ]]; then

    USER_ID=$(jq -r '.headers["x-user-id"] // empty' "$VALID_TOKEN_BODY")
    USER_ROLES=$(jq -r '.headers["x-user-roles"] // empty' "$VALID_TOKEN_BODY")

    if [[ -n "$USER_ID" ]]; then
        pass "Nginx forwarded X-User-ID: $USER_ID"
    else
        fail "X-User-ID header missing"
    fi

    if [[ -n "$USER_ROLES" ]]; then
        pass "Nginx forwarded X-User-Roles: $USER_ROLES"
    else
        fail "X-User-Roles header missing"
    fi

    if [[ "$USER_ROLES" == *"ADMIN"* ]]; then
        pass "ADMIN role propagated to downstream service"
    else
        fail "ADMIN role not found in downstream headers"
    fi
fi

# ==========================================================
# TEST 4: REFRESH TOKEN
# ==========================================================

echo
echo "[TEST 4] Refresh access token"

REFRESH_STATUS=$(request "$REFRESH_BODY" \
    -X POST "$BASE_URL/api/v1/auth/refresh" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg t "$REFRESH_TOKEN" \
        '{refresh_token: $t}')") || {
    echo "[ERROR] Cannot connect to refresh endpoint"
    exit 1
}

assert_status "$REFRESH_STATUS" "200" "Refresh token request"

if [[ "$REFRESH_STATUS" == "200" ]]; then

    NEW_ACCESS_TOKEN=$(jq -r '.access_token // empty' "$REFRESH_BODY")
    NEW_REFRESH_TOKEN=$(jq -r '.refresh_token // empty' "$REFRESH_BODY")

    if [[ -n "$NEW_ACCESS_TOKEN" ]]; then
        pass "New access token issued"
    else
        fail "Refresh response missing access_token"
    fi

    # Support both rotating and non-rotating refresh APIs.
    if [[ -n "$NEW_REFRESH_TOKEN" ]]; then
        ACTIVE_REFRESH_TOKEN="$NEW_REFRESH_TOKEN"

        if [[ "$NEW_REFRESH_TOKEN" != "$REFRESH_TOKEN" ]]; then
            pass "Refresh token rotation detected"
        else
            pass "Refresh token remains unchanged"
        fi
    else
        ACTIVE_REFRESH_TOKEN="$REFRESH_TOKEN"
        pass "API does not return a replacement refresh token"
    fi

    # Test whether the new access token works.
    if [[ -n "$NEW_ACCESS_TOKEN" ]]; then
        NEW_ACCESS_STATUS=$(request "$POST_LOGOUT_BODY" \
            "$BASE_URL/api/v1/textbook_rental" \
            -H "Authorization: Bearer $NEW_ACCESS_TOKEN") || {
            echo "[ERROR] Cannot validate refreshed access token"
            exit 1
        }

        assert_status "$NEW_ACCESS_STATUS" "200" \
            "New access token accepted by downstream service"
    fi

else
    ACTIVE_REFRESH_TOKEN="$REFRESH_TOKEN"
    NEW_REFRESH_TOKEN=""
fi

# ==========================================================
# TEST 5: OLD REFRESH TOKEN REUSE
# ==========================================================

echo
echo "[TEST 5] Verify old refresh token cannot be reused"

if [[ -n "${NEW_REFRESH_TOKEN:-}" && \
      "$NEW_REFRESH_TOKEN" != "$REFRESH_TOKEN" ]]; then

    REPLAY_STATUS=$(request "$REPLAY_BODY" \
        -X POST "$BASE_URL/api/v1/auth/refresh" \
        -H "Content-Type: application/json" \
        -d "$(jq -n --arg t "$REFRESH_TOKEN" \
            '{refresh_token: $t}')") || {
        echo "[ERROR] Cannot connect to refresh endpoint"
        exit 1
    }

    assert_status "$REPLAY_STATUS" "401" \
        "Old rotated refresh token rejected"

else
    echo "  [SKIP] Refresh token rotation is not enabled or not returned"
fi


# ==========================================================
# TEST 6: LOGIN AGAIN - OBTAIN FRESH REFRESH TOKEN
# ==========================================================

echo
echo "[TEST 6] Login again to obtain a fresh refresh token"

LOGOUT_LOGIN_STATUS=$(request "$LOGIN_BODY" \
    -X POST "$BASE_URL/api/v1/auth/login" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg u "$USERNAME" --arg p "$PASSWORD" \
        '{username: $u, password: $p}')") || {
    echo "[ERROR] Cannot connect to login endpoint"
    exit 1
}

assert_status "$LOGOUT_LOGIN_STATUS" "200" \
    "Second login successful"

LOGOUT_ACCESS_TOKEN=$(jq -r '.access_token // empty' "$LOGIN_BODY")
LOGOUT_REFRESH_TOKEN=$(jq -r '.refresh_token // empty' "$LOGIN_BODY")

if [[ -n "$LOGOUT_REFRESH_TOKEN" ]]; then
    pass "Fresh refresh token extracted for logout"
else
    fail "Second login did not return refresh token"
    print_summary
fi

# ==========================================================
# TEST 7: LOGOUT USING FRESH REFRESH TOKEN
# ==========================================================

echo
echo "[TEST 7] Logout using the newly obtained refresh token"

LOGOUT_STATUS=$(request "$LOGOUT_BODY" \
    -X POST "$BASE_URL/api/v1/auth/logout" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg t "$LOGOUT_REFRESH_TOKEN" \
        '{refresh_token: $t}')") || {
    echo "[ERROR] Cannot connect to logout endpoint"
    exit 1
}

assert_status "$LOGOUT_STATUS" "200" "Logout request"

# ==========================================================
# TEST 8: VERIFY LOGGED-OUT TOKEN CANNOT BE REUSED
# ==========================================================

echo
echo "[TEST 8] Verify logged-out refresh token cannot be reused"

POST_LOGOUT_STATUS=$(request "$POST_LOGOUT_BODY" \
    -X POST "$BASE_URL/api/v1/auth/refresh" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg t "$LOGOUT_REFRESH_TOKEN" \
        '{refresh_token: $t}')") || {
    echo "[ERROR] Cannot connect to refresh endpoint"
    exit 1
}

assert_status "$POST_LOGOUT_STATUS" "401" \
    "Logged-out refresh token rejected"

# ==========================================================
# FINAL SUMMARY
# ==========================================================

print_summary
