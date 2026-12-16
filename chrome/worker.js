// Takes the screenshot of what was picked and hands it to the Bit host on this Mac.
const start = tab => chrome.tabs.sendMessage(tab.id, 'pick').catch(() => {})
chrome.action.onClicked.addListener(start)
chrome.commands.onCommand.addListener((c, tab) => c === 'pick' && tab && start(tab))

chrome.runtime.onMessage.addListener((m, sender, done) => {
  send(m, sender.tab).then(() => done(true), e => done(String(e)))
  return true
})

async function send(m, tab) {
  const shot = await chrome.tabs.captureVisibleTab(tab.windowId, { format: 'png' })
  const bmp = await createImageBitmap(await (await fetch(shot)).blob())
  const s = m.dpr, pad = 12
  const x = Math.max(0, (m.rect.x - pad) * s), y = Math.max(0, (m.rect.y - pad) * s)
  const w = Math.min(bmp.width - x, (m.rect.width + pad * 2) * s), h = Math.min(bmp.height - y, (m.rect.height + pad * 2) * s)
  const canvas = new OffscreenCanvas(w, h)
  canvas.getContext('2d').drawImage(bmp, x, y, w, h, 0, 0, w, h)
  const bytes = new Uint8Array(await (await canvas.convertToBlob({ type: 'image/png' })).arrayBuffer())
  let bin = ''
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  const r = await fetch('http://127.0.0.1:47824/pick', {
    method: 'POST',
    body: JSON.stringify({ url: m.url, title: m.title, selector: m.selector, html: m.html, image: 'data:image/png;base64,' + btoa(bin) }),
  })
  if (!r.ok) throw new Error('Bit answered ' + r.status)
}
