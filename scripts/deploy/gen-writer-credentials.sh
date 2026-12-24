#!/usr/bin/env bash
# Make record/writer-credentials.kms for each node's Terraform directory.
#
# The enclave expects JSON {"access_key_id","secret_access_key"} encrypted
# with this node's KMS key and exactly --encryption-context purpose=record-creds
# (platform-aws/nitro recordCredentials). The key policy lets only the measured
# enclave decrypt that context, so this script never prints the secret and
# shreds the plaintext before it exits.
#
# Defaults to platform-aws/nodeN when that directory exists, otherwise
# platform-aws/deploy-nodeN. Extra arguments replace the default list.
#
#   scripts/gen-writer-credentials.sh
#   scripts/gen-writer-credentials.sh platform-aws/deploy-node1
#   OUT_DIR=$HOME/signer-stage scripts/gen-writer-credentials.sh
#
# The caller must be the key admin (admin_role_arn): only that principal may
# kms:Encrypt with purpose=record-creds. Each IAM user may hold two access
# keys; a second key is created when one already exists (kept for rollback).
set -euo pipefail
umask 077

if [[ $- == *x* ]]; then
  echo "refusing to run under xtrace; set -x would print the secret" >&2
  exit 1
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out_dir=${OUT_DIR:-"$HOME/signer-stage"}
work=

shred_work() {
  local f
  [[ -n "$work" && -d "$work" ]] || return 0
  shopt -s nullglob
  for f in "$work"/* "$work"/.[!.]* "$work"/..?*; do
    shred -u "$f" 2>/dev/null || rm -f "$f"
  done
  shopt -u nullglob
  rm -rf "$work"
  work=
}

trap shred_work EXIT

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 1; }
}

default_dirs() {
  local n dir
  for n in 1 2 3 4; do
    if [[ -d "$root/platform-aws/node$n" ]]; then
      printf '%s\n' "$root/platform-aws/node$n"
    elif [[ -d "$root/platform-aws/deploy-node$n" ]]; then
      printf '%s\n' "$root/platform-aws/deploy-node$n"
    else
      echo "missing terraform dir: $root/platform-aws/node$n or deploy-node$n" >&2
      exit 1
    fi
  done
}

gen_one() {
  local dir=$1
  local kms_arn user region node n key_id blob id_path kms_path

  [[ -f "$dir/terraform.tfstate" ]] || { echo "no terraform state: $dir" >&2; exit 1; }
  kms_arn=$(terraform -chdir="$dir" output -raw kms_key_arn)
  user=$(terraform -chdir="$dir" output -raw record_writer_user)
  [[ "$kms_arn" == arn:aws:kms:* ]] || { echo "bad kms_key_arn in $dir" >&2; exit 1; }
  [[ "$user" == signer-record-writer-* ]] || { echo "bad record_writer_user in $dir: $user" >&2; exit 1; }
  region=${kms_arn#arn:aws:kms:}
  region=${region%%:*}
  node=${user#signer-record-writer-}
  id_path="$out_dir/record-writer-access-key-id-$node.txt"
  kms_path="$out_dir/writer-credentials-$node.kms"
  [[ ! -e "$id_path" && ! -e "$kms_path" ]] || {
    echo "refusing to overwrite $kms_path or $id_path" >&2
    exit 1
  }

  n=$(aws iam list-access-keys --user-name "$user" --query 'length(AccessKeyMetadata)' --output text)
  [[ "$n" == "None" || "$n" == "null" ]] && n=0
  if [[ "$n" -ge 2 ]]; then
    echo "$user already has $n access keys; delete one before creating another" >&2
    exit 1
  fi
  if [[ "$n" -eq 1 ]]; then
    echo "note: $user already has 1 access key; leaving it for rollback" >&2
  fi

  work=$(mktemp -d "${TMPDIR:-/tmp}/writer-creds.XXXXXX")
  chmod 700 "$work"
  aws iam create-access-key --user-name "$user" --output json >"$work/ck.json"
  key_id=$(jq -er '.AccessKey.AccessKeyId' "$work/ck.json")
  jq -ec '{access_key_id: .AccessKey.AccessKeyId, secret_access_key: .AccessKey.SecretAccessKey}' \
    "$work/ck.json" >"$work/creds.json"
  echo "created $user access key $key_id (secret not printed)"

  if ! aws kms encrypt \
      --region "$region" \
      --key-id "$kms_arn" \
      --encryption-context purpose=record-creds \
      --plaintext "fileb://$work/creds.json" \
      --query CiphertextBlob --output text \
      | base64 -d >"$work/blob"; then
    echo "kms encrypt failed; delete the unused key:" >&2
    echo "  aws iam delete-access-key --user-name $user --access-key-id $key_id" >&2
    exit 1
  fi
  [[ -s "$work/blob" ]] || { echo "empty ciphertext for $user" >&2; exit 1; }

  mv "$work/blob" "$kms_path"
  printf '%s\n' "$key_id" >"$id_path"
  chmod 600 "$kms_path" "$id_path"
  shred_work
  echo "wrote $kms_path"
  echo "wrote $id_path"
}

need aws
need jq
need terraform
need base64
need shred

mkdir -p "$out_dir"
chmod 700 "$out_dir"

if [[ $# -eq 0 ]]; then
  mapfile -t dirs < <(default_dirs)
else
  dirs=("$@")
fi

for dir in "${dirs[@]}"; do
  [[ -d "$dir" ]] || { echo "not a directory: $dir" >&2; exit 1; }
  gen_one "$(cd "$dir" && pwd)"
done
