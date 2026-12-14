#!/usr/bin/env bash
# Create, back up and install the Android release signing key for EFI Libre.
#
#   bash app/android/signing/signing-key.bash
#
# - No backup yet: makes a new key (PKCS12, RSA 4096, 100 years), saves it
#   SOPS-encrypted (age) to app/android/signing/release-keystore.sops.yaml,
#   then sets the four GitHub Actions secrets the release build signs with.
# - Backup present: sets the GitHub secrets again from it (lost or rotated secrets).
#
# Needs: keytool (JDK), sops, your age key (~/.config/sops/age/keys.txt),
# openssl, and gh signed in as rj-xy. Never prints a password or the key.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log="$dir/signing-key-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$log") 2> >(tee -a "$log" >&2)
echo "🪵 log: $log"

repo="$(cd "$dir/../../.." && pwd)"
sops_rel="app/android/signing/release-keystore.sops.yaml"
sops_file="$repo/$sops_rel"
gh_repo="rj-xy/efi-libre"
alias_name="efilibre"

fail() {
  echo "🔴 $*" >&2
  echo "🔴 FAILED (log: $log)" >&2
  exit 1
}

mkdir -p /tmp/claude-scratch
work="$(mktemp -d /tmp/claude-scratch/efilibre-key.XXXXXX)" # tmpfs: the key never touches the disk
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

echo "🌱 checks"
for tool in keytool sops openssl base64 gh; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done
[[ -f "$repo/.sops.yaml" ]] || fail "no .sops.yaml in $repo"
[[ -f "${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}" ]] || fail "no age key at ~/.config/sops/age/keys.txt"
GH_TOKEN="$(command gh auth token --user rj-xy 2>/dev/null)" || fail "gh is not signed in as rj-xy (run: gh auth login)"
export GH_TOKEN
command gh api "repos/$gh_repo" --jq .full_name >/dev/null || fail "cannot reach $gh_repo with the rj-xy login"
echo "🟢 tools, age key and GitHub access OK"

secret() { sops decrypt --extract "[\"$1\"]" "$sops_file"; }

if [[ -f "$sops_file" ]]; then
  echo "🟢 backup found: $sops_rel (restoring the GitHub secrets from it)"
else
  echo "🌱 making a new release key"
  password="$(openssl rand -base64 48 | tr -d '\n/+=' | cut -c1-40)"
  export EFILIBRE_STOREPASS="$password"
  keytool -genkeypair -noprompt \
    -keystore "$work/release.jks" -storetype PKCS12 -storepass:env EFILIBRE_STOREPASS -keypass:env EFILIBRE_STOREPASS \
    -alias "$alias_name" -keyalg RSA -keysize 4096 -validity 36500 \
    -dname "CN=EFILibre, O=EFILibre contributors" >/dev/null 2>&1 || fail "keytool could not create the key"
  echo "🟢 key created"

  echo "🌱 saving the SOPS-encrypted backup"
  mkdir -p "$(dirname "$sops_file")"
  # PKCS12 uses one password for the store and the key.
  {
    printf 'keystore_base64: %s\n' "$(base64 -w0 "$work/release.jks")"
    printf 'keystore_password: %s\n' "$password"
    printf 'key_alias: %s\n' "$alias_name"
    printf 'key_password: %s\n' "$password"
  } | (cd "$repo" && sops encrypt --filename-override "$sops_rel" /dev/stdin) > "$work/backup.sops.yaml" \
    || fail "sops could not encrypt the backup"
  mv "$work/backup.sops.yaml" "$sops_file"
  unset password EFILIBRE_STOREPASS

  secret keystore_base64 | base64 -d | cmp -s - "$work/release.jks" || fail "the backup does not decrypt to the same key"
  echo "🟢 backup saved and checked: $sops_file"
fi

echo "🌱 checking the key in the backup"
secret keystore_base64 | base64 -d > "$work/check.jks"
EFILIBRE_STOREPASS="$(secret keystore_password)" keytool -list -v -keystore "$work/check.jks" \
  -storepass:env EFILIBRE_STOREPASS -alias "$(secret key_alias)" > "$work/list.txt" 2>&1 \
  || fail "the backed-up key does not open with its password"
fingerprint="$(grep -m1 'SHA256:' "$work/list.txt" | sed 's/.*SHA256: *//')"
echo "🟢 key opens; certificate SHA-256: $fingerprint"

echo "🌱 setting the GitHub Actions secrets on $gh_repo"
for pair in EFILIBRE_KEYSTORE_BASE64:keystore_base64 EFILIBRE_KEYSTORE_PASSWORD:keystore_password \
  EFILIBRE_KEY_ALIAS:key_alias EFILIBRE_KEY_PASSWORD:key_password; do
  name="${pair%%:*}"
  secret "${pair#*:}" | command gh secret set "$name" --repo "$gh_repo" >/dev/null || fail "could not set $name"
  echo "🟢 $name set"
done

command gh secret list --repo "$gh_repo" --json name --jq '.[].name' > "$work/names.txt"
for name in EFILIBRE_KEYSTORE_BASE64 EFILIBRE_KEYSTORE_PASSWORD EFILIBRE_KEY_ALIAS EFILIBRE_KEY_PASSWORD; do
  grep -qx "$name" "$work/names.txt" || fail "$name is missing from the repository secrets"
done

echo
echo "🟢 SUCCESS: release key backed up in $sops_rel and installed as GitHub secrets"
echo "🪵 certificate SHA-256: $fingerprint"
echo "🪵 log: $log"
