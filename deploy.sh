#!/bin/bash
# Manage the Expanse Azure Lab lifecycle.
#   Default      : deploy the lab (runs targeted applies in the required order)
#   --destroy    : tear the lab down again
set -e

usage() {
  cat <<'USAGE'
Usage: ./deploy.sh [options] [-- <extra terraform args>]

Modes:
  (default)              Deploy the lab (targeted applies in required order).
  --destroy, -D          Destroy the lab.

Options:
  --client-ip, -i <ip>   Add an IPv4 address to this deployment's allowlist.
                        Repeat for multiple IPs; replaces the saved allowlist.
  --use-current-ip       Add your detected public IPv4 to the supplied IPs.
  --help, -h             Show this help.

Any unrecognized arguments are passed straight to terraform, e.g.:
  ./deploy.sh --auto-approve
  ./deploy.sh --destroy --auto-approve
  ./deploy.sh --client-ip 198.51.100.1 --client-ip 203.0.113.2
USAGE
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/tfscripts"

# Parse script options and pass the remainder to terraform
MODE="deploy"
TF_ARGS=()
CLIENT_IPS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --destroy|-D)
      MODE="destroy"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      TF_ARGS+=("$@")
      break
      ;;
    --client-ip|-i)
      if [[ -z "${2:-}" ]]; then
        echo "Error: --client-ip requires an IP address" >&2
        exit 1
      fi
      CLIENT_IPS+=("$2")
      shift 2
      ;;
    --use-current-ip)
      CLIENT_IP=$(curl -s -4 --max-time 5 https://ipv4.icanhazip.com 2>/dev/null || curl -s -4 --max-time 5 https://api.ipify.org 2>/dev/null || true)
      if [[ -z "$CLIENT_IP" ]]; then
        echo "Error: Could not detect public IP. Specify manually with --client-ip <ip>." >&2
        exit 1
      fi
      echo "==> Detected public IP: $CLIENT_IP"
      CLIENT_IPS+=("$CLIENT_IP")
      shift
      ;;
    *)
      TF_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ ! -f terraform.tfvars ]]; then
  echo "Error: terraform.tfvars not found. Create it from terraform.tfvars.example." >&2
  exit 1
fi

# Validate and persist supplied addresses before running any Terraform command.
# No flags means the saved client_ip/client_ips configuration is preserved.
if [[ "$MODE" != "destroy" && ${#CLIENT_IPS[@]} -gt 0 ]]; then
  if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: Python 3 is required for --client-ip/--use-current-ip. Alternatively, edit config.client_ips manually." >&2
    exit 1
  fi
  python3 - terraform.tfvars "${CLIENT_IPS[@]}" <<'CLIENT_IPS_PY'
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


# Treat strings, comments and heredocs as opaque so braces/attribute names in
# passwords, comments or nested objects cannot be mistaken for config fields.
TOKEN = re.compile(
    r'\s+|\#[^\n]*|//[^\n]*|/\*.*?\*/|'
    r'<<-?(?P<tag>[A-Za-z_][A-Za-z_0-9]*)[^\n]*\n.*?^[ \t]*(?P=tag)[ \t]*(?=\n|$)|'
    r'"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z_0-9]*|.',
    re.DOTALL | re.MULTILINE,
)


def normalize_ips(values):
    addresses = []
    for value in values:
        address = str(ipaddress.IPv4Address(value.strip()))
        if address == "0.0.0.0":
            raise ValueError("0.0.0.0 is reserved for the SQL Azure-services rule")
        if address not in addresses:
            addresses.append(address)
    if not 1 <= len(addresses) <= 255:
        raise ValueError("configure between 1 and 255 distinct IPv4 addresses")
    return addresses


def update_text(source, addresses):
    tokens = [
        match for match in TOKEN.finditer(source)
        if not match.group().isspace() and not match.group().startswith(("#", "//", "/*"))
    ]
    edits = []
    stack = []
    config_start = None
    inside_config = False
    config_count = 0
    seen = set()
    for index, token in enumerate(tokens):
        value = token.group()
        if not stack and value == "config" and [t.group() for t in tokens[index + 1:index + 3]] == ["=", "{"]:
            config_start = index + 2
            config_count += 1
        if index == config_start:
            inside_config = True
        if inside_config and stack == ["{"] and value in ("client_ip", "client_ips"):
            if index + 2 >= len(tokens) or tokens[index + 1].group() != "=":
                continue
            if value in seen:
                raise ValueError(f"duplicate config.{value} attribute")
            seen.add(value)
            first = tokens[index + 2]
            last = first
            if value == "client_ips":
                if first.group() != "[":
                    raise ValueError("config.client_ips must be a literal list")
                depth = 1
                for last in tokens[index + 3:]:
                    if last.group() == "[":
                        depth += 1
                    elif last.group() == "]":
                        depth -= 1
                        if depth == 0:
                            break
                if depth:
                    raise ValueError("unterminated config.client_ips list")
                replacement = json.dumps(addresses)
            else:
                if not first.group().startswith('"') and first.group() != "null":
                    raise ValueError("config.client_ip must be a literal string")
                replacement = '""'
            edits.append((first.start(), last.end(), replacement))
        if value in ("{", "[", "("):
            stack.append(value)
        elif value in ("}", "]", ")"):
            expected = {"}": "{", "]": "[", ")": "("}[value]
            if not stack or stack.pop() != expected:
                raise ValueError("unbalanced delimiters in terraform.tfvars")
            if not stack:
                inside_config = False
    if stack or config_count != 1:
        raise ValueError("expected exactly one literal config = { ... } object")
    if "client_ips" not in seen:
        position = tokens[config_start].end()
        separator = "" if source[position:].startswith("\n") else "\n"
        edits.append((position, position, "\n  client_ips = " + json.dumps(addresses) + separator))
    for start, end, replacement in sorted(edits, reverse=True):
        source = source[:start] + replacement + source[end:]
    return source


def main():
    try:
        path = Path(sys.argv[1])
        addresses = normalize_ips(sys.argv[2:])
        updated = update_text(path.read_text(), addresses)
        # Atomic replacement, retaining the permissions of the secrets file.
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
                temporary = stream.name
                os.chmod(temporary, stat.S_IMODE(path.stat().st_mode))
                stream.write(updated)
            os.replace(temporary, path)
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
        print("==> Updated client_ips to " + ", ".join(addresses))
    except (OSError, ValueError, IndexError) as error:
        print(f"Error updating client IPs: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
CLIENT_IPS_PY
fi

# Initialize providers/backend (idempotent; required on a fresh checkout)
echo "==> Initializing Terraform..."
terraform init -input=false

if [[ "$MODE" == "destroy" ]]; then
  if [[ ${#CLIENT_IPS[@]} -gt 0 ]]; then
    echo "Warning: --client-ip/--use-current-ip is ignored in --destroy mode" >&2
  fi
  echo "==> Destroying the lab..."
  terraform destroy "${TF_ARGS[@]}"
  echo "==> Teardown complete."
  exit 0
fi

echo "==> Step 1/3: Applying azuread_user.users..."
terraform apply -target azuread_user.users "${TF_ARGS[@]}"

echo "==> Step 2/3: Applying azuread_service_principal.sp..."
terraform apply -target azuread_service_principal.sp "${TF_ARGS[@]}"

echo "==> Step 3/3: Full apply..."
terraform apply "${TF_ARGS[@]}"

echo "==> Deployment complete."
