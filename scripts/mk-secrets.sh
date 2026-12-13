#!/usr/bin/env bash
#
# Build the --extra-files tree for one rig: the XMRig API token, the MQTT
# broker password, and an optional console password for the administrator.
#
# Usage:  scripts/mk-secrets.sh <rig-name> [admin-login]
#
# admin-login is the rig's rig.admin.name. Left out, it is read from the
# flake (with the private folder, $RIG_PRIVATE or /etc/nixos-private, when
# there is one). The password hash is written to etc/<admin-login>.passwd,
# the one path the host reads.
#
# Writes secrets/<rig-name>/, which is gitignored and stays on this machine.
# Hand it to nixos-anywhere with --extra-files; it is copied to the root of
# the new system before first boot.
#
# Why not put these in the flake: everything in /nix/store is world-readable,
# so a token or a password hash written into a .nix file is published to every
# local user on every rig, and baked into every build.

set -euo pipefail

RIG="${1:-}"
if [ -z "$RIG" ]; then
  echo "usage: $0 <rig-name> [admin-login]" >&2
  echo >&2
  echo "  e.g. $0 wolf-rig   (matches a nixosConfigurations entry)" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/secrets/$RIG"

ADMIN="${2:-}"
if [ -z "$ADMIN" ]; then
  private="${RIG_PRIVATE:-/etc/nixos-private}"
  override=()
  if [ -d "$private/.git" ]; then
    override=(--override-input private "git+file://$private")
  elif [ -d "$private" ]; then
    override=(--override-input private "path:$private")
  fi
  if ! ADMIN="$(nix --extra-experimental-features 'nix-command flakes' eval --raw \
        "$ROOT#nixosConfigurations.$RIG.config.rig.admin.name" "${override[@]}" 2>/dev/null)" \
     || [ -z "$ADMIN" ]; then
    echo "ERROR: could not read rig.admin.name of '$RIG' from the flake." >&2
    echo "       Pass the login as the second argument: $0 $RIG <admin-login>" >&2
    exit 1
  fi
fi
case "$ADMIN" in
  *[!a-z0-9_-]*|-*) echo "ERROR: '$ADMIN' is not a login name." >&2; exit 1 ;;
esac

if [ -e "$DIR" ]; then
  echo "ERROR: $DIR already exists." >&2
  echo "       Delete it if you really mean to issue new credentials — the" >&2
  echo "       token in there is the one Home Assistant is configured with." >&2
  exit 1
fi

# --------------------------------------------------------------------------
# Directory modes are not cosmetic here.
#
# nixos-anywhere ships this tree as `tar -C <dir> -cpf- . | tar -C /mnt -xf-`,
# and GNU tar applies the archived mode to directories that already exist at
# the destination. A 0700 on this directory would therefore land on /mnt —
# i.e. the new system's / — and a 0700 on etc/ would land on /etc. Both are
# how you get an unbootable or unloggable machine.
#
# So: directories 0755 (what NixOS ships anyway), secrecy on the files only.
# --------------------------------------------------------------------------
# Checked before anything is written. `openssl passwd -6` is OpenSSL-only:
# LibreSSL -- which is what /usr/bin/openssl is on macOS, and this script is
# meant to run from any workstation -- rejects -5 and -6. Discovering that at
# the prompt would abort the run with two secrets already on disk.
if ! printf 'x' | openssl passwd -6 -stdin >/dev/null 2>&1; then
  echo "ERROR: this openssl cannot do 'passwd -6' (LibreSSL, most likely)." >&2
  echo "       Install OpenSSL, or run this on the rig itself." >&2
  exit 1
fi

# Anything that fails from here on must leave nothing behind. Half a tree is
# worse than none: the guard above would then refuse to regenerate it, while
# the token already exists on disk without ever having
# been printed -- credentials nobody has and nobody can reissue.
cleanup() {
  [ -n "${COMPLETE:-}" ] || rm -rf "$DIR"
}
trap cleanup EXIT

mkdir -p "$DIR/etc/xmrig" "$DIR/etc/mqtt" "$DIR/etc/beszel"
chmod 755 "$DIR" "$DIR/etc" "$DIR/etc/xmrig" "$DIR/etc/mqtt" "$DIR/etc/beszel"

# --------------------------------------------------------------------------
# XMRig HTTP API bearer token. One per rig: a shared token means one leak
# reaches the whole fleet, and Home Assistant needs a distinct secret per
# entity anyway.
# --------------------------------------------------------------------------
TOKEN="$(openssl rand -hex 24)"
printf '%s' "$TOKEN" > "$DIR/etc/xmrig/token"
chmod 600 "$DIR/etc/xmrig/token"

# --------------------------------------------------------------------------
# MQTT broker password.
#
# Asked for rather than generated, unlike the token above, and that is the whole
# difference: this one credential belongs to the broker, not to the rig. One
# account (`miner`) on the Mosquitto add-on serves the whole fleet, so a value
# invented here would be a value the broker rejects — and the symptom is a rig
# that boots, mines, and is simply never seen by Home Assistant.
#
# Type the same string for every rig. It is not echoed, so it is asked twice.
# --------------------------------------------------------------------------
echo
echo "--------------------------------------------------------------"
echo " MQTT password for user 'miner' on $RIG"
echo
echo " Shared by every rig — this is the password already set on the"
echo " Mosquitto add-on, not a new one. Empty means this rig will not"
echo " announce itself to Home Assistant over MQTT."
echo "--------------------------------------------------------------"

MQTT_SET=
while true; do
  read -rsp "MQTT password (empty to skip): " mq1; echo
  if [ -z "$mq1" ]; then
    echo "  -> skipped; no /etc/mqtt/password on this rig."
    break
  fi
  read -rsp "Repeat it: " mq2; echo
  if [ "$mq1" = "$mq2" ]; then
    printf '%s' "$mq1" > "$DIR/etc/mqtt/password"
    chmod 600 "$DIR/etc/mqtt/password"
    MQTT_SET=1
    break
  fi
  echo "  Passwords did not match. Try again." >&2
done
unset mq1 mq2

# --------------------------------------------------------------------------
# Beszel Hub Universal Token (optional).
# --------------------------------------------------------------------------
echo
echo "--------------------------------------------------------------"
echo " Beszel Universal Token for $RIG"
echo
echo " Optional: enables outbound WebSocket registration with Beszel Hub"
echo " when rig.modules.beszel is enabled."
echo "--------------------------------------------------------------"

BESZEL_SET=
read -rsp "Beszel Universal Token (empty to skip): " bt1; echo
if [ -n "$bt1" ]; then
  printf 'TOKEN=%s\n' "$bt1" > "$DIR/etc/beszel/token.env"
  chmod 600 "$DIR/etc/beszel/token.env"
  BESZEL_SET=1
else
  echo "  -> skipped; no /etc/beszel/token.env on this rig."
fi
unset bt1

# --------------------------------------------------------------------------
# Console password for the administrator.
#
# The account is in wheel with passwordless sudo, so this is a root password in
# effect. Skipping it is a legitimate choice — it just means an SSH key is the
# only way in, with no console fallback if the network does not come up.
#
# `!` is the locked-account marker: a valid value for /etc/shadow that no
# password matches. Writing the file either way keeps
# `warning: password file does not exist` out of every rebuild.
# --------------------------------------------------------------------------
echo
echo "--------------------------------------------------------------"
echo " Console password for '$ADMIN' on $RIG"
echo
echo " $ADMIN is in wheel with passwordless sudo. Leaving this empty"
echo " means SSH keys are the only way in, with no console fallback."
echo "--------------------------------------------------------------"

HASH='!'
while true; do
  read -rsp "Password for '$ADMIN' (empty to skip): " pw1; echo
  if [ -z "$pw1" ]; then
    echo "  -> skipped; SSH key only."
    break
  fi
  read -rsp "Repeat it: " pw2; echo
  if [ "$pw1" = "$pw2" ]; then
    # Piped, never passed as an argument: argv is world-readable through
    # /proc/<pid>/cmdline for as long as the process runs.
    HASH="$(printf '%s' "$pw1" | openssl passwd -6 -stdin)"
    echo "  -> will be set at install time."
    break
  fi
  echo "  Passwords did not match. Try again." >&2
done
unset pw1 pw2

printf '%s\n' "$HASH" > "$DIR/etc/$ADMIN.passwd"
chmod 600 "$DIR/etc/$ADMIN.passwd"

COMPLETE=1

cat <<EOF

Wrote $DIR
  etc/xmrig/token       0600  XMRig API bearer token
  etc/mqtt/password     0600  $([ -n "$MQTT_SET" ] && echo "MQTT password for user 'miner'" || echo 'not written (rig will not announce itself)')
  etc/beszel/token.env  0600  $([ -n "$BESZEL_SET" ] && echo "Beszel Hub Universal Token" || echo 'not written (Beszel agent stays idle)')
  etc/$ADMIN.passwd  0600  $([ "$HASH" = '!' ] && echo 'locked (no console password)' || echo 'SHA-512 crypt hash')

Install with:

  nix run github:nix-community/nixos-anywhere -- \\
    --flake .#$RIG \\
    --target-host <user>@<rig-ip> \\
    --extra-files $DIR \\
    --no-substitute-on-destination

Home Assistant: add the rig in Settings -> Devices & Services -> XMRig and
paste this into the form (the integration stores them in the config
entry, there is no secrets.yaml key to add):

  Access token      $TOKEN

The rig's power buttons and its presence need nothing pasted anywhere: with
the MQTT password in place it publishes its own Home Assistant device on
first boot, and the buttons, the state sensor and the MAC used to wake it
come with it. Watch it arrive with:

  mosquitto_sub -h <broker> -u miner -P <password> -t 'rig/#' -v

EOF
