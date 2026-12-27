#!/bin/bash
# Test a fresh installation made by dcache_aio.sh.
#
# Usage: test-installation.sh <password of the test user> [<fake tape directory>]
#
# Run it on the dCache server, as the user who ran dcache_aio.sh with sudo:
# Ada and Rclone are configured for that user. It needs sudo for the admin interface.
# With a fake tape directory (--hsmbase), it also checks that a file written
# to /home/tester/tape arrives there, and that dCache stages it when the copy on disk is gone.
# It uploads a few test files to /home/tester, with a new name on every run.
# The xrootd, dCap and FTP doors only listen on localhost, and are read-only.

set -uo pipefail

passwd="$1"
hsmbase="${2:-}"
webdav="https://localhost:2880"
api="https://localhost:3880/api/v1"
failures=0
# The pnfsid of the file that test_tape_flush wrote to fake tape, for test_tape_stage
tape_pnfsid=""
# Rclone compares only the size with this remote, so use new names instead of overwriting
run=$(date +%Y%m%d-%H%M%S)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
head -c 1M /dev/urandom > "$work/test.bin"

# Run a test, and count the failures instead of stopping at the first one
function check {
    local name="$1"
    shift
    echo "--- $name"
    if "$@"; then
        echo "PASS: $name"
    else
        echo "FAIL: $name"
        failures=$((failures + 1))
    fi
}

function curl_tester {
    curl --silent --show-error --fail --insecure --location --user "tester:$passwd" "$@"
}

# Print only the HTTP status of a request
function http_status {
    curl --silent --insecure --output /dev/null --write-out '%{http_code}' "$@"
}

# Succeed if dCache refused the request: 401 or 403
function denied {
    local what="$1"
    local status="$2"
    echo "$what: HTTP $status"
    [ "$status" = 401 ] || [ "$status" = 403 ]
}

# Run a command in the admin interface of dCache, with the SSH key of root
function admin {
    sudo ssh -n -i /root/.ssh/id_ed25519 -p 22224 -o "StrictHostKeyChecking no" admin@localhost "$1"
}

# All domains of dCache run. systemd manages them, as dcache@<domain>.service;
# 'dcache status' refuses to work then.
function test_services {
    local units
    units=$(systemctl list-units --all --plain --no-legend 'dcache@*.service') || return 1
    echo "$units"
    if [ -z "$units" ]; then
        echo "There are no dCache services."
        return 1
    fi
    # The columns are: unit, load, active, sub and description
    if awk '$3 != "active" || $4 != "running"' <<< "$units" | grep -q .; then
        echo "Not all dCache services are running."
        return 1
    fi
}

# The pools are open for transfers
function test_pools {
    local pools=(pool1)
    local pool
    [ -n "$hsmbase" ] && pools+=(tapepool1)
    for pool in "${pools[@]}"; do
        admin "\\s $pool info" > "$work/info" || return 1
        if ! grep -q -E 'State *: *OPEN' "$work/info"; then
            echo "$pool is not open:"
            cat "$work/info"
            return 1
        fi
        echo "$pool is open."
    done
}

# dcache_aio.sh signs the host certificate with a CA that the system trusts,
# so clients don't need --insecure
function test_trusted_cert {
    curl --silent --show-error --output /dev/null "$webdav/" &&
    curl --silent --show-error --output /dev/null "https://localhost:3880/"
}

# Without the right password, or outside its home directory, tester can't do anything.
# After a few such errors within 10 seconds, the WebDAV door blocks the client for 20 seconds
# with HTTP 429 (webdav.limits.error.*). So wait 11 seconds before each request, which
# resets the counter, and run this test after the other WebDAV tests.
function test_access_denied {
    local result=0
    sleep 11
    denied "Wrong password" \
        "$(http_status --user "tester:wrong-$passwd" "$webdav/home/tester/")" || result=1
    sleep 11
    denied "Upload without password" \
        "$(http_status --upload-file "$work/test.bin" "$webdav/home/tester/ci-anonymous-$run.bin")" || result=1
    sleep 11
    denied "Upload outside /home/tester" \
        "$(http_status --user "tester:$passwd" --upload-file "$work/test.bin" "$webdav/home/ci-outside-$run.bin")" || result=1
    return "$result"
}

function test_webdav {
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$webdav/home/tester/ci-webdav-$run.bin" &&
    curl_tester --output "$work/webdav.bin" "$webdav/home/tester/ci-webdav-$run.bin" &&
    cmp "$work/test.bin" "$work/webdav.bin"
}

# Create a directory, rename a file in it, list it, and delete both
function test_webdav_dirs {
    local dir="$webdav/home/tester/ci-dir-$run"
    curl_tester --output /dev/null --request MKCOL "$dir" &&
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$dir/a.bin" &&
    curl_tester --output /dev/null --request MOVE --header "Destination: $dir/b.bin" "$dir/a.bin" &&
    curl_tester --request PROPFIND --header "Depth: 1" "$dir" > "$work/propfind" || return 1
    if ! grep -q 'b\.bin' "$work/propfind" || grep -q 'a\.bin' "$work/propfind"; then
        echo "After the move, the directory doesn't contain just b.bin:"
        cat "$work/propfind"
        return 1
    fi
    curl_tester --output /dev/null --request DELETE "$dir/b.bin" &&
    curl_tester --output /dev/null --request DELETE "$dir" &&
    [ "$(http_status --user "tester:$passwd" "$dir/")" = 404 ]
}

# dCache gives the Adler-32 checksum that the pool computed during the upload
function test_checksum {
    local url="$webdav/home/tester/ci-checksum-$run.bin"
    local expected
    local actual
    expected=$(python3 -c 'import sys, zlib; print("%08x" % zlib.adler32(open(sys.argv[1], "rb").read()))' \
        "$work/test.bin") || return 1
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$url" &&
    curl_tester --output /dev/null --dump-header "$work/headers" --header "Want-Digest: adler32" "$url" ||
        return 1
    actual=$(tr -d '\r' < "$work/headers" | sed -n 's/^digest: *adler32=//Ip' | cut -d , -f 1)
    echo "Adler-32 of the file: $expected, according to dCache: ${actual:-none}"
    [ "${actual,,}" = "$expected" ]
}

# The API of the frontend knows the user, and lists the file that test_webdav uploaded
function test_frontend_api {
    curl_tester "$api/user" > "$work/user.json" &&
    python3 -c '
import json, sys
user = json.load(open(sys.argv[1]))
print("status:", user.get("status"), "username:", user.get("username"))
sys.exit(user.get("status") != "AUTHENTICATED" or user.get("username") != "tester")
' "$work/user.json" &&
    curl_tester "$api/namespace/home/tester?children=true" > "$work/children.json" &&
    python3 -c '
import json, sys
names = [child.get("fileName") for child in json.load(open(sys.argv[1])).get("children", [])]
print(len(names), "entries in /home/tester")
sys.exit(sys.argv[2] not in names)
' "$work/children.json" "ci-webdav-$run.bin"
}

# A macaroon that only allows downloads and listing: it can download the file that
# test_webdav uploaded, without a password, but not upload a file
function test_macaroon {
    local macaroon
    macaroon=$(curl_tester --request POST --header "Content-Type: application/macaroon-request" \
        --data '{"caveats": ["activity:DOWNLOAD,LIST"], "validity": "PT10M"}' "$webdav/home/tester/" |
        python3 -c 'import json, sys; print(json.load(sys.stdin)["macaroon"])') || return 1
    curl --silent --show-error --fail --insecure --header "Authorization: Bearer $macaroon" \
        --output "$work/macaroon.bin" "$webdav/home/tester/ci-webdav-$run.bin" &&
    cmp "$work/test.bin" "$work/macaroon.bin" || return 1
    denied "Upload with a download-only macaroon" \
        "$(http_status --header "Authorization: Bearer $macaroon" --upload-file "$work/test.bin" \
            "$webdav/home/tester/ci-macaroon-$run.bin")"
}

function test_dcacheview {
    local status
    status=$(curl --silent --insecure --output /dev/null --write-out '%{http_code}' https://localhost:3880/)
    echo "HTTP status: $status"
    [ "$status" = 200 ]
}

function test_ada {
    ada-cli --no-verify whoami | tee "$work/whoami" &&
    grep -q tester "$work/whoami" &&
    ada-cli --no-verify list /home/tester | tee "$work/list" &&
    grep -q "ci-webdav-$run.bin" "$work/list"
}

function test_rclone {
    rclone copy "$work/test.bin" "dcache:/home/tester/ci-rclone-$run" &&
    rclone ls "dcache:/home/tester/ci-rclone-$run" &&
    rclone copyto "dcache:/home/tester/ci-rclone-$run/test.bin" "$work/rclone.bin" &&
    cmp "$work/test.bin" "$work/rclone.bin"
}

# The doors for xrootd, dCap and FTP are read-only: download the file that test_webdav
# uploaded, and check that an upload is refused. A client that hangs counts as a failure.
function refused {
    local status
    "$@"
    status=$?
    if [ "$status" -eq 0 ]; then
        echo "The upload worked, but the door should be read-only."
        return 1
    elif [ "$status" -eq 124 ]; then
        echo "The upload didn't finish within the time limit."
        return 1
    fi
    echo "Upload refused, as it should be."
}

function test_xrootd {
    local url="root://localhost:1094//home/tester"
    if ! command -v xrdcp > /dev/null; then
        echo "xrdcp is not installed."
        return 1
    fi
    timeout 120 xrdcp --nopbar --force "$url/ci-webdav-$run.bin" "$work/xrootd.bin" &&
    cmp "$work/test.bin" "$work/xrootd.bin" &&
    refused timeout 120 xrdcp --nopbar "$work/test.bin" "$url/ci-xrootd-$run.bin"
}

function test_dcap {
    local url="dcap://localhost:22125/home/tester"
    if ! command -v dccp > /dev/null; then
        echo "dccp is not installed."
        return 1
    fi
    timeout 120 dccp "$url/ci-webdav-$run.bin" "$work/dcap.bin" &&
    cmp "$work/test.bin" "$work/dcap.bin" &&
    refused timeout 120 dccp "$work/test.bin" "$url/ci-dcap-$run.bin"
}

# %2F makes the path absolute; otherwise curl takes it relative to the home directory
function test_ftp {
    local url="ftp://localhost:22126/%2Fhome/tester"
    timeout 120 curl --silent --show-error --user "tester:$passwd" --output "$work/ftp.bin" \
        "$url/ci-webdav-$run.bin" &&
    cmp "$work/test.bin" "$work/ftp.bin" &&
    refused timeout 120 curl --silent --show-error --user "tester:$passwd" --upload-file "$work/test.bin" \
        "$url/ci-ftp-$run.bin"
}

# The pool flushes the file to the fake tape directory after a while
function test_tape_flush {
    local file
    local i
    local pool_dir
    # A typo in the directory would only show after 10 minutes, so compare it with the pool's.
    # The admin interface ends its lines with \r\n.
    pool_dir=$(admin "\\s tapepool1 hsm ls" | tr -d '\r' | awk '$1 == "directory" { print $2 }')
    if [ "${pool_dir%/}" != "${hsmbase%/}" ]; then
        echo "tapepool1 writes to '$pool_dir', not to '$hsmbase'. Give that directory to this script."
        return 1
    fi
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$webdav/home/tester/tape/ci-tape-$run.bin" || return 1
    for ((i = 0; i < 60; i++)); do
        while IFS= read -r file; do
            if sudo cmp --silent "$work/test.bin" "$file"; then
                echo "Found on fake tape after about $((i * 10)) seconds: $file"
                # dCache uses the pnfsid as the file name on fake tape
                tape_pnfsid=$(basename "$file")
                return 0
            fi
        done < <(sudo find "$hsmbase" -type f)
        # Show that the test is still waiting: the pool checks for files to flush once a minute
        [ $((i % 6)) -eq 5 ] && echo "Waiting for the flush ($(((i + 1) * 10)) seconds)..."
        sleep 10
    done
    echo "The file did not arrive in $hsmbase within 10 minutes. Files there:"
    sudo find "$hsmbase" -type f
    return 1
}

# Remove the copy on disk, so that the file is only on fake tape. Then download it:
# dCache has to stage it first.
function test_tape_stage {
    local path="/home/tester/tape/ci-tape-$run.bin"
    local nearline=false
    local i
    if [ -z "$tape_pnfsid" ]; then
        echo "There is no file on fake tape to stage."
        return 1
    fi
    # The file can be on fake tape just before the pool marks its own copy as cached.
    # Until then, 'rep rm' refuses to remove it, so try again.
    for ((i = 0; i < 30; i++)); do
        admin "\\s tapepool1 rep rm $tape_pnfsid"
        ada-cli --no-verify longlist "$path" | tee "$work/longlist"
        # -w, because ONLINE_AND_NEARLINE means that there is still a copy on disk
        if grep -q -w NEARLINE "$work/longlist"; then
            nearline=true
            break
        fi
        sleep 2
    done
    if [ "$nearline" != true ]; then
        echo "The locality of $path did not become NEARLINE."
        return 1
    fi
    curl_tester --max-time 300 --output "$work/tape.bin" "$webdav$path" &&
    cmp "$work/test.bin" "$work/tape.bin"
}

check "All dCache domains run" test_services
check "The pools are open" test_pools
check "The system trusts the host certificate" test_trusted_cert
check "Upload and download with WebDAV" test_webdav
check "Directories, move and delete with WebDAV" test_webdav_dirs
check "Adler-32 checksum" test_checksum
check "Frontend API" test_frontend_api
check "Download with a macaroon" test_macaroon
check "dCacheView answers" test_dcacheview
check "Ada" test_ada
check "Rclone" test_rclone
check "Download with xrootd (xrdcp), read-only" test_xrootd
check "Download with dCap (dccp), read-only" test_dcap
check "Download with FTP (curl), read-only" test_ftp
if [ -n "$hsmbase" ]; then
    check "Flush to fake tape" test_tape_flush
    check "Stage from fake tape" test_tape_stage
fi
check "Access is denied without permission" test_access_denied

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures test(s) failed."
    exit 1
fi
echo "All tests passed."
