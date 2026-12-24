<script setup>
import { computed, nextTick, reactive, ref, useTemplateRef, watch } from "vue"
import { api, download, listParams, referenceLabel, rowParams } from "../api"
import { useKeys } from "../keys"
import { open, remember, replace, route, setLabel, to } from "../router"
import { ask, say } from "../ui"
import { display } from "../values"
import FilterDialog from "../components/FilterDialog.vue"
import RowsTable from "../components/RowsTable.vue"

const props = defineProps({ table: Object, route: Object })
const rows = useTemplateRef("rows")
const view = props.route.view

const state = computed(() => {
  const { page, q, in: index, sort, dir, match } = props.route
  return { page, q, in: index, sort, dir, match }
})
const filtering = ref(false)
function addFilter(added) {
  filtering.value = false
  const names = added.map(([name]) => name)
  change({ match: [...state.value.match.filter(([name]) => !names.includes(name)), ...added], page: 1 })
}
const save = () => download("export", listParams(props.table, state.value))
const change = (changes) => replace(to.table(props.table.name, { ...state.value, ...changes }))
const removeFilter = (index) => change({ match: state.value.match.filter((_, position) => position !== index), page: 1 })
// The names of the records that the list is filtered by, for example of an author.
const names = reactive({})
const filterText = ([column, value]) => {
  const known = props.table.columns.find(({ name }) => name === column)
  return `${column} is ${names[JSON.stringify([column, value])] ?? (value === "" ? "empty" : display(known, value))}`
}
async function nameFilters() {
  for (const [column, value] of state.value.match) {
    const id = JSON.stringify([column, value])
    const reference = props.table.references.find(({ columns }) => columns.length === 1 && columns[0] === column)
    if (!reference || value === null || id in names) continue
    names[id] = null
    names[id] = await referenceLabel(reference, () => value)
  }
}
watch(() => JSON.stringify(state.value.match), nameFilters, { immediate: true })
const title = computed(() => {
  const { match } = state.value
  return match.length ? `${props.table.name} where ${match.map(filterText).join(" and ")}` : props.table.name
})
watch(title, setLabel, { immediate: true })

const newRecord = computed(() => to.create(props.table.name, Object.fromEntries(state.value.match.filter(([, value]) => value !== null))))
const openRow = (row) => open(to.record(props.table.name, row.key))

// ---- several records at once ----

const MAX_SELECTED = 500 // MAX_DELETE of the server
const canSelect = computed(() => props.table.writable && props.table.key.length > 0)
const selected = ref(null) // a map from the key as JSON to { key, name }, kept while turning pages
const startSelecting = () => (selected.value ??= new Map())
const stopSelecting = () => (selected.value = null)

function select(rows, on, columns) {
  startSelecting()
  const label = columns.indexOf(props.table.label)
  for (const { key, cells } of rows) {
    const id = JSON.stringify(key)
    if (!on) selected.value.delete(id)
    else if (selected.value.size < MAX_SELECTED) selected.value.set(id, { key, name: cells[label]?.cut ?? cells[label] ?? key.join(", ") })
    else return say(`No more than ${MAX_SELECTED} records can be selected`)
  }
}

const records = (count) => `${count} ${count === 1 ? "record" : "records"}`
const deleting = ref(false)
async function removeSelected() {
  const chosen = [...selected.value.values()]
  if (!chosen.length || deleting.value) return
  const shown = chosen.slice(0, chosen.length > 6 ? 5 : 6).map(({ name }) => `“${name}”`)
  if (chosen.length > 6) shown.push(`${chosen.length - 5} more`)
  const list = new Intl.ListFormat("en").format(shown)
  if (!(await ask({ title: `Delete ${records(chosen.length)} from ${props.table.name}?`, text: `${list} will be deleted. This cannot be undone.`, yes: `Delete ${records(chosen.length)}`, danger: true }))) return
  deleting.value = true
  try {
    const { deleted } = await api("POST", "delete", { t: props.table.name }, { keys: chosen.map(({ key }) => key) })
    say(`Deleted ${records(deleted)}`)
    stopSelecting()
    rows.value?.reload()
  } catch (error) {
    const hint = /foreign key/i.test(error.message) ? " Other records still reference at least one of them." : ""
    ask({ title: "Nothing was deleted", text: `${error.message}.${hint}`.replace("..", "."), yes: "Close", no: null })
  } finally {
    deleting.value = false
  }
}

let restored = false
function loaded(answer) {
  // The page may have been the last one before some records were deleted.
  const last = Math.max(1, Math.ceil(answer.total / answer.pageSize))
  if (route.value.page > last) return change({ page: last })
  if (restored) return
  restored = true
  nextTick(() => {
    scrollTo(0, view?.scroll ?? 0)
    document.querySelector(".sheet .rows")?.scrollTo(...(view?.rows ?? [0, 0]))
  })
}

async function remove() {
  if (selected.value) return removeSelected()
  const row = rows.value?.focusedRow()
  if (!row?.key || !props.table.writable) return
  const name = `${props.table.name} ${row.key.join(", ")}`
  if (!(await ask({ title: `Delete ${name}?`, text: "This cannot be undone.", yes: "Delete", danger: true }))) return
  try {
    await api("DELETE", "row", rowParams(props.table.name, row.key))
    say(`Deleted ${name}`)
    rows.value?.reload()
  } catch (error) {
    ask({ title: `${name} was not deleted`, text: error.message, yes: "Close", no: null })
  }
}

const pass = (event) => rows.value?.key(event)
useKeys({
  "/": () => rows.value?.focusSearch(),
  n: () => props.table.writable && open(newRecord.value),
  d: remove,
  f: () => (filtering.value = true),
  x: () => canSelect.value && rows.value?.selectFocused(),
  Escape: () => (selected.value ? stopSelecting() : false),
  ArrowDown: pass, ArrowUp: pass, PageDown: pass, PageUp: pass,
  // Enter on a link or button is for that.
  Enter: (event) => (document.activeElement?.closest("a, button") ? false : pass(event)),
})
</script>

<template>
  <header class="page-title">
    <h1>{{ table.name }}</h1>
    <div class="title-actions">
      <button type="button" class="quiet" title="Save all records of this list as a CSV file" @click="save">Export CSV</button>
      <RouteLink v-if="table.writable" :to="newRecord" class="button primary">New record</RouteLink>
    </div>
  </header>
  <p v-if="!table.key.length" class="note">This table has no primary key, so its records cannot be opened or changed.</p>
  <RowsTable
    ref="rows" :table="table" :state="state" :start-at="view?.focused" @change="change" @choose="openRow" @loaded="loaded"
    :selected="selected" @select="select" @focus-row="remember({ focused: $event })"
  >
    <span v-for="(filter, index) in state.match" :key="filterText(filter)" class="chip">
      {{ filterText(filter) }}<button type="button" :aria-label="`Remove the filter ${filterText(filter)}`" @click="removeFilter(index)">×</button>
    </span>
    <button type="button" class="quiet" @click="filtering = true">Filter</button>
    <button v-if="canSelect && !selected" type="button" class="quiet" title="Select several records to delete them" @click="startSelecting">Select</button>
  </RowsTable>
  <div v-if="selected" class="actions" role="group" aria-label="Selected records">
    <span role="status">{{ selected.size ? `${selected.size} selected` : "Select the records to delete" }}</span>
    <button type="button" @click="stopSelecting">Cancel</button>
    <button type="button" class="danger" :disabled="!selected.size || deleting" @click="removeSelected">{{ selected.size ? `Delete ${records(selected.size)}` : "Delete" }}</button>
  </div>
  <FilterDialog v-if="filtering" :table="table" @close="filtering = false" @choose="addFilter" />
</template>
