'use strict'
// Runs in every process of the debugged program before its own code. A thread beside the program speaks for the debugger of V8,
// which answers there even while the program stands.
const { isMainThread, Worker } = require('node:worker_threads')

function beside() {
	const { workerData } = require('node:worker_threads')
	const { Session } = require('node:inspector')
	const socket = require('node:net').connect(workerData.address)
	const session = new Session()
	session.connectToMainThread()

	const send = (message) => socket.write(JSON.stringify(message) + '\0')
	const set = (at, value) => {
		Atomics.store(workerData.state, at, value)
		Atomics.notify(workerData.state, at)
	}
	// Nobody will answer, the program runs without a debugger.
	const go = () => {
		set(0, 1)
		set(1, 1 << 30)
	}

	// Packages and Node itself run without asking.
	const own = new Set()
	session.on('inspectorNotification', (message) => {
		const { method, params } = message
		if (method === 'Debugger.scriptParsed') {
			if (!params.url) return
			// Only their names are shown.
			if (params.url.startsWith('node:') || params.url.includes('/node_modules/')) return send({ method, params: { scriptId: params.scriptId, url: params.url } })
			own.add(params.scriptId)
		} else if (method === 'Debugger.paused' && params.reason === 'instrumentation' && !own.has(params.data?.scriptId)) {
			return session.post('Debugger.resume')
		}
		send(message)
	})

	// Node does not always wake this thread for a message of V8, which then waits for the next thing to happen here.
	setInterval(() => {}, 10)

	let parts = []
	socket.on('data', (data) => {
		let start = 0
		for (let end = data.indexOf(0); end >= 0; end = data.indexOf(0, start)) {
			receive(JSON.parse(Buffer.concat([...parts, data.subarray(start, end)]).toString()))
			parts = []
			start = end + 1
		}
		if (start < data.length) parts.push(data.subarray(start))
	})
	const receive = ({ id, method, params }) => {
		if (method === 'Runtime.runIfWaitingForDebugger') return set(0, 1)
		// The module of this number has its breakpoints.
		if (method === 'Module.run') return set(1, params.number)
		try {
			session.post(method, params, (error, result) => send(error ? { id, error: { message: error.message } } : { id, result }))
		} catch (error) {
			send({ id, error: { message: error.message } })
		}
	}
	require('node:worker_threads').parentPort.on('message', (params) => send({ method: 'Module.loading', params }))
	socket.on('error', go)
	socket.on('close', () => {
		go()
		session.disconnect()
	})
}

if (isMainThread && process.env.MINORIDE_DEBUG) {
	const state = new Int32Array(new SharedArrayBuffer(8))
	const worker = new Worker('(' + beside + ')()', { env: {}, eval: true, execArgv: [], workerData: { address: process.env.MINORIDE_DEBUG, state } })
	worker.unref()
	// The program must not wait for good when the thread fails.
	worker.on('error', () => {})
	const until = (at, value) => {
		// Short waits, between them V8 answers the thread.
		const end = Date.now() + 30000
		for (let now = Atomics.load(state, at); now < value && Date.now() < end; now = Atomics.load(state, at)) Atomics.wait(state, at, now, 2)
	}
	until(0, 1)

	// Vitest gives its scripts source maps when somebody debugs them, which it finds out by the address of the debugger.
	const inspector = require('node:inspector')
	const { url } = inspector
	inspector.url = () => url() ?? 'ws://127.0.0.1/minoride'

	// V8 does not stop before a CommonJS module runs, so it is announced here.
	const { Module } = require('node:module')
	const { pathToFileURL } = require('node:url')
	const compile = Module.prototype._compile
	let number = 0
	Module.prototype._compile = function (content, filename, ...rest) {
		if (typeof content === 'string' && !filename.includes('/node_modules/')) {
			const map = content.lastIndexOf('//# sourceMappingURL=')
			const current = ++number
			// The source of one without a map is the file.
			worker.postMessage({ number: current, source: map < 0 ? undefined : content, url: pathToFileURL(filename).href, sourceMapURL: map < 0 ? '' : content.slice(map + 21).split('\n', 1)[0].trim() })
			until(1, current)
		}
		return compile.call(this, content, filename, ...rest)
	}
}
