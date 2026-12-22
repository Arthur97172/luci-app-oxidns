#!/bin/sh

set -eu

json_ok() {
	node -e "const v=JSON.parse(require('fs').readFileSync(0,'utf8')); if (!($1)) process.exit(1);"
}

tar_has_member() {
	tar -tzf "$1" | awk -v member="$2" '
		{
			path = $0;
			sub(/^\.\//, "", path);
			sub(/\/$/, "", path);
			if (path == member)
				found = 1;
		}
		END { exit found ? 0 : 1 }
	'
}

tar_member_contains() {
	tar -xOzf "$1" "$2" 2>/dev/null | grep -q "$3"
}

apk_data_has_checksum() {
	gzip -dc "$1" | grep -q 'APK-TOOLS.checksum.SHA1='
}

tar_nested_has_member() {
	outer="$1"
	inner="$2"
	member="$3"
	nested="$(mktemp "${TMPDIR:-/tmp}/luci-app-oxidns-nested.XXXXXX")"
	if ! tar -xOf "$outer" "$inner" > "$nested" 2>/dev/null &&
		! tar -xOf "$outer" "./$inner" > "$nested" 2>/dev/null; then
		rm -f "$nested"
		return 1
	fi

	if tar -tzf "$nested" | awk -v member="$member" '
		{
			path = $0;
			sub(/^\.\//, "", path);
			if (path == member)
				found = 1;
		}
		END { exit found ? 0 : 1 }
	'; then
		rm -f "$nested"
		return 0
	fi

	rm -f "$nested"
	return 1
}

assert_unsafe_upload_rejected() {
	upload="$1"
	printf '{"path":"%s"}' "$upload" |
		root/usr/libexec/rpcd/luci.oxidns call core_upload_install |
		json_ok "v.ok === false && v.code === 'uploaded_archive_unsafe'"
}

INIT_STUB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-init-stub.XXXXXX")"
printf '#!/bin/sh\nsleep 30\n' > "$INIT_STUB_DIR/oxidns"
: > "$INIT_STUB_DIR/config.yaml"
chmod 755 "$INIT_STUB_DIR/oxidns"
# Drive start_service from the real init script and record the procd params it sets.
printf '%s\n' \
	'set -eu' \
	'PROCD_ARGS="'"$INIT_STUB_DIR"'/procd-args"' \
	'config_load() { :; }' \
	'config_get() { case "$1" in CONFIG_PATH) CONFIG_PATH="'"$INIT_STUB_DIR"'/config.yaml" ;; WORKING_DIR) WORKING_DIR="'"$INIT_STUB_DIR"'" ;; esac; }' \
	'config_get_bool() { eval "$1=\$FAKE_UCI_VALUE"; }' \
	'procd_open_instance() { :; }' \
	'procd_close_instance() { :; }' \
	'procd_set_param() { printf "%s\n" "$*" >> "$PROCD_ARGS"; }' \
	'. "'"$PWD"'/root/etc/init.d/oxidns"' \
	'PROG="'"$INIT_STUB_DIR"'/oxidns"' \
	'start_service' > "$INIT_STUB_DIR/drive.sh"
INIT_STUB_ARGS="$INIT_STUB_DIR/procd-args"
init_log_destination_args() {
	: > "$INIT_STUB_ARGS"
	FAKE_UCI_VALUE="$1" /bin/sh "$INIT_STUB_DIR/drive.sh"
}
init_log_destination_args 1
grep -qx 'stdout 1' "$INIT_STUB_ARGS"
grep -qx 'stderr 1' "$INIT_STUB_ARGS"
init_log_destination_args 0
grep -qx 'stdout 0' "$INIT_STUB_ARGS"
grep -qx 'stderr 0' "$INIT_STUB_ARGS"
rm -rf "$INIT_STUB_DIR"

scripts/check.sh
scripts/service-check.sh

root/usr/libexec/rpcd/luci.oxidns list | json_ok "'status' in v && 'core_install' in v && 'core_reinstall' in v && 'core_update' in v && 'core_upload_install' in v && 'core_webui_install' in v && 'core_progress' in v && 'core_remove' in v && 'logs_recent' in v && 'logs_path_read' in v && 'logs_path_save' in v && 'settings_read' in v && 'config_read' in v && 'config_schema' in v && 'config_plugin_types' in v && 'config_save' in v && 'dns_integration_status' in v && 'dns_integration_enable' in v && 'dns_integration_disable' in v && !('config_basic_read' in v) && !('config_basic_save' in v)"
root/usr/libexec/rpcd/luci.oxidns call status | json_ok "v.ok === true && v.core && v.core.installed === false && v.webui && v.webui.installed === false && typeof v.webui.url === 'string' && typeof v.webui.local_only === 'boolean' && typeof v.webui.wildcard === 'boolean' && !('api' in v) && !('api_base_url' in v) && !('package' in v) && !('package_manager' in v)"
root/usr/libexec/rpcd/luci.oxidns call dns_integration_status | json_ok "v.ok === true && v.supported === false && v.managed === false && v.can_enable === false && v.can_disable === false && v.message === 'dnsmasq is not available'"
TARGET_FAKE_BIN="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-target-fake-bin.XXXXXX")"
TARGET_CASES="$(mktemp "${TMPDIR:-/tmp}/oxidns-target-cases.XXXXXX")"
cat > "$TARGET_FAKE_BIN/uname" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-m" ]; then
	printf '%s\n' "${FAKE_UNAME_M:?}"
	exit 0
fi
exec /usr/bin/uname "$@"
EOF
chmod 755 "$TARGET_FAKE_BIN/uname"
node -e "const data=JSON.parse(require('fs').readFileSync('root/usr/share/oxidns/targets.json','utf8')); for (const target of data.targets) for (const arch of target.uname_arches) console.log(arch + ' ' + target.rust_target);" > "$TARGET_CASES"
while read -r TARGET_ARCH TARGET_RUST; do
	PATH="$TARGET_FAKE_BIN:$PATH" FAKE_UNAME_M="$TARGET_ARCH" OXIDNS_TARGETS_FILE="$PWD/root/usr/share/oxidns/targets.json" \
		root/usr/libexec/rpcd/luci.oxidns call status |
		json_ok "v.ok === true && v.core && v.core.target === '$TARGET_RUST'"
done < "$TARGET_CASES"
rm -rf "$TARGET_FAKE_BIN"
rm -f "$TARGET_CASES"
root/usr/libexec/rpcd/luci.oxidns call core_progress | json_ok "v.ok === true && typeof v.text === 'string'"
root/usr/libexec/rpcd/luci.oxidns call core_reinstall | json_ok "v.ok === false && v.code === 'core_not_installed'"
root/usr/libexec/rpcd/luci.oxidns call core_update | json_ok "v.ok === false && v.code === 'core_not_installed'"
root/usr/libexec/rpcd/luci.oxidns call core_webui_install | json_ok "v.ok === false && v.code === 'core_not_installed'"
printf '%s' '{"path":"/etc/passwd"}' | root/usr/libexec/rpcd/luci.oxidns call core_upload_install | json_ok "v.ok === false && v.code === 'invalid_upload_path'"
LOCK_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-lock-test.XXXXXX")"
mkdir -p "$LOCK_TEST_DIR/luci-oxidns/core-operation.lock"
printf '%s\n' "$$" > "$LOCK_TEST_DIR/luci-oxidns/core-operation.lock/pid"
TMPDIR="$LOCK_TEST_DIR" root/usr/libexec/rpcd/luci.oxidns call core_reinstall | json_ok "v.ok === false && v.code === 'core_operation_busy'"
TMPDIR="$LOCK_TEST_DIR" root/usr/libexec/rpcd/luci.oxidns call core_update | json_ok "v.ok === false && v.code === 'core_operation_busy'"
TMPDIR="$LOCK_TEST_DIR" root/usr/libexec/rpcd/luci.oxidns call core_webui_install | json_ok "v.ok === false && v.code === 'core_operation_busy'"
rm -rf "$LOCK_TEST_DIR"
eval "$(sed -n '/^version_is_newer()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
version_is_newer v1.7.0 1.6.1
! version_is_newer v1.6.1 1.6.1
! version_is_newer v1.6.1 1.7.0
version_is_newer v1.7.0 v1.7.0-rc1
! version_is_newer v1.7.0-rc1 v1.7.0
version_is_newer 1.7.0+build 1.6.1
! version_is_newer dev 1.6.1
# Pre-release identifiers compare by numeric segments, so rc.10 is newer than
# rc.9 and a numeric identifier sorts below an alphanumeric one.
version_is_newer 1.7.0-rc.10 1.7.0-rc.9
! version_is_newer 1.7.0-rc.9 1.7.0-rc.10
! version_is_newer 1.7.0-rc.2 1.7.0-rc.10
version_is_newer 1.7.0-rc.10.1 1.7.0-rc.10
! version_is_newer 1.7.0-rc.10 1.7.0-rc.10.1
version_is_newer 1.7.0-rc.beta 1.7.0-rc.1
! version_is_newer 1.7.0-rc.1 1.7.0-rc.beta

# Release assets must be selected by name and read from that same asset. A
# binding missing an optional field must not shift the rows of the other
# fields, which used to make the installer download another asset.
ASSET_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-asset-test.XXXXXX")"
cat > "$ASSET_TEST_DIR/jsonfilter" <<'EOF'
#!/usr/bin/env node
'use strict';
const fs = require('fs');
const args = process.argv.slice(2);
let expr = '';
let file = '';
for (let i = 0; i < args.length; i++) {
	if (args[i] === '-e')
		expr = args[++i];
	else if (args[i] === '-i')
		file = args[++i];
	else if (args[i] === '-t')
		expr = args[++i];
}
let doc;
try {
	doc = JSON.parse(fs.readFileSync(file, 'utf8'));
}
catch (error) {
	process.exit(1);
}
function emit(value) {
	if (value === undefined || value === null)
		return;
	process.stdout.write((typeof value === 'string' ? value : JSON.stringify(value)) + '\n');
}
let match = expr.match(/^@\.assets\[\*\]\.(.+)$/);
if (match) {
	// Real jsonfilter emits nothing for an element that lacks the field.
	if (Array.isArray(doc.assets)) {
		for (const asset of doc.assets) {
			if (asset && typeof asset === 'object' && match[1] in asset)
				emit(asset[match[1]]);
		}
	}
	process.exit(0);
}
match = expr.match(/^@\.assets\[(\d+)\]\.(.+)$/);
if (match) {
	const asset = Array.isArray(doc.assets) ? doc.assets[Number(match[1])] : undefined;
	if (!asset || !(match[2] in asset))
		process.exit(1);
	emit(asset[match[2]]);
	process.exit(0);
}
const value = expr.replace(/^@\.?/, '').split('.').reduce(
	(current, key) => (current && typeof current === 'object') ? current[key] : undefined,
	doc);
if (value === undefined)
	process.exit(1);
emit(value);
EOF
chmod 755 "$ASSET_TEST_DIR/jsonfilter"
cat > "$ASSET_TEST_DIR/release.json" <<'EOF'
{
  "tag_name": "v1.2.3",
  "assets": [
    {"name": "oxidns-a.tar.gz", "browser_download_url": "https://example.invalid/a", "size": 10},
    {"name": "oxidns-b.tar.gz", "browser_download_url": "https://example.invalid/b", "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "size": 20},
    {"name": "oxidns-c.tar.gz", "browser_download_url": "https://example.invalid/c", "size": 30}
  ]
}
EOF
eval "$(sed -n '/^select_release_asset()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
TMP_ROOT="$ASSET_TEST_DIR/tmp"
mkdir -p "$TMP_ROOT"
PATH="$ASSET_TEST_DIR:$PATH" select_release_asset "$ASSET_TEST_DIR/release.json" oxidns-b.tar.gz
test "$SELECT_TAG" = "v1.2.3"
test "$SELECT_ASSET_NAME" = "oxidns-b.tar.gz"
test "$SELECT_URL" = "https://example.invalid/b"
test "$SELECT_SHA256" = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
test "$SELECT_SIZE" = "20"
! PATH="$ASSET_TEST_DIR:$PATH" select_release_asset "$ASSET_TEST_DIR/release.json" oxidns-missing.tar.gz
rm -rf "$ASSET_TEST_DIR"

# procd exits 0 for a service that is registered but has no running
# instance, so the dnsmasq check must read the status text just as the OxiDNS
# service check does.
DNSMASQ_STATUS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-dnsmasq-status.XXXXXX")"
cat > "$DNSMASQ_STATUS_DIR/init" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_DNSMASQ_STATE:-}"
exit "${FAKE_DNSMASQ_RC:-3}"
EOF
chmod 755 "$DNSMASQ_STATUS_DIR/init"
cat > "$DNSMASQ_STATUS_DIR/pgrep" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "$DNSMASQ_STATUS_DIR/pgrep"
eval "$(sed -n '/^dnsmasq_running()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
PATH="$DNSMASQ_STATUS_DIR:$PATH" FAKE_DNSMASQ_STATE=running FAKE_DNSMASQ_RC=0 \
	OXIDNS_DNSMASQ_INIT="$DNSMASQ_STATUS_DIR/init" dnsmasq_running
! PATH="$DNSMASQ_STATUS_DIR:$PATH" FAKE_DNSMASQ_STATE='active with no instances' FAKE_DNSMASQ_RC=0 \
	OXIDNS_DNSMASQ_INIT="$DNSMASQ_STATUS_DIR/init" dnsmasq_running
! PATH="$DNSMASQ_STATUS_DIR:$PATH" FAKE_DNSMASQ_STATE='' FAKE_DNSMASQ_RC=3 \
	OXIDNS_DNSMASQ_INIT="$DNSMASQ_STATUS_DIR/init" dnsmasq_running
rm -rf "$DNSMASQ_STATUS_DIR"
eval "$(sed -n '/^bundle_includes_webui()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
eval "$(sed -n '/^webui_install_bundle()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
eval "$(sed -n '/^dir_has_files()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
eval "$(sed -n '/^stage_webui_files()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
eval "$(sed -n '/^install_staged_webui()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
eval "$(sed -n '/^install_core_files()/,/^}/p' root/usr/libexec/rpcd/luci.oxidns)"
bundle_includes_webui full
bundle_includes_webui standard
! bundle_includes_webui minimal
! bundle_includes_webui ""
! bundle_includes_webui custom
test "$(webui_install_bundle full minimal)" = "full"
test "$(webui_install_bundle standard minimal)" = "standard"
test "$(webui_install_bundle minimal standard)" = "standard"
test "$(webui_install_bundle minimal full)" = "full"
test "$(webui_install_bundle minimal minimal)" = "standard"
test "$(webui_install_bundle '' '')" = "standard"
test "$(webui_install_bundle custom full)" = "full"
WEBUI_HELPER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-webui-helper.XXXXXX")"
mkdir -p "$WEBUI_HELPER_DIR/source/sub" "$WEBUI_HELPER_DIR/empty"
printf 'asset' > "$WEBUI_HELPER_DIR/source/sub/app.js"
dir_has_files "$WEBUI_HELPER_DIR/source"
! dir_has_files "$WEBUI_HELPER_DIR/empty"
! dir_has_files "$WEBUI_HELPER_DIR/missing"
stage_webui_files "$WEBUI_HELPER_DIR/source" "$WEBUI_HELPER_DIR/stage"
test -f "$WEBUI_HELPER_DIR/stage/sub/app.js"
! stage_webui_files "$WEBUI_HELPER_DIR/empty" "$WEBUI_HELPER_DIR/empty-stage"
test ! -e "$WEBUI_HELPER_DIR/empty-stage"
WEBUI_DIR="$WEBUI_HELPER_DIR/webui"
mkdir -p "$WEBUI_DIR"
printf 'old' > "$WEBUI_DIR/old.txt"
stage_webui_files "$WEBUI_HELPER_DIR/source" "$WEBUI_HELPER_DIR/stage2"
install_staged_webui "$WEBUI_HELPER_DIR/stage2"
test -f "$WEBUI_DIR/sub/app.js"
test ! -e "$WEBUI_DIR/old.txt"
! install_staged_webui "$WEBUI_HELPER_DIR/missing-stage"
test -f "$WEBUI_DIR/sub/app.js"
OXIDNS_BIN="$WEBUI_HELPER_DIR/bin/oxidns"
WORKING_DIR="$WEBUI_HELPER_DIR/work"
core_progress_command() { :; }
mkdir -p "$(dirname "$OXIDNS_BIN")" "$WORKING_DIR" "$WEBUI_DIR"
printf 'old-core' > "$OXIDNS_BIN"
printf 'new-core' > "$WEBUI_HELPER_DIR/new-oxidns"
stage_webui_files "$WEBUI_HELPER_DIR/source" "$WEBUI_HELPER_DIR/stage3"
install_core_files "$WEBUI_HELPER_DIR/new-oxidns" "$WEBUI_HELPER_DIR/stage3"
test "$(cat "$OXIDNS_BIN")" = "new-core"
test -f "$WEBUI_DIR/sub/app.js"
printf 'old-core-2' > "$OXIDNS_BIN"
! install_core_files "$WEBUI_HELPER_DIR/new-oxidns" "$WEBUI_HELPER_DIR/missing-stage"
test "$(cat "$OXIDNS_BIN")" = "old-core-2"
test -f "$WEBUI_DIR/sub/app.js"
test -z "$(find "$(dirname "$OXIDNS_BIN")" -name '.oxidns.previous.*' -print -quit)"
rm -rf "$WEBUI_HELPER_DIR"
node -e "const acl=JSON.parse(require('fs').readFileSync('root/usr/share/rpcd/acl.d/luci-app-oxidns.json','utf8'))['luci-app-oxidns']; const read=acl.read.ubus['luci.oxidns']; const write=acl.write.ubus['luci.oxidns']; if (read.includes('core_update') || !write.includes('core_update') || read.includes('core_webui_install') || !write.includes('core_webui_install') || read.includes('config_validate') || !write.includes('config_validate') || !read.includes('config_schema') || write.includes('config_schema') || !read.includes('config_plugin_types') || write.includes('config_plugin_types') || !read.includes('dns_integration_status') || write.includes('dns_integration_status') || read.includes('dns_integration_enable') || !write.includes('dns_integration_enable') || read.includes('dns_integration_disable') || !write.includes('dns_integration_disable')) process.exit(1);"
JSON_ESCAPED="$(printf '%s\n' 'listen: "127.0.0.1:9199"' | awk 'BEGIN { ORS = "" } { if (NR > 1) printf "\\n"; for (i = 1; i <= length($0); i++) { c = substr($0, i, 1); if (c == "\\") printf "\\\\"; else if (c == "\"") printf "\\\""; else if (c == "\t") printf "\\t"; else if (c == "\r") printf "\\r"; else printf "%s", c; } }')"
test "$JSON_ESCAPED" = 'listen: \"127.0.0.1:9199\"'
PROGRESS_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-progress-test.XXXXXX")"
printf 'original' > "$PROGRESS_TEST_DIR/target"
mkdir "$PROGRESS_TEST_DIR/luci-oxidns"
ln -s "$PROGRESS_TEST_DIR/target" "$PROGRESS_TEST_DIR/luci-oxidns/core-progress.log"
TMPDIR="$PROGRESS_TEST_DIR" root/usr/libexec/rpcd/luci.oxidns call core_reinstall >/dev/null 2>&1 || true
test "$(cat "$PROGRESS_TEST_DIR/target")" = "original"
rm -rf "$PROGRESS_TEST_DIR"
UNSAFE_UPLOAD="$(mktemp "/tmp/oxidns-core-upload-unsafe.XXXXXX")"
UNSAFE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-core-upload-unsafe-dir.XXXXXX")"
rm -f "$UNSAFE_UPLOAD"
ln -s /etc/passwd "$UNSAFE_DIR/oxidns"
tar -czf "$UNSAFE_UPLOAD" -C "$UNSAFE_DIR" oxidns 2>/dev/null
assert_unsafe_upload_rejected "$UNSAFE_UPLOAD"
rm -f "$UNSAFE_UPLOAD" "$UNSAFE_DIR/oxidns"
mkfifo "$UNSAFE_DIR/oxidns"
tar -czf "$UNSAFE_UPLOAD" -C "$UNSAFE_DIR" oxidns 2>/dev/null
assert_unsafe_upload_rejected "$UNSAFE_UPLOAD"
rm -f "$UNSAFE_UPLOAD"
rm -rf "$UNSAFE_DIR"
printf '%s' '{"content":""}' | root/usr/libexec/rpcd/luci.oxidns call config_validate | json_ok "v.ok === false && v.code === 'missing_content'"
root/usr/libexec/rpcd/luci.oxidns call config_read | json_ok "v.ok === false && v.code === 'config_not_found'"
OXIDNS_SCHEMA_FILE="$PWD/root/usr/share/oxidns/config-schema.json" root/usr/libexec/rpcd/luci.oxidns call config_schema | json_ok "v.ok === true && v.schema && v.schema.version === 1 && v.schema.plugins && typeof v.schema.plugins === 'object'"
OXIDNS_SCHEMA_FILE=/nonexistent/config-schema.json root/usr/libexec/rpcd/luci.oxidns call config_schema | json_ok "v.ok === false && v.code === 'schema_not_found'"
PLUGIN_STUB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-plugin-types.XXXXXX")"
cat > "$PLUGIN_STUB_DIR/jsonfilter" <<'EOF'
#!/usr/bin/env node
'use strict';
const fs = require('fs');
const args = process.argv.slice(2);
const at = args.indexOf('-e');
if (at === -1)
	process.exit(2);
const expr = args[at + 1];
let doc;
try {
	doc = JSON.parse(fs.readFileSync(0, 'utf8'));
}
catch (err) {
	process.exit(1);
}
let value = doc;
if (expr !== '@') {
	for (const part of expr.replace(/^@\.?/, '').split('.').filter(Boolean)) {
		if (value === null || typeof value !== 'object' || !(part in value))
			process.exit(1);
		value = value[part];
	}
}
if (value === undefined)
	process.exit(1);
if (typeof value === 'string')
	process.stdout.write(value + '\n');
else
	process.stdout.write(JSON.stringify(value) + '\n');
EOF
chmod 755 "$PLUGIN_STUB_DIR/jsonfilter"
cat > "$PLUGIN_STUB_DIR/oxidns" <<'EOF'
#!/bin/sh
[ "${1:-}" = "build-info" ] || exit 2
cat <<'JSON'
{
  "version": "9.9.9-test",
  "bundle": "full",
  "enabled_bundles": ["full"],
  "enabled_features": ["plugin-response"],
  "supported_plugins": {
    "servers": ["udp_server", "tcp_server"],
    "executors": ["forward", "sequence"],
    "matchers": ["qname"],
    "providers": ["domain_set"]
  }
}
JSON
EOF
chmod 755 "$PLUGIN_STUB_DIR/oxidns"
printf '%s\n' '#!/bin/sh' 'printf "not-json\n"' > "$PLUGIN_STUB_DIR/bad-oxidns"
chmod 755 "$PLUGIN_STUB_DIR/bad-oxidns"
PATH="$PLUGIN_STUB_DIR:$PATH" OXIDNS_BIN="$PLUGIN_STUB_DIR/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call config_plugin_types |
	json_ok "v.ok === true && v.source === 'core' && v.version === '9.9.9-test' && v.plugins.servers.length === 2 && v.plugins.servers[0] === 'udp_server' && v.plugins.executors.includes('forward') && v.plugins.matchers[0] === 'qname' && v.plugins.providers[0] === 'domain_set' && !('bundle' in v) && !('enabled_bundles' in v) && !('enabled_features' in v)"
PATH="$PLUGIN_STUB_DIR:$PATH" OXIDNS_BIN="$PLUGIN_STUB_DIR/bad-oxidns" OXIDNS_PLUGIN_TYPES_FILE="$PWD/root/usr/share/oxidns/plugin-types.json" \
	root/usr/libexec/rpcd/luci.oxidns call config_plugin_types |
	json_ok "v.ok === true && v.source === 'static' && v.plugins.executors.includes('forward')"
PATH="$PLUGIN_STUB_DIR:$PATH" OXIDNS_BIN="$PLUGIN_STUB_DIR/missing-oxidns" OXIDNS_PLUGIN_TYPES_FILE="$PWD/root/usr/share/oxidns/plugin-types.json" \
	root/usr/libexec/rpcd/luci.oxidns call config_plugin_types |
	json_ok "v.ok === true && v.source === 'static' && v.version === '' && v.plugins.servers.includes('udp_server') && v.plugins.servers.includes('quic_server') && v.plugins.executors.includes('forward') && v.plugins.executors.includes('prefer_ipv4') && v.plugins.matchers.includes('qname') && v.plugins.providers.includes('domain_set')"
PATH="$PLUGIN_STUB_DIR:$PATH" OXIDNS_BIN="$PLUGIN_STUB_DIR/missing-oxidns" OXIDNS_PLUGIN_TYPES_FILE=/nonexistent/plugin-types.json \
	root/usr/libexec/rpcd/luci.oxidns call config_plugin_types |
	json_ok "v.ok === false && v.code === 'plugin_types_not_found'"
rm -rf "$PLUGIN_STUB_DIR"
root/usr/libexec/rpcd/luci.oxidns call settings_read | json_ok "v.ok === true && v.log_syslog === true && v.core_repository === 'svenshi/oxidns' && v.core_bundle === 'full' && v.download_proxy === '' && v.github_token === '' && v.download_proxy_set === false && v.github_token_set === false && !('api_base_url' in v)"
FAKE_UCI_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-fake-uci.XXXXXX")"
FAKE_UCI_STATE="$FAKE_UCI_DIR/state"
cat > "$FAKE_UCI_DIR/uci" <<'EOF'
#!/bin/sh
set -eu
[ "${1:-}" = "-q" ] && shift
CMD="${1:-}"
shift || true
STATE="${FAKE_UCI_STATE:?}"
case "$CMD" in
	get)
		KEY="${1:-}"
		[ -f "$STATE" ] || exit 1
		grep -F "$KEY=" "$STATE" | tail -n 1 | sed 's/^[^=]*=//' || exit 1
		;;
	set)
		ASSIGNMENT="${1:-}"
		KEY="${ASSIGNMENT%%=*}"
		VALUE="${ASSIGNMENT#*=}"
		TMP_STATE="$STATE.tmp"
		if [ -f "$STATE" ]; then
			grep -F -v "$KEY=" "$STATE" > "$TMP_STATE" || true
		else
			: > "$TMP_STATE"
		fi
		printf '%s=%s\n' "$KEY" "$VALUE" >> "$TMP_STATE"
		mv "$TMP_STATE" "$STATE"
		;;
	delete)
		KEY="${1:-}"
		TMP_STATE="$STATE.tmp"
		if [ -f "$STATE" ]; then
			grep -F -v "$KEY=" "$STATE" > "$TMP_STATE" || true
			mv "$TMP_STATE" "$STATE"
		fi
		;;
	commit)
		exit 0
		;;
	*)
		exit 1
		;;
esac
EOF
	chmod 755 "$FAKE_UCI_DIR/uci"
	PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_read |
		json_ok "v.ok === true && v.log_syslog === true"
	for LOG_SYSLOG_TEST in 0 1 0; do
		printf '{"log_syslog":"%s"}' "$LOG_SYSLOG_TEST" |
			PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
			json_ok "v.ok === true && v.log_syslog === ($LOG_SYSLOG_TEST === 1)"
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_read |
			json_ok "v.ok === true && v.log_syslog === ($LOG_SYSLOG_TEST === 1)"
	done
	printf '%s' '{}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === true && v.log_syslog === false"
	printf '%s' '{"log_syslog":"invalid"}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === false && v.code === 'invalid_log_syslog'"
	PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_read |
		json_ok "v.ok === true && v.log_syslog === false"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"etc/oxidns/config.yaml","working_dir":"/var/lib/oxidns","download_proxy":"","github_token":""}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === false && v.code === 'invalid_config_path'"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"/etc/oxidns/config.yaml","working_dir":"/var","download_proxy":"","github_token":""}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === false && v.code === 'invalid_working_dir'"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"/etc/oxidns/config.yaml","working_dir":"/var/lib/oxidns","download_proxy":"","github_token":""}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === true && v.core_repository === 'svenshi/oxidns' && v.config_path === '/etc/oxidns/config.yaml' && v.working_dir === '/var/lib/oxidns' && v.download_proxy === '' && v.download_proxy_set === false"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"/etc/oxidns/config.yaml","working_dir":"/var/lib/oxidns","download_proxy":"http://user:pass@example.invalid:8080","github_token":"github-secret-token"}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === true && v.download_proxy === 'http://user:pass@example.invalid:8080' && v.github_token === '' && v.download_proxy_set === true && v.github_token_set === true && JSON.stringify(v).indexOf('github-secret-token') === -1"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"/etc/oxidns/config.yaml","working_dir":"/var/lib/oxidns","download_proxy":"","github_token":""}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === true && v.download_proxy_set === true && v.github_token === '' && v.github_token_set === true"
	printf '%s' '{"core_repository":"svenshi/oxidns","core_bundle":"full","config_path":"/etc/oxidns/config.yaml","working_dir":"/var/lib/oxidns","download_proxy":"","github_token":"","clear_download_proxy":"true","clear_github_token":"true"}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" root/usr/libexec/rpcd/luci.oxidns call settings_save |
		json_ok "v.ok === true && v.download_proxy === '' && v.download_proxy_set === false && v.github_token_set === false"
	cat > "$FAKE_UCI_STATE" <<'EOF'
oxidns.main.core_repository=svenshi/oxidns
oxidns.main.core_bundle=full
oxidns.main.config_path=/etc/oxidns/config.yaml
oxidns.main.working_dir=/var
oxidns.main.download_proxy=
oxidns.main.github_token=
EOF
	REMOVE_PREFLIGHT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-remove-preflight.XXXXXX")"
	printf '%s' '{"remove_workdir":"true"}' |
		PATH="$FAKE_UCI_DIR:$PATH" FAKE_UCI_STATE="$FAKE_UCI_STATE" TMPDIR="$REMOVE_PREFLIGHT_DIR" root/usr/libexec/rpcd/luci.oxidns call core_remove |
		json_ok "v.ok === false && v.code === 'unsafe_working_dir'"
	test -f "$REMOVE_PREFLIGHT_DIR/luci-oxidns/core-progress.log"
	! grep -q 'rm -f /usr/bin/oxidns' "$REMOVE_PREFLIGHT_DIR/luci-oxidns/core-progress.log"
	! grep -q 'rm -rf /usr/share/oxidns/webui' "$REMOVE_PREFLIGHT_DIR/luci-oxidns/core-progress.log"
	rm -rf "$REMOVE_PREFLIGHT_DIR"
	rm -rf "$FAKE_UCI_DIR"
printf '%s' '{"limit":"20"}' | root/usr/libexec/rpcd/luci.oxidns call logs_recent | json_ok "v.ok === true && v.source === 'logread' && Array.isArray(v.lines) && !('entries' in v)"
# A leading zero must not reach shell arithmetic: dash and busybox ash abort
# with "Illegal number: 08" when the limit is multiplied.
printf '%s' '{"limit":"08"}' | root/usr/libexec/rpcd/luci.oxidns call logs_recent | json_ok "v.ok === true && Array.isArray(v.lines)"
printf '%s' '{"limit":"99999999"}' | root/usr/libexec/rpcd/luci.oxidns call logs_recent | json_ok "v.ok === true && Array.isArray(v.lines)"
printf '%s' '{}' | root/usr/libexec/rpcd/luci.oxidns call logs_path_read | json_ok "v.ok === true && typeof v.log_dir === 'string' && v.log_dir.length > 0 && typeof v.log_file === 'string' && v.default_dir === '/tmp/oxidns' && typeof v.configured === 'boolean'"
SERVICE_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-service-log-test.XXXXXX")"
# Records only the last argument, which is the message passed after `-t <tag>`.
cat > "$SERVICE_LOG_DIR/logger" <<'EOF'
#!/bin/sh
for last; do :; done
printf '%s\n' "$last" >> "$FAKE_LOGGER_OUT"
EOF
chmod 755 "$SERVICE_LOG_DIR/logger"
assert_service_event() {
	: > "$SERVICE_LOG_DIR/events.log"
	printf '%s' '{}' |
		PATH="$SERVICE_LOG_DIR:$PATH" FAKE_LOGGER_OUT="$SERVICE_LOG_DIR/events.log" \
		root/usr/libexec/rpcd/luci.oxidns call "service_$1" |
		json_ok "v.ok === false && v.code === '$2'"
	test "$(cat "$SERVICE_LOG_DIR/events.log")" = "$3"
}
assert_service_event start core_not_installed "service start ignored: OxiDNS core is not installed"
assert_service_event stop service_unavailable "service stop failed: init script not found: /etc/init.d/oxidns"
rm -rf "$SERVICE_LOG_DIR"

# The DNS card must report where dnsmasq actually sends queries. Explicit
# `server` options are only half of it: on the common router setup the ISP
# hands the upstreams to the WAN interface, dnsmasq reads them from its resolv
# file, and the UCI list stays empty. Reporting only UCI made the card read
# "none" while DNS worked normally.
DNS_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-dns-status.XXXXXX")"
DNS_TEST_STATE="$DNS_TEST_DIR/state"
DNS_TEST_RESOLV="$DNS_TEST_DIR/resolv.conf.auto"
mkdir -p "$DNS_TEST_DIR/bin" "$DNS_TEST_DIR/resolv.d"
cat > "$DNS_TEST_DIR/bin/uci" <<'EOF'
#!/bin/sh
set -eu
[ "${1:-}" = "-q" ] && shift
CMD="${1:-}"
shift || true
STATE="${FAKE_UCI_STATE:?}"
case "$CMD" in
	get)
		[ -f "$STATE" ] || exit 1
		COUNT="$(grep -c -F -- "${1:-}=" "$STATE" || true)"
		[ "${COUNT:-0}" -gt 0 ] || exit 1
		VALUE="$(grep -F -- "${1:-}=" "$STATE" | tail -n 1)"
		printf '%s\n' "${VALUE#*=}"
		;;
	show)
		[ -f "$STATE" ] || exit 0
		grep -F -- "${1:-}=" "$STATE" | while IFS= read -r line; do
			printf "%s='%s'\n" "${line%%=*}" "${line#*=}"
		done
		exit 0
		;;
	*)
		exit 1
		;;
esac
EOF
chmod 755 "$DNS_TEST_DIR/bin/uci"
# The host has no jsonfilter, and the backend's sed fallback does not decode
# JSON string escapes. The config tests below submit multi-line YAML, so use a
# small jsonfilter stand-in backed by node.
cat > "$DNS_TEST_DIR/bin/jsonfilter" <<'EOF'
#!/bin/sh
EXPR=""
FILE=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-e) shift; EXPR="${1:-}"; shift ;;
		-i) shift; FILE="${1:-}"; shift ;;
		-t) shift; EXPR="${1:-}"; shift ;;
		*) shift ;;
	esac
done
node -e '
const fs = require("fs");
let data;
try {
	data = JSON.parse(process.argv[1] || fs.readFileSync(0, "utf8"));
}
catch (e) {
	process.exit(1);
}
const expr = process.argv[2] || "";
if (expr === "@") {
	process.stdout.write(JSON.stringify(data));
	process.exit(0);
}
const value = expr.replace(/^@\./, "").split(".").reduce((o, k) => o == null ? undefined : o[k], data);
if (value === undefined)
	process.exit(1);
process.stdout.write(typeof value === "string" ? value : JSON.stringify(value));
' "$FILE" "$EXPR"
EOF
chmod 755 "$DNS_TEST_DIR/bin/jsonfilter"
# service_running() falls back to pgrep when the init script is absent; the
# status tests below need OxiDNS to look alive without a real service.
cat > "$DNS_TEST_DIR/bin/pgrep" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-x" ] && [ "${2:-}" = "oxidns" ] && exit 0
exit 1
EOF
chmod 755 "$DNS_TEST_DIR/bin/pgrep"
printf '%s\n' \
	'search lan' \
	'nameserver 223.5.5.5' \
	'nameserver 119.29.29.29' \
	'nameserver 127.0.0.1' \
	> "$DNS_TEST_RESOLV"
# Keep listener detection deterministic instead of depending on the host's
# /proc/net. Status tests that need a live listener write entries here.
mkdir -p "$DNS_TEST_DIR/proc-net"
: > "$DNS_TEST_DIR/proc-net/udp"
: > "$DNS_TEST_DIR/proc-net/tcp"
: > "$DNS_TEST_DIR/proc-net/udp6"
: > "$DNS_TEST_DIR/proc-net/tcp6"
dns_status_call() {
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" \
		OXIDNS_RESOLV_CONF_D="$DNS_TEST_DIR/resolv.d" \
		OXIDNS_PROC_NET_DIR="$DNS_TEST_DIR/proc-net" \
		root/usr/libexec/rpcd/luci.oxidns call dns_integration_status
}
reset_dns_state() {
	cat > "$DNS_TEST_STATE"
}

# 1. Only the resolv file provides upstreams; the UCI list is empty.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].resolvfile=$DNS_TEST_RESOLV
oxidns.main.config_path=/nonexistent/config.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.supported === true && v.generic_servers.length === 0 && v.domain_servers.length === 0 && v.auto_active === true && JSON.stringify(v.auto_servers) === '[\"223.5.5.5\",\"119.29.29.29\"]' && v.auto_source === '$DNS_TEST_RESOLV' && v.upstream_mode === 'auto' && v.noresolv_set === false"

# 2. Explicit UCI servers with noresolv set: the resolv file is not consulted.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].resolvfile=$DNS_TEST_RESOLV
dhcp.@dnsmasq[0].noresolv=1
dhcp.@dnsmasq[0].server=1.1.1.1
dhcp.@dnsmasq[0].server=9.9.9.9
dhcp.@dnsmasq[0].server=/example.com/8.8.8.8
oxidns.main.config_path=/nonexistent/config.yaml
EOF
dns_status_call | json_ok "v.ok === true && JSON.stringify(v.generic_servers) === '[\"1.1.1.1\",\"9.9.9.9\"]' && JSON.stringify(v.domain_servers) === '[\"/example.com/8.8.8.8\"]' && v.auto_active === false && v.auto_servers.length === 0 && v.upstream_mode === 'explicit' && v.noresolv_set === true && v.noresolv === '1'"

# 3. Explicit UCI servers plus a resolv file that is still in effect.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].server=1.1.1.1
oxidns.main.config_path=/nonexistent/config.yaml
EOF
cp "$DNS_TEST_RESOLV" "$DNS_TEST_DIR/resolv.d/resolv.conf.auto"
dns_status_call | json_ok "v.ok === true && v.generic_servers.length === 1 && v.auto_active === true && v.auto_source === '$DNS_TEST_DIR/resolv.d/resolv.conf.auto' && v.upstream_mode === 'mixed'"

# 4. An enabled integration reports the managed forward, not the saved snapshot.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].noresolv=1
dhcp.@dnsmasq[0].server=127.0.0.1#5335
oxidns.main.config_path=/nonexistent/config.yaml
oxidns.dns_integration=state
oxidns.dns_integration.managed=1
oxidns.dns_integration.forward=127.0.0.1#5335
oxidns.dns_integration.server_prev=1.1.1.1
oxidns.dns_integration.server_prev=9.9.9.9
oxidns.dns_integration.noresolv_set=0
oxidns.dns_integration.noresolv_value=
EOF
dns_status_call | json_ok "v.ok === true && v.managed === true && v.forward === '127.0.0.1#5335' && v.forward_present === true && JSON.stringify(v.previous_servers) === '[\"1.1.1.1\",\"9.9.9.9\"]' && v.upstream_mode === 'managed' && v.can_disable === true"

# 5. dnsmasq DNS is turned off (port 0): OxiDNS may own port 53, so dnsmasq
# forwarding is not applicable and must not be offered.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=/nonexistent/config.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.supported === true && v.dnsmasq_port === '0' && v.dnsmasq_port_set === true && v.dnsmasq_dns_disabled === true && v.can_enable === false && v.message === 'dnsmasq DNS is disabled (port 0); system DNS integration is not applicable'"

# 6. An explicit non-zero port is still dnsmasq providing DNS.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=53
oxidns.main.config_path=/nonexistent/config.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.dnsmasq_port === '53' && v.dnsmasq_port_set === true && v.dnsmasq_dns_disabled === false && v.can_enable === false"

# 7. OxiDNS on port 53 cannot be a dnsmasq forwarding target. Port 53 belongs
# to dnsmasq, so forwarding would point dnsmasq at itself.
DNS_TEST_CONFIG53="$DNS_TEST_DIR/config-53.yaml"
printf '%s\n' \
	'plugins:' \
	'  - type: udp_server' \
	'    args:' \
	'      listen: :53' \
	'  - type: tcp_server' \
	'    args:' \
	'      listen: :53' \
	> "$DNS_TEST_CONFIG53"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_CONFIG53
EOF
dns_status_call | json_ok "v.ok === true && v.target === '' && v.port === '' && v.oxidns_configured_53 === true && v.oxidns_53_listener_active === false && v.can_enable === false && v.message === 'OxiDNS listens on port 53; dnsmasq forwarding only works with a dedicated port such as 5335.'"

# 7b. The same listener with dnsmasq DNS disabled is a direct port 53 takeover.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=$DNS_TEST_CONFIG53
EOF
dns_status_call | json_ok "v.ok === true && v.dnsmasq_dns_disabled === true && v.oxidns_configured_53 === true && v.oxidns_53_listener_active === false && v.target === '' && v.can_enable === false"

# 7c. Port 53 needs both UDP and TCP on the same address; a single listener is
# not a usable takeover.
cat > "$DNS_TEST_DIR/config-53-udp-only.yaml" <<'EOF'
plugins:
  - type: udp_server
    args:
      listen: :53
EOF
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_DIR/config-53-udp-only.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.oxidns_configured_53 === false && v.oxidns_53_listener_active === false && v.target === ''"

# 7d. UDP and TCP on different ports do not share a takeover address.
cat > "$DNS_TEST_DIR/config-53-split.yaml" <<'EOF'
plugins:
  - type: udp_server
    args:
      listen: :53
  - type: tcp_server
    args:
      listen: :5335
EOF
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_DIR/config-53-split.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.oxidns_configured_53 === false && v.oxidns_53_listener_active === false"

# 7e. A loopback-only listener cannot serve LAN clients.
cat > "$DNS_TEST_DIR/config-53-loopback.yaml" <<'EOF'
plugins:
  - type: udp_server
    args:
      listen: 127.0.0.1:53
  - type: tcp_server
    args:
      listen: 127.0.0.1:53
EOF
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_DIR/config-53-loopback.yaml
EOF
dns_status_call | json_ok "v.ok === true && v.oxidns_configured_53 === false && v.oxidns_53_listener_active === false"

# 7f. The takeover is active only when both sockets are actually listening.
printf '%s\n' \
	'  sl  local_address rem_address   st' \
	'   0: 00000000:0035 00000000:0000 07 00000000:00000000 00:00000000 00000000 0 0 0 0 0' \
	> "$DNS_TEST_DIR/proc-net/udp"
printf '%s\n' \
	'  sl  local_address rem_address   st' \
	'   0: 00000000:0035 00000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 0 0 0' \
	> "$DNS_TEST_DIR/proc-net/tcp"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=$DNS_TEST_CONFIG53
EOF
dns_status_call | json_ok "v.ok === true && v.oxidns_configured_53 === true && v.oxidns_53_listener_active === true"
printf '%s\n' \
	'  sl  local_address rem_address   st' \
	'   0: 00000000:0035 00000000:0000 01 00000000:00000000 00:00000000 00000000 0 0 0 0 0' \
	> "$DNS_TEST_DIR/proc-net/tcp"
# 7g. A TCP socket that is not in LISTEN (0A) must not count as a takeover.
dns_status_call | json_ok "v.ok === true && v.oxidns_configured_53 === true && v.oxidns_53_listener_active === false"
: > "$DNS_TEST_DIR/proc-net/udp"
: > "$DNS_TEST_DIR/proc-net/tcp"

# 7h. Forwarding needs a TCP listener too: dnsmasq uses TCP for truncated
# answers and its own upstream TCP queries. A UDP-only listener must not read
# as ready or allow enabling the integration.
cat > "$DNS_TEST_DIR/config-5335.yaml" <<'EOF'
plugins:
  - type: udp_server
    args:
      listen: 127.0.0.1:5335
  - type: tcp_server
    args:
      listen: 127.0.0.1:5335
EOF
mkdir -p "$DNS_TEST_DIR/tmp"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_DIR/config-5335.yaml
EOF
printf '%s\n' \
	'  sl  local_address rem_address   st' \
	'   0: 0100007F:14D7 00000000:0000 07 00000000:00000000 00:00000000 00000000 0 0 0 0 0' \
	> "$DNS_TEST_DIR/proc-net/udp"
dns_status_call | json_ok "v.ok === true && v.target === '127.0.0.1#5335' && v.listener_active === false && v.can_enable === false"
printf '%s' '{}' |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" \
	OXIDNS_PROC_NET_DIR="$DNS_TEST_DIR/proc-net" TMPDIR="$DNS_TEST_DIR/tmp" \
	root/usr/libexec/rpcd/luci.oxidns call dns_integration_enable |
	json_ok "v.ok === false && v.code === 'dns_integration_listener_inactive'"
printf '%s\n' \
	'  sl  local_address rem_address   st' \
	'   0: 0100007F:14D7 00000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 0 0 0' \
	> "$DNS_TEST_DIR/proc-net/tcp"
dns_status_call | json_ok "v.ok === true && v.listener_active === true && v.can_enable === true"
: > "$DNS_TEST_DIR/proc-net/udp"
: > "$DNS_TEST_DIR/proc-net/tcp"

# 8. Saving a configuration that takes port 53 while dnsmasq still provides
# DNS succeeds but carries a warning. With dnsmasq DNS disabled there is no
# warning because the takeover is intentional.
cat > "$DNS_TEST_DIR/bin/oxidns" <<'EOF'
#!/bin/sh
[ "${1:-}" = "check" ] && exit 0
exit 1
EOF
chmod 755 "$DNS_TEST_DIR/bin/oxidns"
DNS_TEST_JSON="$(node -e 'process.stdout.write(JSON.stringify({content:"plugins:\n  - type: udp_server\n    args:\n      listen: :53\n  - type: tcp_server\n    args:\n      listen: :53\n"}))')"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=/nonexistent/config.yaml
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
printf '%s' "$DNS_TEST_JSON" |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" OXIDNS_BIN="$DNS_TEST_DIR/bin/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call config_validate |
	json_ok "v.ok === true && typeof v.warning === 'string' && v.warning.includes('port 53')"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=/nonexistent/config.yaml
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
printf '%s' "$DNS_TEST_JSON" |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" OXIDNS_BIN="$DNS_TEST_DIR/bin/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call config_validate |
	json_ok "v.ok === true && !('warning' in v)"

# 9. config_save and config_read carry the same warning, so the page can show
# it on load as well as after a save.
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$DNS_TEST_DIR/saved.yaml
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
printf '%s' "$DNS_TEST_JSON" |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" OXIDNS_BIN="$DNS_TEST_DIR/bin/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call config_save |
	json_ok "v.ok === true && typeof v.warning === 'string' && v.warning.includes('port 53')"
PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" \
	root/usr/libexec/rpcd/luci.oxidns call config_read |
	json_ok "v.ok === true && typeof v.warning === 'string' && v.warning.includes('port 53') && v.content.includes('listen: :53')"
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=$DNS_TEST_DIR/saved.yaml
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" \
	root/usr/libexec/rpcd/luci.oxidns call config_read |
	json_ok "v.ok === true && !('warning' in v)"

# 10. Guided edits must preserve the file's own indentation. A four-space
# `log:` block used to be missed, appending a second `file:` key with the
# wrong indentation and breaking the configuration.
FOUR_SPACE_CONFIG="$DNS_TEST_DIR/config-4space.yaml"
cat > "$FOUR_SPACE_CONFIG" <<'EOF'
log:
    file: "/tmp/old/oxidns.log"
plugins:
  - type: udp_server
    args:
      listen: :5353
EOF
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$FOUR_SPACE_CONFIG
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
printf '%s' "{\"path\":\"$DNS_TEST_DIR/oxidns-logs\",\"restart\":\"false\"}" |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" TMPDIR="$DNS_TEST_DIR/tmp" \
	OXIDNS_BIN="$DNS_TEST_DIR/bin/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call logs_path_save |
	json_ok "v.ok === true"
grep -Fqx "    file: \"$DNS_TEST_DIR/oxidns-logs/oxidns.log\"" "$FOUR_SPACE_CONFIG"
test "$(grep -c '^[[:space:]]*file:' "$FOUR_SPACE_CONFIG")" = "1"
! grep -q '/tmp/old/oxidns.log' "$FOUR_SPACE_CONFIG"

# 10b. A `log:` block without `file:` gets the option inside the block, not
# appended at the end of the file where it would belong to another key.
MISSING_FILE_CONFIG="$DNS_TEST_DIR/config-4space-missing.yaml"
cat > "$MISSING_FILE_CONFIG" <<'EOF'
log:
    level: info
plugins:
  - type: udp_server
    args:
      listen: :5353
EOF
reset_dns_state <<EOF
dhcp.@dnsmasq[0]=dnsmasq
oxidns.main.config_path=$MISSING_FILE_CONFIG
oxidns.main.working_dir=$DNS_TEST_DIR/work
EOF
printf '%s' "{\"path\":\"$DNS_TEST_DIR/oxidns-logs\",\"restart\":\"false\"}" |
	PATH="$DNS_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$DNS_TEST_STATE" TMPDIR="$DNS_TEST_DIR/tmp" \
	OXIDNS_BIN="$DNS_TEST_DIR/bin/oxidns" \
	root/usr/libexec/rpcd/luci.oxidns call logs_path_save |
	json_ok "v.ok === true"
test "$(grep -c '^[[:space:]]*file:' "$MISSING_FILE_CONFIG")" = "1"
awk '
	previous != "" && $0 == "plugins:" {
		exit (previous ~ /^    file: /) ? 0 : 1
	}
	{ previous = $0 }
' "$MISSING_FILE_CONFIG"
rm -rf "$DNS_TEST_DIR"


# Removing the core must not leave dnsmasq pointing at a listener that no
# longer exists. A managed integration is disabled first; a port 53 takeover is
# reported so the operator can bring another resolver back.
REMOVE_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oxidns-remove-dns.XXXXXX")"
mkdir -p "$REMOVE_TEST_DIR/bin" "$REMOVE_TEST_DIR/tmp" \
	"$REMOVE_TEST_DIR/oxidns/work" "$REMOVE_TEST_DIR/webui"
REMOVE_TEST_STATE="$REMOVE_TEST_DIR/state"
REMOVE_TEST_BIN="$REMOVE_TEST_DIR/oxidns-bin"
REMOVE_TEST_CONFIG="$REMOVE_TEST_DIR/oxidns/config.yaml"
printf 'core' > "$REMOVE_TEST_BIN"
printf '%s\n' 'listen: 127.0.0.1:5335' > "$REMOVE_TEST_CONFIG"
cat > "$REMOVE_TEST_DIR/bin/uci" <<'EOF'
#!/bin/sh
set -eu
[ "${1:-}" = "-q" ] && shift
CMD="${1:-}"
shift || true
STATE="${FAKE_UCI_STATE:?}"
case "$CMD" in
	get)
		KEY="${1:-}"
		[ -f "$STATE" ] || exit 1
		grep -F -q -- "$KEY=" "$STATE" || exit 1
		LINE="$(grep -F -- "$KEY=" "$STATE" | tail -n 1)"
		printf '%s\n' "${LINE#*=}"
		;;
	show)
		PREFIX="${1:-}="
		[ -f "$STATE" ] || exit 0
		grep -F -- "$PREFIX" "$STATE" || true
		;;
	set)
		ASSIGNMENT="${1:-}"
		KEY="${ASSIGNMENT%%=*}"
		VALUE="${ASSIGNMENT#*=}"
		if [ -f "$STATE" ]; then
			grep -F -v -- "$KEY=" "$STATE" > "$STATE.tmp" || true
		else
			: > "$STATE.tmp"
		fi
		printf '%s=%s\n' "$KEY" "$VALUE" >> "$STATE.tmp"
		mv "$STATE.tmp" "$STATE"
		;;
	add_list)
		printf '%s\n' "${1:-}" >> "$STATE"
		;;
	del_list)
		ASSIGNMENT="${1:-}"
		KEY="${ASSIGNMENT%%=*}"
		VALUE="${ASSIGNMENT#*=}"
		awk -v key="$KEY" -v value="$VALUE" '
			!(index($0, key "=") == 1 && substr($0, length(key) + 2) == value)
		' "$STATE" > "$STATE.tmp"
		mv "$STATE.tmp" "$STATE"
		;;
	delete)
		KEY="${1:-}"
		[ -f "$STATE" ] || exit 0
		awk -v key="$KEY" '
			!(index($0, key "=") == 1 || index($0, key ".") == 1)
		' "$STATE" > "$STATE.tmp"
		mv "$STATE.tmp" "$STATE"
		;;
	commit|revert)
		exit 0
		;;
	*)
		exit 1
		;;
esac
EOF
chmod 755 "$REMOVE_TEST_DIR/bin/uci"
cat > "$REMOVE_TEST_STATE" <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].server=1.1.1.1
dhcp.@dnsmasq[0].server=127.0.0.1#5335
dhcp.@dnsmasq[0].noresolv=1
oxidns.main.config_path=$REMOVE_TEST_CONFIG
oxidns.main.working_dir=$REMOVE_TEST_DIR/oxidns/work
oxidns.dns_integration=state
oxidns.dns_integration.managed=1
oxidns.dns_integration.forward=127.0.0.1#5335
oxidns.dns_integration.server_prev=1.1.1.1
oxidns.dns_integration.server_prev=9.9.9.9
oxidns.dns_integration.noresolv_set=0
oxidns.dns_integration.noresolv_value=
EOF
printf '%s' '{}' |
	PATH="$REMOVE_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$REMOVE_TEST_STATE" \
	TMPDIR="$REMOVE_TEST_DIR/tmp" OXIDNS_BIN="$REMOVE_TEST_BIN" \
	OXIDNS_WEBUI_DIR="$REMOVE_TEST_DIR/webui" \
	root/usr/libexec/rpcd/luci.oxidns call core_remove |
	json_ok "v.ok === true && v.dns_integration_disabled === true && v.dns_takeover_configured === false"
grep -Fqx 'dhcp.@dnsmasq[0].server=1.1.1.1' "$REMOVE_TEST_STATE"
grep -Fqx 'dhcp.@dnsmasq[0].server=9.9.9.9' "$REMOVE_TEST_STATE"
! grep -Fq 'dhcp.@dnsmasq[0].server=127.0.0.1#5335' "$REMOVE_TEST_STATE"
! grep -Fq 'dhcp.@dnsmasq[0].noresolv' "$REMOVE_TEST_STATE"
! grep -Fq 'oxidns.dns_integration' "$REMOVE_TEST_STATE"
test ! -e "$REMOVE_TEST_BIN"
test -f "$REMOVE_TEST_CONFIG"

# A direct takeover cannot be reverted automatically: removing the core while
# dnsmasq DNS stays disabled leaves port 53 unanswered, and the result says so.
mkdir -p "$REMOVE_TEST_DIR/webui"
printf 'core' > "$REMOVE_TEST_BIN"
REMOVE_TAKEOVER_CONFIG="$REMOVE_TEST_DIR/oxidns/takeover.yaml"
cat > "$REMOVE_TAKEOVER_CONFIG" <<'EOF'
plugins:
  - type: udp_server
    args:
      listen: 0.0.0.0:53
  - type: tcp_server
    args:
      listen: 0.0.0.0:53
EOF
cat > "$REMOVE_TEST_STATE" <<EOF
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].port=0
oxidns.main.config_path=$REMOVE_TAKEOVER_CONFIG
oxidns.main.working_dir=$REMOVE_TEST_DIR/oxidns/work
EOF
printf '%s' '{}' |
	PATH="$REMOVE_TEST_DIR/bin:$PATH" FAKE_UCI_STATE="$REMOVE_TEST_STATE" \
	TMPDIR="$REMOVE_TEST_DIR/tmp" OXIDNS_BIN="$REMOVE_TEST_BIN" \
	OXIDNS_WEBUI_DIR="$REMOVE_TEST_DIR/webui" \
	root/usr/libexec/rpcd/luci.oxidns call core_remove |
	json_ok "v.ok === true && v.dns_integration_disabled === false && v.dns_takeover_configured === true"
grep -Fqx 'dhcp.@dnsmasq[0].port=0' "$REMOVE_TEST_STATE"
test ! -e "$REMOVE_TEST_BIN"
rm -rf "$REMOVE_TEST_DIR"

DIST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/luci-app-oxidns-dist.XXXXXX")"
scripts/build-luci-package.sh 0.1.0 "$DIST_DIR" >/dev/null
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" control.tar.gz
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" data.tar.gz
tar_nested_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" control.tar.gz postinst
tar_nested_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" control.tar.gz postrm
tar_nested_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" data.tar.gz etc/init.d/oxidns
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.ipk" control.tar.gz
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.ipk" data.tar.gz
tar_nested_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.ipk" control.tar.gz postinst
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .PKGINFO
tar_member_contains "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .PKGINFO '^arch = noarch$'
tar_member_contains "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .PKGINFO '^datahash = [0-9a-f][0-9a-f]*$'
apk_data_has_checksum "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk"
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" etc
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" etc/config
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" usr/share/luci/menu.d
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" www/luci-static/resources/view/oxidns
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" usr/libexec/rpcd/luci.oxidns
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" etc/init.d/oxidns
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .post-install
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .post-upgrade
tar_has_member "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .post-deinstall
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" .PKGINFO
tar_member_contains "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" .PKGINFO '^arch = noarch$'
tar_member_contains "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" .PKGINFO '^datahash = [0-9a-f][0-9a-f]*$'
apk_data_has_checksum "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk"
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" usr/lib/lua/luci/i18n
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" usr/lib/lua/luci/i18n/oxidns.zh-cn.lmo
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" .post-install
tar_has_member "$DIST_DIR/luci-i18n-oxidns-zh-cn_0.1.0-r1_all.apk" .post-upgrade

# Uninstalling the app must delete its UCI config and log out LuCI sessions.
# Upgrade scripts must leave the config alone.
tar -xOf "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.ipk" control.tar.gz > "$DIST_DIR/ipk-control.tar.gz"
tar -xOzf "$DIST_DIR/ipk-control.tar.gz" ./postrm > "$DIST_DIR/ipk-postrm"
tar -xOzf "$DIST_DIR/ipk-control.tar.gz" ./postinst > "$DIST_DIR/ipk-postinst"
tar -xOzf "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .post-deinstall > "$DIST_DIR/apk-post-deinstall"
tar -xOzf "$DIST_DIR/luci-app-oxidns_0.1.0-r1_all.apk" .post-install > "$DIST_DIR/apk-post-install"
for script in "$DIST_DIR/ipk-postrm" "$DIST_DIR/apk-post-deinstall"; do
	grep -Fq 'rm -f /etc/config/oxidns' "$script"
	grep -Fq 'rm -rf /tmp/luci-sessions/*' "$script"
	grep -Fq '/etc/init.d/rpcd restart' "$script"
done
! grep -Fq '/etc/config/oxidns' "$DIST_DIR/ipk-postinst"
! grep -Fq '/etc/config/oxidns' "$DIST_DIR/apk-post-install"
awk '/^define Package\/luci-app-oxidns\/postrm$/{f=1;next} f&&/^endef$/{exit} f' Makefile > "$DIST_DIR/makefile-postrm"
grep -Fq 'rm -f /etc/config/oxidns' "$DIST_DIR/makefile-postrm"
grep -Fq 'rm -rf /tmp/luci-sessions/*' "$DIST_DIR/makefile-postrm"
awk '/^define Package\/luci-app-oxidns\/postinst$/{f=1;next} f&&/^endef$/{exit} f' Makefile > "$DIST_DIR/makefile-postinst"
! grep -Fq '/etc/config/oxidns' "$DIST_DIR/makefile-postinst"

rm -rf "$DIST_DIR"
