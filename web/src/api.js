import { reactive } from "vue"

export const session = reactive({ ready: false, title: "prostore", login: true, loggedIn: false, readOnly: false })

export class ApiError extends Error {
  constructor(message, status, fields) {
    super(message)
    this.status = status
    this.fields = fields ?? {}
  }
}

// `params` is an object or a list of pairs, because names can repeat.
export async function api(method, endpoint, params = {}, body) {
  const query = new URLSearchParams(params).toString()
  let response
  try {
    response = await fetch(`api/${endpoint}${query && `?${query}`}`, {
      method,
      headers: { "X-Prostore-Admin": "1", ...(body && { "Content-Type": "application/json" }) },
      body: body && JSON.stringify(body),
    })
  } catch {
    throw new ApiError("The server does not answer. Check that it is running, then try again.", 0)
  }
  const data = response.status === 204 ? null : await response.json().catch(() => null)
  if (response.ok) return data
  if (response.status === 401 && endpoint !== "login") session.loggedIn = false
  throw new ApiError(data?.error ?? `The server answered ${response.status}`, response.status, data?.fields)
}

export const get = (endpoint, params) => api("GET", endpoint, params)

export async function loadSession() {
  Object.assign(session, await get("session"), { ready: true })
  document.title = session.title
}

// ---- structure of the tables ----

export const tables = reactive({ list: [], error: null })
const described = new Map()

export async function loadTables() {
  try {
    tables.list = await get("tables")
    tables.error = null
  } catch (error) {
    tables.error = error.message
  }
}

export async function describe(name) {
  if (!described.has(name)) {
    const request = get("table", { t: name })
    described.set(name, request)
    request.catch(() => described.delete(name))
    // A migration can change the structure while the page is open.
    setTimeout(() => described.delete(name), 60_000)
  }
  return described.get(name)
}

export const rowParams = (table, key) => [["t", table], ...key.map((part) => ["k", part])]
