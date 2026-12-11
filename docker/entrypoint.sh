#!/bin/sh

if [ -z "$SNIKKET_DOMAIN" ]; then
  echo "Please provide SNIKKET_DOMAIN";
  exit 1;
fi

export SNIKKET_DOMAIN_ASCII=$(idn2 "$SNIKKET_DOMAIN")

if [ -z "$SNIKKET_ADMIN_EMAIL" ]; then
  echo "Please provide SNIKKET_ADMIN_EMAIL";
  exit 1;
fi

if [ -z "$SNIKKET_SMTP_URL" ]; then
	SNIKKET_SMTP_URL="smtp://localhost:1025/;no-tls"
fi

echo "$SNIKKET_SMTP_URL" | smtp-url-to-msmtp > /etc/msmtprc

echo "from snikket@$SNIKKET_DOMAIN_ASCII" >> /etc/msmtprc

unset SNIKKET_SMTP_URL

PUID=${PUID:=$(stat -c %u /snikket)}
PGID=${PGID:=$(stat -c %g /snikket)}

if [ "$PUID" != 0 ] && [ "$PGID" != 0 ]; then
	usermod  -o -u "$PUID" prosody
	groupmod -o -g "$PGID" prosody
fi

if ! test -d /snikket/prosody; then
	install -o prosody -g prosody -m 750 -d /snikket/prosody;
fi

chown -R prosody:prosody /var/spool/anacron /var/run/prosody /snikket/prosody /etc/prosody/certs

## Generate secret for coturn auth if necessary
if ! test -f /snikket/prosody/turn-auth-secret-v2; then
	head -c 32 /dev/urandom | base64 > /snikket/prosody/turn-auth-secret-v2;
fi

## Generate OAuth2 registration secret if necessary
if ! test -f /snikket/prosody/oauth2-registration-secret; then
	head -c 32 /dev/urandom | base64 > /snikket/prosody/oauth2-registration-secret;
fi

# COMPAT w/ alpha.20200513: remove older format
if test -f /snikket/prosody/turn-auth-secret; then
	rm /snikket/prosody/turn-auth-secret;
fi

# Migrate between storage backends if needed
# Note: this happens before we do any other operations that touch Prosody's
# data store, to ensure consistency.

if test "${SNIKKET_TWEAK_STORAGE:-files}" = "sqlite" && ! test -f /snikket/prosody/prosody.sqlite; then
	sed -i "s/SNIKKET_DOMAIN/$SNIKKET_DOMAIN/" /etc/prosody/migrator.cfg.lua
	# Convert into a temporary database, written without waiting for the disk
	# after every row, and rename it when it is complete and on disk
	rm -f /snikket/prosody/prosody.sqlite.new*
	if prosody-migrator files sqlite_new \
		&& lua5.4 -e 'local db = assert(require "lsqlite3".open("/snikket/prosody/prosody.sqlite.new")); assert(db:exec("PRAGMA journal_mode=DELETE") == 0); db:close()' \
		&& sync; then
		mv /snikket/prosody/prosody.sqlite.new /snikket/prosody/prosody.sqlite
		# Migration succeeded, delete leftovers
		find /snikket/prosody -mindepth 2 -maxdepth 3 -type f \( -name \*.dat -o -name \*.list -o -name \*.lidx \) -delete
		find /snikket/prosody -mindepth 1 -type d -empty -delete
	else
		# Migration failed, delete sqlite file and try again
		rm -fv /snikket/prosody/prosody.sqlite.new*
		exit 1
	fi
elif test "${SNIKKET_TWEAK_STORAGE:-files}" = "files" && test -f /snikket/prosody/prosody.sqlite; then
	sed -i "s/SNIKKET_DOMAIN/$SNIKKET_DOMAIN/" /etc/prosody/migrator.cfg.lua
	if prosody-migrator sqlite files; then
		# Migration succeeded, delete leftover database
		rm -fv /snikket/prosody/prosody.sqlite
	else
		# Migration failed, delete files and try again
		find /snikket/prosody -mindepth 2 -maxdepth 3 -type f \( -name \*.dat -o -name \*.list -o -name \*.lidx \) -delete
		find /snikket/prosody -mindepth 1 -type d -empty -delete
		exit 1
	fi
fi

if test -d /snikket/prosody/http_upload; then
	prosodyctl mod_migrate_http_upload "share.$SNIKKET_DOMAIN" "$SNIKKET_DOMAIN"
fi

# COMPAT: migrate from 0.12 series role storage
if ! test -d /snikket/prosody/*/account_roles; then
	prosodyctl mod_authz_internal migrate "$SNIKKET_DOMAIN"
fi

# Migrate from prosody:normal to prosody:registered
prosodyctl mod_migrate_snikket_roles migrate "$SNIKKET_DOMAIN"

# The rescan interval gives s6-svscan a finite poll timeout. Without one, 32-bit
# ARM under Docker's seccomp profile hits a glibc bug that makes ppoll() fail.
exec s6-svscan -t 60000 /etc/sv
