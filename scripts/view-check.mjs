#!/usr/bin/env node
'use strict';

/*
 * Renders the System DNS integration card with a stubbed LuCI environment and
 * asserts what the user sees. The card used to read only the `server` options
 * in UCI, so it displayed "None" on routers where the WAN provides the
 * upstreams through /tmp/resolv.conf.d/resolv.conf.auto. This test pins the
 * visible result of every upstream mode reported by the rpcd backend.
 */

import fs from 'node:fs';

const VIEW_PATH = 'htdocs/luci-static/resources/view/oxidns/overview.js';

// LuCI extends String with a printf-style formatter.
String.prototype.format = function () {
	const args = arguments;
	let index = 0;
	return this.replace(/%[sd]/g, () => args[index++]);
};

function element(tag, attrs, children) {
	const node = {
		tag: tag,
		attrs: attrs || {},
		children: children === undefined ? [] : [].concat(children)
	};

	node.setAttribute = (name, value) => {
		node.attrs[name] = value;
	};

	return node;
}

function textOf(node) {
	if (node === null || node === undefined)
		return '';
	if (typeof node === 'string')
		return node;
	if (Array.isArray(node))
		return node.map(textOf).join(' ');
	if (node.children && node.children.length)
		return textOf(node.children);
	if (typeof node.textContent === 'string')
		return node.textContent;
	return '';
}

const modals = [];
const rpcQueues = {};
const pollCallbacks = [];
const elements = {};

function deferred() {
	let resolve, reject;
	const promise = new Promise((res, rej) => {
		resolve = res;
		reject = rej;
	});

	return { promise, resolve, reject };
}

function fakeNode(id) {
	const node = {
		id: id,
		children: [],
		attrs: {},
		textContent: '',
		appendChild(child) {
			node.children.push(child);
		},
		removeChild(child) {
			const index = node.children.indexOf(child);
			if (index !== -1)
				node.children.splice(index, 1);
		},
		setAttribute(name, value) {
			node.attrs[name] = value;
		}
	};

	Object.defineProperty(node, 'firstChild', {
		get: () => node.children[0] || null
	});

	return node;
}

function findById(node, id) {
	if (!node || typeof node !== 'object')
		return null;
	if (node.attrs && node.attrs.id === id)
		return node;
	for (const child of node.children || []) {
		const found = findById(child, id);
		if (found)
			return found;
	}
	return null;
}

const stubs = {
	view: { extend: (view) => view },
	rpc: {
		declare: (declaration) => function () {
			const queue = rpcQueues[declaration.method];
			if (queue && queue.length)
				return queue.shift()();
			return Promise.resolve({});
		}
	},
	ui: {
		showModal(title, children) {
			modals.push({ title: title, children: children, text: textOf(children) });
		},
		hideModal() {},
		addNotification() {}
	},
	poll: { add(callback) { pollCallbacks.push(callback); } },
	L: {
		resolveDefault: (promise, fallback) => Promise.resolve(promise).then(
			(value) => (value === null || value === undefined) ? fallback : value,
			() => fallback)
	},
	_: (text) => text,
	i18n: { translate: (text) => text, message: () => '' },
	document: {
		getElementById: (id) => elements[id] || (elements[id] = fakeNode(id))
	},
	window: { location: { href: 'http://router/', hostname: 'router' } },
	URL: URL
};

function loadView() {
	const source = fs.readFileSync(VIEW_PATH, 'utf8');
	const factory = new Function(
		'view', 'rpc', 'ui', 'poll', 'L', '_', 'E', 'i18n', 'document', 'window', 'URL',
		source);

	return factory(
		stubs.view, stubs.rpc, stubs.ui, stubs.poll, stubs.L, stubs._,
		element, stubs.i18n, stubs.document, stubs.window, stubs.URL);
}

function renderDnsSection(view, dns) {
	const tree = view.render({ status: {}, dns: dns });

	for (const section of tree.children || []) {
		const text = textOf(section);
		if (text.indexOf('System DNS integration') !== -1)
			return text.replace(/\s+/g, ' ').trim();
	}

	throw new Error('the DNS integration section is missing from the rendered view');
}

const BASE = {
	ok: true,
	supported: true,
	dnsmasq_running: true,
	service_running: true,
	managed: false,
	can_enable: true,
	can_disable: false,
	target: '127.0.0.1#5335',
	port: '5335',
	listener_active: true,
	forward: '127.0.0.1#5335',
	forward_present: false,
	generic_servers: [],
	domain_servers: [],
	previous_servers: [],
	auto_servers: [],
	auto_source: '',
	auto_active: false,
	upstream_mode: 'none',
	noresolv: '',
	noresolv_set: false,
	message: '',
	warning: '',
	dnsmasq_port: '53',
	dnsmasq_port_set: true,
	dnsmasq_dns_disabled: false,
	oxidns_configured_53: false,
	oxidns_53_listener_active: false
};

const CASES = [
	{
		name: 'upstreams come from the resolv file only',
		dns: Object.assign({}, BASE, {
			auto_servers: ['223.5.5.5', '119.29.29.29'],
			auto_source: '/tmp/resolv.conf.d/resolv.conf.auto',
			auto_active: true,
			upstream_mode: 'auto'
		}),
		expect: [
			'223.5.5.5, 119.29.29.29',
			'from /tmp/resolv.conf.d/resolv.conf.auto, added by the WAN connection, not stored in UCI'
		]
	},
	{
		name: 'explicit and resolv-file upstreams are merged',
		dns: Object.assign({}, BASE, {
			generic_servers: ['1.1.1.1'],
			auto_servers: ['223.5.5.5'],
			auto_source: '/tmp/resolv.conf.d/resolv.conf.auto',
			auto_active: true,
			upstream_mode: 'mixed'
		}),
		expect: ['1.1.1.1, 223.5.5.5']
	},
	{
		name: 'noresolv suppresses the resolv file',
		dns: Object.assign({}, BASE, {
			noresolv: '1',
			noresolv_set: true
		}),
		expect: [
			'resolv file ignored because noresolv is set',
			'None (all domains use the upstreams above)'
		]
	},
	{
		name: 'an enabled integration reports the managed forward',
		dns: Object.assign({}, BASE, {
			managed: true,
			can_enable: false,
			can_disable: true,
			forward_present: true,
			generic_servers: ['127.0.0.1#5335'],
			domain_servers: ['/example.com/8.8.8.8'],
			previous_servers: ['1.1.1.1', '9.9.9.9'],
			upstream_mode: 'managed',
			noresolv: '1',
			noresolv_set: true
		}),
		expect: [
			'127.0.0.1#5335',
			'all queries are forwarded to OxiDNS; before enabling: 1.1.1.1, 9.9.9.9',
			'/example.com/8.8.8.8'
		]
	},
	{
		name: 'dnsmasq is unavailable',
		dns: { ok: true, supported: false, message: 'dnsmasq is not available' },
		expect: ['Unavailable', 'dnsmasq is not available'],
		// The failing card must not claim an upstream it could not read.
		forbid: ['223.5.5.5']
	},
	{
		name: 'OxiDNS serves port 53 with dnsmasq DNS disabled',
		dns: Object.assign({}, BASE, {
			dnsmasq_port: '0',
			dnsmasq_dns_disabled: true,
			oxidns_configured_53: true,
			oxidns_53_listener_active: true,
			target: '',
			port: '',
			listener_active: false,
			can_enable: false,
			message: 'dnsmasq DNS is disabled (port 0); system DNS integration is not applicable'
		}),
		expect: [
			'Direct takeover',
			'Port 53 (direct)',
			'LAN clients use OxiDNS directly',
			'DHCP lease names'
		],
		// The specific takeover state must replace the generic "not applicable" text.
		forbid: ['Not enabled', 'system DNS integration is not applicable']
	},
	{
		name: 'OxiDNS stopped while owning port 53',
		dns: Object.assign({}, BASE, {
			dnsmasq_port: '0',
			dnsmasq_dns_disabled: true,
			oxidns_configured_53: true,
			service_running: false,
			target: '',
			port: '',
			listener_active: false,
			can_enable: false,
			message: 'dnsmasq DNS is disabled (port 0); system DNS integration is not applicable'
		}),
		expect: [
			'Configured, not listening',
			'Port 53 (direct, not listening)',
			'All LAN DNS resolution is failing'
		],
		forbid: ['LAN clients use OxiDNS directly']
	},
	{
		name: 'OxiDNS configured for port 53 but not listening',
		dns: Object.assign({}, BASE, {
			dnsmasq_port: '0',
			dnsmasq_dns_disabled: true,
			oxidns_configured_53: true,
			oxidns_53_listener_active: false,
			target: '',
			port: '',
			listener_active: false,
			can_enable: false,
			message: 'dnsmasq DNS is disabled (port 0); system DNS integration is not applicable'
		}),
		expect: [
			'Configured, not listening',
			'Port 53 (direct, not listening)',
			'not listening on port 53'
		],
		// Configuring port 53 is not proof that OxiDNS owns it.
		forbid: ['LAN clients use OxiDNS directly']
	}
];

const view = loadView();
const failures = [];

for (const testCase of CASES) {
	let text;
	try {
		text = renderDnsSection(view, testCase.dns);
	}
	catch (error) {
		failures.push(`${testCase.name}: ${error.message}`);
		continue;
	}

	for (const needle of testCase.expect || []) {
		if (text.indexOf(needle) === -1)
			failures.push(`${testCase.name}: missing ${JSON.stringify(needle)} in "${text}"`);
	}
	for (const needle of testCase.forbid || []) {
		if (text.indexOf(needle) !== -1)
			failures.push(`${testCase.name}: unexpected ${JSON.stringify(needle)} in "${text}"`);
	}
}

/*
 * Normal mode warns about hostname-based encrypted upstreams that carry
 * neither a Dial address nor a Bootstrap server. Build the smallest document
 * shape the warning helper reads instead of pulling in the YAML parser.
 */
function mapNode(values) {
	return {
		get: (key) => values[key]
	};
}

function seqNode(items) {
	return { items: items };
}

function makeDoc(data) {
	function wrap(value) {
		if (Array.isArray(value))
			return seqNode(value.map(wrap));
		if (value && typeof value === 'object')
			return mapNode(Object.fromEntries(
				Object.entries(value).map(([ key, child ]) => [ key, wrap(child) ])));
		return value;
	}

	return {
		getIn: (path) => {
			let current = data;

			for (const key of path) {
				if (current == null)
					return undefined;
				current = current[key];
			}

			return current === undefined ? undefined : wrap(current);
		}
	};
}

function loadGuided() {
	const source = fs.readFileSync('htdocs/luci-static/resources/view/oxidns/config-guided.js', 'utf8');
	const factory = new Function(
		'baseclass', 'ui', 'adfilter', '_', 'E', 'document', 'window',
		source);

	return factory(
		{ extend: (object) => object },
		{},
		{},
		stubs._,
		element,
		{ querySelectorAll: () => [] },
		{});
}

function guidedWarnings(guided, data) {
	return guided.warnings(makeDoc(data));
}

function forwardDoc(upstream) {
	return {
		plugins: [
			{
				type: 'forward',
				tag: 'forward_main',
				args: { upstreams: [ upstream ] }
			}
		]
	};
}

const guided = loadGuided();
const guidedCases = [
	{
		name: 'hostname DoH upstream without bootstrap or dial address',
		doc: forwardDoc({ addr: 'https://dns.google/dns-query' }),
		expect: 1,
		needle: 'dns.google'
	},
	{
		name: 'hostname DoT upstream with a bootstrap server',
		doc: forwardDoc({ addr: 'tls://dns.google:853', bootstrap: '223.5.5.5:53' }),
		expect: 0
	},
	{
		name: 'hostname DoH upstream with a dial address',
		doc: forwardDoc({ addr: 'https://dns.google/dns-query', dial_addr: '8.8.8.8' }),
		expect: 0
	},
	{
		name: 'IP-literal DoT upstream needs no bootstrap',
		doc: forwardDoc({ addr: 'tls://8.8.8.8' }),
		expect: 0
	},
	{
		name: 'unbracketed IPv6 upstream is not treated as a hostname',
		doc: forwardDoc({ addr: 'tls://2001:db8::1' }),
		expect: 0
	},
	{
		name: 'plain UDP upstream needs no bootstrap',
		doc: forwardDoc({ addr: '223.5.5.5' }),
		expect: 0
	}
];

for (const testCase of guidedCases) {
	let warnings;
	try {
		warnings = guidedWarnings(guided, testCase.doc);
	}
	catch (error) {
		failures.push(`${testCase.name}: ${error.message}`);
		continue;
	}

	if (warnings.length !== testCase.expect)
		failures.push(`${testCase.name}: expected ${testCase.expect} warning(s), got ${warnings.length}: ${JSON.stringify(warnings)}`);
	else if (testCase.needle && !warnings.join(' ').includes(testCase.needle))
		failures.push(`${testCase.name}: missing ${JSON.stringify(testCase.needle)} in ${JSON.stringify(warnings)}`);
}

/*
 * Stopping OxiDNS while dnsmasq's DNS is disabled (port 0) and OxiDNS owns
 * port 53 breaks DNS for every LAN client, so the stop button must confirm
 * just as it does for a managed system DNS integration.
 */
const RUNNING_STATUS = {
	ok: true,
	core: { installed: true, version: '1.0.0' },
	service_status: { running: true, enabled: true }
};

const TAKEOVER_DNS = Object.assign({}, BASE, {
	managed: false,
	dnsmasq_port: '0',
	dnsmasq_dns_disabled: true,
	oxidns_configured_53: true,
	oxidns_53_listener_active: true,
	service_running: true,
	target: '',
	port: '',
	listener_active: false,
	can_enable: false,
	message: ''
});

function clickStop(view) {
	const tree = view.render({ status: RUNNING_STATUS, dns: view.__dns || BASE });
	return findById(tree, 'oxidns-service-stop');
}

modals.length = 0;
for (const key of Object.keys(rpcQueues))
	delete rpcQueues[key];
{
	const view = loadView();
	view.__dns = TAKEOVER_DNS;
	/* A click either waits for the confirmation or starts the service call.
	 * Keep that call pending so neither outcome can refresh the page later and
	 * consume the deferred responses installed by the race test. */
	rpcQueues.service_stop = [() => new Promise(() => {})];
	const button = clickStop(view);

	if (!button)
		failures.push('direct takeover: the Stop button is missing');
	else {
		button.attrs.click({ preventDefault() {} });
		if (modals.length !== 1)
			failures.push(`direct takeover: expected a stop confirmation, got ${modals.length} modal(s)`);
		else if (modals[0].title !== 'Stop OxiDNS' || modals[0].text.indexOf('port 53') === -1)
			failures.push(`direct takeover: stop confirmation does not mention port 53: ${JSON.stringify(modals[0].text)}`);
	}
}

modals.length = 0;
for (const key of Object.keys(rpcQueues))
	delete rpcQueues[key];
{
	const view = loadView();
	view.__dns = BASE;
	/* Keep the service call pending so its refresh cannot consume the deferred
	 * responses the race test below installs. */
	rpcQueues.service_stop = [() => new Promise(() => {})];
	const button = clickStop(view);

	if (button) {
		button.attrs.click({ preventDefault() {} });
		const dnsWarning = modals.some((modal) => /LAN DNS/.test(modal.text));
		if (dnsWarning)
			failures.push('no takeover: stopping must not warn about LAN DNS');
	}
}

/*
 * Forced refreshes bypass the in-flight guard. When a slower older request
 * resolves after a newer forced one, its stale result must not overwrite the
 * fresh state.
 */
pollCallbacks.length = 0;
for (const key of Object.keys(rpcQueues))
	delete rpcQueues[key];
modals.length = 0;
{
	const view = loadView();
	view.render({ status: RUNNING_STATUS, dns: Object.assign({}, BASE, { message: 'initial' }) });
	const refresh = pollCallbacks.pop();

	const newerStatus = Object.assign({}, RUNNING_STATUS, {
		core: { installed: true, version: '2.0.0' }
	});
	const olderStatus = Object.assign({}, RUNNING_STATUS, {
		core: { installed: true, version: '1.0.0' }
	});
	const newerDns = Object.assign({}, BASE, { message: 'newer' });
	const olderDns = Object.assign({}, BASE, { message: 'older' });

	const statusOlder = deferred();
	const statusNewer = deferred();
	const dnsOlder = deferred();
	const dnsNewer = deferred();

	rpcQueues.status = [() => statusOlder.promise, () => statusNewer.promise];
	rpcQueues.dns_integration_status = [() => dnsOlder.promise, () => dnsNewer.promise];

	const first = refresh(true);
	const second = refresh(true);

	statusNewer.resolve(newerStatus);
	dnsNewer.resolve(newerDns);
	statusOlder.resolve(olderStatus);
	dnsOlder.resolve(olderDns);

	await Promise.all([first, second]);

	const coreText = textOf(elements['oxidns-core']);
	const noteText = textOf(elements['oxidns-dns-integration-note']);

	if (coreText.indexOf('2.0.0') === -1)
		failures.push(`stale refresh overwrote the newer core status: ${JSON.stringify(coreText)}`);
	if (noteText.indexOf('newer') === -1)
		failures.push(`stale DNS refresh overwrote the newer state: ${JSON.stringify(noteText)}`);
}

if (failures.length) {
	console.error(failures.join('\n'));
	process.exit(1);
}

console.log(`DNS card render checks passed (${CASES.length + guidedCases.length + 3} cases)`);
