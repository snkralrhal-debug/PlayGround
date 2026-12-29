#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="${PROJECT_DIR:-$(cd "$(dirname "$0")" && pwd)}"
RUNTIME_DIR="${RUNTIME_DIR:?RUNTIME_DIR must point to the worker runtime}"
: "${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL}"
: "${CAPTURE_DIR:?Set CAPTURE_DIR to the evidence output directory}"

run() { /usr/bin/time -p "$@"; }
run mkdir -p "$CAPTURE_DIR"
CAPTURE_URL="$CAPTURE_URL" CAPTURE_DIR="$CAPTURE_DIR" RUNTIME_DIR="$RUNTIME_DIR" \
  run node --input-type=module <<'NODE'
import { readFileSync, mkdirSync } from 'node:fs'
import { join } from 'node:path'
import { createRequire } from 'node:module'
import { performance } from 'node:perf_hooks'

const runtime = join(process.env.HOME, '.local/share/omgithub-playwright')
const require = createRequire(join(runtime, 'package.json'))
const { chromium } = require('playwright')
const config = JSON.parse(readFileSync(join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json'), 'utf8'))
const url = process.env.CAPTURE_URL
const output = process.env.CAPTURE_DIR
if (!/^https?:\/\//i.test(url)) throw new Error('CAPTURE_URL must be an absolute HTTP(S) URL.')
mkdirSync(output, { recursive: true })
if (process.platform === 'linux') process.env.DISPLAY ||= ':' + readFileSync(join(runtime, 'display'), 'utf8').trim()
const timed = async (label, action) => {
  const start = performance.now()
  try { return await action() }
  finally { console.log(`timing ${label}: real ${((performance.now() - start) / 1000).toFixed(2)}s`) }
}
const transient = error => Object.assign(error, { exitCode: 75 })
let browser
let exitCode = 0
try {
  browser = await timed('browser launch', () => chromium.launch({ ...config.browser.launchOptions, timeout: 30000 }).catch(transient))
  for (const [name, width, height] of [['desktop', 1280, 800], ['mobile', 390, 844]]) {
    const page = await timed(`${name} page create`, () => browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 }).catch(transient))
    page.setDefaultTimeout(20000)
    const pageErrors = []
    page.on('pageerror', error => pageErrors.push(error.message))
    page.on('response', response => {
      if (response.status() >= 400 && new URL(response.url()).origin === new URL(url).origin) {
        pageErrors.push(`HTTP ${response.status()}: ${response.url()}`)
      }
    })
    const response = await timed(`${name} navigation`, () => page.goto(url, { waitUntil: 'load', timeout: 45000 }).catch(transient))
    if (!response?.ok()) {
      const status = response?.status()
      throw Object.assign(new Error(`Preview navigation failed: HTTP ${status ?? 'unavailable'}`), {
        exitCode: !response || [408, 429, 500, 502, 503, 504].includes(status) ? 75 : 1,
      })
    }
    try {
      await page.locator('body').waitFor({ state: 'visible', timeout: 15000 })
      await page.waitForFunction(() => document.fonts.status === 'loaded', { timeout: 15000 })
      await page.waitForFunction(() => {
        const canvas = document.querySelector('canvas')
        const hasText = (document.body?.innerText || '').trim().length > 8
        const canvasReady = canvas && canvas.width > 0 && canvas.height > 0 && canvas.getBoundingClientRect().width > 0
        return hasText && (canvasReady || document.querySelector('main, [role="main"], #app, #root'))
      }, { timeout: 15000 })
    } catch (error) {
      throw new Error(`Rendered content check failed on ${name}: ${error.message}`)
    }
    if (pageErrors.length) throw new Error(`Page/render errors on ${name}: ${pageErrors.join('; ')}`)
    await timed(`${name} PNG capture`, () => page.screenshot({
      path: join(output, `final-${name}.png`), type: 'png', fullPage: false, timeout: 30000,
    }).catch(error => {
      if (error.name === 'TimeoutError' || !browser.isConnected()) throw transient(error)
      throw error
    }))
    await page.close()
  }
} catch (error) {
  console.error(error)
  exitCode = error.exitCode || 1
} finally {
  if (browser) {
    try { await timed('browser close', () => browser.close()) }
    catch (error) { console.error(error); exitCode ||= 75 }
  }
}
process.exitCode = exitCode
NODE
