import { readFileSync } from "node:fs"
import vue from "@vitejs/plugin-vue"
import { defineConfig } from "vite"

// Puts the script and the styles into index.html, which Crystal embeds.
function singleFile() {
  return {
    name: "single-file",
    enforce: "post",
    generateBundle(_, bundle) {
      const page = bundle["index.html"]
      const files = Object.values(bundle).filter((file) => file !== page)
      const text = (extension) =>
        files
          .filter((file) => file.fileName.endsWith(extension))
          .map((file) => file.code ?? file.source)
          .join("\n")
          .trim()
      const license = readFileSync(new URL("./node_modules/vue/LICENSE", import.meta.url), "utf8")
      const script = text(".js").replaceAll("</script", "<\\/script").replaceAll("<!--", "<\\!--")
      page.source =
        page.source
          .replace(/\s*<script[^>]*src=[^>]*><\/script>/, () => `\n    <script type="module">${script}</script>`)
          .replace(/\s*<link[^>]*rel="stylesheet"[^>]*>/, () => `\n    <style>${text(".css")}</style>`)
          .replace("<head>", () => `<!-- Built from web/ with \`make web\`. Do not edit.\n\nContains Vue ${vueVersion}:\n\n${license.trim()}\n-->\n  <head>`)
          .trim() + "\n"
      for (const file of files) delete bundle[file.fileName]
    },
  }
}

const vueVersion = JSON.parse(readFileSync(new URL("./node_modules/vue/package.json", import.meta.url), "utf8")).version

export default defineConfig({
  base: "./",
  plugins: [vue(), singleFile()],
  define: { __VUE_OPTIONS_API__: "false" },
  build: {
    outDir: "../src/prostore/web",
    emptyOutDir: false,
    target: "es2022",
    cssTarget: "chrome123",
    modulePreload: { polyfill: false },
    assetsInlineLimit: 0,
  },
  // `npx vite` for development, with a server started by `make example-web`.
  server: { proxy: { "/api": "http://127.0.0.1:8081" } },
})
