// The window scripts/e2e/paste.py pastes into: text fields as real apps have
// them, and what arrived in them, over HTTP on localhost.
const { app, BrowserWindow, clipboard } = require('electron')
const { createHash } = require('node:crypto')
const http = require('node:http')

const port = Number(process.argv.find(a => a.startsWith('--port=')).slice(7))

const KINDS = {
  textarea: '<textarea id="f"></textarea><script>f.read = () => f.value</script>',
  // Chat apps: an editor that is a div.
  editable: '<div id="f" contenteditable></div><script>f.read = () => f.innerText</script>',
  // Rich editors (ProseMirror, Lexical) take the paste themselves and put it
  // in their own way, a moment later.
  rich: `<div id="f" contenteditable><p><br></p></div><script>
    let got = ''
    f.read = () => got
    f.addEventListener('paste', event => {
      event.preventDefault()
      const text = event.clipboardData.getData('text/plain')
      setTimeout(() => { got += text; f.innerHTML = '<p>' + got.replace(/&/g, '&amp;').replace(/</g, '&lt;') + ' </p>' }, 120)
    })</script>`,
  // Terminals and code editors (xterm.js, Monaco) type into a hidden field
  // that is emptied after every input.
  helper: `<pre id="screen"></pre><textarea id="f" style="position:absolute;left:-9999px;width:1px;height:1px"></textarea><script>
    let got = ''
    f.read = () => got
    f.addEventListener('input', () => { got += f.value; f.value = ''; screen.textContent = got })</script>`,
  // A page that keeps its main thread busy when the paste comes.
  slow: `<textarea id="f"></textarea><script>
    f.read = () => f.value
    addEventListener('keydown', () => { const end = Date.now() + 1300; while (Date.now() < end); }, { once: true })</script>`,
}

const page = kind => `<!doctype html><meta charset="utf-8"><title>satz paste test: ${kind}</title>
<style>body{font:16px system-ui;margin:20px}#f{box-sizing:border-box;width:100%;min-height:120px;border:1px solid #888;padding:8px}</style>
<body><script>window.screen_ = 0</script>${KINDS[kind].replace(/\bf\./g, 'document.getElementById("f").').replace(/\bscreen\./g, 'document.getElementById("screen").')}</body>`

// Never the contents: a hash says whether the clipboard is the same again.
async function clipboardPrint() {
  const hash = createHash('sha256')
  // X11 also offers a time stamp, new with every copy.
  if (process.platform === 'linux') return hash.update(await clipboard.readText()).digest('hex').slice(0, 16)
  for (const item of await clipboard.read()) {
    for (const type of [...item.types].sort()) {
      hash.update(type)
      const data = await item.getType(type).catch(() => null)
      if (data) hash.update(typeof data === 'string' ? data : Buffer.from(await data.arrayBuffer()))
    }
  }
  return hash.digest('hex').slice(0, 16)
}

let window
const inPage = code => window.webContents.executeJavaScript(code)

async function answer(url) {
  const get = name => url.searchParams.get(name)
  switch (url.pathname) {
    case '/show': {
      if (process.platform !== 'linux') app.setAccessibilitySupportEnabled(get('ax') === '1')
      const old = window
      window = new BrowserWindow({ width: 520, height: 260, webPreferences: { backgroundThrottling: false } })
      old?.destroy()
      await window.loadURL('data:text/html;charset=utf-8,' + encodeURIComponent(page(get('kind'))))
      app.focus({ steal: true })
      window.show()
      window.focus()
      window.webContents.focus()
      await inPage('document.getElementById("f").focus()')
      return {}
    }
    case '/state': return inPage('({ text: document.getElementById("f").read(), focused: document.hasFocus() && document.activeElement.id === "f" })')
    case '/ax': app.setAccessibilitySupportEnabled(get('on') === '1'); return {}
    case '/clipboard': return { print: await clipboardPrint() }
    case '/copy': await clipboard.writeText(get('text')); return {}
    case '/quit': setTimeout(() => app.exit(0), 50); return {}
  }
  throw new Error('unknown ' + url.pathname)
}

app.on('window-all-closed', () => {})
app.whenReady().then(() => http.createServer(async (request, response) => {
  let body
  try { body = await answer(new URL(request.url, 'http://localhost')) } catch (error) { response.statusCode = 500; body = { error: String(error) } }
  response.setHeader('Content-Type', 'application/json')
  response.end(JSON.stringify(body))
}).listen(port, '127.0.0.1'))
