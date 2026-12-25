#!/usr/bin/env bash
# 步骤 5：客户端证书的 PKI——根 CA、三个中间 CA（admin / signing / attest）和三张叶子——
# 以及 setup 要钉的 allowed_client_ca（根证书 DER 的一行 base64）。plan.md 第 5 条，
# 命令和验证照 docs/mainnet-node-setup.md 第 3 节（10 年 CA 和证书）。
#
# $out_dir/cert/ 下已经有完整的一套时只校验、不重新生成：换了根证书，已有的 setup 和 gateway 就都对不上。
# 根私钥只留在这个目录里（0700），不上传到任何实例。
#
# 用法: gen-certs.sh -c CONFIG
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: gen-certs.sh -c CONFIG\n'; }
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done
cfg_load "${CONFIG:-$(default_config)}"

CERT="$(cfg cert_dir)"
SIGNER_ADMIN="$(cfg host_bin_dir)/signer-admin"
[ -x "$SIGNER_ADMIN" ] || die "找不到 signer-admin: $SIGNER_ADMIN"$'\n'"  → 先运行 build 步骤: $SCRIPT_DIR/build.sh -c $CONFIG"
need_cmd openssl "apt 包 openssl（check-build-env 步骤会装）"
umask 077

PKI_FILES=(
  root-ca-key.pem root-ca.pem
  admin-ca.pem admin-ca-key.pem signing-ca.pem signing-ca-key.pem attest-ca.pem attest-ca-key.pem
  admin-client.pem admin-client-key.pem client.pem client-key.pem attest-client.pem attest-client-key.pem
)

# generate_pki 目录：在这个（空的）目录里生成整套 PKI。根 3650 天；中间 CA 和叶子用 -valid 87600h，
# 签发工具会把 NotAfter 截到签发者的到期时间。管理叶子只能由 admin 中间 CA 签，签名叶子由 signing，
# attest-only 叶子由 attest。
generate_pki() {
  local d=$1 role
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$d/root-ca-key.pem" ||
    die "生成根私钥失败"
  openssl req -x509 -new -sha256 -days 3650 -key "$d/root-ca-key.pem" -subj "/CN=signer client root CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:1" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$d/root-ca.pem" || die "生成根证书失败"
  for role in admin signing attest; do
    "$SIGNER_ADMIN" issue-client-cert -ca-cert "$d/root-ca.pem" -ca-key "$d/root-ca-key.pem" \
      -make-intermediate "$role" -name "$role" -out "$d" -valid 87600h || die "签发中间 CA 失败: $role"
  done
  "$SIGNER_ADMIN" issue-client-cert -ca-cert "$d/admin-ca.pem" -ca-key "$d/admin-ca-key.pem" \
    -role admin -name admin-client -out "$d" -valid 87600h || die "签发 admin-client 失败"
  "$SIGNER_ADMIN" issue-client-cert -ca-cert "$d/signing-ca.pem" -ca-key "$d/signing-ca-key.pem" \
    -role signing -name client -out "$d" -valid 87600h || die "签发 client 失败"
  "$SIGNER_ADMIN" issue-client-cert -ca-cert "$d/attest-ca.pem" -ca-key "$d/attest-ca-key.pem" \
    -role attest -name attest-client -out "$d" -valid 87600h || die "签发 attest-client 失败"
}

# verify_pki 目录：docs/mainnet-node-setup.md 第 3 节的验证。任何一条不过就停下。
verify_pki() {
  local d=$1 role leaf a b
  [ -d "$d" ] || die "PKI 目录不存在: $d"
  [ "$(stat -c '%a' "$d")" = 700 ] || die "PKI 目录的权限应当是 700: $d"
  [ "$(stat -c '%a' "$d/root-ca-key.pem")" = 600 ] || die "根私钥的权限应当是 600: $d/root-ca-key.pem"
  openssl verify -CAfile "$d/root-ca.pem" "$d/root-ca.pem" || die "根证书自校验失败: $d/root-ca.pem"
  openssl x509 -in "$d/root-ca.pem" -checkend $((3640 * 86400)) -noout ||
    die "根证书的剩余有效期不足 3640 天: $d/root-ca.pem"
  for role in admin signing attest; do
    case "$role" in admin) leaf=admin-client ;; signing) leaf=client ;; attest) leaf=attest-client ;; esac
    [ "$(stat -c '%a' "$d/$role-ca-key.pem")" = 600 ] || die "中间 CA 私钥的权限应当是 600: $d/$role-ca-key.pem"
    openssl verify -CAfile "$d/root-ca.pem" "$d/$role-ca.pem" || die "中间 CA 校验失败: $role"
    openssl x509 -in "$d/$role-ca.pem" -noout -issuer | grep -F 'signer client root CA' >/dev/null ||
      die "中间 CA 的签发者不是「signer client root CA」: $d/$role-ca.pem"
    openssl x509 -in "$d/$role-ca.pem" -checkend $((3640 * 86400)) -noout ||
      die "中间 CA 的剩余有效期不足 3640 天: $d/$role-ca.pem"
    [ "$(grep -c 'BEGIN CERTIFICATE' "$d/$leaf.pem")" = 2 ] ||
      die "$leaf.pem 应当恰好含 2 张证书（叶子 + 中间 CA）: $d/$leaf.pem"
    [ "$(stat -c '%a' "$d/$leaf-key.pem")" = 600 ] || die "叶子私钥的权限应当是 600: $d/$leaf-key.pem"
    openssl verify -purpose sslclient -CAfile "$d/root-ca.pem" -untrusted "$d/$role-ca.pem" "$d/$leaf.pem" ||
      die "叶子证书校验失败: $leaf"
    openssl x509 -in "$d/$leaf.pem" -checkend $((3640 * 86400)) -noout ||
      die "叶子证书的剩余有效期不足 3640 天: $d/$leaf.pem"
    a="$(openssl pkey -in "$d/$leaf-key.pem" -pubout -outform PEM 2>/dev/null | sha256sum | cut -d' ' -f1)"
    b="$(openssl x509 -in "$d/$leaf.pem" -pubkey -noout 2>/dev/null | sha256sum | cut -d' ' -f1)"
    [ -n "$a" ] && [ "$a" = "$b" ] || die "$leaf-key.pem 与 $leaf.pem 不是一对"
    log_info "证书校验通过: $leaf（由 $role 中间 CA 签发，到期 $(openssl x509 -in "$d/$leaf.pem" -noout -enddate | cut -d= -f2)）"
  done
}

# write_allowed_ca：根证书的 DER 编成一行 base64，就是 setup 里的 allowed_client_ca。
write_allowed_ca() {
  local b64 fp der_sha
  der_sha="$(openssl x509 -in "$CERT/root-ca.pem" -outform DER | sha256sum | cut -d' ' -f1)"
  b64="$(openssl x509 -in "$CERT/root-ca.pem" -outform DER | base64 -w0)"
  [ "$(printf '%s' "$b64" | base64 -d | sha256sum | cut -d' ' -f1)" = "$der_sha" ] ||
    die "allowed_client_ca 回解之后与根证书不一致"
  fp="$(openssl x509 -in "$CERT/root-ca.pem" -noout -fingerprint -sha256 | cut -d= -f2)"
  printf '%s\n' "$b64" | put_file 0644 "$CERT/allowed_client_ca.txt"
  log_ok "根证书 SHA-256 指纹: $fp"
}

missing=()
for f in "${PKI_FILES[@]}"; do
  [ -s "$CERT/$f" ] || missing+=("$f")
done

if [ "${#missing[@]}" -eq 0 ]; then
  verify_pki "$CERT"
  write_allowed_ca
  log_ok "PKI 已存在且校验通过，没有重新生成: $CERT"
  exit 0
fi

if [ -d "$CERT" ] && [ -n "$(ls -A "$CERT")" ]; then
  ts="$(timestamp)"
  confirm "$CERT 里已有一部分文件，但不完整（缺: ${missing[*]}）。把现有内容整体移到 $CERT.partial-$ts/ 后重新生成一套？" ||
    die "已取消，$CERT 没有改动。把不完整的文件移走后重跑"
  mv "$CERT" "$CERT.partial-$ts"
  log_info "原有内容已移到: $CERT.partial-$ts"
fi

# 先在旁边的目录里生成并校验，通过后再整体改名就位，cert/ 里不会出现半套。
tmp="$OUT_DIR/.cert-new-$$"
mkdir -m 700 "$tmp"
generate_pki "$tmp"
verify_pki "$tmp"
mv "$tmp" "$CERT"
log_ok "已生成 PKI: $CERT"
write_allowed_ca
log_note "根私钥 $CERT/root-ca-key.pem 只留在这台机器上，不要上传到实例"
log_note "gateway 用签名叶子 client.pem / client-key.pem；signer-admin 用管理叶子 admin-client.pem / admin-client-key.pem"
