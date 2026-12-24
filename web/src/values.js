// How values look. They are texts or null; large integers would not survive as
// JavaScript numbers.

export function flagNames(column, text) {
  let mask
  try {
    mask = BigInt(text)
  } catch {
    return null
  }
  return column.members.filter(({ value }) => BigInt(value) !== 0n && (mask & BigInt(value)) === BigInt(value)).map(({ name }) => name)
}

export const isTrue = (text) => /^(true|yes|1|t|on)$/i.test(text)

export function display(column, value) {
  if (value === null) return "null"
  const text = typeof value === "object" ? `${value.cut}…` : value
  if (column?.kind === "bool") return isTrue(text) ? "yes" : "no"
  if (column?.kind === "enum") return column.members.find(({ wire }) => wire === text)?.name ?? text
  if (column?.kind === "flags") return flagNames(column, text)?.join(", ") || (text === "0" ? "none" : text)
  return text
}

// Whether the values of the column line up better on the right.
export const isNumber = (column) => ["int", "float", "decimal"].includes(column?.kind)

// The link to the record a foreign key points to. If it does not point to the
// key, a list of the matching rows.
export function referenceTarget(reference, valueOf) {
  const values = reference.columns.map(valueOf)
  if (values.some((value) => typeof value !== "string")) return null
  const byColumn = Object.fromEntries(reference.targetColumns.map((column, index) => [column, values[index]]))
  const isKey = reference.targetKey.length === reference.targetColumns.length && reference.targetKey.every((column) => column in byColumn)
  return isKey
    ? { table: reference.table, key: reference.targetKey.map((column) => byColumn[column]) }
    : { table: reference.table, match: Object.entries(byColumn) }
}

// Indents JSON without touching the values in it.
export function indentJson(text) {
  const tokens = text.match(/"(?:[^"\\]|\\.)*"|[{}[\],:]|[^\s{}[\],:"]+/g) ?? []
  let depth = 0
  const line = () => `\n${"  ".repeat(depth)}`
  return tokens
    .map((token, index) => {
      const before = tokens[index - 1]
      if ("}]".includes(token)) {
        depth -= 1
        return "{[".includes(before) ? token : line() + token
      }
      const start = before && "{[".includes(before) ? line() : ""
      if ("{[".includes(token)) {
        depth += 1
        return start + token
      }
      if (token === ",") return `,${line()}`
      return start + (token === ":" ? ": " : token)
    })
    .join("")
}
