#!/usr/bin/ucode
// SPDX-License-Identifier: GPL-2.0-only
//
// ZWRT-BootWeb-CI customised firmware update client.
//
// Only the check / image-recognition logic is changed from upstream:
//   * Looks up releases of lu-1991/ZWRT-BootWeb-CI instead of cnjn/immortalwrt.
//   * Picks the release whose tag is exactly zwrt-bw-<profile>-<ref>, where
//     <profile> and <ref> are read from /etc/zwrt-profile and /etc/zwrt-ref
//     (written at build time by diy-part2.sh).
//   * Recognises ZWRT-BootWeb-CI images named ...-YYYY-MM-DD_HHMMSS.bin (and the
//     older ...-YYYY-MM-DD_HHMMSS(Shanghai).bin) and compares build timestamps
//     (minute precision) instead of the upstream "r<count>-<hash>" revision.
//
// Download / verify / upgrade are intentionally left identical to upstream.
//
//   fwupdate status              what is known, as JSON
//   fwupdate check               ask GitHub for the matching release
//   fwupdate download            fetch and verify the image of that release
//   fwupdate cancel              stop a running download
//   fwupdate verify              check the downloaded image before installing
//   fwupdate upgrade [-n]        install it (-n: do not keep the settings)
//   fwupdate ignore [revision]   do not announce this release (none: undo)
//   fwupdate daemon              check once a day (run by procd)

'use strict';

let fs = require('fs');
let uci = require('uci');
let math = require('math');

const STATE_DIR = '/tmp/fwupdate';
const CHECK_FILE = STATE_DIR + '/check.json';
const DOWNLOAD_FILE = STATE_DIR + '/download.json';
const IMAGE = STATE_DIR + '/firmware.bin';
const DEFAULT_REPO = 'lu-1991/ZWRT-BootWeb-CI';
const LEGACY_ZWRTCI_REPO = 'lu-1991/ZWRT-CI';
const LEGACY_REPO = 'cnjn/immortalwrt';
const CHECK_INTERVAL = 86400;
const RETRY_INTERVAL = 3600;

function config() {
	let c = uci.cursor();
	let s = c.get_all('fwupdate', 'main') || {};

	return {
		auto_check: s.auto_check != '0',
		repo: s.repo || DEFAULT_REPO,
		model: s.model,
		ref: s.ref,
		api_url: s.api_url,
		mirror: s.mirror,
		proxy: s.proxy,
		ignore: s.ignore
	};
}

// Upstream r<count>-<hash> revision -> comparable number. Kept so that the
// status page still works with images that follow the upstream naming.
function parse_revision(rev) {
	let m = match(rev, /^r([0-9]+)(\+([0-9]+))?-([0-9a-f]+)$/);

	if (!m)
		return null;

	return { revision: rev, count: +m[1] + +(m[3] ?? 0), hash: m[4] };
}

// ZWRT-BootWeb-CI build stamp "YYYY-MM-DD HH:MM" -> comparable number.
// Minute precision on purpose: DISTRIB_DESCRIPTION stores HH:MM while the
// image filename stores HHMMSS, so truncating avoids a false "new version"
// for the very same build.
function parse_stamp(ts) {
	let m = match(ts, /^([0-9]{4})-([0-9]{2})-([0-9]{2})[ _]([0-9]{2}):([0-9]{2})/);

	if (!m)
		return null;

	let count = (+m[1] * 10000000000) + (+m[2] * 100000000) + (+m[3] * 1000000) +
		(+m[4] * 10000) + (+m[5] * 100);
	let hash = sprintf('%s%s%s%s%s', m[1], m[2], m[3], m[4], m[5]);

	return {
		revision: sprintf('%s-%s-%s %s:%s', m[1], m[2], m[3], m[4], m[5]),
		count: count,
		hash: hash
	};
}

function read_line(path) {
	return trim(fs.readfile(path) || '');
}

// Build-time identifiers written by diy-part2.sh.
function local_profile(cfg) {
	return read_line('/etc/zwrt-profile') || cfg.model || null;
}

function local_ref(cfg) {
	return read_line('/etc/zwrt-ref') || cfg.ref || 'master';
}

function read_json(path) {
	let data = fs.readfile(path);

	if (data == null)
		return null;

	try {
		return json(data);
	}
	catch (e) {
		return null;
	}
}

// Write through a temporary file, so that a reader never sees half of it.
function write_json(path, data) {
	fs.mkdir(STATE_DIR);
	fs.writefile(path + '.tmp', sprintf('%J\n', data));
	fs.rename(path + '.tmp', path);
}

function shell_quote(s) {
	return "'" + replace(s, "'", "'\\''") + "'";
}

function running_firmware() {
	let fw = {};

	for (let line in split(fs.readfile('/etc/openwrt_release') || '', '\n')) {
		let m = match(line, /^(DISTRIB_[A-Z]+)='(.*)'$/);

		if (m)
			fw[m[1]] = m[2];
	}

	// ZWRT-BootWeb-CI appends "· YYYY-MM-DD HH:MM" to DISTRIB_DESCRIPTION.
	let stamp = match(fw.DISTRIB_DESCRIPTION || '', /([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}):([0-9]{2})/);
	let ts = stamp ? sprintf('%s %s:%s', stamp[1], stamp[2], stamp[3]) : null;

	return {
		description: fw.DISTRIB_DESCRIPTION,
		revision: ts || fw.DISTRIB_REVISION,
		parsed: (ts && parse_stamp(ts)) || parse_revision(fw.DISTRIB_REVISION)
	};
}

// curl with the configured proxy; the last line it complains with is the error.
function curl(cfg, args) {
	let errfile = STATE_DIR + '/curl.err';
	let argv = [ 'curl', '-fsS', '-L', '--stderr', errfile, '-A', 'fwupdate' ];

	if (cfg.proxy)
		push(argv, '-x', cfg.proxy);

	push(argv, ...args);
	fs.mkdir(STATE_DIR);

	let rc = system(argv);
	let err = null;

	if (rc != 0) {
		let lines = filter(split(trim(fs.readfile(errfile) || ''), '\n'), length);

		err = length(lines) ? lines[-1] : sprintf('curl exited with code %d', rc);
	}

	fs.unlink(errfile);

	return err;
}

// Pick the installable sysupgrade image out of a release, ZWRT-BootWeb-CI naming first,
// upstream r<count>-<hash> naming as a fallback.
function release_image(rel) {
	for (let a in rel.assets || []) {
		let m = match(a.name, /-([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2})([0-9]{2})[0-9]{2}(\([^)]*\))?\.bin$/);
		let parsed = null;

		if (m)
			parsed = parse_stamp(sprintf('%s-%s-%s %s:%s', m[1], m[2], m[3], m[4], m[5]));
		else {
			let r = match(a.name, /-(r[0-9]+(\+[0-9]+)?-[0-9a-f]+)\.bin$/);

			if (r)
				parsed = parse_revision(r[1]);
		}

		if (!parsed)
			continue;

		let sha256 = match(a.digest || '', /^sha256:([0-9a-f]{64})$/);

		return {
			name: a.name,
			url: a.browser_download_url,
			size: a.size,
			sha256: sha256 ? sha256[1] : null,
			parsed: parsed
		};
	}

	return null;
}

// Find the release tagged zwrt-bw-<profile>-<ref>. A custom api_url keeps the
// upstream behaviour of pointing at one single release.
function find_release(cfg) {
	let out = STATE_DIR + '/release.json';
	let rel = null;
	let err = null;

	if (cfg.api_url) {
		err = curl(cfg, [ '--connect-timeout', '10', '--max-time', '20',
			'-H', 'Accept: application/vnd.github+json', '-o', out, cfg.api_url ]);
		rel = err ? null : read_json(out);
		fs.unlink(out);

		if (!err && type(rel) != 'object')
			err = 'GitHub sent something that is not a release';

		return { rel: rel, err: err };
	}

	let repo = cfg.repo;

	// Old firmwares still carry the upstream default in /etc/config/fwupdate.
	if (!repo || repo == LEGACY_REPO || repo == LEGACY_ZWRTCI_REPO)
		repo = DEFAULT_REPO;

	let url = sprintf('https://api.github.com/repos/%s/releases?per_page=100', repo);

	err = curl(cfg, [ '--connect-timeout', '10', '--max-time', '20',
		'-H', 'Accept: application/vnd.github+json', '-o', out, url ]);
	let rels = err ? null : read_json(out);
	fs.unlink(out);

	if (!err && type(rels) != 'array')
		err = 'GitHub sent something that is not a release list';

	if (!err) {
		let profile = local_profile(cfg);
		let tag = profile ? sprintf('zwrt-bw-%s-%s', profile, local_ref(cfg)) : null;

		if (!tag)
			err = 'No device profile known (set /etc/zwrt-profile or fwupdate.model)';
		else {
			for (let r in rels) {
				if (r.tag_name == tag) {
					rel = r;
					break;
				}
			}

			if (!rel)
				err = sprintf('No release found for %s', tag);
		}
	}

	return { rel: rel, err: err };
}

function check() {
	let cfg = config();
	let prev = read_json(CHECK_FILE) || {};
	let found = find_release(cfg);
	let err = found.err;
	let rel = found.rel;
	let result = { time: time(), error: err, release: prev.release };

	if (!err && rel)
		result.release = {
			tag: rel.tag_name,
			name: rel.name || rel.tag_name,
			url: rel.html_url,
			published: rel.published_at,
			notes: rel.body,
			image: release_image(rel)
		};

	write_json(CHECK_FILE, result);

	return result;
}

function process_alive(pid) {
	return pid && fs.access(sprintf('/proc/%d', pid));
}

function download_state() {
	let st = read_json(DOWNLOAD_FILE);

	if (!st)
		return { state: 'none' };

	if (st.state == 'downloading' || st.state == 'verifying') {
		if (!process_alive(st.pid))
			return { ...st, state: 'failed', error: 'The download stopped' };

		st.received = fs.stat(IMAGE + '.part')?.size ?? 0;
	}

	if (st.state == 'ready' && !fs.access(IMAGE))
		return { state: 'none' };

	return st;
}

// What the overview and the update page show.
function status() {
	let cfg = config();
	let fw = running_firmware();
	let chk = read_json(CHECK_FILE);
	let img = chk?.release?.image;
	let update = 'unknown';

	if (!chk?.release)
		update = 'unchecked';
	else if (fw.parsed && img?.parsed) {
		if (img.parsed.count > fw.parsed.count)
			update = (img.parsed.revision == cfg.ignore) ? 'ignored' : 'available';
		else if (img.parsed.count < fw.parsed.count)
			update = 'newer';
		else
			update = (img.parsed.hash == fw.parsed.hash) ? 'current' : 'different';
	}

	return {
		firmware: fw,
		auto_check: cfg.auto_check,
		ignore: cfg.ignore,
		checked: chk?.time,
		error: chk?.error,
		release: chk?.release,
		update,
		download: download_state()
	};
}

function free_tmp_bytes() {
	let p = fs.popen('df -k /tmp 2>/dev/null', 'r');
	let out = p ? p.read('all') : '';

	p?.close();

	let m = match(out, /\n\S+\s+[0-9]+\s+[0-9]+\s+([0-9]+)/);

	return m ? +m[1] * 1024 : null;
}

function sha256(path) {
	let p = fs.popen('sha256sum ' + shell_quote(path), 'r');
	let out = p ? p.read('all') : '';

	p?.close();

	return match(out, /^[0-9a-f]{64}/)?.[0];
}

function download() {
	let cfg = config();
	let img = read_json(CHECK_FILE)?.release?.image;
	let cur = download_state();

	if (cur.state == 'downloading' || cur.state == 'verifying')
		return 'A download is already running';

	if (!img?.url || !img?.sha256)
		return 'The latest release has no image with a revision and a SHA-256 digest';

	if (cur.state == 'ready' && cur.sha256 == img.sha256)
		return null;

	fs.unlink(IMAGE);
	fs.unlink(IMAGE + '.part');

	// sysupgrade needs room in RAM next to the image as well.
	let free = free_tmp_bytes();

	if (free != null && free < img.size + 16 * 1024 * 1024) {
		let err = sprintf('Not enough free memory: the image needs %d MiB, %d MiB are free',
			img.size / 1048576 + 16, free / 1048576);

		write_json(DOWNLOAD_FILE, { state: 'failed', error: err });

		return err;
	}

	// readfile runs in this process, so /proc/self is the download itself.
	let st = {
		state: 'downloading',
		pid: +split(fs.readfile('/proc/self/stat') || '', ' ')[0] || null,
		revision: img.parsed.revision,
		name: img.name,
		size: img.size,
		sha256: img.sha256,
		started: time()
	};

	write_json(DOWNLOAD_FILE, st);

	let err = curl(cfg, [ '--connect-timeout', '15', '--retry', '2',
		'--speed-limit', '1024', '--speed-time', '60',
		'-o', IMAGE + '.part', (cfg.mirror || '') + img.url ]);

	if (!err) {
		st.state = 'verifying';
		write_json(DOWNLOAD_FILE, st);

		if (sha256(IMAGE + '.part') != img.sha256)
			err = 'The SHA-256 of the downloaded image does not match the release';
	}

	if (err) {
		fs.unlink(IMAGE + '.part');
		write_json(DOWNLOAD_FILE, { ...st, state: 'failed', pid: null, error: err });

		return err;
	}

	fs.rename(IMAGE + '.part', IMAGE);
	write_json(DOWNLOAD_FILE, { ...st, state: 'ready', pid: null, finished: time() });

	return null;
}

function cancel() {
	let st = download_state();

	if (st.state != 'downloading' && st.state != 'verifying')
		return 'No download is running';

	// The rpcd plugin starts the download in a session of its own: stop curl too.
	if (system([ 'kill', '-TERM', '-' + st.pid ]) != 0)
		system([ 'kill', '-TERM', '' + st.pid ]);

	fs.unlink(IMAGE + '.part');
	write_json(DOWNLOAD_FILE, { state: 'none' });

	return null;
}

// The image must still be the one the release names, and sysupgrade must accept it.
function verify() {
	let st = download_state();

	if (st.state != 'ready')
		return 'No downloaded image';

	if (sha256(IMAGE) != st.sha256)
		return 'The downloaded image has changed since it was verified';

	if (system([ '/sbin/sysupgrade', '--test', IMAGE ]) != 0)
		return 'sysupgrade does not accept the image';

	return null;
}

function upgrade(keep) {
	let err = verify();

	if (err)
		return err;

	let argv = [ '/sbin/sysupgrade' ];

	if (!keep)
		push(argv, '-n');

	push(argv, IMAGE);

	return (system(argv) == 0) ? null : 'sysupgrade failed';
}

function ignore(rev) {
	let c = uci.cursor();

	if (rev)
		c.set('fwupdate', 'main', 'ignore', rev);
	else
		c.delete('fwupdate', 'main', 'ignore');

	c.commit('fwupdate');

	return null;
}

// Check a few minutes after the start and then once a day, at a time that
// differs from router to router. A check that failed, for example before the
// WAN was up, is repeated after an hour.
function daemon() {
	math.srand(time());
	sleep((300 + math.rand() % 600) * 1000);

	while (true) {
		let last = read_json(CHECK_FILE);
		let due = (last?.time ?? 0) + (last?.error ? RETRY_INTERVAL : CHECK_INTERVAL) - time();

		if (due > 0) {
			sleep((due + math.rand() % 600) * 1000);
			continue;
		}

		if (config().auto_check)
			check();
		else
			sleep(CHECK_INTERVAL * 1000);
	}
}

function result(err) {
	if (err) {
		warn(err, '\n');
		exit(1);
	}

	exit(0);
}

switch (ARGV[0]) {
case 'status':
	print(sprintf('%J\n', status()));
	break;

case 'check': {
	let res = check();

	print(sprintf('%J\n', status()));
	exit(res.error ? 1 : 0);
}

case 'download':
	result(download());

case 'cancel':
	result(cancel());

case 'verify':
	result(verify());

case 'upgrade':
	result(upgrade(ARGV[1] != '-n'));

case 'ignore':
	result(ignore(ARGV[1]));

case 'daemon':
	daemon();
	break;

default:
	warn('usage: fwupdate status|check|download|cancel|verify|upgrade [-n]|ignore [revision]|daemon\n');
	exit(2);
}
