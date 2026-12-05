#!/usr/bin/env bash
# Draft preview of naza-couture.fr on the IONOS VPS (replaces Vercel previews). Run by
# .github/workflows/preview-server.yml over SSH from the unpacked bundle (/tmp/naza_preview/bundle)
# on every push to content-draft. Touches only the preview files:
#   /var/www/naza-preview                 -> symlink to the current preview build
#   /var/www/naza-preview-builds/<build>  last 3 builds
#   /etc/nginx/sites-available/preview.naza-couture.fr (+ symlink in sites-enabled)
#   /etc/letsencrypt/live/preview.naza-couture.fr
# Public but not indexed (X-Robots-Tag + robots.txt), like the Vercel previews were.
set -euo pipefail

HOST=preview.naza-couture.fr
SERVER_IP=87.106.25.155
ROOT_LINK=/var/www/naza-preview
BUILDS=/var/www/naza-preview-builds
KEEP=3
B="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE_CONF=/etc/nginx/sites-available/$HOST
SITE_LINK=/etc/nginx/sites-enabled/$HOST
CERT=/etc/letsencrypt/live/$HOST/fullchain.pem

SUDO=(); [[ $(id -u) == 0 ]] || SUDO=(sudo -n)
say() { printf '\n=== %s\n' "$*"; }
die() { printf '::error title=preview.sh::%s\n' "$*"; exit 1; }
ok() { printf '::notice title=preview.sh::%s\n' "$*"; }
have_cert() { "${SUDO[@]}" test -f "$CERT"; }

files() {
	say "Файлы предпросмотра → $ROOT_LINK"
	[[ -f $B/site.tar.gz ]] || die "нет site.tar.gz в бандле"
	if [[ -e $ROOT_LINK && ! -L $ROOT_LINK ]]; then die "$ROOT_LINK существует и это не наш symlink"; fi
	if [[ ! -d $BUILDS ]]; then
		"${SUDO[@]}" mkdir -p "$BUILDS"; "${SUDO[@]}" chown "$(id -un):$(id -gn)" "$BUILDS"
	fi
	local rel; rel="$BUILDS/$(date +%Y%m%d-%H%M%S)-${REVISION:-manual}"
	mkdir -p "$rel"
	tar -xzf "$B/site.tar.gz" -C "$rel"
	[[ -f $rel/index.html && -f $rel/ua/index.html ]] || die "в сборке нет index.html / ua/index.html"
	printf 'User-agent: *\nDisallow: /\n' > "$rel/robots.txt"
	echo "${REVISION:-manual}" > "$rel/REVISION.txt"
	find "$rel" -type d -exec chmod 755 {} + && find "$rel" -type f -exec chmod 644 {} +
	"${SUDO[@]}" ln -sfn "$rel" "$ROOT_LINK.tmp"
	"${SUDO[@]}" mv -Tf "$ROOT_LINK.tmp" "$ROOT_LINK"
	ls -1d "$BUILDS"/*/ 2>/dev/null | sort | head -n -"$KEEP" | while read -r old; do
		[[ "${old%/}" == "$(readlink "$ROOT_LINK")" ]] || rm -rf "$old"
	done
	ok "Предпросмотр: $(basename "$(readlink "$ROOT_LINK")")"
}

nginx_conf() {
	local src=$1
	if [[ -f $SITE_CONF ]] && ! grep -q 'managed by naza' "$SITE_CONF"; then
		die "$SITE_CONF уже кем-то настроен — не перезаписываю"
	fi
	local backup=""
	if [[ -f $SITE_CONF ]]; then backup=$(mktemp); "${SUDO[@]}" cat "$SITE_CONF" > "$backup"; fi
	"${SUDO[@]}" mkdir -p /var/www/letsencrypt
	"${SUDO[@]}" install -m 644 "$src" "$SITE_CONF"
	"${SUDO[@]}" ln -sfn "$SITE_CONF" "$SITE_LINK"
	if ! "${SUDO[@]}" nginx -t; then
		if [[ -n $backup ]]; then "${SUDO[@]}" install -m 644 "$backup" "$SITE_CONF"
		else "${SUDO[@]}" rm -f "$SITE_LINK" "$SITE_CONF"; fi
		die "конфиг nginx с ошибкой — вернул прежний"
	fi
	"${SUDO[@]}" systemctl reload nginx
	sleep 1
}

cert() {
	have_cert && return 0
	say "Сертификат для $HOST (HTTP-01)"
	local ip=""
	for _ in $(seq 1 30); do
		ip=$(getent ahostsv4 "$HOST" | awk 'NR==1{print $1}' || true)
		[[ $ip == "$SERVER_IP" ]] && break
		echo "ждём DNS ($HOST -> ${ip:-нет})"; sleep 10
	done
	[[ $ip == "$SERVER_IP" ]] || die "DNS $HOST не указывает на сервер — повтори позже"
	"${SUDO[@]}" certbot certonly --webroot -w /var/www/letsencrypt --cert-name "$HOST" -d "$HOST" \
		--non-interactive --agree-tos --keep-until-expiring --deploy-hook "systemctl reload nginx"
}

check() {
	local body
	for _ in 1 2 3 4 5; do
		body=$(curl -fsS --resolve "$HOST:443:127.0.0.1" "https://$HOST/" 2>/dev/null) && grep -qF "Naza Couture" <<<"$body" && break
		body=""; sleep 1
	done
	[[ -n $body ]] || die "https://$HOST/ не отдаёт главную"
	curl -fsS --resolve "$HOST:443:127.0.0.1" -o /dev/null -D - "https://$HOST/" | grep -qi '^x-robots-tag: noindex' \
		|| die "нет X-Robots-Tag: noindex"
	ok "https://$HOST/ отвечает (noindex)"
}

case "${1:-}" in
	preview)
		files
		if have_cert; then nginx_conf "$B/nginx-preview-https.conf"
		else nginx_conf "$B/nginx-preview-http.conf"; cert; nginx_conf "$B/nginx-preview-https.conf"; fi
		check ;;
	*) die "Usage: $0 preview" ;;
esac
