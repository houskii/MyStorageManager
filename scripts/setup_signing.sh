#!/bin/zsh
# 生成本机固定签名证书（自签名，只在这台电脑上用），放进单独的钥匙串，不动登录钥匙串。
# 签名身份固定后，重新构建、重新安装 App 不会让「完全磁盘访问」授权失效。
# 删除：security delete-keychain ~/Library/Keychains/msm-signing.keychain-db，再删 SIGN_DIR。
set -euo pipefail

NAME="MyStorageManager Local Signing"
SIGN_DIR="$HOME/Library/Application Support/MyStorageManager-signing"
KEYCHAIN="$HOME/Library/Keychains/msm-signing.keychain-db"
PASSWORD_FILE="$SIGN_DIR/keychain-password"

if [[ -f "$KEYCHAIN" ]]; then
  echo "签名钥匙串已存在：$KEYCHAIN"
  exit 0
fi

umask 077
mkdir -p "$SIGN_DIR"
/usr/bin/openssl rand -hex 24 > "$PASSWORD_FILE"
PASSWORD=$(<"$PASSWORD_FILE")

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" -out "$WORK/identity.p12" -passout pass:"$PASSWORD"

security create-keychain -p "$PASSWORD" "$KEYCHAIN"
# 不自动上锁：构建脚本每次会用密码文件解锁。
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null
echo "已生成签名证书「$NAME」：$KEYCHAIN"
