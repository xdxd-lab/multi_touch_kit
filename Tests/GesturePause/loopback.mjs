// Node.js 22.4+。只使用動態 loopback 埠、模擬觸點與 dry-run，執行前先建置 mtk-server。
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { createSocket } from 'node:dgram'
import { once } from 'node:events'
import { connect } from 'node:net'
import { setTimeout as delay } from 'node:timers/promises'

const pause = JSON.stringify({ type: 'gestures', paused: true })
const resume = JSON.stringify({ type: 'gestures', paused: false })

async function until(predicate, label) {
  const end = Date.now() + 5000
  while (!predicate()) {
    if (Date.now() > end) throw Error('逾時，等待' + label)
    await delay(10)
  }
}

// 以原始 socket 指定 Origin，握手後立刻要求暫停。回傳斷線前收到的所有資料
async function pauseAs(origin, port) {
  const socket = connect(port, '127.0.0.1'), closed = once(socket, 'close')
  let received = ''
  socket.setTimeout(5000, () => socket.destroy(Error('逾時，等待伺服器斷線')))
  socket.setEncoding('latin1').on('data', text => { received += text })
  const body = Buffer.from(pause)
  socket.write(Buffer.concat([Buffer.from([
    'GET / HTTP/1.1', 'Host: 127.0.0.1', 'Upgrade: websocket', 'Connection: Upgrade',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==', 'Sec-WebSocket-Version: 13', 'Origin: ' + origin, '', ''
  ].join('\r\n')), Buffer.from([0x81, 0x80 | body.length, 0, 0, 0, 0]), body]))
  await closed
  return received
}

// checkOrigin：以 --ws-allow-origin 啟動。Node.js 的 WebSocket 不送 Origin，其餘流程應完全相同
async function run(enabled, checkOrigin = false) {
  const udp = createSocket('udp4'), tuio = createSocket('udp4')
  const counts = { frame: 0, udp: 0, tuio: 0 }
  udp.on('message', data => { if (JSON.parse(data).type === 'frame') counts.udp++ })
  tuio.on('message', data => { if (data.includes('/tuio/2Dcur') && data.includes('set\0')) counts.tuio++ })
  let server, a, b, log = ''
  try {
    for (const socket of [udp, tuio]) {
      socket.bind(0, '127.0.0.1')
      await once(socket, 'listening')
    }
    const env = { ...process.env, MTK_CALIBRATION: 'off' }
    delete env.MTK_TEST_SIMULATE_GRANT
    server = spawn(process.argv[2] ?? '.build/debug/mtk-server', [
      '--simulate-pattern', 'calibration', '--ws', '0',
      '--udp', '127.0.0.1:' + udp.address().port, '--tuio', '127.0.0.1:' + tuio.address().port,
      ...(enabled ? ['--gestures-dry-run'] : []),
      ...(checkOrigin ? ['--ws-allow-origin', 'https://example.com'] : [])
    ], { env, stdio: ['ignore', 'pipe', 'inherit'] })
    server.stdout.setEncoding('utf8').on('data', text => { log += text })
    const url = () => log.match(/ws:\/\/127\.0\.0\.1:[1-9]\d*(?=\n)/)?.[0]
    await until(url, '動態 WebSocket 埠')
    a = new WebSocket(url())
    a.onmessage = event => { if (JSON.parse(event.data).type === 'frame') counts.frame++ }
    await once(a, 'open')
    const transitions = () => log.match(/手勢：用戶端[^\n]+/g) ?? []
    const gestures = () => log.split('[手勢 dry-run]').length - 1
    const before = gestures()
    a.send('{')
    a.send('{"type":"gestures","paused":1}')
    a.send(Buffer.from(pause))
    if (enabled) await until(() => gestures() > before, '初始手勢')
    if (checkOrigin) {
      const received = await pauseAs('https://evil.example', new URL(url()).port)
      assert.match(received, /^HTTP\/1\.1 400 /)
      assert.doesNotMatch(received, /"type"/)
      await until(() => log.includes('拒絕網頁來源：https://evil.example'), '拒絕紀錄')
      const atReject = gestures()
      await until(() => gestures() > atReject, '拒絕後手勢仍運作')
    }
    assert.deepEqual(transitions(), [])
    a.send(pause)
    a.send(pause)
    if (enabled) await until(() => transitions().length, '暫停')
    const atPause = gestures()
    // 另一個程序也要求暫停。等它收到後續觸點再解除第一條連線的要求。
    if (enabled) {
      b = spawn(process.execPath, ['-e', [
        'const ws = new WebSocket(process.argv[1])',
        'ws.onopen = () => ws.send(process.argv[2])',
        'let frames = 0',
        'ws.onmessage = e => { if (JSON.parse(e.data).type === "frame" && ++frames === 20) console.log("ready") }'
      ].join('\n'), url(), pause], { stdio: ['ignore', 'pipe', 'inherit'] })
      let ready = false
      b.stdout.on('data', () => { ready = true })
      await until(() => ready, '第二條連線')
    }
    a.send(resume)
    a.send(resume)
    // 靜止的校正點只在按下時送 TUIO set。跨過至少三次新按下，同時核對兩條 JSON 串流。
    const initial = { ...counts }
    await until(() => counts.tuio >= initial.tuio + 3 && counts.frame > initial.frame + 30 &&
      counts.udp > initial.udp + 30, '三種觸點輸出')
    assert.equal(gestures(), atPause)
    if (enabled) {
      assert.deepEqual(transitions(), ['手勢：用戶端要求暫停'])
      b.kill('SIGKILL')
      await until(() => gestures() > atPause, '異常斷線後恢復手勢')
      a.send(pause)
      await until(() => transitions().length >= 3, '再次暫停')
      a.send(resume)
      await until(() => transitions().length >= 4, '主動解除')
      a.send(pause)
      await until(() => transitions().length >= 5, '關閉前暫停')
      a.close()
      await until(() => transitions().length >= 6, '正常關閉後恢復')
      assert.deepEqual(transitions(), Array(3).fill(['手勢：用戶端要求暫停', '手勢：用戶端已解除暫停']).flat())
    } else {
      assert.deepEqual(transitions(), [])
    }
    console.log('PASS', { enabled, checkOrigin, counts, transitions: transitions() })
  } catch (error) {
    console.error(log, counts)
    throw error
  } finally {
    a?.close()
    if (b && !b.killed) b.kill()
    udp.close()
    tuio.close()
    if (server?.pid && server.exitCode === null && server.signalCode === null) {
      const exit = once(server, 'exit')
      server.kill('SIGTERM')
      const timer = setTimeout(() => server.kill('SIGKILL'), 3000)
      try { assert.deepEqual(await exit, [0, null]) } finally { clearTimeout(timer) }
    }
  }
}

await run(true)
await run(false)
await run(true, true)
