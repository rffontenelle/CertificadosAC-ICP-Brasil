#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ] || [ ! -d "$1" ]; then
  echo "Usage: $0 <extracted_certs_directory>" >&2
  exit 2
fi

cert_dir=$(realpath "$1")
icptest_dir=$(mktemp -d "${TMPDIR:-/tmp}/icp-test.XXXXXX")
trap 'rm -rf "$icptest_dir"' EXIT

mkdir -p "$icptest_dir"/{roots,intermediates,unsupported}

# Known legacy/unsupported certificates in upstream zip (logged as warnings, won't fail CI)
KNOWN_UNSUPPORTED=(
  "ICP-Brasilv7.crt"
)

is_known_unsupported() {
  local target="$1"
  for item in "${KNOWN_UNSUPPORTED[@]}"; do
    [[ "$item" == "$target" ]] && return 0
  done
  return 1
}

log_warning() {
  local msg="$1"
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    echo "::warning::$msg"
  else
    echo "[WARNING] $msg" >&2
  fi
}

log_error() {
  local msg="$1"
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    echo "::error::$msg"
  else
    echo "[ERROR] $msg" >&2
  fi
}

failed_certs=()
shopt -s nullglob
cert_files=("$cert_dir"/*.crt)

if [ ${#cert_files[@]} -eq 0 ]; then
  log_error "No .crt files found in $cert_dir"
  exit 1
fi

for cert in "${cert_files[@]}"; do
  base_name=$(basename "$cert")
  PEM_FILE="$icptest_dir/${base_name}.pem"

  # 1. Convert PEM or DER to standardized PEM format
  if ! openssl x509 -in "$cert" -inform PEM -out "$PEM_FILE" 2>/dev/null; then
    if ! openssl x509 -in "$cert" -inform DER -out "$PEM_FILE" 2>/dev/null; then
      log_error "Corrupted or unreadable certificate: $base_name"
      failed_certs+=("$base_name (corrupted)")
      continue
    fi
  fi

  # 2. Check if OpenSSL 3.x can decode the public key and capture concise reason on failure
  if ! pubkey_err=$(openssl x509 -in "$PEM_FILE" -pubkey -noout 2>&1 >/dev/null); then
    reason=$(echo "$pubkey_err" | awk -F':' '
      NF >= 3 { print $(NF-2) ":" $(NF-1); exit }
      NF > 0  { print $0; exit }
    ' | tr -d '\r' | xargs)
    [ -z "$reason" ] && reason="unsupported public key algorithm/parameters"

    mv "$PEM_FILE" "$icptest_dir/unsupported/"

    if is_known_unsupported "$base_name"; then
      log_warning "Known unsupported certificate skipped: $base_name ($reason)"
    else
      log_error "New unsupported certificate detected: $base_name ($reason)"
      failed_certs+=("$base_name (unsupported: $reason)")
    fi
    continue
  fi

  # 3. Extract Subject and Issuer in canonical RFC2253 format
  SUBJ=$(openssl x509 -in "$PEM_FILE" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
  ISSU=$(openssl x509 -in "$PEM_FILE" -noout -issuer -nameopt RFC2253 | sed 's/^issuer=//')

  if [ "$SUBJ" = "$ISSU" ]; then
    mv "$PEM_FILE" "$icptest_dir/roots/"
  else
    mv "$PEM_FILE" "$icptest_dir/intermediates/"
  fi
done

roots=("$icptest_dir"/roots/*.pem)
intermediates=("$icptest_dir"/intermediates/*.pem)

if [ ${#roots[@]} -eq 0 ]; then
  log_error "No valid root certificates found."
  exit 1
fi

cat "${roots[@]}" > "$icptest_dir/root-bundle.pem"
cat "${intermediates[@]}" > "$icptest_dir/untrusted-bundle.pem"

echo "Total files: ${#cert_files[@]} | Roots: ${#roots[@]} | Intermediates: ${#intermediates[@]}"
echo "--- Starting chain verification ---"

# 4. Validate intermediates using relative paths
verified_count=0
(
  cd "$icptest_dir/intermediates"
  for inter in *.pem; do
    if ! output=$(openssl verify -no_check_time \
                                 -auth_level 0 \
                                 -CAfile ../root-bundle.pem \
                                 -untrusted ../untrusted-bundle.pem \
                                 "$inter" 2>&1); then
      log_error "Chain verification failed for ${inter%.pem}: $output"
      echo "${inter%.pem} (chain verification failed)" >> "$icptest_dir/chain_failures.txt"
    fi
  done
)

if [ -f "$icptest_dir/chain_failures.txt" ]; then
  while IFS= read -r line; do
    failed_certs+=("$line")
  done < "$icptest_dir/chain_failures.txt"
fi

# 5. Report summary and fail workflow if any unexpected error occurred
if [ ${#failed_certs[@]} -gt 0 ]; then
  echo "" >&2
  log_error "${#failed_certs[@]} certificate(s) failed validation:"
  printf '  - %s\n' "${failed_certs[@]}" >&2
  exit 1
fi

echo "All supported certificates passed chain validation successfully."
