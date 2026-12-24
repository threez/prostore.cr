// Routes live in the hash. Each entry of the browser history also stores
//
//   pos    its position, to get back to it with history.go
//   trail  the pages that led to it: [{ pos, hash, label }]
//   label  what it is called in the trail of the next page
//   view   what to restore when coming back, such as the scroll position
//
// so the back button, a click on the trail and a reload all agree.
import { shallowRef } from "vue"

const enc = encodeURIComponent
const dec = (text) => {
  try {
    return decodeURIComponent(text)
  } catch {
    return text
  }
}

const query = (params) => {
  const text = new URLSearchParams(params).toString()
  return text && `?${text}`
}

export const to = {
  home: () => "#/",
  status: () => "#/status",
  // `state`: page, q, sort, dir, `in` (the name of a full-text index, or "text"
  // for any part of the text), and `match`, a list of [column, text or null]
  table: (name, { page, q, in: index, sort, dir, match = [] } = {}) => {
    const params = []
    if (q) params.push(["q", q])
    if (index) params.push(["in", index])
    for (const [column, value] of match) params.push(value === null ? ["null", column] : ["is", column], ...(value === null ? [] : [["value", value]]))
    if (sort) params.push(["sort", sort])
    if (sort && dir === "desc") params.push(["dir", "desc"])
    if (page > 1) params.push(["page", page])
    return `#/t/${enc(name)}${query(params)}`
  },
  record: (name, key) => `#/t/${enc(name)}/r/${key.map(enc).join(",")}`,
  create: (name, values = {}) => `#/t/${enc(name)}/new${query(values)}`,
}

function parse(hash) {
  const [path, search = ""] = hash.replace(/^#/, "").split(/\?(.*)/s)
  const params = new URLSearchParams(search)
  const parts = path.split("/").slice(1)
  if (parts[0] === "status") return { name: "status" }
  if (parts[0] !== "t" || !parts[1]) return { name: parts[0] ? "missing" : "home" }

  const table = dec(parts[1])
  if (parts[2] === "new") return { name: "create", table, values: Object.fromEntries(params) }
  if (parts[2] === "r") return { name: "record", table, key: parts.slice(3).join("/").split(",").map(dec) }
  const values = params.getAll("value")
  return {
    name: "table",
    table,
    page: Math.max(1, Number.parseInt(params.get("page"), 10) || 1),
    q: params.get("q") ?? "",
    in: params.get("in") ?? "",
    sort: params.get("sort") ?? "",
    dir: params.get("dir") === "desc" ? "desc" : "asc",
    match: [
      ...params.getAll("is").map((column, index) => [column, values[index] ?? ""]),
      ...params.getAll("null").map((column) => [column, null]),
    ],
  }
}

const defaultLabel = (route) =>
  ({
    home: "Tables",
    status: "Status",
    missing: "Not found",
    create: `New ${route.table}`,
    record: `${route.table} ${route.key?.join(", ")}`,
    table: route.table,
  })[route.name]

function read() {
  const hash = location.hash || "#/"
  const route = parse(hash)
  let state = history.state
  if (typeof state?.pos !== "number") {
    // Opened by a link from outside: start with the table of the record.
    const trail = ["record", "create"].includes(route.name) ? [{ pos: null, hash: to.table(route.table), label: route.table }] : []
    state = { pos: (current.value?.pos ?? -1) + 1, trail }
    history.replaceState(state, "")
  }
  return { ...route, hash, pos: state.pos, trail: state.trail, label: state.label ?? defaultLabel(route), view: state.view }
}

const current = shallowRef(null)
current.value = read()
export const route = current

// ---- unsaved changes ----

// `changed` tells whether there are any, `confirm` returns a promise of whether
// they may be lost.
let guard = null
let silent = null
let allowPop = false
export const setGuard = (value) => {
  guard = value
}

async function mayLeave() {
  return !guard?.changed() || (await guard.confirm())
}

// Move in the browser history without showing the page.
function moveSilently(by) {
  return new Promise((resolve) => {
    silent = resolve
    history.go(by)
  })
}

addEventListener("popstate", async () => {
  if (silent) {
    silent()
    silent = null
    return
  }
  const from = current.value.pos
  const target = history.state?.pos ?? from + 1
  if (!allowPop && target !== from && guard?.changed()) {
    // The browser has already moved. Go back first, then ask.
    await moveSilently(from - target)
    if (await guard.confirm()) {
      allowPop = true
      history.go(target - from)
    }
    return
  }
  allowPop = false
  current.value = read()
})

// ---- moving ----

const patchState = (changes) => history.replaceState({ ...history.state, ...changes }, "")

// Open a page. It continues the trail, unless `fresh`.
export async function open(hash, { fresh = false } = {}) {
  if (hash === current.value.hash) return
  if (!(await mayLeave())) return
  const { pos, trail, label, name } = current.value
  const rows = document.querySelector(".sheet .rows")
  patchState({ view: { ...history.state.view, scroll: scrollY, rows: rows && [rows.scrollLeft, rows.scrollTop] } })
  const from = { pos, hash: current.value.hash, label }
  const next = fresh || ["home", "status", "missing"].includes(name) ? [] : [...trail, from]
  history.pushState({ pos: pos + 1, trail: next }, "", hash)
  current.value = read()
}

// Change the address without a new entry, for example while searching.
export function replace(hash) {
  history.replaceState(history.state, "", hash)
  current.value = read()
}

// Go back to a page of the trail.
export function backTo(crumb) {
  if (crumb.pos === null) open(crumb.hash, { fresh: true })
  else history.go(crumb.pos - current.value.pos)
}

export function leave(fallback) {
  const last = current.value.trail.at(-1)
  if (last) backTo(last)
  else open(fallback, { fresh: true })
}

// Replace a page that does not exist any more, such as a deleted record.
export function leaveForGood(hash) {
  const last = current.value.trail.at(-1)
  if (last && last.pos !== null) return backTo(last)
  history.replaceState({ pos: current.value.pos, trail: [] }, "", hash)
  current.value = read()
}

// After creating a record, "back" should not lead to the empty form.
export function swap(hash) {
  history.replaceState({ pos: current.value.pos, trail: current.value.trail }, "", hash)
  current.value = read()
}

export function setLabel(label) {
  if (label === current.value.label) return
  patchState({ label })
  current.value = { ...current.value, label }
}

export const remember = (view) => patchState({ view: { ...history.state.view, ...view } })
