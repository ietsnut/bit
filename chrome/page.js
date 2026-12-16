// The Bit button on every page: click it (or press ⌥⇧S), then click any element to send it to your Bit chat.
(() => {
  if (window.top !== window || document.getElementById('bit-pick')) return
  const host = document.createElement('div')
  host.id = 'bit-pick'
  const root = host.attachShadow({ mode: 'closed' })
  root.innerHTML = `
    <style>
      button { position: fixed; right: 18px; bottom: 18px; z-index: 2147483647; width: 40px; height: 40px; border-radius: 20px;
        border: 1px solid rgba(255,255,255,.14); background: #1e1f22; box-shadow: 0 6px 20px rgba(0,0,0,.35); cursor: pointer;
        display: grid; place-items: center; padding: 0; opacity: .55; transition: opacity .15s, transform .15s }
      button:hover, button.on { opacity: 1; transform: scale(1.06) }
      button.done { background: #1c7c45 }
      svg { width: 20px; height: 20px }
      .box { position: fixed; z-index: 2147483646; pointer-events: none; border: 2px solid #ff6333; border-radius: 6px;
        background: rgba(255,99,51,.10); display: none; transition: all .06s }
    </style>
    <div class="box"></div>
    <button title="Pick something for Bit (⌥⇧S)"><svg viewBox="0 0 106.96 108.89"><path fill="#ff6333" d="M51.11.04c72.27-2.420,75.02,105.84,4.570,108.79C-15.99,111.83-19.5,2.41,51.11.04ZM49.53,4.77C32.75,5.39,12.77,23.49,6.89,38.58c-8.830,22.670,4.370,35.010,26.620,25.810,16.760-6.930,36.610-29.340,32.530-48.720-1.480-7.040-9.680-11.160-16.510-10.910ZM82.91,41.39c-13.910,1.750-29.260,14.910-36.260,26.600-15.460,25.830-1.100,45.710,26.920,30.880,13.370-7.080,28.180-24.350,29.350-39.900.94-12.580-8.030-19.090-20-17.590Z"/></svg></button>`
  document.documentElement.appendChild(host)
  const button = root.querySelector('button'), box = root.querySelector('.box')
  let picking = false, target = null

  const selector = el => {
    const parts = []
    for (let e = el; e && e.nodeType === 1 && parts.length < 5; e = e.parentElement) {
      if (e.id) { parts.unshift('#' + CSS.escape(e.id)); break }
      let p = e.tagName.toLowerCase()
      const cls = [...e.classList].slice(0, 2).map(c => '.' + CSS.escape(c)).join('')
      if (cls) p += cls
      const same = e.parentElement ? [...e.parentElement.children].filter(c => c.tagName === e.tagName) : []
      if (same.length > 1) p += `:nth-of-type(${same.indexOf(e) + 1})`
      parts.unshift(p)
    }
    return parts.join(' > ')
  }
  const show = el => {
    const r = el.getBoundingClientRect()
    Object.assign(box.style, { display: 'block', left: r.left - 2 + 'px', top: r.top - 2 + 'px', width: r.width + 'px', height: r.height + 'px' })
  }
  const stop = () => {
    picking = false; target = null; box.style.display = 'none'; button.classList.remove('on')
    removeEventListener('mousemove', move, true); removeEventListener('click', click, true); removeEventListener('keydown', key, true)
  }
  const move = e => {
    const el = document.elementFromPoint(e.clientX, e.clientY)
    if (el && el !== host) { target = el; show(el) }
  }
  const key = e => { if (e.key === 'Escape') { e.preventDefault(); stop() } }
  const click = async e => {
    if (e.composedPath().includes(host)) return
    e.preventDefault(); e.stopPropagation()
    const el = target
    stop()
    if (!el) return
    const r = el.getBoundingClientRect()
    host.style.display = 'none'
    await new Promise(f => requestAnimationFrame(() => requestAnimationFrame(f)))
    const sent = await chrome.runtime.sendMessage({
      rect: { x: r.left, y: r.top, width: r.width, height: r.height }, dpr: devicePixelRatio,
      url: location.href, title: document.title, selector: selector(el), html: el.outerHTML.slice(0, 1500),
    }).catch(e => String(e))
    host.style.display = ''
    button.classList.add(sent === true ? 'done' : 'on')
    button.title = sent === true ? 'Sent to Bit' : 'Bit isn’t reachable: ' + sent
    setTimeout(() => { button.classList.remove('done', 'on'); button.title = 'Pick something for Bit (⌥⇧S)' }, 1500)
  }
  const pick = () => {
    if (picking) return stop()
    picking = true; button.classList.add('on')
    addEventListener('mousemove', move, true); addEventListener('click', click, true); addEventListener('keydown', key, true)
  }
  button.addEventListener('click', e => { e.stopPropagation(); pick() })
  chrome.runtime.onMessage.addListener(m => { if (m === 'pick') pick() })
})()
