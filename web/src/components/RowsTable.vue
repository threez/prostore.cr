<script setup>
// A page of rows, with search, sorting and paging. Used for the page of a table
// and to choose a referenced record.
import { computed, nextTick, ref, useTemplateRef, watch } from "vue"
import { get, listParams, searchIndex } from "../api"
import { to } from "../router"
import { display, isNumber, referenceTarget } from "../values"

const props = defineProps({
  table: Object,
  state: Object, // page, q, in, sort, dir, match
  picking: Boolean,
  selected: Map, // by the key as JSON, while records are being selected
  startAt: { type: Number, default: 0 },
})
const emit = defineEmits(["change", "choose", "loaded", "focus-row", "select"])

const result = ref(null)
const error = ref(null)
const loading = ref(false)
const focused = ref(props.startAt)
const search = ref(props.state.q)
const searchField = useTemplateRef("searchField")
const body = useTemplateRef("body")

const byName = computed(() => Object.fromEntries(props.table.columns.map((column) => [column.name, column])))
const index = computed(() => searchIndex(props.table, props.state))
const columns = computed(() => (result.value?.columns ?? []).map((name) => byName.value[name] ?? { name }))
const pages = computed(() => Math.max(1, Math.ceil((result.value?.total ?? 0) / (result.value?.pageSize ?? 1))))
// A column can only show one link, so take the first reference that uses it.
const references = computed(() => Object.fromEntries(props.table.references.toReversed().flatMap((ref) => ref.columns.map((name) => [name, ref]))))

// Enter was pressed before the rows were there.
let chooseWhenLoaded = false

let request = 0
async function load() {
  const number = ++request
  const params = [...listParams(props.table, props.state), ["page", props.state.page]]
  loading.value = true
  try {
    const answer = await get("rows", params)
    if (number !== request) return
    result.value = answer
    error.value = null
    focused.value = Math.min(focused.value, Math.max(0, answer.rows.length - 1))
    emit("loaded", answer)
    if (chooseWhenLoaded) choose(answer.rows[focused.value])
  } catch (problem) {
    if (number === request) error.value = problem.message
  } finally {
    if (number === request) loading.value = chooseWhenLoaded = false
  }
}
watch(() => [props.table, JSON.stringify(props.state)], load, { immediate: true })
watch(() => props.state.q, (q) => (search.value = q))

let timer
function typed() {
  chooseWhenLoaded = false
  clearTimeout(timer)
  timer = setTimeout(applySearch, 200)
}
function applySearch() {
  clearTimeout(timer)
  if (search.value === props.state.q) return
  focused.value = 0
  emit("change", { q: search.value, page: 1 })
}

// The button. It also puts away the keyboard of a phone, which hides the result.
function searchNow() {
  searchField.value.blur()
  if (search.value === props.state.q) load()
  else applySearch()
}

const touch = matchMedia("(pointer: coarse)")
function searchKey(event) {
  if (event.key === "Enter" && touch.matches) {
    // The key of the phone says "search", so it does not take a record.
    event.stopPropagation()
    searchNow()
  } else if (event.key === "Enter") {
    // While choosing, Enter takes the record, once the search is done.
    if (search.value !== props.state.q) {
      chooseWhenLoaded = props.picking
      event.stopPropagation()
    }
    applySearch()
  } else if (event.key !== "ArrowDown") {
    return
  }
  event.preventDefault()
  if (!props.picking) event.target.blur()
}

function sortBy(column) {
  const { sort, dir } = props.state
  if (sort !== column) emit("change", { sort: column, dir: "asc", page: 1 })
  else if (dir === "asc") emit("change", { dir: "desc", page: 1 })
  else emit("change", { sort: "", dir: "asc", page: 1 })
}

function turn(by) {
  const page = props.state.page + by
  if (page < 1 || page > pages.value) return
  focused.value = 0
  emit("change", { page })
}

function move(by) {
  const rows = result.value?.rows.length ?? 0
  if (rows) focused.value = Math.min(rows - 1, Math.max(0, focused.value + by))
  nextTick(() => body.value?.children[focused.value]?.scrollIntoView({ block: "nearest" }))
}
watch(focused, (index) => emit("focus-row", index))

const linkOf = (row, column) => {
  const reference = references.value[column.name]
  const target = reference && referenceTarget(reference, (name) => row.cells[result.value.columns.indexOf(name)])
  if (!target) return null
  return target.key ? to.record(target.table, target.key) : to.table(target.table, { match: target.match })
}

// What the referenced record is called.
const labelOf = (row, position) => {
  const index = props.table.references.indexOf(references.value[columns.value[position].name])
  return result.value.labels[index]?.[row.cells[position]]
}
const alignRight = (column) => isNumber(column) && !references.value[column.name]

const choose = (row) => row?.key && emit("choose", row, result.value.columns)

// ---- selecting ----

const isSelected = (row) => !!row.key && props.selected.has(JSON.stringify(row.key))
const selectable = computed(() => (result.value?.rows ?? []).filter((row) => row.key))
const selectedHere = computed(() => (props.selected ? selectable.value.filter(isSelected).length : 0))
const select = (rows, on) => emit("select", rows.filter((row) => row.key), on, result.value.columns)

function clickRow(event, row, index) {
  const from = focused.value
  focused.value = index
  if (!props.selected) return choose(row)
  // With Shift, all from the last one to this one.
  const range = event.shiftKey ? result.value.rows.slice(Math.min(from, index), Math.max(from, index) + 1) : [row]
  select(range, event.shiftKey || !isSelected(row))
}
function selectFocused() {
  const row = result.value?.rows[focused.value]
  if (row?.key) select([row], !(props.selected && isSelected(row)))
}

function key(event) {
  if (event.key === "Enter" && event.target.closest?.("button, a")) return false
  if (event.key === "Enter" && loading.value) {
    event.preventDefault()
    chooseWhenLoaded = props.picking
    return
  }
  const action = {
    ArrowDown: () => move(1),
    ArrowUp: () => move(-1),
    PageDown: () => turn(1),
    PageUp: () => turn(-1),
    Enter: () => (props.selected ? selectFocused() : choose(result.value?.rows[focused.value])),
  }[event.key]
  if (!action) return false
  event.preventDefault()
  action()
}

defineExpose({
  key,
  reload: load,
  selectFocused,
  focusSearch: () => searchField.value?.focus(),
  focusedRow: () => result.value?.rows[focused.value],
})
</script>

<template>
  <div class="rows-tools">
    <div v-if="table.searchable.length" class="search-box" role="search">
      <input
        ref="searchField" v-model="search" type="search" enterkeyhint="search" class="search" aria-label="Words to search for"
        :placeholder="`Search in ${(index?.columns ?? table.searchable).join(', ')}`"
        :title="index ? 'Finds records with all words. &quot;Two words&quot; in quotes have to follow each other.' : `Searches in ${table.searchable.join(', ')}`"
        @input="typed" @keydown="searchKey"
      />
      <button type="button" @click="searchNow">Search</button>
    </div>
    <select
      v-if="table.searchIndexes.length" class="search-in" aria-label="How to search" :value="index?.name ?? 'text'"
      @change="emit('change', { in: $event.target.value, page: 1 })"
    >
      <option v-for="{ name, columns: names } in table.searchIndexes" :key="name" :value="name">
        Whole words{{ table.searchIndexes.length > 1 ? ` in ${names.join(", ")}` : "" }}
      </option>
      <option value="text">Any part of the text</option>
    </select>
    <slot />
    <div v-if="result" class="pager">
      <span class="count">{{ result.total.toLocaleString() }} {{ result.total === 1 ? "record" : "records" }}{{ index && state.q && !state.sort && result.total > 1 ? ", best first" : "" }}</span>
      <template v-if="pages > 1">
        <button type="button" :disabled="state.page <= 1" aria-label="Previous page" @click="turn(-1)">‹</button>
        <span>{{ state.page }} of {{ pages.toLocaleString() }}</span>
        <button type="button" :disabled="state.page >= pages" aria-label="Next page" @click="turn(1)">›</button>
      </template>
    </div>
  </div>

  <p v-if="error" class="problem" role="alert">{{ error }} <button type="button" @click="load">Try again</button></p>
  <div v-if="result" class="rows" :class="{ stale: loading, selecting: selected }">
    <table>
      <thead>
        <tr>
          <th v-if="selected" class="select">
            <label><input
              type="checkbox" aria-label="Select all on this page" :disabled="!selectable.length" :checked="selectedHere > 0 && selectedHere === selectable.length"
              :indeterminate="selectedHere > 0 && selectedHere < selectable.length" @change="select(selectable, $event.target.checked)"
            /></label>
          </th>
          <th
            v-for="column in columns" :key="column.name" :class="{ number: alignRight(column) }"
            :aria-sort="state.sort === column.name ? (state.dir === 'desc' ? 'descending' : 'ascending') : undefined"
          >
            <button type="button" :title="column.type" @click="sortBy(column.name)">
              {{ column.name }}<span v-if="state.sort === column.name" class="direction" aria-hidden="true">{{ state.dir === "desc" ? "▼" : "▲" }}</span>
            </button>
          </th>
        </tr>
      </thead>
      <tbody ref="body">
        <tr
          v-for="(row, index) in result.rows" :key="row.key?.join() ?? index" :class="{ focused: index === focused, closed: !row.key }"
          @click="clickRow($event, row, index)"
        >
          <td v-if="selected" class="select">
            <input type="checkbox" :aria-label="`Select ${row.key?.join(', ')}`" :disabled="!row.key" :checked="isSelected(row)" />
          </td>
          <td v-for="(value, position) in row.cells" :key="position" :class="{ number: alignRight(columns[position]), null: value === null }">
            <RouteLink v-if="!picking && !selected && row.key && columns[position].primary" :to="to.record(table.name, row.key)" class="key">
              {{ display(columns[position], value) }}
            </RouteLink>
            <RouteLink v-else-if="!picking && !selected && linkOf(row, columns[position])" :to="linkOf(row, columns[position])" class="reference">
              {{ display(columns[position], value) }} {{ labelOf(row, position) }}
            </RouteLink>
            <template v-else>{{ display(columns[position], value) }} {{ labelOf(row, position) }}</template>
          </td>
        </tr>
      </tbody>
    </table>
    <p v-if="!result.rows.length" class="empty">
      <template v-if="state.q">
        No record contains “{{ state.q }}”{{ index ? " as whole words." : "." }}
        <button v-if="index" type="button" class="quiet" @click="emit('change', { in: 'text', page: 1 })">Search in any part of the text</button>
      </template>
      <template v-else-if="state.match.length">No record matches the filter.</template>
      <template v-else>This table is empty.</template>
    </p>
  </div>
</template>
