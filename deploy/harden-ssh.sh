#!/usr/bin/env bash
# Makes the crawl server reachable only over post-quantum SSH. Run as root; setup.sh calls it.
# Safe to rerun. Ubuntu's OpenSSH can't use ML-DSA keys, so this builds OpenSSH from source into
# /opt, then allows only ML-DSA-44/Ed25519 host and user keys, hybrid ML-KEM/sntrup key exchange
# and 256-bit ciphers, for ADMIN_USER and deploy only, and lets nothing else through the firewall.
# ADMIN_USER: the sudo user you log in as, not root. Defaults to whoever ran sudo.
# ADMIN_PUBKEY: that user's ssh-mldsa44-ed25519 public key. It replaces their other keys.
# Clients need OpenSSH 10.6 or newer. If you lose the key, use the host's rescue mode.
set -euo pipefail

# shellcheck source=openssh.env
. "$(dirname "$0")/openssh.env"
prefix="/opt/openssh-$OPENSSH_VERSION"
ADMIN_USER="${ADMIN_USER:-${SUDO_USER:-}}"

# Check everything before changing anything, so a mistake can't lock anyone out.
if [ "$(id -u)" != 0 ]; then echo "run as root" >&2; exit 1; fi
if [ -z "$ADMIN_USER" ] || [ "$ADMIN_USER" = root ] || ! id "$ADMIN_USER" >/dev/null 2>&1; then
  echo "set ADMIN_USER to the existing sudo user you log in as (not root)" >&2
  exit 1
fi
case "${ADMIN_PUBKEY:-}" in
  "ssh-mldsa44-ed25519 "*) ;;
  *) echo "ADMIN_PUBKEY must be an ssh-mldsa44-ed25519 public key (ssh-keygen -t mldsa44-ed25519, OpenSSH 10.6+)" >&2; exit 1 ;;
esac
if ! runuser -u "$ADMIN_USER" -- sudo -n true 2>/dev/null; then
  echo "$ADMIN_USER needs passwordless sudo, because their password gets locked" >&2
  exit 1
fi
if [ -s /home/deploy/.ssh/authorized_keys ] && grep -qv ' ssh-mldsa44-ed25519 ' /home/deploy/.ssh/authorized_keys; then
  echo "/home/deploy/.ssh/authorized_keys has keys other than ssh-mldsa44-ed25519; rerun setup.sh with an ML-DSA DEPLOY_PUBKEY" >&2
  exit 1
fi

# Ubuntu's package still provides the PAM config, the sshd user, the systemd units and the
# sshd_config that reads sshd_config.d; only its binaries go unused.
apt-get install -y -q openssh-server >/dev/null
if [ ! -x "$prefix/sbin/sshd" ]; then
  apt-get install -y -q build-essential zlib1g-dev libssl-dev libpam0g-dev
  build="$(mktemp -d)"
  curl -fsSL -o "$build/openssh.tar.gz" "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-$OPENSSH_VERSION.tar.gz"
  echo "$OPENSSH_SHA256  $build/openssh.tar.gz" | sha256sum -c --quiet -
  tar -xzf "$build/openssh.tar.gz" -C "$build"
  (
    cd "$build/openssh-$OPENSSH_VERSION"
    ./configure -q --prefix="$prefix" --sysconfdir=/etc/ssh --with-pam --with-privsep-path=/run/sshd \
      --with-pid-file=/run/sshd.pid --with-default-path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    make -s -j"$(nproc)"
    make -s install-nokeys
  )
  rm -rf "$build"
fi
ln -sfn "$prefix" /opt/openssh

[ -f /etc/ssh/ssh_host_mldsa44_ed25519_key ] || /opt/openssh/bin/ssh-keygen -q -t mldsa44-ed25519 -N '' -C '' -f /etc/ssh/ssh_host_mldsa44_ed25519_key

admin_home="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$admin_home/.ssh"
printf '%s\n' "$ADMIN_PUBKEY" > "$admin_home/.ssh/authorized_keys"
chown "$ADMIN_USER:$ADMIN_USER" "$admin_home/.ssh/authorized_keys"
chmod 600 "$admin_home/.ssh/authorized_keys"

# sshd uses the first value it reads, and these files come before Ubuntu's own.
cat > /etc/ssh/sshd_config.d/05-post-quantum.conf <<'CONF'
# Post-quantum only: hybrid ML-KEM/sntrup key exchange, ML-DSA-44/Ed25519 host and user keys,
# and 256-bit ciphers. Written by deploy/harden-ssh.sh.
HostKey /etc/ssh/ssh_host_mldsa44_ed25519_key
HostKeyAlgorithms ssh-mldsa44-ed25519
PubkeyAcceptedAlgorithms ssh-mldsa44-ed25519
HostbasedAcceptedAlgorithms ssh-mldsa44-ed25519
CASignatureAlgorithms ssh-mldsa44-ed25519
KexAlgorithms mlkem768x25519-sha256,mlkem768nistp256-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes256-ctr
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
CONF
cat > /etc/ssh/sshd_config.d/06-lockdown.conf <<CONF
# Key logins only, only for the accounts that need SSH, and nothing tunnelled through them.
# Written by deploy/harden-ssh.sh.
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers $ADMIN_USER deploy
AuthorizedKeysFile .ssh/authorized_keys
HostbasedAuthentication no
PermitEmptyPasswords no
DisableForwarding yes
PermitTunnel no
PermitUserRC no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
CONF
/opt/openssh/sbin/sshd -t

# Upstream sshd has no systemd socket activation, so it listens itself instead of ssh.socket.
mkdir -p /etc/systemd/system/ssh.service.d
cat > /etc/systemd/system/ssh.service.d/openssh.conf <<'CONF'
# OpenSSH built from source by deploy/harden-ssh.sh, for ML-DSA keys.
[Service]
ExecStartPre=
ExecStartPre=/opt/openssh/sbin/sshd -t
ExecStart=
ExecStart=/opt/openssh/sbin/sshd -D $SSHD_OPTS
ExecReload=
ExecReload=/opt/openssh/sbin/sshd -t
ExecReload=/bin/kill -HUP $MAINPID
CONF
systemctl daemon-reload
systemctl disable --now ssh.socket >/dev/null 2>&1 || true
systemctl mask ssh.socket >/dev/null 2>&1
systemctl enable ssh.service >/dev/null 2>&1
systemctl restart ssh.service

# The old host keys are no longer offered; keep them out of /etc/ssh.
install -d -m 700 /root/retired-ssh-host-keys
for f in /etc/ssh/ssh_host_{rsa,ecdsa,ed25519}_key{,.pub}; do
  if [ -f "$f" ]; then mv "$f" /root/retired-ssh-host-keys/; fi
done

passwd -q -l "$ADMIN_USER"
passwd -q -l root

apt-get install -y -q ufw >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 22/tcp comment ssh >/dev/null
ufw --force enable >/dev/null

echo
echo "SSH is post-quantum only. Put this in the SCRAPER_KNOWN_HOSTS secret, with the server's address first:"
echo "<address> $(cut -d' ' -f1,2 /etc/ssh/ssh_host_mldsa44_ed25519_key.pub)"
