import { fileURLToPath } from 'node:url'

export default {
  root: fileURLToPath(new URL('.', import.meta.url)),
  base: './',
  esbuild: { jsx: 'automatic' },
  build: {
    outDir: process.env.FRAME_WEB_OUTPUT || '../Build/Web',
    emptyOutDir: true,
    license: { fileName: 'Web-LICENSES.md' },
    target: 'safari16.4'
  }
}
