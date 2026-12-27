#!/bin/sh
# VT Street M2. Local files only. No traffic, modem calls or configuration changes.
# Run with: sh /tmp/vt-check-router.sh
export LC_ALL=C
if [ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" != vertell,vt-mt7621d ]; then
	echo 'VT check: unsupported or unknown board'
	exit 1
fi
echo 'VT check: Vertell Street M2'
df -k /overlay 2>/dev/null | awk 'NR>1 && NF>3 && $(NF-2) ~ /^[0-9]+$/ { print "overlay_free_KiB=" $(NF-2) }'
# Existing traffic only. Count idle and iowait as non-busy, as in LuCI.
{ grep '^cpu' /proc/stat; sleep 2; grep '^cpu' /proc/stat; } | awk '
/^cpu[0-9]* / && NF >= 9 {
	total = 0
	for (i=2; i<=9; i++) total += $i
	idle = $5 + $6
	if ($1 in prev) {
		t = total - prev[$1]
		busy = t - idle + rest[$1]
		soft = $8 - irq[$1]
		if (t > 0 && busy >= 0 && busy <= t && soft >= 0 && soft <= busy)
			printf "%s busy_2s=%.1f%% softirq_2s=%.1f%%\n", $1, 100*busy/t, 100*soft/t
	}
	prev[$1] = total; rest[$1] = idle; irq[$1] = $8
}'
# Do not place the telemetry JSON in process arguments or print raw errors.
ucode -e '
import { readfile } from "fs";
function read(path, limit) { return readfile(path, limit ?? 131073) ?? ""; }
function obj(x) { return type(x) == "object" ? x : {}; }
function data(path) { try { return obj(json(read(path))); } catch (e) { return {}; } }
function flag(x) { return x === true ? "yes" : x === false ? "no" : "?"; }
function allowed(v, values) { return type(v) == "string" && index(values, v) >= 0 ? v : "?"; }
function capture(text, pattern) { let m = match(text, pattern); return m ? m[1] : "?"; }

let build = data("/etc/vt-build.json");
let run = build.build_run;
printf("openwrt=%s kernel=%s build=%s vt=%s\n",
	capture("\n" + read("/etc/os-release", 4096), /\nVERSION_ID="?([0-9.]+(-SNAPSHOT|-snapshot)?)"?(\n|$)/),
	capture(read("/proc/sys/kernel/osrelease", 128), /^([0-9.]+)/),
	type(run) == "int" && run > 0 && run < 1000000 ? "" + run : "?",
	capture("" + build.vtmodem_version, /^(release-[0-9]{1,5})$/));
let mem = read("/proc/meminfo", 8192);
printf("uptime_s=%s load_1_5_15=%s ram_available_KiB=%s ram_total_KiB=%s\n",
	capture(read("/proc/uptime", 128), /^([0-9]+)/),
	capture(read("/proc/loadavg", 128), /^([0-9.]+ [0-9.]+ [0-9.]+)/),
	capture(mem, /MemAvailable:[ \t]*([0-9]+)/), capture(mem, /MemTotal:[ \t]*([0-9]+)/));
let routes = read("/proc/net/route", 65536);
printf("wwan0_present=%s wwan0_ipv4_default_main=%s\n",
	flag(length(read("/sys/class/net/wwan0/ifindex", 32)) > 0),
	length(routes) ? flag(!!match(routes, /\nwwan0[ \t]+00000000[ \t]/)) : "?");

let root = "/www/luci-static/resources/";
function check(path, name) {
	let live = read(path), rom = read("/rom" + path);
	printf("%s=%s ", name, !length(live) ? "missing" : length(live) > 131072 ? "large" :
		!length(rom) ? "no-rom" : live === rom ? "stock" : "modified");
	return live;
}
let menuPath = "/usr/share/luci/menu.d/luci-app-vtmodem.json";
check(menuPath, "menu");
let menu = data(menuPath), status, templates = 0, clients = 0;
for (let page in ["status", "radio", "sms", "telegram", "esim", "performance"]) {
	let view = check(root + "view/vtmodem/" + page + ".js", page);
	if (menu["admin/vtmodem/" + page]?.action?.type == "template") templates++;
	if (index(view, "vtmodem.navigation") >= 0) clients++;
	if (page == "status") status = view;
}
let nav = templates ? check("/usr/share/ucode/luci/template/vtmodem.ut", "template")
	: check(root + "vtmodem/navigation.js", "nav");
printf("\nnav_ui=%s template_routes=%d legacy_views=%d explicit_self=%s\n",
	flag(index(nav, "vt-head") >= 0), templates, clients, flag(index(nav, "target=\"_self\"") >= 0));
printf("map_code=%s station_button=%s map_button=%s\n", flag(index(status, "4cells.ru") >= 0),
	flag(index(status, "vt-station-button") >= 0), flag(index(status, "vt-map-button") >= 0));

let cache = data("/var/run/vtmodem/status.json");
let s = obj(cache.status), sources = obj(cache.sources);
let t = clock(true), now = t[0] * 1000 + int(t[1] / 1000000);
function freshness(src, limit) {
	if (src.error != null) return "error";
	let ts = src.monotonic_ms;
	if (type(ts) != "int" || ts < 0 || ts > now || type(limit) != "int" || limit <= 0) return "unknown";
	let age = now - ts;
	return (age > 1000 * limit ? "stale/" : "fresh/") + int(age / 1000) + "s";
}
printf("cache=%s busy=%s modem=%s\n", freshness(cache, 15), flag(cache.busy != null),
	allowed(s.type, ["t99w175", "dell-dw5821e", "fibocom-l860"]));
for (let key in ["t99_session", "serving", "location", "t99_radio", "qmi_signal", "qmi_radio", "t99_ca", "t99_temperature"]) {
	let src = obj(sources[key]);
	printf("%s=%s ", key, freshness(src, src.max_age));
}
let session = obj(s.t99_session), net = obj(s.serving), loc = obj(s.location), at = obj(s.t99_radio);
printf("\ncached_wan up=%s pending=%s available=%s\n",
	flag(session.up), flag(session.pending), flag(session.available));
function has_id(id) { return type(id) == "int" && id > 0 && id <= 268435455; }
printf("cached_radio registered=%s rat=%s plmn_present=%s cell_id_nas=%s cell_id_location=%s cell_id_at=%s\n",
	net["Registration state"] == null ? "?" : flag(net["Registration state"] === "registered"),
	allowed(net.rat, ["lte", "umts", "none"]), flag(!!(net.MCC && net.MNC)),
	flag(has_id(net.id)), flag(has_id(loc.id) || has_id(loc.short_id)), flag(has_id(at.cell_id)));
printf("cached_match lte_id=%s rat=%s\n",
	net.rat == "lte" && has_id(loc.id) && has_id(at.cell_id) ? flag(loc.id === at.cell_id) : "?",
	net.rat && loc.rat ? flag(net.rat === loc.rat) : "?");
function band(b) { return type(b) == "int" && b > 0 && b < 257 ? "B" + b : "?"; }
function reading(n) { return (type(n) == "int" || type(n) == "double") && n >= -200 && n < 200 ? "" + n : "?"; }
let rf = obj(s.qmi_radio), sig = obj(s.qmi_signal);
printf("cached_qmi pcc=%s", band(rf.band));
if (type(rf.secondary) == "array")
	for (let c in slice(rf.secondary, 0, 8))
		printf(" scc=%s/%s", band(c?.band), allowed(c?.state, ["activated","deactivated","deconfigured"]));
print("\ncached_at");
if (type(at.cells) == "array")
	for (let c in slice(at.cells, 0, 8))
		printf(" %s=%s", allowed(c?.role, ["primary","secondary"]), band(c?.band));
printf("\ncached_signal rsrp_dBm=%s rsrq_dB=%s snr_dB=%s tsens_C=%s\n",
	reading(sig.rsrp_dbm), reading(sig.rsrq_db), reading(sig.snr_db), reading(s.t99_temperature?.tsens_c));
' 2>/dev/null || { echo 'VT check: unable to read local telemetry'; exit 1; }
