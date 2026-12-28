'use strict'
// Starts a program and passes the messages of the Chrome DevTools Protocol between MinorIDE and every process of Node that the
// program has. MinorIDE runs it by `node -e`, on the Mac or in a container, and talks to it by the standard input and output, so
// no port opens. A message ends with a zero byte. The arguments are the text of `inside.cjs` and the program with its own.
const { spawn } = require('node:child_process')
const fs = require('node:fs')
const net = require('node:net')
const os = require('node:os')
const path = require('node:path')

const [inside, program, ...programArguments] = process.argv.slice(1)
// Only the user may enter the folder.
const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'minor-'))
const address = path.join(folder, 's')
const script = path.join(folder, 'inside.cjs')
fs.writeFileSync(script, inside)

const send = (method, params) => process.stdout.write(JSON.stringify({ method, params }) + '\0')

const split = (stream, each) => {
	let parts = []
	stream.on('data', (data) => {
		let start = 0
		for (let end = data.indexOf(0); end >= 0; end = data.indexOf(0, start)) {
			each(Buffer.concat([...parts, data.subarray(start, end)]).toString())
			parts = []
			start = end + 1
		}
		if (start < data.length) parts.push(data.subarray(start))
	})
}

const sockets = new Map()
let count = 0
const server = net.createServer((socket) => {
	const sessionId = 'node' + ++count
	sockets.set(sessionId, socket)
	send('Target.attachedToTarget', { sessionId, targetInfo: { type: 'node' } })
	// Every message is an object.
	split(socket, (text) => process.stdout.write(text.slice(0, -1) + ',"sessionId":"' + sessionId + '"}\0'))
	socket.on('error', () => {})
	socket.on('close', () => {
		sockets.delete(sessionId)
		send('Target.detachedFromTarget', { sessionId })
	})
})

server.listen(address, () => {
	const options = [process.env.NODE_OPTIONS, '--require ' + JSON.stringify(script)].filter(Boolean).join(' ')
	const child = spawn(program, programArguments, {
		// A group of its own, so that the end reaches the processes the program started.
		detached: true,
		// The output is shown as plain text.
		env: { NO_COLOR: '1', ...process.env, MINORIDE_DEBUG: address, NODE_OPTIONS: options },
		stdio: ['ignore', 'pipe', 'pipe'],
	})
	const kill = (signal) => {
		try { process.kill(-child.pid, signal) } catch {}
	}
	const finish = (code) => {
		kill('SIGKILL')
		fs.rmSync(folder, { recursive: true, force: true })
		send('Program.ended', { code })
		process.stdout.write('', () => process.exit(0))
	}
	for (const stream of [child.stdout, child.stderr]) {
		stream.setEncoding('utf8')
		// Node says this at the end of every debugged process and does not wait.
		stream.on('data', (text) => send('Program.output', { text: text.replaceAll('Waiting for the debugger to disconnect...\n', '') }))
	}
	child.on('error', (error) => {
		send('Program.output', { text: error.message + '\n' })
		finish(127)
	})
	// A process that the program left behind may hold its output open.
	child.on('exit', (code) => setTimeout(finish, 1000, code).unref())
	child.on('close', finish)

	split(process.stdin, (text) => {
		const { sessionId, ...message } = JSON.parse(text)
		sockets.get(sessionId)?.write(JSON.stringify(message) + '\0')
	})
	// MinorIDE stopped the program, or is gone.
	process.stdin.on('end', () => {
		kill('SIGTERM')
		setTimeout(kill, 1000, 'SIGKILL')
	})
	process.stdout.on('error', () => kill('SIGKILL'))
})
